import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'config.dart';
import 'icons.dart';
import 'patch.dart';

// What `flutter create` makes for iOS and macOS, made the app's own.

/// In a property list, where Xcode also expands `$(NAME)`.
String _text(String s) => s.replaceAll(RegExp(r'[\x00-\x1f]'), ' ').replaceAll(r'$(', r'$ (').replaceAll(r'${', r'$ {').replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

/// The page is http, on loopback: App Transport Security refuses http unless told.
const _ats = '''
	<key>NSAppTransportSecurity</key>
	<dict>
		<key>NSAllowsLocalNetworking</key>
		<true/>
	</dict>
''';

void _patchPlist(String file, Map<String, String> values) {
  var s = File(file).readAsStringSync();
  values.forEach((key, value) {
    s = s.replaceFirst(RegExp('\t<key>$key</key>\n\t<string>[^<]*</string>\n'), '');
    s = s.replaceFirst('<dict>\n', '<dict>\n\t<key>$key</key>\n\t<string>${_text(value)}</string>\n');
  });
  File(file).writeAsStringSync(s.replaceFirst('<dict>\n', '<dict>\n$_ats'));
}

void patchIos(PagurusConfig cfg, String work) {
  final runner = p.join(work, 'ios', 'Runner');
  _patchPlist(p.join(runner, 'Info.plist'), {'CFBundleDisplayName': cfg.name, 'CFBundleName': cfg.name});
  patchFile(
    p.join(work, 'ios', 'Runner.xcodeproj', 'project.pbxproj'),
    RegExp(r'PRODUCT_BUNDLE_IDENTIFIER = [^;]*?(?=(\.RunnerTests)?;)'),
    'PRODUCT_BUNDLE_IDENTIFIER = "${cfg.appleId}"',
    all: true,
  );
  // (the tests' target, which nothing builds: its id only has to stay valid)
  patchFile(p.join(work, 'ios', 'Runner.xcodeproj', 'project.pbxproj'), '"${cfg.appleId}".RunnerTests', '"${cfg.appleId}.RunnerTests"', all: true);

  final color = cfg.color;
  if (color != null) {
    final c = int.parse(color.substring(1), radix: 16);
    String part(int v) => ((v & 255) / 255).toStringAsFixed(4);
    patchFile(
      p.join(runner, 'Base.lproj', 'LaunchScreen.storyboard'),
      '<color key="backgroundColor" red="1" green="1" blue="1"',
      '<color key="backgroundColor" red="${part(c >> 16)}" green="${part(c >> 8)}" blue="${part(c)}"',
    );
  }

  final icon = iconImage(cfg, cropped: true);
  if (icon != null) {
    // one size, the system scales it
    final set = Directory(p.join(runner, 'Assets.xcassets', 'AppIcon.appiconset'))..deleteSync(recursive: true);
    set.createSync();
    File(p.join(set.path, 'icon.png')).writeAsBytesSync(iconPng(icon, 1024));
    File(p.join(set.path, 'Contents.json')).writeAsStringSync(jsonEncode({
      'images': [
        {'filename': 'icon.png', 'idiom': 'universal', 'platform': 'ios', 'size': '1024x1024'},
      ],
      'info': {'version': 1, 'author': 'pagurus'},
    }));
  }
}

void patchMacos(PagurusConfig cfg, String work) {
  final runner = p.join(work, 'macos', 'Runner');
  // (PRODUCT_NAME, the executable's, stays a plain word)
  _patchPlist(p.join(runner, 'Info.plist'), {'CFBundleDisplayName': cfg.name, 'CFBundleName': cfg.name});
  patchFile(p.join(runner, 'Configs', 'AppInfo.xcconfig'), RegExp('PRODUCT_BUNDLE_IDENTIFIER = .*'),
      'PRODUCT_BUNDLE_IDENTIFIER = ${cfg.appleId}');

  // The sandbox (the App Store requires it) refuses even loopback sockets
  // unless told: the shell serves the page, and the page is a client of it.
  for (final name in ['Release', 'DebugProfile']) {
    final file = p.join(runner, '$name.entitlements');
    final has = File(file).readAsStringSync();
    patchFile(file, '<dict>\n', [
      '<dict>\n',
      for (final key in ['com.apple.security.network.server', 'com.apple.security.network.client'])
        if (!has.contains(key)) '\t<key>$key</key>\n\t<true/>\n',
    ].join());
  }

  // the size it opens at on the other desktops
  patchFile(p.join(runner, 'MainFlutterWindow.swift'), '    self.setFrame(windowFrame, display: true)\n',
      '    self.setFrame(windowFrame, display: true)\n    self.setContentSize(NSSize(width: 1280, height: 720))\n    self.center()\n');

  final icon = iconImage(cfg, cropped: false);
  if (icon != null) {
    final set = p.join(runner, 'Assets.xcassets', 'AppIcon.appiconset');
    for (final f in Directory(set).listSync().whereType<File>()) {
      final size = int.tryParse(RegExp(r'_(\d+)\.png$').firstMatch(f.path)?[1] ?? '');
      if (size != null) f.writeAsBytesSync(iconPng(icon, size));
    }
  }
}
