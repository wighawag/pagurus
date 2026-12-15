# pagurus_evm_chain

A pagurus module: a native EVM chain the page reaches as JSON-RPC over a loopback WebSocket (`endpoints.ws`) or HTTP (`endpoints.rpc`). The node (`rust/`) is conquest spike 11's: revm 42.0.1, state in memory, every block persisted as one SQLite transaction holding only what it changed (so a reopen replays nothing), automine (one block per transaction), a 64-block state-history window, optional pruning, pinned or app-set block time. Its measurements and limits are in conquest-bootstrap-spikes, branch `spike/native-app`, `spikes/11-native-app/FINDINGS.md`.

## Config (`modules.<id>.config`)

- `port`: fixed port, default 0 (any free port; the page reads it from the manifest).
- `world`: a world to open at start, as `evmnode_openWorld` takes it: `name`, `chainId`, `alloc` (address to balance), `pinTime`, `blockGasLimit`, `history`, `keepBlocks`, `sync` (`normal` or `full`), `trusted` (accept `evm_sendRawTransaction(Sync)As` with an unchecked sender). Without it, the page calls `evmnode_openWorld` itself (and can switch worlds with `evmnode_closeWorld`, `evmnode_deleteWorld`).

## Methods

The standard subset the spike needed: `eth_chainId`, `net_version`, `eth_blockNumber`, `eth_getBlockByNumber`, `eth_getBlockByHash`, `eth_getBalance`, `eth_getTransactionCount`, `eth_getCode`, `eth_getStorageAt`, `eth_call`, `eth_estimateGas`, `eth_fillTransaction`, `eth_sendRawTransaction`, `eth_sendRawTransactionSync`, `eth_getTransactionReceipt`, `eth_getTransactionByHash`, `eth_getLogs` (with `blockTimestamp`), `eth_gasPrice`, `eth_maxPriorityFeePerGas`, `eth_feeHistory`, `evm_setNextBlockTimestamp`, `evm_increaseTime`, `anvil_setBalance`. The node's own: `evmnode_openWorld`, `evmnode_closeWorld`, `evmnode_deleteWorld`, `evmnode_stats`, `evmnode_checkpoint`, `evmnode_waitForHead [known, timeoutMs]` (a long poll for a new head). Spike 11's `tablenode_*` names are accepted as aliases. Signing methods are refused (`-32601`).

## Build

`hook/build.dart` runs `cargo build --release --lib --target <triple>` when Flutter (or `dart test`) builds, and hands the library over as a code asset. It needs cargo and the target's standard library (`rustup target add aarch64-linux-android`); for Android it links with the NDK's clang wrappers. The node also builds as a binary for benches: `cd rust && cargo build --release && target/release/pagurus-evm-node --port 8545 --data ./data`.

`dart test` (inside `nix-shell ../../shell.nix` on NixOS) starts the module as the shell would and checks the token, the origin check, CORS, the WebSocket and the world opened from config.
