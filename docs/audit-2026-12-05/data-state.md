# JLexa — Data / State / Startup Audit

- **Auditor:** data-state-auditor (read-only; no application source or tests modified)
- **Repo / revision:** `E:\code\JLexa` @ `b0fe95e` (HEAD). Priority change: `0afe97e` "Move Android user data into the top-level JLexa folder", `02ebabc` "Preserve saved Whisper windows when lesson audio moves".
- **Scope audited:** `app/lib/main.dart`, `app/lib/core/database/**`, `app/lib/core/dictionary/{dictionary_store,dictionary_repository,dictionary_import,bundled_dictionary,offline_dictionary_data}.dart`, `app/lib/core/collection/{collection_repository,collection_models}.dart`, `app/lib/core/vocabulary/**`, `app/lib/core/ai/chat_repository.dart`, `app/lib/features/navigation/main_scaffold.dart`, `home/home_controller.dart`, `dictionary/dictionary_controller.dart`, `vocabulary/vocabulary_controller.dart`, `collection/collection_screen.dart`. Adjacent files read only where needed to establish trigger/impact (`waveform_service.dart`, `lesson_repository.dart`, Android `LearningBackup.kt`/`SafStorageBridge.kt`, `ai_service.dart`, `model_manager.dart`).
- **Method:** `git log -8` / `git show 0afe97e`, `git show 02ebabc`, full code reading of the migration state machine, targeted `flutter analyze` and unit tests (see Verification). No device data was available; device sizes below are cost models, not measurements on this host.

---

## Executive summary

The new shared-folder migration is a **carefully staged, marker-based design** (staging dir + private handoff marker + ready marker + copy verification + "selected" marker written before originals are deleted). I found no reachable data-loss/duplication window in the commit ordering itself: ordinary crash points recover on the next launch, and the staged copies are byte-verified before the originals are removed.

The real risks are around that design:

1. **Availability:** several non-data-loss failures (leftover ready marker + private data; deleted/recreated `JLexa` folder; shared DB that fails `integrity_check`) put the app on a **dead-end error screen with no recovery action**, because `UserDataStorage.initialize()` rethrows whenever a shared marker exists and `main()` only offers "Try again".
2. **First-frame latency:** migration runs **before `runApp`**, copies all lesson/clip media, and hashes every byte **twice** (source + destination) with CPU-bound SHA-256 on the UI isolate. For a few hundred MB of audio this is a multi-second-to-tens-of-seconds frozen launch screen, and it is only the first of three pre-`runApp` awaits (`aiService.initialize()` also reloads native models; that part belongs to the AI auditor).
3. **Repeated cost:** a failed migration is not recorded or backed off — every later cold start repeats the entire copy+hash attempt and silently falls back to private storage.
4. **Missed data set:** `waveforms/` is neither migrated nor deleted (`_mediaFolders = ['lessons','collection']`), so after migration every lesson's waveform is re-extracted with a full native audio decode and the legacy private directory leaks forever.
5. **Scaling:** vocabulary duplicate matching, chat-history listing and the eagerly built 5-tab `IndexedStack` are the measurable per-use / startup hot spots; backup is complete for vocabulary/lessons/cuts/clips but **omits chat conversations and imported dictionaries**, and there is no restore implementation at all.

Severity counts: **1 Critical, 4 High, 8 Medium, 7 Low.**

---

## Severity table

| ID | Sev | Title | Primary location |
|---|---|---|---|
| DB-01 | **Critical** | Dead-end startup when a shared marker exists but migration cannot proceed | `main.dart:20-53`, `user_data_storage.dart:96-103,126-133,136-140,218-225` |
| DB-02 | High | Full migration (copy + 2× SHA-256) runs before `runApp` | `main.dart:21`, `user_data_storage.dart:170-212,247-255` |
| DB-03 | High | Failed migration is silent and retried in full on every cold start | `user_data_storage.dart:93-103,257-313` |
| DB-04 | High | `waveforms/` cache neither migrated nor deleted → full re-decode per lesson + orphan dir | `user_data_storage.dart:15,118-120,170-184,238-240`; `waveform_service.dart:365-382` |
| DB-05 | High | Vocabulary matching does a full-table scan + Unicode regex on every save/saved-state check | `vocabulary_repository.dart:54-84,93-119`; callers `dictionary_controller.dart:159-161,194` |
| DB-06 | Medium | All five tabs built eagerly; chat history is fully JSON-decoded at startup | `main_scaffold.dart:311-377`; `chat_repository.dart:86-93`; `ai_chat_controller.dart:96` |
| DB-07 | Medium | Migration silently disabled when `/storage/emulated/0/JLexa` already exists non-empty | `user_data_storage.dart:141-148,96-103` |
| DB-08 | Medium | Shared folder has no install/instance owner check (app clones / parallel installs) | `user_data_storage.dart:92-95`; `app_database.dart:26-31` |
| DB-09 | Medium | Backup omits chat conversations, imported dictionaries, settings; no restore exists | `learning_backup.dart:31-36` |
| DB-10 | Medium | Backup materializes every table + one giant JSON through a single channel call | `learning_backup.dart:37-91` |
| DB-11 | Medium | Vocabulary reloaded twice per review/delete; every rating reloads all words | `vocabulary_controller.dart:35-37,94-102`; `vocabulary_repository.dart:121-142` |
| DB-12 | Medium | `getDueWords` loads the whole table and filters in Dart; `recent_searches` unbounded | `vocabulary_repository.dart:39-43`; `dictionary_repository.dart:192-221` |
| DB-13 | Medium | Whisper-window path repair + dictionary seed/status work runs on every DB open | `app_database.dart:67-120`; `user_data_storage.dart:33-74` |
| DB-14 | Low | No index on `audio_segments(lesson_id)` (and other ordering columns) | `app_database.dart:208-223` |
| DB-15 | Low | Interrupted import can orphan a copied lesson file; no lessons-dir sweep | `main_scaffold.dart:208-255` |
| DB-16 | Low | No debounce on dictionary search; enabled-dictionary set re-queried per keystroke | `dictionary_screen.dart:164`; `dictionary_repository.dart:50-59,150-190` |
| DB-17 | Low | `reviewWord` read-modify-write outside a transaction (lost update) | `vocabulary_repository.dart:122-142` |
| DB-18 | Low | `main()` second half and "Try again" retry are unguarded/re-entrant | `main.dart:44,64-90` |
| DB-19 | Low | 9.1 MB ECDICT asset copied to private DB dir on UI isolate on first lookup | `bundled_dictionary.dart:19-33` |
| DB-20 | Low | `onOpen` swallows all errors; programmatic lookups pollute recent searches; `MANAGE_EXTERNAL_STORAGE` distribution constraint | `app_database.dart:76-119`; `dictionary_repository.dart:61-67`; `AndroidManifest.xml:6` |

---

## Findings

### DB-01 — Critical — Dead-end startup when a shared marker exists but migration cannot proceed

**Location**
- `app/lib/main.dart:20-53` (only recovery UI is "Try again" → `main` at line 44)
- `app/lib/core/database/user_data_storage.dart:96-103` (rethrow when `selected` or `ready` exists)
- `user_data_storage.dart:126-133` (conflict throw), `:136-140` (`wasSelected && !ready` throw), `:218-225` (`_checkDatabase` throw after a completed handoff)

**Evidence / trigger.** `initialize()` deliberately rethrows whenever the private `selected` marker or the destination `ready` marker exists, so the app never opens a fresh private DB when shared data might exist ("Once this marker exists, storage errors must never open a new private database", line 226). That safety rule has no escape hatch. Concrete chains, all reachable without data loss:

1. **Leftover folder + new private data.** A previous install migrated to `/storage/emulated/0/JLexa` (ready marker + handoff deleted, line 241-243). The app is uninstalled/reinstalled or app data is cleared **and** `MANAGE_EXTERNAL_STORAGE` is not yet granted, so the first launches run from private storage and create a new `jlexa_app.db`. When the user then grants all-files access (the Settings card at `settings_screen.dart:379-387` explicitly instructs this), the next launch hits line 126: `ready.exists && hasLegacy && !wasSelected && !handoff` → `StateError('An existing JLexa folder conflicts with private app data.')`. `initialize` rethrows because `ready` exists (`:97-99`) → permanent "JLexa storage unavailable" screen; "Try again" re-runs `main` and fails identically.
2. **Original folder deleted or restored without its marker.** `selected` exists in private storage, destination has no `ready` → line 136 throws "The JLexa folder is unavailable"; rethrows forever. Re-creating an empty `JLexa` folder does **not** help because `wasSelected` is still true (`:136-140`). Recovering requires clearing app data (not offered).
3. **Shared DB fails verification.** `_prepareDatabase`/`_checkDatabase` (`:218-225,289,300-306`) throw on a shared DB that is not `ok`; `ready` exists → rethrow → dead end, even though the private copy of the same DB was already deleted in the previous run. This is intentional fail-closed behaviour for integrity, but the UI provides no diagnosis (e.g., "shared database failed integrity check; copy preserved at …") and no way to switch storage or restore the last backup.

**Impact.** App fails to start into a usable state (per the rubric: Critical = failed startup). No data corruption/loss — the shared data is intact — but the user has no in-app path out; only "clear app data" or manual file surgery. The error text at `main.dart:36-38` ("Make sure the JLexa folder in internal storage is available") does not match the actual causes.

**Fix.** Distinguish fatal from recoverable: only rethrow when the shared DB is *needed and unreadable* and there is no private fallback that would diverge; for the conflict case offer explicit actions — "Use the shared folder (discard/archive the new private data)", "Keep private data and move the shared folder aside (`JLexa.bak-<ts>`)", "Open diagnostics". For an incomplete/absent marker with `wasSelected`, allow re-adoption or an explicit "Re-initialize JLexa folder (private data is empty)". Make post-commit cleanup failures (`:228-243`) non-fatal: the data is already committed; log and continue instead of bricking startup.

**Verification.** Code reading + full state-machine walk of `migrateUserData`/`initialize`; no test covers these branches (`app/test/unit/user_data_storage_test.dart` covers success, idempotent second call, window repair, and only the *non-empty destination without marker* conflict — which does **not** rethrow because `ready` is absent).

---

### DB-02 — High — Full migration (copy + double SHA-256) runs before `runApp`

**Location.** `app/lib/main.dart:21` (`await UserDataStorage.initialize()` before `runApp` at `:80`); `app/lib/core/database/user_data_storage.dart:170-212` (media/DB copy loops), `:247-255` (`_copyVerified`).

**Evidence / trigger.** On the first launch after all-files access is granted, `main()` performs the whole migration before any frame is built:
```
for (final folder in legacyMedia) {            // lessons/ + collection/ recursively, :170-184
  await _copyVerified(entry, staged);          // copy + hash source + hash destination, :247-255
}
for (final ... legacyDatabases) { ... _copyVerified ... _prepareDatabase ... }  // :186-201
```
`_copyVerified` is `source.copy(dest)` → `sha256.bind(source.openRead())` → `sha256.bind(destination.openRead())`: **3 full reads + 1 full write + 2 SHA-256 CPU passes for every byte**, all driven from the UI isolate (`crypto`'s `sha256` is Dart code on the current isolate; only the file copy itself is off-isolate I/O). Then `_prepareDatabase` runs `PRAGMA integrity_check` (`:289`) and `PRAGMA wal_checkpoint(TRUNCATE)` (`:290`) and `_checkDatabase` runs `integrity_check` **again** (`:218-225,300-306`). Only after that does `runApp` execute — and `main()` still awaits `aiService.initialize()` (native LLM/Whisper reload, `main.dart:70`) and `modelManager.initialize()` (`:78`) before the first frame.

**Impact.** On the exact launch where the user has just enabled the feature, the app shows a static launch screen for the entire migration: expected multi-second to tens-of-seconds for a few hundred MB, plus the existing native model reload. Cold-start vitals/5 s target are violated; the app is indistinguishable from frozen; there is no progress, cancellation, or background continuation (if the OS kills it, the staged copy is discarded and the whole cost repeats — see DB-03). In my reading this does not by itself trip an ANR (the isolate yields between chunks and no widget tree exists to handle input), but it is a guaranteed frozen-splash launch, and any long synchronous stretch (hash of one huge file, `integrity_check`) does block the UI thread.

Cost model (per 100 MB of legacy media, estimates — not measured on device): ~100 MB read + 100 MB write to `/storage/emulated/0` (FUSE, typically 30–100 MB/s), plus ~100 MB × 2 hashed at Dart SHA-256 throughput (order 200–400 MB/s on a current phone). That is roughly 4–12 s per 100 MB, i.e. a 500 MB library is ~20–60 s of launch time and ~1.5 GB of storage reads.

**Fix.** Never block first frame on a migration: run it after the first frame with a dedicated progress screen (module "Preparing your data…, x/y files"), or move copy+hashing to `Isolate.run` (DB `openDatabase`/`PRAGMA` must stay on the platform isolate). Stream each source once: read → write destination + update one hash; verify with a single destination hash only when desired (or verify just the two SQLite DBs, where corruption matters, and compare size+mtime for media). Merge the duplicate `integrity_check` (do it once, after path rewriting). Add a "continue in background" wakelock/foreground service, or make the migration resumable at file granularity.

**Verification.** Code reading of the call chain and the per-byte operations; test `user_data_storage_test.dart` exercises the same path on a few bytes only, so it cannot catch the latency. `flutter analyze` clean.

---

### DB-03 — High — Failed migration is silent and retried in full on every cold start

**Location.** `app/lib/core/database/user_data_storage.dart:93-103` (catch → `debugPrint` only), `:151-212` (staging is deleted in `finally`), `:257-313` (failure points inside `_prepareDatabase`: wrong/old schema table, `integrity_check`, DB open).

**Evidence / trigger.** Any failure inside `migrateUserData` before the ready marker is visible is swallowed unless a marker exists:
```dart
} catch (error) {
  if (await selected.exists() || await File(p.join(destination.path, _readyFile)).exists()) rethrow;
  debugPrint('JLexa migration could not start: $error');   // :102
}
```
The finally block (`:207-212`) deletes the staging directory, so no progress is retained. Nothing is persisted about the failed attempt. Triggers: volume full / read-only external storage, an invalid legacy DB (e.g., a `dictionary-catalog-v1.db` created but not yet schematised → `db.query('dictionaries')` at `:287` throws), `integrity_check` failure, or a racing `Try again`. On every subsequent cold start the app repeats: enumerate + copy + hash + prepare all media, fail again, delete staging, then run from private storage. The user sees a slow launch and is never told the shared folder is not being used.

**Impact.** Repeated multi-second/tens-of-seconds startup penalty that may never self-heal; silent divergence between intent ("data lives in JLexa") and reality (private storage); no diagnostics for support.

**Fix.** Persist an attempt record in private storage (`migration-attempt.json`: timestamp, step, error, bytes verified) and apply backoff (e.g., retry at most once per day, or only when Settings is opened, or only after the user taps "Retry migration"). Surface the last failure in Settings. Resume at file granularity using the staging owner marker + a copied-file manifest so retries cost only the remaining files. Treat a DB that cannot be prepared as recoverable by falling back to it untouched (with a warning) rather than aborting the whole migration.

**Verification.** Code reading; `initialize()` is untestable directly (MethodChannel), and no test covers a mid-migration failure. Staging cleanup confirmed at `:207-212`.

---

### DB-04 — High — `waveforms/` cache is neither migrated nor deleted

**Location.** `app/lib/core/database/user_data_storage.dart:15` (`_mediaFolders = ['lessons', 'collection']`), `:118-120` (legacy media list), `:170-184` (copy), `:238-240` (delete). Consumers: `app/lib/core/audio/waveform_service.dart:365-382` (`_saveCachedWaveform` writes `${documentsDirectory}/waveforms/<v4_…>.peaks`), `:311-329` (load), `:239-309` (extract). Native extraction: `app/android/app/src/main/kotlin/com/example/local_ai_app/WhisperBridge.kt:293-323` (`extractAudioInfo` → `AudioDecoder.extractWaveformOnly`, full-file decode on a coroutine).

**Evidence / trigger.** Before migration, waveform caches live in the private `app_flutter/waveforms/` directory. The migration only copies/removes `lessons/` and `collection/`; after migration `UserDataStorage.documentsDirectory()` points at `/storage/emulated/0/JLexa`, so `loadCachedWaveform` looks in `JLexa/waveforms`, misses, and `extractAndCacheWaveform` performs a **full audio decode** per lesson. The private `app_flutter/waveforms/` directory is never removed because only `_mediaFolders` are deleted.

**Impact.** One-time but user-visible regression after the update: opening each existing lesson re-decodes the entire audio for peaks (for a 16-minute MP3 this is on the order of the whole-file decode cost the repo already documented at ~128 s before the range decoder was added, `agents.md` 2026-09-07 session — waveform extraction is a separate full-file decode and may be faster, but it is not free). Also leaves dead bytes in private storage that nothing ever cleans or reuses. The last session log confirms the app "created a waveform cache in `JLexa/waveforms`" after migration — i.e. the loss is real and accepted, but not addressed.

**Fix.** Add `waveforms` to the migrated/deleted media folders (cache is derived data, so it is safe to move or to discard **and** delete the legacy dir on the `selected` marker write). Alternatively keep caches in private storage permanently (they are derived, cheap, and rebuildable) so migration stays purely user-data; either way, delete/keep is an explicit decision rather than an accidental orphan.

**Verification.** Code reading of `_mediaFolders`, `WaveformService` cache writes, and the native extract path; confirmed no other reference to a private `waveforms` path in `app/lib` (grep `waveforms/` returns only `waveform_service.dart`).

---

### DB-05 — High — Vocabulary duplicate matching: full-table scan + Unicode regex on every save / saved-state check

**Location.** `app/lib/core/vocabulary/vocabulary_repository.dart:54-58` (`_lookupKey`), `:60-84` (`_getWord`: `db.query('vocabulary', columns: ['id','word'])` then Dart-normalise every row), `:87-90` (`isWordSaved`), `:93-119` (`saveWord` calls `_getWord` inside its transaction). Callers: `app/lib/features/dictionary/dictionary_controller.dart:159-161` (every dictionary search), `:194` (`_refreshSavedState`, fired by *any* vocabulary change), `app/lib/features/repeater/widgets/word_explanation_sheet.dart:54`.

**Evidence / trigger.** `_getWord` reads **all** vocabulary rows (only id+word) and then runs two Unicode regexes per row (`\s+` collapse + surrounding-punctuation strip) to find a case/punctuation-insensitive match. It runs on every `saveWord`, every `isWordSaved` (i.e. every word search, every word-sheet open, and every vocabulary change notification), and inside `saveWord`'s write transaction. There is no index that can serve this because the match is computed in Dart (`_lookupKey`).

**Impact.** O(n) reads + O(n) regex work per interaction. At 2 000 saved items this is a few ms per call and one full table read; at 10 000+ (realistic for a language learner over a year) it becomes a visible jank on each search/save and repeated full reads during review sessions (a `saveWord` also holds a write transaction while scanning). It is the largest per-interaction data-layer cost I found in scope.

**Fix.** Add a persisted normalised key: schema v5 `vocabulary.lookup_key TEXT` backfilled with the existing Dart normaliser (plus `CREATE UNIQUE INDEX`), with a SQL fast path `WHERE lookup_key = ?`. Keep the Dart normaliser as the single source of truth, or compute it once at save time. Until a migration lands, a short-lived in-memory `Map<String, String> key→id` cache in `VocabularyRepository` (invalidated on save/delete) removes the repeated scans.

**Verification.** Code reading of all callers (grep `isWordSaved|_getWord|saveWord`), and `vocabulary_change_notifier_test.dart` confirms the normalisation semantics (display text preserved, punctuation/whitespace variants match) — the behaviour is correct, the cost is the problem.

---

### DB-06 — Medium — All five tabs are built eagerly; chat history is fully decoded at startup

**Location.** `app/lib/features/navigation/main_scaffold.dart:311-377` (`IndexedStack` with Home/Dictionary/Repeater/Study/AiChat children); `app/lib/features/vocabulary/study_screen.dart:75-90` (nested `IndexedStack` → `VocabularyScreen` + `CollectionScreen`); `app/lib/features/home/home_controller.dart:20-23` (loads lessons + recents in constructor); `app/lib/core/vocabulary/vocabulary_controller.dart:30-33`; `app/lib/core/collection/collection_screen.dart:44-60` (+ `collection_repository.dart:118-148` startup directory recovery); `app/lib/features/ai_chat/ai_chat_controller.dart:88-102` (`repository.list()` on construction); `app/lib/core/ai/chat_repository.dart:86-93` (`list()` maps **every** row through `fromMap`, which `jsonDecode`s each conversation's `messages_json`, lines 45-47).

**Evidence / trigger.** `IndexedStack` builds every child (and its `initState`) on the first frame. So at startup the app fires: Home → recent searches + all lessons; Repeater → a setting read; Study → all vocabulary + `getClips` + collection dir scan/cleanup; Ask AI → `list()` which fully parses the message history of every saved conversation — even though tabs 3-5 were never opened.

**Impact.** Startup does several avoidable full reads, and the chat cost scales with total stored chat history (each conversation's entire `messages_json` is decoded just to list titles). Small on a new install, grows to hundreds of ms + memory churn for a heavy user. Also all five tab controllers live for the whole process, so every repository notification (e.g. a vocabulary save) wakes controllers on invisible tabs.

**Fix.** Build tabs lazily (`IndexedStack` wrapper that creates children on first selection, or `Offstage`+deferred creation). Make chat history a lightweight query: `SELECT id, title, updated_at FROM chat_conversations ORDER BY updated_at DESC`, then load `messages_json` only for the conversation the user opens. Have `VocabularyScreen`/`CollectionScreen` load on first activation (`isActive` already exists for collection) rather than in `initState`.

**Verification.** Code reading of `MainScaffold.build`, `StudyScreen.build`, `AiChatController` constructor/`_restore`, `ChatRepository.list`/`fromMap`. Not measured on device.

---

### DB-07 — Medium — Migration silently disabled when `/storage/emulated/0/JLexa` already exists non-empty

**Location.** `app/lib/core/database/user_data_storage.dart:141-148` (`if (await destination.exists()) { if (!(await destination.list().isEmpty)) throw StateError('The existing … folder is in use.'); await destination.delete(); }`), swallowed at `:96-103`.

**Evidence / trigger.** The destination is the fixed top-level `/storage/emulated/0/JLexa` (`LearningBackup.kt:78-83`). The model-storage feature asks users to pick a folder and creates `llm/` + `whisper/` inside it (`SafStorageBridge.kt:146-155`; `model_storage`); if a user picked `JLexa` itself (or used the folder for anything else), the destination is non-empty, the migration throws, and because there is no ready marker `initialize` **silently** falls back to private storage. The Settings card "Learning data folder" only renders when `sharedDirectory != null` (`settings_screen.dart:371-375`), so the user gets no indication that the feature failed.

**Impact.** The headline feature never activates for that user; data stays private (safe) but keeps growing there, and the model folder can never be reconciled. Also a permanent "nothing happens" experience after granting permissions.

**Fix.** Don't use the folder root for app data: migrate into a namespaced subfolder (`JLexa/app-data/`, with `models/` for the SAF feature), or merge into an existing folder after verifying ownership (a `jlexa-data.json` marker). If an occupied root is detected, surface an actionable message ("`JLexa` already contains files; choose to use `JLexa/app-data`").

**Verification.** Code reading; the test `user_data_storage_test.dart:161-174` explicitly expects `throwsStateError` for a non-empty destination, confirming the behaviour is intended at the function level — but the swallowed caller and invisible UI are the finding.

---

### DB-08 — Medium — Shared folder has no install/instance ownership check (app clones / parallel installs)

**Location.** `app/lib/core/database/user_data_storage.dart:92-95` (destination fixed by the Kotlin channel), `:218-225` (verification + marker write), `app/lib/core/database/app_database.dart:26-31` (opens the DB at the shared path every instance). No lock file, instance id, PID/owner check, or `singleInstance` interlock exists anywhere in the migration or DB open path.

**Evidence / trigger.** The path is not per-profile or per-install: any package instance that gets `MANAGE_EXTERNAL_STORAGE` and the same `/storage/emulated/0/JLexa` opens the same SQLite file. Android OEM "app clone"/"dual app" features run a second copy of the package with its own private storage but the same primary external storage, and a user could install a second variant (debug/release) alongside. Two live `sqflite` connections to one DB file are safe only under SQLite's own locking, but two app instances also race migration (`migrateUserData` guards only via the staging owner marker; two launches can pass the `staging.exists()` check together and corrupt/interleave copies), and `selected`/`ready` become two writers.

**Impact.** Potential SQLite contention/corruption and duplicated or lost writes in the clone scenario; a real "two processes edit one file" hazard. Data loss severity if triggered, but trigger is OEM/app-clone specific. **Needs verification** on an actual clone-enabled device.

**Fix.** Add an instance/owner marker (random install id + `STARTED`/PID lease with stale timeout) under the shared folder; refuse second-writer startup with a clear message, or namespace data per instance (`JLexa/<install-id>/`). Serialise migration across processes with an exclusive lock file (O_CREAT|O_EXCL + stale detection).

**Verification.** Code reading only; no clone device available in this audit.

---

### DB-09 — Medium — Backup omits chat conversations, imported dictionaries and settings; no restore exists

**Location.** `app/lib/core/database/learning_backup.dart:31-36` (`tables = ['vocabulary','audio_lessons','audio_segments','collection_clips']`), `:82-91` (manifest), `:11-27` (export only). No import/restore function exists anywhere (`grep exportLearningBackup` → only `settings_screen.dart:47`; no `restore…`/`import…` learning-data path).

**Evidence / trigger.** `chat_conversations` (user's saved AI chats, `app_database.dart:250-253`), `recent_searches`, `app_settings`, and the user dictionary catalog DB `dictionary-catalog-v1.db` (imported dictionaries up to 256 MB each, `dictionary_store.dart:128-186`) are not part of the export. The manifest rewrites lesson/clip paths into `archive_path`, but nothing consumes that contract.

**Impact.** "Back up learning data" is incomplete: a reinstall loses all chat history and all imported dictionaries, and settings such as Whisper window progress are lost. Because there is no restore path, the backup cannot be validated end-to-end either — the manifest contract (`archive_path` ↔ `local_path`, clip `audio_file_name`) is currently unenforced, so a future restore could silently point at wrong filenames.

**Fix.** Include `chat_conversations` (and, if desired, the catalog DB reference or a copy) and document exclusions in the UI text; add an import that validates `format_version`, reconstructs `local_path`/clip names from `archive_path`, and restores transactionally. If a restore is out of scope for now, label the feature "export" rather than "backup" so users don't rely on it.

**Verification.** Code reading of `snapshotLearningData`/`exportLearningBackup`, `learning_backup_test.dart` (asserts `app_settings` is excluded deliberately, so the settings omission is intentional; chat is not even mentioned), and repo-wide grep for a restore path.

---

### DB-10 — Medium — Backup materialises everything in memory and sends one monolithic JSON payload through the channel

**Location.** `app/lib/core/database/learning_backup.dart:37-39` (`transaction` returns a map of **all rows of four tables**), `:82-91` (`JsonEncoder.withIndent('  ').convert({...})` over the whole data set + `files` map), `exportLearningBackup:20-25` (single `invokeMethod` with `manifest` string + `files` map string→path).

**Evidence / trigger.** All rows (including `audio_segments.tokens_json`, vocabulary snapshots) are loaded into Dart memory, then a second copy is produced as one pretty-printed JSON string, then the string is marshalled across the platform channel. The Kotlin side (`LearningBackup.kt:96-123`) writes it into the ZIP on a background thread.

**Impact.** Peak memory roughly 2-3× the database contents plus the channel's encoded copy — a large library (say 50 MB of tables) becomes a 100-200 MB spike, plausible OOM on low-RAM devices and a long UI-adjacent encode (the JSON encode runs on the UI isolate). Pretty-printing (`indent: '  '`) adds ~30-100% output size for no runtime benefit.

**Fix.** Stream the manifest: query tables page-by-page (`LIMIT/OFFSET` or key ranges) and write JSON incrementally to a temp file, then let Kotlin zip that file (add a `manifestPath` channel argument) instead of a giant string. Drop the indent (`JsonEncoder()`); or write one JSON line per table row. Consider `Isolate.run` for encoding.

**Verification.** Code reading; `learning_backup_test.dart` only checks a tiny in-memory DB.

---

### DB-11 — Medium — Vocabulary reloaded twice per review/delete; every rating reloads all words

**Location.** `app/lib/features/vocabulary/vocabulary_controller.dart:30-37` (`vocabularyRepo.addListener(_onRepoChanged)` → `loadWords()`), `:94-102` (`deleteWord`/`reviewWord` **also** `await loadWords()`), `:39-50` (`loadWords` → `getAllWords`). Repository notifies on every save/review/delete: `vocabulary_repository.dart:118,141,155`.

**Evidence / trigger.** One `reviewWord` call does: `repo.reviewWord` → DB read + DB update + `notifyListeners()` → controller listener starts `loadWords()` (full `SELECT * FROM vocabulary`) → then the explicit `await loadWords()` runs another full read. During a review session (`VocabularyReviewScreen` rates word after word) the controller behind the screen performs two full table loads per rating, and the review screen may also listen for updates.

**Impact.** O(reviews × vocabulary size) reads and rebuilds; at 1 000 words and 20 reviews that's ~40 full loads of all columns instead of 20 row updates. Measurable jank on low-end devices and unnecessary DB traffic during the most interactive flow.

**Fix.** Choose one refresh strategy: either the listener (and remove the explicit `loadWords`), or explicit refresh (and don't listen), plus coalesce/debounce multi-notify bursts with a microtask/timer (e.g. collapse to one reload per frame). Prefer updating the in-memory list from the reviewed word instead of re-reading the table.

**Verification.** Code reading; `vocabulary_change_notifier_test.dart` asserts notifications happen on save/review/delete (the cause of the double reload), `srs_scheduler_test.dart` covers the math, not the reload behaviour.

---

### DB-12 — Medium — `getDueWords` loads the whole table and filters in Dart; `recent_searches` unbounded

**Location.** `app/lib/core/vocabulary/vocabulary_repository.dart:39-43` (`getDueWords`: `getAllWords()` then `where(isDue)`); `app/lib/features/vocabulary/vocabulary_screen.dart:45-66` (called when starting review). `app/lib/core/dictionary/dictionary_repository.dart:192-207` (`getRecentSearches`: `orderBy searched_at DESC LIMIT` with no index), `:209-221` (`addRecentSearch` inserts/replaces for every lookup, including programmatic ones), `app/lib/features/home/home_controller.dart:43-54` (loads recents on every lesson notification).

**Evidence / trigger.** `getDueWords` selects every column of every vocabulary row (definition/translation snapshots, source sentence) and filters `next_review <= now || null` in Dart; an index on `next_review` and a `WHERE` clause would do. `recent_searches` has no retention cap, and `searched_at` is unindexed, so the Home screen sorts the whole growing table (and `searched_at` values change on every lookup because `INSERT OR REPLACE` deletes/reinserts the row, defeating any future index by rowid ordering).

**Impact.** Review start reads the full table; Home reads/sorts a monotonically growing table on every lesson-repo notification and tab refresh. Both are safe but scale linearly with user history.

**Fix.** `getDueWords`: `SELECT * FROM vocabulary WHERE next_review IS NULL OR next_review <= ?` with a v5 `CREATE INDEX idx_vocab_due ON vocabulary(next_review)`. `recent_searches`: cap to N rows after insert (`DELETE … WHERE id NOT IN (SELECT id … ORDER BY searched_at DESC LIMIT 20)`), add `CREATE INDEX idx_recent ON recent_searches(searched_at DESC)`, and avoid replacing on programmatic lookups (see DB-20).

**Verification.** Code reading; targeted tests pass.

---

### DB-13 — Medium — Whisper-window repair and dictionary startup work run on every DB open

**Location.** `app/lib/core/database/app_database.dart:67-120` (`onOpen`): `repairWhisperWindowPaths` on every open when shared (`:68-75`), `UPDATE audio_lessons SET transcript_status='none' WHERE …='processing'` (`:76-79`), `CREATE TABLE IF NOT EXISTS` + index (`:80-94`), `SELECT COUNT(*) FROM offline_dictionary` (`:96-98`), conditional reseed batch (`:99-118`), plus `catch (_) {}` (`:119`). `app/lib/core/database/user_data_storage.dart:33-74` (repair join + per-row `jsonDecode`/`jsonEncode`/`UPDATE`, inside a transaction).

**Evidence / trigger.** `onOpen` is the hot path for every app start (and every reopen after `close()` in tests). The repair join is required only once after a path migration; afterwards it scans the join, parses each lesson's window JSON and compares paths, forever. The dictionary work issues a `COUNT(*)` (small: 31 curated rows) and a write every open; the `UPDATE` writes only when rows match, but still issues a write statement. The whole block is inside `onOpen`, so it delays every `AppDatabase.instance.database` first access.

**Impact.** Small but unconditional per-launch cost and write churn; grows with number of lessons that have window state (JSON decode per lesson). The `catch (_) {}` means a persistent failure (e.g. schema weirdness) is invisible.

**Fix.** Gate the repair with a one-time marker: write `app_settings['whisper_window_paths_version'] = '1'` after a successful repair and skip when present (repair is idempotent, so this is safe); alternatively run it from the migration only (`_prepareDatabase` already rewrites `audio_lessons.local_path`, so it can also rewrite the window state there and this whole onOpen step disappears). Move the transcript-status reset to a one-shot "post-crash recovery" marker or leave it (cheap), and remove the broad `catch` so seeding failures get logged.

**Verification.** Code reading; `user_data_storage_test.dart:104-159` covers repair correctness/idempotency; no test asserts it runs only once.

---

### DB-14 — Low — Missing indexes on `audio_segments(lesson_id)` and ordering columns

**Location.** `app/lib/core/database/app_database.dart:208-223` (`audio_segments` DDL: only PK on `id`, plus FK on `lesson_id` — SQLite does **not** auto-index FK columns), `:160-166` (`recent_searches.searched_at`), `:258-268` (`collection_clips.created_at`). Queries: `lesson_repository.dart:188-198` (`WHERE lesson_id ORDER BY start_ms`), `:296-303` (delete by lesson), `:282-287`; `collection_repository.dart:63-72` (`ORDER BY created_at DESC, id DESC`).

**Evidence / trigger.** No `CREATE INDEX` exists for `audio_segments.lesson_id`/`start_ms` anywhere in `app/lib` (grep `CREATE INDEX` returns only dictionary indexes). Every lesson open, cut commit and lesson delete scans all segments of all lessons; `collection_clips` and `recent_searches` ordering scans their whole tables.

**Impact.** Today's data sets are small (hundreds–thousands of cuts) so this is <10 ms; it becomes a progressive slowdown as lessons/cuts/clips accumulate. Low now, cheap to fix with the DB-05/DB-12 v5 migration.

**Fix.** `CREATE INDEX IF NOT EXISTS idx_segments_lesson ON audio_segments(lesson_id, start_ms);` and `idx_recent_searches_time ON recent_searches(searched_at DESC);` `idx_clips_created ON collection_clips(created_at DESC);` in `onUpgrade` v5.

**Verification.** Code reading + grep for index creation.

---

### DB-15 — Low — Interrupted import can orphan a copied lesson file; no lessons-dir sweep

**Location.** `app/lib/features/navigation/main_scaffold.dart:208-255`: `lessonsDir.create` → `File(originalPath).copy(targetPath)` (`:220`) → duration probe → `lessonRepo.saveLesson` (`:254`) → `setAudioFingerprint` (`:255`). On exception the imported copy is not removed (`catch` only shows a SnackBar, `:268-272`). Only `deleteLesson` removes a lesson's file (`lesson_repository.dart:168-176`); nothing sweeps unreferenced files in `lessons/`.

**Evidence / trigger.** Kill the process (or throw during `saveLesson`/duration probe, e.g. DB full) between the copy and the DB insert. The copied audio stays in `JLexa/lessons/` with no DB row, is never listed, never deleted, and will be copied again by a later migration. `findByAudioFingerprint` only looks at DB rows, so re-import duplicates it.

**Impact.** Leaked user storage (audio files can be tens–hundreds of MB) with no in-app way to reclaim it. Collection clips have exactly this recovery (`collection_repository.dart:118-148`), lessons don't.

**Fix.** Write the DB row first (with a pending state) and commit the file under the row's id, or run a startup sweep for files under `lessons/` that no `audio_lessons.local_path` references and that are older than a grace period (mirroring the collection recovery pattern).

**Verification.** Code reading; `lesson_deletion_test.dart` covers deletion only.

---

### DB-16 — Low — No debounce on dictionary search; enabled-dictionary set re-queried per keystroke

**Location.** `app/lib/features/dictionary/dictionary_screen.dart:164` (`onChanged: _controller.onQueryChanged`), `app/lib/features/dictionary/dictionary_controller.dart:107-122` (`searchSuggestions` per change), `app/lib/core/dictionary/dictionary_repository.dart:50-59` (`_enabledBuiltins` → `dictionaries.list()` on every call), `:150-190` (then imported-dictionary suggestions, curated memory scan, offline table query, ECDICT query).

**Evidence / trigger.** Each keystroke issues at least two DB round trips (`dictionaries.list()` + suggestions) plus possible `offline_dictionary`/ECDICT queries. `_enabledBuiltins` is also called by `lookupWord` (`:73`), i.e. one extra write-read per lookup.

**Impact.** On a mid-range device each platform-channel DB call is ~0.5-3 ms, so fast typing produces visible suggestion lag and needless DB traffic; not a correctness issue.

**Fix.** Debounce input (~150-200 ms) before `onQueryChanged`; cache the enabled-builtin set inside `DictionaryRepository` and invalidate it in `setDictionaryEnabled`/`deleteDictionary`/`importDictionary` (which already call `notifyListeners`).

**Verification.** Code reading; `dictionary_store_test.dart` / `dictionary_repository_test.dart` cover behaviour, not latency.

---

### DB-17 — Low — `reviewWord` is a read-modify-write outside a transaction (lost update)

**Location.** `app/lib/core/vocabulary/vocabulary_repository.dart:122-142`: `SELECT … WHERE id=?` → compute `previewReview` → `UPDATE … WHERE id=?`.

**Evidence / trigger.** Two rapid rating taps (or two widgets reviewing the same word, e.g. review screen + background controller refresh) both read the same `reviewCount`/`intervalDays`, then both write; the second write overwrites the first, losing one review and producing an interval as if only one rating happened. No revision/compare-and-set exists.

**Impact.** Rare, user-visible only as a slightly wrong interval/count; no data loss beyond one scheduling step.

**Fix.** Wrap in `db.transaction`, or use `UPDATE … SET review_count = review_count + 1 WHERE id = ? AND review_count = ?` with the expected revision and retry on 0 rows changed. Also disable the rating buttons while a review is in flight (`vocabulary_review_screen.dart` already has `_isSubmittingReview` for the screen path, but the repository is the public API and other callers exist).

**Verification.** Code reading; `vocabulary_change_notifier_test.dart` covers notify-only semantics.

---

### DB-18 — Low — `main()` second half and "Try again" retry are unguarded/re-entrant

**Location.** `app/lib/main.dart:20-53` (only `initialize` is inside try/catch), `:44` (`onPressed: main`), `:64-90` (repo construction, `await aiService.initialize()`, `await modelManager.initialize()`, then `runApp`).

**Evidence / trigger.** If any step after the migration throws (`aiService.initialize` has a catch-all internally, `modelManager.initialize` does not — `model_manager.dart:149-157` awaits a platform channel + directory scan with no try), `main()`'s future rejects with no `runApp` ever called: the user sees only the launch theme (black/stale splash) with no error screen. Separately, tapping "Try again" concurrently re-enters `main`; two `initialize()`/`migrateUserData` calls can run interleaved (staging/rename races, see DB-08), and each failure re-`runApp`s a new tree.

**Impact.** A blank/frozen launch on a non-migration startup failure (low probability but zero UI recoverability); concurrent retries can corrupt the migration staging.

**Fix.** Move all pre-`runApp` awaits inside one try/catch with a single error screen; make "Try again" set a `_retrying` flag and dispose/replace the previous attempt; guard `UserDataStorage.initialize` with a single in-flight future (`_inflight ??= …`).

**Verification.** Code reading; `model_manager_test.dart` does not exercise channel failure at startup.

---

### DB-19 — Low — 9.1 MB ECDICT asset is copied to private storage on the UI isolate on first lookup

**Location.** `app/lib/core/dictionary/bundled_dictionary.dart:13-33`: `rootBundle.load('assets/dictionary/ecdict-v1.db')` (asset is **9,134,080 bytes**, `app/assets/dictionary/ecdict-v1.db`) → write `.part` → rename → `openDatabase(readOnly: true)`.

**Evidence / trigger.** First offline word lookup after install (or after the file is deleted) loads 9.1 MB into the UI isolate and writes it to `getDatabasesPath()` — unrelated to the new shared-data policy (it stays private even after migration) and duplicated per install. The `.part`+rename is atomic, so no corruption, but the initial copy is a multi-hundred-ms jank on the dictionary screen and 9 MB of private storage that is never cleaned or shared. It also means a user backing up `/storage/emulated/0/JLexa` still misses this DB (it is regenerated, so acceptable, but inconsistent).

**Fix.** Ship the dictionary in a path-independent read-only location already available to the app (e.g. Android asset database copied once into `getApplicationSupportDirectory()`, or `AndroidDatabase.fromAsset`), do the copy with progress in an isolate, and document that it is derived data (not part of the user-data folder).

**Verification.** Code reading + asset size from the filesystem.

---

### DB-20 — Low — `onOpen` swallows all errors; programmatic lookups pollute recent searches; all-files permission is a distribution constraint

**Location.** `app/lib/core/database/app_database.dart:76-119` (`try { … } catch (_) {}` around transcript-status reset + offline dictionary creation/seed), `app/lib/core/dictionary/dictionary_repository.dart:61-67` (`lookupWord` → `addRecentSearch` unconditionally, including the refresh path `dictionary_controller.dart:67-81`), `app/android/app/src/main/AndroidManifest.xml:6` (`MANAGE_EXTERNAL_STORAGE`).

**Evidence / trigger.** The `catch (_) {}` hides a failed `UPDATE`/`CREATE`/seed, so a user could see a lesson stuck at "processing" or miss curated offline entries with no diagnostic. `_onDictionariesChanged` (import/delete dictionary) calls `lookupWord`, which re-stamps the recent-search row (and re-inserts it, changing `rowid`) even though the user didn't search. `MANAGE_EXTERNAL_STORAGE` is required for the new data folder; Play restricts it to file-manager-class apps, so this change effectively commits releases to sideload/OEM store distribution and to a per-user system-settings step — a product constraint worth recording (not a code bug per se; no separate `READ_MEDIA_AUDIO`/SAF path is offered for the data folder).

**Impact.** Silent data-layer degradation (Low); noisy recent-search ordering (Low, UX); distribution/compliance risk (note).

**Fix.** Log the seeding failure (`debugPrint`) instead of swallowing; make `addRecentSearch` opt-in (`lookupWord(word, record: false)` for programmatic refreshes); document the permission requirement and make the unsupported state explicit rather than silent on Android < 11 (`LearningBackup.kt:79` returns empty below R, so the feature is silently off there).

**Verification.** Code reading; `learning_backup`/`user_data_storage` tests unaffected.

---

## Startup-time performance

### What happens between process start and the first frame (Android, permission granted, legacy data present)

| # | Step | Code | Cost (est.) |
|---|---|---|---|
| 1 | `WidgetsFlutterBinding.ensureInitialized()` | `main.dart:19` | ms |
| 2 | `UserDataStorage.initialize()` → channel `userDataStorage` + `getApplicationDocumentsDirectory` | `user_data_storage.dart:76-95`; `LearningBackup.kt:78-83` | ms |
| 3 | `migrateUserData`: enumerate + copy all `lessons/` + `collection/` files | `user_data_storage.dart:170-184` | read+write = 2N bytes I/O |
| 4 | `_copyVerified` per file: hash source, hash destination | `user_data_storage.dart:247-255` | 2N bytes read + 2N bytes SHA-256 CPU on UI isolate |
| 5 | Copy + hash DBs and journals, `PRAGMA integrity_check` ×1, path rewrite, `wal_checkpoint(TRUNCATE)` | `:186-201,257-294` | DB size read; integrity full scan |
| 6 | rename staging→`/storage/emulated/0/JLexa` | `:206` | ms |
| 7 | `_checkDatabase` per DB: readOnly open + `PRAGMA integrity_check` again | `:218-225,296-306` | DB full scan ×1 |
| 8 | write `selected`, delete private DBs/media, delete owner/handoff | `:227-243` | DB + media delete |
| 9 | `await aiService.initialize()` — opens app DB (runs `onOpen` repair + seed), **loads native LLM and Whisper models** | `main.dart:70`; `ai_service.dart:85-…` | seconds (AI auditor's scope) |
| 10 | `await modelManager.initialize()` — SAF restore, stale `.part` scan, model inventory | `main.dart:78`; `model_manager.dart:149-157` | tens–hundreds of ms (AI auditor's scope) |
| 11 | `runApp` → first frame (all five tabs built, see DB-06) | `main.dart:80`; `main_scaffold.dart:311-377` | ms + DB reads |

**Quantified model for step 3-5, per 100 MB of media:** ~100 MB read + 100 MB write (staging→external FUSE), + 100 MB read + hash (source), + 100 MB read + hash (destination). So **≈300 MB of reads, 100 MB of writes and 200 MB of SHA-256 over a 100 MB payload**, i.e. 4-12 s per 100 MB at typical phone FUSE (30-100 MB/s) and Dart SHA-256 (200-400 MB/s, estimate). A 500 MB audio library is a ~20-60 s frozen launch screen on the very launch where the user enables the feature; a 3-lesson library (the Honor test device per `agents.md`) with ~20 MB of audio is ~1-3 s. The two `integrity_check` passes add a full DB scan each — tens of ms for typical sizes.

**Second and later launches:** if migration succeeded, `migrateUserData` returns at `:215-216` after a handful of `exists()` syscalls (sub-ms) — good. If it **failed**, every launch pays step 3-5 again (DB-03).

**Files that are (correctly) *not* copied:** model weights live outside `_mediaFolders` (SAF-selected folder), so the multi-GB GGUF files are not part of the migration — a good decision. `waveforms/` is also not copied, but that is the regression in DB-04.

**Cheapest wins, ranked:** (1) run the migration after first frame with progress; (2) stream-copy + single hash pass (or hash only DBs) to cut I/O in half and CPU in half; (3) rename/move within the same volume where possible instead of copy (private→external is cross-volume on Android, so not applicable — but `collection/` and `lessons/` are already on the shared volume after the first migration); (4) merge the duplicate `integrity_check`; (5) persist an attempt marker to avoid repeated full retries; (6) lazy-build tabs so step 11 does not read vocabulary/collection/chat at startup.

*Out-of-scope but adjacent startup cost (flagged to the AI/audio auditors):* `lesson_repository.audioFingerprint` (`lesson_repository.dart:36-37`) hashes the picked file on the UI isolate, and `findByAudioFingerprint` (`:51-70`) lazily SHA-256-hashes **every legacy lesson** on the first import after upgrade (`main_scaffold.dart:201-202`). That can freeze the import flow for seconds on a large library.

---

## Checked and found clean

The following were reviewed line by line in the scoped files and are, as far as static analysis can establish, correct. They are listed so the Lead does not re-audit them.

1. **SQL injection / argument binding.** All scoped queries use `?` + `whereArgs` (dictionary, vocabulary, chat, collection, settings). The only interpolation-like constructs are database-column concatenation (`'whisper_windows_' || l.id`), a computed key argument (`'whisper_windows_$lessonId'`), and the `'$prefix\uffff'` range bound passed as an argument — no user text is concatenated into SQL. No injection found.
2. **Migration commit ordering / crash recovery.** The ready marker is written inside the staging dir **before** the rename (`user_data_storage.dart:203-206`); the private handoff marker is written **before** the rename (`:205`); the `selected` marker is written **before** any private original is deleted (`:227` vs `:228-240`). Every crash point I walked either leaves the originals untouched (staging deleted in `finally`, `:207-212`) or is completed on the next launch by the cleanup branch (`:215-243`, including the `handoff` exception at `:126-133`). Byte verification before deletion is correct (`:247-255`).
3. **Staging/owner recovery.** An interrupted staging directory is reused only when it carries the owner marker; otherwise it is deleted and recreated (`:149-158`); unrelated folders are protected (`:141-148`).
4. **Path rewriting in migration and window repair.** `_prepareDatabase` rewrites `audio_lessons.local_path` from the legacy `lessons/` root to the destination root in a transaction, skipping paths outside the root (`:257-285`). `repairWhisperWindowPaths` computes exactly the inverse mapping, verifies `version == 1`, `duration == duration_ms` and `path == oldPath` before updating, ignores invalid JSON, and is idempotent (`user_data_storage.dart:33-74`; covered by `user_data_storage_test.dart:104-159`). Parameterised UPDATE by `key`.
5. **`onOpen` repair placement.** It runs before any feature reads `app_settings`, and it runs inside `Database` (not while another DB handle is open), so the repair is visible to the first `WhisperWindowSession` read. Correctness of the repair is fine (only its per-open repetition is a finding, DB-13).
6. **Schema version gating.** `version: 4`; `onCreate` builds the current schema; `onUpgrade` adds v2 columns with the documented `cuts_initialized=1` backfill for pre-existing rows, v3 `source_hash` + conversations, v4 collection tables (`app_database.dart:33-66,124-247`). `collection_migration_test.dart` empirically verifies v3→v4 preservation. No missing upgrade step found. `onConfigure` enables FK enforcement, and the only FK (`audio_segments.lesson_id`) is redundantly deleted with the lesson (`lesson_repository.dart:156-166`). No `onDowngrade` hazard beyond the usual (old DB < app version only).
7. **Transaction boundaries in data writes.** Whisper window completion commits cuts + settings atomically with a revision compare-and-set (`lesson_repository.dart:274-318`); dictionary import/delete are single transactions with rollback; chat saves are serialised through a static write chain and update-or-insert inside a transaction (`chat_repository.dart:63-84`); collection save/delete order files and rows so restart recovery can resolve either crash (`.deleted` rename-then-row-delete-then-file-delete, `collection_repository.dart:208-239`, plus `_recoverFiles`). No lost-update window found in those flows.
8. **`notifyListeners` after `dispose`.** `HomeController`, `VocabularyController`, `DictionaryController` and `CollectionRepository` all guard notifications with an `_isDisposed` flag and remove their repository listeners in `dispose` (`home_controller.dart:29-41`, `vocabulary_controller.dart:104-118`, `dictionary_controller.dart:458-476`, `collection_repository.dart:241-245`). No unguarded DB write whose failure would escape as an unhandled async error was found in scope.
9. **SRS math.** `SimpleSrsScheduler` clamps ease to 1.3-3.0, never produces a negative/zero interval except the intentional "again → 10 minutes" path, `next_review` is always set, and epoch-based serialisation is timezone-safe (`srs_scheduler.dart:11-79`; `vocabulary_models.dart:86-131`). DST can shift an interval by at most one hour because `Duration(days:)` is absolute time — acceptable. Tested by `srs_scheduler_test.dart`.
10. **Backup filename/path handling.** `snapshotLearningData` strips `local_path`/`waveform_cache_path` and replaces them with `archive_path`; collection clip names are validated to a basename ending in `.wav` before being used (`learning_backup.dart:70-81`); archive entries are de-duplicated by a monotonically increasing index (`:53`); missing audio is counted rather than throwing (`:43-48`). The Kotlin writer streams media straight into the zip on a background thread and deletes the partial document on failure (`LearningBackup.kt:96-125`).
11. **Chat ordering/persistence.** Conversation saves, list and delete are serialised on one static future chain; a stale history snapshot is re-fetched before use in the controller (`chat_repository.dart:63-110`; `chat_persistence_test.dart` passes).
12. **Migration test coverage that does exist.** Successful end-to-end move + idempotent second call, Whisper-window path repair (including the duration-mismatch guard), and the non-empty destination refusal are all covered (`user_data_storage_test.dart`). This is what made the *untested* recovery branches in DB-01/DB-03 stand out.
13. **`_copyVerified` behaviour.** Symlinks are rejected (`user_data_storage.dart:176-178`), parent directories are created, and a mismatch throws before the marker write — so a bad copy can never be promoted.
14. **No repeated database opens.** `AppDatabase`, `DictionaryStore` and `BundledDictionary` each cache their open future and reset it on failure (`app_database.dart:20-24`, `dictionary_store.dart:46-49`, `bundled_dictionary.dart:11-17`).

---

## Verification performed

- `flutter analyze` (from `app/`) → **No issues found!** (8.6 s).
- Targeted tests (from `app/`, per scope): `user_data_storage_test.dart`, `learning_backup_test.dart`, `dictionary_store_test.dart`, `dictionary_repository_test.dart`, `collection_migration_test.dart`, `collection_repository_test.dart`, `chat_persistence_test.dart`, `vocabulary_change_notifier_test.dart`, `srs_scheduler_test.dart` → **36 passed, 0 failed** (`flutter test --concurrency=1`).
- A pre-existing baseline log in `artifacts/audit-test-baseline.log` records the full suite at **466 passed, 0 failed** — used only as context; not re-run by this auditor (full suite is out of scope).
- Static evidence: `git log -8`, `git show 0afe97e`, `git show 02ebabc`, targeted `grep` of schema/index/query/`path_provider` usage, and line-by-line reading of the files above. Asset size of `app/assets/dictionary/ecdict-v1.db` = 9,134,080 bytes.
- **Limits:** no Android device/emulator was available to this auditor, so DB-02 timings, DB-08 app-clone behaviour, and the ANR claim are cost models / needs-verification, explicitly labelled above. Everything else is established from code. No source or test file was modified; this report is the only write.
