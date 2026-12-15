// Builds the Rust node (rust/) with cargo for the target Flutter asks for, and
// hands the library to Flutter as a code asset: Flutter bundles it (the Linux
// bundle's lib/, the APK's jniLibs) and `@Native` functions in
// lib/src/native.dart bind to it. No CMake or jniLibs plumbing in the app.
//
// Needs cargo on PATH with the target's standard library installed
// (`rustup target add aarch64-linux-android` for Android arm64). For Android
// the NDK's clang wrappers (from the compiler Flutter passes) link the library
// and compile SQLite's C (rusqlite's `bundled` feature).
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

const libName = 'pagurus_evm_node';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final code = input.config.code;
    final os = code.targetOS;
    final arch = code.targetArchitecture;
    final triple = rustTriple(os, arch);
    final crate = input.packageRoot.resolve('rust/');
    final targetDir = input.outputDirectoryShared.resolve('cargo-target/');

    final env = <String, String>{};
    if (os == OS.android) {
      final cc = code.cCompiler;
      if (cc == null) throw StateError('no C compiler (the Android NDK) was given to the build hook');
      final bin = File.fromUri(cc.compiler).parent.path;
      final api = code.android.targetNdkApi;
      final clangTriple = switch (arch) {
        Architecture.arm64 => 'aarch64-linux-android',
        Architecture.arm => 'armv7a-linux-androideabi',
        Architecture.x64 => 'x86_64-linux-android',
        Architecture.ia32 => 'i686-linux-android',
        _ => throw UnsupportedError('android $arch'),
      };
      final wrapper = '$bin/$clangTriple$api-clang';
      final key = triple.replaceAll('-', '_');
      env['CARGO_TARGET_${key.toUpperCase()}_LINKER'] = wrapper;
      env['CC_$key'] = wrapper;
      env['AR_$key'] = '$bin/llvm-ar';
    }

    final result = await Process.run(
      'cargo',
      [
        'build',
        '--release',
        '--lib',
        '--target',
        triple,
        '--manifest-path',
        File.fromUri(crate.resolve('Cargo.toml')).path,
        '--target-dir',
        Directory.fromUri(targetDir).path,
      ],
      environment: env,
    );
    if (result.exitCode != 0) {
      throw ProcessException(
        'cargo',
        ['build', '--target', triple],
        'cargo failed for $triple (is the target installed? `rustup target add $triple`)\n'
            '${result.stdout}\n${result.stderr}',
        result.exitCode,
      );
    }

    final file = targetDir.resolve('$triple/release/${os.dylibFileName(libName)}');
    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: 'src/native.dart',
        linkMode: DynamicLoadingBundled(),
        file: file,
      ),
    );

    // rebuild when the crate changes
    output.dependencies.add(crate.resolve('Cargo.toml'));
    output.dependencies.add(crate.resolve('Cargo.lock'));
    for (final f in Directory.fromUri(crate.resolve('src/')).listSync(recursive: true)) {
      if (f is File) output.dependencies.add(f.uri);
    }
  });
}

String rustTriple(OS os, Architecture arch) => switch ((os, arch)) {
      (OS.linux, Architecture.x64) => 'x86_64-unknown-linux-gnu',
      (OS.linux, Architecture.arm64) => 'aarch64-unknown-linux-gnu',
      (OS.android, Architecture.arm64) => 'aarch64-linux-android',
      (OS.android, Architecture.arm) => 'armv7-linux-androideabi',
      (OS.android, Architecture.x64) => 'x86_64-linux-android',
      (OS.android, Architecture.ia32) => 'i686-linux-android',
      (OS.macOS, Architecture.arm64) => 'aarch64-apple-darwin',
      (OS.macOS, Architecture.x64) => 'x86_64-apple-darwin',
      (OS.windows, Architecture.x64) => 'x86_64-pc-windows-msvc',
      (OS.windows, Architecture.arm64) => 'aarch64-pc-windows-msvc',
      _ => throw UnsupportedError('pagurus_evm_chain: no Rust target for $os $arch yet'),
    };
