import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jlexa/core/database/learning_backup.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  test(
    'backup links saved audio and keeps metadata for missing audio',
    () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      final documents = await Directory.systemTemp.createTemp('jlexa-backup-');
      addTearDown(() => documents.delete(recursive: true));
      final lesson = await File(p.join(documents.path, 'lesson.mp3')).create();
      final clip = await File(
        p.join(documents.path, 'collection', 'clips', 'clip.wav'),
      ).create(recursive: true);

      await db.execute('CREATE TABLE vocabulary (word TEXT)');
      await db.execute(
        'CREATE TABLE audio_lessons (id TEXT, local_path TEXT, waveform_cache_path TEXT)',
      );
      await db.execute(
        'CREATE TABLE audio_segments (lesson_id TEXT, start_ms INTEGER, end_ms INTEGER)',
      );
      await db.execute('CREATE TABLE collection_clips (audio_file_name TEXT)');
      await db.execute('CREATE TABLE app_settings (value TEXT)');
      await db.insert('vocabulary', {'word': 'practice'});
      await db.insert('audio_lessons', {'id': 'a', 'local_path': lesson.path});
      await db.insert('audio_lessons', {
        'id': 'missing',
        'local_path': '${lesson.path}.missing',
      });
      await db.insert('audio_segments', {
        'lesson_id': 'a',
        'start_ms': 500,
        'end_ms': 1500,
      });
      await db.insert('collection_clips', {'audio_file_name': 'clip.wav'});
      await db.insert('app_settings', {'value': 'private setting'});

      final backup = await snapshotLearningData(db, documents);
      final manifest = jsonDecode(backup.manifest) as Map<String, dynamic>;
      expect(manifest['vocabulary'], [
        {'word': 'practice'},
      ]);
      expect(manifest['audio_segments'], [
        {'lesson_id': 'a', 'start_ms': 500, 'end_ms': 1500},
      ]);
      expect(manifest['audio_lessons'], [
        {'id': 'a', 'archive_path': 'lessons/1.mp3'},
        {'id': 'missing', 'archive_path': null},
      ]);
      expect(manifest['collection_clips'], [
        {'audio_file_name': 'clip.wav', 'archive_path': 'clips/2.wav'},
      ]);
      expect(manifest.containsKey('app_settings'), isFalse);
      expect(backup.missingAudio, 1);
      expect(backup.files, {
        'lessons/1.mp3': lesson.path,
        'clips/2.wav': clip.path,
      });
    },
  );
}
