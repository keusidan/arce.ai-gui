import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';

import 'mcp_oauth.dart';

/// Takes the browser back through a temporary server on the loopback address (RFC 8252 §7.3): the desktop
/// systems, where an address with a port that the app opens for the minutes of the sign-in is the usual way.
class LoopbackRedirect implements OAuthRedirect {
  HttpServer? _server;
  final _done = Completer<Uri>();

  @override
  Future<String> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen((request) async {
      final uri = request.requestedUri;
      if (request.uri.path == '/callback' && !_done.isCompleted) {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.html
          ..write('<!doctype html><meta charset="utf-8"><title>ARCE.AI</title><p>ログインできました。このタブを閉じて、ARCE.AI に戻ってください。</p>');
        _done.complete(uri);
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
    return 'http://127.0.0.1:${server.port}/callback';
  }

  @override
  Future<Uri> waitForCallback(Duration timeout) => _done.future.timeout(timeout, onTimeout: () => throw OAuthException('ログインの応答が時間内に戻りませんでした'));

  @override
  Future<void> close() async => _server?.close(force: true);
}

/// Takes the browser back through the app's own address (`arceai://oauth/callback`): Android and iOS, where
/// the browser is another app and a loopback server may not be reachable from it.
class SchemeRedirect implements OAuthRedirect {
  SchemeRedirect({AppLinks? links}) : _links = links ?? AppLinks();

  static const scheme = 'arceai';
  static const address = 'arceai://oauth/callback';

  final AppLinks _links;
  StreamSubscription<Uri>? _sub;
  final _done = Completer<Uri>();

  @override
  Future<String> start() async {
    _sub = _links.uriLinkStream.listen((uri) {
      if (uri.scheme == scheme && uri.host == 'oauth' && !_done.isCompleted) _done.complete(uri);
    });
    return address;
  }

  @override
  Future<Uri> waitForCallback(Duration timeout) => _done.future.timeout(timeout, onTimeout: () => throw OAuthException('ログインの応答が時間内に戻りませんでした'));

  @override
  Future<void> close() async => _sub?.cancel();
}

/// The way back that fits this system.
OAuthRedirect platformRedirect() => (Platform.isAndroid || Platform.isIOS) ? SchemeRedirect() : LoopbackRedirect();
