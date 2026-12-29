import 'dart:convert';

import 'package:flutter/services.dart';

import 'backend.dart';

/// Android's push: the other side is in android/ (Kotlin), since messages come
/// and are shown with no Flutter running.
class AndroidBackend extends PushBackend {
  static const _channel = MethodChannel('dev.pagurus/push');

  @override
  Future<PushState> start({required String channelName, required int? color}) async {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'changed':
          onState?.call(_state(call.arguments as Map));
        case 'tapped':
          await _takeTap();
        case 'push':
          final m = call.arguments as Map;
          return await onMessage?.call(m['text'] as String, jsonDecode(m['notification'] as String) as Map<String, Object?>, m['until'] as int) ?? false;
      }
      return null;
    });
    await _call('start', {'channelName': channelName, 'color': color});
    await _takeTap(); // the one that started the app
    return state(); // (it may have changed meanwhile)
  }

  @override
  Future<PushState> state() => _call('state');

  @override
  Future<PushState> subscribe(String key) async {
    try {
      return await _call('subscribe', {'key': key});
    } on PlatformException catch (e) {
      throw PushError(e.code, e.message ?? 'the subscription failed');
    }
  }

  @override
  Future<PushState> unsubscribe() => _call('unsubscribe');

  // as the Kotlin side keeps it, to hand it back: `told` compares the whole of it
  final _raw = <String, String>{};

  @override
  Future<void> told(Subscription? seen) => _channel.invokeMethod('told', {'seen': seen == null ? null : _raw[jsonEncode(seen)]});

  Future<PushState> _call(String method, [Map<String, Object?>? args]) async =>
      _state((await _channel.invokeMethod<Map>(method, args))!);

  Future<void> _takeTap() async {
    final tap = await _channel.invokeMethod<Map>('takeTap');
    if (tap == null) return;
    final data = tap['data'] as String?;
    onTap?.call(Tap(navigate: tap['navigate'] as String?, data: data == null ? null : (jsonDecode(data) as Map)['data'], timestamp: tap['timestamp'] as int?));
  }

  PushState _state(Map s) {
    final available = s['available'] == true;
    return PushState(
      when: available ? 'closed' : 'none',
      reason: available ? null : 'no-push-service',
      message: available ? null : 'this device has neither Google Play services nor a UnifiedPush app',
      permission: s['permission'] as String,
      current: _subscription(s['current'] as String?),
      old: _subscription(s['old'] as String?),
    );
  }

  Subscription? _subscription(String? json) {
    if (json == null) return null;
    final m = jsonDecode(json) as Map;
    final s = Subscription(
      endpoint: m['endpoint'] as String,
      p256dh: m['p256dh'] as String,
      auth: m['auth'] as String,
      key: m['vapid'] as String,
    );
    _raw[jsonEncode(s)] = json;
    return s;
  }
}
