import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jlexa/core/audio/audio_models.dart';
import 'package:jlexa/core/audio/lesson_repository.dart';
import 'package:jlexa/core/database/app_database.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helper.dart';

AudioLesson _lesson({
  required String id,
  required String localPath,
  required String sourceHash,
  required DateTime lastOpenedAt,
}) => AudioLesson(
  id: id,
  title: 'Fingerprint $id',
  originalFileName: 'audio.mp3',
  localPath: localPath,
  durationMs: 4000,
  createdAt: DateTime(2026),
  lastOpenedAt: lastOpenedAt,
  sourceHash: sourceHash,
);

void main() {
  late Directory tempDir;
  late Database db;
  late LessonRepository repo;

  setUpAll(() {
    sqfliteFfiInit();
    setupMockPlatformChannels();
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('jlexa-fingerprint-');
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    AppDatabase.setDatabaseForTesting(db);
    await db.execute('''CREATE TABLE audio_lessons (
      id TEXT PRIMARY KEY, title TEXT, original_file_name TEXT, local_path TEXT,
      duration_ms INTEGER, current_position_ms INTEGER, created_at INTEGER,
      last_opened_at INTEGER, transcript_status TEXT, waveform_cache_path TEXT,
      cuts_initialized INTEGER, source_hash TEXT)''');
    await db.execute('''CREATE TABLE audio_segments (id TEXT PRIMARY KEY,
      lesson_id TEXT, start_ms INTEGER, end_ms INTEGER, text TEXT,
      confidence REAL, is_user_edited INTEGER, tokens_json TEXT, revision INTEGER,
      transcript_cut_revision INTEGER, transcript_model_id TEXT)''');
    await db.execute(
      'CREATE TABLE app_settings (key TEXT PRIMARY KEY, value TEXT)',
    );
    repo = LessonRepository();
  });

  tearDown(() async {
    await db.close();
    AppDatabase.setDatabaseForTesting(null);
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('A stale duplicate row cannot hide a readable match', () async {
    final readable = File('${tempDir.path}/readable.mp3');
    await readable.writeAsBytes(List.filled(32, 1));
    const hash = 'shared-hash';

    // The most recently opened row lost its audio file; an older duplicate
    // still has one. Both carry the same fingerprint.
    await repo.saveLesson(
      _lesson(
        id: 'readable',
        localPath: readable.path,
        sourceHash: hash,
        lastOpenedAt: DateTime(2026, 1, 1),
      ),
    );
    await repo.saveLesson(
      _lesson(
        id: 'stale',
        localPath: '${tempDir.path}/missing.mp3',
        sourceHash: hash,
        lastOpenedAt: DateTime(2026, 6, 1),
      ),
    );

    expect((await repo.findByAudioFingerprint(hash))?.id, 'readable');
    expect((await repo.findStaleByAudioFingerprint(hash))?.id, 'stale');
    expect(await repo.findByAudioFingerprint('other-hash'), isNull);
  });

  test('Relinking a stale lesson keeps its cuts and points at the new copy', () async {
    final copy = File('${tempDir.path}/reimported.mp3');
    await copy.writeAsBytes(List.filled(64, 2));
    const hash = 'relink-hash';

    await repo.saveLesson(
      _lesson(
        id: 'orphan',
        localPath: '${tempDir.path}/gone.mp3',
        sourceHash: hash,
        lastOpenedAt: DateTime(2026, 1, 1),
      ),
    );
    await repo.saveSegments('orphan', [
      AudioSegment(
        id: 'manual-cut',
        lessonId: 'orphan',
        startMs: 1000,
        endMs: 2500,
        text: 'cached transcript',
        isUserEdited: true,
      ),
    ]);

    var notifications = 0;
    repo.addListener(() => notifications++);

    final stale = await repo.findStaleByAudioFingerprint(hash);
    expect(stale?.id, 'orphan');
    await repo.relinkLessonAudio('orphan', copy.path, durationMs: 9000);

    expect(notifications, 1);
    final restored = await repo.getLesson('orphan');
    expect(restored?.localPath, copy.path);
    expect(restored?.durationMs, 9000);
    expect(restored?.sourceHash, hash);
    final cuts = await repo.getSegmentsForLesson('orphan');
    expect(cuts.single.id, 'manual-cut');
    expect(cuts.single.text, 'cached transcript');
    // The relinked lesson is now the readable match, so reimport stops here.
    expect((await repo.findByAudioFingerprint(hash))?.id, 'orphan');
    expect(await repo.findStaleByAudioFingerprint(hash), isNull);
  });

  test('A lesson is discoverable by fingerprint from its initial write', () async {
    final audio = File('${tempDir.path}/single.mp3');
    await audio.writeAsBytes(List.filled(16, 3));
    final hash = await repo.audioFingerprint(audio.path);

    // The import path stores lesson and fingerprint in one insert.
    await repo.saveLesson(
      _lesson(
        id: 'atomic',
        localPath: audio.path,
        sourceHash: hash,
        lastOpenedAt: DateTime(2026, 2, 2),
      ),
    );

    expect((await repo.findByAudioFingerprint(hash))?.id, 'atomic');
  });
}
