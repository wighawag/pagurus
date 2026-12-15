# 8. Updating the web app without a store release: designed now, built after v1

Status: accepted as a direction (2026-12-15, the human, grilling round 1 Q8); not built

## Design

- The app checks an update URL from its config for a newer web bundle: a zip plus a manifest signed with an ed25519 key whose public half is in the app's config.
- The shell verifies it, unpacks it beside the bundled one (the runtime already unpacks per content-hash version) and switches at the next launch; the bundled page stays as the fallback, and a bundle that fails to boot (no "booted" signal from the page within a timeout) is rolled back.
- Each bundle declares the modules and module versions it needs; the shell refuses one needing a module, or a version of it, that the app does not carry. Modules are native and change only with a store release.
- Stores allow interpreted-code updates that do not change the app's purpose; the bundled page is what review sees.

## Consequences for v1

- The page's origin is fixed and its version is a content hash, so an update keeps the page's storage.
- `app.json` will gain the update URL and public key; nothing in v1 depends on them.
