# Burst GPU configuration. Every value can be overridden from the environment,
# e.g.  GPU_TYPE="NVIDIA A100-SXM4-80GB" make up
#
# This mirrors the Trelis "Qwen 3 32B dense FP8 (vLLM)" one-click template
# (https://github.com/TrelisResearch/one-click-llms), rebuilt here so the config
# is versioned, scriptable, and tearable-down from one command.

# --- Pod -------------------------------------------------------------------

POD_NAME="${POD_NAME:-cloud-gpu-vllm}"

# GPU type id, exactly as returned by GET /v2/catalog/gpus.
#   NVIDIA H100 80GB HBM3        H100 SXM,      80GB, ~$2.69/hr community
#   NVIDIA RTX PRO 6000 Blackwell Server Edition  96GB, ~$1.69/hr  (cheaper, newer)
#   NVIDIA A100-SXM4-80GB        A100 SXM,      80GB, ~$1.39/hr  (Ampere: NO native
#                                FP8 — switch MODEL to the bf16 Qwen/Qwen3-32B)
# Trelis tested the FP8 model on 1xH100 SXM, so that is the default.
GPU_TYPE="${GPU_TYPE:-NVIDIA H100 80GB HBM3}"
GPU_COUNT="${GPU_COUNT:-1}"

# COMMUNITY is cheaper; SECURE is more reliable/available. Both bill per second.
CLOUD="${CLOUD:-COMMUNITY}"

# Container disk holds the image (~15GB) plus the HuggingFace weight cache
# (~33GB for Qwen3-32B-FP8). Wiped on teardown — nothing here persists.
CONTAINER_DISK_GB="${CONTAINER_DISK_GB:-80}"

# --- Model / vLLM ----------------------------------------------------------

VLLM_IMAGE="${VLLM_IMAGE:-vllm/vllm-openai:v0.27.0}"
MODEL="${MODEL:-Qwen/Qwen3-32B-FP8}"
API_PORT="${API_PORT:-8000}"

# Context window. Qwen3-32B supports 32k natively (128k with YaRN rope scaling).
MAX_MODEL_LEN="${MAX_MODEL_LEN:-32768}"
GPU_MEM_UTIL="${GPU_MEM_UTIL:-0.92}"

# Tool calling — required by every coding agent worth pointing at this.
# Qwen3 emits Hermes-style tool calls.
TOOL_CALL_PARSER="${TOOL_CALL_PARSER:-hermes}"

# Extra flags appended verbatim to the vLLM server command. Useful additions:
#   --reasoning-parser qwen3     expose <think> blocks as reasoning_content
#   --rope-scaling '{"rope_type":"yarn","factor":4.0,...}'   for 128k context
VLLM_EXTRA_ARGS="${VLLM_EXTRA_ARGS:-}"

# Set to a HuggingFace token if you switch MODEL to a gated repo.
HUGGING_FACE_HUB_TOKEN="${HUGGING_FACE_HUB_TOKEN:-}"

# --- Billing guardrails ----------------------------------------------------
#
# Runpod has no server-side idle timeout for pods (that is a Serverless-only
# feature), so these are enforced by scripts/watchdog.sh running on THIS
# machine. It is a safety net, not a guarantee: if this machine sleeps or is
# powered off, nothing terminates the pod. `make down` is the real control.

# Hard wall-clock cap. The pod is terminated this many hours after creation
# no matter what it is doing.
MAX_HOURS="${MAX_HOURS:-4}"

# Terminate after this many minutes with no inference activity (no running
# requests and no new prompt tokens). Set to 0 to disable idle shutdown.
IDLE_MINUTES="${IDLE_MINUTES:-30}"

# How long to wait for the model to download and load before giving up.
READY_TIMEOUT_MINUTES="${READY_TIMEOUT_MINUTES:-25}"
