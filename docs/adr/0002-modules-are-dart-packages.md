# 2. A module is a Dart package with our own contract

Status: accepted (2026-12-15, the human, grilling round 1 Q2)

## Context

Options were Flutter plugins (built to expose platform APIs to Dart through per-platform Kotlin/Swift/C++, not to serve a web page), separate processes (impossible on Android and iOS, where an app cannot exec its own binaries), Rust crates linked into one Rust host (excludes the LLM, which is a Kotlin/Dart plugin), or our own contract.

## Decision

A module is a Dart package that:

- depends on `pagurus_module` and exports, from `lib/pagurus.dart`, a top-level `PagurusModule createPagurusModule()`; `PagurusModule` has `start(ModuleContext) -> ModuleEndpoints`, `stop()`, `pause()`, `resume()`;
- carries `pagurus_module.json` at its root: `id`, `description`, `platforms` (the CLI leaves a module out of a build for a platform it does not list), `endpoints`, `configSchema`;
- brings native code through a Dart build hook (`hook/build.dart`, stable since Flutter 3.38): `modules/evm_chain` runs cargo for the target and returns the library as a code asset, which Flutter bundles on every platform with no CMake or jniLibs plumbing, and `@Native` functions bind to it;
- may itself depend on Flutter plugins when it needs a platform SDK.

The CLI generates the registration (`lib/main.dart` calls `runPagurus([ModuleEntry('<id>', m0.createPagurusModule), ...])`); the runtime starts every module, in process, before the page loads. Flutter's plugin registrant is not involved.

## Consequences

- One path for Rust (FFI through build hooks) and Dart or plugin modules, the same on every platform.
- A module id in the app's config (`modules.<id>`) is an instance: one package can be declared twice with different config.
- Modules are compiled in: the page cannot load one at run time that was not declared.
