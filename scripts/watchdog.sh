#!/usr/bin/env bash
# Billing safety net. Started in the background by up.sh; terminates the pod
# when it hits the wall-clock cap or goes idle.
#
# This runs on the LOCAL machine because Runpod has no server-side idle timeout
# for pods. If this machine sleeps or shuts down, the pod keeps billing — so
# treat this as a backstop, not a guarantee. `make down` is the real control.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

load_env
load_config
require_state

log() { printf '%s watchdog: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

terminate() {  # terminate REASON
  log "TERMINATING $POD_ID — $1"
  if rp DELETE "/pods/$POD_ID" >/dev/null 2>&1; then
    log "pod terminated, billing stopped"
  else
    log "DELETE failed — terminate it by hand at https://console.runpod.io/pods"
  fi
  rm -f "$WATCHDOG_PID_FILE"
  clear_state
  exit 0
}

url="$(proxy_url "$POD_ID" "$API_PORT")"
hard_deadline=$(( CREATED_AT + MAX_HOURS * 3600 ))
ready_seen=0
last_active="$(date -u +%s)"
last_tokens=""

log "watching $POD_ID: hard cap ${MAX_HOURS}h, idle cap ${IDLE_MINUTES}m"

while :; do
  sleep 60
  now="$(date -u +%s)"

  # Did someone already tear it down (make down, console, or a crash)?
  pod_json="$(rp_read "/pods/$POD_ID" 2>/dev/null)" && read_rc=0 || read_rc=$?
  case "$read_rc" in
    0) status="$(jq -r '.status // "GONE"' <<<"$pod_json" 2>/dev/null || echo GONE)" ;;
    2) status="GONE" ;;
    *) log "Runpod API unreachable, retrying"; continue ;;
  esac
  case "$status" in
    GONE|TERMINATED)
      log "pod is $status — nothing left to watch"
      rm -f "$WATCHDOG_PID_FILE"
      exit 0
      ;;
  esac

  if (( MAX_HOURS > 0 && now >= hard_deadline )); then
    terminate "hit the ${MAX_HOURS}h wall-clock cap"
  fi

  (( IDLE_MINUTES > 0 )) || continue

  metrics="$(curl -s --max-time 10 -H "Authorization: Bearer $VLLM_API_KEY" "$url/metrics" || true)"
  if [[ -z "$metrics" ]]; then
    # Still downloading weights, or the server died. Either way the idle clock
    # only starts once we have seen it serve.
    (( ready_seen )) && log "metrics unreachable (server down?)"
    continue
  fi

  if (( ! ready_seen )); then
    ready_seen=1
    last_active="$now"
    log "server is up, idle timer started"
  fi

  running="$(awk '/^vllm:num_requests_running/ {s += $NF} END {print s+0}' <<<"$metrics")"
  waiting="$(awk '/^vllm:num_requests_waiting/ {s += $NF} END {print s+0}' <<<"$metrics")"
  tokens="$(awk '/^vllm:prompt_tokens_total/ {s += $NF} END {print s+0}' <<<"$metrics")"

  if [[ "$running" != "0" || "$waiting" != "0" || "$tokens" != "$last_tokens" ]]; then
    last_active="$now"
  fi
  last_tokens="$tokens"

  idle=$(( now - last_active ))
  if (( idle >= IDLE_MINUTES * 60 )); then
    terminate "idle for $((idle / 60))m with no requests"
  fi
done
