import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagurus_module/pagurus_module.dart';
import 'package:pagurus_push/pagurus.dart';
import 'package:pagurus_push/src/backend.dart';

const page = 'http://127.0.0.1:31234';

Subscription sub(int n) => Subscription(endpoint: 'https://push/$n', p256dh: 'p$n', auth: 'a$n', key: 'k');

class FakeBackend extends PushBackend {
  PushState now = const PushState(when: 'closed');
  final toldOf = <Subscription?>[];

  @override
  Future<PushState> start({required String channelName, required int? color}) async => now;
  @override
  Future<PushState> state() async => now;
  @override
  Future<PushState> subscribe(String key) async {
    if (key == 'no') {
      now = const PushState(when: 'closed', permission: 'denied');
      throw PushError('NotAllowedError', 'refused');
    }
    return now = PushState(when: 'closed', permission: 'granted', current: sub(1));
  }

  @override
  Future<PushState> unsubscribe() async => now = const PushState(when: 'closed', permission: 'granted');
  @override
  Future<void> told(Subscription? seen) async {
    toldOf.add(seen);
    now = PushState(when: 'closed', permission: 'granted', current: now.current);
  }
}

class Page {
  Page(this.socket) {
    socket.listen((m) => got.add(jsonDecode(m as String) as Map));
  }
  final WebSocket socket;
  final got = <Map>[];
  void send(Object m) => socket.add(jsonEncode(m));
  Future<Map> next(bool Function(Map) which) async {
    for (var i = 0; i < 100; i++) {
      final at = got.indexWhere(which);
      if (at >= 0) return got.removeAt(at);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    throw StateError('nothing like it in $got');
  }
}

void main() {
  late FakeBackend backend;
  late PushModule module;
  late String url;

  ModuleContext context(String platform) => ModuleContext(
        id: 'push',
        config: {},
        dataDir: '',
        cacheDir: '',
        token: 'secret',
        pageOrigin: page,
        platform: platform,
        log: (_) {},
        app: const AppInfo(website: 'https://game.example.com'),
      );

  setUp(() async {
    HttpOverrides.global = null;
    backend = FakeBackend();
    module = PushModule(backend: backend);
    url = (await module.start(context('android'))).endpoints['ws']!;
  });
  tearDown(() => module.stop());

  Future<Page> open() async => Page(await WebSocket.connect('$url?token=secret', headers: {'origin': page}));

  test('only the page', () async {
    await expectLater(WebSocket.connect(url, headers: {'origin': page}), throwsA(anything));
    await expectLater(WebSocket.connect('$url?token=secret', headers: {'origin': 'https://evil.example'}), throwsA(anything));
  });

  test('subscribes, refuses, unsubscribes', () async {
    final p = await open();
    expect((await p.next((m) => m.containsKey('state')))['state']['current'], isNull);
    p.send({'id': 1, 'do': 'subscribe', 'key': 'no'});
    expect(await p.next((m) => m['id'] == 1), {'id': 1, 'error': {'name': 'NotAllowedError', 'message': 'refused'}});
    // the page knew of the refusal before
    expect((await p.next((m) => m.containsKey('state')))['state']['permission'], 'denied');
    p.send({'id': 2, 'do': 'subscribe', 'key': 'k'});
    final state = (await p.next((m) => m.containsKey('state')))['state'] as Map;
    expect(state['current'], {'endpoint': 'https://push/1', 'keys': {'p256dh': 'p1', 'auth': 'a1'}, 'key': 'k'});
    expect(await p.next((m) => m['id'] == 2), {'id': 2});
    p.send({'id': 3, 'do': 'unsubscribe'});
    expect(await p.next((m) => m['id'] == 3), {'id': 3});
  });

  test('without the permission there is no subscription, and its change waits', () async {
    backend.now = PushState(when: 'closed', permission: 'denied', current: sub(2), old: sub(1));
    module = PushModule(backend: backend);
    url = (await module.start(context('android'))).endpoints['ws']!;
    final p = await open();
    final state = (await p.next((m) => m.containsKey('state')))['state'] as Map;
    expect([state['current'], state['old']], [null, null]);
    backend.now = PushState(when: 'closed', permission: 'granted', current: sub(2), old: sub(1));
    await module.resume();
    final later = (await p.next((m) => m.containsKey('state')))['state'] as Map;
    expect([later['current']['endpoint'], later['old']['endpoint']], ['https://push/2', 'https://push/1']);
    p.send({'told': 'https://push/2'});
    expect((await p.next((m) => m.containsKey('state')))['state']['old'], isNull);
    expect(backend.toldOf.single?.endpoint, 'https://push/2');
  });

  test('a tap waits for a page that listens, and for its answer', () async {
    backend.onTap!(const Tap(navigate: 'https://game.example.com/room/7', data: {'room': 7}, timestamp: 5));
    final p = await open();
    p.send({'listen': ['click']});
    p.send({'listen': ['click', 'push']}); // asked once all the same
    final click = await p.next((m) => m.containsKey('click'));
    expect(click['click'], {'url': '$page/room/7', 'data': {'room': 7}, 'timestamp': 5});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(p.got.where((m) => m.containsKey('click')), isEmpty);
    await p.socket.close(); // reloaded before it answered
    final again = await open();
    again.send({'listen': ['click']});
    final second = await again.next((m) => m.containsKey('click'));
    again.send({'n': second['n'], 'ok': true});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    again.send({'listen': ['click']});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(again.got.where((m) => m.containsKey('click')), isEmpty);
  });

  test('a message in front: the page takes it, or the system shows it', () async {
    Future<bool> message() => backend.onMessage!('text', {'title': 'T', 'navigate': 'https://evil.example/'}, 5);
    expect(await message(), isFalse); // no page
    final p = await open();
    p.send({'listen': ['push']});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final taken = message();
    final m = await p.next((m) => m.containsKey('push'));
    expect(m['push'], {'text': 'text', 'until': 5, 'notification': {'title': 'T'}});
    p.send({'n': m['n'], 'ok': true});
    expect(await taken, isTrue);
    expect(await message(), isFalse); // it did not answer in time
    final gone = message();
    await p.socket.close();
    expect(await gone.timeout(const Duration(seconds: 1)), isFalse);
  });

  test('the platforms without push say so', () async {
    for (final platform in ['linux', 'macos', 'ios', 'windows']) {
      final other = PushModule();
      url = (await other.start(context(platform))).endpoints['ws']!;
      final p = await open();
      final state = (await p.next((m) => m.containsKey('state')))['state'] as Map;
      expect(state['support'], {'when': 'none', 'reason': 'not-on-this-platform', 'message': 'pagurus has no push on $platform yet'});
      p.send({'id': 1, 'do': 'subscribe', 'key': 'k'});
      expect((await p.next((m) => m['id'] == 1))['error']['name'], 'NotSupportedError');
      await other.stop();
    }
  });
}
