import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Serves the web app on the page's origin, `http://127.0.0.1:<port>`, plus the
/// shell's reserved path `/__pagurus/` (docs/adr/0003):
///
/// - `/__pagurus/manifest.json`: the app and every module's endpoints. Needs
///   the per-launch token (`authorization: Bearer` or `?token=`), so another
///   app on the device cannot read where the modules are or the token itself
///   (it never does: the token only reaches the page in its start URL).
/// - `/__pagurus/client.js`: the JS client (the same file as the npm package
///   `@pagurus/client`), for pages without a bundler.
/// - `POST /__pagurus/open` `{url}`: opens an http(s) URL in the user's
///   browser. Needs the token.
/// - `POST /__pagurus/return`: a page of this origin open in the user's
///   BROWSER hands something back to the app (a sign-in's answer). It cannot
///   have the token, so what it posts is untrusted: it is taken only from this
///   origin, for a while after an `open`, bounded, and never interpreted.
/// - `GET /__pagurus/return?after=<n>`: the app's page reads what was handed
///   back, as a JSON array of `{n, message}`; waits up to [returnWait] for the
///   first. `after` acknowledges: messages up to it are dropped, the others are
///   kept, since the page that asked may be gone (reloaded) before the answer
///   reaches it. Needs the token.
///
/// Everything else is a file of the web build; a path with no file extension
/// that is not a file answers [fallback] (an SPA shell), if set.
class PageServer {
  PageServer({
    required this.webDir,
    required this.port,
    required this.token,
    required this.fallback,
    required this.manifest,
    required this.clientJs,
    required this.openUrl,
    this.returnWait = const Duration(seconds: 25),
    this.returnWindow = const Duration(minutes: 15),
  });

  final String webDir;
  final int port;
  final String token;
  final String? fallback;
  final Map<String, Object?> Function() manifest;
  final String clientJs;

  /// Opens a URL in the user's browser; false when nothing could.
  final Future<bool> Function(Uri url) openUrl;
  final Duration returnWait;
  final Duration returnWindow;

  static const _maxReturnBytes = 64 * 1024;
  static const _maxReturns = 8;
  // the JSON text as it came: untrusted, so not walked again to encode it
  final List<(int, String)> _returns = [];
  int _lastReturn = 0;
  DateTime? _returnsUntil;
  Completer<void>? _returned;

  HttpServer? _server;
  static final _random = Random.secure();

  /// The listening socket, for a test to take away.
  @visibleForTesting
  HttpServer? get listener => _server;

  String get origin => 'http://127.0.0.1:$port';

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server.autoCompress = false;
    _server = server;
    server.listen((req) async {
      try {
        await _handle(req);
      } catch (e) {
        try {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        } catch (_) {}
      }
    });
  }

  Future<void> stop() async => _server?.close(force: true);

  Future<void>? _checking;

  /// Listens again if the system took the socket away: iOS may, from an app it
  /// has suspended, and the app then finds its page's origin refusing every
  /// connection. Same port, so the page carries on.
  ///
  /// Throws a [SocketException] when the port is not to be had, since another
  /// program has it by now. The page must then not stay: what it asks its origin
  /// for, another page included, would come from that program, and run where the
  /// app keeps its data.
  Future<void> ensureListening() => _checking ??= _ensureListening().whenComplete(() => _checking = null);

  Future<void> _ensureListening() async {
    if (_server == null) return;
    switch (await _whoAnswers()) {
      case _Answer.us:
        return;
      case _Answer.another:
        throw SocketException('another program answers on 127.0.0.1:$port');
      case _Answer.nobody:
    }
    try {
      await _server?.close(force: true);
    } catch (_) {}
    for (var i = 0; ; i++) {
      try {
        return await start();
      } on SocketException {
        if (i == 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  // what only this server can have seen
  String? _asked;
  bool _heard = false;

  Future<_Answer> _whoAnswers() async {
    final asked = _asked = List.generate(16, (_) => _random.nextInt(256).toRadixString(16)).join('-');
    _heard = false;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 1)
      // (one from the environment would answer for itself)
      ..findProxy = (_) => 'DIRECT';
    try {
      final req = await client.head('127.0.0.1', port, '/__pagurus/client.js');
      req.headers.set('x-pagurus-asked', asked);
      final res = await req.close().timeout(const Duration(seconds: 1));
      return res.statusCode == HttpStatus.ok && _heard ? _Answer.us : _Answer.another;
    } catch (_) {
      return _Answer.nobody;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    res.headers.set('cache-control', 'no-store');
    if (_asked != null && req.headers.value('x-pagurus-asked') == _asked) _heard = true;
    final path = req.uri.path;
    if (path == '/__pagurus/open') return _open(req);
    if (path == '/__pagurus/return') return _return(req);
    if (req.method != 'GET' && req.method != 'HEAD') {
      res.statusCode = HttpStatus.methodNotAllowed;
      return res.close();
    }
    if (path.startsWith('/__pagurus/')) return _shell(req, path.substring('/__pagurus/'.length));

    // decoded: one segment can hold a whole path (`..%2F..%2Fsecret`)
    final segments = req.uri.pathSegments;
    if (segments.any((s) => s == '..' || s.contains(RegExp(r'[/\\\x00]')))) {
      res.statusCode = HttpStatus.badRequest;
      return res.close();
    }
    // No service worker in the app: the files are here already, and the app is
    // updated by its next version. A page that asks for one carries on without.
    if (req.headers.value('service-worker') == 'script') {
      res.statusCode = HttpStatus.notFound;
      return res.close();
    }
    var file = File('$webDir/${segments.join('/')}');
    if (path.endsWith('/') || segments.isEmpty || Directory(file.path).existsSync()) {
      file = File('${file.path}/index.html'.replaceAll('//', '/'));
    }
    final fb = fallback;
    if (!file.existsSync() && fb != null && !(segments.isNotEmpty && segments.last.contains('.'))) {
      file = File('$webDir/$fb');
    }
    if (!file.existsSync()) {
      res.statusCode = HttpStatus.notFound;
      return res.close();
    }
    final bytes = await file.readAsBytes();
    res.headers.contentType = ContentType.parse(contentType(file.path));
    res.contentLength = bytes.length;
    if (req.method == 'GET') res.add(bytes);
    return res.close();
  }

  bool _hasToken(HttpRequest req) =>
      req.headers.value('authorization') == 'Bearer $token' || req.uri.queryParameters['token'] == token;

  Future<void> _answer(HttpRequest req, int status, [String? json]) {
    final res = req.response..statusCode = status;
    if (json != null) {
      final body = utf8.encode(json);
      res.headers.contentType = ContentType.json;
      res.contentLength = body.length;
      res.add(body);
    }
    return res.close();
  }

  /// The body and its text, or null when it is too large or not JSON.
  Future<(Object?, String)?> _body(HttpRequest req) async {
    if (req.contentLength > _maxReturnBytes) return null;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in req) {
      bytes.add(chunk);
      if (bytes.length > _maxReturnBytes) return null;
    }
    try {
      final text = utf8.decode(bytes.takeBytes());
      return (jsonDecode(text), text);
    } on FormatException {
      return null;
    }
  }

  Future<void> _open(HttpRequest req) async {
    if (req.method != 'POST') return _answer(req, HttpStatus.methodNotAllowed);
    final from = req.headers.value('origin');
    if (from != null && from != origin) return _answer(req, HttpStatus.forbidden);
    if (!_hasToken(req)) return _answer(req, HttpStatus.unauthorized);
    final body = (await _body(req))?.$1;
    final url = body is Map && body['url'] is String ? Uri.tryParse(body['url'] as String) : null;
    // http(s) only: another scheme starts another program
    if (url == null || !(url.isScheme('http') || url.isScheme('https')) || url.host.isEmpty) {
      return _answer(req, HttpStatus.badRequest);
    }
    _returnsUntil = DateTime.now().add(returnWindow);
    var opened = false;
    try {
      opened = await openUrl(url);
    } catch (_) {}
    return _answer(req, opened ? HttpStatus.noContent : HttpStatus.badGateway);
  }

  /// Keep [message] for the page to take. Untrusted, whoever it came from.
  void addReturn(Object message) => _addReturn(jsonEncode(message));

  void _addReturn(String json) {
    _returns.add((++_lastReturn, json));
    if (_returns.length > _maxReturns) _returns.removeAt(0);
    _returned?.complete();
    _returned = null;
  }

  Future<void> _return(HttpRequest req) async {
    final from = req.headers.value('origin');
    if (req.method == 'POST') {
      // A browser always sends Origin on a POST, so no other site can post here
      // itself. It can still open a page of this origin that does (the bridge
      // page posts what its URL holds), so this vouches for nothing.
      if (from != origin) return _answer(req, HttpStatus.forbidden);
      final until = _returnsUntil;
      if (until == null || DateTime.now().isAfter(until)) return _answer(req, HttpStatus.conflict);
      final body = await _body(req);
      if (body == null) return _answer(req, HttpStatus.badRequest);
      _addReturn(body.$2);
      return _answer(req, HttpStatus.noContent);
    }
    if (req.method != 'GET') return _answer(req, HttpStatus.methodNotAllowed);
    if (from != null && from != origin) return _answer(req, HttpStatus.forbidden);
    if (!_hasToken(req)) return _answer(req, HttpStatus.unauthorized);
    final after = int.tryParse(req.uri.queryParameters['after'] ?? '') ?? 0;
    _returns.removeWhere((r) => r.$1 <= after);
    if (_returns.isEmpty) {
      final waiting = _returned ??= Completer<void>();
      await waiting.future.timeout(returnWait, onTimeout: () {});
    }
    return _answer(req, HttpStatus.ok, '[${_returns.map((r) => '{"n":${r.$1},"message":${r.$2}}').join(',')}]');
  }

  Future<void> _shell(HttpRequest req, String what) async {
    final res = req.response;
    switch (what) {
      case 'client.js':
        final body = utf8.encode(clientJs);
        res.headers.contentType = ContentType.parse('text/javascript; charset=utf-8');
        res.contentLength = body.length;
        res.add(body);
      case 'manifest.json':
        if (!_hasToken(req)) {
          res.statusCode = HttpStatus.unauthorized;
          break;
        }
        final body = utf8.encode(jsonEncode(manifest()));
        res.headers.contentType = ContentType.json;
        res.contentLength = body.length;
        res.add(body);
      default:
        res.statusCode = HttpStatus.notFound;
    }
    return res.close();
  }
}

enum _Answer { us, another, nobody }

String contentType(String path) {
  final ext = path.contains('.') ? path.substring(path.lastIndexOf('.') + 1).toLowerCase() : '';
  return switch (ext) {
    'html' || 'htm' => 'text/html; charset=utf-8',
    'js' || 'mjs' => 'text/javascript; charset=utf-8',
    'css' => 'text/css; charset=utf-8',
    'json' || 'map' => 'application/json',
    'webmanifest' => 'application/manifest+json',
    'wasm' => 'application/wasm',
    'svg' => 'image/svg+xml',
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'avif' => 'image/avif',
    'ico' => 'image/x-icon',
    'woff' => 'font/woff',
    'woff2' => 'font/woff2',
    'ttf' => 'font/ttf',
    'otf' => 'font/otf',
    'txt' => 'text/plain; charset=utf-8',
    'xml' => 'application/xml',
    'mp3' => 'audio/mpeg',
    'ogg' => 'audio/ogg',
    'wav' => 'audio/wav',
    'mp4' => 'video/mp4',
    'webm' => 'video/webm',
    _ => 'application/octet-stream',
  };
}
