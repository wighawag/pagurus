/// The pagurus shell at run time. A generated app's `main.dart` is only:
///
/// ```dart
/// void main() => runPagurus([ModuleEntry('chain', m0.createPagurusModule)]);
/// ```
///
/// Everything else comes from `assets/pagurus/app.json` (written by the CLI
/// from `pagurus.json`), the web build (`assets/pagurus/web.zip`) and the JS
/// client (`assets/pagurus/client.js`).
///
/// Boot: unpack the web build once per version, bind the page's origin on
/// its fixed port, start every module (in parallel; one failing does not stop
/// the others: the manifest says so), then load the page with
/// `?pagurus=<platform>&pagurus_token=<token>`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show AppExitResponse;

import 'package:app_links/app_links.dart';
import 'package:archive/archive.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:pagurus_module/pagurus_module.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_all/webview_all.dart';
import 'package:webview_all_android/webview_all_android.dart' show AndroidWebViewController;

import 'src/page_server.dart';

export 'package:pagurus_module/pagurus_module.dart';

const pagurusVersion = '0.1.0';

/// A module compiled into the app: its id (the key under `modules` in
/// pagurus.json) and its package's factory.
class ModuleEntry {
  const ModuleEntry(this.id, this.create);
  final String id;
  final PagurusModule Function() create;
}

void runPagurus(List<ModuleEntry> modules) {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(PagurusApp(modules: modules));
}

void _log(String m) => debugPrint('[pagurus] $m');

class _Running {
  _Running(this.entry, this.package, this.config);
  final ModuleEntry entry;
  final String package;
  final Map<String, Object?> config;
  PagurusModule? module;
  String status = 'starting';
  String? error;
  ModuleEndpoints? endpoints;

  Map<String, Object?> toJson() => {
        'package': package,
        'status': status,
        if (error != null) 'error': error,
        ...?endpoints?.toJson(),
      };
}

class PagurusApp extends StatefulWidget {
  const PagurusApp({super.key, required this.modules});
  final List<ModuleEntry> modules;

  @override
  State<PagurusApp> createState() => _PagurusAppState();
}

class _PagurusAppState extends State<PagurusApp> with WidgetsBindingObserver {
  String _status = 'starting';
  String _title = 'pagurus';
  WebViewController? _controller;
  PageServer? _server;
  final List<_Running> _modules = [];
  late final AppLifecycleListener _lifecycle;
  bool _stopped = false;
  StreamSubscription<Uri>? _links;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lifecycle = AppLifecycleListener(onExitRequested: () async {
      await _stopAll();
      return AppExitResponse.exit;
    });
    unawaited(_boot());
  }

  Future<void> _boot() async {
    final t0 = DateTime.now();
    try {
      final app = jsonDecode(await rootBundle.loadString('assets/pagurus/app.json')) as Map<String, Object?>;
      setState(() => _title = app['name'] as String? ?? 'pagurus');
      final support = (await getApplicationSupportDirectory()).path;
      final cache = (await getApplicationCacheDirectory()).path;
      final web = await _unpack(support, app['webVersion'] as String);
      final token = _newToken();
      final platform = Platform.operatingSystem;
      final port = app['port'] as int;
      final moduleConfigs = (app['modules'] as Map<String, Object?>? ?? {});

      for (final e in widget.modules) {
        final m = moduleConfigs[e.id] as Map<String, Object?>? ?? {};
        _modules.add(_Running(e, m['package'] as String? ?? '?', (m['config'] as Map?)?.cast<String, Object?>() ?? {}));
      }

      final server = PageServer(
        webDir: web,
        port: port,
        token: token,
        fallback: app.containsKey('fallback') ? app['fallback'] as String? : 'index.html',
        clientJs: await rootBundle.loadString('assets/pagurus/client.js'),
        openUrl: (url) => launchUrl(url, mode: LaunchMode.externalApplication),
        manifest: () => {
          'pagurus': pagurusVersion,
          'app': {'id': app['id'], 'name': app['name'], 'version': app['version'], 'webVersion': app['webVersion']},
          'platform': platform,
          'origin': 'http://127.0.0.1:$port',
          'modules': {for (final r in _modules) r.entry.id: r.toJson()},
        },
      );
      try {
        await server.start();
      } on SocketException catch (e) {
        throw StateError('cannot bind the page origin 127.0.0.1:$port (another instance running?): ${e.message}');
      }
      _server = server;

      // The addresses of the app's website that open the app, the one that
      // started it included. Any app or site can open them: the page decides
      // what they are worth.
      final appLinks = ((app['appLinks'] as List?) ?? const []).cast<String>().map(Uri.parse).toList();
      if (appLinks.isNotEmpty) {
        _links = AppLinks().uriLinkStream.listen((uri) {
          final known = appLinks.any((l) => l.scheme == uri.scheme && l.host == uri.host && l.path == uri.path);
          if (known && uri.toString().length <= 64 * 1024) server.addReturn({'type': 'app-link', 'url': uri.toString()});
        });
      }

      await Future.wait(_modules.map((r) async {
        final ctx = ModuleContext(
          id: r.entry.id,
          config: r.config,
          dataDir: ensureDir('$support/modules/${r.entry.id}'),
          cacheDir: ensureDir('$cache/modules/${r.entry.id}'),
          token: token,
          pageOrigin: server.origin,
          platform: platform,
          log: (m) => debugPrint('[${r.entry.id}] $m'),
        );
        try {
          final module = r.entry.create();
          r.module = module;
          r.endpoints = await module.start(ctx);
          r.status = 'running';
        } catch (e) {
          r.status = 'failed';
          r.error = '$e';
          _log('module ${r.entry.id} failed to start: $e');
        }
      }));

      final bootMs = DateTime.now().difference(t0).inMilliseconds;
      _log('ready in $bootMs ms: ${server.origin}, modules ${_modules.map((r) => '${r.entry.id}=${r.status}').join(', ')}');

      if (Platform.isAndroid && app['webviewDebug'] == true) {
        await AndroidWebViewController.enableDebugging(true);
      }
      final startPath = app['startPath'] as String? ?? '/';
      final url = Uri.parse('${server.origin}$startPath').replace(queryParameters: {
        ...Uri.parse(startPath).queryParameters,
        'pagurus': platform,
        'pagurus_token': token,
        'pagurus_boot_ms': '$bootMs',
        if (appLinks.isNotEmpty) 'pagurus_app_link': appLinks.first.toString(),
      });
      final c = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setOnConsoleMessage((m) => debugPrint('[page] ${m.message}'));
      await c.loadRequest(url);
      setState(() {
        _controller = c;
        _status = 'ready';
      });
    } catch (e, st) {
      _log('boot failed: $e\n$st');
      setState(() => _status = 'failed to start: $e');
    }
  }

  /// The web build, unpacked once per version (a content hash the CLI wrote)
  /// into the app's support directory; older versions are removed.
  Future<String> _unpack(String support, String version) async {
    final root = Directory('$support/web');
    final dir = Directory('${root.path}/$version');
    if (!File('${dir.path}/.complete').existsSync()) {
      final data = await rootBundle.load('assets/pagurus/web.zip');
      final archive = ZipDecoder().decodeBytes(data.buffer.asUint8List());
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      for (final f in archive) {
        if (!f.isFile) continue;
        final out = File('${dir.path}/${f.name}');
        out.parent.createSync(recursive: true);
        out.writeAsBytesSync(f.content);
      }
      File('${dir.path}/.complete').writeAsStringSync(version);
      for (final old in root.listSync()) {
        if (old is Directory && old.path != dir.path) {
          try {
            old.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
    }
    return dir.path;
  }

  static String _newToken() {
    final r = Random.secure();
    return List.generate(32, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  Future<void> _stopAll() async {
    if (_stopped) return;
    _stopped = true;
    await _links?.cancel();
    for (final r in _modules) {
      try {
        await r.module?.stop();
      } catch (e) {
        _log('module ${r.entry.id} failed to stop: $e');
      }
    }
    await _server?.stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
        for (final r in _modules) {
          unawaited(r.module?.pause());
        }
      case AppLifecycleState.resumed:
        for (final r in _modules) {
          unawaited(r.module?.resume());
        }
      case AppLifecycleState.detached:
        unawaited(_stopAll());
      default:
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lifecycle.dispose();
    unawaited(_stopAll());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    // no Material: the page is the UI, the shell only shows a status line
    // until it loads
    return Title(
      title: _title,
      color: const Color(0xFF111111),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ColoredBox(
          color: const Color(0xFF111111),
          child: SafeArea(
            child: c == null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(_status, style: const TextStyle(color: Color(0xFFDDDDDD), fontSize: 16)),
                    ),
                  )
                : WebViewWidget(controller: c),
          ),
        ),
      ),
    );
  }
}
