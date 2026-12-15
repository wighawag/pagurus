import 'dart:convert';
import 'dart:io';

/// Serves the web app on the page's origin, `http://127.0.0.1:<port>`, plus the
/// shell's reserved path `/__pagurus/` (docs/adr/0003):
///
/// - `/__pagurus/manifest.json`: the app and every module's endpoints. Needs
///   the per-launch token (`authorization: Bearer` or `?token=`), so another
///   app on the device cannot read where the modules are or the token itself
///   (it never does: the token only reaches the page in its start URL).
/// - `/__pagurus/client.js`: the JS client (the same file as the npm package
///   `@pagurus/client`), for pages without a bundler.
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
  });

  final String webDir;
  final int port;
  final String token;
  final String? fallback;
  final Map<String, Object?> Function() manifest;
  final String clientJs;
  HttpServer? _server;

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

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    res.headers.set('cache-control', 'no-store');
    final path = req.uri.path;
    if (req.method != 'GET' && req.method != 'HEAD') {
      res.statusCode = HttpStatus.methodNotAllowed;
      return res.close();
    }
    if (path.startsWith('/__pagurus/')) return _shell(req, path.substring('/__pagurus/'.length));

    final segments = req.uri.pathSegments;
    if (segments.any((s) => s == '..' || s.contains('\\'))) {
      res.statusCode = HttpStatus.badRequest;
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

  Future<void> _shell(HttpRequest req, String what) async {
    final res = req.response;
    switch (what) {
      case 'client.js':
        final body = utf8.encode(clientJs);
        res.headers.contentType = ContentType.parse('text/javascript; charset=utf-8');
        res.contentLength = body.length;
        res.add(body);
      case 'manifest.json':
        final auth = req.headers.value('authorization');
        if (auth != 'Bearer $token' && req.uri.queryParameters['token'] != token) {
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
