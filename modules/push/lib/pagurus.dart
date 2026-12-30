/// The push module: notifications for the page, also with the app closed, as
/// standard Web Push subscriptions that the page registers with its own server.
///
/// The page uses it through `pushRegistration()` of `@pagurus/client`
/// (docs/push-interface.md), over one WebSocket (`endpoints.ws`):
///
/// - page to module: `{id, do: 'subscribe', key}`, `{id, do: 'unsubscribe'}`,
///   `{listen: ['click', 'push']}` (the whole list, each time it changes),
///   `{n, ok}` (the click or message `n` was taken, or not), and
///   `{told: <endpoint or null>}` (`state.old` was dealt with);
/// - module to page: `{state}` at the start and at each change, `{id, error?}`,
///   `{n, click: {url?, data?, timestamp?}}`, `{n, push: {text, notification, until}}`.
///
/// Config (`modules.<id>.config` in pagurus.json): `channelName`, what the
/// notifications are called in the phone's settings.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pagurus_module/pagurus_module.dart';

import 'src/address.dart';
import 'src/android.dart';
import 'src/backend.dart';

PagurusModule createPagurusModule() => PushModule();

class PushModule extends PagurusModule {
  /// [backend]: the platform's push, a parameter for the tests.
  PushModule({PushBackend? backend}) : _backend = backend;

  PushBackend? _backend;
  HttpServer? _server;
  late ModuleContext _context;
  late PushState _state;
  final _pages = <_Page>[];
  Tap? _tap; // until a page takes it
  _Page? _tapAt; // the page that was asked to
  int _n = 0;

  /// How long the page in front has to answer. It leaves a message alone after
  /// a second (`until`), so an answer that is late is not a message shown twice.
  static const _answerTime = Duration(milliseconds: 1500);

  @override
  Future<ModuleEndpoints> start(ModuleContext context) async {
    _context = context;
    final backend = _backend ??= context.platform == 'android' ? AndroidBackend() : NoBackend(context.platform);
    backend
      ..onState = _changed
      ..onTap = (tap) {
        _tap = tap;
        _tapAt = null;
        _offerTap();
      }
      ..onMessage = _offerMessage;
    _state = await backend.start(
      channelName: context.config['channelName'] as String? ?? 'Notifications',
      color: context.app.color,
    );
    final guard = LoopbackGuard(token: context.token, pageOrigin: context.pageOrigin);
    final server = _server = await bindLoopback();
    server.listen((req) async {
      try {
        if (!await guard.admit(req)) return;
        if (!WebSocketTransformer.isUpgradeRequest(req)) {
          req.response.statusCode = HttpStatus.upgradeRequired;
          await req.response.close();
          return;
        }
        _serve(_Page(await WebSocketTransformer.upgrade(req)));
      } catch (e) {
        context.log('a request failed: $e');
      }
    });
    return ModuleEndpoints(endpoints: {'ws': 'ws://127.0.0.1:${server.port}/'});
  }

  void _serve(_Page page) {
    _pages.add(page);
    page.send({'state': _stateJson()});
    page.socket.listen(
      (message) => unawaited(_handle(page, message).catchError((Object e) => _context.log('a message of the page failed: $e'))),
      onDone: () => _gone(page),
      onError: (_) => _gone(page),
    );
  }

  void _gone(_Page page) {
    _pages.remove(page);
    for (final waiting in page.waiting.values) {
      waiting.complete(false);
    }
    page.waiting.clear();
  }

  Future<void> _handle(_Page page, Object? message) async {
    final m = message is String ? jsonDecode(message) : null;
    if (m is! Map) return;
    if (m['listen'] is List) {
      page.listens = (m['listen'] as List).whereType<String>().toSet();
      _offerTap();
    } else if (m['n'] is int) {
      page.waiting.remove(m['n'])?.complete(m['ok'] == true);
    } else if (m.containsKey('told')) {
      // what the page saw may not be the current one any more
      final seen = m['told'] == null ? null : page.seen[m['told']];
      if (m['told'] != null && seen == null) return;
      await _backend!.told(seen);
      _changed(await _backend!.state());
    } else if (m['id'] != null) {
      Object? error;
      try {
        switch (m['do']) {
          case 'subscribe':
            _changed(await _backend!.subscribe(m['key'] as String));
          case 'unsubscribe':
            _changed(await _backend!.unsubscribe());
          default:
            throw PushError('NotSupportedError', 'no "${m['do']}"');
        }
      } on PushError catch (e) {
        error = {'name': e.name, 'message': e.message};
        // a refusal changes the permission, and the page looks at it at once
        _changed(await _backend!.state());
      } catch (e) {
        error = {'name': 'AbortError', 'message': '$e'};
      }
      page.send({'id': m['id'], 'error': ?error});
    }
  }

  void _changed(PushState state) {
    _state = state;
    for (final page in _pages) {
      page.send({'state': _stateJson(page)});
    }
  }

  Map<String, Object?> _stateJson([_Page? page]) {
    final current = _state.current;
    for (final p in page == null ? _pages : [page]) {
      if (current != null) p.seen[current.endpoint] = current;
    }
    final allowed = _state.permission == 'granted';
    return {
      'support': {'when': _state.when, 'reason': ?_state.reason, 'message': ?_state.message},
      'permission': _state.permission,
      // a browser has none without the permission
      'current': allowed ? current : null,
      // (one that the page cannot use yet is told of once it can)
      'old': allowed || current == null ? _state.old : null,
      'now': current?.endpoint,
    };
  }

  /// The page that was opened last: the one before it may be on its way out.
  _Page? _listening(String what) {
    for (final p in _pages.reversed) {
      if (p.listens.contains(what)) return p;
    }
    return null;
  }

  Future<bool> _ask(_Page page, Map<String, Object?> what, {Duration? within}) {
    final n = ++_n;
    final answer = page.waiting[n] = Completer<bool>();
    page.send({'n': n, ...what});
    // (without a limit: until it answers or goes)
    if (within == null) return answer.future;
    return answer.future.timeout(within, onTimeout: () {
      page.waiting.remove(n);
      return false;
    });
  }

  String? _address(Object? to) =>
      appAddress(to is String ? to : null, website: _context.app.website, pageOrigin: _context.pageOrigin);

  void _offerTap() {
    final tap = _tap;
    final page = _listening('click');
    if (tap == null || page == null || page == _tapAt) return;
    _tapAt = page;
    unawaited(_ask(page, {
      'click': {'url': ?_address(tap.navigate), 'data': ?tap.data, 'timestamp': ?tap.timestamp},
    }).then((taken) {
      // kept for the page that comes after a reload
      if (!identical(_tap, tap)) return;
      if (taken) _tap = null;
      if (_tapAt == page) _tapAt = null;
    }));
  }

  Future<bool> _offerMessage(String text, Map<String, Object?> notification, int until) async {
    final page = _listening('push');
    if (page == null) return false;
    final url = _address(notification.remove('navigate'));
    return _ask(page, {
      'push': {
        'text': text,
        'until': until,
        'notification': {...notification, 'url': ?url},
      },
    }, within: _answerTime);
  }

  @override
  Future<void> resume() async {
    // the user may come back from the phone's settings
    if (_server != null) _changed(await _backend!.state());
  }

  @override
  Future<void> stop() async {
    for (final p in [..._pages]) {
      unawaited(p.socket.close());
    }
    await _server?.close(force: true);
    _server = null;
  }
}

class _Page {
  _Page(this.socket);
  final WebSocket socket;
  Set<String> listens = {};
  final waiting = <int, Completer<bool>>{};

  /// The subscriptions this page was told of, by endpoint.
  final seen = <String, Subscription>{};

  void send(Map<String, Object?> m) => socket.add(jsonEncode(m));
}
