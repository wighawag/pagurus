import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'src/config.dart';
import 'src/generate.dart';
import 'src/proc.dart';
import 'src/windows.dart';

export 'src/apple.dart';
export 'src/config.dart';
export 'src/detect.dart';
export 'src/generate.dart';
export 'src/proc.dart';
export 'src/windows.dart';

void say(String m) => stdout.writeln('pagurus: $m');

const _androidTargets = {
  'arm64-v8a': 'android-arm64',
  'armeabi-v7a': 'android-arm',
  'x86_64': 'android-x64',
};

/// Builds the app for [platform]; returns the artifact (the Linux bundle
/// directory, the APK, the .app) copied under `dist/` beside the config.
/// [simulator]: for the iOS simulator, a debug build (Flutter has no other).
Future<String> build(PagurusConfig cfg, String platform, {bool simulator = false}) async {
  if (!canBuild(platform)) {
    final needs = switch (platform) {'macos' || 'ios' => 'a Mac', 'windows' => 'Windows', _ => 'Linux'};
    throw ConfigError('only $needs can build for $platform. A GitHub Actions runner can be that machine: see "Platforms" in the README of pagurus');
  }
  say('${cfg.name}, from ${p.relative(cfg.webDir)}');
  if (cfg.idWasDerived) {
    say('app id ${cfg.id}: nobody chose it, so it is only for trying the app. A release needs "appId" in web-config.json (or "id" in pagurus.json)');
  }
  final work = await generate(cfg, platform, log: say);
  final dist = Directory(cfg.outDir);
  if (!dist.existsSync()) {
    dist.createSync(recursive: true);
    // no .gitignore of the app has to know about it
    File(p.join(dist.path, '.gitignore')).writeAsStringSync('*\n');
  }
  final version = cfg.version.split('+').first;
  switch (platform) {
    case 'linux':
      await run('flutter', ['build', 'linux', '--release'], cwd: work);
      final arch = _hostArch();
      final bundle = p.join(work, 'build', 'linux', arch, 'release', 'bundle');
      final name = '${cfg.projectName}-linux-$arch';
      final out = p.join(dist.path, name);
      if (Directory(out).existsSync()) Directory(out).deleteSync(recursive: true);
      await run('cp', ['-r', bundle, out]);
      final tarball = p.join(dist.path, '${cfg.projectName}-$version-linux-$arch.tar.gz');
      await run('tar', ['-czf', tarball, '-C', dist.path, name]);
      say('built $out (run ./${cfg.projectName} there) and $tarball');
      return out;
    case 'android':
      final targets = cfg.androidAbis.map((a) {
        final t = _androidTargets[a];
        if (t == null) throw ConfigError('android.abis: unknown ABI $a (one of ${_androidTargets.keys.join(', ')})');
        return t;
      }).join(',');
      await run('flutter', ['build', 'apk', '--release', '--target-platform', targets], cwd: work);
      final apk = p.join(work, 'build', 'app', 'outputs', 'flutter-apk', 'app-release.apk');
      final out = p.join(dist.path, '${cfg.projectName}-$version.apk');
      File(apk).copySync(out);
      final signed = cfg.androidSigning == null ? 'signed with the debug key, for sideloading' : 'signed with ${cfg.androidSigning!.storeFile}';
      say('built $out (${(File(out).lengthSync() / 1e6).toStringAsFixed(1)} MB, $signed)');
      await _assetLinks(cfg, out, dist.path);
      return out;
    case 'windows':
      await run('flutter', ['build', 'windows', '--release'], cwd: work);
      final arch = _hostArch();
      final name = '${cfg.projectName}-windows-$arch';
      final out = p.join(dist.path, name);
      copyFolder(p.join(work, 'build', 'windows', arch, 'runner', 'Release'), out);
      final zip = p.join(dist.path, '${cfg.projectName}-$version-windows-$arch.zip');
      final encoder = ZipFileEncoder()..create(zip);
      await encoder.addDirectory(Directory(out));
      await encoder.close();
      say('built $out (run ${cfg.projectName}.exe there) and $zip (not signed: Windows warns when it was downloaded)');
      return out;
    case 'macos':
      await run('flutter', ['build', 'macos', '--release'], cwd: work);
      final out = await _copyApp(p.join(work, 'build', 'macos', 'Build', 'Products', 'Release', '${cfg.projectName}.app'), dist.path, cfg);
      final zip = p.join(dist.path, '${cfg.projectName}-$version-macos.zip');
      // (ditto keeps the links and attributes the signature covers)
      await run('ditto', ['-c', '-k', '--keepParent', out, zip]);
      say('built $out and $zip (not signed by an Apple developer: macOS warns when it was downloaded)');
      return out;
    case 'ios':
      if (simulator) {
        await run('flutter', ['build', 'ios', '--simulator', '--debug'], cwd: work);
        final out = await _copyApp(p.join(work, 'build', 'ios', 'iphonesimulator', 'Runner.app'), p.join(dist.path, 'ios-simulator'), cfg);
        say('built $out, for the simulator');
        return out;
      }
      await run('flutter', ['build', 'ios', '--release', '--no-codesign'], cwd: work);
      final payload = Directory(p.join(dist.path, 'ios', 'Payload'));
      if (payload.existsSync()) payload.deleteSync(recursive: true);
      payload.createSync(recursive: true);
      await run('ditto', [p.join(work, 'build', 'ios', 'iphoneos', 'Runner.app'), p.join(payload.path, 'Runner.app')]);
      final out = p.join(dist.path, '${cfg.projectName}-$version-unsigned.ipa');
      await run('ditto', ['-c', '-k', '--keepParent', payload.path, out]);
      payload.parent.deleteSync(recursive: true);
      say('built $out (not signed: an iPhone installs it only once it is)');
      return out;
  }
  throw ConfigError('unknown platform $platform');
}

/// Copies a built .app into [dir] under the app's own name, which is what the
/// Finder shows. The signature does not cover the folder's name.
Future<String> _copyApp(String app, String dir, PagurusConfig cfg) async {
  final name = cfg.name.replaceAll(RegExp(r'[/:\\\x00-\x1f]'), '-').replaceAll(RegExp(r'^\.+'), '');
  final out = p.join(dir, '${name.isEmpty ? cfg.projectName : name}.app');
  if (Directory(out).existsSync()) Directory(out).deleteSync(recursive: true);
  await run('ditto', [app, out]);
  return out;
}

/// An app link opens the app only if the website names it: writes what the
/// website must serve, since it needs the certificate this build was signed with.
Future<void> _assetLinks(PagurusConfig cfg, String apk, String dist) async {
  if (cfg.androidAppLinks.isEmpty) return;
  final hosts = {for (final l in cfg.androidAppLinks) l.host};
  final certs = await _certificateOf(apk);
  if (certs == null) {
    say('app links: ${hosts.join(', ')} must serve /.well-known/assetlinks.json naming ${cfg.id} and its signing certificate');
    return;
  }
  final file = File(p.join(dist, 'assetlinks.json'));
  file.writeAsStringSync('${const JsonEncoder.withIndent('\t').convert([
        {
          'relation': ['delegate_permission/common.handle_all_urls'],
          'target': {'namespace': 'android_app', 'package_name': cfg.id, 'sha256_cert_fingerprints': [certs]},
        }
      ])}\n');
  say('app links: signing in needs ${hosts.map((h) => 'https://$h/.well-known/assetlinks.json').join(', ')} to be ${file.path}');
}

Future<String?> _certificateOf(String apk) async {
  final sdk = Platform.environment['ANDROID_HOME'];
  final tools = Directory(p.join(sdk ?? '', 'build-tools'));
  if (sdk == null || !tools.existsSync()) return null;
  final versions = tools.listSync().map((d) => d.path).toList()..sort();
  final out = await capture(p.join(versions.last, 'apksigner'), ['verify', '--print-certs', apk]);
  final hex = RegExp('SHA-256 digest: ([0-9a-f]{64})').firstMatch(out ?? '')?[1];
  if (hex == null) return null;
  return [for (var i = 0; i < 64; i += 2) hex.substring(i, i + 2).toUpperCase()].join(':');
}

/// Runs what [build] produced: the Linux, macOS or Windows binary in the foreground, the
/// APK installed and started on the attached Android device, or the app in the
/// iOS simulator that is open.
Future<void> launch(PagurusConfig cfg, String platform, String artifact) async {
  switch (platform) {
    case 'linux':
      say('running ${cfg.name} (close the window or Ctrl-C to stop)');
      final proc = await Process.start(p.join(artifact, cfg.projectName), [], mode: ProcessStartMode.inheritStdio);
      exitCode = await proc.exitCode;
    case 'windows':
      say('running ${cfg.name} (close the window or Ctrl-C to stop)');
      final proc = await Process.start(p.join(artifact, '${cfg.projectName}.exe'), [], mode: ProcessStartMode.inheritStdio);
      exitCode = await proc.exitCode;
    case 'macos':
      say('running ${cfg.name} (close the window or Ctrl-C to stop)');
      final proc = await Process.start(p.join(artifact, 'Contents', 'MacOS', cfg.projectName), [], mode: ProcessStartMode.inheritStdio);
      exitCode = await proc.exitCode;
    case 'ios':
      if (!(await capture('xcrun', ['simctl', 'list', 'devices', 'booted']) ?? '').contains('(Booted)')) {
        throw ConfigError('no iOS simulator is open: start one (open -a Simulator), then run this again');
      }
      await run('xcrun', ['simctl', 'install', 'booted', artifact]);
      await run('xcrun', ['simctl', 'launch', 'booted', cfg.appleId]);
      say('started ${cfg.appleId} in the simulator');
    case 'android':
      await run('adb', ['install', '-r', artifact]);
      await run('adb', ['shell', 'am', 'start', '-n', '${cfg.id}/.MainActivity']);
      say('started ${cfg.id} on the device (adb logcat -s flutter shows the shell and the page console)');
  }
}

String _hostArch() {
  final m = Platform.version.toLowerCase();
  return m.contains('arm64') ? 'arm64' : 'x64';
}

Future<bool> doctor() async {
  var ok = true;
  Future<void> check(String what, Future<String?> probe, {String? fix, bool required = true}) async {
    final r = await probe;
    if (r == null) {
      if (required) ok = false;
      stdout.writeln('${required ? '✗' : '-'} $what${fix == null ? '' : ': $fix'}');
    } else {
      stdout.writeln('✓ $what: ${r.split('\n').first}');
    }
  }

  stdout.writeln('pagurus $toolVersion, home ${pagurusHome()}');
  await check('flutter', capture('flutter', ['--version']), fix: 'nix-shell shell.nix (in the pagurus repo), or install Flutter >= 3.38');
  await check('cargo (modules with Rust code)', capture('cargo', ['--version']), fix: 'install Rust (rustup)');
  final targets = await capture('rustup', ['target', 'list', '--installed']);
  await check(
    'Rust target aarch64-linux-android (Android builds)',
    Future.value(targets != null && targets.contains('aarch64-linux-android') ? 'installed' : null),
    fix: 'rustup target add aarch64-linux-android',
    required: false,
  );
  if (Platform.isMacOS) await check('Xcode (macOS and iOS builds)', capture('xcodebuild', ['-version']), fix: 'install it from the App Store', required: false);
  await check('Android SDK (ANDROID_HOME)', Future.value(Platform.environment['ANDROID_HOME']), required: false);
  await check('adb (pagurus run android)', capture('adb', ['version']), required: false);
  await check(
    'WebKitGTK 4.1 (Linux builds)',
    capture('pkg-config', ['--modversion', 'webkit2gtk-4.1']),
    fix: 'nix-shell shell.nix, or your distribution\'s libwebkit2gtk-4.1-dev',
    required: false,
  );
  return ok;
}
