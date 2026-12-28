// pagurus: package a built web app as a Flutter app (a WebView on a loopback
// origin) with optional native modules. See README.md.
import 'dart:io';

import 'package:pagurus_cli/pagurus_cli.dart';
import 'package:path/path.dart' as p;

const usage = '''
pagurus $toolVersion: package a web app as a desktop and mobile app with native modules

Run it where the web app is, or its repository, once the web app is built. The name,
icon and colour are the web app's own; a pagurus.json says the rest, if anything.

usage: pagurus <command> [platform] [--config pagurus.json]

commands:
  build <platform>      build the app (dist/ beside the config)
                        ios: an unsigned .ipa; with --simulator, an app for the simulator
  run <platform>        build, then run it (Linux, macOS and Windows: here; Android: install on the attached
                        device and start; iOS: in the open simulator)
  generate <platform>   only write the Flutter project (.pagurus/app), to inspect or open in an IDE
  doctor                check the toolchain

platforms: linux, android, on a Mac macos and ios, on Windows windows
''';

Future<void> main(List<String> args) async {
  String? config;
  final rest = <String>[];
  var simulator = false;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--config' && i + 1 < args.length) {
      config = args[++i];
    } else if (args[i] == '--simulator') {
      simulator = true;
    } else if (args[i] == '-h' || args[i] == '--help') {
      stdout.write(usage);
      return;
    } else {
      rest.add(args[i]);
    }
  }
  if (rest.isEmpty) {
    stdout.write(usage);
    exit(2);
  }
  try {
    switch (rest[0]) {
      case 'doctor':
        exit(await doctor() ? 0 : 1);
      case 'build' || 'run' || 'generate':
        if (rest.length < 2 || !allPlatforms.contains(rest[1])) {
          stderr.writeln('pagurus ${rest[0]}: which platform? one of ${allPlatforms.join(', ')}');
          exit(2);
        }
        final file = config ?? 'pagurus.json';
        final optional = config == null;
        final webBuild = PagurusConfig.webBuildOf(file, optional: optional);
        if (webBuild != null && rest[0] != 'generate') {
          say('web build: $webBuild');
          await run(Platform.isWindows ? 'cmd' : 'sh', [Platform.isWindows ? '/c' : '-c', webBuild], cwd: p.dirname(p.absolute(file)));
        }
        final cfg = PagurusConfig.load(file, optional: optional);
        if (!cfg.platforms.contains(rest[1])) {
          throw ConfigError('${cfg.file} does not list ${rest[1]} in "platforms"');
        }
        if (rest[0] == 'generate') {
          final work = await generate(cfg, rest[1], log: say);
          say('Flutter project: $work');
          return;
        }
        final out = await build(cfg, rest[1], simulator: simulator || (rest[0] == 'run' && rest[1] == 'ios'));
        if (rest[0] == 'run') await launch(cfg, rest[1], out);
      default:
        stderr.writeln('unknown command ${rest[0]}\n');
        stdout.write(usage);
        exit(2);
    }
  } on ConfigError catch (e) {
    stderr.writeln('pagurus: $e');
    exit(1);
  } on ProcError catch (e) {
    stderr.writeln('pagurus: $e');
    exit(1);
  }
}
