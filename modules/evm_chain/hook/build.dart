// Builds the Rust node (rust/) with cargo for the target Flutter asks for, and
// hands the library to Flutter as a code asset: Flutter bundles it (the Linux
// bundle's lib/, the APK's jniLibs) and `@Native` functions in
// lib/src/native.dart bind to it. No CMake or jniLibs plumbing in the app.
//
// Needs cargo on PATH with the target's standard library installed
// (`rustup target add aarch64-linux-android` for Android arm64; for macOS both
// aarch64-apple-darwin and x86_64-apple-darwin, for iOS aarch64-apple-ios and
// for the simulator aarch64-apple-ios-sim and x86_64-apple-ios). For Android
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
    final triple = os == OS.iOS && code.iOS.targetSdk == IOSSdk.iPhoneSimulator
        ? (arch == Architecture.arm64 ? 'aarch64-apple-ios-sim' : 'x86_64-apple-ios')
        : rustTriple(os, arch);
    final crate = input.packageRoot.resolve('rust/');
    // (Windows' linker opens no path over 260 characters, and cargo's are long)
    final targetDir = os == OS.windows
        ? Directory.systemTemp.uri.resolve('pagurus-evm/${_short('${input.outputDirectoryShared}')}/')
        : input.outputDirectoryShared.resolve('cargo-target/');
    // (cargo makes it by a rename, which Windows refused once in three builds)
    Directory.fromUri(targetDir).createSync(recursive: true);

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

    if (os == OS.iOS || os == OS.macOS) {
      // Flutter rewrites the library's own name after the build, which needs room
      env['CARGO_TARGET_${triple.replaceAll('-', '_').toUpperCase()}_RUSTFLAGS'] = '-C link-arg=-Wl,-headerpad_max_install_names';
      if (os == OS.iOS) {
        env['IPHONEOS_DEPLOYMENT_TARGET'] = '${code.iOS.targetVersion}.0';
      } else {
        env['MACOSX_DEPLOYMENT_TARGET'] = '${code.macOS.targetVersion}.0';
        // inside an Xcode build, `cc` is the bare compiler, which has no SDK
        final sdk = await Process.run('xcrun', ['--sdk', 'macosx', '--show-sdk-path']);
        if (sdk.exitCode == 0) env['SDKROOT'] = (sdk.stdout as String).trim();
      }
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

    var file = targetDir.resolve('$triple/release/${os.dylibFileName(libName)}');
    if (os == OS.windows) {
      file = File.fromUri(file).copySync(File.fromUri(input.outputDirectory.resolve(os.dylibFileName(libName))).path).uri;
    }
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

/// A few characters that stand for [s].
String _short(String s) {
  var h = 0x811c9dc5;
  for (final c in s.codeUnits) {
    h = ((h ^ c) * 0x01000193) & 0xffffffff;
  }
  return h.toRadixString(36);
}

String rustTriple(OS os, Architecture arch) => switch ((os, arch)) {
      (OS.linux, Architecture.x64) => 'x86_64-unknown-linux-gnu',
      (OS.linux, Architecture.arm64) => 'aarch64-unknown-linux-gnu',
      (OS.android, Architecture.arm64) => 'aarch64-linux-android',
      (OS.android, Architecture.arm) => 'armv7-linux-androideabi',
      (OS.android, Architecture.x64) => 'x86_64-linux-android',
      (OS.android, Architecture.ia32) => 'i686-linux-android',
      (OS.iOS, Architecture.arm64) => 'aarch64-apple-ios',
      (OS.macOS, Architecture.arm64) => 'aarch64-apple-darwin',
      (OS.macOS, Architecture.x64) => 'x86_64-apple-darwin',
      (OS.windows, Architecture.x64) => 'x86_64-pc-windows-msvc',
      (OS.windows, Architecture.arm64) => 'aarch64-pc-windows-msvc',
      _ => throw UnsupportedError('pagurus_evm_chain: no Rust target for $os $arch yet'),
    };
