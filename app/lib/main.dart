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
    debugPrint('JLexa storage is unavailable: $error');
    runApp(
      MaterialApp(
        title: 'JLexa',
        theme: AppTheme.lightTheme,
        home: Scaffold(
          appBar: AppBar(title: const Text('JLexa storage unavailable')),
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Make sure the JLexa folder in internal storage is available, then try again.',
                  ),
                  if (UserDataStorage.accessRequired)
                    TextButton(
                      onPressed: UserDataStorage.openAccessSettings,
                      child: const Text('Open file access settings'),
                    ),
                  TextButton(onPressed: main, child: const Text('Try again')),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return;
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
  await aiService.initialize();
  final modelStorage = ModelStorage();
  final modelDownloader = DioModelDownloader();
  final modelManager = ModelManager(
    storage: modelStorage,
    downloader: modelDownloader,
    aiService: aiService,
  );
  await modelManager.initialize();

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
