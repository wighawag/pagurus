# 7. Linux and Android first; debug-signed in v1, release signing by reference

Status: accepted (2026-12-15, the human, grilling round 1 Q6 and Q7); macOS, iOS and Windows added 2026-12-28 (asked for by the human)

## Decision

- v1 targets Linux and Android (both proven by the spikes and testable here). The design respects iOS's constraints from the start: no loading of arbitrary dynamic libraries (a build hook links a static library there), no exec of helper processes, ATS `NSAllowsLocalNetworking` for loopback HTTP. Then macOS and Windows (WebView2), then iOS.
- v1 builds a Linux bundle plus tarball and an APK signed with the debug key, for sideloading.
- Release signing is configured by reference: `android.signing` names the keystore and alias, and optionally a properties file with the passwords that Gradle reads at build time (pagurus never reads it, so a `.local` file stays unread), else the environment (`PAGURUS_ANDROID_STORE_PASSWORD`, `PAGURUS_ANDROID_KEY_PASSWORD`).
- Later: AAB for Play, Flatpak or AppImage (carrying WebKitGTK), notarisation, store submission.

## macOS, iOS and Windows (2026-12-28)

- **What is proven**: `pagurus build` for each, and an app that starts, keeps its page's storage and refuses what ADR 0004 says, on GitHub's macOS and Windows runners and in the iOS simulator (`e2e/run.mjs`, `.github/workflows/apps.yml`). A build for an iPhone compiles; none was run. Nothing is signed.
- **A Mac or Windows is needed to build for it.** GitHub's runners do it for who has none, free for a public repository.
- **Native libraries on iOS** are what the build hook gives on the other platforms, a dynamic library, which Flutter puts in the app as a framework. So the static library foreseen above is not needed: what iOS refuses is code that did not come with the app.
- **The loopback origin needs a permission on each Apple system**: `NSAllowsLocalNetworking` (plain http), and in macOS's sandbox the network server and client entitlements. The sandbox stays on, since the Mac App Store requires it.
- **iOS suspends the app** and may take its listening sockets ([TN2277](https://developer.apple.com/library/archive/technotes/tn2277/_index.html)). On return the shell checks that its own port answers, and that it is the shell itself that does (added 2026-12-30), and binds it again if not. If another program has it by then, the page is closed until the port is free: the page's origin, with the keys it keeps, would be that program's. A module has to do the same in its `resume()`, as the chain module does. When WebKit's process for the page has ended, the shell loads the page again where it was.
- **WebView2's data** is in the app's own folder, not the plugin's default, which is named after the program's file and so shared by two apps with the same last word in their ids.
- **The WebView plugin for Windows gets a small fix at build time** (`fixedWebView` in the CLI): it lets Flutter read a frame before it is copied, and a page that stands still then stays half drawn. The build stops doing it once the plugin has changed there.
- Not done: signing and notarisation, app links (so signing in through the browser), an installer or MSIX for Windows, the LLM module.
- Known and left for later (the review before 0.2.0): a page whose process ends again and again is reloaded without limit, and a reload that fails is not tried again; `webviewDebug` does nothing on Windows and is on by default in Apple builds; `web.build` with quotes in it may fail on Windows; the fix to the WebView plugin was only tried without a graphics card.
