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
import 'package:webview_all_windows/webview_all_windows.dart' show WindowsWebViewController;
import 'package:webview_all_wkwebview/webview_all_wkwebview.dart' show WebKitWebViewController, WebKitWebViewControllerCreationParams;

import 'src/page_server.dart';

export 'package:pagurus_module/pagurus_module.dart';

const pagurusVersion = '0.3.0';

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
  Color _background = const Color(0xFF111111);
  WebViewController? _controller;

  /// Loads the page again where it was (Apple's systems, where it can go away).
  Future<void> Function()? _loadAgain;

  /// Another program has the page's port: the page is gone until it is free again.
  Timer? _portTaken;
  PageServer? _server;
  WebViewController? _view; // also while it is not shown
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
      final color = app['color'] as String?;
      final appInfo = AppInfo(
        name: app['name'] as String? ?? 'pagurus',
        color: color == null ? null : 0xFF000000 | int.parse(color.substring(1), radix: 16),
        website: app['website'] as String?,
      );
      setState(() {
        _title = app['name'] as String? ?? 'pagurus';
        // (Linux and Android have it in their own project files, for the start only)
        if (color != null && !Platform.isLinux && !Platform.isAndroid) _background = Color(appInfo.color!);
      });
      if (Platform.isIOS) {
        // the status bar is over the background: its text has to be readable there
        SystemChrome.setSystemUIOverlayStyle(_isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark);
      }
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
          app: appInfo,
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
      if (Platform.isWindows) {
        // By default it is under the program's file name, which two apps can share.
        await WindowsWebViewController.initializeEnvironment(userDataPath: ensureDir('$cache/WebView2'));
      }
      final apple = Platform.isIOS || Platform.isMacOS;
      final c = (apple
          // a video in the page plays there, as in the other WebViews, not full screen
          ? WebViewController.fromPlatformCreationParams(WebKitWebViewControllerCreationParams(allowsInlineMediaPlayback: true))
          : WebViewController())
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setOnConsoleMessage((m) => debugPrint('[page] ${m.message}'));
      if (apple) {
        // The page runs in a process of its own, which iOS ends to get memory
        // back (from an app in the background above all). The view stays, white.
        // Where the page was has to be known before: the view forgets it too.
        var at = url;
        await c.setNavigationDelegate(NavigationDelegate(
          onUrlChange: (change) {
            final to = change.url;
            if (to != null && to.startsWith('${server.origin}/')) at = Uri.parse(to);
          },
          onWebResourceError: (e) {
            if (e.errorType != WebResourceErrorType.webContentProcessTerminated) return;
            _log('the page\'s process ended: loading it again');
            unawaited(_holdPort(reload: true));
          },
        ));
        // with what the shell gave it at the start, which it may have dropped
        _loadAgain = () => c.loadRequest(at.replace(queryParameters: {...at.queryParametersAll, ...url.queryParametersAll}));
        if (app['webviewDebug'] == true) {
          // not before iOS 16.4 and macOS 13.3
          await (c.platform as WebKitWebViewController).setInspectable(true).catchError((Object _) {});
        }
      }
      _view = c;
      if (apple) {
        // (the port can have gone since the start: the user left meanwhile)
        await _holdPort(reload: true);
      } else {
        await c.loadRequest(url);
        setState(() => _controller = c);
      }
    } catch (e, st) {
      _log('boot failed: $e\n$st');
      setState(() => _status = 'failed to start: $e');
    }
  }

  /// Makes sure that this app has its page's port, on systems that may take it
  /// from a suspended app. If another program has it, the page goes: its origin
  /// would be that program's, with everything the app keeps under it. It comes
  /// back when the port does.
  Future<void> _holdPort({bool reload = false}) async {
    final server = _server;
    final c = _view;
    if (server == null || _stopped) return;
    try {
      await server.ensureListening();
      if (c == null || (_portTaken == null && !reload)) return;
      await _loadAgain?.call();
      if (_portTaken != null) _log('the port is free again');
      _portTaken?.cancel();
      _portTaken = null;
      if (mounted) setState(() => _controller = c);
    } on SocketException catch (e) {
      // (before there is a page, its start is what checks)
      if (c == null || _portTaken != null) return;
      _log('another program has the port of the page, which is closed: ${e.message}');
      _portTaken = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_holdPort()));
      if (!mounted) return;
      setState(() {
        _controller = null;
        _status = 'Another app is using the connection this one needs. Close it, and this one goes on by itself.';
      });
      await c.loadRequest(Uri.parse('about:blank'));
    }
  }

  bool get _isDark => _background.computeLuminance() < 0.4;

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
        // (by name: on Windows a listed path has other separators)
        if (old is Directory && old.uri.pathSegments.lastWhere((s) => s.isNotEmpty) != version) {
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
    _portTaken?.cancel();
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
        if (Platform.isIOS) {
          unawaited(_holdPort());
        }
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
      color: _background,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: ColoredBox(
          color: _background,
          child: SafeArea(
            child: c == null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(_status, style: TextStyle(color: _isDark ? const Color(0xFFDDDDDD) : const Color(0xFF222222), fontSize: 16)),
                    ),
                  )
                : WebViewWidget(controller: c),
          ),
        ),
      ),
    );
  }
}
