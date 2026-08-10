# Burst GPU configuration. Every value can be overridden from the environment,
# e.g.  GPU_TYPE="NVIDIA A100-SXM4-80GB" make up
#
# This mirrors the Trelis "Qwen 3 32B dense FP8 (vLLM)" one-click template
# (https://github.com/TrelisResearch/one-click-llms), rebuilt here so the config
# is versioned, scriptable, and tearable-down from one command.

# --- Pod -------------------------------------------------------------------

POD_NAME="${POD_NAME:-cloud-gpu-vllm}"

# Ordered GPU preference list, most-wanted first. up.sh checks live per-datacenter
# stock and deploys the first candidate it can actually get, so a sold-out top
# choice degrades instead of failing. Ids must match GET /v2/catalog/gpus exactly.
#
# Every entry here must be able to run MODEL. Qwen3-32B-FP8 needs >=80GB VRAM and
# Hopper-or-newer for native FP8, which rules out A100/A6000/L40S — those would
# need the bf16 Qwen/Qwen3-32B instead.
GPU_CANDIDATES="${GPU_CANDIDATES:-NVIDIA H100 80GB HBM3
NVIDIA RTX PRO 6000 Blackwell Server Edition
NVIDIA H100 NVL
NVIDIA H100 PCIe
NVIDIA H200}"

# Accept commas as well as newlines, so a one-off override fits on one line:
#   GPU_CANDIDATES="NVIDIA RTX PRO 6000 Blackwell Server Edition,NVIDIA H200" make up
GPU_CANDIDATES="$(tr ',' '\n' <<<"$GPU_CANDIDATES" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$')"

GPU_COUNT="${GPU_COUNT:-1}"

# COMMUNITY is cheaper; SECURE is Runpod-owned hardware. Network volumes only
# exist in Runpod datacenters, so attaching one forces SECURE (up.sh does this).
CLOUD="${CLOUD:-SECURE}"

# Container disk holds the image (~25GB). Model weights live on the network
# volume when one is attached, so this does not need to fit them.
CONTAINER_DISK_GB="${CONTAINER_DISK_GB:-50}"

# --- Capacity retry ---------------------------------------------------------
#
# Popular GPUs sell out constantly — the console's answer is "hit refresh". This
# automates that: cycle the whole candidate list, sleep, re-check stock, repeat.

# Total time to keep hunting for capacity before giving up. 0 = one pass only.
RETRY_MINUTES="${RETRY_MINUTES:-15}"
RETRY_INTERVAL_SECONDS="${RETRY_INTERVAL_SECONDS:-30}"

# Hard price ceiling for the whole pod ($/hr, GPU_COUNT included). Candidates
# above it are skipped, so falling back down the list can never quietly cost
# more than you agreed to.
MAX_HOURLY_USD="${MAX_HOURLY_USD:-3.50}"

# --- Persistent storage (warm starts) --------------------------------------
#
# A network volume keeps the HuggingFace weight cache between pods, turning a
# ~10min cold download into a ~1min warm load. The volume's datacenter pins
# where the pod can be scheduled, which narrows GPU choice — that tradeoff is
# the whole reason up.sh checks per-datacenter stock.
#
# Leave empty to auto-discover: if the account has exactly one network volume it
# is used. Set to "none" to run without persistent storage (cold start, but the
# pod can land in any datacenter).
NETWORK_VOLUME_ID="${NETWORK_VOLUME_ID:-}"
VOLUME_MOUNT_PATH="${VOLUME_MOUNT_PATH:-/runpod-volume}"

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

# Qwen3 is a hybrid reasoning model: without a reasoning parser its <think>
# block is emitted as ordinary message content, which coding agents then treat
# as part of the answer (aider will happily commit the model's train of thought
# as your commit message). This routes it to the separate `reasoning_content`
# field instead.
#
# Extra flags appended verbatim to the vLLM server command. Other useful ones:
#   --default-chat-template-kwargs '{"enable_thinking":false}'
#       turn thinking off entirely — roughly halves latency per edit, which is
#       usually the better trade for an agent doing many small edits
#   --rope-scaling '{"rope_type":"yarn","factor":4.0,...}'   for 128k context
#
# Runpod passes `args` as one string and splits on whitespace, so JSON values
# here must contain no spaces.
VLLM_EXTRA_ARGS="${VLLM_EXTRA_ARGS:---reasoning-parser qwen3}"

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
IDLE_MINUTES="${IDLE_MINUTES:-60}"

# How long to wait for the model to download and load before giving up.
READY_TIMEOUT_MINUTES="${READY_TIMEOUT_MINUTES:-25}"
