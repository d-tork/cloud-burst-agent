.PHONY: help up up-yes down status gpus logs follow chat env check

help:
	@echo "Burst GPU — Qwen3-32B-FP8 on Runpod via vLLM"
	@echo
	@echo "  make up       provision the pod and wait for the model to load"
	@echo "  make gpus     which candidate GPUs are in stock, and where"
	@echo "  make status   what is running and what it has cost"
	@echo "  make chat     one-shot smoke test against the endpoint"
	@echo "  make env      shell exports for OpenAI-compatible clients"
	@echo "  make logs     recent pod logs        (make follow to tail)"
	@echo "  make down     TERMINATE the pod and stop billing"
	@echo
	@echo "Config lives in config.sh; the API key in .env"

up:
	@scripts/up.sh

# Non-interactive: skips the billing confirmation. Use deliberately.
up-yes:
	@scripts/up.sh -y

down:
	@scripts/down.sh

status:
	@scripts/status.sh

gpus:
	@scripts/gpus.sh

gpus-all:
	@scripts/gpus.sh --all

logs:
	@scripts/logs.sh 200

follow:
	@scripts/logs.sh 50 -f

chat:
	@scripts/chat.sh

env:
	@scripts/env.sh

# Syntax-check every script without touching the API.
check:
	@for f in scripts/*.sh; do bash -n "$$f" && echo "ok  $$f"; done
