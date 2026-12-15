# hello llm

A plain web page packaged by pagurus with the llm-litertlm module. It lists the models the module allows (`pagurus.json`), downloads and loads one (progress polled from the module), and asks it a question through the OpenAI-compatible endpoint, showing the decode speed.

`pagurus.json` autoloads Qwen3 0.6B on the CPU (about 340 MB, downloaded once from Hugging Face into the app's storage; Gemma 3 is gated there, so it would need the page to pass `hfToken`) and starts the page with `?autorun=1`, so the page asks its default prompt as soon as the model is ready and logs `PAGURUS_LLM_RESULT {...}` (Linux: stdout; Android: `adb logcat -s flutter`). Remove `autoload` and `startPath` for an app where the user picks the model.

```sh
../../bin/pagurus run linux
../../bin/pagurus run android
```
