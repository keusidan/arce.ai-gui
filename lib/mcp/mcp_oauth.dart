import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// A step of the sign-in failed. The text is for the screen.
class OAuthException implements Exception {
  OAuthException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// What an MCP server's authorization server publishes (RFC 8414), or the usual paths when it publishes
/// nothing.
class OAuthServerInfo {
  const OAuthServerInfo({
    required this.issuer,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    this.registrationEndpoint,
    this.scopes = const [],
    this.resource = '',
  });

  final String issuer;
  final String authorizationEndpoint;
  final String tokenEndpoint;

  /// Where a client registers itself (RFC 7591); null when the server has none.
  final String? registrationEndpoint;

  /// What the protected resource says it needs (may be empty).
  final List<String> scopes;

  /// The identity of the MCP server (RFC 8707 `resource`).
  final String resource;
}

/// What is kept after a sign-in: the tokens, and what is needed to refresh them. Kept in the secure storage,
/// never in the settings document.
class OAuthRecord {
  const OAuthRecord({
    required this.clientId,
    this.clientSecret = '',
    required this.accessToken,
    this.refreshToken = '',
    this.expiresAtMs = 0,
    required this.tokenEndpoint,
    this.resource = '',
    this.scope = '',
  });

  final String clientId;
  final String clientSecret;
  final String accessToken;
  final String refreshToken;

  /// Epoch milliseconds when the access token ends; 0 when the server did not say.
  final int expiresAtMs;
  final String tokenEndpoint;
  final String resource;
  final String scope;

  bool get canRefresh => refreshToken.isNotEmpty && clientId.isNotEmpty && tokenEndpoint.isNotEmpty;

  OAuthRecord copyWith({String? accessToken, String? refreshToken, int? expiresAtMs, String? scope}) => OAuthRecord(
        clientId: clientId,
        clientSecret: clientSecret,
        accessToken: accessToken ?? this.accessToken,
        refreshToken: refreshToken ?? this.refreshToken,
        expiresAtMs: expiresAtMs ?? this.expiresAtMs,
        tokenEndpoint: tokenEndpoint,
        resource: resource,
        scope: scope ?? this.scope,
      );

  Map<String, Object?> toJson() => {
        'clientId': clientId,
        'clientSecret': clientSecret,
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'expiresAtMs': expiresAtMs,
        'tokenEndpoint': tokenEndpoint,
        'resource': resource,
        'scope': scope,
      };

  static OAuthRecord? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw);
      if (j is! Map) return null;
      String text(String k) => j[k] is String ? j[k] as String : '';
      final record = OAuthRecord(
        clientId: text('clientId'),
        clientSecret: text('clientSecret'),
        accessToken: text('accessToken'),
        refreshToken: text('refreshToken'),
        expiresAtMs: (j['expiresAtMs'] as num?)?.toInt() ?? 0,
        tokenEndpoint: text('tokenEndpoint'),
        resource: text('resource'),
        scope: text('scope'),
      );
      return record.accessToken.isEmpty ? null : record;
    } catch (_) {
      return null;
    }
  }

  String encode() => jsonEncode(toJson());
}

/// Where the browser sends the user back to. One object per sign-in.
abstract class OAuthRedirect {
  /// Starts listening and returns the address to register and to send in the request.
  Future<String> start();

  /// The address the browser came back to; throws [OAuthException] when nothing came in time.
  Future<Uri> waitForCallback(Duration timeout);

  Future<void> close();
}

/// OAuth 2.1 for an MCP server: the authorization code flow with PKCE (S256), the server's metadata found by
/// itself (RFC 9728, RFC 8414), the client registered by itself (RFC 7591), and the `resource` indicator
/// (RFC 8707). This is the flow the MCP specification asks of a client.
class McpOAuth {
  McpOAuth({http.Client? client, Random? random, this.timeout = const Duration(seconds: 20), DateTime Function()? now})
      : _client = client ?? http.Client(),
        _random = random ?? Random.secure(),
        _now = now ?? DateTime.now;

  final http.Client _client;
  final Random _random;
  final Duration timeout;
  final DateTime Function() _now;

  static const clientName = 'ARCE.AI';

  // ---- the pieces, each of them testable on its own ----

  /// A random verifier of 64 characters of the unreserved set (RFC 7636 allows 43 to 128).
  String newVerifier() {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
    return List.generate(64, (_) => chars[_random.nextInt(chars.length)]).join();
  }

  static String challengeOf(String verifier) => base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');

  String newState() => base64Url.encode(List.generate(24, (_) => _random.nextInt(256))).replaceAll('=', '');

  /// `resource_metadata` and `scope` from a `WWW-Authenticate: Bearer …` header.
  static Map<String, String> parseChallenge(String? header) {
    final out = <String, String>{};
    if (header == null) return out;
    for (final m in RegExp(r'([A-Za-z_][A-Za-z0-9_-]*)="([^"]*)"').allMatches(header)) {
      out[m.group(1)!.toLowerCase()] = m.group(2)!;
    }
    return out;
  }

  static Uri _origin(Uri u) => Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null);

  Future<Map<String, Object?>?> _getJson(Uri uri) async {
    try {
      final response = await _client.get(uri, headers: const {'Accept': 'application/json'}).timeout(timeout);
      if (response.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } on Object {
      return null;
    }
  }

  /// Asks the server without a token. The header of a 401 is where it says how to sign in; null when it
  /// did not answer 401 (then nothing needs signing in, or the address is wrong).
  Future<String?> probeChallenge(String mcpUrl) async {
    final response = await _client
        .post(
          Uri.parse(mcpUrl),
          headers: const {'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'initialize',
            'params': {
              'protocolVersion': '2025-06-18',
              'capabilities': <String, Object?>{},
              'clientInfo': {'name': clientName, 'version': '1'},
            },
          }),
        )
        .timeout(timeout);
    if (response.statusCode != 401) return null;
    return response.headers['www-authenticate'] ?? '';
  }

  Future<OAuthServerInfo> discover(String mcpUrl, {String? challenge}) async {
    final mcp = Uri.parse(mcpUrl);
    final parsed = parseChallenge(challenge);
    final candidates = <Uri>[
      if (parsed['resource_metadata'] != null) Uri.parse(parsed['resource_metadata']!),
      if (mcp.path.isNotEmpty && mcp.path != '/') _origin(mcp).replace(path: '/.well-known/oauth-protected-resource${mcp.path}'),
      _origin(mcp).replace(path: '/.well-known/oauth-protected-resource'),
    ];
    Map<String, Object?>? resourceMeta;
    for (final u in candidates) {
      resourceMeta = await _getJson(u);
      if (resourceMeta != null) break;
    }
    final servers = resourceMeta?['authorization_servers'];
    final issuer = servers is List && servers.isNotEmpty && servers.first is String ? servers.first as String : _origin(mcp).toString();
    final issuerUri = Uri.parse(issuer);
    final issuerPath = issuerUri.path == '/' ? '' : issuerUri.path;
    final meta = await _getJson(_origin(issuerUri).replace(path: '/.well-known/oauth-authorization-server$issuerPath')) ??
        await _getJson(_origin(issuerUri).replace(path: '/.well-known/openid-configuration$issuerPath')) ??
        await _getJson(Uri.parse('${issuer.replaceAll(RegExp(r'/+$'), '')}/.well-known/openid-configuration'));
    String? text(Object? v) => v is String && v.isNotEmpty ? v : null;
    final base = _origin(issuerUri).toString();
    final scopesRaw = resourceMeta?['scopes_supported'];
    final scope = parsed['scope'];
    return OAuthServerInfo(
      issuer: issuer,
      authorizationEndpoint: text(meta?['authorization_endpoint']) ?? '$base/authorize',
      tokenEndpoint: text(meta?['token_endpoint']) ?? '$base/token',
      registrationEndpoint: text(meta?['registration_endpoint']) ?? (meta == null ? '$base/register' : null),
      scopes: scope != null && scope.isNotEmpty
          ? scope.split(' ')
          : scopesRaw is List
              ? [for (final s in scopesRaw) if (s is String) s]
              : const [],
      resource: text(resourceMeta?['resource']) ?? mcpUrl,
    );
  }

  /// Registers this app as a public client (no secret) and returns the id (and a secret, when the server gives
  /// one anyway).
  Future<(String id, String secret)> register(OAuthServerInfo info, String redirectUri) async {
    final endpoint = info.registrationEndpoint;
    if (endpoint == null) {
      throw OAuthException('このサーバーはアプリの自動登録に対応していません。トークンを手で作って「編集」から入れてください');
    }
    final response = await _client
        .post(
          Uri.parse(endpoint),
          headers: const {'Content-Type': 'application/json', 'Accept': 'application/json'},
          body: jsonEncode({
            'client_name': clientName,
            'redirect_uris': [redirectUri],
            'grant_types': ['authorization_code', 'refresh_token'],
            'response_types': ['code'],
            'token_endpoint_auth_method': 'none',
          }),
        )
        .timeout(timeout);
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw OAuthException('アプリの登録を断られました（HTTP ${response.statusCode}）。このサーバーは自動登録に対応していない可能性があります');
    }
    final j = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
    final id = j is Map && j['client_id'] is String ? j['client_id'] as String : '';
    if (id.isEmpty) throw OAuthException('アプリの登録の答えに client_id がありませんでした');
    return (id, j is Map && j['client_secret'] is String ? j['client_secret'] as String : '');
  }

  Uri authorizationUrl(OAuthServerInfo info, {required String clientId, required String redirectUri, required String state, required String verifier, String scope = ''}) {
    final base = Uri.parse(info.authorizationEndpoint);
    return base.replace(queryParameters: {
      ...base.queryParameters,
      'response_type': 'code',
      'client_id': clientId,
      'redirect_uri': redirectUri,
      'state': state,
      'code_challenge': challengeOf(verifier),
      'code_challenge_method': 'S256',
      'resource': info.resource,
      if (scope.isNotEmpty) 'scope': scope,
    });
  }

  Future<OAuthRecord> _token(String endpoint, Map<String, String> form, {required OAuthRecord? previous, required String clientId, required String clientSecret, required String resource}) async {
    final response = await _client
        .post(Uri.parse(endpoint), headers: const {'Content-Type': 'application/x-www-form-urlencoded', 'Accept': 'application/json'}, body: form)
        .timeout(timeout);
    final body = utf8.decode(response.bodyBytes, allowMalformed: true);
    Object? j;
    try {
      j = jsonDecode(body);
    } catch (_) {}
    if (response.statusCode != 200 || j is! Map || j['access_token'] is! String) {
      final detail = j is Map && j['error'] is String ? '${j['error']}${j['error_description'] is String ? ': ${j['error_description']}' : ''}' : 'HTTP ${response.statusCode}';
      throw OAuthException('トークンを受け取れませんでした（$detail）');
    }
    final expires = (j['expires_in'] as num?)?.toInt();
    return OAuthRecord(
      clientId: clientId,
      clientSecret: clientSecret,
      accessToken: j['access_token'] as String,
      // a refresh may not send a new refresh token: the old one stays
      refreshToken: j['refresh_token'] is String ? j['refresh_token'] as String : (previous?.refreshToken ?? ''),
      expiresAtMs: expires == null ? 0 : _now().millisecondsSinceEpoch + expires * 1000,
      tokenEndpoint: endpoint,
      resource: resource,
      scope: j['scope'] is String ? j['scope'] as String : (previous?.scope ?? ''),
    );
  }

  Future<OAuthRecord> exchange(OAuthServerInfo info, {required String clientId, required String clientSecret, required String code, required String verifier, required String redirectUri}) {
    return _token(
      info.tokenEndpoint,
      {
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': redirectUri,
        'client_id': clientId,
        'code_verifier': verifier,
        'resource': info.resource,
        if (clientSecret.isNotEmpty) 'client_secret': clientSecret,
      },
      previous: null,
      clientId: clientId,
      clientSecret: clientSecret,
      resource: info.resource,
    );
  }

  /// A new access token from the refresh token; throws [OAuthException] when the server refuses (then the user signs
  /// in again).
  Future<OAuthRecord> refresh(OAuthRecord record) {
    if (!record.canRefresh) throw OAuthException('更新用のトークンがありません。もう一度ログインしてください');
    return _token(
      record.tokenEndpoint,
      {
        'grant_type': 'refresh_token',
        'refresh_token': record.refreshToken,
        'client_id': record.clientId,
        if (record.resource.isNotEmpty) 'resource': record.resource,
        if (record.clientSecret.isNotEmpty) 'client_secret': record.clientSecret,
      },
      previous: record,
      clientId: record.clientId,
      clientSecret: record.clientSecret,
      resource: record.resource,
    );
  }

  /// The whole sign-in. [openBrowser] shows the address to the user (it returns false when it could not).
  Future<OAuthRecord> login({
    required String mcpUrl,
    required OAuthRedirect redirect,
    required Future<bool> Function(Uri url) openBrowser,
    Duration wait = const Duration(minutes: 5),
  }) async {
    try {
      final challenge = await probeChallenge(mcpUrl);
      final info = await discover(mcpUrl, challenge: challenge);
      final redirectUri = await redirect.start();
      final (clientId, clientSecret) = await register(info, redirectUri);
      final verifier = newVerifier();
      final state = newState();
      final url = authorizationUrl(info, clientId: clientId, redirectUri: redirectUri, state: state, verifier: verifier, scope: info.scopes.join(' '));
      if (!await openBrowser(url)) throw OAuthException('ブラウザを開けませんでした');
      final callback = await redirect.waitForCallback(wait);
      final error = callback.queryParameters['error'];
      if (error != null) {
        throw OAuthException('ログインが断られました（$error${callback.queryParameters['error_description'] == null ? '' : ': ${callback.queryParameters['error_description']}'}）');
      }
      if (callback.queryParameters['state'] != state) throw OAuthException('ログインの応答が、この操作のものではありませんでした（state が一致しません）');
      final code = callback.queryParameters['code'];
      if (code == null || code.isEmpty) throw OAuthException('ログインの応答に code がありませんでした');
      return await exchange(info, clientId: clientId, clientSecret: clientSecret, code: code, verifier: verifier, redirectUri: redirectUri);
    } on TimeoutException {
      throw OAuthException('サーバーの応答を待ちきれませんでした');
    } finally {
      await redirect.close();
    }
  }
}
