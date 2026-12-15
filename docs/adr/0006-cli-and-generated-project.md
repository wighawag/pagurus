# 6. A Dart CLI that generates the Flutter project, not committed

Status: accepted (2026-12-15, the human, grilling round 1 Q5)

## Decision

- `pagurus build|run|generate linux|android`, `pagurus doctor`, in Dart (`packages/pagurus_cli`), run from a checkout with `bin/pagurus` until it is published.
- The Flutter project is generated into `.pagurus/app` beside `pagurus.json` (gitignored): the platform folders by `flutter create` (so they follow the installed Flutter) and patched (Android: INTERNET, cleartext loopback, label, minSdk, ABIs, signing, lint off; Linux: window title), recreated only when what they depend on changes; `pubspec.yaml`, `lib/main.dart` and `assets/pagurus/` (the web build zipped, `app.json`, the JS client) rewritten on every build.
- The shell's behaviour lives in a package, `pagurus_runtime`, so upgrading pagurus upgrades every app without regenerating code beyond the module list.
- Artifacts go to `dist/` beside the config.
- The repo ships `shell.nix` (Flutter, Android SDK and NDK, GTK, WebKitGTK); Rust comes from the user's rustup. `pagurus doctor` says what is missing.
- An `eject` (write the Flutter project into the app's repo to customise it) may come later.
