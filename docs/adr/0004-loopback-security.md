# 4. Loopback security: a per-launch token and an origin check

Status: accepted (2026-12-15, decided by the agent under the human's "go", open to revision)

## Context

A loopback port is reachable by every process on the device and, on a desktop, by every web site open in the user's browser: a site can send requests to `127.0.0.1` (it cannot read HTTP responses without CORS, but a WebSocket has no CORS at all), so without a check any site could drive the chain or the LLM. On Android, other apps can connect to the app's loopback ports too.

## Decision

- Everything binds 127.0.0.1 only.
- The shell makes a random 256-bit token at each launch and gives it to the page only in the start URL (`pagurus_token`), which no other app or site sees. The JS client keeps it in sessionStorage for navigations that drop the query.
- Every module endpoint requires it: `authorization: Bearer <token>` or `?token=<token>` (the only way a browser WebSocket can carry it). The manifest requires it too, so another process cannot read the module ports and token from the page's origin.
- A request with an `Origin` header other than the page's origin is refused (403) even with the token; CORS is answered for the page's origin only (echoed, never `*`). Preflights carry no credentials and are answered.
- `pagurus_module` provides `LoopbackGuard` for Dart modules; the Rust node implements the same rules (`modules/evm_chain/rust/src/server.rs`, tested in `modules/evm_chain/test/module_test.dart`).

- One endpoint takes no token: `POST /__pagurus/return`, for a page of the app's origin open in the user's browser, which must not have it. It requires the page's `Origin` (which keeps other sites from posting, not from opening a page of this origin that posts what its URL holds), is open only for 15 minutes after the app opened the browser, is bounded, and its content is passed on as untrusted: a sign-in's answer is encrypted to a key only the page holds.
- App links (`android.appLinks`) reach the page the same way and are as untrusted: any app or site can open one. Only the exact addresses configured are passed on.

## Consequences

- The static web app itself is served without the token (it is the app's public code).
- A module that binds a LAN address (a future LAN host for conquest) needs its own policy; the token does not protect admin methods from a LAN peer who was given it.
