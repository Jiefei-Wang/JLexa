import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jlexa/core/database/user_data_storage.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory documents;
  late Directory databases;
  late Directory destination;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('jlexa-storage-');
    addTearDown(() => root.delete(recursive: true));
    documents = await Directory(p.join(root.path, 'private', 'documents'))
        .create(recursive: true);
    databases = await Directory(p.join(root.path, 'private', 'databases'))
        .create(recursive: true);
    destination = Directory(p.join(root.path, 'shared', 'JLexa'));
  });

  test(
    'moves the databases and media and reopens the result on the next launch',
    () async {
      final lesson = await File(p.join(documents.path, 'lessons', 'sample.wav'))
          .create(recursive: true);
      await lesson.writeAsBytes([0, 1, 2]);
      final clip = await File(
        p.join(documents.path, 'collection', 'clips', 'clip.wav'),
      ).create(recursive: true);
      await clip.writeAsBytes([3, 4, 5]);
      final database = p.join(databases.path, UserDataStorage.appDatabase);
      final catalog = p.join(
        databases.path,
        UserDataStorage.dictionaryDatabase,
      );
      final app = await openDatabase(database);
      await app.execute(
        'CREATE TABLE audio_lessons (id TEXT, local_path TEXT)',
      );
      await app.insert('audio_lessons', {
        'id': 'lesson',
        'local_path': lesson.path,
      });
      await app.execute('CREATE TABLE vocabulary (word TEXT)');
      await app.insert('vocabulary', {'word': 'practice'});
      await app.close();
      final dictionary = await openDatabase(catalog);
      await dictionary.execute('CREATE TABLE dictionaries (name TEXT)');
      await dictionary.insert('dictionaries', {'name': 'My dictionary'});
      await dictionary.close();

      await UserDataStorage.migrateUserData(
        documents,
        databases.path,
        destination,
      );
      await UserDataStorage.migrateUserData(
        documents,
        databases.path,
        destination,
      );

      expect(await File(database).exists(), isFalse);
      expect(await File(catalog).exists(), isFalse);
      expect(await lesson.exists(), isFalse);
      expect(await clip.exists(), isFalse);
      final moved = await openDatabase(
        p.join(destination.path, UserDataStorage.appDatabase),
      );
      addTearDown(moved.close);
      final movedLesson = File(
        (await moved.query('audio_lessons')).single['local_path'] as String,
      );
      expect(
        movedLesson.path,
        p.join(destination.path, 'lessons', 'sample.wav'),
      );
      expect(await movedLesson.readAsBytes(), [0, 1, 2]);
      expect(
        await File(p.join(destination.path, 'collection', 'clips', 'clip.wav'))
            .readAsBytes(),
        [3, 4, 5],
      );
      expect((await moved.query('vocabulary')).single['word'], 'practice');
      final movedDictionary = await openDatabase(
        p.join(destination.path, UserDataStorage.dictionaryDatabase),
      );
      addTearDown(movedDictionary.close);
      expect(
        (await movedDictionary.query('dictionaries')).single['name'],
        'My dictionary',
      );
      await moved.insert('vocabulary', {'word': 'new'});
      expect((await moved.query('vocabulary')).length, 2);
    },
  );

  test('a preexisting folder never replaces private data', () async {
    final lesson = await File(p.join(documents.path, 'lessons', 'sample.wav'))
        .create(recursive: true);
    await destination.create(recursive: true);
    final unrelated = File(p.join(destination.path, 'keep.txt'));
    await unrelated.writeAsString('keep');

    await expectLater(
      UserDataStorage.migrateUserData(documents, databases.path, destination),
      throwsStateError,
    );
    expect(await lesson.exists(), isTrue);
    expect(await unrelated.readAsString(), 'keep');
  });
}
