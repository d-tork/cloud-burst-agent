#!/usr/bin/env bash
# Show every pod on the account, what it is costing, and whether the local
# watchdog is still alive.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need curl
need jq
load_env

if pods="$(rp_read "/pods")"; then
  live="$(jq -r '[.pods[]? | select(.status != "TERMINATED")] | length' <<<"$pods")"
else
  # Never downgrade "could not check" into "nothing is billing".
  pods=""; live="unknown"
fi

if [[ "$live" == "unknown" ]]; then
  printf '\n  %sCould not reach Runpod — cannot confirm what is running.%s\n' "$C_YEL" "$C_OFF" >&2
  printf '  Check https://console.runpod.io/pods before assuming nothing is billing.\n\n' >&2
elif [[ "$live" == "0" ]]; then
  ok "no live pods — nothing is billing"
else
  printf '\n%-16s %-14s %-22s %-10s %s\n' "POD" "STATUS" "GPU" "\$/HR" "UPTIME" >&2
  jq -r '.pods[]? | select(.status != "TERMINATED")
         | [ .id, .status, ((.gpu.count|tostring) + "x " + (.gpu.id // "?")),
             (.cost|tostring), ((.runtime.uptime // 0)|tostring) ] | @tsv' <<<"$pods" \
  | while IFS=$'\t' read -r id status gpu cost uptime; do
      printf '%-16s %-14s %-22s %-10s %s\n' \
        "$id" "$status" "${gpu:0:22}" "\$$cost" "$(fmt_duration "$uptime")" >&2
    done
  printf '\n' >&2
fi

if load_state; then
  url="$(proxy_url "$POD_ID" "$API_PORT")"
  secs=$(( $(date -u +%s) - ${CREATED_AT:-$(date -u +%s)} ))
  spent="$(jq -rn --argjson h "${HOURLY_USD:-0}" --argjson s "$secs" '$h * $s / 3600 | .*100|round/100')"
  cat >&2 <<EOF
  tracked pod  $POD_ID  ($MODEL)
  endpoint     $url/v1
  elapsed      $(fmt_duration "$secs")  ~\$$spent so far
EOF
  if [[ -f "$WATCHDOG_PID_FILE" ]] && kill -0 "$(cat "$WATCHDOG_PID_FILE")" 2>/dev/null; then
    printf '  watchdog     %salive%s (pid %s)\n' "$C_GRN" "$C_OFF" "$(cat "$WATCHDOG_PID_FILE")" >&2
  else
    printf '  watchdog     %sNOT RUNNING — nothing will auto-terminate this pod%s\n' \
      "$C_YEL" "$C_OFF" >&2
  fi
  printf '\n' >&2
elif [[ "$live" != "0" && "$live" != "unknown" ]]; then
  warn "pods are running but none are tracked locally — terminate with: scripts/down.sh <pod-id>"
fi
