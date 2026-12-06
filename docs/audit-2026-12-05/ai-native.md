# JLexa AI / native layer audit (`ai-native`)

Scope: `app/lib/core/ai/**` (18 files), `app/lib/features/settings/{settings_controller,backend_benchmark_controller,speech_benchmark_controller,backend_benchmark_screen,speech_benchmark_screen}.dart`, Android Kotlin bridges (`LlamaBridge.kt`, `WhisperBridge.kt`, `SafStorageBridge.kt`, `BackendPlugins.kt`, `PluginProbeService.kt`, `MainActivity.kt`), `app/android/app/src/main/cpp/jlexa_jni.cpp`, and the plugin contracts under `native/plugin/` + the bundled adapters they load (`native/bindings/jlexa_llama_bridge.cpp`, `jlexa_whisper_bridge.cpp`).

Method: source reading of every in-scope file; cross-checked Dart ↔ MethodChannel ↔ JNI ↔ plugin host; reviewed `native/plugin/README.md` and `SPEECH.md` contracts; ran `flutter analyze` (from `app/`, **No issues found**) and the allowed targeted unit tests (12 files, **94 passed, 0 failed**). No device/emulator tests were attempted (out of scope). All results are static verification unless marked otherwise.

Baseline: `git log -10` head `b0fe95e`. No application source or test was modified.

---

## 1. Executive summary

The AI/model/native layer is unusually defensive for a mobile app: JNI exception handling and local-frame management are consistently present, request ownership and cancellation are tested, plugin probing is process-isolated, downloads use exact-size validation and HTTP Range resume, and backend rollback is transactional. The main risks are not "raw crashes" but **state-machine correctness across the Dart ↔ Kotlin boundary** and **startup work done before the first frame**.

Top findings:

1. **H-1 (High)** A model-switch attempt while a generation is running is rejected by Kotlin as `BUSY`, but Dart resets the engine's loaded state anyway. Native keeps the old model loaded and streaming, while Dart reports "no model loaded". The rollback reload is then rejected for the same reason. Result: AI is unusable until the user reloads a model (or restarts), and the error text can claim the previous model was restored when it was not.
2. **H-2 (High, performance)** Every cold launch performs the full LLM + Whisper restoration (native model load of hundreds of MB to >1 GB, Vulkan/OpenCL device probing, SAF folder restore and model-folder scans) **before `runApp`**. `main` awaits `AiService.initialize()` and `ModelManager.initialize()`, so the launch window is held until all native restoration completes, with no progress UI.
3. **M-1 (Medium)** `NativeLlamaEngine.unload()` does not wait for the coordinator's terminal event and swallows the Kotlin `BUSY` error. Pressing Unload while a generation is finishing often reports success without unloading; the active-runtime card is cleared while the model list still shows `LOADED`.
4. **M-3 (Medium)** Resumable SAF downloads are size-checked but never digest-checked; `DownloadableModel.sha256` is dead. A short/truncated response can be reported as `done`, and the finalize step then deletes the partial file instead of resuming it.
5. **M-2 (Medium)** If the native `startGeneration` channel call fails (e.g. `BUSY` from a concurrent native mutation), `LlamaRequestCoordinator` correctly errors the stream but never calls back into `NativeLlamaEngine`, which is left in `AiModelState.generating` until a successful load/unload.

Severity counts: **Critical 0, High 2, Medium 11, Low 9**.

---

## 2. Severity table

| ID | Sev | Area | Finding in one line |
|---|---|---|---|
| H-1 | High | model switch / generation race | `BUSY` load failure resets Dart loaded state while native keeps the old model; rollback also fails. |
| H-2 | High | startup perf | Full native model restoration + SAF scans awaited before the first frame. |
| M-1 | Medium | unload / cancellation ownership | `unload()` returns success while native model stays loaded (BUSY swallowed). |
| M-2 | Medium | failed generation start | Coordinator error path leaves `NativeLlamaEngine.state == generating` forever. |
| M-3 | Medium | download integrity / resume | No SHA-256; `done` not validated against length; short response deletes resume data. |
| M-4 | Medium | benchmark methodology | Single sequential run, no warm-up, plugin rows always last; UI presents rates as comparable. |
| M-5 | Medium | speech benchmark cancel | Per-sample `nativeResetCancellation()` can erase an in-flight Stop, delaying cancellation. |
| M-6 | Medium | plugin lifecycle / startup | Every plugin selection re-spawns the 18 s probe; a hung saved plugin blocks startup up to 20 s. |
| M-7 | Medium | refresh stampede (perf) | Every `AiService` notification starts a full 2-folder SAF scan; no single-flight/coalescing. |
| M-8 | Medium | SAF finalize (perf/data) | Rename-fallback copies the whole model with no progress after the UI already shows 100 %; old final is deleted before commit. |
| M-9 | Medium | storage folder switch | New SAF tree is persisted before model unload/scan; failures leave a half-switched state with no rollback. |
| M-10 | Medium | startup memory | Whisper model is always loaded at launch (150–600 MB resident) even if the user never transcribes. |
| M-11 | Medium | startup race | `ModelManager.initialize()` runs twice on every launch (constructor + `main`). |
| L-1 | Low | streaming perf | Per-token JNI string construction + main-thread EventChannel hop; no token batching. |
| L-2 | Low | event queue | `LlamaBridge.pendingEvents` grows without bound while no EventChannel sink is attached. |
| L-3 | Low | dispose gaps | `AiService` owns engines but never disposes them; coordinator dispose does not cancel native work. |
| L-4 | Low | download dedupe | A second concurrent `downloadModel()` caller gets success even when the first attempt failed. |
| L-5 | Low | startup diagnostics | `AiService.initialize()` swallows top-level errors with no message; duplicate plugin refreshes. |
| L-6 | Low | dead code | Unused finalize/import/storage helpers keep Android-inconsistent paths alive (`sha256`, `importLocalFile`). |
| L-7 | Low | SAF permissions | Persisted tree permissions are taken on every folder change but never released. |
| L-8 | Low | error masking | `getAvailableBackends`/`getActiveBackendInfo` swallow errors and report CPU defaults. |
| L-9 | Low | prompt building | Both chat messages and a fully concatenated prompt string are built; native ignores the latter. |

---

## 3. Findings

### H-1 — Model switch during an active generation desynchronizes Dart and native state
**Severity:** High
**Location:** `app/lib/core/ai/native_ai_bridge.dart:115-149` (state reset on any load error), `app/lib/core/ai/model_manager.dart:692-717` (rollback), `app/android/app/src/main/kotlin/com/example/local_ai_app/LlamaBridge.kt:266-269` (`BUSY`), `app/lib/features/settings/settings_controller.dart:24-27` and `app/lib/features/settings/settings_screen.dart:833-849` (button enabled while generating).

**Evidence / trigger**
- `NativeLlamaEngine.loadModel()` sets `_state = loading`, calls Kotlin, and in its generic `catch` unconditionally does `_isLoaded = false; _loadedModelPath = null; _state = error` (lines 144-149). It does not distinguish "native never had a loaded model" from "native is still running/loaded".
- Kotlin rejects `loadModel` before any native call with `result.error("BUSY", ...)` when `isGenerating.get()` is true (`LlamaBridge.kt:266-269`).
- `ModelManager.loadModel()` captures `previousLoadedPath` and, on failure, calls `aiService.loadLlmModel(previousLoadedPath)` (`model_manager.dart:698-717`). Because the generation is still running, that reload is rejected with `BUSY` again, so the rollback also fails and `_modelErrors` says "Also failed to restore previous model".
- The Settings "Use" button is enabled while a chat generation runs: `SettingsController.isLoading` is `_isProcessing || aiService.isUpdatingBackend || !modelManager.isInitialized` (`settings_controller.dart:24-27`) and does **not** include `aiService.isGenerating`; the model-card button only checks `_controller.isLoading` (`settings_screen.dart:833-849`). Generation runs while the user navigates to Settings, so this is a normal interaction path.

**Consequence:** Native keeps model A loaded and finishes generation; Dart has `isLoaded == false`, `loadedModelPath == null`, empty active-backend info. All subsequent `AiService.start*` calls return `AiModelNotLoadedException` until the user taps "Use" on model A again (after the generation ends) or restarts. The message may additionally claim the previous model was restored.

**Fix:** Pre-check ownership before touching state: if `_coordinator.activeRequest != null` (or `state == generating`), throw `AiBusyException` from `NativeLlamaEngine.loadModel`/`AiService.loadLlmModel` without changing `_isLoaded`/`_state`/`_loadedModelPath`. On genuine load failure, only clear state after the native model was actually replaced (Kotlin can return the effective loaded state, or the engine can query `isModelLoaded`). Mirror the same guard in `ModelManager.loadModel` so rollback is never attempted for a request that never started.

**Verification:** Code trace above; `flutter analyze` clean; existing model-manager tests only simulate load failures with a mock engine that correctly mutates its own state, so this path is untested (`app/test/unit/model_manager_test.dart:20-49`).

---

### H-2 — Cold start blocks the first frame on full AI restoration
**Severity:** High (performance)
**Location:** `app/lib/main.dart:64-90` (`await aiService.initialize()` line 70, `await modelManager.initialize()` line 78, `runApp` line 80), `app/lib/core/ai/ai_service.dart:143-199` (plugin info, backend enumeration, awaited LLM load 160-178, awaited Whisper load 184-197), `app/lib/core/ai/model_manager.dart:149-157` (SAF restore, stale-part scan, folder scans).

**Evidence / trigger**
- `main()` is `async` and does not call `runApp` until both initializers complete. The awaited AI work includes:
  - `AppDatabase` open/query (`ai_service.dart:98-102`);
  - `refreshPluginInfo()` → Kotlin `plugins.initialize()` (SharedPreferences, ELF validation, possibly a 20 s probe of a saved plugin — see M-6);
  - `getAvailableBackends()` → JNI device enumeration including Vulkan/OpenCL probing (`ai_service.dart:147`, `jlexa_llama_bridge.cpp:185-255`);
  - `llmEngine.loadModel(_configuredLlmPath)` — the full native model load, which is the dominant cost for a 0.5–3 B GGUF (`ai_service.dart:163-169`);
  - `speechEngine.loadModel(...)` (`ai_service.dart:188`);
  - then `ModelManager.initialize()` → SAF permission/root-document checks on the platform thread, 7-day stale-part scan of both model folders, and two full `listModelFiles` scans (`model_manager.dart:149-157`, `SafStorageBridge.kt:127-164, 531-559`).

**Consequence:** Time to first Flutter frame includes model mmap/GPU init and provider I/O. On the tested devices (per repo logs) a 1.5–3 B model is loaded at start; this is multi-second. The Android launch window (splash theme) is shown the whole time with no progress indication; on slow storage the input-dispatch ANR window is a real risk while users tap the splash. It also wastes work when the user opens a non-AI tab.

**Fix:** Call `runApp` first (the shell already has `AiServiceInitState.initializing` and restoration-warning fields), then run `aiService.initialize()`/`modelManager.initialize()` after the first frame (or in `addPostFrameCallback`/a bootstrap controller), showing existing "loading/restoring" UI. At minimum, split restoration: open DB + enumerate backends + SAF restore quickly, and defer the native model loads until after the first frame. Keep independent LLM/Whisper restoration error isolation that already exists.

**Verification:** Code order verified in `main.dart`; no on-device timing measured (device tests not allowed). Exact milliseconds are estimates.

---

### M-1 — `unload()` reports success while the native model stays loaded
**Severity:** Medium
**Location:** `app/lib/core/ai/native_ai_bridge.dart:363-376`, `app/lib/core/ai/llama_request_coordinator.dart:170-178`, `app/android/app/src/main/kotlin/com/example/local_ai_app/LlamaBridge.kt:329-333`; UI: `app/lib/features/settings/settings_screen.dart:866-875`, `app/lib/features/settings/settings_controller.dart:24-27`.

**Evidence / trigger:** `NativeLlamaEngine.unload()` does `await cancel()` then `await _channel.invokeMethod('unloadModel')` inside a `try` with `catch (_) {}`. `cancel()` → `coordinator.cancelAll()` only *invokes* `cancelGeneration` and returns; it does not await the native `cancelled` terminal event. `cancelGeneration` sets the native cancel flag and returns immediately (`LlamaBridge.kt:419-427`), while Kotlin `unloadModel` checks `isGenerating.get()` and returns `BUSY` until `onComplete` runs (`LlamaBridge.kt:329-333`). That `PlatformException` is swallowed, so the method completes with `_isLoaded` unchanged. The Settings Unload button is disabled only by `_controller.isLoading`, not by `isGenerating` (`settings_screen.dart:866-875`, `controller.isLoading` definition at `settings_controller.dart:24-27`), so this is reachable while an answer is streaming.

**Consequence:** The user taps Unload during/just after generation; the request appears to succeed but the native model/context remains resident (`llama_model`/`llama_context` memory is not freed), `AiService.unloadLlmModel()` still clears `_loadedLlamaRuntimeSettings` and `_activeBackendInfo`, and `_syncModelStates()` re-renders the model row as `LOADED` from `llmEngine.isLoaded == true`. The same silent failure can leave the old model loaded during `ModelManager.changeStorageFolder()`'s "safety unload" (`model_manager.dart:190-208`).

**Fix:** Have `unload()` await `activeRequest.done` (or a new `coordinator.cancelAndWait`) before invoking native `unloadModel`, and do not swallow `BUSY`: retry after terminal or surface `AiBusyException`. Alternatively give Kotlin `unloadModel` a queued "unload after generation" mode. Also disable the Unload action while `aiService.isGenerating`.

**Verification:** Code trace; `native_whisper_ownership_test.dart` covers the equivalent Whisper ordering ("model unload waits for terminal work"), but there is no Llama counterpart test.

---

### M-2 — A failed generation start leaves `state == generating` permanently
**Severity:** Medium
**Location:** `app/lib/core/ai/native_ai_bridge.dart:323-337` (sets `_state = generating` before the channel call), `app/lib/core/ai/llama_request_coordinator.dart:180-203` (error path), `app/lib/core/ai/native_ai_bridge.dart:85-91` (`_updateState`), `app/lib/core/ai/ai_service.dart:73` (`isGenerating`).

**Evidence / trigger:** `_startNativeGeneration()` sets `_state = AiModelState.generating` and then awaits `startGeneration`. If the invoke throws (Kotlin `BUSY` when `isMutating` is set by a concurrent model load/plugin select, `NATIVE_LIBRARY_UNAVAILABLE`, `PLUGIN_ERROR` from `plugins.initialize()`), `LlamaRequestCoordinator._startNative` catches it, errors/closes the consumer stream and completes `done`, but **never notifies the engine to recompute `state`**. `_updateState` is only invoked from EventChannel terminal events and from explicit load/benchmark paths.

**Consequence:** `AiService.isGenerating` stays `true`, so `_checkBackendMutation()` permanently throws "Wait for the current AI operation to finish" for backend import/select/delete, runtime-setting changes and benchmark runs until a successful model (re)load or `unload()`. The consumer sees an error, so the user has no idea why Settings is now stuck.

**Fix:** Add an `onTerminal`/`onStartFailed` callback from the coordinator (or call `_updateState()` in the coordinator error branch), and have `_startNativeGeneration` reset `_state` on throw. Add a unit test with a failing `startGeneration` mock.

**Verification:** Code trace. Reachability of the BUSY branch from UI is narrow (most UI is disabled while a native mutation runs) — marked *needs verification* for exact user path; the state-machine defect is unambiguous.

---

### M-3 — Resumable downloads have no integrity check; premature EOF is treated as success and destroys resume data
**Severity:** Medium
**Location:** `app/lib/core/ai/model_catalog.dart:43,60,80` (`sha256` never populated), `app/lib/core/ai/model_storage_backend.dart:547-620` (SAF download completer), `app/android/app/src/main/kotlin/com/example/local_ai_app/SafStorageBridge.kt:283-327` (Range resume, no Content-Range check), `SafStorageBridge.kt:380-387` (posts `done` without comparing received/expected), `SafStorageBridge.kt:444-453` (size mismatch deletes `.part`).

**Evidence / trigger**
- None of the curated `DownloadableModel`s pass `sha256`, and no code path computes or compares a model digest (only `user_data_storage`, `lesson_repository` and `collection_repository` hash). Model acceptance is exact byte size only (`SafStorageBridge.kt:450-453`, `model_storage_backend.dart:285-294`). Whole-file-size validation cannot detect corruption inside a model.
- Resume: `prepareDownloadPart` deliberately keeps a previous `.part` (`SafStorageBridge.kt:242-247`), but the client appends whatever the server returns for `Range: bytes=N-` without verifying the response's `Content-Range` start (`SafStorageBridge.kt:291-323`). A provider/CDN that returns a 206 for a different range, or a `.part` left from a different upstream revision, can produce a same-size but wrong file.
- A download whose stream closes early (`read() == -1`, e.g. close-delimited HTTP/1.0 behind a proxy) is posted as `type: "done"` (`SafStorageBridge.kt:380-387`); the Dart completer treats `done` as success (`model_storage_backend.dart:588-589`), then `finalizeDownload` sees the size mismatch and **deletes** the partial (`SafStorageBridge.kt:450-453`) instead of keeping it for resume. The user silently restarts from 0 next attempt.

**Consequence:** A corrupted-but-right-size model is accepted as downloaded and fails at native load (the app then shows a model row as downloaded; there is no way to distinguish corruption). Truncation loses resumable progress. Both are exactly the failure classes the download code was hardened for.

**Fix (also the performance-correct approach):** Populate catalog SHA-256 values and compute the digest **incrementally in the native download loop** (or `HashingSink` in Dart) so no second full read of 0.5–2 GB is required; verify in finalize, delete/keep-on-mismatch as appropriate. Compare `bytesReceived` to `expectedSizeBytes` before posting `done`, and validate `Content-Range` on 206. Keep `.part` when the only problem is truncation.

**Verification:** Code trace. Download/resume behavior covered by `android_saf_model_storage_backend_test.dart`/`model_storage_test.dart` only at the Dart mock level (size logic), not digest or short-EOF behavior.

---

### M-4 — Benchmark methodology biases: single run, ordered rows, no warm-up
**Severity:** Medium
**Location:** `app/android/app/src/main/kotlin/com/example/local_ai_app/LlamaBridge.kt:433-520` (rows run sequentially in selection order, one measurement each), `app/lib/features/settings/settings_screen.dart:289-301` (built-in backends first, imported plugins appended last), `native/plugin/README.md:88-99` (documents "single measurement ... without a warm-up; clocks, temperature and first-run kernel preparation can affect the numbers"), `app/lib/features/settings/backend_benchmark_screen.dart` and `backend_benchmark_controller.dart` (no caveat in the UI; values shown as a comparison table).

**Evidence / trigger:** Each selected backend reloads the model and performs one deterministic 100-source-token translation; rates are native `prefill_us`/`decode_us` measured correctly (see clean list). Because rows run one after another with no warm-up or repetition and the plugin rows are always appended after the built-in GPU/CPU rows, later rows are measured under higher thermal load and different page-cache/clock state. The UI presents the resulting tok/s side by side without the README's caveat. The controller also persists `DateTime.now()` completion time for history and will show stale rows as if comparable.

**Consequence:** Users compare built-in Vulkan/CPU against an imported Snapdragon plugin (a core feature of this release) using numbers whose ordering effect can exceed the real optimization delta in thermal-throttled conditions. The previously reported 3.86x/1.74x gains came from controlled native harness runs, not this UI, so the app's displayed comparison is not the same measurement.

**Fix:** Run a short warm-up (e.g. 20 decode tokens) before each measured run, or run each backend twice and report the better/median; randomize or alternate row order across runs; display "single-run, no warm-up, order-dependent" in the screen; optionally normalize prompt/instruction tokens (show both source and prompt counts, already partially done in the details dialog).

**Verification:** Code reading + contract documentation.

---

### M-5 — Whisper benchmark Stop can be erased by the per-sample cancellation reset
**Severity:** Medium
**Location:** `app/android/app/src/main/kotlin/com/example/local_ai_app/WhisperBridge.kt:544-573` (loop) and `166-171` (`stopBenchmark`), `app/lib/core/ai/native_ai_bridge.dart:449-453`.

**Evidence / trigger:** In `runSpeechBenchmark`, before every sample the loop calls `nativeResetCancellation()` and then checks `isCancelled` (`WhisperBridge.kt:555-557`). `stopBenchmark` sets `isCancelled = true` and calls `nativeCancel()` on the platform thread. If Stop arrives between the reset and the next `nativeTranscribe` call, the reset has already cleared the native flag and the check may read `false`; the full sample inference (short/long fixture, up to seconds on CPU) then completes before the cancellation is observed. The Llama benchmark avoids the same problem by resetting cancellation only once at the start and again during restoration (`LlamaBridge.kt:447-448, 528`).

**Consequence:** "Stopping…" can appear stuck for one sample duration; in the worst case a long-sample row is measured and recorded as cancelled. It also weakens the appearance of responsive cancellation, which this codebase otherwise treats carefully.

**Fix:** Check `isCancelled` *after* `nativeResetCancellation()` and immediately `nativeCancel()`/return if set (this check exists but is racy because Stop doesn't hold a lock); better, make `resetCancellation` refuse to clear a latched stop from the current request generation, or serialize stop/reset through a single monitor guarded by a request epoch.

**Verification:** Code trace; no device stop-latency measured.

---

### M-6 — Every plugin selection re-runs the 18 s probe; a hung saved plugin blocks startup up to 20 s
**Severity:** Medium (performance / startup robustness)
**Location:** `app/android/app/src/main/kotlin/com/example/local_ai_app/BackendPlugins.kt:119-126` (probe on select when `persist`), `217-245` (probe: bind + 20 s timeout), `60-88` (initialize under a mutex), `app/android/app/src/main/kotlin/com/example/local_ai_app/LlamaBridge.kt:181-188` (plugins.initialize before every dispatch), `app/lib/core/ai/ai_service.dart:143-147`.

**Evidence / trigger:** `selectPlugin(id, persist=true)` calls `probe(file.absolutePath)` on every user backend switch, which binds the non-exported probe service, copies/loads the plugin in a new process, and waits up to 20 s (default `withTimeout(20000)`), even though the same plugin was probed at import time. Worse, `initialize()` runs `probe(path)` while holding the catalog mutex for the previously selected plugin; `AiService.initialize()` awaits `getAvailableBackends()`, whose Kotlin dispatch first performs `plugins.initialize()` (`LlamaBridge.kt:181-188`). A plugin that hangs on `create()` therefore delays the entire app startup by up to 20 s before falling back to built-in (marker fallback only covers crashes, not hangs).

**Consequence:** Backend switching has an avoidable 1–2 s (or worse) latency and can spawn a process each time; startup time depends on third-party plugin behavior.

**Fix:** Cache successful probe results (plugin SHA/file metadata + validated metadata) and skip re-probing on select; probe only on import or when the file/metadata changed. Bound startup probing with a shorter "already probed at import" path, and optionally perform plugin activation after the first frame (see H-2). For a selected plugin that previously probed, use `selectNative` directly under the crash marker.

**Verification:** Code trace; README/SPEECH claim probe on import, but selection path also probes (contract vs implementation drift).

---

### M-7 — `refreshModels()` stampede: a full SAF scan on every `AiService` notification
**Severity:** Medium (performance)
**Location:** `app/lib/core/ai/model_manager.dart:145-147`, `547-549` (`_syncModelStates` → unawaited `refreshModels`), `228-247` (two folder listings + selected-model metadata), `app/lib/core/ai/ai_service.dart:143, 180, 182, 199, 342, 350, 431` (frequent `notifyListeners`).

**Evidence / trigger:** `ModelManager` subscribes to `AiService`; every notification schedules `refreshModels().then(notifyListeners)`. `refreshModels` performs two SAF `listModelFiles` calls (each enumerating the directory and querying each file's size/last-modified) plus `getModelFileInfo` for configured/loaded paths that are not in the listing. `AiService` notifies on settings save, every plugin refresh, model load/unload, benchmark finish, etc. `SettingsScreen.initState` alone triggers three notifications (`_controller.refreshModels()` plus two plugin refreshes, `settings_screen.dart:81-83`), and a backend switch triggers several more while unloading/loading. There is no single-flight, debounce, or dirty-check; only the final assignment is revision-guarded (`model_manager.dart:229,248`).

**Consequence:** Duplicate folder scans and platform-channel round-trips on the model-management hot path (worse on large folders/providers), visible as jank in Settings and slower load/switch transitions.

**Fix:** Coalesce refreshes (schedule on microtask/idle, drop if one is running and mark dirty), add a single-flight future, and skip re-scanning when nothing changed (or use `_inventoryRevision` bumped only on download/delete/folder change instead of every AiService event).

**Verification:** Code trace; no provider/cold-cache timing measured.

---

### M-8 — SAF rename-fallback copies a multi-hundred-MB model with no progress, after the UI already reports 100 %
**Severity:** Medium (performance/UX, edge data safety)
**Location:** `app/android/app/src/main/kotlin/com/example/local_ai_app/SafStorageBridge.kt:460-495`, `app/lib/core/ai/model_manager.dart:613-618` (finalize is awaited with no progress callback).

**Evidence / trigger:** If `DocumentFile.renameTo` fails (providers that do not implement rename), finalize falls back to `openInputStream(part).copyTo(openOutputStream(final), 256 KiB)`. During this stage no `progress` events are emitted; Dart's `onProgress` already reached 100 % in `download()` and the row stays in `downloading` until finalize resolves. For a 1.1 GB Qwen model this is an additional full read+write pass (and the provider copy is unbuffered by the channel). It also deletes the existing final file before attempting the rename/copy (`SafStorageBridge.kt:460-461`), so if the provider fails both paths after validation (e.g., no free space), the previous working model is gone; the `.part` is retained, so retry is possible, but only after freeing space.

**Consequence:** The download appears finished while the app is still copying for many seconds (potential user retry/cancel confusion), and a failed finalize can temporarily lose the previously installed model.

**Fix:** Emit finalize progress (bytes copied / total) and keep the UI in a "Finalizing…" state; prefer create-new + atomic swap semantics where the provider supports it, and only delete the old final after the new file is fully written/validated.

**Verification:** Code trace; provider-specific rename behavior not device-tested (documented provider fallback in repo logs).

---

### M-9 — Storage-folder switch persists the new tree before validating/models unload; no rollback
**Severity:** Medium
**Location:** `app/lib/core/ai/model_manager.dart:174-217`, `app/android/app/src/main/kotlin/com/example/local_ai_app/SafStorageBridge.kt:63-96` (native prefs written in `handleActivityResult`), `app/lib/core/ai/model_storage_backend.dart:439-453` (Dart state updated on success).

**Evidence / trigger:** `changeStorageFolder()` calls `storage.chooseBaseFolder()` first, which persists the new tree URI in SharedPreferences and creates `llm/`/`whisper/` before returning. Only then does Dart list the new folder, unload models that are absent, clean stale parts and refresh. If `listModelFiles` throws (provider transient error), or an unload throws, `SettingsController` catches and shows "Failed to change storage folder", but the native folder has already changed and Dart `_treeUri` is new; `refreshModels` was not run, so the UI still shows the old inventory while the backend now points at the new tree. There is no attempt to restore the previous tree URI.

**Consequence:** Inconsistent state after a failed folder switch (UI says failed, persistence says succeeded); next launch scans the new folder and may mark previously loaded models as outside the folder.

**Fix:** Make the switch transactional: validate/list the candidate tree before persisting (or persist a pending URI and commit only after a successful refresh/unload), and on failure restore the previous tree URI + permissions.

**Verification:** Code trace; no UI test covers a failing `listModelFiles` during switch.

---

### M-10 — Whisper model is always restored (and kept resident) at launch
**Severity:** Medium (performance/memory)
**Location:** `app/lib/core/ai/ai_service.dart:184-197`, `app/lib/core/ai/native_ai_bridge.dart:498-523` (native load), `app/lib/core/ai/model_catalog.dart:104-107, 168-171` (memory hints 150–600 MB).

**Evidence / trigger:** `AiService.initialize()` unconditionally loads the saved Whisper model before the first frame (H-2) and never unloads it; the engine is only unloaded by an explicit Settings action. Whisper CPU context for Tiny/Base/Small is ~150–600 MB per the catalog hints. Transcription is only invoked from Listening/voice flows.

**Consequence:** Startup time and steady-state RAM include the speech model even when the user only reads the dictionary/chat. Combined with LLM resident memory this pushes low-RAM devices toward LMK pressure.

**Fix:** Load Whisper lazily on first transcription (or on entering Listening/voice) with a small "loading speech model" state; keep the existing error isolation. If preloading is desired for offline readiness, make it opt-in/low-priority after first frame.

**Verification:** Code trace (no memory measurement on device).

---

### M-11 — `ModelManager.initialize()` runs twice on every launch
**Severity:** Medium
**Location:** `app/lib/core/ai/model_manager.dart:136-143` (constructor calls `initialize()` unawaited), `149-157`, `app/lib/main.dart:73-78` (`await modelManager.initialize()`).

**Evidence / trigger:** The `ModelManager` constructor starts `initialize()` and `main()` immediately awaits a *second* `initialize()`. There is no re-entrancy guard or cached future. Both runs execute `restorePersistedFolderAccess()`, `cleanStalePartFiles()`, two `listModelFiles` scans and `notifyListeners()`; the constructor's future is also unhandled (no `catchError`), so a storage exception there is only an uncaught async error.

**Consequence:** Duplicated startup SAF IPC/scan work (arguably doubling the model-manager part of H-2), duplicate notifications, and a race window where `isInitialized` can become true while the other initialization is still running. Tests call `initialize()` again on top of the constructor call, which masks the duplication.

**Fix:** Store `Future<void>? _initialization` and return it on repeat calls (or remove the call from `main()` and await the constructor-created future). Add `catchError` for the unawaited start.

**Verification:** Code trace; confirmed the constructor's unawaited call (line 142) and `main.dart:78`; existing tests call `initialize()` explicitly but never assert single execution.

---

### L-1 — Per-token JNI string construction and main-thread EventChannel hop
**Severity:** Low (performance headroom)
**Location:** `app/android/app/src/main/cpp/jlexa_jni.cpp:16-56` and `646-658`; `app/android/app/src/main/kotlin/com/example/local_ai_app/LlamaBridge.kt:100-113, 162-173`.

**Evidence:** For every streamed token the native callback runs `PushLocalFrame`, `makeJavaStringFromUtf8` (which does `FindClass("java/lang/String")`, `NewByteArray`, `SetByteArrayRegion`, `NewObject` with a UTF-8 charset name) and `CallVoidMethod`; Kotlin then allocates a `mapOf`, posts to the main `Handler`, and the EventChannel encodes/delivers the map. All of this per token. The string conversion is deliberately UTF-8-safe (good for 4-byte characters), but class/method IDs are re-resolved every time.

**Fix/optimization:** Cache `jclass String`/constructor/`jmethodID` as JNI global refs once (and release at unload/atexit), or use `NewStringUTF` for pure-ASCII fast path with a byte-array fallback. Batch tokens in Kotlin (e.g. accumulate for 16–33 ms or N tokens) and send one list per EventChannel message; the UI already appends text, so batching needs no semantic change. Expected benefit: measurable only for long generations; estimate <1–3 % of token time on phone-class hardware — *needs measurement*.

**Verification:** Code reading only.

---

### L-2 — `pendingEvents` grows without bound when no event sink is attached
**Severity:** Low
**Location:** `app/android/app/src/main/kotlin/com/example/local_ai_app/LlamaBridge.kt:86-89, 146-173`.

**Evidence:** When `eventSink == null` (EventChannel `onCancel`, or before Dart's listener attaches), every token event is appended to `pendingEvents` and only drained on the next `onListen`. There is no cap. If the Dart subscription is cancelled while a long generation continues (e.g. engine teardown/hot restart timing), the list retains every token map until process death.

**Fix:** Drop/batch events after a small cap, or keep only the latest terminal event; clear the list on `cleanUp()`; ideally stop generation on `onCancel`.

**Verification:** Code reading.

---

### L-3 — Dispose gaps: `AiService` never disposes its engines; coordinator dispose does not cancel native work
**Severity:** Low
**Location:** `app/lib/core/ai/ai_service.dart` (no `dispose()` override), `app/lib/core/ai/native_ai_bridge.dart:378-383, 711-717`, `app/lib/core/ai/llama_request_coordinator.dart:270-284`.

**Evidence:** `NativeLlamaEngine.dispose()`/`NativeWhisperEngine.dispose()` exist but nothing in `lib/` calls them (`AiService` extends `ChangeNotifier` and is root-owned; `MainScaffold` only disposes `ModelManager`). `LlamaRequestCoordinator.dispose()` closes the active stream/completer but does not issue `onNativeCancel`, so a native generation would continue after engine disposal. `NativeWhisperEngine.dispose()` issues an unawaited cancel and closes the benchmark controller.

**Fix:** Add `AiService.dispose()` that disposes both engines (and calls `backendPlugins` teardown if any), call it from the root owner, and make coordinator dispose cancel active native work. Add a test for repeated create/dispose of the app shell.

**Verification:** Code/grep reading (no call sites); not reproducible on device today because the root never disposes.

---

### L-4 — Concurrent `downloadModel()` callers share a failure as success
**Severity:** Low
**Location:** `app/lib/core/ai/model_manager.dart:557-562, 632-640`.

**Evidence:** A second `downloadModel(sameModel)` awaits `existingDownload.future` and returns. `finally` always calls `completion.complete()` (normal completion) even when the download threw, so the second caller sees success and `SettingsController.downloadModel` sets no error; only the first caller sees the failure. Rapid double taps are guarded by the busy row/buttons but the API contract is misleading.

**Fix:** Complete the completer with the same error (store the failure), or return the same `Future` instead of a bare `Completer<void>` and let both callers observe the error.

**Verification:** Code reading.

---

### L-5 — `AiService.initialize()` swallows top-level failures; duplicate plugin refreshes
**Severity:** Low
**Location:** `app/lib/core/ai/ai_service.dart:143-144, 180-182, 199, 205-208`.

**Evidence:** The outer `catch (e)` sets `readyWithWarnings` but records no error message (`_llmRestorationError`/`_speechRestorationError` stay null), so a DB failure, plugin failure or unexpected exception leaves Settings looking healthy with no model. `refreshPluginInfo()` is called twice (143, 180) and `refreshSpeechPluginInfo()` twice (182, 199), each doing channel/SharedPreferences work.

**Fix:** Record the outer failure in a visible `initializationError` field and notify; collapse duplicate refreshes into one call after restoration attempts.

**Verification:** Code reading.

---

### L-6 — Dead code keeps unused/inconsistent paths alive
**Severity:** Low
**Location:** `app/lib/core/ai/model_storage.dart:160-202` (`atomicFinalizeDownload` unused), `235-264` (`importLocalFile`) + `132-150` (`getModelTypeDirectory` returns the SAF **application-support** fallback, not the selected SAF folder), `app/lib/core/ai/model_storage_backend.dart:348-379` (`getFileSize`/`fileExists`, unused), `app/lib/features/settings/settings_controller.dart:261-303` (`pickAndImport*`, no call sites), `app/lib/core/ai/model_catalog.dart:43` (`sha256`, never read).

**Evidence:** `grep` across `app/lib` shows `atomicFinalizeDownload`, `getFileSize`, `fileExists`, `getFinalModelLocation`, `pickAndImport*`, `importLocalModel` have no production callers (only definitions/tests). If the import path is ever re-enabled on Android with the SAF backend, it would copy a model into `getApplicationSupportDirectory()/models` and create a synthetic row loaded from app-private storage rather than the user-selected folder — inconsistent with the Settings "Custom Models" folder contract.

**Fix:** Delete the dead helpers or route them through `ModelBackend`; do not re-introduce a second storage location for models.

**Verification:** `grep` call-site analysis.

---

### L-7 — Persisted SAF tree permissions accumulate on every folder change
**Severity:** Low
**Location:** `app/android/app/src/main/kotlin/com/example/local_ai_app/SafStorageBridge.kt:63-96` (`takePersistableUriPermission`), `166-178` (`releasePersistableUriPermission`, only invoked by `clearPersistedFolderAccess`), `app/lib/core/ai/model_manager.dart:174-217` (switch never releases the old tree), `app/lib/core/ai/model_storage.dart:42` (`clearConfiguredFolder` has no call sites in `lib/`).

**Evidence:** Every successful `ACTION_OPEN_DOCUMENT_TREE` result takes a persistable permission for the new tree and stores its URI; the previous tree's permission is never released (`clearConfiguredFolder` is never called by production code). Android caps persisted URI grants per app (commonly 128) and `takePersistableUriPermission` throws `SecurityException` when exceeded.

**Fix:** Before persisting the new tree, read the previous URI and `releasePersistableUriPermission` it; add a "reset folder" action that uses `clearConfiguredFolder`.

**Verification:** Code/grep reading; no device test of permission limit.

---

### L-8 — Backend/active-info getters mask native errors with CPU defaults
**Severity:** Low
**Location:** `app/lib/core/ai/native_ai_bridge.dart:152-196`; consumers `app/lib/features/settings/settings_controller.dart:45-49`, `settings_screen.dart:1237-1402`.

**Evidence:** `getAvailableBackends()` catches any exception and returns a fake CPU-only list; `getActiveBackendInfo()` catches and returns the default CPU struct. A JNI failure, a plugin that throws during device discovery, or a native library load failure is therefore displayed as "CPU available / CPU active" rather than an error, which can mislead the benchmark/runtime UI.

**Fix:** Surface the failure (nullable result + error field) and let the UI show "backend status unavailable"; keep the fake CPU fallback only for non-Android/desktop.

**Verification:** Code reading.

---

### L-9 — Chat messages and a concatenated prompt are both built; native ignores the latter
**Severity:** Low (performance)
**Location:** `app/lib/core/ai/ai_service.dart:586-771` (every `start*` builds `PromptBuilder.buildXMessages(...)` and `PromptBuilder.buildX(...)`), `app/lib/core/ai/prompt_builder.dart:195-263`, `native/bindings/jlexa_llama_bridge.cpp:528-552` (chat template is applied from messages when present).

**Evidence:** All `AiService.start*` methods construct the message list and then a second flat prompt string; `NativeLlamaEngine._startNativeGeneration` sends both, and the native bridge applies the chat template from `messages` and overwrites `prompt_to_use` with the templated result — the flat prompt is unused (it only matters for plugins that ignore the message array, which is contractually not allowed). For long chat histories this duplicates string concatenation on the UI isolate.

**Fix:** Send only messages (plus a minimal prompt fallback for plugins that report none), or compute the flat prompt lazily only when `chatMessages` is empty.

**Verification:** Code reading; no profile measurement.

---

## 4. Performance opportunities (ranked, beyond the perf findings above)

1. **First-frame deferral (H-2, highest value).** Move native model loads, backend device probing and SAF scans after `runApp`; render immediately with the existing initializing state. Cuts cold-start to first usable frame from "model load time" to first-frame time; also avoids ANR risk. *Estimate: seconds saved per cold start; needs on-device measurement.*
2. **Remove duplicate initialization (M-11) and coalesce refresh stamps (M-7).** Each launch currently does at least two full SAF restore/scan sequences; Settings entry does 3+ scans. Single-flight/debounce with dirty flag. *Estimate: tens–hundreds of ms per launch/entry.*
3. **Incremental download hashing (M-3).** Hash while streaming, not by a second `openRead()` over 0.5–2 GB. This gives integrity without doubling I/O; do not add a post-download full-file SHA read.
4. **Download finalize progress (M-8).** Report the provider copy as a distinct finalizing phase; avoids the "stuck at 100 %" perception and retry storms on slow providers.
5. **Plugin probe cache (M-6).** Probe once at import; reuse validated metadata on selection. Saves 1–2 s per backend switch and removes a 20 s startup hazard.
6. **Benchmark warm-up/repetition (M-4).** One warm-up + one measured run per backend, and alternate plugin/built-in order; makes the displayed comparison correspond to the README claims.
7. **Token batching / JNI ID caching (L-1).** Batch EventChannel emissions every 16–33 ms or N tokens; cache JNI String class/method IDs. Low single-digit effect on inference throughput but less main-thread churn and fewer allocations during long answers.
8. **Parallel download support already exists** (`_activeDownloads` per model); keep it and ensure the UI/queue doesn't serialize starts. The native path is per-request and safe for concurrent models (verified by code; the repo also reports concurrent downloads on device).
9. **Avoid LLM unload/reload for settings that cannot change at runtime.** Any runtime-setting change reloads the full model (`ai_service.dart:536-577`); batch settings already applied at drag end, but consider a single "Apply" that coalesces multiple fields into one reload (Settings currently issues one call per change).
10. **Lazy Whisper load (M-10)** removes ~150–600 MB resident RAM on non-transcription sessions and a native load from startup.
11. **Cache `getAvailableBackends`** per plugin selection instead of calling it twice in `AiService.selectBackend` (line 402 and again in `finally`, line 430) and on every Settings rebuild; device probing (Vulkan/OpenCL) is not free.
12. **`refreshModels` can skip `getModelFileEntry` for the loaded SAF document when the listing already contains it** (it does dedupe by location, but still relies on list order; measure on a provider with slow `getModelFileInfo`).

---

## 5. Checked and found clean (or adequately hardened)

The following were specifically examined against the requested bug classes and found correct or acceptably hardened:

- **JNI local/global reference safety (`jlexa_jni.cpp`):** all `FindClass`/`GetMethodID`/`NewObject` results are checked; `clearPendingException` clears before continuing; per-segment (`PushLocalFrame(32)`) and per-token (`PushLocalFrame(16)`) frames bound local refs; no global refs are created, and every callback executes synchronously on the calling thread while the `JNIEnv` is valid. The old R8/NoSuchMethod pending-exception crash path is closed (method IDs are checked and exceptions cleared).
- **JNI pending-exception handling:** `nativeTranscribe`/`nativeGenerate`/`nativeBenchmark` and the plugin host wrappers all guard lookups and invocations; exceptions thrown back to Kotlin are `RuntimeException` with messages, never the old unhandled-pending abort.
- **fd/ParcelFileDescriptor lifetime vs model lifetime:** each bridge keeps exactly one `activePfd` for the loaded model, closes it on replacement/successful load/unload/`cleanUp`, and keeps the descriptor for the whole model lifetime. `/proc/self/fd` offset sharing is handled: llama.cpp's `llama_file(FILE*)` seeks to 0 (`native/llama.cpp/src/llama-mmap.cpp:228-233`), the speech host explicitly `lseek(fd,0,SEEK_SET)` before every load (`native/plugin/jlexa_speech_host.cpp:65-88`), and the LLM benchmark opens a fresh descriptor per backend/restore (`LlamaBridge.kt:460-479`) precisely because a plugin may consume the offset. No model-lifetime double-close found (only a theoretical double-close if `result.success`/`withContext(Main)` threw after a successful swap, which cannot normally happen).
- **Whisper cancellation/request ownership:** the slot is claimed before any await; cancellation before dispatch starts no native work; native cancellation acknowledgement does not release the slot until the terminal result; late/stale results are rejected; a failed native cancel does not cause blanket cancellation or double cancel (`native_whisper_ownership_test.dart`, all passing).
- **Llama request coordinator:** priority routing (background never displaces active user; user supersedes pending), stale-token filtering by request id, pending cancellation completing streams, and terminal → pending handoff are correct; the only gap is the missing engine-state callback in the error path (M-2).
- **Download atomic finalize:** both `FileSystemModelStorageBackend.finalizeDownload` and the SAF Kotlin finalize validate the part size **before** deleting the existing final file; zero-byte and expected-size mismatches delete the bad part; `.part` files are protected from 7-day cleanup while active (`SafStorageBridge.kt:531-559`).
- **Download cancellation ownership:** native keeps the output stream/subscription until it has closed the writer and posted the terminal event; Dart does not release the model row/folder guard until then; a cancelled request cannot be overtaken by a retry (`model_storage_backend.dart:602-644`, `SafStorageBridge.kt:401-424`).
- **Plugin ABI/ELF validation and containment:** import and native load both validate ELF64/LE/EM_AARCH64/ET_DYN, read-only mode, ABI version and `struct_size`, and every required function pointer; probes run in non-exported `:plugin_probe`/`:speech_plugin_probe` processes declared in the manifest, with an 18 s in-process watchdog plus a 20 s client timeout; the crash marker is written before in-process activation/model load and cleared afterward, and a persisted marker forces built-in on the next launch (matches README/SPEECH contracts).
- **Benchmark native timing correctness:** the source is truncated to exactly 100 tokens and **re-tokenization is checked** before reporting (`jlexa_llama_bridge.cpp:498-520`); `prompt_tokens`/`source_tokens` are real tokenizer counts; prefill timing excludes tokenization/chat-template construction and is synchronized at both ends; decode accumulates only actual single-token `llama_decode` calls with `llama_synchronize`; rates are derived from native microseconds, never UI elapsed time; cancelled/failed rows have `null` rates (`BackendBenchmarkResult`). Denominators and counters are consistent.
- **Runtime-settings transactional behavior:** changes are rejected while generating or during another switch; failed reload restores the previous working runtime and reports both failures; settings are persisted only after acceptance; Adreno batch caps are applied before load (`ai_service.dart:536-577`, `llama_runtime_settings_test.dart` all passing).
- **Model-switch rollback for genuine load failures:** `ModelManager.loadModel` captures the previous path and reloads it on failure, with distinct messages for rollback success/failure (`model_manager.dart:692-717`; covered by `model_manager_test.dart`).
- **Model file identity handling:** `_sameLocation` avoids `p.canonicalize` for SAF URIs, curated models are matched by filename with loaded-copy ordering, and outside-folder/loaded models are included in inventory (`model_manager.dart:259-356, 428-545`).
- **Chat repository ordering:** all writes (including deletes) go through one static FIFO chain; reads await pending writes (`chat_repository.dart:63-111`).
- **Benchmark/speech benchmark controllers:** request-id filtering, per-row state, serialized result persistence (`_saves` chain), dispose-time stop, and lifecycle stop on pause are correct; `onFinished` runs after final save.
- **Model catalog sizes** match the documented verified sizes (e.g., Qwen2.5-1.5B `1117320736`), and no model digest is claimed as verified (see M-3 for the gap).

---

## 6. Verification log

- `flutter analyze` (from `app/`): **No issues found!** (8.0 s).
- `flutter test --concurrency=1` on the allowed files:
  `model_catalog_test.dart`, `model_file_picker_test.dart`, `model_manager_test.dart`, `model_storage_test.dart`, `android_saf_model_storage_backend_test.dart`, `backend_benchmark_test.dart`, `backend_benchmark_history_test.dart`, `backend_plugins_test.dart`, `speech_backend_plugins_test.dart`, `speech_benchmark_test.dart`, `llama_runtime_settings_test.dart`, `settings_controller_test.dart` → **94 passed, 0 failed** (~15 s).
- No device/emulator interaction; no native build was performed for this audit. Timing statements marked as estimates are not measured.
- Only write performed: this file (`artifacts/audit/ai-native.md`). Application source and tests were not modified.
