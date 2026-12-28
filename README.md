# pagurus

Package any built web app as a desktop and mobile app: a Flutter shell shows the page in a WebView, served from a fixed loopback origin, and optional native modules (an EVM chain node and an on-device LLM so far) run in the app's process and serve the page over loopback WebSocket or HTTP.

Like the hermit crab it is named after, the web app stays soft and moves into a native shell, and can move to a bigger one later.

Status: v1, Linux and Android, run from a checkout (nothing is published yet). Decisions are in `docs/adr/`.

## Use it

1. Beside your web app, write a `pagurus.json` (schema: `schema/pagurus.schema.json`):

```json
{
	"$schema": "<pagurus>/schema/pagurus.schema.json",
	"id": "dev.example.my_app",
	"name": "My App",
	"version": "0.1.0+1",
	"web": {"dir": "build", "build": "pnpm build", "fallback": "index.html"},
	"platforms": ["linux", "android"],
	"modules": {
		"chain": {
			"package": "pagurus_evm_chain",
			"path": "<pagurus>/modules/evm_chain",
			"config": {"world": {"name": "main", "chainId": 31337}}
		}
	}
}
```

2. Build or run, from the folder of `pagurus.json` (on NixOS inside `nix-shell <pagurus>/shell.nix`; elsewhere with Flutter >= 3.38, the Android SDK and NDK, GTK 3 and WebKitGTK 4.1 dev packages, and Rust with `rustup target add aarch64-linux-android`):

```sh
<pagurus>/bin/pagurus doctor
<pagurus>/bin/pagurus build linux      # dist/<name>-linux-x64/ and a tarball
<pagurus>/bin/pagurus build android    # dist/<name>-<version>.apk (debug-signed, sideload)
<pagurus>/bin/pagurus run linux|android
```

3. In the page, find the shell and its modules with `@pagurus/client` (`packages/pagurus-client`, also served by the shell at `/__pagurus/client.js`):

```js
import {shell, moduleEndpoint, connectJsonRpc} from '@pagurus/client';

if (shell()) {
	const provider = await connectJsonRpc(await moduleEndpoint('chain', 'ws'));
	await provider.request({method: 'eth_chainId'});
}
```

`examples/hello-chain/` (a plain page that deploys a contract on the native chain and measures it) and `examples/hello-llm/` (a plain page that downloads and loads a model and asks it a question) are complete examples.

### Sign in through the user's browser

A WebView has none of the user's wallet extensions or sessions. `systemBrowser()` of `@pagurus/client` opens a page in the user's own browser and passes back what a page of the app's origin, open there, POSTs to `/__pagurus/return`. `@etherplay/connect` takes it as `createConnection({systemBrowser: systemBrowser(), signingOrigin: '<the website>'})`, which gives the app the website's accounts if the wallet host's entry for the website names the app's origin. `examples/hello-sign-in/` is a complete example with an end to end test. The test covers Linux.

On Android, name the website's own return address in `android.appLinks`, e.g. `["https://game.example/_etherplay_accounts.html"]`, and serve `/.well-known/assetlinks.json` there with the app's id and signing certificate. The system then opens the app with the answer, also when it was frozen (a little over a minute after the browser opens, on a Pixel 8a) or killed meanwhile, and the app asks as the website, so the wallet host needs no entry for it. Without it the answer comes back over loopback, which waits until the user returns to a frozen app and is lost with a killed one. Tried by hand on Android 17 with Firefox and Chrome, a Google sign-in included, and with the sign-in link copied to a browser that is not the default one.

## How it works

- **The page's origin** is `http://127.0.0.1:<port>`, fixed per app (its storage is keyed by it). The shell serves the web build there (unpacked once per content version) and reserves `/__pagurus/`.
- **Modules** are Dart packages implementing `PagurusModule` from `packages/pagurus_module` (ADR 0002). Native code comes through a Dart build hook (the chain module runs cargo; Flutter bundles the library on every platform). Each module serves the page on its own loopback port (ADR 0003).
- **Discovery**: the page starts with `?pagurus=<platform>&pagurus_token=<token>` and reads `/__pagurus/manifest.json` for each module's status and endpoints.
- **Security**: everything binds 127.0.0.1, every module requires the per-launch token and refuses foreign browser origins, so neither other apps nor web sites open in a desktop browser can drive a module (ADR 0004).
- **The CLI** generates the Flutter project into `.pagurus/app` (gitignored) with `flutter create` plus patches, writes a three-line `main.dart` naming the modules, and builds; the shell's behaviour lives in `packages/pagurus_runtime` (ADR 0006).

## Layout

| path | what |
| --- | --- |
| `packages/pagurus_cli` | the CLI (`bin/pagurus` runs it from this checkout) |
| `packages/pagurus_runtime` | the shell at run time: page server, module host, manifest, WebView |
| `packages/pagurus_module` | the module contract and `LoopbackGuard` for Dart modules |
| `packages/pagurus-client` | the page's JS client (npm package, no dependencies) |
| `modules/evm_chain` | the native EVM chain module (Rust node from conquest spike 11) |
| `modules/llm_litertlm` | the on-device LLM module (LiteRT-LM, OpenAI-compatible endpoint, page-driven model loading) |
| `examples/hello-chain` | a sample web app using the chain |
| `examples/hello-llm` | a sample web app loading a model and asking it a question |
| `examples/hello-sign-in` | a sample web app signing in through the user's browser |
| `schema/pagurus.schema.json` | the config schema |
| `docs/adr/` | the decisions |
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
