# pagurus

Packages a built web app as a Flutter app: a WebView on a loopback origin, with optional native modules. Decisions are in `docs/adr/`.

## Before committing

On NixOS, run the Flutter and Dart commands inside `nix-shell shell.nix`.

- `flutter test` and `flutter analyze` in `packages/pagurus_runtime`; `dart analyze` in `packages/pagurus_cli`.
- `node --test packages/pagurus-client/`.
- For a change to signing in, or to what the shell serves: the end to end test of `examples/hello-sign-in` (`e2e.mjs`, whose header says what it needs).

## Shipping

1. Run the checks above and push to `main`. The CLI, the runtime and the modules are used from a checkout, so that is their release.
2. When `packages/pagurus-client` changed, bump its `version`, push that commit, then push the tag `@pagurus/client@<version>`. The `release-client.yml` workflow publishes it to npm through trusted publishing. Ask the human before pushing the tag. Check with `npm view @pagurus/client version`.

Consumers: conquest, and any app with a `pagurus.json`. Bump `@pagurus/client` in one only when it needs the change.
