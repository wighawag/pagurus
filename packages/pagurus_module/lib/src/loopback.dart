import 'dart:io';

/// The checks every module that serves the page must make (docs/adr/0004),
/// for modules written in Dart with `dart:io`'s [HttpServer]. A Rust module
/// makes the same checks itself (see modules/evm_chain/rust/src/server.rs).
///
/// - bind 127.0.0.1 only ([bindLoopback]);
/// - refuse a browser request whose `Origin` is not the page's (a web site
///   open in a desktop browser can reach loopback ports too, and a WebSocket
///   has no CORS);
/// - require the per-launch token: `authorization: Bearer <token>` or
///   `?token=<token>` (the only way a browser WebSocket can carry it);
/// - answer CORS for the page's origin, preflights included.
class LoopbackGuard {
  LoopbackGuard({required this.token, required this.pageOrigin});

  final String token;
  final String pageOrigin;

  /// Handles CORS and the checks. Returns true when the request may proceed;
  /// otherwise it has already been answered (204 for a preflight, 401, 403).
  Future<bool> admit(HttpRequest request) async {
    final origin = request.headers.value('origin');
    final res = request.response;
    if (origin != null && origin != pageOrigin) {
      res.statusCode = HttpStatus.forbidden;
      await res.close();
      return false;
    }
    if (origin != null) {
      res.headers
        ..set('access-control-allow-origin', origin)
        ..set('vary', 'origin');
    }
    if (request.method == 'OPTIONS') {
      res.headers
        ..set('access-control-allow-headers', 'content-type, authorization')
        ..set('access-control-allow-methods', 'GET, POST, OPTIONS')
        ..set('access-control-max-age', '600');
      res.statusCode = HttpStatus.noContent;
      await res.close();
      return false;
    }
    final auth = request.headers.value('authorization');
    final ok = auth == 'Bearer $token' || request.uri.queryParameters['token'] == token;
    if (!ok) {
      res.statusCode = HttpStatus.unauthorized;
      await res.close();
      return false;
    }
    return true;
  }
}

/// Binds an [HttpServer] on 127.0.0.1 (port 0: any free port; the page finds
/// it in the manifest).
Future<HttpServer> bindLoopback({int port = 0}) => HttpServer.bind(InternetAddress.loopbackIPv4, port);
