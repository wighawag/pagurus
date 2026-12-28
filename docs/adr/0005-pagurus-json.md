# 5. The web app declares itself in pagurus.json

Status: accepted (2026-12-15, the human, grilling round 1 Q4); the file and most of its fields are optional since 0012

## Decision

A JSON file, `pagurus.json`, beside the web app (schema: `schema/pagurus.schema.json`): `id` (reverse domain, also the Android application id), `name`, `version` (pubspec form), `port` (optional), `web` (`dir`, optional `build` command, `fallback` (the SPA fallback file: `index.html` by default, `404.html` for SvelteKit's adapter-static, null for none), `startPath`), `platforms`, `modules` (`<id>: {package, path | git | version, config}`), `android` (`minSdk`, `abis`, `signing`), `webviewDebug`. Module config is passed verbatim to the module, which validates it (its schema is in its `pagurus_module.json`).

JSON rather than YAML or TypeScript: an editor completes it from the schema, and the Dart CLI needs no JS toolchain to read it.
