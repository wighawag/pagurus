# 12. The web app is the config; `pagurus.json` only says what it cannot

Status: accepted (2026-12-28, the human). Amends 0005 and 0006.

## Decision

- `pagurus.json` is optional, and so is nearly every field of it. What it leaves out is detected (`packages/pagurus_cli/lib/src/detect.dart`): the name, colour and website from `src/web-config.json` (the SvelteKit templates), the name, colour and icons from the web manifest the build links, the build folder and its fallback page from what is there.
- **pagurus does not build the web app** unless `web.build` says how. A guessed `build` script can be the wrong one: some apps load their configuration only in a named mode, and a build without it is empty and looks fine.
- **The app id is the exception.** It is the app's identity: under another one the system installs another app, and the first one's data and updates are lost. So a derived id (the website turned round, or `dev.pagurus.<name>`) only serves to try the app, and a build with `android.signing` refuses it. The chosen one is `appId` in `web-config.json`, or `id` in `pagurus.json`.
- When the build has `_etherplay_accounts.html` and the website is a public https one, that page is the app link. The build writes `dist/assetlinks.json`, which the website must serve.
- **No service worker in the app.** The page server answers 404 to a worker's script (the browser marks that request with `Service-Worker: script`): the files are already on the device, and a worker would keep serving an old version after an update of the app. So a page needs no change to be packaged, and shows no update notice.
- The CLI is published as `@pagurus/cli`: the Dart sources and a Node launcher (`bin/pagurus`). It runs from a copy in the user's cache, since Dart writes beside its sources and `node_modules` may be shared or read-only. Without Flutter on PATH it uses its `shell.nix` where there is `nix-shell`.

## Consequences

- A page that treats a failed service worker registration as an error would show one; the templates log it and carry on.
- First-party modules (`modules/`) are not in the npm package: an app that uses one still names a checkout or a git source.
