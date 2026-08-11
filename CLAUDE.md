# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project status

Steps 2-6 of the workflow below are implemented as bash + `curl` against the Runpod REST
v2 API (`https://api.runpod.io/v2`, spec at `/openapi.json`). No test suite yet;
`make check` syntax-checks every script without touching the API.

- `config.sh` — all tunables (GPU candidate list, model, vLLM flags, billing caps, network volume). Env vars override.
- `scripts/lib.sh` — shared helpers: `.env` loading, the `rp`/`rp_try` API wrappers, `.pod` state file.
- `scripts/{up,down,status,gpus,logs,chat,env,watchdog}.sh` — one concern each, all driven by the `Makefile`.
- `RUNPOD.md` — how it works, plus the two known gaps (watchdog dies with the local machine; no SSH/Tailscale without a custom image).

Two API details that are easy to get wrong: REST v2 list endpoints return a
resource-named key (`{"pods": []}`, `{"gpus": []}`, `{"networkVolumes": []}`), **not**
`items` — the MCP tools normalize this, raw `curl` does not. And GPU stock must be read
per-datacenter from `/v2/catalog/gpus?include=AVAILABILITY`, because a network volume
pins the pod to its own region.

`.env` holds `RUNPOD_API_KEY` and is gitignored, as is `.pod` (which holds the generated
per-pod vLLM bearer token). Never print either into a commit, log, or artifact.

## Intent

The goal is a "burst capability" workflow: when a coding task is too large for the user's local (smaller) GPU running Ollama, spin up a cloud GPU on demand (currently via runpod.io), serve a large model through vLLM behind an OpenAI-compatible API, connect to it from the local machine, do the work with a coding agent, then tear the cloud instance down to stop billing.

Planned shape of the workflow (not yet implemented):
1. Detect that a task exceeds local Ollama capacity.
2. Provision a runpod GPU instance, either via a script (with guardrails to avoid runaway billing) or manually through the runpod.io console.
3. On the runpod instance, run a setup script (to live on persistent runpod storage) that installs and configures `vllm` and serves a model (e.g. `vllm serve qwen/qwen3-32b`).
4. Connect from the local machine to the remote API endpoint — either via Tailscale (own tailnet or ephemeral nodes) or an SSH local port-forward (`ssh -L 8000:localhost:8000 runpod`).
5. Point a coding agent (candidates under consideration: Open WebUI, Herdr, OpenCode) at the OpenAI-compatible endpoint and work.
6. Tear down the runpod instance promptly to stop billing.

When implementing pieces of this system, favor scripts/tooling that make step 2 (provisioning) and step 6 (teardown) fast and hard to forget, since runaway cloud GPU billing is an explicit concern called out by the user.
