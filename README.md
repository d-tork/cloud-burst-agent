# Cloud GPU

This is an experiment to see how easily and how quickly I can spin up a cloud GPU (currently via `https://runpod.io`)
and put it to work as an agentic AI platform for coding tasks. This is intended as a "burst" capability to supplement
my smaller local GPU.

## Status

Implemented — see [RUNPOD.md](RUNPOD.md). `make up` provisions the pod and waits for the
model; `make down` terminates it. `make status` shows what is billing.

## General scaffolding brainstorm

```text
Runpod -> `pip install vllm` -> `vllm serve qwen/qwen3-32b`
 |
 |--> tailscale : install and authenticate to my own Tailnet (OR ephemeral nodes?)
 |
 | (alternatively
 |
 |--> ssh -L 8000:localhost:8000 runpod
```

Once the model is running on runpod and being served by vllm and ready to receive requests through an OpenAI-compatible
API endpoint, on the other/user end I need to find the best coding agent:
    - Open WebUI?
    - Herdr?
    - OpenCode?

## Workflow

My intended workflow is to 
1. realize that a given coding task is too large for my local ollama
2. either 
    1. execute a script that starts up a runpod (within certain parameters, and with some authentication step...don't let billing run loose)
    2. log into the runpod.io console and start one myself
3. execute script living on my persistent runpod storage, which installs and configures everything needed to start serving on ephemeral infrastructure
4. open the coding agent and start working
5. with one or two commands or clicks, immediately bring down the runpod and stop the billing
