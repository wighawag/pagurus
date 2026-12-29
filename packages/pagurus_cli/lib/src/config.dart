import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'detect.dart';

class ConfigError implements Exception {
  ConfigError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The platforms an app can be built for.
const allPlatforms = ['linux', 'android', 'macos', 'ios', 'windows'];

/// Where a module package comes from.
sealed class ModuleSource {
  const ModuleSource();

  /// The pubspec dependency entry, as YAML lines (indented by the caller).
  List<String> pubspecLines(String package);
}

class PathSource extends ModuleSource {
  const PathSource(this.path);
  final String path; // absolute
  @override
  List<String> pubspecLines(String package) => ['$package:', '  path: ${jsonEncode(path)}'];
}

class GitSource extends ModuleSource {
  const GitSource(this.url, {this.ref, this.path});
  final String url;
  final String? ref;
  final String? path;
  @override
  List<String> pubspecLines(String package) => [
        '$package:',
        '  git:',
        '    url: ${jsonEncode(url)}',
        if (ref != null) '    ref: ${jsonEncode(ref)}',
        if (path != null) '    path: ${jsonEncode(path)}',
      ];
}

class HostedSource extends ModuleSource {
  const HostedSource(this.version);
  final String version;
  @override
  List<String> pubspecLines(String package) => ['$package: ${jsonEncode(version)}'];
}

class ModuleDecl {
  ModuleDecl(this.id, this.package, this.source, this.config);
  final String id;
  final String package;
  final ModuleSource source;
  final Map<String, Object?> config;
}

class AndroidSigning {
  AndroidSigning({required this.storeFile, required this.keyAlias, this.propertiesFile});
  final String storeFile; // absolute
  final String keyAlias;

  /// A Java properties file with `storePassword` and `keyPassword`, read by
  /// Gradle at build time, never by pagurus (so a `.local` file stays unread).
  /// Without it, Gradle reads PAGURUS_ANDROID_STORE_PASSWORD and
  /// PAGURUS_ANDROID_KEY_PASSWORD from the environment.
  final String? propertiesFile; // absolute
}

/// `pagurus.json`, resolved (paths absolute, defaults applied). The schema is
/// schema/pagurus.schema.json. The file is optional, as is nearly everything in
/// it: what it leaves out comes from the web app itself (detect.dart).
class PagurusConfig {
  PagurusConfig({
    required this.file,
    required this.id,
    required this.name,
    required this.version,
    required this.port,
    required this.webDir,
    required this.fallback,
    required this.idWasDerived,
    required this.icon,
    required this.maskableIcon,
    required this.monochromeIcon,
    required this.website,
    required this.color,
    required this.startPath,
    required this.platforms,
    required this.modules,
    required this.androidMinSdk,
    required this.androidAbis,
    required this.androidSigning,
    required this.androidAppLinks,
    required this.webviewDebug,
  });

  final String file;
  final String id;
  final String name;
  final String version;
  final int port;
  final String webDir;

  /// Nobody chose the id: good for trying the app, refused for a release.
  final bool idWasDerived;

  /// PNG files for the launcher: `icon` as it is, `maskableIcon` to be cropped.
  final String? icon;
  final String? maskableIcon;

  /// A PNG of which only the shape is used, for notifications.
  final String? monochromeIcon;

  /// The origin of the app's website, when it has a public one.
  final String? website;

  /// `#rrggbb`, behind the icon and on the launch screen.
  final String? color;

  /// The file answered for an unknown path without a file extension (an SPA
  /// fallback: `index.html`, or `404.html` for SvelteKit's adapter-static), or null.
  final String? fallback;
  final String startPath;
  final List<String> platforms;
  final List<ModuleDecl> modules;
  final int androidMinSdk;
  final List<String> androidAbis;
  final AndroidSigning? androidSigning;

  /// Exact https addresses of the app's website that open the app.
  final List<Uri> androidAppLinks;
  final bool webviewDebug;

  String get dir => p.dirname(file);

  /// Where the built apps go: not into a web build that is itself `dist`.
  String get outDir => p.join(dir, webDir == p.join(dir, 'dist') ? 'dist-app' : 'dist');

  /// `dev.example.my_app` gives org `dev.example`, project `my_app`.
  String get org => id.contains('.') ? id.substring(0, id.lastIndexOf('.')) : 'dev.pagurus';
  /// The bundle id on iOS and macOS, where an underscore is not allowed.
  String get appleId => id.split('.').map((w) => w.replaceAll('_', '-').replaceAll(RegExp(r'-+$'), '')).join('.');
  String get projectName => id.contains('.') ? id.substring(id.lastIndexOf('.') + 1) : id;

  static Map<String, Object?> _read(String file, {required bool optional}) {
    final f = File(file);
    if (!f.existsSync()) {
      if (optional) return {};
      throw ConfigError('no config at $file');
    }
    final Object? raw;
    try {
      raw = jsonDecode(f.readAsStringSync());
    } on FormatException catch (e) {
      throw ConfigError('$file is not valid JSON: ${e.message}');
    }
    if (raw is! Map<String, Object?>) throw ConfigError('$file: the top level must be an object');
    return raw;
  }

  /// `web.build` of the config, to run before [load]: what the build holds
  /// decides what the config may leave out.
  static String? webBuildOf(String file, {bool optional = false}) {
    final web = _read(file, optional: optional)['web'];
    return web is Map ? web['build'] as String? : null;
  }

  /// [optional]: the file may be missing, and everything is then detected.
  static PagurusConfig load(String file, {bool optional = false}) {
    final dir = p.dirname(p.normalize(p.absolute(file)));
    final raw = _read(file, optional: optional);
    T need<T>(Map<String, Object?> m, String key, String where) {
      final v = m[key];
      if (v is! T) throw ConfigError('$file: $where$key is required (${T.toString().toLowerCase()})');
      return v;
    }

    String abs(String path) => p.normalize(p.isAbsolute(path) ? path : p.join(dir, path));

    final web = (raw['web'] as Map<String, Object?>?) ?? {};
    final app = WebApp.detect(dir, buildDir: web['dir'] is String ? abs(web['dir'] as String) : null);
    final webDir = app.buildDir;
    if (webDir == null) {
      throw ConfigError('no web build found: build the web app first. Looked for ${WebApp.buildFolders.join(', ')} with an '
          'index.html in $dir and ${p.join(dir, 'web')}; if it is elsewhere, name it in $file: {"web": {"dir": "..."}}');
    }
    final name = raw['name'] as String? ?? app.name;
    if (name == null) {
      throw ConfigError('the app has no name: give its web manifest one, or $file: {"name": "..."}');
    }
    final chosenId = raw['id'] as String? ?? app.appId;
    final id = chosenId ?? app.derivedId(name);
    if (!RegExp(r'^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$').hasMatch(id)) {
      throw ConfigError('the app id "$id" must be a reverse-domain id of lower-case words, e.g. dev.example.my_app');
    }
    final modulesRaw = (raw['modules'] as Map<String, Object?>?) ?? {};
    final modules = <ModuleDecl>[];
    modulesRaw.forEach((mid, v) {
      if (v is! Map<String, Object?>) throw ConfigError('$file: modules.$mid must be an object');
      if (!RegExp(r'^[a-z][a-z0-9-]*$').hasMatch(mid)) {
        throw ConfigError('$file: module id "$mid" must be lower-case letters, digits and dashes');
      }
      final package = need<String>(v, 'package', 'modules.$mid.');
      final ModuleSource source;
      if (v['path'] is String) {
        source = PathSource(abs(v['path'] as String));
      } else if (v['git'] is Map) {
        final g = (v['git'] as Map).cast<String, Object?>();
        source = GitSource(need<String>(g, 'url', 'modules.$mid.git.'), ref: g['ref'] as String?, path: g['path'] as String?);
      } else if (v['version'] is String) {
        source = HostedSource(v['version'] as String);
      } else {
        throw ConfigError('$file: modules.$mid needs one of "path", "git" or "version"');
      }
      modules.add(ModuleDecl(mid, package, source, (v['config'] as Map?)?.cast<String, Object?>() ?? {}));
    });
    final android = (raw['android'] as Map<String, Object?>?) ?? {};
    final signing = android['signing'] as Map<String, Object?>?;
    // A release is what users install: its id can never change after, since the
    // system would take the next version for another app.
    if (signing != null && (chosenId == null || RegExp(r'(^|\.)example\.|^dev\.pagurus\.').hasMatch('$id.'))) {
      throw ConfigError('android.signing is set, so this is a release, and ${chosenId == null ? 'nobody chose its app id' : 'its app id "$id" is an example'}. '
          'Choose the id it will keep for good, a domain of yours turned round: "appId": "com.example.game" in '
          '${p.join(app.root, 'src', 'web-config.json')}, or "id" in $file');
    }
    final chosenSite = raw['website'] as String?;
    if (chosenSite != null && !RegExp(r'^https://[a-z0-9-]+(\.[a-z0-9-]+)+$').hasMatch(chosenSite)) {
      throw ConfigError('$file: website: "$chosenSite" must be an https origin, without a path or a slash at the end: https://game.example.com');
    }
    // The page a sign-in comes back to (@etherplay/connect), when the build has it.
    final website = app.website;
    final defaultLinks = [
      if (website != null && File(p.join(webDir, '_etherplay_accounts.html')).existsSync())
        '$website/_etherplay_accounts.html',
    ];
    String? png(Object? v) {
      if (v is! String) return null;
      if (pngSize(abs(v)) == null) throw ConfigError('$file: the icon $v is not a PNG file');
      return abs(v);
    }

    final appLinks = [
      for (final link in (android['appLinks'] as List?) ?? defaultLinks)
        if (link is String && RegExp(r'^https://[A-Za-z0-9.-]+/[A-Za-z0-9._~/-]*$').hasMatch(link))
          Uri.parse(link)
        else
          throw ConfigError('$file: android.appLinks: "$link" must be an exact https address: no port, query, fragment or wildcard, and only letters, digits and . _ ~ - / in the path'),
    ];
    return PagurusConfig(
      file: p.normalize(p.absolute(file)),
      id: id,
      name: name,
      version: raw['version'] as String? ?? '0.1.0+1',
      port: raw['port'] as int? ?? defaultPort(id),
      webDir: webDir,
      idWasDerived: chosenId == null,
      icon: png(raw['icon']) ?? app.icon('any'),
      maskableIcon: png(raw['maskableIcon']) ?? (raw['icon'] == null ? app.icon('maskable') : null),
      monochromeIcon: png(raw['monochromeIcon']) ?? app.icon('monochrome'),
      website: chosenSite ?? website?.toString(),
      color: app.color,
      fallback: web.containsKey('fallback')
          ? web['fallback'] as String?
          : const ['200.html', '404.html'].firstWhere((f) => File(p.join(webDir, f)).existsSync(), orElse: () => 'index.html'),
      startPath: web['startPath'] as String? ?? '/',
      platforms: ((raw['platforms'] as List?) ?? allPlatforms).cast<String>(),
      modules: modules,
      androidMinSdk: android['minSdk'] as int? ?? 26,
      androidAbis: ((android['abis'] as List?) ?? ['arm64-v8a']).cast<String>(),
      androidSigning: signing == null
          ? null
          : AndroidSigning(
              storeFile: abs(need<String>(signing, 'storeFile', 'android.signing.')),
              keyAlias: need<String>(signing, 'keyAlias', 'android.signing.'),
              propertiesFile: signing['propertiesFile'] is String ? abs(signing['propertiesFile'] as String) : null,
            ),
      androidAppLinks: appLinks,
      webviewDebug: raw['webviewDebug'] as bool? ?? true,
    );
  }
}

/// A stable port for the page's origin, from the app id (the origin keys the
/// page's storage, so it must not change between launches or versions).
int defaultPort(String id) {
  var h = 0x811c9dc5;
  for (final c in utf8.encode(id)) {
    h ^= c;
    h = (h * 0x01000193) & 0xffffffff;
  }
  return 20000 + h % 40000;
}
