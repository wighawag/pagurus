// pagurus: package a built web app as a Flutter app (a WebView on a loopback
// origin) with optional native modules. See README.md.
import 'dart:io';

import 'package:pagurus_cli/pagurus_cli.dart';

const usage = '''
pagurus $toolVersion: package a web app as a desktop and mobile app with native modules

usage: pagurus <command> [platform] [--config pagurus.json]

commands:
  build linux|android   build the app (dist/ beside the config)
  run linux|android     build, then run it (Linux: here; Android: install on the attached device and start)
  generate linux|android  only write the Flutter project (.pagurus/app), to inspect or open in an IDE
  doctor                check the toolchain
''';

Future<void> main(List<String> args) async {
  String config = 'pagurus.json';
  final rest = <String>[];
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--config' && i + 1 < args.length) {
      config = args[++i];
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
        if (rest.length < 2 || !const ['linux', 'android'].contains(rest[1])) {
          stderr.writeln('pagurus ${rest[0]}: which platform? linux or android');
          exit(2);
        }
        final cfg = PagurusConfig.load(config);
        if (!cfg.platforms.contains(rest[1])) {
          throw ConfigError('${cfg.file} does not list ${rest[1]} in "platforms"');
        }
        if (rest[0] == 'generate') {
          final work = await generate(cfg, rest[1], log: say);
          say('Flutter project: $work');
          return;
        }
        final out = await build(cfg, rest[1]);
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
