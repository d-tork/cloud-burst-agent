# Measured behaviour — 2026-08-10

Real numbers from the first end-to-end runs, so future-me does not have to re-derive
them. Everything here was measured, not estimated.

Setup under test:

| | |
| --- | --- |
| Model | `Qwen/Qwen3-32B-FP8` (32.07 GiB of weights) |
| Image | `vllm/vllm-openai:v0.27.0` |
| GPU | 1x H100 SXM 80GB, SECURE cloud, US-NE-1 |
| Storage | 50GB STANDARD network volume `olx3mldxvt`, mounted at `/runpod-volume` |
| Client | aider 0.86.2 via the Runpod HTTPS proxy |

## Startup: ~8.5 minutes to first token, warm or cold

Pod `kc3lhnjn8eviid`, a **warm** start (weights already cached on the volume): **8m31s**
from `POST /v2/pods` to `/health` returning 200.

| Phase | Duration | Cached by the network volume? |
| --- | --- | --- |
| Image pull + container start | ~3m50s | **No** — container disk is ephemeral |
| Weight load from volume | 1m05s | **Yes** — zero download |
| Engine init (compile 38s, graph capture 17s, profile/KV cache/warmup) | 3m06s | Partly (see `VLLM_CACHE_ROOT` below) |
| Slack / polling granularity | ~30s | — |

Supporting log lines:

```
[default_loader.py:430] Loading weights took 60.61 seconds
[model_runner.py:329]  Model loading took 32.07 GiB and 67.581994 seconds
[monitor.py:53]        torch.compile took 38.16 s in total
[model_runner.py:791]  Graph capturing finished in 17 secs, took 2.12 GiB
[core.py:348]          init engine (profile, create kv cache, warmup model) took 186.09 s
```

### What the volume actually buys

The volume eliminates the ~33GB weight download, worth roughly 5–10 minutes on a cold
start. It does **not** help with the two other big chunks:

- **Image pull (~3m50s).** The `vllm/vllm-openai` image is ~25GB and lands on the
  ephemeral container disk. A new pod usually gets a different physical machine, so this
  is paid every time and there is no obvious way around it short of a smaller image.
- **Engine init (~3m06s).** `HF_HOME` does nothing for this. `VLLM_CACHE_ROOT` defaults
  to `~/.cache/vllm` on the ephemeral disk, so the 38s `torch.compile` result was being
  thrown away on every start — `up.sh` now points it at `/runpod-volume/vllm-cache`,
  which should recover ~40s. Not yet re-measured.

**Planning rule of thumb: ~8 min warm, ~15 min cold.** Do not expect a fast restart just
because the weights are cached.

## Cost

| | |
| --- | --- |
| H100 SXM 80GB, SECURE, US-NE-1 | $3.29/hr |
| RTX PRO 6000 Blackwell 96GB, SECURE | $2.09/hr — cheaper, more VRAM, usually better stocked in US-NE-1 |
| Observed run: pod `1vvfo5ked7dgqu` | 22 min → $1.26 |

At ~8.5 min of startup per launch, roughly **$0.47 of every H100 launch is spent booting**
before the first token. Cycling the pod to change a flag is not free — batch config
changes rather than restarting repeatedly.

## GPU availability in US-NE-1

The network volume pins the pod to US-NE-1, which sharply narrows GPU choice. Observed
over ~30 minutes:

- H100 SXM flipped between `NONE` and `LOW` several times within minutes.
- RTX PRO 6000 Blackwell was consistently `LOW` — the most reliable option in this region.
- H100 NVL, H100 PCIe, H200 were `NONE` throughout.
- Catalog stock is a *lagging* indicator: one deploy succeeded on H100 SXM while the
  catalog was reporting `NONE` for it. This is why `up.sh` probes the top candidate anyway
  when every candidate reads `NONE`.

A volume's datacenter is immutable — changing regions means creating a new volume.

## Qwen3 reasoning tokens leak into message content

Without a reasoning parser, Qwen3's `<think>` block is emitted as ordinary message
content. This is not cosmetic — aider committed the model's entire train of thought as a
git commit message:

```
Commit a768110 <think>
Okay, let's see. The user provided a diff for a new file hello.py that adds a
greet function. The task is to generate a commit message based on this diff.
...
```

Fixed by adding `--reasoning-parser qwen3` (a registered parser in vLLM v0.27.0), which
routes it out of `content`. Verified after the fix: content came back as a clean
`WORKING` with no `</think>` prefix.

The field is **`message.reasoning`**, not `message.reasoning_content`. Full key set on a
v0.27.0 response: `annotations, audio, content, function_call, reasoning, refusal, role`.

### Thinking is expensive, and truncation yields `content: null`

Thinking still happens and still costs tokens. Same trivial prompt
("Say hi in 3 words"), measured:

| Mode | completion tokens | `content` |
| --- | --- | --- |
| Thinking (default) | 380 | `"Hi, hello, hey!"` (1454 chars of `reasoning`) |
| `enable_thinking: false` | 4 | `"Hello there!"` |

That is ~95x the tokens for the same answer. Worse, **if `max_tokens` runs out before the
model closes its `<think>` block, `content` is `null`** and `finish_reason` is `length` —
the request looks empty rather than truncated. Measured: the same prompt at
`max_tokens: 300` and `max_tokens: 800` both returned `content: null`; it only produced an
answer at 2000.

Any client that sets a modest `max_tokens` will therefore appear broken. Disable thinking
server-side unless you specifically want it:

```
--default-chat-template-kwargs '{"enable_thinking":false}'
```

Per-request, clients that allow extra body fields can send
`"chat_template_kwargs": {"enable_thinking": false}` instead.

Runpod passes `args` as a single string and splits on whitespace, so JSON values in
`VLLM_EXTRA_ARGS` must contain no spaces.

## Tool calling works

Probed directly against the endpoint with a single-function `tools` payload:

```json
{"finish":"tool_calls",
 "tool_calls":[{"function":{"name":"list_dir","arguments":"{\"path\": \"/etc\"}"}}]}
```

`--enable-auto-tool-choice --tool-call-parser hermes` is doing its job, so fully agentic
TUIs (opencode, goose) are viable, not just aider's search/replace edit format.

## aider works out of the box

```bash
uv tool install --force --python python3.12 --with pip aider-chat@latest
eval "$(make env)"
aider --model "openai/$OPENAI_MODEL"
```

Verified end to end: aider wrote and committed a correct `hello.py` through the endpoint.
The `openai/` prefix is required — it tells litellm to use the OpenAI protocol against
`OPENAI_API_BASE` instead of looking the model up in its registry. `make env` exports
exactly the variables aider reads.

## API gotchas worth remembering

- REST v2 list endpoints return a resource-named key — `{"pods": []}`, `{"gpus": []}`,
  `{"networkVolumes": []}` — **not** `items`. The MCP tools normalize this; raw `curl`
  does not. Getting this wrong made `status.sh` report "no live pods — nothing is billing"
  while a pod was running.
- Per-datacenter stock only appears with `GET /v2/catalog/gpus?include=AVAILABILITY`.
- Pods have no server-side idle timeout; `idleTimeout` is Serverless-only.
- `ContainerConfig` exposes `args` but no entrypoint override, which is why the billing
  watchdog cannot run inside the vLLM container.
