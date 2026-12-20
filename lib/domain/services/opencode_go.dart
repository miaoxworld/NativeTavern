import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Header the OpenCode Go inference gateway uses to keep a conversation on a
/// stable route and prompt-cache affinity. Chat completion requests without
/// it are rejected with `400 MissingSessionID`.
const String openCodeGoSessionHeader = 'x-opencode-session';

/// Product token NativeTavern uses to identify itself to OpenCode Go.
const String openCodeGoProductName = 'NativeTavern';

final RegExp _gatewayPath = RegExp(r'^/(?:inference|zen)/go(?:/|$)');

/// Whether [apiUrl] points at the OpenCode Go gateway instead of another
/// OpenAI-compatible service.
///
/// Both the current `/inference/go/...` routes and the legacy `/zen/go/...`
/// routes match. Only the official OpenCode hosts are recognised, so a
/// self-hosted gateway that happens to use a similar path is left untouched.
bool isOpenCodeGoEndpoint(String apiUrl) {
  final uri = Uri.tryParse(apiUrl.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
  final host = uri.host.toLowerCase();
  if (host != 'opencode.ai' && !host.endsWith('.opencode.ai')) return false;
  return _gatewayPath.hasMatch(uri.path.toLowerCase());
}

/// Product User-Agent for OpenCode Go requests.
///
/// OpenCode asks non-OpenCode clients to identify themselves with their own
/// product name instead of a generic HTTP library name. [appVersion] is the
/// installed app version at runtime; the product name alone is used when the
/// version cannot be read.
String openCodeGoUserAgent([String appVersion = '']) {
  final version = appVersion.trim();
  if (version.isEmpty) return '$openCodeGoProductName (OpenCode Go)';
  return '$openCodeGoProductName/$version (OpenCode Go)';
}

/// Stable, non-secret session identifier for an OpenCode Go request.
///
/// Follows SillyTavern's OpenCode Go provider: HMAC-SHA256 of the chat ID keyed
/// by a local secret. Here the API key is that local key, so the identifier
/// cannot be traced back to a chat ID without the key and the key itself never
/// appears in the header. The same chat therefore keeps one session across
/// turns and app restarts, which lets the gateway route consistently and reuse
/// prompt caches.
///
/// Requests that are not tied to a chat (for example a standalone helper
/// call) fall back to a session scoped to the endpoint and model so they
/// still get a valid, stable identifier.
String openCodeGoSessionId({
  required String apiKey,
  required String apiUrl,
  required String model,
  String? chatId,
}) {
  final normalizedChatId = chatId?.trim() ?? '';
  final scope = normalizedChatId.isNotEmpty
      ? normalizedChatId
      : 'connection:${apiUrl.trim().toLowerCase()}\n${model.trim()}';
  final secret = apiKey.isEmpty ? openCodeGoProductName : apiKey;
  final digest = Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(scope));
  return 'nt-${digest.toString().substring(0, 32)}';
}

/// Request headers that OpenCode Go requires or expects, for an
/// OpenAI-compatible request to [apiUrl].
///
/// Returns an empty map for every other endpoint, so requests to unrelated
/// services are byte-for-byte unchanged. [chatId] ties the session to one
/// conversation, matching SillyTavern's per-chat session derivation.
Map<String, String> openCodeGoHeaders({
  required String apiUrl,
  required String apiKey,
  required String model,
  String? chatId,
  String appVersion = '',
}) {
  if (!isOpenCodeGoEndpoint(apiUrl)) return const <String, String>{};
  return <String, String>{
    openCodeGoSessionHeader: openCodeGoSessionId(
      apiKey: apiKey,
      apiUrl: apiUrl,
      model: model,
      chatId: chatId,
    ),
    'User-Agent': openCodeGoUserAgent(appVersion),
  };
}
