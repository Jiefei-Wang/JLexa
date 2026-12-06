import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../core/ai/ai_models.dart';
import '../../core/ai/ai_service.dart';
import '../../core/ai/native_ai_bridge.dart';
import '../../core/ai/prompt_builder.dart';
import '../../core/audio/audio_models.dart';
import '../../core/audio/audio_energy_service.dart';
import '../../core/audio/audio_service.dart';
import '../../core/audio/cut_editor.dart';
import '../../core/audio/lesson_repository.dart';
import '../../core/audio/snap_to_speech.dart';
import '../../core/audio/waveform_service.dart';
import '../../core/audio/whisper_window_session.dart';

class RepeaterController extends ChangeNotifier {
  final LessonRepository lessonRepo;
  final AudioService audioService;
  final WaveformService waveformService;
  final AiService aiService;
  final ISnapToSpeechService snapToSpeechService =
      AmplitudeSnapToSpeechService();
  final _uuid = const Uuid();

  AudioLesson? _lesson;
  List<AudioSegment> _segments = [];
  List<double> _fullWaveformPeaks = [];
  bool _snapToSpeechEnabled = false;
  bool _isAiCardExpanded = true;
  String _aiExplanation = '';
  bool _isAiGenerating = false;
  bool _isLoading = false;
  bool _isWaveformLoading = false;
  bool _autoTranscribe = false;
  int _autoPreferenceGeneration = 0;
  bool _isEditingCuts = false;
  CutBoundarySession? boundarySession;
  bool get isEditingCuts => _isEditingCuts;
  String? _visibleTranscriptCutId;

  String? _notice;

  TranscriptionState _transcriptionState = TranscriptionState.idle;
  double _transcriptionProgress = 0.0;
  String? _transcriptionError;
  int _transcriptionGeneration = 0;
  String? _activeTranscriptionRequestId;
  String? _transcribingLessonId;
  Completer<void>? _transcriptionCompleter;

  int _loadGeneration = 0;
  String? _activeSegmentId;
  String? _selectedSegmentId;
  int _aiExplanationGeneration = 0;
  int _lastPersistedPositionMs = -1;
  DateTime _lastPersistTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastPersistWrite = DateTime.fromMillisecondsSinceEpoch(0);
  bool _durationPersisted = false;

  /// Playback position changes at 25 Hz; only widgets that need the playhead
  /// should listen to this instead of rebuilding the whole screen.
  final ValueNotifier<int> positionNotifier = ValueNotifier<int>(0);
  int _lastPositionNotified = -1;
  bool? _lastPlayingNotified;
  int? _lastDurationNotified;
  String? _lastSegmentNotified;

  // Item 18: Surface audio load errors
  String? _audioLoadError;

  AudioLesson? get lesson => _lesson;
  bool get needsInitialCuts =>
      _lesson?.cutsInitialized == false && _segments.isEmpty;
  List<AudioSegment> get segments => _windowSession == null
      ? (isWindowProcessing ? const [] : _segments)
      : _segments.where(_windowSession!.isCutVisible).toList();
  WhisperWindowSession? _windowSession;
  bool _segmentationStarting = false;
  Future<void>? _windowStopping;
  bool _syncingWindow = false;
  bool get isWindowProcessing =>
      aiService.whisperSegmentationEnabled &&
      _lesson != null &&
      (_isLoading ||
          _isWaveformLoading ||
          _segmentationStarting ||
          (_windowSession?.pending ?? false));
  String? get segmentationError => _windowSession?.error;
  bool get canEditCuts => !_isEditingCuts && !isWindowProcessing;

  bool _observedSegmentationEnabled = false;
  String? _observedSpeechPath;
  void retryWhisperSegmentation() {
    if (_isEditingCuts ||
        boundarySession != null ||
        _transcriptionState != TranscriptionState.idle) {
      return;
    }
    _windowSession?.retry();
  }

  void _onAiSettingsChanged() {
    final enabled = aiService.whisperSegmentationEnabled;
    final model = aiService.speechEngine.loadedModelPath;
    if (enabled == _observedSegmentationEnabled &&
        model == _observedSpeechPath) {
      return;
    }
    _observedSegmentationEnabled = enabled;
    _observedSpeechPath = model;
    if (!enabled) {
      _stopWindowSession();
      audioService.updateSegments(_segments);
    } else {
      if (_transcriptionState == TranscriptionState.idle &&
          !_isEditingCuts &&
          boundarySession == null) {
        _windowSession?.retry();
      }
      unawaited(_startWindowSession());
    }
    notifyListeners();
  }

  void _stopWindowSession() {
    final session = _windowSession;
    _windowSession = null;
    session?.removeListener(_onWindowUpdate);
    if (session != null) {
      _windowStopping = session.pause();
      session.dispose();
    }
  }

  Future<void> _startWindowSession() async {
    if (_isDisposed ||
        boundarySession != null ||
        !aiService.whisperSegmentationEnabled ||
        _isLoading ||
        _isWaveformLoading ||
        _lesson == null ||
        durationMs <= 0 ||
        _windowSession != null ||
        _segmentationStarting) {
      return;
    }
    final generation = _loadGeneration;
    _segmentationStarting = true;
    notifyListeners();
    await _windowStopping;
    if (_isDisposed ||
        generation != _loadGeneration ||
        !aiService.whisperSegmentationEnabled) {
      _segmentationStarting = false;
      if (!_isDisposed) unawaited(_startWindowSession());
      return;
    }
    final targetLesson = _lesson!;
    final session = WhisperWindowSession(
      // Decoder padding can change the reported length by a few milliseconds.
      // Use the persisted timeline so toggling/reopening retains completed work.
      lesson: targetLesson,
      repository: lessonRepo,
      ai: aiService,
      cuts: List.of(_segments),
      loadEnergy: Platform.isAndroid
          ? (start, end) =>
                AudioEnergyService.load(targetLesson.localPath, start, end)
          : null,
    );
    _windowSession = session;
    session.addListener(_onWindowUpdate);
    await session.initialize(positionMs);
    _segmentationStarting = false;
    if (_isDisposed ||
        generation != _loadGeneration ||
        !identical(session, _windowSession)) {
      if (!_isDisposed) unawaited(_startWindowSession());
      return;
    }
    _onWindowUpdate();
    if (_transcriptionState == TranscriptionState.idle) session.resume();
  }

  void _onWindowUpdate() {
    if (_syncingWindow ||
        _windowSession == null ||
        _isDisposed ||
        boundarySession != null) {
      return;
    }
    _syncingWindow = true;
    final revealedId = _visibleTranscriptCutId;
    _segments = _windowSession!.cuts;
    if (!_segments.any((c) => c.id == _selectedSegmentId)) {
      _selectedSegmentId = null;
    }
    // Playback geometry always uses the complete cut set. The window filter
    // used by the getter is display-only; pushing it here would remove the
    // active cut (and its playback end) while its window is still pending.
    audioService.updateSegments(_segments);
    final cut = currentSegment;
    _visibleTranscriptCutId =
        cut?.hasValidTranscript == true &&
            (_autoTranscribe || revealedId == cut!.id)
        ? cut!.id
        : null;
    _syncingWindow = false;
    notifyListeners();
  }

  void _resumeWindowSession() {
    final session = _windowSession;
    if (session == null) return;
    session.cuts = List.of(_segments);
    _onWindowUpdate();
    if (!_isEditingCuts && boundarySession == null) session.resume();
  }

  List<double> get fullWaveformPeaks => _fullWaveformPeaks;
  bool get snapToSpeechEnabled => _snapToSpeechEnabled;
  bool get isAiCardExpanded => _isAiCardExpanded;
  String get aiExplanation => _aiExplanation;
  bool get isAiGenerating => _isAiGenerating;
  bool get isLoading => _isLoading;
  bool get isWaveformLoading => _isWaveformLoading;
  bool get autoTranscribe => _autoTranscribe;
  String? get notice => _notice;
  bool get isWhisperBusyElsewhere =>
      _transcribingLessonId != null && _transcribingLessonId != _lesson?.id;
  TranscriptionState get transcriptionState =>
      (_lesson?.id == _transcribingLessonId)
      ? _transcriptionState
      : TranscriptionState.idle;
  bool get isTranscribing =>
      (_lesson?.id == _transcribingLessonId) &&
      _transcriptionState == TranscriptionState.transcribing;
  double get transcriptionProgress =>
      (_lesson?.id == _transcribingLessonId) ? _transcriptionProgress : 0.0;
  String? get transcriptionError => _transcriptionError;
  String? get audioLoadError => _audioLoadError;
  bool get hasAudioLoadError => _audioLoadError != null;

  int get positionMs => (audioService.currentLesson?.id == _lesson?.id)
      ? audioService.positionMs
      : (_lesson?.currentPositionMs ?? 0);
  int get durationMs =>
      (audioService.currentLesson?.id == _lesson?.id &&
          audioService.durationMs > 0)
      ? audioService.durationMs
      : (_lesson?.durationMs ?? 0);
  bool get isPlaying =>
      (audioService.currentLesson?.id == _lesson?.id) && audioService.isPlaying;
  bool get isRepeatOne =>
      (audioService.currentLesson?.id == _lesson?.id) &&
      audioService.isRepeatOne;
  AudioSegment? get currentSegment {
    if (audioService.currentLesson?.id != _lesson?.id || isWindowProcessing) {
      return null;
    }
    if (_selectedSegmentId != null) {
      for (final cut in _segments) {
        if (cut.id == _selectedSegmentId) return cut;
      }
    }
    return audioService.currentSegment;
  }

  AudioSegment? get visibleTranscriptSegment {
    final cut = currentSegment;
    return cut != null &&
            cut.id == _visibleTranscriptCutId &&
            cut.hasValidTranscript
        ? cut
        : null;
  }

  bool get canAddCut => _lesson != null && canEditCuts;
  bool get canDeleteCut => currentSegment != null && canEditCuts;

  RepeaterController({
    required this.lessonRepo,
    required this.audioService,
    required this.waveformService,
    required this.aiService,
    AudioLesson? initialLesson,
  }) {
    audioService.addListener(_onAudioServiceUpdate);
    aiService.addListener(_onAiSettingsChanged);
    _observedSegmentationEnabled = aiService.whisperSegmentationEnabled;
    _observedSpeechPath = aiService.speechEngine.loadedModelPath;
    _loadAutoPreference();
    if (initialLesson != null) {
      loadLesson(initialLesson);
    }
  }

  Future<void> _loadAutoPreference() async {
    final generation = _autoPreferenceGeneration;
    final stored = await lessonRepo.getSetting('repeater_auto_transcribe');
    if (_isDisposed || generation != _autoPreferenceGeneration) return;
    _autoTranscribe = stored == 'true';
    final cut = currentSegment;
    _visibleTranscriptCutId = _autoTranscribe && cut?.hasValidTranscript == true
        ? cut!.id
        : null;
    if (!_isDisposed) notifyListeners();
  }

  void _onAudioServiceUpdate() {
    if (_lesson == null || audioService.currentLesson?.id != _lesson?.id) {
      return;
    }
    _checkPersistPosition();
    _checkPersistDuration();
    if (audioService.isPlaying) _selectedSegmentId = null;
    final newSegId = currentSegment?.id;
    if (newSegId != _activeSegmentId) {
      debugPrint(
        '[JLexaWhisper] active cut changed from=$_activeSegmentId to=$newSegId '
        'state=$_transcriptionState generation=$_transcriptionGeneration',
      );
      _activeSegmentId = newSegId;
      _invalidateExplanation();
      ++_transcriptionGeneration;
      unawaited(cancelTranscription());
      final cut = currentSegment;
      _visibleTranscriptCutId =
          _autoTranscribe && cut?.hasValidTranscript == true ? cut!.id : null;
    }
    if (!_syncingWindow && boundarySession == null) {
      _windowSession?.updatePosition(positionMs);
    }
    final position = positionMs;
    if (position != _lastPositionNotified) {
      _lastPositionNotified = position;
      positionNotifier.value = position;
    }
    final playing = audioService.isPlaying;
    final duration = durationMs;
    if (playing != _lastPlayingNotified ||
        duration != _lastDurationNotified ||
        newSegId != _lastSegmentNotified) {
      _lastPlayingNotified = playing;
      _lastDurationNotified = duration;
      _lastSegmentNotified = newSegId;
      notifyListeners();
    }
  }

  // Item 14: Simplified position persistence — throttle to every 5s during playback
  void _checkPersistPosition() {
    if (_lesson == null || audioService.currentLesson?.id != _lesson?.id) {
      return;
    }
    final now = DateTime.now();
    if (!audioService.isPlaying) {
      // Always persist on pause/stop
      _persistPositionNow();
    } else if (now.difference(_lastPersistTime).inSeconds >= 5) {
      _persistPositionNow();
    }
  }

  void _persistPositionNow({bool force = false}) {
    if (_lesson == null ||
        _isDisposed ||
        audioService.currentLesson?.id != _lesson!.id) {
      return;
    }
    final currentPos = positionMs;
    if (currentPos == _lastPersistedPositionMs) return;
    final now = DateTime.now();
    // Scrubbing emits a seek per pointer move. Coalesce those writes unless
    // the caller is committing a final position.
    if (!force &&
        now.difference(_lastPersistWrite).inMilliseconds < 500) {
      return;
    }
    _lastPersistedPositionMs = currentPos;
    _lastPersistTime = now;
    _lastPersistWrite = now;
    lessonRepo.updateLessonPosition(_lesson!.id, currentPos);
  }

  /// Persists the current playhead regardless of the scrub write throttle.
  void persistCurrentPosition() => _persistPositionNow(force: true);

  // Item 17: Persist actual player-reported duration when metadata had zero/wrong value
  void _checkPersistDuration() {
    if (_lesson == null ||
        _durationPersisted ||
        audioService.currentLesson?.id != _lesson?.id) {
      return;
    }
    final playerDurationMs = audioService.durationMs;
    if (playerDurationMs > 0 &&
        (_lesson!.durationMs == 0 ||
            (_lesson!.durationMs - playerDurationMs).abs() > 1000)) {
      _durationPersisted = true;
      lessonRepo.updateLessonDuration(_lesson!.id, playerDurationMs);
      _lesson = _lesson!.copyWith(durationMs: playerDurationMs);
      unawaited(_startWindowSession());
    }
  }

  Future<void> clearLesson() async {
    _stopWindowSession();
    _loadGeneration++;
    _lesson = null;
    _segments = [];
    _fullWaveformPeaks = [];
    _activeSegmentId = null;
    _selectedSegmentId = null;
    _visibleTranscriptCutId = null;
    _transcriptionError = null;
    _audioLoadError = null;
    _durationPersisted = false;
    _lastPersistedPositionMs = -1;
    _isLoading = false;
    _isWaveformLoading = false;

    _invalidateExplanation();

    await audioService.clearLesson();
    notifyListeners();
  }

  // Non-blocking atomic lesson load
  Future<void> loadLesson(AudioLesson lesson) async {
    if (boundarySession != null) await setBoundaryEditing(false);
    // 1. Persist previous lesson position before switching only if audio matched
    final oldLesson = _lesson;
    if (oldLesson != null && audioService.currentLesson?.id == oldLesson.id) {
      final currentPos = positionMs;
      if (currentPos != _lastPersistedPositionMs) {
        _lastPersistedPositionMs = currentPos;
        _lastPersistTime = DateTime.now();
        lessonRepo.updateLessonPosition(oldLesson.id, currentPos);
      }
    }

    _stopWindowSession();
    final currentGen = ++_loadGeneration;
    _isLoading = true;
    _lesson = lesson;
    _segments = [];
    _fullWaveformPeaks = [];
    _activeSegmentId = null;
    _selectedSegmentId = null;
    _transcriptionError = null;
    _audioLoadError = null;
    _durationPersisted = false;
    _lastPersistedPositionMs = -1;

    // Cancel active AI explanation for old lesson
    _invalidateExplanation();

    notifyListeners();

    try {
      final stored = await lessonRepo.getLesson(lesson.id);
      if (currentGen != _loadGeneration) return;
      _lesson = stored ?? lesson;
      // Step 1: Load segments from DB
      final segs = await lessonRepo.getSegmentsForLesson(lesson.id);
      if (currentGen != _loadGeneration) return;
      _segments = segs;

      // Step 2: Load audio in AudioService
      try {
        await audioService.loadLesson(_lesson!, _segments);
      } catch (e) {
        _audioLoadError = 'Failed to load audio: $e';
      }
      if (currentGen != _loadGeneration) return;

      // Step 3: Show the lesson UI immediately
      _activeSegmentId = audioService.currentSegment?.id;
      final activeCut = audioService.currentSegment;
      _visibleTranscriptCutId =
          _autoTranscribe && activeCut?.hasValidTranscript == true
          ? activeCut!.id
          : null;
      _isLoading = false;
      notifyListeners();

      // Step 4: Load waveform asynchronously
      _isWaveformLoading = true;
      notifyListeners();

      try {
        final waveformLesson = _lesson!;
        final peaks = await waveformService.extractAndCacheWaveform(
          waveformLesson.localPath,
          waveformLesson.id,
          waveformLesson.durationMs,
        );
        if (currentGen != _loadGeneration) return;
        _fullWaveformPeaks = peaks;
      } catch (_) {}

      if (needsInitialCuts && _fullWaveformPeaks.isNotEmpty) {
        await _initializeCutsFromDetectedSpeech(currentGen);
      }
    } catch (_) {
      _isLoading = false;
    }

    if (currentGen == _loadGeneration) {
      _isLoading = false;
      _isWaveformLoading = false;
      notifyListeners();
      await _startWindowSession();
    }
  }

  Future<void> transcribeCurrentCut({bool automatic = false}) async {
    if (!canEditCuts || _isLoading || boundarySession != null) return;
    final cut = currentSegment;
    if (_lesson == null || cut == null) {
      _transcriptionError = 'Move the playhead into a cut before transcribing.';
      notifyListeners();
      return;
    }
    if (cut.hasValidTranscript) {
      _visibleTranscriptCutId = cut.id;
      _transcriptionError = null;
      notifyListeners();
      return;
    }
    if (!aiService.speechEngine.isLoaded) {
      _transcriptionError =
          'Whisper speech model not loaded. Please select a model in Settings.';
      notifyListeners();
      return;
    }
    if (_transcriptionState != TranscriptionState.idle) {
      if (isWhisperBusyElsewhere) {
        _transcriptionError = 'Whisper is busy transcribing another lesson.';
        notifyListeners();
      }
      return;
    }

    if (_windowSession != null) await _windowSession!.pause();
    if (_isDisposed || currentSegment?.id != cut.id) {
      _resumeWindowSession();
      return;
    }
    // Capture immutable operation identity. Only this cut/revision/model may
    // consume the result.
    final targetLesson = _lesson!;
    final targetLessonId = targetLesson.id;
    final targetAudioPath = targetLesson.localPath;
    final targetCutId = cut.id;
    final targetRevision = cut.revision;
    final targetStartMs = cut.startMs;
    final targetEndMs = cut.endMs;
    final targetModelId = aiService.speechEngine.loadedModelPath ?? '';
    final operationId = ++_transcriptionGeneration;
    debugPrint(
      '[JLexaWhisper] transcription start cut=$targetCutId '
      'revision=$targetRevision generation=$operationId automatic=$automatic',
    );
    final reqId = const Uuid().v4();
    _activeTranscriptionRequestId = reqId;
    _transcribingLessonId = targetLessonId;
    final completer = Completer<void>();
    _transcriptionCompleter = completer;

    _transcriptionState = TranscriptionState.transcribing;
    _transcriptionProgress = 0.0;
    _transcriptionError = null;
    notifyListeners();

    try {
      void onProgress(double p) {
        if (operationId != _transcriptionGeneration) return;
        _transcriptionProgress = p;
        notifyListeners();
      }

      final engine = aiService.speechEngine;
      final recognized = engine is NativeWhisperEngine
          ? await engine.transcribeCut(
              audioPath: targetAudioPath,
              lessonId: targetLessonId,
              cutId: targetCutId,
              cutRevision: targetRevision,
              startMs: targetStartMs,
              endMs: targetEndMs,
              modelId: targetModelId,
              requestId: reqId,
              nThreads:
                  aiService.llamaRuntimeSettings.threads ??
                  aiService.settings.threads,
              onProgress: onProgress,
            )
          : await engine.transcribeAudio(
              audioPath: targetAudioPath,
              lessonId: targetLessonId,
              requestId: reqId,
              nThreads:
                  aiService.llamaRuntimeSettings.threads ??
                  aiService.settings.threads,
              onProgress: onProgress,
            );

      // If cancelled while transcribeAudio was finishing, reject result
      if (_transcriptionState == TranscriptionState.cancelling) {
        throw const AiCancelledException();
      }

      // A cut/lesson switch invalidates the operation even when the native
      // engine races cancellation and returns a plausible final result.
      // Never persist that stale text into the cut it was started for.
      if (operationId != _transcriptionGeneration ||
          _lesson?.id != targetLessonId) {
        debugPrint(
          '[JLexaWhisper] rejected stale result cut=$targetCutId '
          'operation=$operationId current=$_transcriptionGeneration',
        );
        return;
      }

      final currentIndex = _segments.indexWhere(
        (s) => s.id == targetCutId && s.revision == targetRevision,
      );
      if (currentIndex < 0) return;
      final combinedText = recognized
          .map((s) => s.text.trim())
          .where((s) => s.isNotEmpty)
          .join(' ');
      final combinedTokens = recognized.expand((s) => s.tokens).toList();
      final validConfidences = combinedTokens
          .map((t) => t.confidence)
          .where((c) => c >= 0 && c <= 1)
          .toList();
      final confidence = validConfidences.isEmpty
          ? -1.0
          : validConfidences.reduce((a, b) => a + b) / validConfidences.length;
      final updated = _segments[currentIndex].copyWith(
        text: combinedText,
        tokens: combinedTokens,
        confidence: confidence,
        transcriptCutRevision: targetRevision,
        transcriptModelId: targetModelId,
      );
      await lessonRepo.updateSegment(updated);

      if (operationId == _transcriptionGeneration &&
          _lesson?.id == targetLessonId &&
          currentSegment?.id == targetCutId &&
          currentSegment?.revision == targetRevision) {
        _segments[currentIndex] = updated;
        audioService.updateSegments(_segments);
        _visibleTranscriptCutId = automatic && !_autoTranscribe
            ? null
            : targetCutId;
        _transcriptionError = combinedText.isEmpty
            ? 'No speech was recognized in this cut.'
            : null;
      }
    } catch (e) {
      if (e is AiCancelledException ||
          e.toString().contains('cancel') ||
          _transcriptionState == TranscriptionState.cancelling) {
        if (operationId == _transcriptionGeneration &&
            _lesson?.id == targetLessonId) {
          _transcriptionError = null;
        }
      } else if (e is PlatformException &&
              (e.code.toLowerCase() == 'busy' ||
                  e.message?.toLowerCase().contains('busy') == true) ||
          e is AiBusyException ||
          e.toString().toLowerCase().contains('busy')) {
        // BUSY is a retryable temporary state, NOT a transcription failure!
        if (operationId == _transcriptionGeneration) {
          _transcriptionError = 'Whisper is busy finishing another transcription. Please try again.';
        }
      } else {
        if (operationId == _transcriptionGeneration) {
          _transcriptionError = e.toString();
        }
      }
    } finally {
      if (!completer.isCompleted) {
        completer.complete();
      }
      if (_transcriptionCompleter == completer) {
        _transcriptionCompleter = null;
        _activeTranscriptionRequestId = null;
        _transcribingLessonId = null;
        _transcriptionState = TranscriptionState.idle;
        _resumeWindowSession();
        notifyListeners();
      }
    }
  }

  Future<void> _initializeCutsFromDetectedSpeech(int loadGeneration) async {
    final target = _lesson;
    if (target == null || target.cutsInitialized) return;
    final regions = waveformService.detectSpeechRegions(
      peaks: _fullWaveformPeaks,
      durationMs: durationMs,
    );
    final cuts = regions
        .map(
          (r) => AudioSegment(
            id: _uuid.v4(),
            lessonId: target.id,
            startMs: r.startMs,
            endMs: r.endMs,
            text: '',
            confidence: -1,
          ),
        )
        .toList();
    if (loadGeneration != _loadGeneration || _lesson?.id != target.id) return;
    await lessonRepo.commitCutSet(target.id, const {}, cuts);
    // The user may have switched lessons while the transaction was running.
    if (loadGeneration != _loadGeneration ||
        _lesson?.id != target.id ||
        _isDisposed) {
      return;
    }
    _lesson = target.copyWith(cutsInitialized: true);
    _segments = cuts;
    audioService.updateSegments(cuts);
  }

  Future<void> _quiesceCutWork() async {
    await _windowSession?.pause();
    ++_transcriptionGeneration;
    _visibleTranscriptCutId = null;
    _invalidateExplanation();
    final pending = _transcriptionCompleter?.future;
    await cancelTranscription();
    if (pending != null) await pending;
  }

  Future<void> resetTranscripts() => _replaceLessonCuts(regenerate: false);
  Future<void> redoSegments() => _replaceLessonCuts(regenerate: true);

  Future<void> _replaceLessonCuts({required bool regenerate}) async {
    if (boundarySession != null) await setBoundaryEditing(false);
    final target = _lesson;
    if (target == null || !canEditCuts || _isWaveformLoading) return;
    _isEditingCuts = true;
    notifyListeners();
    final generation = _loadGeneration;
    final snapshot = [..._segments];
    try {
      await audioService.pause();
      await _quiesceCutWork();
      if (generation != _loadGeneration || _isDisposed) return;
      final cuts = regenerate
          ? waveformService
                .detectSpeechRegions(
                  peaks: _fullWaveformPeaks,
                  durationMs: durationMs,
                )
                .map(
                  (r) => AudioSegment(
                    id: _uuid.v4(),
                    lessonId: target.id,
                    startMs: r.startMs,
                    endMs: r.endMs,
                    text: '',
                    confidence: -1,
                  ),
                )
                .toList()
          : snapshot
                .map(
                  (c) => c.copyWith(
                    revision: c.revision + 1,
                    clearTranscript: true,
                  ),
                )
                .toList();
      await lessonRepo.commitCutSet(target.id, {
        for (final c in snapshot) c.id: c.revision,
      }, cuts);
      await lessonRepo.updateTranscriptStatus(target.id, TranscriptStatus.none);
      if (generation != _loadGeneration || _isDisposed) return;
      _lesson = target.copyWith(cutsInitialized: true);
      _segments = cuts;
      _selectedSegmentId = null;
      audioService.updateSegments(cuts);
      _activeSegmentId = currentSegment?.id;
      _visibleTranscriptCutId = null;
      if (regenerate) {
        _stopWindowSession();
        await lessonRepo.setSetting('whisper_windows_${target.id}', '');
      }
      _notice = regenerate
          ? 'Segments rebuilt from speech pauses.'
          : 'Transcript cache cleared for all segments.';
    } catch (e) {
      _notice = 'Could not save changes: $e';
    } finally {
      _isEditingCuts = false;
      _resumeWindowSession();
      unawaited(_startWindowSession());
      if (!_isDisposed) notifyListeners();
    }
  }

  Future<void> transcribeLesson() => transcribeCurrentCut();

  Future<void> cancelTranscription() async {
    if (_transcriptionState != TranscriptionState.transcribing) return;
    _transcriptionState = TranscriptionState.cancelling;
    notifyListeners();
    try {
      if (_activeTranscriptionRequestId != null) {
        await aiService.speechEngine.cancelRequest(
          _activeTranscriptionRequestId!,
        );
      } else {
        await aiService.speechEngine.cancel();
      }
    } catch (_) {}
  }

  Future<void> prepareLessonDeletion(String lessonId) async {
    // 1. If this lesson is currently transcribing, cancel and await transcription terminal completion
    if (_transcribingLessonId == lessonId) {
      final reqId = _activeTranscriptionRequestId;
      _transcriptionState = TranscriptionState.cancelling;
      notifyListeners();
      if (reqId != null) {
        try {
          await aiService.speechEngine.cancelRequest(reqId);
        } catch (_) {}
      } else {
        try {
          await aiService.speechEngine.cancel();
        } catch (_) {}
      }
      final comp = _transcriptionCompleter;
      if (comp != null && !comp.isCompleted) {
        try {
          await comp.future;
        } catch (_) {}
      }
    }

    // 2. If this lesson is currently active in Repeater/AudioService, clean it up
    if (_lesson?.id == lessonId) {
      await clearLesson();
    }
  }

  void toggleSnapToSpeech() {
    _snapToSpeechEnabled = !_snapToSpeechEnabled;
    notifyListeners();
  }

  void toggleAiCardExpanded() {
    _isAiCardExpanded = !_isAiCardExpanded;
    notifyListeners();
  }

  Future<void> setAutoTranscribe(bool value) async {
    ++_autoPreferenceGeneration;
    _autoTranscribe = value;
    final cut = currentSegment;
    _visibleTranscriptCutId = value && cut?.hasValidTranscript == true
        ? cut!.id
        : null;
    notifyListeners();
    await lessonRepo.setSetting('repeater_auto_transcribe', value.toString());
  }

  Future<void> seekTo(int targetMs) async {
    _selectedSegmentId = null;
    await audioService.seekTo(targetMs);
    _persistPositionNow();
    notifyListeners();
  }

  Future<void> beginWaveformSeek() {
    _selectedSegmentId = null;
    return audioService.beginScrub();
  }

  Future<void> endWaveformSeek() async {
    await audioService.endScrub();
    _persistPositionNow(force: true);
  }

  void togglePlayPause() {
    _selectedSegmentId = null;
    audioService.togglePlayPause();
    _persistPositionNow();
  }

  void toggleRepeatOne() => audioService.toggleRepeatOne();
  bool get isAutoStop => audioService.isAutoStop;
  void toggleAutoStop() => audioService.toggleAutoStop();
  Future<void> previousSentence() => _navigateCut(-1);
  Future<void> nextSentence() => _navigateCut(1);

  Future<void> _navigateCut(int direction) async {
    final selectedIndex = _segments.indexWhere(
      (s) => s.id == _selectedSegmentId,
    );
    _selectedSegmentId = null;
    if (selectedIndex >= 0) {
      // Post-edit selection can differ from a late decoder timestamp.
      final target =
          _segments[(selectedIndex + direction).clamp(0, _segments.length - 1)];
      await seekTo(target.startMs);
    } else if (direction < 0) {
      await audioService.previousSentence();
    } else {
      await audioService.nextSentence();
    }
  }

  Future<void> repeatCurrentSentence() async {
    // Capture the selected cut before releasing a post-edit selection override.
    final cut = currentSegment;
    final lessonId = _lesson?.id;
    if (cut == null) return;
    _selectedSegmentId = null;
    await audioService.seekTo(cut.startMs);
    if (_isDisposed ||
        _lesson?.id != lessonId ||
        currentSegment?.id != cut.id) {
      return;
    }
    await audioService.play();
  }

  Future<void> setBoundaryEditing(bool enabled) async {
    if (enabled) {
      if (!canEditCuts || boundarySession != null) return;
      _isEditingCuts = true;
      final generation = _loadGeneration;
      try {
        await _quiesceCutWork();
        if (_isDisposed || generation != _loadGeneration) return;
        boundarySession = CutBoundarySession(_segments, durationMs);
      } finally {
        _isEditingCuts = false;
      }
      notifyListeners();
      return;
    }
    final session = boundarySession;
    final lessonId = _lesson?.id;
    if (session == null || lessonId == null) return;
    boundarySession = null;
    _isEditingCuts = true;
    try {
      await lessonRepo.commitCutSet(lessonId, {
        for (final c in session.snapshot) c.id: c.revision,
      }, _segments);
    } catch (e) {
      _notice = 'Cut edit was not saved: $e';
      if (!_isDisposed && _lesson?.id == lessonId) {
        _segments = await lessonRepo.getSegmentsForLesson(lessonId);
        audioService.updateSegments(_segments);
      }
    } finally {
      _isEditingCuts = false;
      if (!_isDisposed && _lesson?.id == lessonId) _resumeWindowSession();
      notifyListeners();
    }
  }

  // Item 12: Rewritten segment boundary algorithm — legal range first, then preferences
  Future<void> updateSegmentBounds({
    required String segmentId,
    required int newStartMs,
    required int newEndMs,
    int? expectedRevision,
  }) async {
    final index = _segments.indexWhere((s) => s.id == segmentId);
    if (index == -1 || !canEditCuts) return;

    final session = _windowSession;
    if (boundarySession == null &&
        session != null &&
        session.windows.any(
          (w) =>
              w.intersects(newStartMs, newEndMs) &&
              !session.completed.contains(w.index),
        )) {
      _notice = 'Wait for the neighboring window before extending this cut.';
      notifyListeners();
      return;
    }
    final totalDur = durationMs;
    if (totalDur <= 0) return;
    final original = _segments[index];
    if (expectedRevision != null && original.revision != expectedRevision) {
      return;
    }
    var finalStart = newStartMs.clamp(0, totalDur).toInt();
    var finalEnd = newEndMs.clamp(0, totalDur).toInt();

    // Snap only the side actually moved; the opposite boundary is immutable.
    if (_snapToSpeechEnabled) {
      if (newStartMs != original.startMs && newEndMs == original.endMs) {
        finalStart = snapToSpeechService
            .snapBoundary(
              proposedPositionMs: finalStart,
              waveformPeaks: _fullWaveformPeaks,
              totalDurationMs: totalDur,
            )
            .clamp(0, totalDur)
            .toInt();
      } else if (newEndMs != original.endMs && newStartMs == original.startMs) {
        finalEnd = snapToSpeechService
            .snapBoundary(
              proposedPositionMs: finalEnd,
              waveformPeaks: _fullWaveformPeaks,
              totalDurationMs: totalDur,
            )
            .clamp(0, totalDur)
            .toInt();
      }
    }
    if (finalStart >= finalEnd ||
        (finalStart == original.startMs && finalEnd == original.endMs)) {
      return;
    }
    final editing = boundarySession;
    if (editing != null) {
      _segments = editing.resize(segmentId, finalStart, finalEnd);
      audioService.updateSegments(_segments);
      notifyListeners();
      return;
    }
    final snapshot = [..._segments];
    final expected = {for (final c in snapshot) c.id: c.revision};
    final result = CutEditor.resize(
      snapshot: snapshot,
      cutId: segmentId,
      expectedRevision: expectedRevision ?? original.revision,
      newStartMs: finalStart,
      newEndMs: finalEnd,
      durationMs: totalDur,
    );
    final lessonId = _lesson!.id;
    _isEditingCuts = true;
    try {
      await _quiesceCutWork();
      if (_lesson?.id != lessonId || _isDisposed) return;
      await lessonRepo.commitCutSet(lessonId, expected, result.cuts);
      if (_lesson?.id != lessonId || _isDisposed) return;
      _segments = result.cuts;
      audioService.updateSegments(_segments);
    } catch (e) {
      _notice = 'Cut edit was not saved: $e';
    } finally {
      _isEditingCuts = false;
      _resumeWindowSession();
    }
    notifyListeners();
  }

  Future<void> cutStartAtPlayhead() async {
    final seg = currentSegment;
    if (seg == null) return;
    if (positionMs < seg.endMs - 300) {
      await updateSegmentBounds(
        segmentId: seg.id,
        newStartMs: positionMs,
        newEndMs: seg.endMs,
      );
    }
  }

  Future<void> cutEndAtPlayhead() async {
    final seg = currentSegment;
    if (seg == null) return;
    if (positionMs > seg.startMs + 300) {
      await updateSegmentBounds(
        segmentId: seg.id,
        newStartMs: seg.startMs,
        newEndMs: positionMs,
      );
    }
  }

  Future<void> _runCutEdit(Future<void> Function() edit) async {
    if (_lesson == null || !canEditCuts) return;
    if (boundarySession != null) await setBoundaryEditing(false);
    _isEditingCuts = true;
    final generation = _loadGeneration;
    try {
      await _quiesceCutWork();
      if (_isDisposed || generation != _loadGeneration) return;
      await edit();
    } catch (e) {
      _notice = 'Cut edit was not saved: $e';
    } finally {
      _isEditingCuts = false;
      _resumeWindowSession();
      unawaited(_startWindowSession());
      if (!_isDisposed) notifyListeners();
    }
  }

  Future<void> addCutAtPlayhead() => _runCutEdit(_addCutAtPlayhead);
  Future<void> _addCutAtPlayhead() async {
    if (_lesson == null) return;
    final targetLessonId = _lesson!.id;
    final targetPosition = positionMs;
    final snapshot = [..._segments];
    final expected = {for (final c in snapshot) c.id: c.revision};
    final activeCut = currentSegment;

    if (activeCut != null) {
      if (targetPosition <= activeCut.startMs ||
          targetPosition >= activeCut.endMs) {
        _notice = 'Move the playhead inside the cut before splitting it.';
        notifyListeners();
        return;
      }
      _transcriptionGeneration++;
      await cancelTranscription();
      _invalidateExplanation();
      try {
        final result = CutEditor.split(
          snapshot: snapshot,
          cutId: activeCut.id,
          expectedRevision: activeCut.revision,
          splitMs: targetPosition,
          rightCutId: _uuid.v4(),
          durationMs: durationMs,
        );
        await lessonRepo.commitCutSet(targetLessonId, expected, result.cuts);
        if (_lesson?.id != targetLessonId) return;
        _segments = result.cuts;
        _selectedSegmentId = activeCut.id;
        _visibleTranscriptCutId = null;
        _notice = null;
        // Intervals are half-open, so the exact split point belongs to the
        // right cut. Android audio decoders can quantize a 1 ms seek back to
        // the boundary, so select a point up to 100 ms inside the left cut
        // (or its midpoint when the left cut is very short).
        final leftDurationMs = targetPosition - activeCut.startMs;
        final selectionOffsetMs = min(100, max(1, leftDurationMs ~/ 2));
        await audioService.seekTo(targetPosition - selectionOffsetMs);
        audioService.updateSegments(_segments);
      } catch (e) {
        _notice = 'Cut split was not saved: $e';
      }
      notifyListeners();
      return;
    }

    final gap = CutEditor.gapAt(snapshot, targetPosition, durationMs);
    final regions = waveformService.detectSpeechRegions(
      peaks: _fullWaveformPeaks,
      durationMs: durationMs,
    );
    final region = regions.cast<SpeechRegion?>().firstWhere(
      (r) =>
          r != null &&
          r.startMs <= targetPosition &&
          targetPosition < r.endMs &&
          r.startMs < gap.endMs &&
          r.endMs > gap.startMs,
      orElse: () => null,
    );
    final newStart = max(gap.startMs, region?.startMs ?? targetPosition - 1000);
    final newEnd = min(gap.endMs, region?.endMs ?? targetPosition + 1000);
    if (newStart >= newEnd) {
      _notice = 'There is no room for another cut at the playhead.';
      notifyListeners();
      return;
    }
    final newCut = AudioSegment(
      id: _uuid.v4(),
      lessonId: targetLessonId,
      startMs: newStart,
      endMs: newEnd,
      text: '',
      confidence: -1,
      isUserEdited: true,
    );
    if (_lesson?.id != targetLessonId || currentSegment != null) return;
    final updated = [...snapshot, newCut]
      ..sort((a, b) => a.startMs.compareTo(b.startMs));
    await lessonRepo.commitCutSet(targetLessonId, expected, updated);
    if (_lesson?.id != targetLessonId || _isDisposed) return;
    _segments = updated;
    _selectedSegmentId = null;
    _notice = region == null
        ? 'Added a manual cut. Use Edit to adjust its boundaries.'
        : null;
    audioService.updateSegments(updated);
    if (!newCut.containsPosition(targetPosition) &&
        positionMs == targetPosition) {
      await audioService.seekTo(newCut.startMs);
    }
    notifyListeners();
  }

  Future<void> deleteCurrentCut() => _runCutEdit(_deleteCurrentCut);
  Future<void> _deleteCurrentCut() async {
    final cut = currentSegment;
    final lessonId = _lesson?.id;
    if (lessonId == null || cut == null) return;
    final snapshot = [..._segments];
    final expected = {for (final c in snapshot) c.id: c.revision};
    _transcriptionGeneration++;
    await cancelTranscription();
    _invalidateExplanation();
    final removedIndex = snapshot.indexWhere((c) => c.id == cut.id);
    final updated = <AudioSegment>[];
    for (var i = 0; i < snapshot.length; i++) {
      final retained = snapshot[i];
      if (i == removedIndex) continue;
      // Keep an intentional deletion open when another Whisper window finishes.
      // Bounds and cached text stay intact; both neighboring cuts are protected.
      if ((i - removedIndex).abs() == 1) {
        updated.add(
          retained.copyWith(
            isUserEdited: true,
            revision: retained.revision + 1,
            transcriptCutRevision: retained.hasValidTranscript
                ? retained.revision + 1
                : null,
          ),
        );
      } else {
        updated.add(retained);
      }
    }
    await lessonRepo.commitCutSet(lessonId, expected, updated);
    if (_lesson?.id != lessonId || _isDisposed) return;
    _segments = updated;
    _selectedSegmentId = null;
    _visibleTranscriptCutId = null;
    audioService.updateSegments(updated);
    notifyListeners();
  }

  Future<void> mergeSegments(Map<String, int> selected) =>
      _runCutEdit(() async {
        if (selected.length < 2 || _lesson == null) return;
        final snapshot = [..._segments];
        final indices = <int>[];
        for (var i = 0; i < snapshot.length; i++) {
          if (!selected.containsKey(snapshot[i].id)) continue;
          if (selected[snapshot[i].id] != snapshot[i].revision) {
            throw StateError('Selected segments changed. Select them again.');
          }
          indices.add(i);
        }
        if (indices.length != selected.length ||
            indices.last - indices.first + 1 != indices.length) {
          throw StateError('Select consecutive segments to merge.');
        }
        final first = snapshot[indices.first];
        final last = snapshot[indices.last];
        final result = CutEditor.resize(
          snapshot: snapshot,
          cutId: first.id,
          expectedRevision: first.revision,
          newStartMs: first.startMs,
          newEndMs: last.endMs,
          durationMs: durationMs,
        );
        final lessonId = _lesson!.id;
        await lessonRepo.commitCutSet(lessonId, {
          for (final c in snapshot) c.id: c.revision,
        }, result.cuts);
        if (_isDisposed || _lesson?.id != lessonId) return;
        _segments = result.cuts;
        _selectedSegmentId = first.id;
        _visibleTranscriptCutId = null;
        audioService.updateSegments(_segments);
        notifyListeners();
      });

  Future<void> mergeWithNextSegment() async {
    final curIndex = _segments.indexWhere((c) => c.id == currentSegment?.id);
    if (curIndex < 0 || curIndex >= _segments.length - 1) return;

    final cur = _segments[curIndex];
    final next = _segments[curIndex + 1];

    await updateSegmentBounds(
      segmentId: cur.id,
      expectedRevision: cur.revision,
      newStartMs: cur.startMs,
      newEndMs: next.endMs,
    );
  }

  SentenceContext getCurrentSentenceContext() {
    final cur = currentSegment;
    final curIndex = _segments.indexWhere((c) => c.id == currentSegment?.id);
    final prev = (curIndex > 0 && curIndex < _segments.length)
        ? _segments[curIndex - 1].text
        : null;
    final next = (curIndex >= 0 && curIndex < _segments.length - 1)
        ? _segments[curIndex + 1].text
        : null;

    final uncertain =
        cur?.tokens.where((t) => t.isUncertain).map((t) => t.text).toList() ??
        [];

    return SentenceContext(
      lessonTitle: _lesson?.title ?? 'Audio Lesson',
      sentenceText: cur?.text ?? '',
      previousSentence: prev,
      nextSentence: next,
      startMs: cur?.startMs ?? 0,
      endMs: cur?.endMs ?? 0,
      uncertainWords: uncertain,
    );
  }

  AiGenerationHandle? _activeAiHandle;

  void _invalidateExplanation() {
    _aiExplanationGeneration++;
    _activeAiHandle?.cancel();
    _activeAiHandle = null;
    _aiExplanation = '';
    _isAiGenerating = false;
  }

  void cancelExplanation() {
    _invalidateExplanation();
    notifyListeners();
  }

  /// Explanation generation has exactly one entry point: an explicit tap.
  Future<void> generateExplanation() async {
    final cur = currentSegment;
    if (cur == null || !cur.hasValidTranscript) {
      _aiExplanation = 'Transcribe this cut before generating an explanation.';
      notifyListeners();
      return;
    }

    final gen = ++_aiExplanationGeneration;
    _activeAiHandle?.cancel();
    _activeAiHandle = null;

    if (!aiService.llmEngine.isLoaded) {
      _aiExplanation =
          'Load a local AI model in Settings to generate explanations.';
      notifyListeners();
      return;
    }

    _isAiGenerating = true;
    _aiExplanation = '';
    notifyListeners();

    try {
      final context = getCurrentSentenceContext();
      final handle = aiService.startExplainSentence(
        context,
        priority: AiRequestPriority.user,
      );
      _activeAiHandle = handle;

      await for (final chunk in handle.stream) {
        if (gen != _aiExplanationGeneration || _isDisposed) break;
        _aiExplanation += chunk;
        notifyListeners();
      }
    } catch (e) {
      if (gen == _aiExplanationGeneration && !_isDisposed) {
        if (e is AiCancelledException) {
          _aiExplanation = '';
        } else if (e is AiBusyException) {
          _aiExplanation = 'AI is busy with another request. Explanation will be available shortly.';
        } else {
          _aiExplanation = 'Explanation unavailable: $e';
        }
      }
    } finally {
      if (gen == _aiExplanationGeneration && !_isDisposed) {
        _isAiGenerating = false;
        _activeAiHandle = null;
        notifyListeners();
      }
    }
  }

  bool _isDisposed = false;

  @override
  void notifyListeners() {
    if (!_isDisposed) {
      super.notifyListeners();
    }
  }

  @override
  void dispose() {
    if (boundarySession != null) unawaited(setBoundaryEditing(false));
    _aiExplanationGeneration++;
    _transcriptionGeneration++;
    _stopWindowSession();
    _activeAiHandle?.cancel();
    // Item 15: Persist position BEFORE setting _isDisposed
    _persistPositionNow(force: true);
    positionNotifier.dispose();
    _isDisposed = true;
    audioService.removeListener(_onAudioServiceUpdate);
    aiService.removeListener(_onAiSettingsChanged);
    super.dispose();
  }
}
