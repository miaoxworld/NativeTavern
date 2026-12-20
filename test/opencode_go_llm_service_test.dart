import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:native_tavern/domain/models/tool_calling.dart';
import 'package:native_tavern/domain/services/llm_service.dart';
import 'package:native_tavern/domain/services/opencode_go.dart';
import 'package:native_tavern/domain/services/tool_calling/openai_tool_calling_adapter.dart';
import 'package:package_info_plus/package_info_plus.dart';

const _apiUrl = 'https://opencode.ai/inference/go/openai/v1';

LLMConfig _config({
  String apiUrl = _apiUrl,
  String apiKey = 'oc_test_key',
  String model = 'deepseek-v4.1-flash',
  String reasoningEffort = ReasoningEffort.auto,
  LLMProvider provider = LLMProvider.openAICompatible,
}) {
  return LLMConfig(
    provider: provider,
    model: model,
    apiKey: apiKey,
    apiUrl: apiUrl,
    reasoningEffort: reasoningEffort,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'NativeTavern',
      packageName: 'com.miaomiaoxworld.nativetavern',
      version: '0.1.19',
      buildNumber: '43',
      buildSignature: '',
    );
  });

  group('OpenCode Go requests sent by LLMService', () {
    test('non-streaming chat carries the session and product headers',
        () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);

      final result = await service.generateWithReasoning(
        const [
          {'role': 'user', 'content': 'Reply with one word.'},
        ],
        _config(),
        chatId: 'chat-alpha',
      );

      expect(result.content, 'ok');
      final options = adapter.lastOptions!;
      expect(options.uri.toString(), '$_apiUrl/chat/completions');
      expect(options.headers['Authorization'], 'Bearer oc_test_key');
      expect(options.headers['Content-Type'], 'application/json');
      expect(
        options.headers[openCodeGoSessionHeader],
        openCodeGoSessionId(
          apiKey: 'oc_test_key',
          apiUrl: _apiUrl,
          model: 'deepseek-v4.1-flash',
          chatId: 'chat-alpha',
        ),
      );
      expect(
          options.headers['User-Agent'], 'NativeTavern/0.1.19 (OpenCode Go)');
      final body = options.data as Map<String, dynamic>;
      expect(body['model'], 'deepseek-v4.1-flash');
      expect(body['stream'], isNot(true));
    });

    test('streaming chat carries the headers and returns the streamed reply',
        () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);

      final chunks = await service.generateStreamWithReasoning(
        const [
          {'role': 'user', 'content': 'Reply with one word.'},
        ],
        _config(),
        chatId: 'chat-alpha',
      ).toList();

      expect(chunks.map((c) => c.content ?? '').join(), 'ok');
      final headers = adapter.lastOptions!.headers;
      expect(
        headers[openCodeGoSessionHeader],
        openCodeGoSessionId(
          apiKey: 'oc_test_key',
          apiUrl: _apiUrl,
          model: 'deepseek-v4.1-flash',
          chatId: 'chat-alpha',
        ),
      );
      expect(headers['User-Agent'], 'NativeTavern/0.1.19 (OpenCode Go)');
      expect((adapter.lastOptions!.data as Map<String, dynamic>)['stream'],
          isTrue);
    });

    test('every turn and helper request keeps the same chat session', () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);
      const messages = [
        {'role': 'user', 'content': 'Reply with one word.'},
      ];

      await service
          .generateStreamWithReasoning(messages, _config(), chatId: 'c1')
          .toList();
      // Next turn, non-streaming helper call and tool turn for the same chat.
      await service
          .generateStreamWithReasoning(messages, _config(), chatId: 'c1')
          .toList();
      await service.generateWithReasoning(messages, _config(), chatId: 'c1');
      await service.generateToolTurn(
        baseMessages: const [
          {'role': 'user', 'content': 'Roll a die.'},
        ],
        continuationMessages: const [],
        config: _config(),
        toolConfiguration: const ToolCallingConfiguration.disabled(),
        adapter: const OpenAiToolCallingAdapter(),
        cancellationToken: ToolCancellationController().token,
        chatId: 'c1',
      );

      expect(adapter.requests, hasLength(4));
      final session = openCodeGoSessionId(
        apiKey: 'oc_test_key',
        apiUrl: _apiUrl,
        model: 'deepseek-v4.1-flash',
        chatId: 'c1',
      );
      for (final options in adapter.requests) {
        expect(options.headers[openCodeGoSessionHeader], session,
            reason: options.uri.toString());
        expect(
            options.headers['User-Agent'], 'NativeTavern/0.1.19 (OpenCode Go)');
      }
    });

    test('different chats use different sessions on the same connection',
        () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);
      const messages = [
        {'role': 'user', 'content': 'Reply with one word.'},
      ];

      await service
          .generateStreamWithReasoning(messages, _config(), chatId: 'c1')
          .toList();
      await service
          .generateStreamWithReasoning(messages, _config(), chatId: 'c2')
          .toList();

      final first = adapter.requests[0].headers[openCodeGoSessionHeader];
      final second = adapter.requests[1].headers[openCodeGoSessionHeader];
      expect(first, isNot(second));
    });

    test('the legacy /v1 path is detected and gets the same headers', () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);

      await service.generateStreamWithReasoning(
        const [
          {'role': 'user', 'content': 'hi'},
        ],
        _config(apiUrl: 'https://opencode.ai/inference/go/v1'),
        chatId: 'c1',
      ).toList();

      expect(adapter.lastOptions!.headers[openCodeGoSessionHeader], isNotNull);
      expect(adapter.lastOptions!.headers['User-Agent'], isNotNull);
    });

    test('model listing uses the product User-Agent', () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);

      final models = await service.getAvailableModels(_config());

      expect(models, ['deepseek-v4.1-flash']);
      final headers = adapter.lastOptions!.headers;
      expect(headers['User-Agent'], 'NativeTavern/0.1.19 (OpenCode Go)');
      expect(headers[openCodeGoSessionHeader], isNotNull);
    });
  });

  group('other endpoints stay unchanged', () {
    test(
        'an OpenAI-compatible endpoint that is not OpenCode Go gets no extra '
        'headers', () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);

      await service.generateStreamWithReasoning(
        const [
          {'role': 'user', 'content': 'hi'},
        ],
        _config(apiUrl: 'https://llm.example.com/v1'),
        chatId: 'c1',
      ).toList();

      final headers = adapter.lastOptions!.headers;
      expect(headers['Authorization'], 'Bearer oc_test_key');
      expect(headers['Content-Type'], 'application/json');
      expect(headers.containsKey(openCodeGoSessionHeader), isFalse);
      expect(headers.containsKey('User-Agent'), isFalse);
    });

    test('OpenRouter and DeepSeek requests keep their existing headers',
        () async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);

      await service.generateWithReasoning(
        const [
          {'role': 'user', 'content': 'hi'},
        ],
        _config(
          provider: LLMProvider.openRouter,
          apiUrl: 'https://openrouter.ai/api/v1',
          model: 'openai/gpt-test',
        ),
        chatId: 'c1',
      );
      var headers = adapter.lastOptions!.headers;
      expect(headers.containsKey(openCodeGoSessionHeader), isFalse);
      expect(headers.containsKey('User-Agent'), isFalse);

      await service.generateWithReasoning(
        const [
          {'role': 'user', 'content': 'hi'},
        ],
        _config(
          provider: LLMProvider.deepSeek,
          apiUrl: 'https://api.deepseek.com/v1',
          model: 'deepseek-chat',
        ),
        chatId: 'c1',
      );
      headers = adapter.lastOptions!.headers;
      expect(headers.containsKey(openCodeGoSessionHeader), isFalse);
      expect(headers.containsKey('User-Agent'), isFalse);
    });
  });

  group('reasoning effort on OpenCode Go', () {
    Future<Map<String, dynamic>> bodyFor(String effort) async {
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);
      await service.generateWithReasoning(
        const [
          {'role': 'user', 'content': 'hi'},
        ],
        _config(reasoningEffort: effort),
        chatId: 'c1',
      );
      return adapter.lastOptions!.data as Map<String, dynamic>;
    }

    test('max is sent as max instead of being downgraded to high', () async {
      expect((await bodyFor(ReasoningEffort.max))['reasoning_effort'], 'max');
      // Other providers keep their previous mapping.
      final adapter = _RecordingAdapter();
      final service = LLMService(dio: Dio()..httpClientAdapter = adapter);
      await service.generateWithReasoning(
        const [
          {'role': 'user', 'content': 'hi'},
        ],
        _config(
          reasoningEffort: ReasoningEffort.max,
          apiUrl: 'https://api.deepseek.com/v1',
          provider: LLMProvider.deepSeek,
          model: 'deepseek-chat',
        ),
      );
      expect(
        (adapter.lastOptions!.data as Map<String, dynamic>)['reasoning_effort'],
        'high',
      );
    });

    test('min is sent as minimal and explicit levels pass through', () async {
      expect(
        (await bodyFor(ReasoningEffort.min))['reasoning_effort'],
        'minimal',
      );
      expect((await bodyFor(ReasoningEffort.low))['reasoning_effort'], 'low');
      expect(
        (await bodyFor(ReasoningEffort.medium))['reasoning_effort'],
        'medium',
      );
      expect((await bodyFor(ReasoningEffort.high))['reasoning_effort'], 'high');
    });

    test('auto omits the field', () async {
      expect(
        (await bodyFor(ReasoningEffort.auto)).containsKey('reasoning_effort'),
        isFalse,
      );
    });
  });
}

class _RecordingAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = [];

  RequestOptions? get lastOptions => requests.isEmpty ? null : requests.last;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final path = options.uri.path;
    if (path.endsWith('/models')) {
      return _json({
        'object': 'list',
        'data': [
          {'id': 'deepseek-v4.1-flash', 'object': 'model'},
        ],
      });
    }
    final body = options.data;
    final wantsStream = body is Map && body['stream'] == true;
    if (wantsStream) {
      return ResponseBody.fromString(
        'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":null}]}\n\n'
        'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
        'data: [DONE]\n\n',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/event-stream'],
        },
      );
    }
    return _json({
      'id': 'test-completion',
      'object': 'chat.completion',
      'choices': [
        {
          'index': 0,
          'message': {'role': 'assistant', 'content': 'ok'},
          'finish_reason': 'stop',
        },
      ],
      'usage': {
        'prompt_tokens': 10,
        'completion_tokens': 2,
        'total_tokens': 12
      },
    });
  }

  ResponseBody _json(Object body) {
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
