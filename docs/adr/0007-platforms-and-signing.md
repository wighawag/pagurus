# 7. Linux and Android first; debug-signed in v1, release signing by reference

Status: accepted (2026-12-15, the human, grilling round 1 Q6 and Q7)

## Decision

- v1 targets Linux and Android (both proven by the spikes and testable here). The design respects iOS's constraints from the start: no loading of arbitrary dynamic libraries (a build hook links a static library there), no exec of helper processes, ATS `NSAllowsLocalNetworking` for loopback HTTP. Then macOS and Windows (WebView2), then iOS.
- v1 builds a Linux bundle plus tarball and an APK signed with the debug key, for sideloading.
- Release signing is configured by reference: `android.signing` names the keystore and alias, and optionally a properties file with the passwords that Gradle reads at build time (pagurus never reads it, so a `.local` file stays unread), else the environment (`PAGURUS_ANDROID_STORE_PASSWORD`, `PAGURUS_ANDROID_KEY_PASSWORD`).
- Later: AAB for Play, Flatpak or AppImage (carrying WebKitGTK), notarisation, store submission.
