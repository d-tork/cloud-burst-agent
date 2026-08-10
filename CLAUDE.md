# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project status

This repository is in the brainstorming/planning stage — it currently contains only `README.md` and no code, scripts, or configuration. There are no build, lint, or test commands yet because nothing has been implemented.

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
