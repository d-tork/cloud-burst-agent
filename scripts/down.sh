#!/usr/bin/env bash
# Terminate the burst pod and stop billing.
#
# Usage: scripts/down.sh [pod-id]
#   With no argument, terminates the pod recorded in .pod.
#   Pass an explicit id to kill an untracked/orphaned pod.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need curl
need jq
load_env

target="${1:-}"

if [[ -z "$target" ]]; then
  require_state
  target="$POD_ID"
fi

# Stop the watchdog first so it cannot race us or complain about a missing pod.
if [[ -f "$WATCHDOG_PID_FILE" ]]; then
  kill "$(cat "$WATCHDOG_PID_FILE")" 2>/dev/null || true
  rm -f "$WATCHDOG_PID_FILE"
fi

info "terminating $target..."
if rp DELETE "/pods/$target" >/dev/null 2>&1; then
  ok "pod $target terminated — billing stopped"
else
  # Already gone is a success as far as billing is concerned.
  status="$(rp GET "/pods/$target" 2>/dev/null | jq -r '.status // "GONE"')" || status="GONE"
  if [[ "$status" == "GONE" || "$status" == "TERMINATED" ]]; then
    ok "pod $target was already gone"
  else
    die "could not terminate $target (status $status) — check https://console.runpod.io/pods"
  fi
fi

if load_state && [[ "$POD_ID" == "$target" ]]; then
  if [[ -n "${CREATED_AT:-}" && -n "${HOURLY_USD:-}" ]]; then
    secs=$(( $(date -u +%s) - CREATED_AT ))
    spent="$(jq -rn --argjson h "$HOURLY_USD" --argjson s "$secs" '$h * $s / 3600 | .*100|round/100')"
    info "ran for $(fmt_duration "$secs") — roughly \$$spent"
  fi
  clear_state
fi
