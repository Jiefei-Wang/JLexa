import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jlexa/core/ai/ai_engine.dart';
import 'package:jlexa/core/ai/ai_models.dart';
import 'package:jlexa/core/ai/ai_service.dart';
import 'package:jlexa/core/ai/chat_repository.dart';
import 'package:jlexa/core/ai/prompt_builder.dart';
import 'package:jlexa/core/database/app_database.dart';
import 'package:jlexa/features/ai_chat/ai_chat_controller.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test_helper.dart';

class ControlledChatEngine implements AiEngine {
  final streams = <StreamController<String>>[];
  final prompts = <List<ChatMessagePayload>>[];
  @override
  bool get isLoaded => true;
  @override
  String get loadedModelPath => 'test.gguf';
  @override
  AiModelState get state => AiModelState.ready;
  @override
  AiGenerationHandle startGeneration(
    String prompt, {
    AiGenerationSettings? settings,
    int? seed,
    List<ChatMessagePayload>? chatMessages,
    AiRequestPriority priority = AiRequestPriority.user,
  }) {
    final stream = StreamController<String>();
    streams.add(stream);
    prompts.add(chatMessages!);
    return AiGenerationHandle(
      requestId: '${streams.length}',
      stream: stream.stream,
      onCancel: () async {},
    ); // Deliberately permits late chunks after cancellation.
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Refuses every write while [rejectSaves] is set, like a full or locked disk.
class RejectingChatRepository extends ChatRepository {
  bool rejectSaves = false;
  int saveAttempts = 0;

  @override
  Future<void> save(ChatConversation conversation) {
    saveAttempts++;
    if (rejectSaves) {
      throw StateError('database is locked');
    }
    return super.save(conversation);
  }
}

void main() {
  late Directory dir;
  setUpAll(() async {
    setupMockPlatformChannels();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('jlexa-chat-tests');
    await databaseFactory.setDatabasesPath(dir.path);
  });
  tearDownAll(() async {
    await AppDatabase.instance.close();
    await dir.delete(recursive: true);
  });

  test(
    'Chat stop, new chat, restart, regeneration, and deletion retain ownership',
    () async {
      final repo = ChatRepository();
      final engine = ControlledChatEngine();
      final ai = AiService(llm: engine);
      final chat = AiChatController(
        aiService: ai,
        speechEngine: ai.speechEngine,
        repository: repo,
      );
      await chat.ready;
      final pending = chat.sendMessage('请用中文解释 hello');
      await Future<void>.delayed(Duration.zero);
      engine.streams[0].add('你好');
      await Future<void>.delayed(Duration.zero);
      final firstId = chat.conversationId;
      await chat.newChat();
      engine.streams[0].add(' stale');
      await engine.streams[0].close();
      await pending;
      expect(chat.messages, isEmpty);
      final saved = (await repo.list()).single;
      expect(saved.messages.last.content, '你好');
      expect(saved.id, firstId);

      await chat.openConversation(saved);
      final staleHistory = (await repo.list()).single;
      final regenerate = chat.regenerate();
      await Future<void>.delayed(Duration.zero);
      expect(engine.prompts.last.where((m) => m.role == 'user').length, 1);
      expect(
        engine.prompts.last.first.content,
        contains('Chinese questions get Chinese answers'),
      );
      engine.streams.last.add('你好，hello 表示问候。');
      await engine.streams.last.close();
      await regenerate;
      expect(chat.messages.length, 2);
      await chat.openConversation(staleHistory);
      expect(chat.messages.last.content, '你好，hello 表示问候。');
      chat.dispose();
      final restored = AiChatController(
        aiService: ai,
        speechEngine: ai.speechEngine,
        repository: repo,
      );
      await restored.ready;
      expect(restored.messages.last.content, '你好，hello 表示问候。');
      await restored.deleteConversation(firstId);
      expect(await repo.list(), isEmpty);
      final cancelled = restored.sendMessage('Cancel before the first token');
      await Future<void>.delayed(Duration.zero);
      await restored.stopGeneration();
      await engine.streams.last.close();
      await cancelled;
      expect(restored.messages.length, 1);
      expect((await repo.list()).single.messages.length, 1);
      await restored.deleteConversation(restored.conversationId);
      restored.dispose();
    },
  );

  test('A refused save keeps the conversation open instead of discarding it', () async {
    final repo = RejectingChatRepository();
    final engine = ControlledChatEngine();
    final ai = AiService(llm: engine);
    final chat = AiChatController(
      aiService: ai,
      speechEngine: ai.speechEngine,
      repository: repo,
    );
    addTearDown(chat.dispose);
    await chat.ready;

    final first = chat.sendMessage('Explain hello');
    await Future<void>.delayed(Duration.zero);
    engine.streams[0].add('你好');
    await engine.streams[0].close();
    await first;
    expect(chat.messages, hasLength(2));

    // Seed a second conversation while writes still succeed.
    final seeded = ChatConversation(
      id: 'seeded-conversation',
      title: 'Seeded',
      updatedAt: DateTime.now(),
      messages: [
        ChatMessage(
          id: 'seeded-message',
          role: 'user',
          content: 'Seeded question',
          timestamp: DateTime.now(),
        ),
      ],
    );
    await repo.save(seeded);
    addTearDown(() => repo.delete(seeded.id));

    // The newest answer can no longer be stored, so it exists only in memory.
    repo.rejectSaves = true;
    final second = chat.sendMessage('And goodbye');
    await Future<void>.delayed(Duration.zero);
    engine.streams[1].add('再见');
    await engine.streams[1].close();
    await second;
    expect(chat.messages, hasLength(4));
    expect(chat.storageError, contains('Could not save chat'));
    final id = chat.conversationId;
    final attemptsBeforeSwitch = repo.saveAttempts;

    // A refused save must not be swallowed: the newest messages stay visible.
    await chat.newChat();
    expect(chat.conversationId, id);
    expect(chat.messages, hasLength(4));
    expect(chat.messages.last.content, '再见');
    expect(repo.saveAttempts, greaterThan(attemptsBeforeSwitch));

    // Opening another conversation must not replace unsaved messages either.
    await chat.openConversation(seeded);
    expect(chat.conversationId, id);
    expect(chat.messages.last.content, '再见');

    // Recovery: once the database accepts writes again, switching works.
    repo.rejectSaves = false;
    await chat.newChat();
    expect(chat.messages, isEmpty);
    expect(chat.conversationId, isNot(id));
  });

  test('Deleting the open conversation discards it even when a save fails', () async {
    final repo = RejectingChatRepository();
    final engine = ControlledChatEngine();
    final ai = AiService(llm: engine);
    final chat = AiChatController(
      aiService: ai,
      speechEngine: ai.speechEngine,
      repository: repo,
    );
    addTearDown(chat.dispose);
    await chat.ready;

    final pending = chat.sendMessage('Explain hello');
    await Future<void>.delayed(Duration.zero);
    engine.streams[0].add('你好');
    await engine.streams[0].close();
    await pending;
    final id = chat.conversationId;
    expect(await repo.get(id), isNotNull);

    repo.rejectSaves = true;
    await chat.deleteConversation(id);
    expect(chat.messages, isEmpty);
    expect(chat.conversationId, isNot(id));

    repo.rejectSaves = false;
    expect(await repo.get(id), isNull);
  });
}
