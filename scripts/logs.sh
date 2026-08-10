#!/usr/bin/env bash
# Print the pod's container + system logs.
#
# Usage: scripts/logs.sh [tail-lines] [-f]
#   scripts/logs.sh          last 200 lines, then exit
#   scripts/logs.sh 50       last 50 lines, then exit
#   scripts/logs.sh 50 -f    follow until Ctrl-C

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need curl
need jq
load_env
require_state

tail_lines="${1:-200}"
follow=0
[[ "${2:-}" == "-f" || "${1:-}" == "-f" ]] && follow=1
[[ "$tail_lines" == "-f" ]] && tail_lines=200

# The endpoint is an endless SSE stream; without -f we take a short snapshot.
timeout_args=()
(( follow )) || timeout_args=(--max-time 12)

curl --silent --show-error --no-buffer "${timeout_args[@]}" \
  -H "Authorization: Bearer $RUNPOD_API_KEY" \
  -H "Accept: text/event-stream" \
  "$RUNPOD_API/pods/$POD_ID/logs?tail=$tail_lines" \
| while IFS= read -r line; do
    [[ "$line" == data:* ]] || continue
    jq -r '"\(.ts // "") [\(.source // "?")] \(.line // "")"' <<<"${line#data: }" 2>/dev/null \
      || printf '%s\n' "${line#data: }"
  done
