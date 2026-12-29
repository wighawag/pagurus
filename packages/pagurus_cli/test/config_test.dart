import 'dart:convert';
import 'dart:io';

import 'package:pagurus_cli/pagurus_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late String dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('pagurus_cli_test').path);
  tearDown(() => Directory(dir).deleteSync(recursive: true));

  void file(String path, Object content) {
    final f = File(p.join(dir, path))..parent.createSync(recursive: true);
    content is List<int> ? f.writeAsBytesSync(content) : f.writeAsStringSync(content is String ? content : jsonEncode(content));
  }

  List<int> png(int size) => [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, size >> 8, size & 255, 0, 0, size >> 8, size & 255];
  PagurusConfig load() => PagurusConfig.load(p.join(dir, 'pagurus.json'), optional: true);

  /// The shape of the SvelteKit templates: a repository with the app in web/.
  void template({Map<String, Object?> config = const {}}) {
    file('web/src/web-config.json', {'name': 'My Game', 'themeColor': '#123456', 'canonicalURL': 'https://my-game.org', ...config});
    file('web/build/index.html', '<link rel="icon" href="./pwa/x.svg"/><link rel="manifest" href="./pwa/manifest.webmanifest"/>');
    file('web/build/404.html', '');
    file('web/build/pwa/manifest.webmanifest', {
      'name': 'From the manifest',
      'icons': [
        {'src': 'small.png', 'purpose': 'any'},
        {'src': 'big.png'},
        {'src': 'mask.png', 'purpose': 'maskable'},
        {'src': '../../../outside.png', 'purpose': 'any'},
        {'src': 'missing.png', 'purpose': 'any'},
      ],
    });
    file('web/build/pwa/small.png', png(192));
    file('web/build/pwa/big.png', png(512));
    file('web/build/pwa/mask.png', png(512));
    file('outside.png', png(1024));
  }

  test('a template needs no config, from its root or from web/', () {
    template();
    for (final from in ['', 'web']) {
      final cfg = PagurusConfig.load(p.join(dir, from, 'pagurus.json'), optional: true);
      expect(cfg.name, 'My Game');
      expect(cfg.color, '#123456');
      expect(cfg.webDir, p.join(dir, 'web', 'build'));
      expect(cfg.fallback, '404.html');
      expect(p.basename(cfg.icon!), 'big.png');
      expect(p.basename(cfg.maskableIcon!), 'mask.png');
      expect(cfg.id, 'org.my_game_app');
      expect(cfg.idWasDerived, isTrue);
      expect(cfg.androidAppLinks, isEmpty);
    }
  });

  test('any installable web app: its manifest says the rest', () {
    file('dist/index.html', "<LINK href='/m.json' rel='manifest'>");
    file('dist/m.json', {'short_name': 'Tiny', 'background_color': '#abc'});
    final cfg = load();
    expect([cfg.name, cfg.color, cfg.fallback, cfg.id, cfg.icon], ['Tiny', '#aabbcc', 'index.html', 'dev.pagurus.tiny_app', null]);
    expect(cfg.outDir, p.join(dir, 'dist-app'));
    file('pagurus.json', {'web': {'dir': 'dist'}});
    expect(PagurusConfig.load('$dir/./pagurus.json').outDir, p.join(dir, 'dist-app'));
    file('dist/m.json', {'name': 'Odd', 'icons': 'none'});
    expect(load().icon, isNull);
    file('dist/m.json', {'name': 'Odd', 'icons': [1, {'src': 2, 'purpose': 3}]});
    expect(load().icon, isNull);
  });

  test('what notifications need: the website and an icon that is a shape', () {
    template();
    expect([load().website, load().monochromeIcon], ['https://my-game.org', null]);
    file('dist/index.html', '<link rel="manifest" href="m.json">');
    file('dist/m.json', {'name': 'Tiny', 'icons': [{'src': 'mono.png', 'purpose': 'monochrome'}]});
    file('dist/mono.png', png(96));
    file('pagurus.json', {'web': {'dir': 'dist'}, 'website': 'https://game.example.com'});
    expect([load().website, p.basename(load().monochromeIcon!), load().icon], ['https://game.example.com', 'mono.png', null]);
    for (final bad in ['http://game.example.com', 'https://game.example.com/', 'https://game.example.com/x', 'https://game.example.com:8080', 'game.example.com']) {
      file('pagurus.json', {'web': {'dir': 'dist'}, 'website': bad});
      expect(load, throwsA(isA<ConfigError>()), reason: bad);
    }
  });

  test('pagurus.json wins over what the web app says', () {
    template(config: {'appId': 'org.my_game.app'});
    expect([load().id, load().idWasDerived], ['org.my_game.app', false]);
    file('pagurus.json', {
      'id': 'com.me.game',
      'name': 'Other',
      'icon': 'outside.png',
      'web': {'dir': 'web/build', 'fallback': null},
      'android': {'appLinks': <String>[]},
    });
    file('web/build/_etherplay_accounts.html', '');
    final cfg = load();
    expect([cfg.id, cfg.name, cfg.fallback, p.basename(cfg.icon!), cfg.maskableIcon], ['com.me.game', 'Other', null, 'outside.png', null]);
    expect(cfg.androidAppLinks, isEmpty);
  });

  test('the sign-in link: only with the page, and only for a public website', () {
    template();
    file('web/build/_etherplay_accounts.html', '');
    expect('${load().androidAppLinks.single}', 'https://my-game.org/_etherplay_accounts.html');
    for (final url in ['https://localhost', 'http://my-game.org', 'https://my-game.org/sub/', 'https://my-game.org:8443', 'https://game.example', 'https://10.0.0.1', '']) {
      template(config: {'canonicalURL': url});
      expect(load().androidAppLinks, isEmpty, reason: url);
      expect(load().id, 'dev.pagurus.my_game_app', reason: url);
    }
  });

  test('what a name and an id become on Apple systems and Windows', () {
    file('dist/index.html', '');
    file('pagurus.json', {'id': 'org.my_game.in_.the_app_', 'name': 'x'});
    expect(load().appleId, 'org.my-game.in.the-app');
    expect(cppWide('A "b" \\ é 🐚\n'), r'A \"b\" \\ \u00e9 \U0001f41a');
  });

  test('a derived id is always a valid one', () {
    for (final (url, id) in [
      ('https://2048.com', 'com.a2048_app'),
      ('https://in.new', 'new_.in_app'),
      ('https://mygame.fun', 'fun_.mygame_app'),
      ('https://play.my-game.co.uk', 'uk.co.my_game.play_app'),
    ]) {
      template(config: {'canonicalURL': url});
      expect(load().id, id);
    }
    template(config: {'canonicalURL': '', 'name': '日本'});
    expect(load().id, 'dev.pagurus.web_app');
  });

  test('a release needs an id somebody chose', () {
    const signing = {'signing': {'storeFile': 'k.jks', 'keyAlias': 'a'}};
    template();
    file('pagurus.json', {'android': signing});
    expect(load, throwsA(isA<ConfigError>().having((e) => e.message, 'message', contains('"appId"'))));
    // those of the documentation, and the one a trial build prints
    for (final id in ['com.example.game', 'org.example', 'dev.pagurus.my_game_app']) {
      template(config: {'appId': id});
      expect(load, throwsA(isA<ConfigError>()), reason: id);
    }
    template(config: {'appId': 'org.my_game.app'});
    expect(load().id, 'org.my_game.app');
  });

  test('refused with a reason: no build, no name, a bad id, app links that could not work', () {
    expect(load, throwsA(isA<ConfigError>().having((e) => e.message, 'message', contains('build the web app first'))));
    file('dist/index.html', '');
    expect(load, throwsA(isA<ConfigError>().having((e) => e.message, 'message', contains('no name'))));
    file('pagurus.json', {'name': 'x', 'id': 'Nope'});
    expect(load, throwsA(isA<ConfigError>()));
    for (final link in ['http://a.org/x', 'https://a.org', 'https://a.org:1/x', 'https://a.org/x?y', 'https://a.org/%41', 'https://*.a.org/x', 'https://a.org/é']) {
      file('pagurus.json', {'name': 'x', 'android': {'appLinks': [link]}});
      expect(load, throwsA(isA<ConfigError>()), reason: link);
    }
  });

  test('the version is the npm package\'s', () {
    final root = p.normalize(p.join(Directory.current.path, '..', '..'));
    expect((jsonDecode(File(p.join(root, 'package.json')).readAsStringSync()) as Map)['version'], toolVersion);
    expect(File(p.join(root, 'packages/pagurus_runtime/lib/pagurus_runtime.dart')).readAsStringSync(), contains("pagurusVersion = '$toolVersion'"));
  });
}
