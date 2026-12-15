# 11. The LLM module: page-driven model loading behind an OpenAI-compatible endpoint

Status: accepted (2026-12-15, the human asked for the module; the shape decided by the agent, open to revision)

## Context

web-ai-exploration's Android shell ran LiteRT-LM (through `flutter_edge_ai_litertlm`) as an OpenAI-compatible endpoint, with a Flutter screen to pick, download and load the model before opening the page. In pagurus there is no Flutter screen: the page is the UI. Models are large (0.2 to 3 GB), so loading one at app start (ADR 0010 starts every module before the page) would block the page or waste a download.

## Decision

- Module `pagurus_llm_litertlm` (`modules/llm_litertlm`), platforms Android and Linux. Starting it only initialises the engine and binds its port; it is ready in milliseconds.
- The page drives the model through `endpoints.admin`: list (`models`), `load` (download once, then load, in the background), `status` (polled: `downloading` with progress, `loading`, `ready`, `failed`), `unload`. `config.autoload` loads one at start for apps that always want the same model.
- Generation is the OpenAI chat-completions shape at `endpoints.openai`, as web-ai-exploration's endpoint was (json_schema, tools, `usage`, llama.cpp `timings`, `finish_reason: length` for a cut reply), so a page's existing OpenAI-compatible provider works with the base URL and the token as API key.
- The model files live where flutter_edge_ai keeps them (the app's support directory), not in the module's data directory: the engine manages installs, checksums and the active model.
- A Hugging Face token for gated models comes from the page with the `load` request and is not stored; app config is bundled in the app and must not hold secrets.

## Consequences

- This answers ADR 0010's open point for heavy modules without a runtime change: a module can start instantly and load lazily on the page's request.
- One model at a time per app.
- Not yet: streaming (`stream: true`), a local model file (`installModel().fromFile`, for an adb-pushed model), cancelling a download.
