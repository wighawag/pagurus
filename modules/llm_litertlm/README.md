# pagurus_llm_litertlm

A pagurus module: an on-device LLM (LiteRT-LM through `flutter_edge_ai` and `flutter_edge_ai_litertlm`) as an OpenAI-compatible endpoint on loopback. The engine code is web-ai-exploration's Android shell (`app/lib/native_model.dart`, `app/lib/server.dart`, measured on a Pixel 8a with Gemma 4), with model choice and loading moved from a Flutter screen to HTTP, since in pagurus the page is the UI.

## Endpoints

From the manifest: `endpoints.openai` (`http://127.0.0.1:<port>/v1`) and `endpoints.admin` (`.../model`). Every request needs the page's token as `authorization: Bearer <token>` (`authHeaders()` in @pagurus/client; an OpenAI client sends it as its API key).

- `GET admin/models`: the models the page may load: `id` (catalog id), `name`, `license`, `sizeBytes`, `installed`, `loaded`.
- `POST admin/load {"model", "backend": "gpu"|"cpu", "maxTokens", "hfToken"}`: downloads the file once (into the app's storage, managed by flutter_edge_ai), then loads it, in the background: answers 202 with the status. `hfToken` is only for models gated on Hugging Face (the Gemma 3 builds); the module does not keep it.
- `GET admin/status`: `state` (`idle`, `downloading` with `progress` 0 to 1, `loading`, `ready`, `failed` with `error`), `model`, `backend` (the one the engine actually chose), `last` (the last generation's tokens and speeds).
- `POST admin/unload`.
- `GET openai/models` (the loaded model), `POST openai/chat/completions`: `messages` (system, user, assistant with `tool_calls`, tool), `max_tokens`, `temperature`, `response_format: {type: json_schema}` (LiteRT-LM constrained decoding, the schema cut to the dialect it enforces), `tools` and `tool_choice` (native tool calling). Answers with `usage` and llama.cpp-style `timings` (`predicted_per_second`, `prompt_per_second`). A reply cut by the output cap comes back as what was written with `finish_reason: length`, not an error. Without a loaded model: 409 `model_not_loaded`. No streaming yet (`stream: true` is refused).

Generations are serialized: one at a time, in arrival order.

## Config (`modules.<id>.config`)

- `models`: catalog ids the page may load (default: every LiteRT-LM language model in `flutter_edge_ai_litertlm`'s catalog). Ungated on Hugging Face as of 1.21: Qwen3 0.6B, LFM 2.5 230M, Gemma 4 E2B and E4B, Qwen 2.5 1.5B, SmolLM3 3B and others; gated: Gemma 3 (needs `hfToken`).
- `autoload`: `{model, backend, maxTokens}` loaded in the background at start.
- `maxTokens`: default context size (8192).
- `port`: fixed port, default any free one.

## Platforms

Android (arm64) and Linux (x64), measured; flutter_edge_ai_litertlm also runs on iOS, macOS and Windows, not tried here. Its build hook downloads the LiteRT-LM native libraries (checksummed) from the package's GitHub releases into `~/.cache/litertlm_dart/native` at build time.

## Measured

`examples/hello-llm`, Qwen3 0.6B (`dynamic-int4`, 0.34 GB), CPU, one short question (25 prompt tokens, 16 output):

| | decode | prefill | reply |
| --- | ---: | ---: | ---: |
| Linux (Ryzen 9 9955HX, Xvfb) | 50 tok/s | 71 tok/s | 0.7 s |
| Pixel 8a (Tensor G3) | 20.6 tok/s | 20 tok/s | 2.6 to 2.8 s |

On the Pixel 8a the first launch downloaded and loaded the model in 23 s (Wi-Fi); the next launch reused the installed file and was ready 2.5 s after the shell (loading only).

web-ai-exploration measured Gemma 4 E2B on a Pixel 8a's GPU through the same engine: decode 11.3 tokens/s, prefill about 660 tokens/s (`docs/android-shell.md`).
