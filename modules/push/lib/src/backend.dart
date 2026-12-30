import 'dart:async';

/// Why a subscription failed, under the name a browser gives it
/// (`NotAllowedError`, `InvalidStateError`, `NotSupportedError`, `AbortError`,
/// `InvalidAccessError`).
class PushError implements Exception {
  PushError(this.name, this.message);
  final String name;
  final String message;
  @override
  String toString() => '$name: $message';
}

/// A Web Push subscription: a standard address, and the keys to encrypt for it.
class Subscription {
  const Subscription({required this.endpoint, required this.p256dh, required this.auth, required this.key});
  final String endpoint;
  final String p256dh;
  final String auth;

  /// The server's public key it was made for (the page's `applicationServerKey`), base64url.
  final String key;

  Map<String, Object?> toJson() => {
        'endpoint': endpoint,
        'keys': {'p256dh': p256dh, 'auth': auth},
        'key': key,
      };
}

class PushState {
  const PushState({required this.when, this.reason, this.message, this.permission = 'default', this.current, this.old});

  /// `closed`, `running` or `none`: when messages arrive.
  final String when;

  /// Why not better than that.
  final String? reason;
  final String? message;

  /// `granted`, `denied` or `default` (it can be asked).
  final String permission;

  /// The subscription, whatever the permission.
  final Subscription? current;

  /// The one the page last knew, when the system has changed it since.
  final Subscription? old;
}

/// A tapped notification, as it came: untrusted.
class Tap {
  const Tap({this.navigate, this.data, this.timestamp});
  final String? navigate;
  final Object? data;

  /// The notification's: when it came, unless the message gives another (ms since the epoch).
  final int? timestamp;
}

/// A platform's push, behind what the page sees. One for each platform that
/// has it: Android's so far.
abstract class PushBackend {
  /// Called once, before the page is served.
  Future<PushState> start({required String channelName, required int? color});

  /// Asks the system again (the app came back to the front).
  Future<PushState> state();

  /// Asks for the permission if needed. Throws a [PushError].
  Future<PushState> subscribe(String key);
  Future<PushState> unsubscribe();

  /// The page has dealt with [PushState.old], when [seen] was the current one.
  Future<void> told(Subscription? seen);

  /// Set by the module: the state changed by itself.
  void Function(PushState state)? onState;

  /// Set by the module: a notification was tapped.
  void Function(Tap tap)? onTap;

  /// Set by the module: a message came with the app in front. True when the
  /// page has taken it, else the system shows it. [notification] is what it
  /// would show: `title`, `body`, `tag`, `silent`, `navigate`, `data`. [until]
  /// (ms since the epoch): from then on the page must leave it to the system.
  Future<bool> Function(String text, Map<String, Object?> notification, int until)? onMessage;
}

/// Where pagurus has no push yet.
class NoBackend extends PushBackend {
  NoBackend(this.platform);
  final String platform;

  @override
  Future<PushState> start({required String channelName, required int? color}) => state();
  @override
  Future<PushState> state() async =>
      PushState(when: 'none', reason: 'not-on-this-platform', message: 'pagurus has no push on $platform yet');
  @override
  Future<PushState> subscribe(String key) async => throw PushError('NotSupportedError', 'pagurus has no push on $platform yet');
  @override
  Future<PushState> unsubscribe() => state();
  @override
  Future<void> told(Subscription? seen) async {}
}
