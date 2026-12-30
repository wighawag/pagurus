# pagurus

Package any built web app as a desktop and mobile app: a Flutter shell shows the page in a WebView, served from a fixed loopback origin, and optional native modules (an EVM chain node, an on-device LLM and push notifications so far) run in the app's process and serve the page over loopback WebSocket or HTTP.

Like the hermit crab it is named after, the web app stays soft and moves into a native shell, and can move to a bigger one later.

Status: v1 on Linux and Android; builds and runs on macOS, Windows and the iOS simulator, not yet tried on an iPhone (the table below). Decisions are in `docs/adr/`.

## Use it

Build your web app, then, where it is (or in the repository that has it in `web/`):

```sh
npx @pagurus/cli build android    # dist/<name>-<version>.apk (debug-signed, sideload)
npx @pagurus/cli build linux      # dist/<name>-linux-x64/ and a tarball
npx @pagurus/cli build macos      # dist/<name>.app and a zip (on a Mac)
npx @pagurus/cli build ios        # dist/<name>-<version>-unsigned.ipa (on a Mac); --simulator for the simulator
npx @pagurus/cli build windows    # dist/<name>-windows-x64/ and a zip (on Windows)
npx @pagurus/cli run <platform>
npx @pagurus/cli doctor
```

It needs Flutter >= 3.38, plus the Android SDK and NDK for Android, GTK 3 and the WebKitGTK 4.1 dev package for Linux, Xcode for macOS and iOS, or Visual Studio with the C++ desktop workload for Windows. With `nix-shell` and no Flutter on PATH, it gets what Linux and Android need by itself. From a checkout of this repository, `<pagurus>/bin/pagurus` is the same command.

The name, icon and colour come from the web app: its web manifest, or `src/web-config.json` in the SvelteKit templates. The build folder (`build`, `dist` or `out`) and the fallback page (`200.html`, `404.html`, else `index.html`) are detected. The apps go to `dist/` (`dist-app/` when that is the web build itself). There is no service worker in the app, and no change to make for that: its script is refused.

**Before you release, choose the app id**: `"appId": "com.example.game"` in `src/web-config.json`, or `"id"` in `pagurus.json`, with a domain of yours. It can never change afterwards:

- For the system, another id is another app. It is installed beside the old one, starts empty, and the old one gets no more updates.
- The page's port comes from the id, unless `port` in `pagurus.json` fixes one, so another id is another origin. All the page stored is kept under its origin (local storage, IndexedDB, and the keys and sign-in in them), and services that list the app's origin (`http://127.0.0.1:<port>`) refuse the new one until it is listed. Changing `port` alone costs the same.

Until then a derived one lets you try the app, and a build signed for release refuses it.

A `pagurus.json` beside the web app says anything else (schema: `schema/pagurus.schema.json`), such as native modules, release signing or the version:

```json
{
	"$schema": "<pagurus>/schema/pagurus.schema.json",
	"version": "0.1.0+1",
	"modules": {
		"chain": {
			"package": "pagurus_evm_chain",
			"path": "<pagurus>/modules/evm_chain",
			"config": {"world": {"name": "main", "chainId": 31337}}
		}
	}
}
```

Modules with Rust code need Rust too, with `rustup target add` of `aarch64-linux-android` for Android, `aarch64-apple-darwin x86_64-apple-darwin` for macOS, `aarch64-apple-ios` for an iPhone, and `aarch64-apple-ios-sim x86_64-apple-ios` for the simulator.

In the page, find the shell and its modules with `@pagurus/client` (`packages/pagurus-client`, also served by the shell at `/__pagurus/client.js`):

```js
import {shell, moduleEndpoint, connectJsonRpc} from '@pagurus/client';

if (shell()) {
	const provider = await connectJsonRpc(await moduleEndpoint('chain', 'ws'));
	await provider.request({method: 'eth_chainId'});
}
```

`examples/hello-chain/` (a plain page that deploys a contract on the native chain and measures it) and `examples/hello-llm/` (a plain page that downloads and loads a model and asks it a question) are complete examples.

### Sign in through the user's browser

A WebView has none of the user's wallet extensions or sessions. `systemBrowser()` of `@pagurus/client` opens a page in the user's own browser and passes back what a page of the app's origin, open there, POSTs to `/__pagurus/return`. `@etherplay/connect` takes it as `createConnection({systemBrowser: systemBrowser(), signingOrigin: '<the website>'})`, which gives the app the website's accounts if the wallet host's entry for the website names the app's origin. `examples/hello-sign-in/` is a complete example with an end to end test. The test covers Linux. On iOS, macOS and Windows signing in is not tried: the answer can only come back over loopback there (there are no app links yet), and iOS stops answering soon after the browser opens.

On Android the answer comes back through an address of the website that opens the app: its `_etherplay_accounts.html`, found by itself when the build has that file and `canonicalURL` is a public website, or named in `android.appLinks`. The website must serve the `dist/assetlinks.json` the build wrote, as `/.well-known/assetlinks.json`. The system then opens the app with the answer, also when it was frozen (a little over a minute after the browser opens, on a Pixel 8a) or killed meanwhile, and the app asks as the website, so the wallet host needs no entry for it. Without it the answer comes back over loopback, which waits until the user returns to a frozen app and is lost with a killed one. Tried by hand on Android 17 with Firefox and Chrome, a Google sign-in included, and with the sign-in link copied to a browser that is not the default one.

### Push notifications

`pushRegistration()` of `@pagurus/client` is to an app what the service worker's registration is to a website: `pushManager.subscribe()` gives a standard Web Push subscription, for the server that the website has already. It takes the module `modules/push`, whose README says how. Android so far, also with the app closed, and without a Firebase project; elsewhere `support` says that there is none yet. `examples/hello-push/` is a page to try it with.

## Platforms

| | WebView | tested | native modules |
| --- | --- | --- | --- |
| Linux | WebKitGTK 4.1 | end to end | chain, LLM |
| Android 8+ | the system WebView | by hand, on a Pixel 8a (push too); push also end to end, on emulators | chain, LLM, push |
| macOS | WKWebView | end to end, macOS 15 (Apple silicon) | chain works; LLM not available |
| Windows 10 1809+ | WebView2 | end to end, Windows Server 2025 (x64) | chain works; LLM not available |
| iOS | WKWebView | end to end in the simulator, iOS 26.2; for an iPhone it builds, and is not tried | chain works in the simulator; LLM not available |

The oldest macOS and iOS an app runs on are those of the Flutter that builds it (macOS 12 and iOS 15 with Flutter 3.50.1, the only version tried for the three new platforms).

"End to end" is `e2e/run.mjs`: it packages a web build, starts the app, and checks that the page loaded, that its storage survives a restart, and that the shell refuses what ADR 0004 says. `.github/workflows/apps.yml` runs it on GitHub's machines, for macOS, iOS and Windows.

- **Each desktop builds its own**, and iOS needs a Mac. Without one, GitHub's machines can do it, free for a public repository: `.github/workflows/build-apps.yml` is a workflow for your project to use, and starts with the few lines it takes.
- **Another program on the page's port**: the app does not start, and says why. On iOS, where the system may take the port of a suspended app, it closes its page if another program has the port on return, and opens it again when the port is free. Between the return and that check, up to a second or two, the page can still ask that program for something.
- **iOS suspends an app** some seconds after it leaves the screen, and may take its sockets. The page stays as it was, and the shell and the chain module listen again on the same port when the app comes back. A WebSocket the page had open may be closed: open it again. If iOS ended the page's process meanwhile, the page is loaded again at the address it was at, so what it had not stored is lost.
- **The app id on Apple systems** has `-` where the id has `_` (`com.example.my_game` is `com.example.my-game`): Apple allows no underscore.
- **Windows** needs the WebView2 runtime, which Windows 11 has. The C++ runtime is in the app's folder.
- **Nothing is signed for macOS, Windows or iOS yet**: a downloaded app gets a warning, and an iPhone installs none. `docs/publishing.md` says what signing needs.

## How it works

- **The page's origin** is `http://127.0.0.1:<port>`, fixed per app (its storage is keyed by it). The shell serves the web build there (unpacked once per content version) and reserves `/__pagurus/`.
- **Modules** are Dart packages implementing `PagurusModule` from `packages/pagurus_module` (ADR 0002). Native code comes through a Dart build hook (the chain module runs cargo; Flutter bundles the library on every platform). Each module serves the page on its own loopback port (ADR 0003).
- **Discovery**: the page starts with `?pagurus=<platform>&pagurus_token=<token>` and reads `/__pagurus/manifest.json` for each module's status and endpoints.
- **Security**: everything binds 127.0.0.1, every module requires the per-launch token and refuses foreign browser origins, so neither other apps nor web sites open in a desktop browser can drive a module (ADR 0004).
- **The CLI** generates the Flutter project into `.pagurus/app` (gitignored) with `flutter create` plus patches, writes a three-line `main.dart` naming the modules, and builds; the shell's behaviour lives in `packages/pagurus_runtime` (ADR 0006).

## Layout

| path | what |
| --- | --- |
| `packages/pagurus_cli` | the CLI (`bin/pagurus` runs it; `package.json` publishes it as `@pagurus/cli`) |
| `packages/pagurus_runtime` | the shell at run time: page server, module host, manifest, WebView |
| `packages/pagurus_module` | the module contract and `LoopbackGuard` for Dart modules |
| `packages/pagurus-client` | the page's JS client (npm package, no dependencies) |
| `modules/evm_chain` | the native EVM chain module (Rust node from conquest spike 11) |
| `modules/llm_litertlm` | the on-device LLM module (LiteRT-LM, OpenAI-compatible endpoint, page-driven model loading) |
| `modules/push` | push notifications, as Web Push subscriptions (Android) |
| `examples/hello-page` | the smallest sample: a page, its name, icon and colour |
| `examples/hello-chain` | a sample web app using the chain |
| `examples/hello-llm` | a sample web app loading a model and asking it a question |
| `examples/hello-sign-in` | a sample web app signing in through the user's browser |
| `examples/hello-push` | a sample web app with notifications, and a script that sends them |
| `e2e` | the end to end test of a packaged app |
| `schema/pagurus.schema.json` | the config schema |
| `docs/push-interface.md` | what the page gets for push, and how each platform answers |
| `docs/adr/` | the decisions |
| `docs/publishing.md` | what the stores and signing need: accounts, costs, rules |
| `docs/conquest.md` | what conquest needs to adopt pagurus |

## Writing a module

A package with `pagurus_module.json` (id, platforms, endpoints, config schema) and `lib/pagurus.dart` exporting `PagurusModule createPagurusModule()`. In `start(context)`, bind 127.0.0.1 (`bindLoopback()`), check every request with `LoopbackGuard(token: context.token, pageOrigin: context.pageOrigin)`, keep data under `context.dataDir`, and return the endpoints. See `modules/evm_chain` for a Rust module behind a build hook.

## Measured (v1)

The sample in the app, sequential `eth_chainId` over the chain module, and a transaction (nonce read plus `evm_sendRawTransactionSyncAs`, mined and persisted to SQLite):

| | WebSocket | HTTP | transaction | shell boot (process up to page load) |
| --- | ---: | ---: | ---: | ---: |
| Linux (WebKitGTK 2.54 under Xvfb, Ryzen 9 9955HX) | 0.04 ms | 0.32 ms | 0.4 ms | 5 to 21 ms |
| Pixel 8a (Android System WebView) | 0.48 to 0.73 ms | 2.5 to 2.6 ms | 1.3 to 2.4 ms | 27 to 59 ms |

The LLM module, Qwen3 0.6B on the CPU: decode 50 tokens/s in the Linux app, 20.6 on the Pixel 8a (a short reply in 0.7 s and 2.6 s); on the phone the model is ready 2.5 s after launch once downloaded (`modules/llm_litertlm/README.md`).

Sizes: APK 18.8 MB (Flutter engine 11.3 MB, the node 3.9 MB, Dart 2.6 MB), Linux bundle 26 MB (11 MB as a tarball), plus the system's WebKitGTK on Linux. Android cold start (`am start -W`) 915 ms on the first launch after install, 333 ms after. With the LLM module the APK is 39.8 MB (the LiteRT-LM libraries).

## License

MIT (ADR 0009).
