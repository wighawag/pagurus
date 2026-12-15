# 1. A Flutter host around a WebView

Status: accepted (2026-12-15, the human, grilling round 1 Q1)

## Context

The UI of an app pagurus packages is the web app itself; the native side only hosts it and runs modules. conquest spike 11 measured Flutter (with `webview_all`) on Linux and Android and noted that Tauri 2 would be smaller (an APK of about 5 MB instead of 20) with a Rust node linked directly. Flutter brings its plugin ecosystem, and one planned module needs it: the on-device LLM (`flutter_edge_ai_litertlm`, LiteRT-LM), which web-ai-exploration runs from a Flutter shell.

## Decision

The host is a Flutter app with a WebView (`webview_all`: WebKitGTK on Linux, the system WebView on Android, WKWebView and WebView2 later). Module cores stay framework-agnostic where it is cheap (the chain is a Rust crate with its own server, usable as a standalone binary), so a Tauri host stays possible later without rewriting them.

## Consequences

- About 15 MB of Flutter engine and Dart code in every app.
- The Linux app depends on the system's GTK 3 and WebKitGTK 4.1 (a Flatpak or AppImage would carry them).
- Modules can use any Flutter plugin.
