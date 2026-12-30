/// The contract between a pagurus shell and its modules (docs/adr/0002).
///
/// A module is a Dart package that depends on this one and exports, from
/// `lib/pagurus.dart`, a top-level `PagurusModule createPagurusModule()`. It
/// also carries a `pagurus_module.json` at its root (id, supported platforms,
/// description) that the CLI reads before generating the app.
///
/// The shell starts every declared module before the page loads, hands each
/// one a [ModuleContext], and publishes what [PagurusModule.start] returns in
/// the page's manifest (`/__pagurus/manifest.json`). The page then talks to the
/// module directly, on the module's own loopback port (docs/adr/0003), with the
/// per-launch token (docs/adr/0004).
library;

import 'dart:io';

export 'src/loopback.dart';

/// The app a module runs in.
class AppInfo {
  const AppInfo({this.name = 'pagurus', this.color, this.website});

  final String name;

  /// Its colour, as 0xAARRGGBB.
  final int? color;

  /// The origin of its website (`https://...`), when it has a public one: the
  /// address its servers know it by, where the page's own is [ModuleContext.pageOrigin].
  final String? website;
}

/// What the shell hands a module when it starts it.
class ModuleContext {
  ModuleContext({
    required this.id,
    required this.config,
    required this.dataDir,
    required this.cacheDir,
    required this.token,
    required this.pageOrigin,
    required this.platform,
    required this.log,
    this.app = const AppInfo(),
  });

  /// The module's key in the app's `pagurus.json` (`modules.<id>`): the name
  /// the page finds it under. Two instances of one package get two ids.
  final String id;

  /// `modules.<id>.config` from `pagurus.json`, verbatim. The module validates it.
  final Map<String, Object?> config;

  /// A persistent directory of this module instance's own (created).
  final String dataDir;

  /// A cache directory of its own (created; the OS may clear it).
  final String cacheDir;

  /// The per-launch secret the page carries. A module serving the page must
  /// refuse a request without it (see [LoopbackGuard]).
  final String token;

  /// The page's origin, `http://127.0.0.1:<port>`: the only browser origin a
  /// module should answer.
  final String pageOrigin;

  /// `linux`, `android`, `macos`, `windows` or `ios`.
  final String platform;

  /// Log a line (to the app's stdout / logcat, prefixed with the module id).
  final void Function(String message) log;

  final AppInfo app;
}

/// Where the page reaches a started module, and anything else it should know.
class ModuleEndpoints {
  const ModuleEndpoints({this.endpoints = const {}, this.info = const {}});

  /// Named URLs, e.g. `{'ws': 'ws://127.0.0.1:41234/ws', 'rpc': 'http://127.0.0.1:41234/rpc'}`.
  final Map<String, String> endpoints;

  /// Free-form JSON the page may read (versions, capabilities).
  final Map<String, Object?> info;

  Map<String, Object?> toJson() => {'endpoints': endpoints, 'info': info};
}

/// A module. One instance per `modules.<id>` entry.
abstract class PagurusModule {
  /// Start serving. Called once, before the page loads; the page waits for
  /// every module (a module that throws is reported in the manifest as
  /// failed, the others still start).
  Future<ModuleEndpoints> start(ModuleContext context);

  /// Stop serving and release everything (the app is closing).
  Future<void> stop();

  /// The app went to the background (mobile). Default: keep running.
  Future<void> pause() async {}

  /// The app came back. On iOS the listening socket may be gone by then: a
  /// module that serves checks its port here, and binds the same one again.
  Future<void> resume() async {}
}

/// Creates a directory if it does not exist, returns its path.
String ensureDir(String path) {
  Directory(path).createSync(recursive: true);
  return path;
}
