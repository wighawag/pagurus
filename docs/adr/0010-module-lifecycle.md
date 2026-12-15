# 10. Module lifecycle in v1: all started before the page, stopped on exit

Status: accepted (2026-12-15, decided by the agent under the human's "go", open to revision)

## Decision

- The runtime binds the page's origin, then starts every module in parallel, then loads the page: the page never sees a module still starting. A module that throws is `failed` in the manifest (with its error) and the others still run.
- Each module instance gets its own data and cache directories (`<app support>/modules/<id>`, `<app cache>/modules/<id>`).
- `pause()` and `resume()` follow the app's lifecycle (mobile background); the default keeps running. `stop()` runs when the window closes (desktop, through Flutter's exit request) or the engine detaches.
- Not in v1: modules started on demand, a page-facing start/stop endpoint, and restarting a module that dies. A heavy module starts instantly and loads its weight when the page asks (the LLM module does: ADR 0011).

## Consequences

- Boot cost is the slowest module's start (the chain: under 1 ms to start, about 5 ms to open a world; the whole shell boot measured 5 to 21 ms on Linux before the page loads).
- A heavy module must start fast and load lazily itself, until on-demand starts exist.
