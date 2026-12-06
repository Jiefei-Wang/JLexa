# JLexa UI Correctness & Flutter Rendering/Performance Audit

- **Auditor scope:** settings, repeater (screen + waveform/transcript/segment/progress/explanation/word-sheet widgets), dictionary (screen, manager, widgets), AI chat UI (screen, bubbles, chat text — `ai_chat_controller` excluded by ownership), home, study/vocabulary/collection screens + widgets, main scaffold, core theme.
- **Out of scope (owned by other auditors):** audio pipeline internals (`audio_service` behaviour, decoder, waveform extraction), AI/model/native internals, database/migrations. Those files are only cited as *evidence* for UI side effects.
- **Repository:** `E:\code\JLexa`, Flutter 3.47.2 / Dart 3.13, HEAD `b0fe95e`.
- **Mode:** read-only. No application source or test was modified. Only this file was written.
- **Verification used:** code reading (all files in scope), `flutter analyze`, 49 targeted widget tests. No device/emulator profiling was possible in this audit, so *magnitudes* marked "needs verification" below are structural estimates, not measurements.

---

## 1. Executive summary

No crash-class UI defect was found in the audited files. The controller lifecycle discipline in this codebase is above average: every `TextEditingController`, `FocusNode` and `ScrollController` is created as a field and disposed in `State.dispose`, no controller is constructed in `build`, no UI-layer `Timer` exists, and all snackbar/dialog paths after `await` are `mounted`-guarded except one root-level call site.

The real headroom is **rebuild scope and notification granularity**. Three screens drive their entire page (or tab) from a single screen-level `ChangeNotifier` that fires at input rate:

- **Listening/Repeater rebuilds its whole page at the 40 ms playback tick (≈25 whole-page builds/sec)** while playing, plus once per streamed AI explanation token.
- **AI Chat rebuilds its whole page once per streamed token**, re-parses the growing Markdown of the in-progress answer on every token, and restarts a 200 ms scroll animation per token.
- **Settings commits + SQLite-writes generation settings on every drag-tick** of the temperature/top-P/max-token sliders, which also rebuilds the whole settings page per tick; model-download progress notifications do the same.

There is also one data-quality bug worth fixing (word-sheet save race can persist a placeholder meaning), one accessibility defect (tertiary text at 2.6:1 contrast used for meaningful 10–12 px labels), and one dead navigation path left behind when the Home translation shortcut was removed in `b21863e`.

### Severity totals

| Severity | Count | IDs |
|---|---|---|
| Critical | 0 | — |
| High | 2 | H1, H2 |
| Medium | 7 | M1–M7 |
| Low | 8 | L1–L8 |
| **Total** | **17** | |

### Severity table

| ID | Sev | Area | One-line |
|---|---|---|---|
| H1 | High | Repeater | Whole page rebuilt at 25 Hz during playback; waveform aggregation, regex word-splitting and AppBar rebuilt every tick |
| H2 | High | AI Chat | Whole page rebuilt per streamed token; in-progress Markdown re-parsed per token; scroll animation restarted per token |
| M1 | Medium | Settings | Sampling sliders rebuild the whole page and write SQLite on every drag tick (no draft/debounce) |
| M2 | Medium | Settings | Model-download progress notifications rebuild the whole settings page per download chunk |
| M3 | Medium | Repeater | Progress/waveform seek persists lesson position to SQLite on every pointer event |
| M4 | Medium | Dictionary | Whole page rebuilt per AI-answer token |
| M5 | Medium | Collection | Whole clip list rebuilt on every player position event; `SelectableText` per card |
| M6 | Medium | Repeater | `WordExplanationSheet` can save a placeholder/partial meaning; save/remove have no in-flight guard or error handling |
| M7 | Medium | Theme/a11y | `textTertiary` = 2.57:1 contrast on white for meaningful 10–12 px labels; `error` ≈ 3.4:1 on `errorLight` |
| L1 | Low | Navigation | Dictionary "AI Translation" mode state is unreachable (dead `_dictionaryInitialTab`/`_focusDictionaryInput`) |
| L2 | Low | AI Chat | History sheet recreates its `FutureBuilder` future on every rebuild |
| L3 | Low | Lists | Missing keys in chat/collection/vocabulary list items |
| L4 | Low | Navigation | `MainScaffold.handleLessonDeleted` calls `setState` after `await` without `mounted` |
| L5 | Low | Navigation | Back-to-Home tab history pop does not unfocus the previous tab's field |
| L6 | Low | Study | `VocabularyCard` phonetic spacer is `SizedBox(width: 8)` inside a `Column` (zero gap) |
| L7 | Low | Study | `VocabularyController` scans the full list 4×/build and copies it per keystroke; `loadWords` has no generation guard |
| L8 | Low | Navigation/Theme | All 5 tabs are eagerly built/layed-out by `IndexedStack`; `AppTheme.lightTheme` rebuilds `ThemeData` on each access |

---

## 2. Findings

### H1 — Repeater screen rebuilds its entire page at the 40 ms playback tick

**Severity:** High (steady-state jank / wasted CPU on the primary practice screen)

**Location / trigger chain**

- `app/lib/core/audio/audio_service.dart:117-118` — display position is polled with `TimerPositionUpdater(interval: Duration(milliseconds: 40))`.
- `app/lib/core/audio/audio_service.dart:155-175` — every position sample calls `notifyListeners()` while playing.
- `app/lib/features/repeater/repeater_controller.dart:304-329` — `_onAudioServiceUpdate` forwards **every** audio notification: line 328 `notifyListeners()` unconditionally (only guarded by "is this lesson active").
- `app/lib/features/repeater/repeater_screen.dart:156-158` — the whole `Scaffold` is inside `ListenableBuilder(listenable: _controller)`; `repeater_screen.dart:282` then rebuilds `ListView(children: [...])`, including the `AppBar` (163-246), `ProgressScrubber` (405), `WaveformView` (413), `SegmentControls` (448), `TranscriptView` (464), `AiExplanationCard` (489).
- Per-rebuild work in the children:
  - `app/lib/features/repeater/widgets/waveform_view.dart:100-106` calls `windowBars(...)` on every build; `app/lib/core/audio/waveform_service.dart:90-95` returns a fresh `_bars.sublist(...)` (~161 `WaveformBar` objects allocated per tick, ≈4 000 objects/s).
  - `app/lib/features/repeater/widgets/transcript_view.dart:38-41,139-162` re-runs a whole-text `RegExp` and constructs **one `RegExp` per word** inside `_isWord` on every rebuild (≈20 regex compilations × 25 Hz).
  - `app/lib/features/repeater/repeater_controller.dart:71-73` — the `segments` getter allocates a filtered `toList()` on each access; the screen reads it twice per build (`repeater_screen.dart:337,418`).
- The same page is additionally rebuilt once per streamed AI-explanation token: `repeater_controller.dart:1327-1331`.

**Consequence:** while audio plays, the page build path runs 25×/s; scrolling the page, opening the word sheet, or generating an explanation competes with the same rebuilds. The widget tree (AppBar, ~160-bar aggregation, word `InkWell` chips, AI card, controls) is reconstructed each tick even though only the playhead/segment highlight changed. Layout/paint savings depend on Flutter's internal equality short-circuits, but build allocation and regex work are unconditional.

**Fix**

1. Split the notifier surface: keep lesson/cut/transcript state in `RepeaterController`, expose playback position as a separate `ValueNotifier<int>` (or a small `PlaybackTick` notifier) that only wraps `ProgressScrubber` + `WaveformView` (+ play/pause icon if desired). Do not notify the screen-level `ChangeNotifier` for position-only changes.
2. Add `RepaintBoundary` around the waveform plot and around each list section that changes independently (see §3).
3. Hoist the transcript tokenizer: `static final _partsRe = RegExp(...)`, `static final _wordRe = RegExp(...)`, and memoize `(text) -> parts` so tokenization runs only when the transcript text changes.
4. Cache `segments` per state version instead of filtering in a getter, or return the already-filtered list maintained on window updates.

**Verification:** code reading of the full chain; `flutter analyze` clean; existing widget tests for waveform geometry/transcript/controls pass. Exact frame-time impact needs a device profile (**needs verification**; structural 25 Hz full-page rebuild is certain).

---

### H2 — AI Chat rebuilds the whole page per streamed token and re-parses growing Markdown

**Severity:** High (jank during every AI answer)

**Location / trigger chain**

- `app/lib/features/ai_chat/ai_chat_screen.dart:305-307` — entire `Scaffold` (AppBar, message list, voice banner, composer) is inside `ListenableBuilder(listenable: _controller)`.
- `app/lib/features/ai_chat/ai_chat_controller.dart:341-352` (owned by another auditor; cited as trigger) — the stream loop does `_messages[index] = ... copyWith(content: accumulated)` + `notifyListeners()` for **every chunk**.
- `app/lib/features/ai_chat/widgets/chat_bubble.dart:83-101` — each assistant bubble renders `MarkdownBody(data: message.content, selectable: true, ...)`. `flutter_markdown_plus` re-parses Markdown in `didUpdateWidget` whenever `data` changes (`flutter_markdown_plus-1.0.12/lib/src/widget.dart:361-370`). Because the streaming message's `data` grows on every token, that message is fully re-parsed and its widget tree rebuilt on each token — quadratic in answer length.
- `chat_bubble.dart:87-93` — `MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(...)` is constructed inside `build()` for **every** bubble on **every** rebuild (~one `ThemeData` walk + ~20 style allocations + a deep `==` against the previous sheet from `style_sheet.dart:741`). It is equal across rebuilds, so it avoids re-parse of finished messages, but it is pure per-frame garbage.
- `app/lib/features/ai_chat/ai_chat_screen.dart:193-198` → `131-141` — every controller notification near the bottom schedules a post-frame `animateTo(..., 200 ms)`, so a streaming answer restarts a 200 ms scroll animation per token.
- `ai_chat_screen.dart:373-402` — message widgets are emitted without keys.

**Consequence:** during generation, every token costs: full-screen widget rebuild + one full Markdown parse of the growing answer + a new scroll animation. On a mid-range Android device this usually shows as micro-stutter and elevated battery while reading the answer, and it gets worse the longer the answer is.

**Fix**

1. While `isGenerating` for the last assistant message, render it as a plain `SelectableText` (or plain `Text`) and switch to `MarkdownBody` only when generation completes. This removes the per-token Markdown parse entirely.
2. Hoist the style sheet out of `ChatBubble.build`: build it once in `AiChatScreen` (or cache per `ThemeData` in a `static final Map` / `ThemeExtension`) and pass it down.
3. Give each bubble a `ValueKey(message.id)` and wrap it in `RepaintBoundary`; only the streaming bubble then needs to rebuild.
4. Coalesce token notifications (e.g., notify at most every 50–100 ms via a `Timer`/`ValueNotifier`, or batch chunks) and use `jumpTo(maxScrollExtent)` while streaming; only animate for user-initiated sends.

**Verification:** code reading + package source cited above; chat widget tests pass (selectable Markdown, draft/voice behaviour). Token-rate frame cost needs a profile (**needs verification**).

---

### M1 — Settings sampling sliders write to SQLite and rebuild the whole page on every drag tick

**Severity:** Medium (settings jank + write amplification; same class already fixed for the CPU-threads slider)

**Location / trigger**

- `app/lib/features/settings/settings_screen.dart:586-601` (Temperature), `604-618` (Top-P), `620-637` (Max Output Tokens): `Slider.onChanged` calls `_controller.updateAiGenerationSettings(_controller.generationSettings.copyWith(...))` directly, with no draft state and no `onChangeEnd` commit.
- `app/lib/features/settings/settings_controller.dart:169-174` → `app/lib/core/ai/ai_service.dart:330-334`: every tick assigns `_settings`, performs `jsonEncode(...)` and calls `saveSetting(...)` **unawaited** (one SQLite `INSERT OR REPLACE` per tick), then `notifyListeners()`.
- `app/lib/features/settings/settings_screen.dart:352-355,369-673`: the screen-level `ListenableBuilder` rebuilds the whole settings `ListView` (all model cards, runtime card, sliders) per tick.

**Consequence:** a one-second drag produces roughly 30–60 full settings-page rebuilds and 30–60 SQLite upserts/JSON encodes. This is exactly the pattern the codebase already avoids for CPU threads (`settings_screen.dart:1439-1462` uses `_draftThreads` + `onChangeEnd`), so the sampling sliders are an oversight rather than a design decision.

**Fix:** apply the same draft pattern: local `_draftTemperature/_draftTopP/_draftMaxTokens` updated in `onChanged` with `setState` (cheap, local), commit once in `onChangeEnd`; or debounce `updateAiGenerationSettings` ~300 ms and make `AiService.updateSettings` skip identical values. Keep slider values in local state so the screen-level notifier is not involved during the drag.

**Verification:** code reading; the existing test *"CPU thread drag reloads only once with its final value"* (`app/test/widget/settings_screen_test.dart`) confirms the intended pattern for threads only.

---

### M2 — Settings page rebuilds on every model-download progress callback

**Severity:** Medium

**Location / trigger**

- `app/lib/core/ai/model_manager.dart:594-607` — `onReceiveProgress` fires per received network chunk and calls `_updateItemProgress(...)`; `model_manager.dart:643-669` calls `notifyListeners()` for each update.
- `app/lib/features/settings/settings_controller.dart:116-120` forwards it; `settings_screen.dart:352-355` rebuilds the whole page (all model cards, runtime card, sampling section, About card).

**Consequence:** during a multi-hundred-MB model download the settings page rebuilds at chunk rate (potentially dozens of times per second) while the user scrolls or reads other settings. Only the downloading card's progress text/bar actually changes.

**Fix:** throttle `notifyListeners()` in `ModelManager` for progress (e.g., ≥100 ms / ≥0.5 % delta) or, UI-side, expose per-model `ValueNotifier<ModelProgress?>` and wrap only the `LinearProgressIndicator`/percentage text of that card in a `ValueListenableBuilder`. Do not rebuild the surrounding list per chunk.

**Verification:** code reading. Chunk rate is network/buffer dependent (**needs verification**).

---

### M3 — Every seek persists lesson position to SQLite (per pointer event)

**Severity:** Medium (DB churn while scrubbing; audio is a core flow)

**Location / trigger**

- `app/lib/features/repeater/widgets/progress_scrubber.dart:64-69` — `Slider.onChanged: (val) => onSeek(val.toInt())` with no `onChangeStart/onChangeEnd`; `onSeek` is `_controller.seekTo` (`repeater_screen.dart:408`).
- `app/lib/features/repeater/widgets/waveform_view.dart:425` — waveform seek drag also forwards `onSeek` on every `onHorizontalDragUpdate` (`waveform_view.dart:459-466`). Note the waveform *does* expose `onSeekStart`/`onSeekEnd` (`waveform_view.dart:426-427`, mapped to `audioService.beginScrub/endScrub`).
- `app/lib/features/repeater/repeater_controller.dart:838-843` — `seekTo` always calls `_persistPositionNow()`; `repeater_controller.dart:345-356` compares only against the last persisted position and otherwise issues `lessonRepo.updateLessonPosition(...)` (`app/lib/core/audio/lesson_repository.dart:112`, a SQLite `UPDATE`), unawaited.

**Consequence:** dragging the total-progress slider or scrubbing the waveform writes the lesson row to SQLite once per pointer-move event (typically 30–120 writes per drag) and schedules that many DB operations. It also persists transient mid-drag positions, so a kill during a drag stores an arbitrary intermediate position instead of the final one.

**Fix:** persist only on gesture end (the scrubber should gain `onChangeStart/onChangeEnd`; the waveform already has them), or debounce `_persistPositionNow` ~250–500 ms and flush on pause/tab switch. `seekTo` should accept `persist: false` for drag ticks and only persist the final value.

**Verification:** code reading; `flutter analyze` clean.

---

### M4 — Dictionary screen rebuilds whole page per AI-answer token

**Severity:** Medium

**Location / trigger**

- `app/lib/features/dictionary/dictionary_controller.dart:317-321` — streaming loop appends `_aiRawStreamingText` and calls `notifyListeners()` per chunk (controller is UI state for this screen).
- `app/lib/features/dictionary/dictionary_screen.dart:85-87` — whole `Scaffold` in `ListenableBuilder`; rebuilds the search field container, suggestions `ListView`, full `ListView` body (word header, tabs, `WordDetailCard`, AI card, `AiWordActionsSection`) per token.

**Consequence:** during "AI Answer"/"AI Translation" streaming the screen performs a full rebuild per token; the only changing text is one `Text` in the AI card.

**Fix:** extract the streaming text into its own widget listening to a dedicated `ValueNotifier<String>` (or keep `_aiRawStreamingText` out of the main notifier), throttle notifications, and stop rebuilding the offline `WordDetailCard` while generating.

**Verification:** code reading.

---

### M5 — Collection rebuilds the whole scroll view on each player position event

**Severity:** Medium

**Location / trigger**

- `app/lib/features/collection/collection_screen.dart:303-305` — the whole `CustomScrollView` is inside `ListenableBuilder(listenable: _playback)`.
- `app/lib/features/collection/collection_playback_controller.dart:52-58` — `onPositionChanged` updates `_position` and notifies (audioplayers default cadence; typically ~200 ms, i.e. ~5 Hz), and `onDurationChanged/onPlayerStateChanged` also notify.
- `collection_screen.dart:164-299` — `_clipCard` computes position/duration and builds `SelectableText` (290-295), a `Slider` (267-287) and a `Wrap` of buttons for every clip on each rebuild; `Slider.onChanged` also `setState`s (275-280), rebuilding all visible cards during a scrub.

**Consequence:** while playing a clip, every visible card is rebuilt ~5×/s, including `SelectableText` and per-card progress widgets. Only the active card changes. With several clips on screen this is avoidable work during playback.

**Fix:** keep list assembly in `setState`-driven state and wrap only the active card's position text/slider in `ListenableBuilder`/`AnimatedBuilder`; replace `SelectableText` with `Text` unless long-press selection is required (selectable text is materially heavier and creates its own gesture/selection state); add `RepaintBoundary` per card.

**Verification:** code reading; collection UI tests pass (playback/route/lifecycle behaviour).

---

### M6 — Word explanation sheet can persist a placeholder meaning; no in-flight guard, no error path

**Severity:** Medium (wrong data saved on a common word-tap → save flow)

**Location / trigger**

- `app/lib/features/repeater/widgets/word_explanation_sheet.dart:51-66` — `_loadWordInfo` sets `_isLoading = true` and only later resolves the offline entry.
- `word_explanation_sheet.dart:280` (bottom button) and `:204` (star) call `_toggleSave` regardless of `_isLoading`; `:93-128` has **no** `_isSaving` guard and no `try/catch`.
- `:106-120` builds the `VocabularyWord` with `definitionSnapshot: _entry?.definitions.isNotEmpty == true ? ... : 'Word from audio transcript'` and `translationSnapshot: ... : _aiTranslation` (which may be empty or a prefix of the still-streaming AI translation).

**Consequence:** tapping the star (or "Save to Vocabulary") immediately after opening the sheet commonly saves `"Word from audio transcript"`/an empty translation snapshot even though the offline entry (and AI translation) arrive milliseconds later; the star then shows saved and the sheet displays the real definition, so the user believes the full meaning was stored. Double-tapping fires two overlapping async saves/removes (the repository upserts by word, so no duplicate row, but the star can end in either state); a repository exception becomes an unhandled async error with no feedback.

**Fix:** disable both save affordances while `_isLoading` or `_isSaving`; add `_isSaving` guard + `try/catch` + snackbar; consider re-saving/updating the snapshot when the offline entry or AI translation completes if the user saved early (or at minimum store what the sheet currently shows only after load completes).

**Verification:** code reading (repository upsert semantics checked in `vocabulary_repository.dart:100-124`). A widget test reproducing the early-tap snapshot would confirm (**needs verification**, widget-testable with a delayed fake repository).

---

### M7 — Tertiary text fails contrast for meaningful small labels (accessibility)

**Severity:** Medium (accessibility, measurable)

**Location / evidence**

- `app/lib/core/theme/app_colors.dart:36` — `textTertiary = #94A3B8`. On `surface` white the WCAG contrast ratio is **≈2.57:1** (Fails AA for small text: 4.5:1; also fails the 3:1 large-text floor).
- `app/lib/core/theme/app_typography.dart:58-62` — `labelSmall` is 10 px and uses `textTertiary`; it is used for meaningful data, e.g. `app/lib/features/vocabulary/widgets/vocabulary_card.dart:146-149` ("Reviews: X • Interval: Yd"), `word_explanation_sheet` hint text, waveform timestamps (`waveform_view.dart:253-259`), and several "not loaded"/metadata labels.
- `app/lib/core/theme/app_colors.dart:24` — `error = #EF4444` on `errorLight = #FEF2F2` ≈ **3.44:1** (used for 12–13 px error text, e.g. `repeater_screen.dart:311-316`, `settings_screen.dart:417-420`).
- `app/lib/core/theme/app_theme.dart:83` — input hint style also uses `textTertiary`.

**Consequence:** users with low vision (and outdoors/low-brightness viewing) cannot reliably read metadata such as review intervals, timestamps and error notices. These are informational, not decorative.

**Fix:** darken `textTertiary` to at least `#64748B` (≈4.75:1 on white) or reserve it for disabled/decorative content; use `textSecondary` (`#64748B`, passes AA) for `labelSmall` data; darken `error` to e.g. `#DC2626` (≈4.9:1 on white) for text usage. Also consider raising `labelSmall` from 10 px to 11–12 px at 1.0 text scale.

**Verification:** contrast ratios computed from sRGB relative luminance per WCAG 2.x. No automated a11y test exists in the repo.

---

### L1 — Dictionary "AI Translation" navigation state is unreachable dead code

**Severity:** Low (dead state + deleted feature entry; easy to mis-wire later)

**Location / evidence**

- `app/lib/features/navigation/main_scaffold.dart:69-71` keeps `_dictionaryInitialTab` and `_focusDictionaryInput`; `main_scaffold.dart:125-134` sets them from `openDictionaryForWord(String word, {int selectedTab = 0})`.
- The only registrations of that callback are `main_scaffold.dart:319` (`onOpenDictionary: openDictionaryForWord`, typed `ValueChanged<String>`) and `:370` (`onOpenWordInDictionary`) — both always pass the default `selectedTab: 0`, and both call sites only pass a non-empty word (`home_screen.dart:66-73`, `vocabulary_screen.dart:124-135`).
- Therefore `initialTab == 1` and `focusOnNavigation == true` never occur in the app, so `dictionary_screen.dart:89-90` (`isTranslationMode`), `:97-98` (title "AI Translation"), `:171-172` (translation hint) and `:239-259` (translation empty state) are unreachable.
- History: commit `b21863e` ("Add Whisper benchmarks and dictionary management") removed the Home shortcuts that called `widget.onOpenDictionary('')` / `onOpenTranslation`; the navigation plumbing and screen branches were left behind. `app/test/widget/dictionary_layout_test.dart:33-65` still exercises the translation mode directly on `DictionaryScreen`, so tests do not catch the in-app unreachability.

**Consequence:** user-facing "AI Translation" entry is gone while the screen still supports it; the dead flags are a trap for future wiring (e.g., adding a shortcut and forgetting to reset the flag). Functionality is still reachable via Search → "AI Answer" tab, so severity is low.

**Fix:** either restore an explicit entry point (Home quick tool calling `openDictionaryForWord('', selectedTab: 1)` with focus) or delete `initialTab`/`focusOnNavigation` plumbing and the dead branches.

**Verification:** grep across `app/lib` for `selectedTab:`, `initialTab`, `focusOnNavigation`, `_targetDictionaryWord`; git history inspected.

---

### L2 — Chat history sheet recreates its history future on every rebuild

**Severity:** Low

**Location:** `app/lib/features/ai_chat/ai_chat_screen.dart:220-302`; specifically `:230-232` `FutureBuilder<List<ChatConversation>>(future: _controller.repository.list(), ...)` is created inside the `StatefulBuilder` builder. Every `refresh(() {})` (each delete) and every inherited-widget change builds a new `Future`, so the list flashes the spinner and re-queries instead of updating in place.

**Fix:** resolve the list once into local state when the sheet opens (or keep a single `Future` in a `StatefulBuilder` state variable and reuse it; refresh by awaiting `list()` and `setState`-ing the resolved list).

**Verification:** code reading.

---

### L3 — Missing keys in user-sized lists

**Severity:** Low

**Location:**

- `app/lib/features/ai_chat/ai_chat_screen.dart:373-402` — `ChatBubble` widgets built by `.map` without keys; deleting a message shifts indices and can carry `SelectableText`/`MarkdownBody` element state (selection, scroll) to the next message.
- `app/lib/features/collection/collection_screen.dart:364-368` — `_clipCard(...)` without keys; cards contain `Slider` (stateful) and `SelectableText`.
- `app/lib/features/vocabulary/vocabulary_screen.dart:254-267` — `VocabularyCard` without keys (stateless card today, but removal shifts stateful children).

**Consequence:** subtle state carry-over on delete/reorder (selection highlight/expansion attached to the wrong item); worse if cards later become stateful. Not currently a visible crash.

**Fix:** `ValueKey(message.id)` / `ValueKey(clip.id)` / `ValueKey(word.id)` on list items.

**Verification:** code reading.

---

### L4 — `MainScaffold.handleLessonDeleted` updates state after `await` without `mounted`

**Severity:** Low (root scaffold normally outlives the app, but the guard is missing)

**Location:** `app/lib/features/navigation/main_scaffold.dart:116-123` — `await _repeaterKey.currentState?.prepareLessonDeletion(lessonId);` then `setState(() => _activeLesson = null)`. No `if (!mounted) return;`. All other async UI paths in scope check `mounted` (heuristic scan found this as the only unguarded call site).

**Fix:** add the `mounted` guard after the `await`.

**Verification:** manual review + regex scan for `await` followed by `setState`/`ScaffoldMessenger`/`Navigator` without an intervening `mounted` check across the scoped directories.

---

### L5 — Back-to-Home tab pop does not unfocus the previous tab

**Severity:** Low

**Location:** `app/lib/features/navigation/main_scaffold.dart:279-301` — `_handleBack` pops the tab history and calls `_homeKey.currentState?.refresh()` when landing on Home, but unlike `switchToTab` (`main_scaffold.dart:99-114`, which calls `FocusManager.instance.primaryFocus?.unfocus()`) it never releases focus. A text field focused in Dictionary/Study (with the IME dismissed) remains focused while offstage in the `IndexedStack` after a hardware/keyboard back.

**Consequence:** hidden fields keep focus; hardware-keyboard input and accessibility focus can land on an offstage tab; inconsistent with the tab-bar path.

**Fix:** call `FocusManager.instance.primaryFocus?.unfocus()` at the start of `_handleBack` (same as `switchToTab`).

**Verification:** code reading.

---

### L6 — `VocabularyCard` phonetic spacer has no height

**Severity:** Low (cosmetic)

**Location:** `app/lib/features/vocabulary/widgets/vocabulary_card.dart:70-74` — inside a `Column`, `const SizedBox(width: 8)` separates the word and phonetic; a width-only SizedBox contributes zero vertical space, so the intended 8 px gap is missing.

**Fix:** `const SizedBox(height: 8)`.

**Verification:** code reading; layout tests do not assert this gap.

---

### L7 — Vocabulary filter/count work scales with the full list per rebuild/keystroke

**Severity:** Low

**Location:**

- `app/lib/features/vocabulary/vocabulary_controller.dart:16-26` — `dueCount`, `learningCount`, `masteredCount` each scan `_allWords` on every access; `vocabulary_screen.dart:195-204` reads all four counters on every build (four full scans + three extra filter builds).
- `vocabulary_controller.dart:58-92` — each keystroke does `List.from(_allWords)` plus a filter pass; `vocabulary_screen.dart:172` calls it on every character.
- `vocabulary_controller.dart:39-50` — `loadWords` has no generation/revision guard; overlapping loads (repo listener + manual reload) can apply out of order (last-write-wins on `_allWords`), and notification is guarded only by `_isDisposed`.

**Consequence:** fine for tens of entries; with several hundred–thousand saved phrases, typing in the filter box and every screen rebuild do O(4N) scans; stale loads are possible during rapid review/deletes.

**Fix:** cache the four counts on load/filter change (single pass), keep a precomputed lower-cased search key per word, and add a generation counter to `loadWords` (pattern already used in `DictionaryController`/`RepeaterController`).

**Verification:** code reading.

---

### L8 — Eager tab construction and `ThemeData` rebuilt per root build

**Severity:** Low (startup + layout on every MediaQuery change)

**Location:**

- `app/lib/features/navigation/main_scaffold.dart:311-377` — `IndexedStack` builds **and lays out** all five tabs at startup; keyboard opening/closing, rotation or text-scale change triggers a full layout pass of every tab (offstage tabs are laid out but not painted). Chat's `LayoutBuilder` and dictionary/vocabulary scroll views are included.
- `app/lib/core/theme/app_theme.dart:7-91` — `AppTheme.lightTheme` is a getter that constructs a full `ThemeData`; `app/lib/main.dart:118` calls it inside `MaterialApp`'s build, so any root rebuild creates a brand-new `ThemeData` identity, invalidating the whole inherited theme subtree (and Markdown style sheets that compare theme fields).
- Startup side effect: each tab's controller initialises on first build (Home lessons/recent searches, vocabulary list, collection clips, chat conversation load), i.e. several DB reads issued at launch.

**Consequence:** unnecessary startup reads and a full five-tab re-layout on every keyboard/inset change; the theme allocation is small but defeats const/identity optimisations.

**Fix:** cache the theme (`static final ThemeData _light = _buildLightTheme();`), and consider lazy tab construction (build a tab's subtree on first selection, keep it alive afterwards) or at least avoid rebuilding offstage tabs by moving per-tab `MediaQuery`-sensitive parts behind `LayoutBuilder`/`MediaQuery` consumers. This is a design trade-off because `IndexedStack` intentionally preserves tab state (verified working); mark as an optimisation, not a defect.

**Verification:** code reading; tab state preservation/navigation tests pass.

---

## 3. Rendering-performance section

No device profiling was performed (audit rules: no device tests). The following is the prioritised rendering headroom derived from code structure.

### 3.1 Highest-leverage changes (in order)

1. **Granular notifications per screen (H1, H2, M4, M5).** One screen-root `ListenableBuilder` per screen is the dominant pattern in all four heavy screens. Splitting position/progress/streaming state into small `ValueNotifier`s (or extracting leaf widgets) is the single largest win and is localised.
2. **Stop rebuilding offscreen/inactive sections.** Repeater rebuilds `AppBar` + transcript + AI card at 25 Hz; chat rebuilds all bubbles per token; settings rebuilds all cards per slider tick. Wrap static sections in `RepaintBoundary` + `const` leaves and only rebuild the changing leaf.
3. **Avoid per-frame garbage:** `windowBars(...).sublist` (161 objects/tick), `segments` filter `toList()` per access, per-word `RegExp` construction, per-bubble `MarkdownStyleSheet.fromTheme(...)` — all cacheable/hoistable.
4. **Streaming rendering strategy (H2, M4):** plain text while generating, Markdown only on completion; batch/throttle token notifications; do not animate scrolling per token.
5. **Gesture-end commit for values that persist or are expensive (M1, M3):** draft state + `onChangeEnd` (pattern already used for CPU threads and collection seek preview) instead of per-pointer-event persistence/DB writes.
6. **Throttle high-frequency model notifications (M2).** Download progress is a leaf concern; per-row `ValueListenableBuilder` or a 100 ms throttle removes whole-page rebuilds.
7. **Const/RepaintBoundary sweep:** waveform plot `CustomPaint` (`waveform_view.dart:470-476`) has no `RepaintBoundary` and no `isComplex/willChange` hints, so a sibling change repaints the whole page; the painter draws 160 lines per frame at 25 Hz, which is cheap in isolation and would be ideal inside a boundary. Add `RepaintBoundary(child: CustomPaint(painter: ..., isComplex: false, willChange: true))`.

### 3.2 Screen-by-screen rendering notes

| Screen | Current rebuild driver | What should rebuild | Notes |
|---|---|---|---|
| Repeater | `AudioService` position (40 ms) + controller tokens | playhead + waveform + position labels | 25 Hz full-page; biggest structural win |
| AI Chat | controller chunk notifications | last bubble only | Markdown re-parse per token; scroll animation churn |
| Dictionary | controller chunk notifications (AI) + suggestions | streaming answer text only | offline card need not rebuild |
| Settings | controller (AI settings, downloads) | slider value / one download row | per-tick DB write + full-page rebuild |
| Collection | player position (~5 Hz) | active card progress | `SelectableText` per card is heavy |
| Home/Study | list changes only | list items | fine; lazy slivers used |

### 3.3 List strategy and image costs

- User-sized collections already use lazy slivers/builders (`SliverList.builder` in Study, `SliverList.separated` in Collection, `ListView.builder` for chat history and dictionary manager). `ListView(children:)` is used only for bounded, screen-sized content (Settings sections, Repeater view, Dictionary result, Home). No unbounded `Column`-inside-`SingleChildScrollView` over user data was found.
- **No image-heavy UI in scope:** no `Image.asset`/memory/network decoding; only Material icons and gradients. Image-decoding headroom does not apply.
- `SelectableText` appears in Assistant chat bubbles, Collection cards, Vocabulary/word detail, and AI answer text. It is the heaviest text widget (selection controllers/gesture recognizers). Where selection is not required (Collection cards, transcript container), plain `Text` is cheaper; where it is required, wrapping per bubble in `RepaintBoundary` limits repaint.
- Accessibility tree cost is acceptable; controls have tooltips and tab buttons use explicit `Semantics(button/selected)`. The waveform `CustomPaint` has no semantics label (screen readers get the surrounding controls only) — low-priority a11y polish, not a performance issue.

---

## 4. Checked and found clean

These were actively reviewed and did **not** reveal a defect (so the Lead does not need to re-check them):

1. **Controller lifecycle / leaks.** All `TextEditingController`s (`dictionary_screen.dart:39`, `ai_chat_screen.dart:40`, `home_screen.dart:44`, `vocabulary_screen.dart:28`, `ai_word_actions.dart:23`), `FocusNode` (`dictionary_screen.dart:40`) and `ScrollController` (`ai_chat_screen.dart:41`) are fields disposed in `dispose`; none is created in `build`; `WordExplanationSheet`/`DictionaryController` stop TTS on dispose; `CollectionPlaybackController` cancels its player subscriptions and disposes the player. No UI-layer `Timer`/`StreamSubscription` leak found.
2. **Async safety.** Only one unguarded `setState` after `await` exists (`MainScaffold.handleLessonDeleted`, L4); all dialogs/snackbars/sheets check `mounted`/`context.mounted` (automated regex scan over the scoped directories).
3. **Keyboard insets.** Nested-Scaffold double-inset risk was verified against Flutter 3.47.2 `scaffold.dart:3034-3040`: the body's `MediaQuery` has bottom view insets removed when `resizeToAvoidBottomInset` is true, so the tab Chat/Dictionary/Vocabulary screens under `MainScaffold` do not double-subtract the IME. Passing tests: "composer and recording controls fit with keyboard and large text", "Study cards and empty filters fit 320dp with large text and keyboard", "Long sentence and keyboard suggestions fit a narrow phone", review screens with keyboard/system navigation.
4. **Back navigation & tab state.** `PopScope` + tab history works (`_handleBack` pops history, double-back exits); five tabs preserve state via `IndexedStack`; tests "MainScaffold renders navigation destinations and switches tabs" and the QA-documented physical-back scenarios pass. (Focus nuance in L5.)
5. **Lifecycle ownership.** Collection playback stops on tab change, covering route and app background without auto-resume; AI chat voice capture stops on tab/route/background (`didChangeDependencies`/`didChangeAppLifecycleState` + `setActive`); tests "switching tabs or covering the route stops microphone capture", "Collection stops on a covering route and on background", "Study keeps vocabulary search state and stops Collection on tab and parent navigation" pass.
6. **Waveform geometry/algorithm.** `windowBars` aggregates on the file's fixed time grid and returns stable members (`waveform_service.dart:55-96`); sub-second cut handles compute non-negative tap widths (`waveform_view.dart:278-288,373-408`); boundary previews stay frozen during drag. Tests "Scrolling retains the time and amplitude of every shared waveform bar", "20 second display preserves quiet peaks in 160 fixed time buckets", "Subsecond cut handles have independent touch targets", "Handles align with real bounds and dragging previews the same shaded bounds" pass.
7. **Settings layout at constrained width/large text.** 320 dp × text scale 2.0 model-card rendering has no overflow/`didExceedMaxLines` (`settings_screen_test.dart`); no horizontal-overflow-prone `Row` without `Expanded`/`Wrap` found in the settings cards.
8. **Dictionary manager.** `_busy` re-entrancy guard, `PopScope(canPop: !_busy)`, mounted-guarded error/snackbar paths, lazy `ListView.builder`.
9. **Dialog/sheet after dispose.** `_confirmDeleteModel`, `_exportBackup`, dictionary save snackbar, collection delete, vocabulary remove, chat history delete, and the word sheet all guard state updates; sheet routes are pushed without awaiting in ways that could use a dead context.
10. **No expensive non-UI work in build paths.** No JSON parse/encode, sorting of user datasets, I/O, or image decode occurs in `build`. The only heavyweight `build` work is the Markdown/streaming cases reported in H2/M4 and the waveform aggregation in H1.
11. **Settings ownership.** `SettingsScreen` disposes its controller only when it created it and never disposes the externally injected `ModelManager` (`settings_controller.dart:103-114,337-346`).
12. **Rendering hygiene that is present:** most static style objects are `const` (`AppTypography`, `AppColors`), `LinearProgressIndicator` uses bounded values, gradients are `const`, and lists over user data are lazy. Missing `const` in some leaf constructors exists but is not measurable without a profile, so it is not reported as a finding.

---

## 5. Verification appendix

```
cd app
flutter analyze
  -> Analyzing app... No issues found! (10.7 s)

flutter test test/widget/settings_screen_test.dart test/widget/repeater_screen_test.dart \
             test/widget/waveform_geometry_test.dart --concurrency=1
  -> All tests passed! (18 tests)

flutter test test/widget/chat_usability_test.dart test/widget/collection_ui_test.dart \
             test/widget/vocabulary_ui_test.dart test/widget/dictionary_layout_test.dart \
             test/widget/navigation_widget_test.dart test/widget/home_actions_test.dart --concurrency=1
  -> All tests passed! (31 tests)
```

Total: 49 targeted widget tests, 0 failures; static analysis clean. No files under `app/lib` or `app/test` were modified.

**Severity definitions used:** Critical = crash or visibly wrong state on a normal path; High = common-path bug or user-visible jank; Medium = edge case or measurable slowdown on a regular flow; Low = polish/dead code/a11y nuance.
