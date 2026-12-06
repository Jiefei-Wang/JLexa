# JLexa audio pipeline & Repeater audit

- **Date**: 2026-12-05 (tree at `b0fe95e`, i.e. after the 2026-12-05 storage commits and the 2026-09-10 MP3/Whisper commits)
- **Auditor scope**: `app/lib/core/audio/**` (audio_service, cut_editor, waveform_service, whisper_segmentation, whisper_window_session, whisper_long_cut_splitter, whisper_cut_postprocessor, audio_energy_service, lesson_repository, audio_models, snap_to_speech), `app/lib/features/repeater/**`, `app/lib/features/collection/collection_playback_controller.dart`, `app/lib/core/collection/audio_clip_exporter.dart`, `app/packages/audioplayers_android_exo/**`, and Android `AudioDecoder.kt`, `AudioRangeDecoder.kt`, `AudioEnergy.kt`, `AudioClipExporter.kt`.
- **Method**: read-only code reading of the whole scoped surface plus `git log -12` / recent diffs and the 2026-09-10 QA docs; targeted `flutter analyze` and `flutter test` runs. No application source or test was modified.
- **Evidence runs**: `flutter analyze` → `No issues found!` (6.9 s). `flutter test test/unit/audio_* ... test/widget/waveform_geometry_test.dart` → 57 passed. `flutter test test/unit/repeater_* test/unit/whisper_* test/unit/native_whisper_ownership_test.dart` → 76 passed. All commands from `app/`.

## Executive summary

The cut model (half-open intervals, revision-checked atomic cut commits), the `AudioService` playback generation guards, the native clipping source, and the MP3 frame-index seeker are carefully built and well covered by tests; I found no Critical defect and no evidence of data loss. The most important real bug is a layering leak: the Repeater controller pushes its **display-filtered** cut list into `AudioService`, so while a Whisper window is pending the cut under the playhead is removed from playback geometry. That silently disables or re-targets auto-stop / repeat-one, and rebuilds the native clipped source twice per window.

The largest performance costs are (1) waveform extraction still doing an uncancellable whole-file MediaCodec decode with the same 10 ms-per-iteration dequeue pattern that was already diagnosed as a multi-minute stall and fixed in `decodeWithMediaCodec` but not in `extractWaveformOnly`; (2) per-pointer-event seek + SQLite position write while scrubbing; (3) per-cut native clipping rebuild, which recreates the MP3 extractor and its index; and (4) whole-screen rebuilds at 25 Hz plus synchronous clause/segmentation post-processing on the UI isolate.

## Severity table

| ID | Severity | Area | Location | Finding |
|---|---|---|---|---|
| A1 | **High** | Repeater playback | `app/lib/features/repeater/repeater_controller.dart:71-73,182-204` (esp. 195) | Display-filtered cuts are pushed to `AudioService`, so the active cut (and its playback end) disappears while its Whisper window is pending; auto-stop/repeat-one break or bind to the wrong cut. |
| A2 | Medium (perf, large) | Android decode | `app/android/app/src/main/kotlin/com/example/local_ai_app/AudioDecoder.kt:198,245-321` | Whole-file waveform extraction still uses a serialized 10 ms-blocking feed/drain loop and cannot be cancelled; first open of a long file is latency-bound and stale decodes keep running after lesson switch. |
| A3 | Medium | Scrub seeks | `app/lib/features/repeater/widgets/progress_scrubber.dart:64-69`; `app/lib/features/repeater/repeater_controller.dart:838-843`; `app/lib/core/audio/lesson_repository.dart:112-126` | Every scrubber pointer event issues a platform seek and a SQLite `UPDATE` of lesson position; progress slider does not use `beginScrub`/`endScrub`. |
| A4 | Medium | Async ownership | `app/lib/features/repeater/repeater_controller.dart:667-691,1164-1200` | No lesson/generation re-check after the awaited cut commit in `_initializeCutsFromDetectedSpeech` and `_deleteCurrentCut`; switching lessons during the transaction applies stale cuts/lesson to the new lesson. |
| A5 | Medium (perf) | Native playback | `app/lib/core/audio/audio_service.dart:155-175,360-377`; `app/packages/audioplayers_android_exo/android/src/main/kotlin/xyz/luan/audioplayers/player/ExoPlayerWrapper.kt:208-218,221-246` | Changing the active cut while Auto-stop/Repeat is on rebuilds `ClippingMediaSource` + `prepare()`; each rebuild recreates the MP3 extractor and its time index, forcing a cold prefix scan. |
| A6 | Medium (perf) | UI/state | `app/lib/features/repeater/repeater_screen.dart:156-158`; `app/lib/features/repeater/repeater_controller.dart:304-329`; `app/lib/core/audio/audio_service.dart:117-141` | 40 ms position polling → controller `notifyListeners()` → whole Scaffold/ListView rebuild ~25×/s while playing, including waveform bar aggregation and transcript tokenization. |
| A7 | Medium (perf/jank) | Whisper post-processing | `app/lib/core/audio/whisper_window_session.dart:369-421`; `app/lib/core/audio/whisper_segmentation.dart:175-191,355-364`; `app/lib/core/audio/whisper_long_cut_splitter.dart:81-171,216-272` | Refine + clause splitter + post-processor run synchronously on the UI isolate at every window completion; clause analysis is O(n²) string joining with per-call `RegExp` construction. |
| A8 | Low | Cut editing UX | `app/lib/features/repeater/repeater_controller.dart:943-953` vs `896-908,693-701` | "Wait for the neighboring window before extending this cut" can never become true while boundary editing, because entering edit mode pauses the window session that would complete it. |
| A9 | Low (perf) | Whisper threads | `app/lib/features/repeater/repeater_controller.dart:564`; `app/lib/core/audio/whisper_window_session.dart:355,361` | Whisper `nThreads` is taken from the retired `AiGenerationSettings.threads` (default 4, not user-editable), not from Settings → "CPU Threads"; a legacy low value permanently slows all transcription. |
| A10 | Low (perf/memory) | Waveform cache | `app/lib/core/audio/waveform_service.dart:46,298-306` | `_memoryCache` is unbounded; each cached lesson retains its full 50 ms peak array (~0.6 MB per hour of audio) for the process lifetime. |
| A11 | Low | Clip export | `app/android/app/src/main/kotlin/com/example/local_ai_app/AudioClipExporter.kt:22-24,51` | A range that extends past the decodable audio produces a silently shorter WAV; only `validSampleCount > 0` is checked. |

## Findings

### A1 — High: display-only cut filtering changes playback boundaries

**Location**
- `app/lib/features/repeater/repeater_controller.dart:71-73` (`segments` getter filters via `_windowSession!.isCutVisible`)
- `app/lib/features/repeater/repeater_controller.dart:182-204`, call at `:195` (`audioService.updateSegments(segments)`)
- `app/lib/core/audio/whisper_window_session.dart:57-75` (`pending`, `isCutVisible`)
- `app/lib/core/audio/audio_service.dart:332-337` (`updateSegments`), `:360-377` (`_syncLoopTargetToActiveCut`)

**Evidence / trigger**
`RepeaterController.segments` is a *display* view: while a Whisper window is pending it hides every cut intersecting that window (`whisper_window_session.dart:63-75`; asserted by `app/test/unit/repeater_whisper_windows_test.dart:152-163`). But `_onWindowUpdate` passes exactly that filtered list into `AudioService.updateSegments` (`repeater_controller.dart:195`). `AudioService.updateSegments` recomputes `_updateActiveSegment()` and then `_syncLoopTargetToActiveCut()`; with the current cut gone, `currentSegment` is null and the loop target becomes **the first cut that starts after the playhead**, and `_setNativeEnd` pushes that (wrong) end to the plugin. When the window later completes, the full list is pushed again and the clip is rebuilt a second time. The same filter also runs at the end of `_startWindowSession` (`repeater_controller.dart:170-179`), i.e. immediately after opening any lesson when Whisper segmentation is enabled, and then again each time playback crosses into a new 60 s window (via `updatePosition` → session notify → `_onWindowUpdate`).

**Impact**
With Whisper segmentation enabled (a persisted user setting), for the duration of each window recognition + polish (seconds), Auto-stop and Repeat-one no longer respect the current cut: playback runs through its end, or (repeat-one) loops at a *later* cut's end. The native clipped source is destroyed and recreated twice, which itself causes an audible glitch. The hidden cut also cannot be transcribed/explained while pending (intended), but the playback consequence is not intended and is silent (no error, no notice).

**Recommended fix**
Pass the raw durable list to playback and filter only for widgets, e.g. in `_onWindowUpdate` use `audioService.updateSegments(_segments)` and keep `segments` (filtered) for `WaveformView`/rebuilds; or add a separate `playbackSegments` argument to the widget layer. Playback boundaries should always come from the persisted cut set; hiding a pending window is a rendering decision.

**Verification**
Code path traced end to end; confirmed by the existing test that the controller exposes an empty filtered list while pending (`repeater_whisper_windows_test.dart:152-163`) and by `ControllableAudioService.updateSegments` storing exactly the list it is given (`app/test/unit/third_pass_correctness_test.dart:293-296`). I did not modify source, so this is code-reading evidence only; a device/widget probe with segmentation enabled would show the missed cut end.

### A2 — Medium (large performance): waveform extraction keeps the blocking whole-file decode and cannot be cancelled

**Location**
- `app/android/app/src/main/kotlin/com/example/local_ai_app/AudioDecoder.kt:198` (`extractWaveformOnly` has no cancellation parameter), `:245` (`timeoutUs = 10000L`), `:249`, `:264` (feed one input then wait up to 10 ms for output, per iteration)
- Compare the fix applied to the PCM path: `AudioDecoder.kt:648-655` (`// Drain only ready output here. Waiting after every decoded frame stalls feeding the next MP3 packet by 10 ms.`)
- `app/android/app/src/main/kotlin/com/example/local_ai_app/WhisperBridge.kt:293-324` (`extractAudioInfo` coroutine never checks `isActive`/cancellation)
- `app/lib/core/audio/waveform_service.dart:276-289` (Dart invokes it on every cache miss)

**Evidence / trigger**
Opening a lesson without a valid v4 peak cache invokes `extractAudioInfo`, which decodes the whole file to compute peaks. The first-open of a long MP3 therefore pays a full MediaCodec decode. This is the same class of whole-file decode whose serialized "wait 10 ms after every decoded frame" pattern was measured at ~10 minutes for the supplied 16:45 TED MP3 and still ~128 s after the pattern was removed from the sibling PCM function (`docs/qa-2026-09-06-conservative-segmentation.md:21-22,62-65`); `extractWaveformOnly` still contains that wait pattern (`AudioDecoder.kt:249,264`) and has not received the fix. Unlike the PCM path it also has no cancellation callback, so `WhisperBridge.extractAudioInfo` keeps decoding even when the user has switched lessons and the Dart future was discarded; rapid lesson switching starts multiple concurrent whole-file decodes (CPU/thermal, decoder contention).

**Impact**
Minutes of "Preparing waveform…" for long sources on the first open (and after any file fingerprint change), plus duplicated background decoding after lesson switches. This is the dominant cold-open cost left in the audio pipeline.

**Recommended fix**
- Mirror the throughput-oriented loop already used by `decodeWithMediaCodec`: feed inputs while available, then drain outputs with `dequeueOutputBuffer(info, 0)` in a nested loop, blocking only when nothing is ready (`AudioDecoder.kt:592-655`); consider `dequeueInputBuffer(0)` in the same pass.
- Add an `isCancelled: (() -> Boolean)?` parameter to `extractWaveformOnly` and pass `{ !isActive }` from the `extractAudioInfo` coroutine (as `transcribeAudio` does at `WhisperBridge.kt:385-388`); abort the decode loop periodically.
- Consider extracting peaks at lower resolution directly from the decoder output with a single pass over `ShortBuffer` (it already does this) and/or persisting a coarse per-lesson peak file so a second open never re-decodes.
- If whole-file peaks are not needed immediately, make waveform extraction lazy/cancellable and let segmentation use the coarse peaks it already has.

**Verification**
Code reading + the documented 128 s measurement; no source change was made, so no new timing measurement was run (device benchmarks are outside this read-only audit). Severity is Medium per the rubric ("measurable slowdown"), though the User-visible impact is large.

### A3 — Medium: scrubbing performs a platform seek and a SQLite write per pointer event

**Location**
- `app/lib/features/repeater/widgets/progress_scrubber.dart:64-69` (`Slider.onChanged` → `onSeek` only; no `onChangeStart/onChangeEnd`)
- `app/lib/features/repeater/repeater_screen.dart:405-409` (progress scrubber) and `:413-444` (waveform)
- `app/lib/features/repeater/repeater_controller.dart:838-843` (`seekTo` awaits `audioService.seekTo` then `_persistPositionNow()`), `:845-850` (`beginWaveformSeek`/`endWaveformSeek` exist)
- `app/lib/features/repeater/widgets/waveform_view.dart:459-469` (waveform seek drag calls `onSeek` per update; begin/end scrub are wired at `:454-458,467-469`)
- `app/lib/core/audio/lesson_repository.dart:112-126` (`updateLessonPosition` = SQLite `UPDATE` + `last_opened_at`)

**Evidence / trigger**
Dragging the total-progress slider calls `onChanged` for every pointer move → `RepeaterController.seekTo` → `AudioService.seekTo` (one `player.seek` platform call, plus generation/await work) → `_persistPositionNow()` → a SQLite `UPDATE` because the position changed. The waveform seek drag at least calls `beginScrub`/`endScrub` (which pauses/resumes), but still runs the same per-update persistence and per-update platform seek. Nothing coalesces or defers the writes/seeks; `beginScrub`/`endScrub` only pause playback.

**Impact**
A ~1 s drag can issue dozens of platform round-trips and dozens of SQLite writes (each also bumping `last_opened_at` and waking Home DB reload consumers on structural paths), wasting I/O and causing janky scrubbing. On a slow device this is visible as lag between the thumb and the audio.

**Recommended fix**
- Add `onChangeStart`/`onChangeEnd` to `ProgressScrubber` and route them to `beginWaveformSeek`/`endWaveformSeek` (or a dedicated scrub API).
- Defer position persistence while scrubbing: skip `_persistPositionNow()` in `seekTo` when a scrub/drag is active, and persist once in `endScrub`/`onChangeEnd`.
- Coalesce seeks: keep only the latest pending target (single-flight throttle, e.g. 40-50 ms) instead of invoking the platform for every event; a `Timer`/`Ticker`-based flush is enough because `AudioService.seekTo` already discards superseded seeks after await.
- The same applies to the waveform seek drag; persistence should move to `onSeekEnd`.

**Verification**
Code reading of all four call sites; the existing `audio_auto_stop_test.dart` mocks the platform channel and cannot show the cost. A device profile (flutter run --profile, drag the slider) would quantify the platform/DB calls.

### A4 — Medium: awaited cut commit can apply stale cuts/lesson after a lesson switch

**Location**
- `app/lib/features/repeater/repeater_controller.dart:667-691` (`_initializeCutsFromDetectedSpeech`: generation check at `:686` **before** `commitCutSet` at `:687`, then unconditional `_lesson/_segments/audioService` assignment at `:688-690`)
- `app/lib/features/repeater/repeater_controller.dart:1164-1200` (`_deleteCurrentCut`: `commitCutSet` at `:1194`, assignments at `:1195-1198`, no lesson/generation re-check)
- `app/lib/features/repeater/repeater_controller.dart:1048-1065` (`_runCutEdit` checks the generation only **before** `await edit()`)
- Contrast the correct pattern in the split path: `:1095-1096` (`if (_lesson?.id != targetLessonId) return;`) and `_replaceLessonCuts` `:743-749`.

**Evidence / trigger**
Both methods sit on an `await lessonRepo.commitCutSet(...)` (a SQLite transaction that deletes and re-inserts every cut row, i.e. potentially tens of ms for a long lesson). If the user opens another lesson during that await, `loadLesson` has already incremented `_loadGeneration`, reset `_lesson/_segments`, and may be loading new audio. When the stale commit resumes there is no guard, so it assigns the old lesson object and old cut list into the controller and calls `audioService.updateSegments(cuts)` while `AudioService` is loading/playing the new lesson. `_lesson` reverting to the old lesson also makes `_onAudioServiceUpdate` early-return on every tick (`audioService.currentLesson?.id != _lesson?.id`), freezing progress UI until the next load.

**Impact**
Narrow race, but when hit it corrupts the open screen: new lesson audio with old lesson cuts/selection, wrong native clip, frozen progress/playback state, until the user reopens a lesson. No persisted data corruption (the commit itself targets the old lesson correctly and is revision-checked).

**Recommended fix**
Capture `lessonId` (and the load generation) before the await and bail out after it, as the other mutation paths already do:
```dart
await lessonRepo.commitCutSet(target.id, const {}, cuts);
if (_isDisposed || _lesson?.id != target.id || loadGeneration != _loadGeneration) return;
_lesson = target.copyWith(cutsInitialized: true);
...
```
and likewise for `_deleteCurrentCut` (`if (_isDisposed || _lesson?.id != lessonId) return;`). Optionally have `_runCutEdit` re-check the generation after `edit()`.

**Verification**
Code reading and comparison with the guarded sibling paths. The existing `repeater_whisper_windows_test.dart` and `repeater_boundary_test.dart` do not interleave a lesson switch with an in-flight commit, so this is not covered; a controller unit test that delays `commitCutSet` and calls `loadLesson` mid-commit would prove it.

### A5 — Medium (performance): per-cut native clip rebuild also rebuilds the MP3 index

**Location**
- `app/lib/core/audio/audio_service.dart:155-175` (40 ms position listener calls `_syncLoopTargetToActiveCut()` at `:173`), `:332-337` (`updateSegments` also syncs), `:360-377`, `:379-404` (`_setNativeEnd`)
- `app/packages/audioplayers_android_exo/android/src/main/kotlin/xyz/luan/audioplayers/player/ExoPlayerWrapper.kt:208-218` (`setPlaybackEnd` → `setMediaSource(buildMediaSource(...), position)` + `player.prepare()`), `:221-246` (`buildMediaSource` creates a new `ClippingMediaSource`/`FullDurationMediaSource`)
- `app/packages/audioplayers_android_exo/android/src/main/java/androidx/media3/extractor/mp3/JlexaIndexedMp3Extractor.java:228-239,336-347,483-496` (new extractor instance, new `IndexSeeker`, empty index; cold seek scans the prefix)
- Known-limitation note in `docs/qa-manual-split-investigation-2026-09-10.md` ("rebuilt clipped sources currently rebuild their index. Existing codec-frame endpoint granularity…")

**Evidence / trigger**
With Auto-stop on (the default) the playhead crossing into the next cut changes `loopTarget.endMs`; `_setNativeEnd` then calls the plugin, which flushes and re-prepares a new clipped source (`player.setMediaSource(...) + prepare()`, comment at `ExoPlayerWrapper.kt:213` acknowledges the flush). The new MP3 extractor has an empty frame index, so the requested start position triggers the "cold seek reads the prefix" path documented in the QA note. This happens once per cut transition while listening continuously, and also on each committed boundary edit while playback is active (`updateSegments` → `_setNativeEnd`).

**Impact**
Audible gap/glitch at cut boundaries and avoidable CPU/IO proportional to the cut's byte offset (an extraction of the documented 972 s VBR MP3 has ~100 TOC entries; rebuilding by actual frames is exact but linear in the prefix). The documented QA runs measured ~288-360 ms source preparation for rebuilt clipped sources even on x86; on a phone this is the gap users hear.

**Recommended fix / optimization**
- Treat "auto-stop" separately from "repeat-one": keep the native clip only for the repeating cut (where native completion drives looping), and enforce auto-stop boundaries in Dart (the 40 ms position guard already exists and is tested in `audio_auto_stop_test.dart`), then rebuild only on explicit user actions/mode changes. This removes the rebuild-per-transition while keeping exact play/loop behavior.
- If native per-cut completion must stay (e.g. background playback with Dart timers suspended), investigate a lighter plugin path: apply a new clip end without `setMediaSource` (e.g. keep one source and use a custom `AudioProcessor`/player callback, or pre-index the file once per playback session and reuse the `IndexSeeker`/extractor). At minimum, do not rebuild for end changes that occur while paused.
- Verify with `ExoPlayerWrapper`'s `PlaybackEvents`/audio capture at a cut boundary on device before changing semantics.

**Verification**
Code reading; already documented as a known rebuild cost in the QA note, so this entry is headroom/optimization rather than an unknown defect. Device measurement (gap length) was not run.

### A6 — Medium (performance): whole Repeater screen rebuilds at 25 Hz

**Location**
- `app/lib/core/audio/audio_service.dart:117-141` (`TimerPositionUpdater(interval: 40 ms)` — one `getCurrentPosition` platform call per tick while playing)
- `app/lib/features/repeater/repeater_controller.dart:304-329` (`_onAudioServiceUpdate` → `notifyListeners()` on every audio notification, including pure position ticks)
- `app/lib/features/repeater/repeater_screen.dart:156-158` (`ListenableBuilder` wraps the whole `Scaffold`/`ListView`)
- `app/lib/features/repeater/widgets/waveform_view.dart:100-106` (`windowBars` + `sublist` per build), `:547-550` (`shouldRepaint` compares fresh list identity → repaint every frame)
- `app/lib/features/repeater/widgets/transcript_view.dart:38-41` (regex tokenization of the transcript on every build)

**Evidence / trigger**
While audio plays, the position updater emits every 40 ms; `AudioService._positionSub` notifies unconditionally; the controller forwards every notification to a `ListenableBuilder` around the entire screen, so all controls, progress texts, cut shades, and the waveform's bar aggregation run 25×/s even though only the playhead/progress changed. The waveform painter repaints every tick because `windowBars` returns a new sublist each build.

**Impact**
Steady CPU/battery cost during listening, and frame drops on low-end devices, especially while Whisper/decode work runs on the same UI isolate. Not functionally wrong, but a clear measurable optimization.

**Recommended fix**
- Keep `AudioService` position in a `ValueNotifier<int>` (or a separate `ChangeNotifier` slice) and wrap only the scrubber labels + playhead + waveform in `ValueListenableBuilder`; have the controller notify listeners only for structural changes (cut list, transcription, play state changes).
- Cache the visible bars in `WaveformView` (or make `windowBars` return a stable object) and repaint only when `windowStartMs` really changes; add `RepaintBoundary` around the waveform.
- Throttle UI position notifications to ~10 Hz; keep the 40 ms poll only where boundary detection needs it (or move that decision into `AudioService` and expose a coarse display position).
- Cache transcript tokenization by `segment.id + segment.revision`.

**Verification**
Code reading; the existing tests use fake players/timers and do not measure rebuild counts. `flutter run --profile` with the Flutter frame chart would quantify this.

### A7 — Medium (performance/jank): segmentation post-processing blocks the UI isolate

**Location**
- `app/lib/core/audio/whisper_window_session.dart:369-421` (`WhisperSegmentation.refine` and `_polish` run synchronously after the awaited native transcription; `_polish` → `WhisperLongCutSplitter.split` at `:199` and `WhisperCutPostprocessor.process` at `:266`)
- `app/lib/core/audio/whisper_segmentation.dart:175-191` (`joined = group.map((u) => u.text).join()` inside the per-unit loop → O(k²) string building), `:182-187` and `:355-364` (`RegExp` objects constructed per sentence/unit)
- `app/lib/core/audio/whisper_long_cut_splitter.dart:81-171` (`_clauseBoundary` per token boundary; `:217-218` joins the entire left and right token text; `:219-272` compiles 4-6 regexes per call; `:288` sorts the energy slice per candidate)
- `app/lib/core/audio/whisper_cut_postprocessor.dart:27-155` (full cut-set scan + `_quietest` per adjacent pair per window)

**Evidence / trigger**
Whisper recognition itself is native/async, but when it returns, `refine`, clause splitting, DP boundary selection and the post-processor all execute on the main isolate inside `_run` (no `compute`/`Isolate` is used anywhere in `core/audio` or `features/repeater` — verified by grep). `_polish` re-runs the splitter over the whole cut list on every window completion and calls `_clauseBoundary` for every word boundary of every eligible long cut; `_clauseBoundary` rebuilds the full left/right strings and compiles several `RegExp`s each time. A 5-minute continuous-speech cut (~800 tokens) therefore costs on the order of hundreds of thousands of string/concat/regex operations in one synchronous block, and this fires at each 60 s window completion (including while audio plays).

**Impact**
Dropped frames / stutter in playback UI roughly every window, worse on long, continuous-speech lessons and low-end phones; transcript/seam polish latency adds to the period when cuts are hidden (A1).

**Recommended fix**
- Move `WhisperSegmentation.refine`, `_polish`, the splitter and the post-processor into a background isolate (`Isolate.run`/`compute`) since their inputs/outputs are plain data (`AudioSegment`, `AudioEnergyEnvelope` are simple Dart objects); keep only DB writes and model calls on the main isolate.
- Precompile the clause regexes as `static final` and avoid rebuilding full left strings: precompute token text prefixes once per cut, and run `_endsSentence` on a rolling buffer.
- Cache per-cut clause candidates keyed by `(cut.id, revision, token hash)` so repeat polish passes (each window re-polishes earlier cuts) don't redo the analysis. `WhisperLongCutSplitter.split` currently re-divides any still-overlong cut on every polish pass because the split result can remain above `targetMs`.

**Verification**
Code reading + grep confirming no isolate usage. Device frame timings not captured; the recommendation is safe either way.

### A8 — Low: boundary-edit "wait for the neighboring window" guard is unsatisfiable while editing

**Location**
`app/lib/features/repeater/repeater_controller.dart:943-953` (guard checks `session.windows`/`session.completed` for the new range), `:896-908` (`setBoundaryEditing(true)`), `:693-701` (`_quiesceCutWork` → `session.pause()`), `:122-130` (`_stopWindowSession`).

**Evidence / trigger**
Entering boundary editing pauses the `WhisperWindowSession`, so `completed` can no longer change. `updateSegmentBounds` then refuses any extension that intersects an uncompleted window with "Wait for the neighboring window before extending this cut." The user can neither complete that window (they are in edit mode) nor act on the advice without discovering that exiting Edit resumes it; on long lessons with many unprocessed windows this blocks legitimate edits near pending windows.

**Impact**
Misleading dead-end message; cut boundary cannot be extended into a not-yet-recognized region while editing. No data corruption.

**Recommended fix**
Either allow the edit against the acoustic cut set (the window session already protects `isUserEdited` cuts and `protectedCutIds` when it resumes), or run the guard only when not in `boundarySession` mode and change the message to "Exit Edit to let Whisper finish this window". Also consider resuming the session while the edit UI is open (with protection) if the intent is to allow refinement to continue.

**Verification**
Code reading; no test covers extending a boundary into a pending window while in Edit mode.

### A9 — Low (performance): Whisper thread count comes from the retired LLM generation settings

**Location**
`app/lib/features/repeater/repeater_controller.dart:564,571`; `app/lib/core/audio/whisper_window_session.dart:355,361`; `app/lib/core/ai/ai_models.dart:57-70` (`AiGenerationSettings.threads = 4`); `app/lib/core/ai/ai_service.dart:46-47,330`; Settings CPU-thread slider updates `LlamaRuntimeSettings` (`app/lib/features/settings/settings_screen.dart:1439-1459`).

**Evidence / trigger**
Every transcription call passes `nThreads: aiService.settings.threads`, where `aiService.settings` is `AiGenerationSettings` (the LLM sampling settings), not the `LlamaRuntimeSettings`/`resolvedThreads` that the visible "CPU Threads" control edits. Whisper is intentionally CPU-only (per project docs), yet the user-visible CPU thread preference never reaches it. If an old persisted `ai_generation_settings` contains `threads: 1` (valid range 1..16), transcription stays single-threaded forever with no UI to change it; conversely a high legacy value oversubscribes a CPU-only Whisper on small devices.

**Impact**
Lost transcription throughput in the bad configuration; confusing behavior in general (the setting the user changes does not affect the CPU-heavy feature). Default 4 means most installations are unaffected.

**Recommended fix**
Use a dedicated speech thread setting (or `min(4, hardwareConcurrency)`/the `LlamaRuntimeSettings.resolvedThreads` value if the intent is to share the CPU thread preference), store it separately, and surface it in Settings next to the Whisper model selection. At minimum clamp to a sane 2-6 range for Whisper.

**Verification**
Code reading; no performance measurement. This is a correctness-of-configuration issue, not a crash.

### A10 — Low (performance/memory): waveform memory cache is unbounded

**Location** `app/lib/core/audio/waveform_service.dart:46` (`final Map<String, List<double>> _memoryCache = {}`), `:255-258`, `:298-306` (entries only added/read); `deleteCachedWaveform` (`:332-351`) removes entries only when a lesson is deleted.

**Evidence / trigger**
One `List<double>` per lesson fingerprint (about 0.6 MB per hour of audio at 50 ms peaks) is retained for the lifetime of the `WaveformService` instance; a user with many lessons can keep several MB of peak data resident even though only the open lesson is displayed. There is no LRU/limit.

**Impact**
Memory growth on long sessions with many lessons; minor on typical usage but easy to bound.

**Recommended fix**
Keep at most 2-3 entries (current + previous lesson) or use an LRU with a byte budget; the disk cache is already the durable store.

**Verification**
Code reading.

### A11 — Low: audio clip export silently truncates ranges that run past decodable audio

**Location** `app/android/app/src/main/kotlin/com/example/local_ai_app/AudioClipExporter.kt:22-24` (`require(pcm.validSampleCount > 0)`), `:51` (`durationMs = validSampleCount / 16L`); `app/android/app/src/main/kotlin/com/example/local_ai_app/AudioRangeDecoder.kt:78-82` (finish pads only up to the last decoded frame).

**Evidence / trigger**
If a cut's `endMs` exceeds the actually decodable audio (e.g. metadata duration longer than decoded audio by decoder padding/gapless trimming, or a stale lesson duration), `Collector.finish()` returns fewer samples than `(endMs-startMs)*16`; the exporter still writes a valid WAV and reports the shorter duration. The Dart side only checks `durationMs > 0`, so the collection stores a clip that is shorter than the cut shown in the UI without any warning.

**Impact**
Subtly truncated saved clips (typically a few ms at EOF, in worst cases more). No data loss of the source, and the UI/DB remain consistent because the reported duration is what was saved.

**Recommended fix**
Either pad to the requested sample count (repeating the last sample is what `Collector.finish` does until the last decoded frame) or fail the export with a typed error when `validSampleCount < expected` so the UI can show "clip ends before the cut boundary". Also validate `endMs <= lesson.durationMs` in the caller (already done in `CollectionRepository.saveSegment`) and prefer the player-reported duration when persisting lessons.

**Verification**
Code reading; the native WAV fixtures in the repo test exact ranges but not an overrun range.

## Performance opportunities (not all are defects)

1. **Range-decode reuse across manual transcriptions (P1).** Each `transcribeCut` re-opens a `MediaExtractor`/`MediaCodec` and, for MP3, manually scans compressed packets from the file start to the preroll position (`AudioRangeDecoder.kt:246-258`). For late cuts this was measured at ~1.7 s per cut (`docs/qa-2026-09-07-transcription-collection.md`). A per-lesson persistent frame index (like the playback-side `IndexSeeker`) or a small last-decoded PCM window cache would remove the repeated prefix scan when the user transcribes several cuts in a row. Memory/CPU tradeoff: an index is a few KB per file; the PCM cache would be ~2 MB/minute at 16 kHz float (bound it).
2. **Energy envelope double work is already avoided (verified).** Window recognition populates `AudioEnergy.Cache` for the exact `window-` decode range (`WhisperBridge.kt:407-411`), and `_polish` requests the same range (`whisper_window_session.dart:410-420`), so `getAudioEnergy` normally hits `audio_energy_cache` (`WhisperBridge.kt:152-158`). `AudioEnergy.contains` correctly checks the requested interval is inside the cached envelope (`AudioEnergy.kt:13-14`). No change needed; if `loadEnergy` ever runs without a preceding recognition (e.g. full-file fallback path), the ranged decode is ~one 60-90 s decode per window.
3. **Waveform peak storage width (P2).** Peaks are 0..1 doubles persisted as Float32 (`waveform_service.dart:379-380`) and held as `List<double>` in memory. Storing `Uint8List`/`Float32List` peaks would cut cache/memory 2-8× and speed cache loads; display uses `sqrt` anyway. Note the v4 cache migration is documented (`waveform_service.dart:225-237`).
4. **`detectSpeechRegions` recomputation (P3).** It sorts a copy of every peak (`waveform_service.dart:107`) and is re-run on every "Redo segments" and every Add-cut-in-gap (`repeater_controller.dart:1117-1120`). Cache the regions keyed by `(peaks identity, durationMs)` or shuffle-sort once; the sort/scan is on the UI isolate (72k peaks ≈ several ms for a 1 h file).
5. **Whisper thread configuration (P4).** See A9 — using the shared CPU thread preference (or a dedicated speech thread) would let the user trade speed/battery, and `nThreads` is currently effectively fixed at 4/default.
6. **`WhisperBridge`/`AudioRangeDecoder` logging.** `Log.i` once per range decode and per inference (`AudioRangeDecoder.kt:32`, `WhisperBridge.kt:389,420`) is fine; `AudioRangeDecoder` also logs for `getAudioEnergy` calls, which are per window, so no change is needed. `debugPrint` in `_performBoundary` is per loop only.
7. **`WaveformService._extractFromWav` samples every other frame** (`waveform_service.dart:435-447`, `f += 2`) in the desktop/test WAV path; a 1-sample transient inside an even frame can be missed by display/VAD. Android uses the native path (samples every frame). Either sample all frames (the block loop is bounded by peaks count, not file size) or document the decimation. Low impact; desktop path only.
8. **`AppDatabase`/repository writes during playback are already throttled** (`repeater_controller.dart:332-356`: 5 s during playback, immediate on pause) — the only remaining per-event write is the scrub case in A3.

## Needs verification (kept out of the main table)

- **N1 — `AudioService.loadLesson` can clobber the player-reported duration.** At `app/lib/core/audio/audio_service.dart:307-315`, after `await _player.setSource(...)` and an optional `await _player.seek(...)`, line 310 unconditionally assigns `_durationMs = lesson.durationMs`. The plugin sends `audio.onDuration` on prepare, and `_completePrepared` performs an extra `getCurrentPosition` round trip before `setSource` returns, so the corrected duration has very likely already been applied by `_durationSub` and is then overwritten with the stored metadata value. For a lesson whose stored duration is 0/wrong, `_checkPersistDuration` (`repeater_controller.dart:358-374`) compares the stale `audioService.durationMs` against the same stale lesson value and therefore never fires; it only recovers if a later native clip rebuild triggers another `onPrepared`. This would affect first-open of zero-cut lessons (no clip end to rebuild) and any lesson where the DB duration is wrong. Fix: only fall back to `lesson.durationMs` when `_durationMs == 0` (or assign before `setSource`). The existing duration tests use a fake audio service (`repeater_whisper_windows_test.dart:36-41`) so they do not cover this ordering. Needs an instrumented/fake-plugin test to confirm the event order.
- **N2 — Unversioned transcript write can overwrite a newer cut row.** `app/lib/core/audio/lesson_repository.dart:234-244` (`updateSegment`) writes the whole row by id with no revision predicate; the controller's in-memory revision checks (`repeater_controller.dart:576-629`) and `_quiesceCutWork` ordering are what currently make it safe. Any future path that commits a cut edit without first awaiting the transcription terminal (e.g. a new window-session/transcription interleaving) would silently restore stale bounds/text. Add `AND revision = ?` (or a `commitCutRevision`) to the update and treat 0 rows as a stale result. Needs a harness that delays `updateSegment` and commits an edit.
- **N3 — Waveform peak resolution derived from possibly stale lesson duration.** `repeater_controller.dart:461-467` passes `waveformLesson.durationMs` (model value) to `extractAndCacheWaveform`, which uses it for `numPeaks = max(100, (durationMs/50).round())` (`waveform_service.dart:276-289`). If the stored duration is 0/wrong on first open (exactly the case `_checkPersistDuration` exists for), the waveform is extracted at 100 peaks and cached under `v4_...peaks`; later opens hit that coarse cache, so the 20 s window and VAD work at multi-second resolution until an explicit Redo. Use the controller's corrected `durationMs` (or re-extract when `durationMs` changes by more than a threshold). Confirmed by code; needs a device/repro with a wrong-duration lesson.
- **N4 — `_plotKey.currentContext!` non-null assertion during a drag can throw if the widget is unmounted mid-drag** (`app/lib/features/repeater/widgets/waveform_view.dart:309-315`). Flutter routes gesture updates after disposal in rare navigation/drag races; the resulting null-check error would be a reported (not fatal) exception. Low likelihood; guard with a null check and abort the preview.

## Checked and found clean (coverage)

- **Cut model / editing math**: `cut_editor.dart` split/resize/gapAt/validate and `CutBoundarySession` snapshot replay: half-open intervals, positive-length checks, full-coverage deletion, partial-neighbor clipping, unique IDs, revision bumps, transcript invalidation, non-overlap validation. Boundary tests pass; reviewed the "untouched edge compressed by a neighbor" request bookkeeping (`cut_editor.dart:176-217`) — no defect found.
- **Atomic persistence**: `LessonRepository._commitCuts` revision verification inside a single transaction, deletes+reinserts with rollback (tested with an injected trigger in `repeater_whisper_windows_test.dart:309-321`), window state stored atomically with cuts. `commitCutSet`/`commitWhisperWindow` are the only cut-set writers and all check expected revisions.
- **`AudioService` async ownership**: generation guards for load/play/seek/boundary (`_loadGeneration`, `_playbackGeneration`, `_seekGeneration`, `_isSeeking`), single-flight position query (`audio_service.dart:113-141`), `_loadChain` serialization, dispose checks, stubbed notifyListeners after dispose. The rule "native completion owns the boundary on Android, Dart clamps on other platforms" is consistent and covered by `audio_native_boundary_test.dart` (native completion/late poll, clip failure, mode toggles, gap start, live-endpoint edit) and `audio_auto_stop_test.dart` (repeat/auto-stop matrix, navigation, scrub, overlapping slow queries, polling stops when paused).
- **Native clip/plugin**: `WrappedPlayer.setPlaybackEnd`/`onCompletion` semantics (pause at clipped end, keep selected cut, avoid upstream stop seek), `FullDurationMediaSource` preserves full duration behind clipping, `ExoPlayerWrapper` MP3-only extractor replacement, and `JlexaIndexedMp3Extractor` seek/index logic (deterministic frame IDs, `maybeAddSeekPoint`, exact `computeTimeUs`, end-of-stream duration correction) are consistent; the only cost is the rebuild described in A5. `AdaptiveChannelMixingAudioProcessor` handles mono/stereo balance; `FocusManager` unchanged upstream.
- **Ranged decode correctness**: `AudioRangeDecoder` half-open sample grid `[startMs,endMs)`, exact 16 kHz output count `(end-start)*16`, preroll/decoder-skip guard, WAV chunk parsing (8/16/24-bit int and 32-bit float, extensible), compressed jump/format-change handling, stall detection, and EOF padding. `AudioEnergy` bins exactly 160 samples/10 ms with the absolute offset and guards non-finite PCM; the cache `contains` predicate is correct.
- **Whisper segmentation**: window `plan` (60 s target, acoustic-edge snapping, context 15 s, progress guarantee), `prioritize`, `buildCandidates` sentence grouping/deferred-context fallback/disjoint merge, `refine` protection of user-edited and already-completed windows, long-cut splitter DP constraints (min length, clause gates, quiet-core requirement, never inventing timer boundaries), post-processor boundary limits/merge rules — all reviewed; unit suites (`whisper_segmentation_test`, `whisper_long_cut_splitter_test`, `whisper_cut_postprocessor_test`, `whisper_postprocess_session_test`) pass.
- **WhisperWindowSession lifecycle**: single serial worker, epoch/position preemption, pause waits for native terminal via `cancelRequest` + `_work`, stale-result rejection before `commitWhisperWindow`, per-window error map, persisted window state version/path/duration check, `dispose` idempotent; no Timer/StreamSubscription leaks. `_run` swallows only expected cancellation and records other errors (though background-window errors are only surfaced when the playhead enters that window — acceptable, noted).
- **Controller ownership**: transcription generation + request id + cancelling state prevent stale cut/lesson writes in `transcribeCurrentCut` (including the busy-rework path); AI explanation handle is invalidated on cut change; auto preference generation guard; dispose removes audio/AI listeners, stops the window session, cancels AI handles, persists position before flipping `_isDisposed`.
- **Widgets**: `WaveformView` geometry (window mapping, per-cut inset, split hit targets for short cuts, revision-checked preview, `didUpdateWidget` reset, `onSeekEnd` on interrupted drags), merge-range selection, transcript word tokenization/confidence chip/low-confidence display, progress scrubber math, AI explanation card, word sheet (TTs/AI handle cancellation, save/unsave correctness) — reviewed, no defect beyond the performance notes.
- **Collection playback**: single-player ownership, generation checks for queued commands (`_enqueue`), `_owns` guard after every await, subscriptions cancelled and player disposed on dispose, EOF completes position retention, `canSeek` gating; `forget`/`setActive` consistent.
- **Clip exporter**: atomic temp-file + `fsync` + `ATOMIC_MOVE` publish, source/destination separation, size guard, cancellation cleanup, 16 kHz mono PCM16 header. Only the EOF-shortfall note (A11).
- **No leaks/timers found** in the scoped Dart files beyond `AudioService`'s position updater (owned/disposed by `AudioPlayer`) and queued `Future.delayed(30 ms)` yields in `WhisperWindowSession._run` (self-terminating); no `Timer.periodic` outside the audio package's `TimerPositionUpdater`.

## Limits

- Read-only audit: no source/test changes; no device or profiler run, so all performance magnitudes are code-derived and, where noted, anchored to the project's own documented measurements (128 s full-file decode; 288-360 ms rebuilt-clip preparation; 368 ms decode + 1.5 s inference for a 7 s TED cut).
- The 2026-12-05 `user_data_storage`/database migration and `core/ai`, `core/database`, `core/dictionary` and other screens are outside this audit; interactions were read only as needed for the audio rails.
- Findings A1, A4 and the "needs verification" items are the ones I would prioritize for a targeted test/device probe.
