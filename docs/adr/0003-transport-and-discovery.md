# 3. Modules serve the page on their own loopback ports; the page finds them in a manifest

Status: accepted (2026-12-15; transport by the human, grilling round 1 Q3; discovery decided by the agent under the human's "go", open to revision)

## Context

conquest spike 11 measured, on a Pixel 8a, one JSON-RPC request from the WebView: WebSocket 0.6 ms, HTTP 4.3 ms, the `webview_all` JS bridge 2.5 ms. The page's origin keys its storage (IndexedDB, localStorage), so it must be the same on every launch. A Rust module routed through a Dart server would add a hop, and the hop count is what costs on a phone.

## Decision

- The shell serves the web app on `http://127.0.0.1:<port>`, a fixed port per app (`port` in `pagurus.json`, default derived from the app id), and reserves `/__pagurus/` on that origin.
- Each module listens on its own loopback port (any free port by default) with the server it wants: the chain keeps its Rust HTTP + WebSocket server. WebSocket has no CORS; HTTP modules answer CORS for the page's origin.
- The shell starts the page with `?pagurus=<platform>&pagurus_token=<token>`. `GET /__pagurus/manifest.json` (same origin, token required) lists the app and, per module, `status` (`running` or `failed` with `error`), `endpoints` (named URLs) and `info`.
- `GET /__pagurus/client.js` serves the JS client (also the npm package `@pagurus/client`): `shell()`, `manifest()`, `moduleEndpoint(id, name)`, `connectJsonRpc(wsUrl)` (an EIP-1193-shaped provider), `httpJsonRpc(url)`.
- Added 2026-12-28, for signing in through the user's browser: `POST /__pagurus/open` opens a URL there, `/__pagurus/return` passes what comes back to the page (`packages/pagurus_runtime/lib/src/page_server.dart` has the exact contract), and the start URL carries `pagurus_app_link` when the build has app links. `systemBrowser()` in the client wraps all three.
- No JS bridge in the v1 contract.

## Consequences

- Module ports change between launches; pages must read them from the manifest, never hard-code them (only the page's own port is fixed).
- A page detects the shell from its URL (or sessionStorage after a navigation), never from the user agent.
- Measured in the Linux app (WebKitGTK, Xvfb): WebSocket 0.04 ms per request, HTTP 0.32 ms, a chain transaction (nonce read, send, mined and persisted) 0.4 ms.
