# Runpod.IO

Measured startup timings, costs, and observed availability live in
[docs/timings.md](docs/timings.md) — read that before assuming a restart is cheap.

## Quick start

```bash
echo 'RUNPOD_API_KEY=...' > .env    # already gitignored
make up                            # confirms cost, provisions, waits for load
make chat                          # smoke test
eval "$(make env)"                 # point OpenAI-compatible tools at it
make down                          # TERMINATE — stops billing
```

`make up` refuses to start if a pod is already running (tracked or orphaned), prints
the hourly rate and the worst-case spend before asking for confirmation, and will not
bill non-interactively unless you pass `-y`.

## Trelis Template

The starting point was the vLLM Qwen 3 32B template from
[Trelis](https://github.com/TrelisResearch/one-click-llms)
([one-click deploy](https://console.runpod.io/deploy?template=sybrm5hsk7), tested on 1xH100 SXM).

Trelis' template config lives inside Runpod's template store and is not readable via the
API for templates you do not own, and their repo does not publish the docker command. So
`config.sh` rebuilds an equivalent from scratch — same image family, same model, same
recommended GPU — with the advantage that it is versioned here and driven by one command.

### About

Runs the docker container for vLLM, allowing inference on any Huggingface model.
Prepared by Trelis Research. Find us on: YouTube, HuggingFace, GitHub.

### Recommended GPU setup

Run on 1x A6000 or 1x A100 SXM or 1x H100. Set `--tp` to the number of GPUs you have,
if more than one (`GPU_COUNT` in `config.sh` does this automatically).

Note that `Qwen/Qwen3-32B-FP8` needs Hopper or newer for native FP8. On Ampere (A100,
A6000) switch `MODEL` to the bf16 `Qwen/Qwen3-32B`, which needs ~64GB of VRAM.

### Configuration

Adjust your model in `config.sh` (`MODEL`), not in the Runpod console. Port 8000 is
exposed over Runpod's HTTPS proxy. Add `HUGGING_FACE_HUB_TOKEN` to `.env` if you switch
to a gated model.

Once up and running you can query it with any OpenAI-compatible client:

```bash
curl -X POST https://<POD-ID>-8000.proxy.runpod.net/v1/chat/completions \
  -H "Authorization: Bearer $VLLM_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "Qwen/Qwen3-32B-FP8",
    "messages": [
      { "role": "user", "content": "San Francisco is a" }
    ],
    "max_tokens": 250,
    "temperature": 0
  }'
```

## Capacity: the GPU you want is usually sold out

Popular GPUs come and go minute to minute — the console's only advice is to hit
refresh. `up.sh` automates that instead:

1. `GPU_CANDIDATES` in `config.sh` is an ordered preference list, not a single GPU.
2. Before deploying it reads live stock from
   `GET /v2/catalog/gpus?include=AVAILABILITY`, which reports availability
   **per datacenter** (`NONE`/`LOW`/`MEDIUM`/`HIGH`).
3. It walks the list and deploys the first candidate it can actually get, skipping
   anything reading `NONE` or priced over `MAX_HOURLY_USD`.
4. If the whole list is exhausted it sleeps `RETRY_INTERVAL_SECONDS` and re-checks,
   for up to `RETRY_MINUTES`. Nothing is created and nothing is billed while it waits.

Stock is a lagging snapshot, so `LOW` frequently still fails to allocate — a failed
create costs nothing and just advances to the next candidate. If every candidate reads
`NONE`, one probe of the top choice is attempted anyway per round, since the catalog is
sometimes staler than reality.

`make gpus` shows the same view by hand: what is in stock in your region, at what price,
and which other regions have it. Use it when the candidate list needs rethinking.

### Swapping the GPU

Preference order is just the order of the lines. For a permanent change, reorder or edit
`GPU_CANDIDATES` in `config.sh`. For one run only, override it in the environment —
commas work so it stays on one line, and the first entry wins when it is in stock:

```bash
GPU_CANDIDATES="NVIDIA RTX PRO 6000 Blackwell Server Edition" make up   # force one GPU
GPU_CANDIDATES="NVIDIA RTX PRO 6000 Blackwell Server Edition,NVIDIA H100 80GB HBM3" make up
MAX_HOURLY_USD=5 make up          # let the pricier fallbacks through
```

Ids must match `GET /v2/catalog/gpus` exactly; `make gpus-all` prints the valid ones.
Swapping the GPU on a *running* pod means `make down` then `make up` — with the network
volume attached the weights are already cached, so coming back up is a warm start.

Note that every entry in `GPU_CANDIDATES` must be able to *run the model*.
`Qwen3-32B-FP8` needs ≥80GB VRAM and Hopper-or-newer for native FP8, which is why
A100/A6000/L40S are absent despite being cheap and often available — they would need the
bf16 `Qwen/Qwen3-32B` instead.

## Persistent weights and warm starts

`config.sh` picks up a network volume automatically when the account has exactly one
(set `NETWORK_VOLUME_ID` to choose explicitly, or `none` to opt out). When one is
attached, `up.sh`:

- mounts it at `VOLUME_MOUNT_PATH` (`/runpod-volume`),
- sets `HF_HOME` there, so downloaded weights survive teardown — the next `make up` is a
  warm load instead of a ~33GB download,
- pins `dataCenterIds` to the volume's datacenter, and
- forces `CLOUD=SECURE`, because community hosts cannot mount network volumes.

**The volume constrains the GPU choice**, which is the whole reason for the
per-datacenter stock check above: a pod can only mount a volume in its own region. The
tradeoff is real in both directions — a region with the volume but no GPUs is as useless
as a GPU with no cached weights. `NETWORK_VOLUME_ID=none` trades warm starts for a search
across every region.

Size the volume for the weights: `Qwen3-32B-FP8` is ~33GB, so a 50GB volume holds exactly
one such model plus headroom. The volume bills continuously, unlike the pod.

## Driving it from a CLI agent

[aider](https://aider.chat) is the quickest thing to get working, and the exports from
`make env` are exactly the ones it reads:

```bash
uv tool install --force --python python3.12 --with pip aider-chat@latest
eval "$(make env)"
aider --model "openai/$OPENAI_MODEL"
```

The `openai/` prefix is required — it tells litellm to use the OpenAI protocol against
`OPENAI_API_BASE` rather than looking the model up in its registry.

Aider is the pragmatic first choice for a self-hosted 32B because it edits through
search/replace blocks in ordinary message content rather than long chains of native tool
calls, which is the part open models are weakest at. Tool calling *does* work here
(`--enable-auto-tool-choice --tool-call-parser hermes` is set, verified returning
`finish_reason: tool_calls`), so fully agentic TUIs like
[opencode](https://github.com/sst/opencode) (`npm i -g opencode-ai`) or
[goose](https://github.com/block/goose) are viable too — they just lean harder on the
model's weakest axis.

Anything speaking the OpenAI protocol works the same way: set the base URL to
`https://<POD-ID>-8000.proxy.runpod.net/v1`, the key to the token in `.pod`, and the model
to `Qwen/Qwen3-32B-FP8`.

## What the scripts do

| Command | Script | Notes |
| --- | --- | --- |
| `make up` | `scripts/up.sh` | Preflight → confirm → hunt for capacity → `POST /v2/pods` → start watchdog → poll `/health` until the model is loaded |
| `make gpus` | `scripts/gpus.sh` | Live stock for the candidate list, by region (`--all` for the full catalog) |
| `make status` | `scripts/status.sh` | Every live pod on the account, `$/hr`, uptime, accrued cost, watchdog liveness |
| `make logs` / `make follow` | `scripts/logs.sh` | Reads the pod's SSE log stream |
| `make chat` | `scripts/chat.sh` | One chat completion against the endpoint |
| `make env` | `scripts/env.sh` | `OPENAI_BASE_URL` / `OPENAI_API_KEY` exports |
| `make down` | `scripts/down.sh` | `DELETE /v2/pods/{id}`, kills the watchdog, reports what the run cost |

State for the current pod (id, generated API key, start time, hourly rate) lives in
`.pod`, mode 600 and gitignored.

## Access is over the Runpod HTTPS proxy

Any `/http` port is published at `https://<POD-ID>-<PORT>.proxy.runpod.net` with no
authentication in front of it — **anyone who learns the pod id can reach the endpoint**.
So `up.sh` generates a random bearer token per pod and starts vLLM with `VLLM_API_KEY`
set; every request must carry `Authorization: Bearer <token>`.

The `ssh -L 8000:localhost:8000` idea from the README is not available with this image:
`vllm/vllm-openai` does not run an sshd, and Runpod's SSH access depends on the image
honouring the `PUBLIC_KEY` convention (official `runpod/*` images do). The proxy works
from any network and needs no tunnel, so it supersedes that plan. Tailscale would need a
custom image too — see below.

## Billing guardrails, and their limits

Runpod has **no server-side idle timeout for pods** — `idleTimeout` in the API is a
Serverless-only field, confirmed against `https://api.runpod.io/v2/openapi.json`. So the
caps are enforced by `scripts/watchdog.sh`, which `up.sh` starts in the background on the
local machine. It polls the pod every 60s and terminates it when:

- wall-clock exceeds `MAX_HOURS` (default 4), or
- vLLM reports no running/waiting requests and no new prompt tokens for `IDLE_MINUTES`
  (default 30). The idle clock only starts once the server has answered at least once, so
  a long weight download never trips it.

`MAX_HOURLY_USD` (default $3.50) is the third cap: any candidate priced above it is
skipped, so falling down the preference list can never quietly cost more than the number
you agreed to at the prompt.

**This dies with the machine it runs on.** If the laptop sleeps or reboots, the pod keeps
billing. `make status` says loudly when the watchdog is not running. `make down` remains
the actual control.

Making the cap survive a dead laptop requires the watchdog to run *on* the pod, which the
v2 API cannot express: `ContainerConfig` exposes only `args` (no entrypoint override), and
`vllm/vllm-openai` has `ENTRYPOINT` fixed to the API server, so there is no room to start a
second process. The fix is a small image `FROM vllm/vllm-openai` with an entrypoint that
runs both the server and a self-terminating watchdog — the same custom image that would
carry a Tailscale client. Not built yet.
