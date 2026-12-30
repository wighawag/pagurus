import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagurus_runtime/src/page_server.dart';

void main() {
  late PageServer server;
  late Directory web;
  late HttpClient client;
  final opened = <Uri>[];
  var canOpen = true;
  const port = 18999;

  setUp(() async {
    opened.clear();
    canOpen = true;
    web = Directory.systemTemp.createTempSync('pagurus_test');
    server = PageServer(
      webDir: web.path,
      port: port,
      token: 'secret',
      fallback: null,
      manifest: () => {},
      clientJs: '',
      openUrl: (u) async {
        opened.add(u);
        return canOpen;
      },
      returnWait: const Duration(milliseconds: 300),
      returnWindow: const Duration(milliseconds: 500),
    );
    await server.start();
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.stop();
    web.deleteSync(recursive: true);
  });

  Future<(int, String)> send(String method, String path, {Object? body, String? origin, bool token = false}) async {
    final req = await client.open(method, '127.0.0.1', port, path);
    if (origin != null) req.headers.set('origin', origin);
    if (token) req.headers.set('authorization', 'Bearer secret');
    if (body != null) req.write(body is String ? body : jsonEncode(body));
    final res = await req.close();
    return (res.statusCode, await utf8.decodeStream(res));
  }

  const page = 'http://127.0.0.1:$port';
  Future<int> open(String url, {String? origin = page, bool token = true}) async =>
      (await send('POST', '/__pagurus/open', body: {'url': url}, origin: origin, token: token)).$1;
  Future<int> give(Object body, {String? origin = page}) async =>
      (await send('POST', '/__pagurus/return', body: body, origin: origin)).$1;
  // as the client does: each request acknowledges what the one before it got
  var last = 0;
  setUp(() => last = 0);
  Future<List<Object?>> take() async {
    final got = jsonDecode((await send('GET', '/__pagurus/return?after=$last', token: true)).$2) as List;
    if (got.isNotEmpty) last = (got.last as Map)['n'] as int;
    return [for (final m in got) (m as Map)['message']];
  }

  test('listens again when the system took the socket away, and only then', () async {
    final first = server.listener;
    await server.ensureListening();
    expect(server.listener, same(first));
    await first!.close(force: true);
    await expectLater(send('GET', '/__pagurus/client.js'), throwsA(isA<SocketException>()));
    await Future.wait([server.ensureListening(), server.ensureListening()]);
    expect((await send('GET', '/__pagurus/client.js')).$1, 200);
  });

  test('another program on the port is not taken for this one', () async {
    await server.listener!.close(force: true);
    // it answers everything, as a page server would
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    other.listen((req) => req.response
      ..write('theirs')
      ..close());
    await expectLater(server.ensureListening(), throwsA(isA<SocketException>()));
    await other.close(force: true);
    await server.ensureListening();
    expect((await send('GET', '/__pagurus/client.js')).$2, isNot(contains('theirs')));
  });

  test('serves nothing outside the web build', () async {
    final secret = File('${web.path}-secret.txt')..writeAsStringSync('private');
    addTearDown(secret.deleteSync);
    final name = secret.uri.pathSegments.last;
    // over a socket: a client normalizes the path before sending it
    for (final path in ['/../$name', '/..%2F$name', '/%2e%2e%2f$name', '/x%2F..%2F..%2F$name', '/..%5C$name', '/a%00b']) {
      final socket = await Socket.connect('127.0.0.1', port);
      socket.write('GET $path HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n');
      final answer = await utf8.decodeStream(socket);
      expect(answer, isNot(contains('private')), reason: path);
      expect(answer, matches(RegExp('^HTTP/1.1 40[04] ')), reason: path);
    }
  });

  test('open: only the page, only http(s)', () async {
    expect(await open('https://wallet.example/login/'), 204);
    expect(await open('https://wallet.example/', token: false), 401);
    expect(await open('https://wallet.example/', origin: 'https://evil.example'), 403);
    for (final bad in ['file:///etc/passwd', 'javascript:alert(1)', 'mailto:a@b.c', '/x', '']) {
      expect(await open(bad), 400, reason: bad);
    }
    expect(opened, [Uri.parse('https://wallet.example/login/')]);
    canOpen = false;
    expect(await open('https://wallet.example/'), 502);
  });

  test('return: refused before an open, from another origin, and after the window', () async {
    expect(await give({'a': 1}), 409);
    await open('https://wallet.example/');
    expect(await give({'a': 1}, origin: 'https://evil.example'), 403);
    expect(await give({'a': 1}, origin: null), 403);
    expect(await give('not json'), 400);
    expect(await give('"${'x' * 70000}"'), 400);
    expect(await give({'a': 1}), 204);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(await give({'a': 2}), 409);
    expect(await take(), [{'a': 1}]);
  });

  test('taking: needs the token, waits, and takes once', () async {
    expect((await send('GET', '/__pagurus/return')).$1, 401);
    expect(await take(), isEmpty);
    await open('https://wallet.example/');
    final waiting = take();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await give({'n': 1});
    expect(await waiting, [{'n': 1}]);
    expect(await take(), isEmpty);
  });

  test('a message outlives the page that waited for it', () async {
    await open('https://wallet.example/');
    final gone = await Socket.connect('127.0.0.1', port);
    gone.write('GET /__pagurus/return HTTP/1.1\r\nhost: 127.0.0.1\r\nauthorization: Bearer secret\r\n\r\n');
    await gone.flush();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    gone.destroy();
    final reloaded = take();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await give({'n': 1});
    expect(await reloaded, [{'n': 1}]);
    last = 0; // reloaded again, before it could acknowledge
    expect(await take(), [{'n': 1}]);
    expect(await take(), isEmpty);
  });

  test('an app link needs no open, and is taken like the rest', () async {
    server.addReturn({'type': 'app-link', 'url': 'https://game.example/back#x'});
    expect(await take(), [{'type': 'app-link', 'url': 'https://game.example/back#x'}]);
  });

  test('a service worker script is refused, and only to become one', () async {
    File('${web.path}/service-worker.js').writeAsStringSync('// worker');
    expect((await send('GET', '/service-worker.js')).$1, 200);
    final req = await client.open('GET', '127.0.0.1', port, '/service-worker.js');
    req.headers.set('service-worker', 'script');
    final res = await req.close();
    await res.drain<void>();
    expect(res.statusCode, 404);
  });

  test('what is kept is bounded', () async {
    await open('https://wallet.example/');
    for (var i = 0; i < 12; i++) {
      await give({'n': i});
    }
    expect((await take()).length, 8);
  });
}
