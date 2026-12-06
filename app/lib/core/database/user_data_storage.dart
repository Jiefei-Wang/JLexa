import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

class UserDataStorage {
  static const appDatabase = 'jlexa_app.db';
  static const dictionaryDatabase = 'dictionary-catalog-v1.db';
  static const _databases = [appDatabase, dictionaryDatabase];
  static const _mediaFolders = ['lessons', 'collection'];
  static const _readyFile = 'jlexa-storage-v1';
  static const _stagingFile = 'jlexa-migration-v1';
  static const _channel = MethodChannel('com.jlexa.app/learning_backup');
  static Directory? _sharedDirectory;
  static Directory? get sharedDirectory => _sharedDirectory;
  static bool _accessRequired = false;
  static bool get accessRequired => _accessRequired;

  static Future<void> openAccessSettings() =>
      _channel.invokeMethod<void>('openUserDataAccessSettings');

  static Future<Directory> documentsDirectory() async =>
      sharedDirectory ?? await getApplicationDocumentsDirectory();

  static Future<String> databasePath(String name) async =>
      p.join(sharedDirectory?.path ?? await getDatabasesPath(), name);

  static Future<void> repairWhisperWindowPaths(
    Database db,
    Directory legacyDocuments,
    Directory sharedDocuments,
  ) async {
    final oldLessons = p.join(legacyDocuments.path, 'lessons');
    final newLessons = p.join(sharedDocuments.path, 'lessons');
    await db.transaction((txn) async {
      final windows = await txn.rawQuery('''
        SELECT l.local_path, l.duration_ms, s.key, s.value
        FROM audio_lessons l
        JOIN app_settings s ON s.key = 'whisper_windows_' || l.id
      ''');
      for (final window in windows) {
        final newPath = window['local_path'] as String;
        if (!p.isWithin(newLessons, newPath)) continue;
        final oldPath = p.join(
          oldLessons,
          p.relative(newPath, from: newLessons),
        );
        final Object? state;
        try {
          state = jsonDecode(window['value'] as String);
        } on FormatException {
          continue;
        }
        if (state is! Map<String, dynamic> ||
            state['version'] != 1 ||
            state['duration'] != window['duration_ms'] ||
            state['path'] != oldPath) {
          continue;
        }
        state['path'] = newPath;
        await txn.update(
          'app_settings',
          {'value': jsonEncode(state)},
          where: 'key = ?',
          whereArgs: [window['key']],
        );
      }
    });
  }

  static Future<void> initialize() async {
    if (!Platform.isAndroid || sharedDirectory != null) return;
    final documents = await getApplicationDocumentsDirectory();
    final selected = File(p.join(documents.path, _readyFile));
    final storage = await _channel.invokeMapMethod<String, Object?>(
      'userDataStorage',
    );
    _accessRequired = storage?['accessRequired'] == true;
    final externalPath = storage?['path'] as String?;
    if (externalPath == null) {
      if (await selected.exists()) {
        throw StateError('Reconnect the storage containing ~/JLexa.');
      }
      return;
    }

    final destination = Directory(externalPath);
    try {
      await migrateUserData(documents, await getDatabasesPath(), destination);
      _sharedDirectory = destination;
    } catch (error) {
      if (await selected.exists() ||
          await File(p.join(destination.path, _readyFile)).exists()) {
        rethrow;
      }
      // The originals are untouched when shared storage rejects preparation.
      debugPrint('JLexa migration could not start: $error');
    }
  }

  @visibleForTesting
  static Future<void> migrateUserData(
    Directory documents,
    String databasesPath,
    Directory destination,
  ) async {
    final selected = File(p.join(documents.path, _readyFile));
    final handoff = File(p.join(documents.path, _stagingFile));
    final ready = File(p.join(destination.path, _readyFile));
    final legacyDatabases = {
      for (final name in _databases) name: File(p.join(databasesPath, name)),
    };
    final legacyMedia = [
      for (final name in _mediaFolders) Directory(p.join(documents.path, name)),
    ];
    final hasLegacy = (await Future.wait([
      ...legacyDatabases.values.map((file) => file.exists()),
      ...legacyMedia.map((folder) => folder.exists()),
    ])).contains(true);
    final wasSelected = await selected.exists();
    if (await ready.exists() &&
        hasLegacy &&
        !wasSelected &&
        !await handoff.exists()) {
      throw StateError(
        'An existing JLexa folder conflicts with private app data.',
      );
    }

    if (!await ready.exists()) {
      if (wasSelected) {
        throw StateError(
          'The JLexa folder is unavailable at ${destination.path}.',
        );
      }
      if (await destination.exists()) {
        if (!(await destination.list().isEmpty)) {
          throw StateError(
            'The existing ${destination.path} folder is in use.',
          );
        }
        await destination.delete();
      }
      final staging = Directory('${destination.path}-migration');
      final owner = File(p.join(staging.path, _stagingFile));
      if (await staging.exists()) {
        if (!await owner.exists()) {
          throw StateError('The migration folder is already in use.');
        }
        await staging.delete(recursive: true);
      }
      await staging.create(recursive: true);
      await owner.create();
      try {
        final probePath = p.join(staging.path, 'storage-check.db');
        final probe = await openDatabase(probePath, singleInstance: false);
        try {
          await probe.execute('CREATE TABLE writable (id INTEGER)');
          await probe.insert('writable', {'id': 1});
        } finally {
          await probe.close();
        }
        await deleteDatabase(probePath);

        for (final folder in legacyMedia) {
          if (!await folder.exists()) continue;
          await for (final entry in folder.list(
            recursive: true,
            followLinks: false,
          )) {
            if (entry is Link) {
              throw StateError('Unexpected link in ${folder.path}.');
            }
            if (entry is File) {
              final relative = p.relative(entry.path, from: documents.path);
              await _copyVerified(entry, File(p.join(staging.path, relative)));
            }
          }
        }

        final names = <String>[];
        for (final MapEntry(:key, :value) in legacyDatabases.entries) {
          if (!await value.exists()) continue;
          final copy = File(p.join(staging.path, key));
          await _copyVerified(value, copy);
          // The app has not opened its databases yet. Recover any committed
          // journal contents in the staged copy without opening the original.
          for (final suffix in ['-wal', '-journal']) {
            final journal = File('${value.path}$suffix');
            if (await journal.exists()) {
              await _copyVerified(journal, File('${copy.path}$suffix'));
            }
          }
          await _prepareDatabase(copy.path, documents, destination);
          names.add(key);
        }

        await File(p.join(staging.path, _readyFile))
            .writeAsString(names.join('\n'), flush: true);
        await handoff.writeAsString(destination.path, flush: true);
        await staging.rename(destination.path);
      } finally {
        if (await owner.exists()) {
          await staging.delete(recursive: true);
          if (await handoff.exists()) await handoff.delete();
        }
      }
    }

    final needsCleanup = !wasSelected || hasLegacy || await handoff.exists();
    if (!needsCleanup) return;

    for (final name in (await ready.readAsLines()).where(
      (line) => line.isNotEmpty,
    )) {
      if (!_databases.contains(name)) {
        throw StateError('Invalid JLexa storage marker.');
      }
      await _checkDatabase(p.join(destination.path, name));
    }
    // Once this marker exists, storage errors must never open a new private database.
    await selected.writeAsString(destination.path, flush: true);
    for (final file in legacyDatabases.values) {
      if (!await file.exists()) continue;
      await deleteDatabase(file.path);
      if (await file.exists()) {
        throw FileSystemException(
          'Old database could not be removed',
          file.path,
        );
      }
    }
    for (final folder in legacyMedia) {
      if (await folder.exists()) await folder.delete(recursive: true);
    }
    final owner = File(p.join(destination.path, _stagingFile));
    if (await owner.exists()) await owner.delete();
    if (await handoff.exists()) await handoff.delete();
    debugPrint('JLexa shared storage verified and private originals removed.');
  }

  static Future<void> _copyVerified(File source, File destination) async {
    await destination.parent.create(recursive: true);
    await source.copy(destination.path);
    final sourceHash = await sha256.bind(source.openRead()).first;
    final copiedHash = await sha256.bind(destination.openRead()).first;
    if (sourceHash != copiedHash) {
      throw FileSystemException('Copy does not match', source.path);
    }
  }

  static Future<void> _prepareDatabase(
    String path,
    Directory documents,
    Directory destination,
  ) async {
    final db = await openDatabase(path, singleInstance: false);
    try {
      if (p.basename(path) == appDatabase) {
        final legacy = p.join(documents.path, 'lessons');
        await db.transaction((txn) async {
          for (final row in await txn.query(
            'audio_lessons',
            columns: ['id', 'local_path'],
          )) {
            final oldPath = row['local_path'] as String;
            if (!p.isWithin(legacy, oldPath)) continue;
            final newPath = p.join(
              destination.path,
              'lessons',
              p.relative(oldPath, from: legacy),
            );
            await txn.update(
              'audio_lessons',
              {'local_path': newPath},
              where: 'id = ?',
              whereArgs: [row['id']],
            );
          }
        });
      } else {
        await db.query('dictionaries', limit: 1);
      }
      await _requireIntegrity(db);
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await db.close();
    }
  }

  static Future<void> _checkDatabase(String path) async {
    if (!await File(path).exists()) {
      throw FileSystemException('Database is missing', path);
    }
    final db = await openDatabase(path, singleInstance: false, readOnly: true);
    try {
      await _requireIntegrity(db);
    } finally {
      await db.close();
    }
  }

  static Future<void> _requireIntegrity(Database db) async {
    final result = await db.rawQuery('PRAGMA integrity_check');
    if (result.length != 1 || result.single.values.single != 'ok') {
      throw StateError('Database integrity check failed for ${db.path}.');
    }
  }
}
