import 'dart:io';

import 'config.dart';

/// Replaces the first [from] in a file that `flutter create` made (every one,
/// with [all]), and fails when this Flutter's template no longer has it: an app
/// without its loopback permission, say, would only show a blank page.
void patchFile(String file, Pattern from, String to, {bool all = false}) {
  final f = File(file);
  final s = f.readAsStringSync();
  if (!s.contains(from)) throw ConfigError('$file of this Flutter is not the one pagurus knows how to patch (no $from)');
  f.writeAsStringSync(all ? s.replaceAll(from, to) : s.replaceFirst(from, to));
}

/// Flutter on Windows writes its templates with CRLF, which no pattern expects.
void normalizeLineEndings(String dir) {
  for (final f in Directory(dir).listSync(recursive: true).whereType<File>()) {
    if (f.path.endsWith('.bat')) continue;
    final bytes = f.readAsBytesSync();
    if (bytes.contains(0) || !bytes.contains(13)) continue;
    f.writeAsBytesSync([
      for (var i = 0; i < bytes.length; i++)
        if (bytes[i] != 13 || i + 1 == bytes.length || bytes[i + 1] != 10) bytes[i],
    ]);
  }
}
