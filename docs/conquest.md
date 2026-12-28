# What conquest needs to adopt pagurus

conquest's web app (`web/`, SvelteKit with adapter-static) can be packaged today with no change to the game; using the native chain instead of webevm needs the seams spike 11 named, all at their homes (jolly-roger's `with/embedded-chain`, which TCR and conquest inherit). File names below were checked in conquest `main` (`c03cd89d`) and in spike 11's findings.

## 1. Package it (no code change)

A `pagurus.json` in `web/` (or beside it):

```json
{
	"$schema": "<pagurus>/schema/pagurus.schema.json",
	"id": "dev.wighawag.conquest",
	"name": "Conquest",
	"version": "0.1.0+1",
	"port": 8087,
	"web": {"dir": "build", "build": "pnpm build", "fallback": "404.html"},
	"platforms": ["linux", "android"],
	"modules": {
		"chain": {"package": "pagurus_evm_chain", "path": "<pagurus>/modules/evm_chain"}
	}
}
```

- `fallback: "404.html"`: `kit.config.ts` sets adapter-static's SPA fallback to `404.html`, so a deep link must get that file, not `index.html`.
- `port`: any fixed value; 8087 keeps spike 11's origin (and so the IndexedDB of a phone that ran the spike app). It must never change between releases.
- No `world` in the chain's config: the game opens its worlds itself (`evmnode_openWorld`), one per game, as the offline world does.

## 2. In the page

1. **Detect the shell from the URL, never the user agent**: `shell()` from `@pagurus/client` (an npm dependency, or `import('/__pagurus/client.js')`). It replaces spike 11's `?shell=` and web-ai-exploration's `inAppShell`.
2. **No service worker in the shell, and nothing to do for it**: the shell refuses its script (ADR 0012), so `src/routes/+layout.ts` can keep registering one. web-ai-exploration found why it must not run: a worker registered on the loopback origin keeps serving the OLD page after an app update until the user taps "Update" (`docs/android-shell.md`, "Fix: the Update available prompt"). A worker that an older build of an app already registered is not removed by this.
3. **A `native` node for the offline world** (jolly-roger `with/embedded-chain`: `web/src/lib/offline-node.ts` `offlineWorldNode`, `web/src/lib/embedded/node.ts` `startEmbeddedNode`, whose `createNode` factory is already injectable, and conquest's `embedded/world.ts` passes it through). When `shell()` is set and the manifest has a running `chain` module:
   - connect with `connectJsonRpc(await moduleEndpoint('chain', 'ws'))` (the WebSocket: 0.5 to 0.7 ms per request on the Pixel 8a against 2.5 for HTTP; the token is added by `moduleEndpoint`);
   - open the world with `evmnode_openWorld {name, chainId, alloc, blockGasLimit, history: 64, pinTime}` mapped from the world's options (spike 11 Q3), close it on dispose (`evmnode_closeWorld`);
   - `dumpState`/`loadState`/`mine` refuse: the native node persists every block itself and reopens without replay.
   Spike 11 used `tablenode_*` names; the module accepts them as aliases, but new code should say `evmnode_*`.
4. **webevm imported dynamically** in `embedded/node.ts`, `offline-node.ts` and `offline-node-host.ts` (jolly-roger), so the app's bundle does not carry it (spike 11: 925 KB gzipped against 192 KB). `game/simulation/worker.ts` (the bytecode sandbox) is conquest's own and can keep webevm or use a second world on the native node.
5. **The latency seams spike 11 found, needed on any node and most on a phone** (its Q6 table): the offline world's indexer woken on each new head instead of resting 4 s (jolly-roger `web/src/lib/indexer/host.ts`, `hostWorldIndexer`; the node offers `evmnode_waitForHead` as the wake for blocks the tab did not mine), one `eth_sendRawTransactionSync` per transaction (jolly-roger `core/connection/executor.ts`, viem's `writeContractSync`), and the board shown from the tab's own receipts while the indexer catches up (etherfold).

## 3. Build and ship

- `<pagurus>/bin/pagurus build linux|android` from the folder of `pagurus.json`; `dist/` gets the Linux bundle, a tarball and a debug-signed APK.
- For Play: `android.signing` in `pagurus.json` (keystore and alias; passwords from a properties file Gradle reads or from the environment), then AAB output (not in pagurus v1).
- A world should record the version of its contracts, so an app update can refuse or migrate a world it cannot read (spike 11, specs item 8). pagurus keeps the module's data directory across app updates.

## 4. Later

- AI seats on the LLM module (`modules/llm_litertlm`, built): declare it in `pagurus.json`, and point the page's OpenAI-compatible provider at `moduleEndpoint('llm', 'openai')` with the token as API key; the page loads the model it wants through `endpoints.admin`.
- A LAN world (spike 11 Q5): the node bound to the LAN needs its admin methods kept local and its own access policy; pagurus's loopback token does not cover it (ADR 0004).
- Web-app updates without a store release (ADR 0008).
