# pagurus

Packages a built web app as a Flutter app: a WebView on a loopback origin, with optional native modules. Decisions are in `docs/adr/`.

## Before committing

On NixOS, run the Flutter and Dart commands inside `nix-shell shell.nix`.

- `flutter test` and `flutter analyze` in `packages/pagurus_runtime`; `dart analyze` and `dart test` in `packages/pagurus_cli`.
- `node --test packages/pagurus-client/index.test.mjs` (a folder there runs no test).
- For a change to the shell or to what `pagurus build` generates: `node e2e/run.mjs linux` (in `shell.nix`), and the `apps` workflow for macOS, iOS and Windows.
- For a change to `modules/push`: `flutter analyze` and `flutter test` there, and its end to end test on an emulator (`e2e/run.mjs`, whose header says what it needs).
- For a change to signing in, or to what the shell serves: the end to end test of `examples/hello-sign-in` (`e2e.mjs`, whose header says what it needs).

## Shipping

1. Run the checks above and push to `main`. The modules are used from a checkout, so that is their release.
2. Two npm packages, each published by pushing its tag, through trusted publishing. Bump the version, push that commit, ask the human, then push the tag, and check with `npm view <package> version`:
   - `@pagurus/client`, when `packages/pagurus-client` changed: its `package.json`, tag `@pagurus/client@<version>` (`release-client.yml`).
   - `@pagurus/cli`, when the CLI, the runtime, the module contract, the client or `shell.nix` changed: the root `package.json` `toolVersion` in `packages/pagurus_cli/lib/src/generate.dart` and `pagurusVersion` in `packages/pagurus_runtime/lib/pagurus_runtime.dart`, tag `@pagurus/cli@<version>` (`release-cli.yml`).

Consumers: none outside this repository yet (`docs/conquest.md` says what conquest would need).
