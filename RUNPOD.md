# Runpod.IO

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

## What the scripts do

| Command | Script | Notes |
| --- | --- | --- |
| `make up` | `scripts/up.sh` | Preflight → confirm → `POST /v2/pods` → start watchdog → poll `/health` until the model is loaded |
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

**This dies with the machine it runs on.** If the laptop sleeps or reboots, the pod keeps
billing. `make status` says loudly when the watchdog is not running. `make down` remains
the actual control.

Making the cap survive a dead laptop requires the watchdog to run *on* the pod, which the
v2 API cannot express: `ContainerConfig` exposes only `args` (no entrypoint override), and
`vllm/vllm-openai` has `ENTRYPOINT` fixed to the API server, so there is no room to start a
second process. The fix is a small image `FROM vllm/vllm-openai` with an entrypoint that
runs both the server and a self-terminating watchdog — the same custom image that would
carry a Tailscale client. Not built yet.
