import 'dart:async';
import 'dart:convert';

import 'package:arce_ai/mcp/mcp_client.dart';
import 'package:arce_ai/mcp/mcp_oauth.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Redirect implements OAuthRedirect {
  _Redirect(this.respond);
  final Uri Function(Uri authUrl) respond;
  Uri? authUrl;
  bool closed = false;

  @override
  Future<String> start() async => 'http://127.0.0.1:5555/callback';

  @override
  Future<Uri> waitForCallback(Duration timeout) async => respond(authUrl!);

  @override
  Future<void> close() async => closed = true;
}

http.Response _json(Object body, [int status = 200, Map<String, String> headers = const {}]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json', ...headers});

/// A server with discovery, registration and a token endpoint.
MockClient _server(List<String> log, {bool registration = true}) => MockClient((req) async {
      log.add('${req.method} ${req.url.path}');
      switch (req.url.path) {
        case '/mcp':
          return http.Response('', 401, headers: {'www-authenticate': 'Bearer resource_metadata="https://mcp.example/.well-known/oauth-protected-resource/mcp", scope="read write"'});
        case '/.well-known/oauth-protected-resource/mcp':
          return _json({'resource': 'https://mcp.example/mcp', 'authorization_servers': ['https://auth.example']});
        case '/.well-known/oauth-authorization-server':
          return _json({
            'issuer': 'https://auth.example',
            'authorization_endpoint': 'https://auth.example/authorize',
            'token_endpoint': 'https://auth.example/token',
            if (registration) 'registration_endpoint': 'https://auth.example/register',
          });
        case '/register':
          final body = jsonDecode(req.body) as Map;
          expect(body['redirect_uris'], ['http://127.0.0.1:5555/callback']);
          expect(body['token_endpoint_auth_method'], 'none');
          return _json({'client_id': 'client-1'}, 201);
        case '/token':
          final form = req.bodyFields;
          if (form['grant_type'] == 'authorization_code') {
            expect(form['code'], 'the-code');
            expect(form['client_id'], 'client-1');
            expect(form['resource'], 'https://mcp.example/mcp');
            // PKCE: the challenge sent earlier is the SHA-256 of this verifier
            expect(form['code_verifier']!.length, inInclusiveRange(43, 128));
            return _json({'access_token': 'at-1', 'refresh_token': 'rt-1', 'expires_in': 3600, 'token_type': 'Bearer'});
          }
          expect(form['grant_type'], 'refresh_token');
          expect(form['refresh_token'], 'rt-1');
          return _json({'access_token': 'at-2', 'expires_in': 3600});
      }
      return http.Response('not found', 404);
    });

void main() {
  test('PKCE: the challenge is the base64url SHA-256 of the verifier, without padding', () {
    // RFC 7636 appendix B
    expect(McpOAuth.challengeOf('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'), 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM');
    final verifier = McpOAuth().newVerifier();
    expect(verifier.length, 64);
    expect(RegExp(r'^[A-Za-z0-9\-._~]+$').hasMatch(verifier), isTrue);
    expect(McpOAuth.challengeOf(verifier), base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', ''));
  });

  test('parseChallenge reads resource_metadata and scope', () {
    final p = McpOAuth.parseChallenge('Bearer realm="x", resource_metadata="https://a/b", scope="read write"');
    expect(p['resource_metadata'], 'https://a/b');
    expect(p['scope'], 'read write');
    expect(McpOAuth.parseChallenge(null), isEmpty);
  });

  test('the whole sign-in: discovery, registration, the browser, the code, the tokens', () async {
    final log = <String>[];
    Uri? opened;
    final redirect = _Redirect((url) {
      return Uri.parse('http://127.0.0.1:5555/callback?code=the-code&state=${url.queryParameters['state']}');
    });
    final oauth = McpOAuth(client: _server(log), now: () => DateTime.fromMillisecondsSinceEpoch(1000000));
    final record = await oauth.login(
      mcpUrl: 'https://mcp.example/mcp',
      redirect: redirect..authUrl = null,
      openBrowser: (url) async {
        opened = url;
        redirect.authUrl = url;
        return true;
      },
    );
    expect(record.accessToken, 'at-1');
    expect(record.refreshToken, 'rt-1');
    expect(record.clientId, 'client-1');
    expect(record.expiresAtMs, 1000000 + 3600 * 1000);
    expect(record.tokenEndpoint, 'https://auth.example/token');
    expect(redirect.closed, isTrue);
    expect(opened!.queryParameters['code_challenge_method'], 'S256');
    expect(opened!.queryParameters['response_type'], 'code');
    expect(opened!.queryParameters['resource'], 'https://mcp.example/mcp');
    expect(opened!.queryParameters['scope'], 'read write');
    expect(opened!.queryParameters['redirect_uri'], 'http://127.0.0.1:5555/callback');
    expect(opened!.queryParameters['code_challenge'], isNotEmpty);
    expect(log, containsAllInOrder(['POST /mcp', 'POST /register', 'POST /token']));
  });

  test('a callback with another state is refused', () async {
    final redirect = _Redirect((url) => Uri.parse('http://127.0.0.1:5555/callback?code=the-code&state=evil'));
    final oauth = McpOAuth(client: _server([]));
    await expectLater(
      oauth.login(mcpUrl: 'https://mcp.example/mcp', redirect: redirect, openBrowser: (u) async {
        redirect.authUrl = u;
        return true;
      }),
      throwsA(isA<OAuthException>().having((e) => e.message, 'message', contains('state'))),
    );
    expect(redirect.closed, isTrue);
  });

  test('an error from the browser (the user said no) is shown', () async {
    final redirect = _Redirect((url) => Uri.parse('http://127.0.0.1:5555/callback?error=access_denied&state=${url.queryParameters['state']}'));
    final oauth = McpOAuth(client: _server([]));
    await expectLater(
      oauth.login(mcpUrl: 'https://mcp.example/mcp', redirect: redirect, openBrowser: (u) async {
        redirect.authUrl = u;
        return true;
      }),
      throwsA(isA<OAuthException>().having((e) => e.message, 'message', contains('access_denied'))),
    );
  });

  test('a server without registration says so', () async {
    final redirect = _Redirect((url) => Uri());
    final oauth = McpOAuth(client: _server([], registration: false));
    await expectLater(
      oauth.login(mcpUrl: 'https://mcp.example/mcp', redirect: redirect, openBrowser: (_) async => true),
      throwsA(isA<OAuthException>().having((e) => e.message, 'message', contains('自動登録'))),
    );
  });

  test('refresh keeps the old refresh token when the server sends no new one', () async {
    final oauth = McpOAuth(client: _server([]), now: () => DateTime.fromMillisecondsSinceEpoch(0));
    const record = OAuthRecord(clientId: 'client-1', accessToken: 'at-1', refreshToken: 'rt-1', tokenEndpoint: 'https://auth.example/token', resource: 'https://mcp.example/mcp');
    final fresh = await oauth.refresh(record);
    expect(fresh.accessToken, 'at-2');
    expect(fresh.refreshToken, 'rt-1');
    expect(fresh.clientId, 'client-1');
  });

  test('the record survives the secure storage', () {
    const record = OAuthRecord(clientId: 'c', accessToken: 'a', refreshToken: 'r', expiresAtMs: 5, tokenEndpoint: 't', resource: 'x', scope: 's');
    final back = OAuthRecord.decode(record.encode())!;
    expect(back.accessToken, 'a');
    expect(back.refreshToken, 'r');
    expect(back.expiresAtMs, 5);
    expect(OAuthRecord.decode('not json'), isNull);
    expect(OAuthRecord.decode(null), isNull);
  });

  test('McpClient: a 401 renews the token once and sends the request again', () async {
    final seen = <String?>[];
    final client = MockClient((req) async {
      seen.add(req.headers['Authorization']);
      if (req.headers['Authorization'] != 'Bearer fresh') return http.Response('', 401);
      final body = jsonDecode(req.body) as Map;
      if (body['id'] == null) return http.Response('', 202);
      return http.Response(jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'result': {'tools': []}}), 200, headers: {'content-type': 'application/json'});
    });
    var renewals = 0;
    final mcp = McpClient(
      url: 'https://mcp.example/mcp',
      token: 'old',
      client: client,
      onUnauthorized: () async {
        renewals++;
        return 'fresh';
      },
    );
    expect(await mcp.listTools(), isEmpty);
    expect(renewals, 1);
    expect(seen.first, 'Bearer old');
    expect(seen.skip(1).every((h) => h == 'Bearer fresh'), isTrue);
  });

  test('McpClient: a 401 with nothing to renew says to sign in', () async {
    final mcp = McpClient(url: 'https://mcp.example/mcp', client: MockClient((_) async => http.Response('', 401)));
    await expectLater(mcp.listTools(), throwsA(isA<McpException>().having((e) => e.message, 'message', contains('ログイン'))));
  });
}
