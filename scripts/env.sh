#!/usr/bin/env bash
# Print shell exports pointing an OpenAI-compatible client at the live pod.
#
#   eval "$(scripts/env.sh)"
#
# Then any tool that honours OPENAI_BASE_URL / OPENAI_API_KEY (opencode, aider,
# the openai SDK, ...) will talk to the burst GPU.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_state

url="$(proxy_url "$POD_ID" "$API_PORT")"

cat <<EOF
export OPENAI_BASE_URL="$url/v1"
export OPENAI_API_BASE="$url/v1"
export OPENAI_API_KEY="$VLLM_API_KEY"
export OPENAI_MODEL="$MODEL"
EOF
