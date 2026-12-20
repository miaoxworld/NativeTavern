import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:native_tavern/domain/services/opencode_go.dart';

void main() {
  group('OpenCode Go endpoint detection', () {
    test('matches the current and legacy official routes', () {
      expect(isOpenCodeGoEndpoint('https://opencode.ai/inference/go/openai/v1'),
          isTrue);
      expect(
          isOpenCodeGoEndpoint('https://opencode.ai/inference/go/v1'), isTrue);
      expect(isOpenCodeGoEndpoint('https://opencode.ai/zen/go/v1'), isTrue);
      expect(
        isOpenCodeGoEndpoint('https://opencode.ai/zen/go/v1/chat/completions'),
        isTrue,
      );
      expect(
        isOpenCodeGoEndpoint('  https://OPENCODE.AI/Inference/Go/OpenAI/v1/  '),
        isTrue,
      );
    });

    test('leaves unrelated endpoints alone', () {
      for (final url in const [
        'https://api.openai.com/v1',
        'https://api.deepseek.com/v1',
        'https://opencode.ai/inference/v1',
        'https://opencode.ai/api/models',
        'https://notopencode.ai/inference/go/openai/v1',
        'https://opencode.ai.evil.example/inference/go/openai/v1',
        'http://localhost:8080/v1',
        'not a url',
        '',
      ]) {
        expect(isOpenCodeGoEndpoint(url), isFalse, reason: url);
      }
    });
  });

  group('OpenCode Go headers', () {
    const apiUrl = 'https://opencode.ai/inference/go/openai/v1';
    const apiKey = 'oc_sk_test';

    test('include the session header and product User-Agent', () {
      final headers = openCodeGoHeaders(
        apiUrl: apiUrl,
        apiKey: apiKey,
        model: 'deepseek-v4.1-flash',
        chatId: 'chat-1',
        appVersion: '0.1.19',
      );
      expect(
          headers.keys, unorderedEquals(['x-opencode-session', 'User-Agent']));
      expect(
          headers['x-opencode-session'], matches(RegExp(r'^nt-[0-9a-f]{32}$')));
      expect(headers['User-Agent'], 'NativeTavern/0.1.19 (OpenCode Go)');
    });

    test('session is stable within a chat and differs between chats', () {
      String session(String? chatId) => openCodeGoSessionId(
            apiKey: apiKey,
            apiUrl: apiUrl,
            model: 'deepseek-v4.1-flash',
            chatId: chatId,
          );

      final first = session('chat-1');
      expect(session('chat-1'), first, reason: 'same chat keeps its route');
      expect(session('chat-2'), isNot(first));
      expect(session(null), isNot(first));
      expect(session(null), session(''), reason: 'blank chat is unassigned');
    });

    test('session depends only on chat id and key, not on the model', () {
      // A chat keeps its routing affinity even when the user switches model.
      final a = openCodeGoSessionId(
        apiKey: apiKey,
        apiUrl: apiUrl,
        model: 'deepseek-v4.1-flash',
        chatId: 'chat-1',
      );
      final b = openCodeGoSessionId(
        apiKey: apiKey,
        apiUrl: 'https://opencode.ai/zen/go/v1',
        model: 'another-model',
        chatId: 'chat-1',
      );
      expect(a, b);
    });

    test("session matches SillyTavern's HMAC derivation", () {
      // Same algorithm as SillyTavern: HMAC-SHA256(key, chatId), first 128
      // bits, prefixed so the value is visibly namespaced.
      final expected = Hmac(sha256, utf8.encode(apiKey))
          .convert(utf8.encode('chat-1'))
          .toString()
          .substring(0, 32);
      expect(
        openCodeGoSessionId(
          apiKey: apiKey,
          apiUrl: apiUrl,
          model: 'deepseek-v4.1-flash',
          chatId: 'chat-1',
        ),
        'nt-$expected',
      );
    });

    test('the API key is never echoed in the session or User-Agent', () {
      final headers = openCodeGoHeaders(
        apiUrl: apiUrl,
        apiKey: 'oc_sk_super-secret-value',
        model: 'deepseek-v4.1-flash',
        chatId: 'chat-1',
        appVersion: '0.1.19',
      );
      expect(
          headers.values.join(), isNot(contains('oc_sk_super-secret-value')));
    });

    test('requests without chat or version still carry valid headers', () {
      final headers = openCodeGoHeaders(
        apiUrl: apiUrl,
        apiKey: apiKey,
        model: 'deepseek-v4.1-flash',
      );
      expect(
          headers['x-opencode-session'], matches(RegExp(r'^nt-[0-9a-f]{32}$')));
      expect(headers['User-Agent'], 'NativeTavern (OpenCode Go)');
      expect(
        openCodeGoSessionId(apiKey: '', apiUrl: apiUrl, model: 'm'),
        matches(RegExp(r'^nt-[0-9a-f]{32}$')),
      );
    });

    test('other endpoints get no extra headers at all', () {
      expect(
        openCodeGoHeaders(
          apiUrl: 'https://api.deepseek.com/v1',
          apiKey: apiKey,
          model: 'deepseek-chat',
          chatId: 'chat-1',
          appVersion: '0.1.19',
        ),
        isEmpty,
      );
      expect(
        openCodeGoHeaders(
          apiUrl: 'https://opencode.ai/inference/v1',
          apiKey: apiKey,
          model: 'deepseek-v4.1-flash',
        ),
        isEmpty,
      );
    });
  });
}
