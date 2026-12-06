import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

/// Resolves the live user-data location.
///
/// On Android 11+ the user can grant all-files access, in which case JLexa
/// stores its databases and media directly in `/storage/emulated/0/JLexa`.
/// Without that access (or on other platforms) the normal app-private
/// directories are used. There is intentionally no migration between the two:
/// the current location is simply used for new writes and reads.
class UserDataStorage {
  static const appDatabase = 'jlexa_app.db';
  static const dictionaryDatabase = 'dictionary-catalog-v1.db';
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

  static Future<void> initialize() async {
    if (!Platform.isAndroid || sharedDirectory != null) return;
    final storage = await _channel.invokeMapMethod<String, Object?>(
      'userDataStorage',
    );
    _accessRequired = storage?['accessRequired'] == true;
    final externalPath = storage?['path'] as String?;
    if (externalPath == null || externalPath.isEmpty) return;
    final directory = Directory(externalPath);
    await directory.create(recursive: true);
    _sharedDirectory = directory;
  }
}
