import 'dart:convert';
import 'dart:io';

class ProcError implements Exception {
  ProcError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Flutter is a batch file on Windows, which only a shell runs.
bool _isScript(String exe) => Platform.isWindows && exe == 'flutter';

/// Runs a command, streaming its output (or, when [quiet], showing it only if
/// it fails). Throws [ProcError] on a non-zero exit.
Future<void> run(String exe, List<String> args, {String? cwd, bool quiet = false, Map<String, String>? env}) async {
  final proc = await Process.start(exe, args, workingDirectory: cwd, environment: env, runInShell: _isScript(exe));
  final captured = StringBuffer();
  // (forEach, not listen + asFuture: asFuture on a stream that is already
  // done never completes, and the VM then exits 0 with nothing left to run)
  // (a Windows compiler may write in the system's code page)
  const text = Utf8Decoder(allowMalformed: true);
  final out = proc.stdout.transform(text).forEach((s) => quiet ? captured.write(s) : stdout.write(s));
  final err = proc.stderr.transform(text).forEach((s) => quiet ? captured.write(s) : stderr.write(s));
  final code = await proc.exitCode;
  await out;
  await err;
  if (code != 0) {
    if (quiet) stderr.write(captured);
    throw ProcError('`$exe ${args.join(' ')}` failed with exit code $code');
  }
}

/// Runs a command and returns its stdout, or null if it cannot run or fails.
Future<String?> capture(String exe, List<String> args) async {
  try {
    final r = await Process.run(exe, args, runInShell: _isScript(exe));
    return r.exitCode == 0 ? (r.stdout as String).trim() : null;
  } on ProcessException {
    return null;
  }
}
