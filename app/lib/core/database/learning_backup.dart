import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'app_database.dart';

Future<int?> exportLearningBackup() async {
  final snapshot = await snapshotLearningData(
    await AppDatabase.instance.database,
    await getApplicationDocumentsDirectory(),
  );
  final timestamp = DateTime.now().toUtc().toIso8601String().replaceAll(
    ':',
    '-',
  );
  final saved = await const MethodChannel('com.jlexa.app/learning_backup')
      .invokeMethod<bool>('save', {
        'name': 'JLexa-$timestamp.zip',
        'manifest': snapshot.manifest,
        'files': snapshot.files,
      });
  return saved == true ? snapshot.missingAudio : null;
}

Future<({String manifest, Map<String, String> files, int missingAudio})>
snapshotLearningData(Database database, Directory documents) async {
  const tables = [
    'vocabulary',
    'audio_lessons',
    'audio_segments',
    'collection_clips',
  ];
  final data = await database.transaction((txn) async {
    return {for (final table in tables) table: await txn.query(table)};
  });
  final files = <String, String>{};
  var missingAudio = 0;

  Future<String?> includeAudio(String path, String folder) async {
    final file = File(path);
    if (!await file.exists()) {
      missingAudio++;
      return null;
    }
    final extension = p.extension(path).toLowerCase();
    final suffix = RegExp(r'^\.[a-z0-9]{1,8}$').hasMatch(extension)
        ? extension
        : '';
    final entry = '$folder/${files.length + 1}$suffix';
    files[entry] = path;
    return entry;
  }

  final lessons = <Map<String, Object?>>[];
  for (final row in data['audio_lessons']!) {
    lessons.add(
      Map<String, Object?>.of(row)
        ..remove('local_path')
        ..remove('waveform_cache_path')
        ..['archive_path'] = await includeAudio(
          row['local_path'] as String,
          'lessons',
        ),
    );
  }
  final clips = <Map<String, Object?>>[];
  for (final row in data['collection_clips']!) {
    final name = row['audio_file_name'] as String;
    if (p.basename(name) != name || !name.endsWith('.wav')) {
      throw StateError('Invalid saved clip filename.');
    }
    final path = p.join(documents.path, 'collection', 'clips', name);
    clips.add(
      Map<String, Object?>.of(row)
        ..['archive_path'] = await includeAudio(path, 'clips'),
    );
  }
  return (
    manifest: const JsonEncoder.withIndent('  ').convert({
      'format_version': 1,
      ...data,
      'audio_lessons': lessons,
      'collection_clips': clips,
    }),
    files: files,
    missingAudio: missingAudio,
  );
}
