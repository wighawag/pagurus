# hello chain

A plain web page (no framework, no build step) packaged by pagurus with the evm-chain module. In the app it reads the manifest, connects to the chain over the module's WebSocket, measures `eth_chainId` over the WebSocket and over HTTP, deploys a counter contract (29 bytes of hand-written bytecode) and increments it ten times. The world (`hello`, chain id 31337) is opened from `pagurus.json` in trusted-sender mode, so transactions need no real signature and the page needs no wallet library; its head grows across launches because the chain persists.

From this folder (on NixOS inside `nix-shell ../../shell.nix`):

```sh
../../bin/pagurus run linux
../../bin/pagurus build android   # dist/hello_chain-0.1.0.apk
../../bin/pagurus run android     # installs on the attached device and starts it
```

The page logs one line, `PAGURUS_HELLO_RESULT {...}`, which shows in the app's output (Linux: stdout; Android: `adb logcat -s flutter`), so a run can be checked unattended:

```sh
XDG_DATA_HOME=/tmp/hc/data XDG_CACHE_HOME=/tmp/hc/cache timeout 20 xvfb-run -a dist/hello_chain-linux-x64/hello_chain | grep PAGURUS_HELLO_RESULT
```

Opened in a plain browser, the page says it needs the shell.
