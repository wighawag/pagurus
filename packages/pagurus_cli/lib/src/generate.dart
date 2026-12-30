import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'apple.dart';
import 'config.dart';
import 'patch.dart';
import 'proc.dart';
import 'windows.dart';

/// The version of the npm package @pagurus/cli (package.json at the root).
const toolVersion = '0.3.0';

/// The repository pagurus runs from (its runtime, module SDK, JS client and
/// first-party modules are referenced from here by path until they are
/// published). PAGURUS_HOME overrides.
String pagurusHome() {
  final env = Platform.environment['PAGURUS_HOME'];
  if (env != null && env.isNotEmpty) return p.normalize(p.absolute(env));
  // bin/pagurus.dart -> packages/pagurus_cli -> packages -> repo
  var script = Platform.script.toFilePath();
  return p.normalize(p.join(p.dirname(script), '..', '..', '..'));
}

/// Whether this machine can build for [platform]: Apple's need a Mac, and the
/// other desktops themselves.
bool canBuild(String platform) => switch (platform) {
      'macos' || 'ios' => Platform.isMacOS,
      'windows' => Platform.isWindows,
      'linux' => Platform.isLinux,
      _ => true,
    };

class ResolvedModule {
  ResolvedModule(this.decl, this.root, this.meta);
  final ModuleDecl decl;
  final String root;
  final Map<String, Object?> meta;
  List<String> get platforms => ((meta['platforms'] as List?) ?? const []).cast<String>();
}

/// Generates (or refreshes) the Flutter project for [cfg] in
/// `<app>/.pagurus/app` and returns its path. The platform folders are made by
/// `flutter create` (so they follow the installed Flutter) and patched; they
/// are recreated only when what they depend on changes (the stamp). The rest
/// (pubspec, lib/main.dart, assets) is rewritten on every build.
Future<String> generate(PagurusConfig cfg, String platform, {required void Function(String) log}) async {
  final home = pagurusHome();
  final work = p.join(cfg.dir, '.pagurus', 'app');
  final platforms = [
    for (final one in cfg.platforms)
      if (one == platform || canBuild(one)) one,
  ];
  final stamp = sha256
      .convert(utf8.encode(jsonEncode({
        'tool': toolVersion,
        // (a checkout changes without its version: what patches the project is part of it)
        'generator': [
          for (final f in ['generate.dart', 'apple.dart', 'windows.dart', 'icons.dart', 'patch.dart'])
            sha256.convert(File(p.join(home, 'packages', 'pagurus_cli', 'lib', 'src', f)).readAsBytesSync()).toString(),
        ],
        'icons': [
          for (final i in [cfg.icon, cfg.maskableIcon]) i == null ? null : sha256.convert(File(i).readAsBytesSync()).toString(),
        ],
        'color': cfg.color,
        'id': cfg.id,
        'name': cfg.name,
        'platforms': platforms,
        'minSdk': cfg.androidMinSdk,
        'abis': cfg.androidAbis,
        'appLinks': cfg.androidAppLinks.map((l) => '$l').toList(),
        'signing': cfg.androidSigning == null
            ? null
            : [cfg.androidSigning!.storeFile, cfg.androidSigning!.keyAlias, cfg.androidSigning!.propertiesFile],
      })))
      .toString();
  final stampFile = File(p.join(work, '.pagurus-stamp'));
  if (!stampFile.existsSync() || stampFile.readAsStringSync() != stamp || !Directory(p.join(work, platform)).existsSync()) {
    log('creating the Flutter project (${platforms.join(', ')})');
    final dir = Directory(work);
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.parent.createSync(recursive: true);
    await run('flutter', [
      'create',
      '--org', cfg.org,
      '--project-name', cfg.projectName,
      '--platforms', platforms.join(','),
      '--empty',
      '--no-pub',
      work,
    ]);
    if (Platform.isWindows) normalizeLineEndings(work);
    final test = Directory(p.join(work, 'test'));
    if (test.existsSync()) test.deleteSync(recursive: true);
    const patches = {
      'android': _patchAndroid,
      'linux': _patchLinux,
      'ios': patchIos,
      'macos': patchMacos,
      'windows': patchWindows,
    };
    for (final one in platforms) {
      try {
        patches[one]!(cfg, work);
      } catch (e) {
        if (one == platform) rethrow;
        // not this build's concern: made again, and refused, when it is asked for
        log('$one is left out for now: $e');
        Directory(p.join(work, one)).deleteSync(recursive: true);
      }
    }
    File(p.join(cfg.dir, '.pagurus', '.gitignore')).writeAsStringSync('*\n');
    stampFile.writeAsStringSync(stamp);
  }

  // modules: resolve them all, keep those supporting this platform
  var modules = cfg.modules;
  _writePubspec(cfg, work, home, modules);
  await run('flutter', ['pub', 'get'], cwd: work, quiet: true);
  final resolved = _resolveModules(work, modules);
  final unsupported = resolved.where((m) => !m.platforms.contains(platform)).toList();
  for (final m in unsupported) {
    log('module ${m.decl.id} (${m.decl.package}) does not support $platform: left out of this build');
  }
  final kept = resolved.where((m) => m.platforms.contains(platform)).toList();
  if (unsupported.isNotEmpty) {
    modules = kept.map((m) => m.decl).toList();
    _writePubspec(cfg, work, home, modules);
    await run('flutter', ['pub', 'get'], cwd: work, quiet: true);
  }

  final webView = platform == 'windows' ? fixedWebView(work) : null;
  if (webView != null) {
    _writePubspec(cfg, work, home, modules, webView: webView);
    await run('flutter', ['pub', 'get'], cwd: work, quiet: true);
  }

  await _writeAssets(cfg, platform, work, home, kept, log: log);
  _writeMain(work, kept);
  return work;
}

void _writePubspec(PagurusConfig cfg, String work, String home, List<ModuleDecl> modules, {String? webView}) {
  final deps = <String>[
    'flutter:',
    '  sdk: flutter',
    'pagurus_runtime:',
    '  path: ${jsonEncode(p.join(home, 'packages', 'pagurus_runtime'))}',
    for (final m in modules) ...m.source.pubspecLines(m.package),
  ];
  File(p.join(work, 'pubspec.yaml')).writeAsStringSync([
    '# Generated by pagurus from ${cfg.file}; rewritten on every build.',
    'name: ${cfg.projectName}',
    'description: ${jsonEncode(cfg.name)}',
    'publish_to: none',
    'version: ${cfg.version}',
    '',
    'environment:',
    '  sdk: ^3.9.0',
    '',
    'dependencies:',
    for (final d in deps) '  $d',
    '',
    // a module names the pagurus it was written beside; the app has one contract
    'dependency_overrides:',
    '  pagurus_module:',
    '    path: ${jsonEncode(p.join(home, 'packages', 'pagurus_module'))}',
    if (webView != null) ...['  webview_all_windows:', '    path: ${jsonEncode(webView)}'],
    '',
    'flutter:',
    '  assets:',
    '    - assets/pagurus/',
    '',
  ].join('\n'));
}

List<ResolvedModule> _resolveModules(String work, List<ModuleDecl> modules) {
  final config = jsonDecode(File(p.join(work, '.dart_tool', 'package_config.json')).readAsStringSync()) as Map<String, Object?>;
  final packages = {
    for (final pkg in (config['packages'] as List).cast<Map<String, Object?>>()) pkg['name'] as String: pkg['rootUri'] as String,
  };
  return [
    for (final m in modules)
      () {
        final uri = packages[m.package];
        if (uri == null) throw ConfigError('module ${m.id}: package ${m.package} was not resolved by pub');
        final root = Uri.parse(uri).isAbsolute
            ? Uri.parse(uri).toFilePath()
            : p.normalize(p.join(work, '.dart_tool', Uri.parse(uri).toFilePath()));
        final metaFile = File(p.join(root, 'pagurus_module.json'));
        if (!metaFile.existsSync()) {
          throw ConfigError('module ${m.id}: ${m.package} is not a pagurus module (no pagurus_module.json at $root)');
        }
        return ResolvedModule(m, root, jsonDecode(metaFile.readAsStringSync()) as Map<String, Object?>);
      }(),
  ];
}

Future<void> _writeAssets(PagurusConfig cfg, String platform, String work, String home, List<ResolvedModule> modules,
    {required void Function(String) log}) async {
  final assets = Directory(p.join(work, 'assets', 'pagurus'));
  if (assets.existsSync()) assets.deleteSync(recursive: true);
  assets.createSync(recursive: true);

  final webDir = Directory(cfg.webDir);
  if (!File(p.join(cfg.webDir, 'index.html')).existsSync()) {
    throw ConfigError('the web build ${cfg.webDir} has no index.html: build the web app first');
  }
  // the version is a hash of the files (names and contents), so an unchanged
  // build is not unpacked again on the device
  final files = webDir.listSync(recursive: true).whereType<File>().toList()..sort((a, b) => a.path.compareTo(b.path));
  final hashed = BytesBuilder(copy: false);
  final archive = Archive();
  for (final f in files) {
    final rel = p.relative(f.path, from: cfg.webDir).replaceAll(r'\', '/');
    final bytes = f.readAsBytesSync();
    hashed.add(utf8.encode('$rel\u0000${bytes.length}\u0000'));
    hashed.add(bytes);
    archive.addFile(ArchiveFile(rel, bytes.length, bytes));
  }
  final webVersion = sha256.convert(hashed.takeBytes()).toString().substring(0, 16);
  final zip = ZipEncoder().encode(archive);
  File(p.join(assets.path, 'web.zip')).writeAsBytesSync(zip);
  log('web build: ${files.length} files, ${(zip.length / 1024).toStringAsFixed(0)} KB zipped, version $webVersion');

  File(p.join(assets.path, 'client.js'))
      .writeAsBytesSync(File(p.join(home, 'packages', 'pagurus-client', 'index.js')).readAsBytesSync());

  final icon = cfg.icon ?? cfg.maskableIcon;
  if (icon != null) File(icon).copySync(p.join(assets.path, 'icon.png'));
  // what a notification shows of the app: a shape
  final shape = cfg.monochromeIcon;
  if (shape != null && modules.any((m) => m.meta['notifications'] == true)) {
    File(shape).copySync(p.join(assets.path, 'notification.png'));
  }

  File(p.join(assets.path, 'app.json')).writeAsStringSync(const JsonEncoder.withIndent('  ').convert({
    'id': cfg.id,
    'name': cfg.name,
    'version': cfg.version,
    'port': cfg.port,
    'webVersion': webVersion,
    'fallback': cfg.fallback,
    'startPath': cfg.startPath,
    'webviewDebug': cfg.webviewDebug,
    'color': cfg.color,
    'website': cfg.website,
    'appLinks': [if (platform == 'android') ...cfg.androidAppLinks.map((l) => '$l')],
    'modules': {
      for (final m in modules) m.decl.id: {'package': m.decl.package, 'config': m.decl.config},
    },
  }));
}

void _writeMain(String work, List<ResolvedModule> modules) {
  final out = StringBuffer()
    ..writeln('// Generated by pagurus; rewritten on every build.')
    ..writeln("import 'package:pagurus_runtime/pagurus_runtime.dart';")
    ..writeln();
  for (var i = 0; i < modules.length; i++) {
    out.writeln("import 'package:${modules[i].decl.package}/pagurus.dart' as m$i;");
  }
  out
    ..writeln()
    ..writeln('void main() => runPagurus([');
  for (var i = 0; i < modules.length; i++) {
    out.writeln("  ModuleEntry('${modules[i].decl.id}', m$i.createPagurusModule),");
  }
  out.writeln(']);');
  File(p.join(work, 'lib', 'main.dart')).writeAsStringSync(out.toString());
}

void _patchAndroid(PagurusConfig cfg, String work) {
  _patchAndroidLooks(cfg, p.join(work, 'android', 'app', 'src', 'main', 'res'));
  final manifest = File(p.join(work, 'android', 'app', 'src', 'main', 'AndroidManifest.xml'));
  var m = manifest.readAsStringSync();
  m = m.replaceFirst(
    '<application',
    '<!-- pagurus: the page and the modules talk over loopback sockets -->\n'
        '    <uses-permission android:name="android.permission.INTERNET"/>\n'
        '    <application\n        android:usesCleartextTraffic="true"',
  );
  m = m.replaceFirst(RegExp(r'android:label="[^"]*"'), 'android:label="${RegExp('^[@?]').hasMatch(cfg.name) ? r'\' : ''}${_xml(cfg.name)}"');
  if (cfg.androidAppLinks.isNotEmpty) {
    // One instance, brought back with the link: a second one would find the
    // page's port taken and have none of the first one's state.
    m = m.replaceFirst('android:launchMode="singleTop"', 'android:launchMode="singleTask"');
    final filters = [
      for (final link in cfg.androidAppLinks)
        '            <intent-filter android:autoVerify="true">\n'
            '                <action android:name="android.intent.action.VIEW"/>\n'
            '                <category android:name="android.intent.category.DEFAULT"/>\n'
            '                <category android:name="android.intent.category.BROWSABLE"/>\n'
            '                <data android:scheme="https" android:host="${_xml(link.host)}" android:path="${_xml(link.path)}"/>\n'
            '            </intent-filter>\n',
    ].join();
    // the shell hands links to the page; Flutter's own handler would push a route
    m = m.replaceFirst(
      '        </activity>',
      '            <meta-data android:name="flutter_deeplinking_enabled" android:value="false"/>\n$filters        </activity>',
    );
    if (!m.contains('singleTask') || !m.contains('autoVerify')) {
      throw StateError('the Android manifest of this Flutter is not the one pagurus knows how to patch for app links');
    }
  }
  manifest.writeAsStringSync(m);

  final gradle = File(p.join(work, 'android', 'app', 'build.gradle.kts'));
  var g = gradle.readAsStringSync();
  final abis = cfg.androidAbis.map((a) => '"$a"').join(', ');
  g = g.replaceFirst(
    RegExp(r'minSdk = [^\n]*'),
    'minSdk = maxOf(flutter.minSdkVersion, ${cfg.androidMinSdk})\n'
        '        ndk {\n            abiFilters += listOf($abis)\n        }',
  );
  final s = cfg.androidSigning;
  if (s != null) {
    final props = s.propertiesFile;
    g = g.replaceFirst('    buildTypes {', '''
    signingConfigs {
        create("pagurus") {
            // passwords are read here, by Gradle, never by pagurus
            val props = java.util.Properties()
            ${props == null ? '' : 'file(${jsonEncode(props)}).inputStream().use { props.load(it) }'}
            storeFile = file(${jsonEncode(s.storeFile)})
            keyAlias = ${jsonEncode(s.keyAlias)}
            storePassword = props.getProperty("storePassword") ?: System.getenv("PAGURUS_ANDROID_STORE_PASSWORD")
            keyPassword = props.getProperty("keyPassword") ?: System.getenv("PAGURUS_ANDROID_KEY_PASSWORD")
        }
    }

    buildTypes {''');
    g = g.replaceFirst('signingConfig = signingConfigs.getByName("debug")', 'signingConfig = signingConfigs.getByName("pagurus")');
  }
  g += '''

// pagurus: Android lint crashes inside the WebView plugin's release check on
// some toolchains (web-ai-exploration and conquest spike 11 hit it)
android.lint {
    checkReleaseBuilds = false
    abortOnError = false
}
''';
  gradle.writeAsStringSync(g);
}

/// The launcher icon and the colour behind the page while it starts.
void _patchAndroidLooks(PagurusConfig cfg, String res) {
  void write(String path, String content) => File(p.join(res, path))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('<?xml version="1.0" encoding="utf-8"?>\n$content\n');
  final color = cfg.color;
  if (color != null) {
    write('values/pagurus.xml', '<resources>\n    <color name="pagurus_background">$color</color>\n</resources>');
    for (final d in ['drawable', 'drawable-v21']) {
      write('$d/launch_background.xml',
          '<layer-list xmlns:android="http://schemas.android.com/apk/res/android">\n    <item android:drawable="@color/pagurus_background" />\n</layer-list>');
    }
    for (final v in ['values', 'values-night']) {
      final f = File(p.join(res, v, 'styles.xml'));
      if (f.existsSync()) f.writeAsStringSync(f.readAsStringSync().replaceAll('?android:colorBackground', '@color/pagurus_background'));
    }
  }
  final plain = cfg.icon ?? cfg.maskableIcon;
  if (plain == null) return;
  // one size, the system scales it: the largest density, so never up
  for (final d in ['mdpi', 'hdpi', 'xhdpi', 'xxhdpi', 'xxxhdpi']) {
    final f = File(p.join(res, 'mipmap-$d', 'ic_launcher.png'));
    if (f.existsSync()) f.deleteSync();
  }
  Directory(p.join(res, 'mipmap-xxxhdpi')).createSync(recursive: true);
  File(plain).copySync(p.join(res, 'mipmap-xxxhdpi', 'ic_launcher.png'));
  Directory(p.join(res, 'drawable-nodpi')).createSync(recursive: true);
  final maskable = cfg.maskableIcon;
  File(maskable ?? plain).copySync(p.join(res, 'drawable-nodpi', 'pagurus_icon.png'));
  // Android shows the middle 72dp of an adaptive icon's 108, cropped to the
  // launcher's shape. A maskable icon is made to fill that; another one has to
  // fit in the circle every shape keeps.
  final inset = maskable == null ? '27%' : '16.7%';
  write('drawable/pagurus_icon_foreground.xml',
      '<inset xmlns:android="http://schemas.android.com/apk/res/android" android:drawable="@drawable/pagurus_icon" android:inset="$inset" />');
  write('mipmap-anydpi-v26/ic_launcher.xml', '''
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="${color == null ? '@android:color/white' : '@color/pagurus_background'}" />
    <foreground android:drawable="@drawable/pagurus_icon_foreground" />
</adaptive-icon>'''.trim());
}

void _patchLinux(PagurusConfig cfg, String work) {
  final f = File(p.join(work, 'linux', 'runner', 'my_application.cc'));
  if (!f.existsSync()) return;
  final title = jsonEncode(cfg.name);
  var s = f.readAsStringSync();
  s = s.replaceAll(RegExp(r'gtk_header_bar_set_title\(header_bar, "[^"]*"\)'), 'gtk_header_bar_set_title(header_bar, $title)');
  s = s.replaceAll(RegExp(r'gtk_window_set_title\(window, "[^"]*"\)'), 'gtk_window_set_title(window, $title)');
  if (cfg.color != null) {
    s = s.replaceFirst('gdk_rgba_parse(&background_color, "#000000")', 'gdk_rgba_parse(&background_color, "${cfg.color}")');
  }
  if (cfg.icon != null || cfg.maskableIcon != null) {
    // (X11; a Wayland desktop takes a window's icon from its .desktop file)
    s = s.replaceFirst('  g_autoptr(FlDartProject) project', '''
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  if (exe != nullptr) {
    g_autofree gchar* exe_dir = g_path_get_dirname(exe);
    g_autofree gchar* icon = g_build_filename(
        exe_dir, "data", "flutter_assets", "assets", "pagurus", "icon.png", nullptr);
    gtk_window_set_icon_from_file(window, icon, nullptr);
  }

  g_autoptr(FlDartProject) project''');
  }
  f.writeAsStringSync(s);
}

String _xml(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
