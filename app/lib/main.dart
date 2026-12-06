import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'core/ai/ai_service.dart';
import 'core/ai/model_downloader.dart';
import 'core/ai/model_manager.dart';
import 'core/ai/model_storage.dart';
import 'core/audio/audio_service.dart';
import 'core/audio/lesson_repository.dart';
import 'core/audio/waveform_service.dart';
import 'core/database/user_data_storage.dart';
import 'core/dictionary/dictionary_repository.dart';
import 'core/theme/app_theme.dart';
import 'core/vocabulary/vocabulary_repository.dart';
import 'features/navigation/main_scaffold.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await UserDataStorage.initialize();
  } catch (error) {
    // Shared-storage access is optional; fall back to app-private storage
    // instead of blocking startup.
    debugPrint('JLexa shared storage unavailable: $error');
  }

  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks([
      'ECDICT',
    ], await rootBundle.loadString('assets/dictionary/ECDICT-LICENSE.txt'));
    yield LicenseEntryWithLineBreaks(
      ['JLexa MDX validation (adapted from dict_reader)'],
      await rootBundle.loadString('assets/dictionary/dict_reader-LICENSE.txt'),
    );
  });

  final dictionaryRepo = DictionaryRepository();
  final vocabularyRepo = VocabularyRepository();
  final lessonRepo = LessonRepository();
  final audioService = AudioService();
  final waveformService = WaveformService();
  final aiService = AiService();
  final modelStorage = ModelStorage();
  final modelDownloader = DioModelDownloader();
  final modelManager = ModelManager(
    storage: modelStorage,
    downloader: modelDownloader,
    aiService: aiService,
  );

  runApp(
    JLexaApp(
      dictionaryRepo: dictionaryRepo,
      vocabularyRepo: vocabularyRepo,
      lessonRepo: lessonRepo,
      audioService: audioService,
      waveformService: waveformService,
      aiService: aiService,
      modelManager: modelManager,
    ),
  );

  // Native model restoration is slow (hundreds of MB) and is not needed to
  // paint the first frame. Kick it off after the shell is visible.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(_restoreAi(aiService, modelManager));
  });
}

Future<void> _restoreAi(AiService aiService, ModelManager modelManager) async {
  try {
    await aiService.initialize(
      resolveModelPath: modelManager.resolveStartupModelPath,
    );
    await modelManager.initialize();
    await modelManager.refreshModels();
  } catch (error) {
    // Restoration failures must never take the already-visible UI down.
    debugPrint('JLexa AI/model restoration failed: $error');
  }
}

class JLexaApp extends StatelessWidget {
  final DictionaryRepository dictionaryRepo;
  final VocabularyRepository vocabularyRepo;
  final LessonRepository lessonRepo;
  final AudioService audioService;
  final WaveformService waveformService;
  final AiService aiService;
  final ModelManager? modelManager;

  const JLexaApp({
    super.key,
    required this.dictionaryRepo,
    required this.vocabularyRepo,
    required this.lessonRepo,
    required this.audioService,
    required this.waveformService,
    required this.aiService,
    this.modelManager,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'JLexa',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightTheme,
      home: MainScaffold(
        dictionaryRepo: dictionaryRepo,
        vocabularyRepo: vocabularyRepo,
        lessonRepo: lessonRepo,
        audioService: audioService,
        waveformService: waveformService,
        aiService: aiService,
        modelManager: modelManager,
      ),
    );
  }
}
