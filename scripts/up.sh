#!/usr/bin/env bash
# Provision a Runpod GPU pod serving MODEL through vLLM's OpenAI-compatible API.
#
# Usage: scripts/up.sh [-y]
#   -y   skip the billing confirmation prompt

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ASSUME_YES=0
[[ "${1:-}" == "-y" ]] && ASSUME_YES=1

need curl
need jq
load_env
load_config

# --- guardrail: never let a second pod start while one is already running ---

if load_state; then
  status="$(rp GET "/pods/$POD_ID" 2>/dev/null | jq -r '.status // empty')" || status=""
  if [[ -n "$status" && "$status" != "TERMINATED" ]]; then
    die "pod $POD_ID is already $status. Run 'make down' before starting another."
  fi
  warn "stale state for pod ${POD_ID} (gone from Runpod) — clearing"
  clear_state
fi

orphans="$(rp GET "/pods?name=$(jq -rn --arg s "$POD_NAME" '$s|@uri')" \
  | jq -r '.items[]? | select(.status != "TERMINATED") | "\(.id)\t\(.status)"')"
if [[ -n "$orphans" ]]; then
  warn "Runpod already has pod(s) named '$POD_NAME' that this machine is not tracking:"
  printf '%s\n' "$orphans" >&2
  die "terminate them first (console, or 'scripts/down.sh <pod-id>') — refusing to double-bill"
fi

# --- price and confirmation -------------------------------------------------

gpu_json="$(rp GET "/catalog/gpus/$(jq -rn --arg s "$GPU_TYPE" '$s|@uri')")"
gpu_label="$(jq -r '.name' <<<"$gpu_json")"
gpu_vram="$(jq -r '.memory' <<<"$gpu_json")"
price_key="$([[ "$CLOUD" == "COMMUNITY" ]] && echo community || echo secure)"
hourly="$(jq -r --arg k "$price_key" '.price[$k]' <<<"$gpu_json")"
[[ "$hourly" != "null" && -n "$hourly" ]] || die "$GPU_TYPE is not offered in $CLOUD cloud"
total_hourly="$(jq -rn --argjson h "$hourly" --argjson n "$GPU_COUNT" '$h * $n | .*100|round/100')"
cap_cost="$(jq -rn --argjson h "$total_hourly" --argjson n "$MAX_HOURS" '$h * $n | .*100|round/100')"

cat >&2 <<EOF

  ${C_BOLD}Provisioning a burst GPU${C_OFF}
  ---------------------------------------------------------------
  GPU        ${GPU_COUNT}x ${gpu_label} (${gpu_vram}GB)  [${CLOUD}]
  Model      ${MODEL}
  Image      ${VLLM_IMAGE}
  ${C_BOLD}Cost       \$${total_hourly}/hr, billed per second from the moment it boots${C_OFF}
  Auto-kill  after ${MAX_HOURS}h (max \$${cap_cost}) or ${IDLE_MINUTES}min idle,
             enforced by a watchdog on THIS machine only
  ---------------------------------------------------------------

EOF

if (( ! ASSUME_YES )); then
  [[ -t 0 ]] || die "not a terminal — re-run with -y to confirm billing non-interactively"
  read -rp "  Start it? [y/N] " reply
  [[ "$reply" == [yY] ]] || die "aborted — nothing was created"
fi

# --- create -----------------------------------------------------------------

# The proxy endpoint is public to anyone who learns the pod id, so vLLM always
# runs behind a per-pod bearer token.
vllm_key="sk-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"

vllm_args="--model $MODEL --host 0.0.0.0 --port $API_PORT"
vllm_args+=" --max-model-len $MAX_MODEL_LEN --gpu-memory-utilization $GPU_MEM_UTIL"
(( GPU_COUNT > 1 )) && vllm_args+=" --tensor-parallel-size $GPU_COUNT"
[[ -n "$TOOL_CALL_PARSER" ]] && vllm_args+=" --enable-auto-tool-choice --tool-call-parser $TOOL_CALL_PARSER"
[[ -n "$VLLM_EXTRA_ARGS" ]] && vllm_args+=" $VLLM_EXTRA_ARGS"

body="$(jq -n \
  --arg name "$POD_NAME" \
  --arg image "$VLLM_IMAGE" \
  --arg args "$vllm_args" \
  --arg gpu "$GPU_TYPE" \
  --argjson count "$GPU_COUNT" \
  --argjson disk "$CONTAINER_DISK_GB" \
  --arg cloud "$CLOUD" \
  --arg port "$API_PORT/http" \
  --arg vllm_key "$vllm_key" \
  --arg hf "$HUGGING_FACE_HUB_TOKEN" \
  '{
     name: $name, image: $image, args: $args, disk: $disk, cloud: $cloud,
     gpu: { id: $gpu, count: $count },
     ports: [ $port ],
     env: ({ VLLM_API_KEY: $vllm_key, HF_HUB_ENABLE_HF_TRANSFER: "1" }
           + (if $hf == "" then {} else { HUGGING_FACE_HUB_TOKEN: $hf } end))
   }')"

info "creating pod..."
pod="$(rp POST "/pods" "$body")"
pod_id="$(jq -r '.id' <<<"$pod")"
[[ -n "$pod_id" && "$pod_id" != "null" ]] || die "pod created but no id returned: $pod"

save_state \
  POD_ID "$pod_id" \
  POD_NAME "$POD_NAME" \
  API_PORT "$API_PORT" \
  MODEL "$MODEL" \
  VLLM_API_KEY "$vllm_key" \
  HOURLY_USD "$total_hourly" \
  CREATED_AT "$(date -u +%s)"

ok "pod $pod_id created — billing has started"
info "state written to $STATE_FILE (contains the API key; chmod 600)"

# --- watchdog ---------------------------------------------------------------

if (( MAX_HOURS > 0 )) || (( IDLE_MINUTES > 0 )); then
  nohup "$REPO_ROOT/scripts/watchdog.sh" >>"$WATCHDOG_LOG" 2>&1 &
  echo $! >"$WATCHDOG_PID_FILE"
  info "watchdog running (pid $(cat "$WATCHDOG_PID_FILE")), logging to $WATCHDOG_LOG"
fi

# --- wait for the model to load --------------------------------------------

url="$(proxy_url "$pod_id" "$API_PORT")"
deadline=$(( $(date -u +%s) + READY_TIMEOUT_MINUTES * 60 ))
info ""
info "waiting for vLLM at $url (first boot downloads ~33GB of weights)..."

while :; do
  now="$(date -u +%s)"
  if (( now > deadline )); then
    warn "not ready after ${READY_TIMEOUT_MINUTES}m — the pod is STILL RUNNING and BILLING."
    warn "check 'make logs', then 'make down' when finished."
    exit 1
  fi

  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url/health" || true)"
  if [[ "$code" == "200" ]]; then
    elapsed=$((now - $(date -u -d "$(jq -r '.createdAt' <<<"$pod")" +%s 2>/dev/null || echo "$now")))
    ok ""
    ok "ready after $((elapsed / 60))m $((elapsed % 60))s"
    break
  fi

  pod_status="$(rp GET "/pods/$pod_id" | jq -r '.status')"
  case "$pod_status" in
    EXITED|ERROR|TERMINATED)
      warn "pod entered $pod_status before serving. Last log lines:"
      "$REPO_ROOT/scripts/logs.sh" 40 >&2 || true
      die "startup failed — run 'make down' to clean up"
      ;;
  esac

  printf '  %s %-14s %s\r' "$(date +%H:%M:%S)" "$pod_status" "http $code" >&2
  sleep 15
done

cat >&2 <<EOF

  ${C_BOLD}Endpoint${C_OFF}   $url/v1
  ${C_BOLD}Model${C_OFF}      $MODEL
  ${C_BOLD}API key${C_OFF}    $vllm_key

  Smoke test:   make chat
  Watch spend:  make status
  ${C_BOLD}${C_YEL}Stop billing: make down${C_OFF}

EOF
