# webapp-shell: grilling, round 1

Outcome (2026-12-15, the human): "Great yes pagurus. But make the tool MIT then otherwise go!" So every recommendation below was accepted except Q9 (MIT, not AGPL), and the name is pagurus. The later-round questions (discovery, loopback security, lifecycle, code location, the JS client) were decided by the agent under that "go" and recorded as ADRs 0003, 0004 and 0010, open to revision.

Context read: web-ai-exploration's Android shell (Flutter, page served from 127.0.0.1, native LiteRT-LM as an OpenAI endpoint written in Dart on the same origin) and conquest spike 11 (Flutter + webview_all on Linux and Android, a Rust revm node loaded with dart:ffi that serves the page and `/rpc` itself; WebSocket 0.6 ms per request on a Pixel 8a, HTTP 4.3, the webview_all JS bridge 2.5). Answer "all recommended" or only the ones you disagree with. Later rounds (discovery, loopback security, module lifecycle, where module code lives, the JS client) depend on these answers.

---

❓ **Q1** - **Flutter, confirmed?** Spike 11 says that since the UI is the page, Flutter only brings its plugins, and Tauri 2 would be smaller (APK about 5 MB instead of 20) with the Rust node linked directly. Flutter wins when a module needs a Flutter-only plugin: the on-device LLM (`flutter_edge_ai_litertlm`) is one.

➡️ Flutter, as you said. It already works on Linux and Android with both modules, and it has the LLM. Module cores stay framework-agnostic where cheap (the chain is a Rust crate with its own server), so a Tauri host stays possible later without rewriting modules.

---

❓ **Q2** - **What is a module?** Options:
- (a) Flutter plugins (federated, platform channels): built to expose an API to Dart through per-platform Kotlin/Swift/C++, not to serve a web page. Heavy, and the wrong audience.
- (b) Our own contract on top of Dart packages: a module is a pub package (path, git or pub.dev) that depends on a small `module SDK` package and exports one `ShellModule` (id, version, config schema, `start(ctx)` returning its endpoints, `stop()`, lifecycle hooks). Native code comes through Dart build hooks (stable since Flutter 3.38: the package's `hook/build.dart` runs cargo, no CMake or jniLibs plumbing per platform). A module may itself use a Flutter plugin when it needs a platform SDK (the LLM does).
- (c) Separate processes (sidecars): fine on desktop, impossible on Android and iOS (an app cannot exec its own binaries there).
- (d) Rust crates only, linked into one Rust host library: excludes the LLM, which is Kotlin/Dart.

➡️ (b). In-process on every platform, one path for Rust (FFI through build hooks) and Dart/plugin modules, and the tool generates the registration (no Flutter plugin registrant semantics needed). Flutter plugins are an implementation detail a module may use, not the module system.

---

❓ **Q3** - **How does a module talk to the page?** Options:
- (a) One origin: the shell serves the page and every module mounts routes on that server. Simple for the page, but a Rust module's traffic would cross Dart (an extra hop, and the spike measured that the hop count is what costs on a phone).
- (b) Each module listens on its own loopback port with the server it wants (the chain keeps its Rust HTTP+WebSocket server; the LLM its Dart one), and the page learns the endpoints from the shell. WebSocket has no CORS; HTTP modules send CORS headers for the page's origin (the module SDK does it).
- (c) A JS bridge (`window.webviewAll.callHandler`): 2.5 ms on the phone against 0.6 for a WebSocket, and tied to one plugin.

➡️ (b), with (a) allowed as an option for modules that want same-origin (the shell offers a mount point). The shell owns the page's origin on a fixed port (IndexedDB is keyed by it) and a reserved `/__shell/` path; no bridge in the v1 contract.

---

❓ **Q4** - **How does a web app declare what it wants?** A file in the web app's repo, e.g. `webapp-shell.json` (or `.yaml`, or `.ts`): app id, display name, version, icon, the web build directory and its build command, the modules with source (path/git/pub), version and config (for the chain: chain id, data dir name, prune window; for the LLM: model list), platforms, signing references. Modules are compiled in, so the page cannot ask for one at runtime that is not declared; it can only start/stop declared ones.

➡️ A JSON file `webapp-shell.json` with a published JSON Schema (editor completion, no TS toolchain needed by a Dart CLI), validated by the tool. Module config is passed verbatim to the module, which validates it against its own schema.

---

❓ **Q5** - **How is the tool used?** A CLI: `<tool> build linux|android [--config webapp-shell.json]`, `<tool> run linux|android` (run on desktop or an attached phone), `<tool> doctor` (toolchain check). It generates a Flutter project from a template into a build cache (`.webapp-shell/`, gitignored), adds the module packages, writes the generated registrant, copies the web build, and runs `flutter build`. Written in Dart (it lives in the Flutter toolchain anyway and shares types with the module SDK); an `npx` wrapper can come later for web developers. The repo ships a Nix devShell (Flutter, Android SDK/NDK, Rust with Android targets, GTK/WebKitGTK) as the spikes' `shell.nix` does; non-Nix users install those themselves, and `doctor` says what is missing.

➡️ As described: generated and not committed, so upgrading the tool upgrades every app; an `eject` (write the Flutter project into the app's repo to customise it) later if needed.

---

❓ **Q6** - **Platforms first?**

➡️ Linux and Android for v1 (both proven by the spikes, and testable here). The design respects iOS's constraints from day one (no dlopen of arbitrary libraries: build hooks link static libraries there; no exec; ATS `NSAllowsLocalNetworking`), then macOS and Windows (WebView2), then iOS.

---

❓ **Q7** - **Signing and distribution in v1?**

➡️ v1 builds a debug-signed APK for sideloading and a Linux bundle plus tarball. The config already takes release signing references (keystore path and alias in the config, passwords from the environment or a `.local` file the tool reads, never copied), producing a signed APK and an AAB for Play. Flatpak/AppImage (which carry WebKitGTK), notarisation and store submission later.

---

❓ **Q8** - **Updating the web app without a store release?** Possible design: the app checks an update URL from the config, downloads a web bundle signed with an ed25519 key whose public half is baked into the app, verifies it, and switches to it at the next launch, keeping the bundled one as the fallback (rollback if the new one fails to boot). Each bundle declares the module versions it needs; the shell refuses a bundle needing a module or a module version it does not carry (modules are native, so they only change with a store release). Store rules allow interpreted-code updates that do not change the app's purpose; the bundled page is what review sees.

➡️ Design it now (an ADR, and the bundle format and module-compatibility check in the config from v1), build it after v1. The first build ships the bundled page only.

---

❓ **Q9** - **License?** Your default is AGPL-3.0. Consequence: the shell's runtime (the generated Flutter code) and the modules are compiled into every app built with the tool, so every such app would be AGPL too. Fine for conquest (AGPL already); it makes the tool unusable for closed-source apps.

➡️ AGPL-3.0-only for the whole repo, as your default, unless you want the tool adopted by closed-source apps; then the CLI stays AGPL and the runtime (template, module SDK, first-party modules) goes LGPL or MPL-2.0, or AGPL with a linking exception.

---

❓ **Q10** - **Name?** "webapp-shell" is descriptive but generic. Ideas: **pagurus** (the hermit crab genus: a web app moving into a shell), **hermit-shell**, **conch**, **husk**, **carapace** (taken by a shell-completion library).

➡️ pagurus: unique, short enough, the metaphor fits (a soft web app borrowing a native shell, able to move to a bigger one), and the CLI reads well (`pagurus build android`).
