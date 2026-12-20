import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_tavern/core/services/initialization_service.dart';
import 'package:native_tavern/data/database/database.dart' hide Chat;
import 'package:native_tavern/data/models/character.dart' as models;
import 'package:native_tavern/data/models/chat.dart';
import 'package:native_tavern/data/models/regex_script.dart';
import 'package:native_tavern/data/repositories/character_repository.dart';
import 'package:native_tavern/data/repositories/chat_repository.dart';
import 'package:native_tavern/data/repositories/world_info_repository.dart';
import 'package:native_tavern/domain/models/built_in_tool.dart';
import 'package:native_tavern/domain/models/tool_calling.dart';
import 'package:native_tavern/domain/models/tool_generation.dart';
import 'package:native_tavern/domain/repositories/mcp_repository.dart';
import 'package:native_tavern/domain/services/capability_registry.dart';
import 'package:native_tavern/domain/services/image_generation_service.dart';
import 'package:native_tavern/domain/services/llm_service.dart';
import 'package:native_tavern/domain/services/mcp/mcp_client_manager.dart';
import 'package:native_tavern/domain/services/regex_service.dart';
import 'package:native_tavern/domain/services/tool_calling/built_in_tool_service.dart';
import 'package:native_tavern/domain/services/tool_calling/tool_calling_adapter.dart';
import 'package:native_tavern/domain/services/tool_calling/tool_execution_audit_service.dart';
import 'package:native_tavern/domain/services/tool_calling/tool_generation_loop.dart';
import 'package:native_tavern/presentation/providers/chat_providers.dart';
import 'package:native_tavern/presentation/providers/context_usage_providers.dart';
import 'package:native_tavern/presentation/providers/regex_providers.dart';
import 'package:native_tavern/presentation/providers/settings_providers.dart';
import 'package:native_tavern/presentation/providers/tool_calling_providers.dart';
import 'package:native_tavern/presentation/providers/vector_storage_providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WorldInfoRepository keyword matching & probability', () {
    test('matchesKeyword supports CJK whole-word, ASCII whole-word, and regex',
        () {
      expect(
        WorldInfoRepository.matchesKeyword(
          '今天遇到了副导演，他正在看剧本',
          '副导演',
          caseSensitive: false,
          matchWholeWords: true,
        ),
        isTrue,
      );
      expect(
        WorldInfoRepository.matchesKeyword(
          'a cat sits on the mat',
          'cat',
          caseSensitive: false,
          matchWholeWords: true,
        ),
        isTrue,
      );
      expect(
        WorldInfoRepository.matchesKeyword(
          'a caterpillar crawls',
          'cat',
          caseSensitive: false,
          matchWholeWords: true,
        ),
        isFalse,
      );
      expect(
        WorldInfoRepository.matchesKeyword(
          'The ancient WYVERN roars',
          '/dragon|wyvern/i',
          caseSensitive: true,
          matchWholeWords: false,
        ),
        isTrue,
      );
    });

    test('findMatchingEntries triggers entries with probability 0 and CJK keys',
        () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      final repo = WorldInfoRepository(database);

      final worldInfo = await repo.createWorldInfo(
        name: '中文世界书',
        isGlobal: true,
      );
      final created = await repo.addEntry(
        worldInfoId: worldInfo.id,
        keys: const [' 副导演 '],
        content: '副导演负责现场调度。',
      );
      await repo.updateEntry(
        created.copyWith(
          matchWholeWords: true,
          probability: 0,
        ),
      );

      final matches = await repo.findMatchingEntries(
        '我们找副导演聊聊剧本吧',
        [worldInfo.id],
      );
      expect(matches, hasLength(1));
      expect(matches.single.content, '副导演负责现场调度。');
    });
  });

  group('RegexService & chat integration', () {
    test('honors /g vs single-match flag', () {
      final now = DateTime.now();
      final globalScript = RegexScript(
        id: 'r1',
        scriptName: 'global',
        findRegex: '/foo/gi',
        replaceString: 'bar',
        placement: const [RegexPlacement.aiOutput],
        createdAt: now,
        updatedAt: now,
      );
      expect(
        RegexService.instance.runRegexScript(globalScript, 'Foo and FOO'),
        'bar and bar',
      );

      final singleScript = RegexScript(
        id: 'r2',
        scriptName: 'single',
        findRegex: '/foo/i',
        replaceString: 'bar',
        placement: const [RegexPlacement.aiOutput],
        createdAt: now,
        updatedAt: now,
      );
      expect(
        RegexService.instance.runRegexScript(singleScript, 'Foo and FOO'),
        'bar and FOO',
      );
    });

    test(
        'sendMessage applies userInput, promptOnly, and aiOutput regex scripts',
        () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final directory = Directory.systemTemp.createTempSync('nt_regex_chat');
      final chatRepository = ChatRepository(database);
      final characterRepository = CharacterRepository(database, directory.path);
      final llm = _CapturingLLMService(reply: 'raw-ai-reply');
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          dataPathProvider.overrideWithValue(directory.path),
          characterRepositoryProvider.overrideWithValue(characterRepository),
          chatRepositoryProvider.overrideWithValue(chatRepository),
          llmServiceProvider.overrideWithValue(llm),
          sharedPreferencesProvider.overrideWithValue(preferences),
          ragContextProvider.overrideWithValue((_) async => null),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await database.close();
        directory.deleteSync(recursive: true);
      });

      final now = DateTime.now();
      await characterRepository.createCharacter(
        models.Character(
          id: 'regex-char',
          name: 'Mira',
          description: 'Test character',
          createdAt: now,
          modifiedAt: now,
        ),
      );

      final regexNotifier = container.read(globalRegexScriptsProvider.notifier);
      await regexNotifier.addScript(
        RegexScript(
          id: 'u-replace',
          scriptName: 'User replace',
          findRegex: 'first',
          replaceString: 'second',
          placement: const [RegexPlacement.userInput],
          createdAt: now,
          updatedAt: now,
        ),
      );
      await regexNotifier.addScript(
        RegexScript(
          id: 'u-prompt',
          scriptName: 'User prompt only',
          findRegex: 'second',
          replaceString: 'second-prompt',
          placement: const [RegexPlacement.userInput],
          promptOnly: true,
          createdAt: now,
          updatedAt: now,
        ),
      );
      await regexNotifier.addScript(
        RegexScript(
          id: 'ai-replace',
          scriptName: 'AI replace',
          findRegex: '/raw-ai-reply/g',
          replaceString: 'clean-ai-reply',
          placement: const [RegexPlacement.aiOutput],
          createdAt: now,
          updatedAt: now,
        ),
      );

      final chatNotifier = container.read(activeChatProvider.notifier);
      final chatId = await chatNotifier.createChat('regex-char');
      await chatNotifier.sendMessage(
        'first',
        const LLMConfig(
          provider: LLMProvider.openAICompatible,
          model: 'test-model',
          apiKey: 'test-key',
          apiUrl: 'https://example.test/v1',
          streamEnabled: false,
        ),
      );

      final saved = await chatRepository.getMessages(chatId!);
      expect(saved.map((m) => m.content), ['second', 'clean-ai-reply']);
      expect(
        llm.capturedMessages?.any((m) => m['content'] == 'second-prompt'),
        isTrue,
      );
    });
  });

  group('Reasoning controls & extraction', () {
    test(
        'ReasoningEffort includes off and extractOpenAIReasoning handles all formats',
        () {
      expect(ReasoningEffort.values, contains(ReasoningEffort.off));
      expect(
        LLMService.extractOpenAIReasoning({'reasoning_content': 'step 1'}),
        'step 1',
      );
      expect(
        LLMService.extractOpenAIReasoning({'reasoning': 'openrouter thought'}),
        'openrouter thought',
      );
      expect(
        LLMService.extractOpenAIReasoning({
          'reasoning_details': [
            {'type': 'reasoning.text', 'text': 'part A '},
            {'type': 'reasoning.summary', 'summary': 'part B'},
          ],
        }),
        'part A part B',
      );
    });
  });

  group('generate_image built-in tool attachments', () {
    test(
        'ToolGenerationLoop propagates persisted attachments without leaking paths to LLM',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('nt_tool_img');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final registry = BuiltInToolRegistry([
        GenerateImageToolExecutor(
          _FakeToolImageGenerator(),
          imagePersister: (result) => persistToolGeneratedImages(
            result,
            getDocumentsDirectory: () async => tempDir,
          ),
        ),
      ]);
      final builtInService = BuiltInToolExecutionService(registry: registry);
      final mcpManager = McpClientManager(
        settingsRepository: MemoryMcpSettingsRepository(),
        credentialRepository: MemoryMcpCredentialRepository(),
        activityRepository: MemoryMcpActivityRepository(),
        toolAuditRepository: MemoryToolExecutionAuditRepository(),
      );
      addTearDown(mcpManager.close);

      Map<String, dynamic>? toolResultSentToModel;
      var turn = 0;
      final loop = ToolGenerationLoop(
        builtInTools: builtInService,
        mcpManager: mcpManager,
        transport: ({
          required baseMessages,
          required continuationMessages,
          required config,
          required toolConfiguration,
          required adapter,
          required cancellationToken,
          String? chatId,
        }) async {
          turn++;
          if (turn == 1) {
            return ToolProviderTurn(
              assistant: ToolAssistantMessage(
                text: '',
                toolCalls: [
                  ToolCall.ready(
                    id: 'call_img_1',
                    name: GenerateImageToolExecutor.toolName,
                    arguments: const {'prompt': 'a glowing lantern'},
                    rawArguments: '{"prompt":"a glowing lantern"}',
                  ),
                ],
              ),
              continuationMessage: const {'role': 'assistant', 'content': ''},
            );
          }
          toolResultSentToModel = continuationMessages.last;
          return ToolProviderTurn(
            assistant: ToolAssistantMessage(text: 'Here is your lantern!'),
            continuationMessage: const {
              'role': 'assistant',
              'content': 'Here is your lantern!',
            },
          );
        },
      );

      final result = await loop.run(
        chatId: 'chat-1',
        messages: const [
          {'role': 'user', 'content': 'Draw a lantern'},
        ],
        config: const LLMConfig(
          provider: LLMProvider.openAICompatible,
          model: 'test-model',
          apiKey: 'key',
          apiUrl: 'https://example.test/v1',
        ),
        settings: ToolCallingSettings(
          enabled: true,
          enabledBuiltInTools: const [GenerateImageToolExecutor.toolName],
        ),
        capabilities: ToolCapabilitySnapshot.available(
          const [CapabilityId.imageGeneration],
        ),
        cancellationToken: ToolCancellationController().token,
        requestBuiltInApproval: (_) async => ToolApprovalDecision.approveOnce,
      );

      expect(result, isNotNull);
      expect(result!.content, 'Here is your lantern!');
      expect(result.attachments, hasLength(1));
      final attachment = result.attachments.single;
      expect(File(attachment.path).existsSync(), isTrue);
      expect(attachment.mimeType, 'image/png');
      expect(
        toolResultSentToModel?['content'].toString(),
        isNot(contains(tempDir.path)),
      );
    });
  });

  group('Context usage >50 messages', () {
    test(
        'chatMessagesForContextUsageProvider loads all messages past 50-message page',
        () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final directory = Directory.systemTemp.createTempSync('nt_ctx_50');
      final chatRepository = ChatRepository(database);
      final characterRepository = CharacterRepository(database, directory.path);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          dataPathProvider.overrideWithValue(directory.path),
          characterRepositoryProvider.overrideWithValue(characterRepository),
          chatRepositoryProvider.overrideWithValue(chatRepository),
          llmServiceProvider.overrideWithValue(LLMService()),
          sharedPreferencesProvider.overrideWithValue(preferences),
          ragContextProvider.overrideWithValue((_) async => null),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await database.close();
        directory.deleteSync(recursive: true);
      });

      final now = DateTime.now();
      await characterRepository.createCharacter(
        models.Character(
          id: 'char-50',
          name: 'LongChat',
          createdAt: now,
          modifiedAt: now,
        ),
      );
      final chat = Chat(
        id: 'chat-50',
        characterId: 'char-50',
        title: 'Long Chat',
        createdAt: now,
        updatedAt: now,
      );
      await chatRepository.createChat(chat);
      for (var i = 0; i < 65; i++) {
        await chatRepository.addMessage(
          ChatMessage(
            id: 'msg-$i',
            chatId: 'chat-50',
            role: i.isEven ? MessageRole.user : MessageRole.assistant,
            content: 'Message number $i',
            timestamp: now.add(Duration(seconds: i)),
          ),
        );
      }

      await container.read(activeChatProvider.notifier).loadChat('chat-50');
      final activeState = container.read(activeChatProvider);
      expect(activeState.messages.length, 50);
      expect(activeState.hasOlderMessages, isTrue);

      final allMessages =
          await container.read(chatMessagesForContextUsageProvider.future);
      expect(allMessages.length, 65);
    });
  });
}

class _CapturingLLMService extends LLMService {
  _CapturingLLMService({required this.reply});

  final String reply;
  List<Map<String, dynamic>>? capturedMessages;

  @override
  Future<LLMResponse> generateWithReasoning(
    List<Map<String, dynamic>> messages,
    LLMConfig config,
    {
      String? chatId,
    }
  ) async {
    capturedMessages = messages;
    return LLMResponse(content: reply);
  }
}

final class _FakeToolImageGenerator implements ToolImageGenerator {
  @override
  bool get isAvailable => true;

  @override
  Future<ImageGenResult?> generate(
    ImageGenRequest request,
    ToolCancellationToken cancellationToken,
  ) async {
    return ImageGenResult(
      images: [
        Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10])
      ],
      prompt: request.prompt,
      format: 'png',
      seed: 42,
    );
  }
}
