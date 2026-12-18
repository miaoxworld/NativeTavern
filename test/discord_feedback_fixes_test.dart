import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_tavern/data/database/database.dart' as db;
import 'package:native_tavern/data/models/character.dart' as models;
import 'package:native_tavern/data/models/chat.dart' as models;
import 'package:native_tavern/data/repositories/chat_repository.dart';
import 'package:native_tavern/domain/services/llm_service.dart';
import 'package:native_tavern/domain/services/tts_service.dart';
import 'package:native_tavern/presentation/providers/chat_providers.dart';

class _NoopSystemTTSBackend implements SystemTTSBackend {
  @override
  Future<void> initialize() async {}
  @override
  Future<List<Map<String, Object?>>> loadVoices() async => const [];
  @override
  Future<void> pause() async {}
  @override
  void setCancelHandler(VoidCallback handler) {}
  @override
  void setCompletionHandler(VoidCallback handler) {}
  @override
  void setContinueHandler(VoidCallback handler) {}
  @override
  void setErrorHandler(void Function(String message) handler) {}
  @override
  void setPauseHandler(VoidCallback handler) {}
  @override
  Future<void> setPitch(double pitch) async {}
  @override
  void setProgressHandler(TTSProgressHandler handler) {}
  @override
  Future<void> setSpeechRate(double rate) async {}
  @override
  void setStartHandler(VoidCallback handler) {}
  @override
  Future<void> setVoice(String name, String locale) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> speak(String text, {required bool requestAudioFocus}) async {}
  @override
  Future<void> stop() async {}
}

class _StubHttpClientAdapter implements HttpClientAdapter {
  _StubHttpClientAdapter(this.handler);

  final ResponseBody Function(RequestOptions options) handler;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Discord feedback fixes regression tests', () {
    test('ChatRepository persists reasoning and reasoningSwipes across pagination reloads', () async {
      final database = db.AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);

      final repo = ChatRepository(database);
      final now = DateTime(2026, 12, 18, 8, 0);
      await database.into(database.characters).insert(
            db.CharactersCompanion.insert(
              id: 'char-1',
              name: 'Test Character',
              createdAt: now,
              modifiedAt: now,
            ),
          );
      await repo.createChat(
        models.Chat(
          id: 'chat-1',
          characterId: 'char-1',
          title: 'DeepSeek Long Chat',
          createdAt: now,
          updatedAt: now,
        ),
      );

      final msg = models.ChatMessage(
        id: 'msg-51',
        chatId: 'chat-1',
        role: models.MessageRole.assistant,
        content: 'Final answer.',
        timestamp: now.add(const Duration(seconds: 51)),
        swipes: const ['Final answer.', 'Second swipe.'],
        currentSwipeIndex: 1,
        reasoning: 'Second chain of thought',
        reasoningSwipes: const ['First chain of thought', 'Second chain of thought'],
        metadata: const {'source': 'test'},
      );
      await repo.addMessage(msg);

      final loadedPage = await repo.getMessagesPage('chat-1', limit: 50, offset: 0);
      expect(loadedPage, hasLength(1));
      final loaded = loadedPage.first;
      expect(loaded.reasoning, 'Second chain of thought');
      expect(loaded.reasoningSwipes, ['First chain of thought', 'Second chain of thought']);
      expect(loaded.currentReasoning, 'Second chain of thought');
      expect(loaded.metadata, {'source': 'test'});

      // Update reasoning on swipe/edit and verify persistence
      await repo.updateMessage(
        loaded.copyWith(
          reasoning: 'Updated thought',
          reasoningSwipes: const ['First chain of thought', 'Updated thought'],
        ),
      );
      final reloaded = (await repo.getMessages('chat-1')).single;
      expect(reloaded.reasoning, 'Updated thought');
      expect(reloaded.reasoningSwipes, ['First chain of thought', 'Updated thought']);
    });

    test('LLMService.buildGeminiRequestData extracts systemInstruction and prevents trailing model turn', () {
      final service = LLMService();
      const config = LLMConfig(
        provider: LLMProvider.gemini,
        apiUrl: 'https://generativelanguage.googleapis.com/v1beta',
        apiKey: 'test-key',
        model: 'gemini-3.6-flash',
      );

      final body = service.buildGeminiRequestData(
        const [
          {'role': 'system', 'content': 'System rule 1'},
          {'role': 'system', 'content': 'System rule 2'},
          {'role': 'assistant', 'content': 'Greeting from character'},
        ],
        config,
      );

      expect(body['systemInstruction'], {
        'parts': [
          {'text': 'System rule 1\n\nSystem rule 2'},
        ],
      });
      final contents = body['contents'] as List<Map<String, dynamic>>;
      expect(contents.any((m) => m['role'] == 'system'), isFalse);
      expect(contents.first['role'], 'model');
      expect(contents.last['role'], 'user');
    });

    test('LLMService.extractGeminiParts handles boolean thought parts and string thought fields', () {
      final modern = LLMService.extractGeminiParts(const [
        {'thought': true, 'text': 'Internal step 1. '},
        {'thought': true, 'text': 'Internal step 2.'},
        {'text': 'Visible reply.'},
      ]);
      expect(modern.reasoning, 'Internal step 1. Internal step 2.');
      expect(modern.content, 'Visible reply.');

      final legacy = LLMService.extractGeminiParts(const [
        {'thought': 'Legacy thought'},
        {'text': 'Legacy reply'},
      ]);
      expect(legacy.reasoning, 'Legacy thought');
      expect(legacy.content, 'Legacy reply');
    });

    test('TTSService.getVoicesForSettings loads ElevenLabs voices and OpenAI standard/custom voices', () async {
      final dio = Dio();
      final adapter = _StubHttpClientAdapter((options) {
        if (options.uri.toString() == 'https://api.elevenlabs.io/v1/voices') {
          expect(options.headers['xi-api-key'], 'el-secret');
          return ResponseBody.fromString(
            jsonEncode({
              'voices': [
                {
                  'voice_id': 'v_custom_1',
                  'name': 'Aria Custom',
                  'labels': {'accent': 'american', 'gender': 'female'},
                },
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        if (options.uri.toString() == 'http://localhost:7851/v1/audio/voices') {
          return ResponseBody.fromString(
            jsonEncode({
              'voices': ['narrator_hd', 'alloy'],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        return ResponseBody.fromString('not found', 404);
      });
      dio.httpClientAdapter = adapter;

      final tts = TTSService(
        dio: dio,
        systemTts: _NoopSystemTTSBackend(),
      );
      addTearDown(tts.dispose);

      final elevenVoices = await tts.getVoicesForSettings(
        const TTSSettings(
          provider: TTSProvider.elevenlabs,
          apiKey: 'el-secret',
        ),
      );
      expect(elevenVoices, hasLength(1));
      expect(elevenVoices.first.id, 'v_custom_1');
      expect(elevenVoices.first.name, 'Aria Custom');

      final oaiVoices = await tts.getVoicesForSettings(
        const TTSSettings(
          provider: TTSProvider.openaiCompatible,
          apiEndpoint: 'http://localhost:7851/v1/audio/speech',
        ),
      );
      final oaiIds = oaiVoices.map((v) => v.id).toList();
      expect(oaiIds, containsAll(['alloy', 'echo', 'nova', 'narrator_hd']));
      // Ensure no duplicates for 'alloy'
      expect(oaiIds.where((id) => id == 'alloy'), hasLength(1));
    });

    test('ActiveChatNotifier.buildGroupConversationMessages isolates speaker roles so characters do not speak for others', () {
      final now = DateTime(2026, 12, 18, 8, 0);
      final alice = models.Character(
        id: 'alice',
        name: 'Alice',
        createdAt: now,
        modifiedAt: now,
      );

      final formatted = ActiveChatNotifier.buildGroupConversationMessages(
        respondingCharacter: alice,
        chatMessages: [
          models.ChatMessage(
            id: '1',
            chatId: 'g1',
            role: models.MessageRole.user,
            content: 'Hello everyone!',
            timestamp: now,
          ),
          models.ChatMessage(
            id: '2',
            chatId: 'g1',
            role: models.MessageRole.assistant,
            content: 'Hi there!',
            characterId: 'alice',
            characterName: 'Alice',
            timestamp: now.add(const Duration(seconds: 1)),
          ),
          models.ChatMessage(
            id: '3',
            chatId: 'g1',
            role: models.MessageRole.assistant,
            content: 'Nice to meet you.',
            characterId: 'bob',
            characterName: 'Bob',
            timestamp: now.add(const Duration(seconds: 2)),
          ),
        ],
      );

      expect(formatted, [
        {'role': 'user', 'content': 'Hello everyone!'},
        {'role': 'assistant', 'content': 'Hi there!'},
        {'role': 'user', 'content': '[Bob]: Nice to meet you.'},
      ]);

      // When Alice spoke last, a continuation user cue is appended
      final afterSelf = ActiveChatNotifier.buildGroupConversationMessages(
        respondingCharacter: alice,
        chatMessages: [
          models.ChatMessage(
            id: '1',
            chatId: 'g1',
            role: models.MessageRole.assistant,
            content: 'I spoke last.',
            characterId: 'alice',
            characterName: 'Alice',
            timestamp: now,
          ),
        ],
      );
      expect(afterSelf.first, {'role': 'assistant', 'content': 'I spoke last.'});
      expect(afterSelf.last['role'], 'user');
      expect(afterSelf.last['content'], contains('Alice'));
    });
  });
}
