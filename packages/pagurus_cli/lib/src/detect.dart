import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// What the web app says about itself, so that `pagurus.json` need not repeat
/// it: the `web-config.json` of the SvelteKit templates, and the web manifest
/// its build links from `index.html` (any installable web app has one).
class WebApp {
  WebApp._(this.root, this.buildDir, this._config, this._manifest, this._manifestDir);

  /// The folder of the web app's own project.
  final String root;

  /// Its build, or null when none was found.
  final String? buildDir;
  final Map<String, Object?> _config;
  final Map<String, Object?> _manifest;
  final String _manifestDir;

  /// [dir] is where pagurus runs, the web app itself or the repository that has
  /// it in `web/`. [buildDir] is the build when the config names it.
  static WebApp detect(String dir, {String? buildDir}) {
    final roots = buildDir != null ? [p.dirname(buildDir), dir] : [dir, p.join(dir, 'web')];
    final root = roots.firstWhere(
      (r) => File(p.join(r, 'src', 'web-config.json')).existsSync(),
      orElse: () => roots.firstWhere((r) => buildDir != null || _findBuild(r) != null, orElse: () => dir),
    );
    final build = buildDir ?? _findBuild(root);
    var manifest = <String, Object?>{};
    var manifestDir = build ?? root;
    if (build != null) {
      final file = _manifestOf(build);
      if (file != null) {
        manifest = _json(file);
        manifestDir = p.dirname(file);
      }
    }
    return WebApp._(root, build, _json(p.join(root, 'src', 'web-config.json')), manifest, manifestDir);
  }

  static const buildFolders = ['build', 'dist', 'out'];

  static String? _findBuild(String root) {
    for (final name in buildFolders) {
      final d = p.join(root, name);
      if (File(p.join(d, 'index.html')).existsSync()) return d;
    }
    return null;
  }

  /// The manifest `index.html` links, when it is a file of the build.
  static String? _manifestOf(String build) {
    final index = File(p.join(build, 'index.html'));
    if (!index.existsSync()) return null;
    for (final link in RegExp(r'<link\b[^>]{0,500}>', caseSensitive: false).allMatches(index.readAsStringSync())) {
      final tag = link[0]!;
      if (!RegExp(r'''\brel=["']?manifest\b''', caseSensitive: false).hasMatch(tag)) continue;
      final href = RegExp(r'''\bhref=["']?([^"'\s>]+)''', caseSensitive: false).firstMatch(tag)?[1];
      return href == null ? null : _inside(build, build, href);
    }
    return null;
  }

  /// The file [href] of a page or manifest in [from], or null when it is not
  /// one of the build [root].
  static String? _inside(String root, String from, String href) {
    final uri = Uri.tryParse(href);
    if (uri == null || uri.hasScheme || uri.hasAuthority) return null;
    final path = Uri.decodeComponent(uri.path);
    final file = p.normalize(path.startsWith('/') ? p.join(root, path.substring(1)) : p.join(from, path));
    return p.isWithin(root, file) && File(file).existsSync() ? file : null;
  }

  static Map<String, Object?> _json(String file) {
    final f = File(file);
    if (!f.existsSync()) return {};
    try {
      final v = jsonDecode(f.readAsStringSync());
      return v is Map<String, Object?> ? v : {};
    } on FormatException {
      return {};
    }
  }

  static String? _text(Object? v) => v is String && v.trim().isNotEmpty ? v.trim() : null;

  String? get name => _text(_config['name']) ?? _text(_manifest['name']) ?? _text(_manifest['short_name']);

  /// The id its author chose: `appId` in web-config.json.
  String? get appId => _text(_config['appId']);

  /// `#rrggbb`, or null.
  String? get color {
    for (final v in [_config['themeColor'], _manifest['background_color'], _manifest['theme_color']]) {
      if (v is! String) continue;
      final short = RegExp(r'^#([0-9a-fA-F])([0-9a-fA-F])([0-9a-fA-F])$').firstMatch(v);
      if (short != null) return '#${short[1]}${short[1]}${short[2]}${short[2]}${short[3]}${short[3]}'.toLowerCase();
      if (RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(v)) return v.toLowerCase();
    }
    return null;
  }

  /// The website, when it is a public one served at the root of its https origin.
  Uri? get website {
    final url = Uri.tryParse(_text(_config['canonicalURL']) ?? '');
    if (url == null || !url.isScheme('https') || url.hasPort || (url.path != '' && url.path != '/')) return null;
    final host = url.host;
    final public = RegExp(r'^[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z][a-z0-9-]*$').hasMatch(host) &&
        !RegExp(r'(^|\.)(localhost|local|example|test|invalid)$').hasMatch(host);
    return public ? Uri(scheme: 'https', host: host) : null;
  }

  /// An id to try the app under, when nobody chose one: the website's name
  /// turned round, or one made from the app's name.
  String derivedId(String name) {
    String word(String s) {
      final w = s.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '_').replaceAll(RegExp(r'^_+|_+$'), '');
      if (w.isEmpty) return 'app';
      return RegExp('^[a-z]').hasMatch(w) ? w : 'a$w';
    }

    final host = website?.host;
    final words = host == null ? ['dev', 'pagurus', word(name)] : host.split('.').reversed.map(word).toList();
    // The last word names the Dart package too, where many words are taken (by
    // the language, and by every package the app uses). In the others only
    // the keywords of Java and Kotlin are.
    final last = words.removeLast();
    return [
      for (final w in words) _keywords.contains(w) ? '${w}_' : w,
      last == 'app' ? 'web_app' : (last.endsWith('_app') ? last : '${last}_app'),
    ].join('.');
  }

  static const _keywords = {
    'abstract', 'assert', 'boolean', 'break', 'byte', 'case', 'catch', 'char', 'class', 'const', 'continue', //
    'default', 'do', 'double', 'else', 'enum', 'extends', 'false', 'final', 'finally', 'float', 'for', 'goto', 'if',
    'implements', 'import', 'in', 'instanceof', 'int', 'interface', 'is', 'long', 'native', 'new', 'null', 'package',
    'private', 'protected', 'public', 'return', 'short', 'static', 'strictfp', 'super', 'switch', 'synchronized', 'this',
    'throw', 'throws', 'transient', 'true', 'try', 'void', 'volatile', 'while',
    // Kotlin's, which the Android activity is written in
    'as', 'fun', 'object', 'typealias', 'typeof', 'val', 'var', 'when',
  };

  /// The manifest's largest PNG for [purpose] (`any` or `maskable`), or null.
  String? icon(String purpose) {
    final build = buildDir;
    if (build == null) return null;
    String? best;
    var bestSize = 0;
    final icons = _manifest['icons'];
    for (final icon in icons is List ? icons.whereType<Map>() : const <Map>[]) {
      final purposes = (_text(icon['purpose']) ?? 'any').split(' ');
      final src = _text(icon['src']);
      if (src == null || !purposes.contains(purpose)) continue;
      final file = _inside(build, _manifestDir, src);
      final size = file == null ? null : pngSize(file);
      if (size != null && size > bestSize) {
        best = file;
        bestSize = size;
      }
    }
    return best;
  }
}

/// The width of a PNG, or null when [file] is not one.
int? pngSize(String file) {
  final f = File(file);
  if (!f.existsSync() || f.lengthSync() < 24) return null;
  final open = f.openSync();
  try {
    final head = open.readSync(24);
    const signature = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
    for (var i = 0; i < 8; i++) {
      if (head[i] != signature[i]) return null;
    }
    return head[16] << 24 | head[17] << 16 | head[18] << 8 | head[19];
  } finally {
    open.closeSync();
  }
}
