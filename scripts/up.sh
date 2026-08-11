#!/usr/bin/env bash
# Provision a Runpod GPU pod serving MODEL through vLLM's OpenAI-compatible API.
#
# Usage: scripts/up.sh [-y]
#   -y   skip the billing confirmation prompt
#
# Deploys the first GPU in GPU_CANDIDATES that is actually in stock in the
# datacenter holding the network volume, and keeps re-checking until
# RETRY_MINUTES is up rather than failing on the first sold-out answer.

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

orphans="$(rp GET "/pods" | jq -r '.pods[]? | select(.status != "TERMINATED") | "  \(.id)  \(.status)  \(.name)"')"
if [[ -n "$orphans" ]]; then
  warn "Runpod already has live pod(s) that this machine is not tracking:"
  printf '%s\n' "$orphans" >&2
  die "terminate them first (scripts/down.sh <pod-id>) — refusing to double-bill"
fi

# --- persistent storage decides which datacenter we can use -----------------

volume_id=""; volume_dc=""; volume_size=""; volume_name=""
if [[ "$NETWORK_VOLUME_ID" != "none" ]]; then
  volumes="$(rp GET "/network-volumes")"
  if [[ -n "$NETWORK_VOLUME_ID" ]]; then
    vol="$(jq -c --arg id "$NETWORK_VOLUME_ID" '.networkVolumes[]? | select(.id == $id)' <<<"$volumes")"
    [[ -n "$vol" ]] || die "network volume $NETWORK_VOLUME_ID not found on this account"
  else
    n="$(jq '[.networkVolumes[]?] | length' <<<"$volumes")"
    case "$n" in
      0) vol="" ;;
      1) vol="$(jq -c '.networkVolumes[0]' <<<"$volumes")" ;;
      *) jq -r '.networkVolumes[]? | "  \(.id)  \(.dataCenter)  \(.size)GB  \(.name)"' <<<"$volumes" >&2
         die "multiple network volumes — set NETWORK_VOLUME_ID in config.sh to pick one" ;;
    esac
  fi
  if [[ -n "$vol" ]]; then
    volume_id="$(jq -r '.id' <<<"$vol")"
    volume_dc="$(jq -r '.dataCenter' <<<"$vol")"
    volume_size="$(jq -r '.size' <<<"$vol")"
    volume_name="$(jq -r '.name' <<<"$vol")"
    # Network volumes live in Runpod-owned datacenters; community hosts cannot
    # mount them. Silently deploying without the volume would mean paying to
    # re-download the weights, so force the tier instead.
    if [[ "$CLOUD" != "SECURE" ]]; then
      warn "network volume requires SECURE cloud — overriding CLOUD=$CLOUD"
      CLOUD=SECURE
    fi
  else
    warn "no network volume found — every start will re-download the weights"
  fi
fi

price_key="$([[ "$CLOUD" == "COMMUNITY" ]] && echo community || echo secure)"

# stock_level GPU_ID CATALOG_JSON — availability in the pinned datacenter, or
# globally when no volume pins us to one.
stock_level() {
  if [[ -n "$volume_dc" ]]; then
    jq -r --arg g "$1" --arg dc "$volume_dc" \
      '(.gpus[] | select(.id == $g) | .dataCenters[]? | select(.id == $dc) | .availability) // "NONE"' \
      <<<"$2"
  else
    jq -r --arg g "$1" '(.gpus[] | select(.id == $g) | .availability) // "NONE"' <<<"$2"
  fi
}

gpu_price() {
  jq -r --arg g "$1" --arg k "$price_key" \
    '(.gpus[] | select(.id == $g) | .price[$k]) // empty' <<<"$2"
}

gpu_label() { jq -r --arg g "$1" '(.gpus[] | select(.id == $g) | "\(.name) \(.memory)GB") // $g' <<<"$2"; }

# Hourly cost of the whole pod, or empty if the GPU is not sold in this tier.
pod_hourly() {
  local price; price="$(gpu_price "$1" "$2")"
  [[ -n "$price" ]] || return 1
  jq -rn --argjson p "$price" --argjson n "$GPU_COUNT" '$p * $n | .*100|round/100'
}

over_budget() {  # over_budget HOURLY -> true when it exceeds MAX_HOURLY_USD
  [[ "$(jq -rn --argjson h "$1" --argjson cap "$MAX_HOURLY_USD" '$h > $cap')" == "true" ]]
}

# --- preflight summary ------------------------------------------------------

catalog="$(rp GET "/catalog/gpus?include=AVAILABILITY")"

max_hourly=0
candidate_rows=""
eligible=""
while IFS= read -r gpu; do
  [[ -n "$gpu" ]] || continue
  if ! hourly="$(pod_hourly "$gpu" "$catalog")"; then
    warn "'$gpu' is not in the $CLOUD catalog — skipping"
    continue
  fi
  if over_budget "$hourly"; then
    candidate_rows+="$(printf '    %-7s $%-6s %sx %s  %s(over $%s cap)%s' \
      "skip" "$hourly" "$GPU_COUNT" "$(gpu_label "$gpu" "$catalog")" "$C_DIM" "$MAX_HOURLY_USD" "$C_OFF")"$'\n'
    continue
  fi
  eligible+="$gpu"$'\n'
  level="$(stock_level "$gpu" "$catalog")"
  candidate_rows+="$(printf '    %-7s $%-6s %sx %s' "$level" "$hourly" "$GPU_COUNT" "$(gpu_label "$gpu" "$catalog")")"$'\n'
  (( $(jq -rn --argjson a "$hourly" --argjson b "$max_hourly" '$a > $b | if . then 1 else 0 end') )) && max_hourly="$hourly"
done <<<"$GPU_CANDIDATES"

[[ -n "$eligible" ]] || die "no GPU in GPU_CANDIDATES is both in the $CLOUD catalog and under the \$$MAX_HOURLY_USD/hr cap — see 'make gpus'"
GPU_CANDIDATES="${eligible%$'\n'}"

cap_cost="$(jq -rn --argjson h "$max_hourly" --argjson n "$MAX_HOURS" '$h * $n | .*100|round/100')"

cat >&2 <<EOF

  ${C_BOLD}Provisioning a burst GPU${C_OFF}
  ---------------------------------------------------------------
  Model      ${MODEL}
  Image      ${VLLM_IMAGE}
EOF
if [[ -n "$volume_id" ]]; then
  printf '  Storage    %s (%s, %sGB) at %s\n' "$volume_name" "$volume_id" "$volume_size" "$VOLUME_MOUNT_PATH" >&2
  printf '  Region     %s %s(pinned by the volume)%s\n' "$volume_dc" "$C_DIM" "$C_OFF" >&2
else
  printf '  Storage    none — weights re-download on every start\n' >&2
fi
cat >&2 <<EOF
  Candidates (deploys the first one in stock, ${CLOUD}):
${candidate_rows}  ${C_BOLD}Cost       up to \$${max_hourly}/hr, billed per second from boot${C_OFF}
  Auto-kill  after ${MAX_HOURS}h (max \$${cap_cost}) or ${IDLE_MINUTES}min idle,
             enforced by a watchdog on THIS machine only
  Retry      keeps re-checking stock for up to ${RETRY_MINUTES}min
  ---------------------------------------------------------------

EOF

if (( ! ASSUME_YES )); then
  [[ -t 0 ]] || die "not a terminal — re-run with -y to confirm billing non-interactively"
  read -rp "  Start it? [y/N] " reply
  [[ "$reply" == [yY] ]] || die "aborted — nothing was created"
fi

# --- build the request ------------------------------------------------------

# The proxy endpoint is public to anyone who learns the pod id, so vLLM always
# runs behind a per-pod bearer token.
vllm_key="sk-$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"

vllm_args="--model $MODEL --host 0.0.0.0 --port $API_PORT"
vllm_args+=" --max-model-len $MAX_MODEL_LEN --gpu-memory-utilization $GPU_MEM_UTIL"
(( GPU_COUNT > 1 )) && vllm_args+=" --tensor-parallel-size $GPU_COUNT"
[[ -n "$TOOL_CALL_PARSER" ]] && vllm_args+=" --enable-auto-tool-choice --tool-call-parser $TOOL_CALL_PARSER"
[[ -n "$VLLM_EXTRA_ARGS" ]] && vllm_args+=" $VLLM_EXTRA_ARGS"

# Point the HuggingFace cache at the volume so the next pod starts warm. Same
# for vLLM's torch.compile cache, which otherwise lands on the ephemeral
# container disk and gets recompiled (~40s) on every single start.
hf_home=""; vllm_cache=""
if [[ -n "$volume_id" ]]; then
  hf_home="$VOLUME_MOUNT_PATH/huggingface"
  vllm_cache="$VOLUME_MOUNT_PATH/vllm-cache"
fi

build_body() {  # build_body GPU_ID
  jq -n \
    --arg name "$POD_NAME" \
    --arg image "$VLLM_IMAGE" \
    --arg args "$vllm_args" \
    --arg gpu "$1" \
    --argjson count "$GPU_COUNT" \
    --argjson disk "$CONTAINER_DISK_GB" \
    --arg cloud "$CLOUD" \
    --arg port "$API_PORT/http" \
    --arg vllm_key "$vllm_key" \
    --arg hf "$HUGGING_FACE_HUB_TOKEN" \
    --arg hf_home "$hf_home" \
    --arg vllm_cache "$vllm_cache" \
    --arg volume_id "$volume_id" \
    --arg volume_path "$VOLUME_MOUNT_PATH" \
    --arg dc "$volume_dc" \
    '{
       name: $name, image: $image, args: $args, disk: $disk, cloud: $cloud,
       gpu: { id: $gpu, count: $count },
       ports: [ $port ],
       env: ({ VLLM_API_KEY: $vllm_key, HF_HUB_ENABLE_HF_TRANSFER: "1" }
             + (if $hf         == "" then {} else { HUGGING_FACE_HUB_TOKEN: $hf } end)
             + (if $hf_home    == "" then {} else { HF_HOME: $hf_home } end)
             + (if $vllm_cache == "" then {} else { VLLM_CACHE_ROOT: $vllm_cache } end))
     }
     + (if $dc == "" then {} else { dataCenterIds: [ $dc ] } end)
     + (if $volume_id == "" then {}
        else { mounts: { network: [ { volumeId: $volume_id, path: $volume_path } ] } } end)'
}

# --- deploy, hunting for capacity ------------------------------------------

pod=""; chosen_gpu=""; chosen_hourly=""
deadline=$(( $(date -u +%s) + RETRY_MINUTES * 60 ))
round=0

while :; do
  round=$(( round + 1 ))
  (( round > 1 )) && catalog="$(rp GET "/catalog/gpus?include=AVAILABILITY")"
  all_none=1

  while IFS= read -r gpu; do
    [[ -n "$gpu" ]] || continue
    hourly="$(pod_hourly "$gpu" "$catalog")" || continue
    over_budget "$hourly" && continue
    level="$(stock_level "$gpu" "$catalog")"

    # Catalog stock can lag reality, so on a round where everything reads NONE we
    # still probe the top choice rather than sleeping on possibly-stale data.
    if [[ "$level" == "NONE" ]]; then
      printf '  %s round %-3s %-7s %s\n' "$(date +%H:%M:%S)" "$round" "sold out" "$(gpu_label "$gpu" "$catalog")" >&2
      continue
    fi
    all_none=0

    printf '  %s round %-3s %-7s %s ... ' "$(date +%H:%M:%S)" "$round" "$level" "$(gpu_label "$gpu" "$catalog")" >&2
    result="$(rp_try POST "/pods" "$(build_body "$gpu")")" && rc=0 || rc=$?
    http="${result%%$'\t'*}"
    payload="${result#*$'\t'}"

    if (( rc == 0 )); then
      pod="$payload"; chosen_gpu="$gpu"; chosen_hourly="$hourly"
      printf '%sdeployed%s\n' "$C_GRN" "$C_OFF" >&2
      break
    fi

    case "$http" in
      401|403) printf '%sauth failed%s\n' "$C_RED" "$C_OFF" >&2
               die "Runpod rejected the API key (HTTP $http): $payload" ;;
      *)       printf 'unavailable (HTTP %s)\n' "$http" >&2
               printf '    %s%s%s\n' "$C_DIM" "$(cut -c1-160 <<<"$payload")" "$C_OFF" >&2 ;;
    esac
  done <<<"$GPU_CANDIDATES"

  [[ -n "$pod" ]] && break

  if (( all_none )); then
    top="$(head -n1 <<<"$GPU_CANDIDATES")"
    printf '  %s round %-3s %-7s probing %s anyway ... ' \
      "$(date +%H:%M:%S)" "$round" "stale?" "$(gpu_label "$top" "$catalog")" >&2
    result="$(rp_try POST "/pods" "$(build_body "$top")")" && rc=0 || rc=$?
    if (( rc == 0 )); then
      pod="${result#*$'\t'}"; chosen_gpu="$top"
      chosen_hourly="$(pod_hourly "$top" "$catalog" || echo 0)"
      printf '%sdeployed%s\n' "$C_GRN" "$C_OFF" >&2
      break
    fi
    printf 'no\n' >&2
  fi

  now="$(date -u +%s)"
  if (( now >= deadline )); then
    cat >&2 <<EOF

  ${C_RED}No capacity${C_OFF} for any candidate after ${RETRY_MINUTES}min. Nothing was created, nothing billed.
  Options:
    - raise RETRY_MINUTES and try again
    - add GPUs to GPU_CANDIDATES (see 'make gpus' for what is in stock where)
    - drop the network volume (NETWORK_VOLUME_ID=none) to search every region,
      at the cost of re-downloading the weights
EOF
    exit 1
  fi
  printf '  %s waiting %ss before re-checking (deadline %s)\n' \
    "$(date +%H:%M:%S)" "$RETRY_INTERVAL_SECONDS" "$(date -d "@$deadline" +%H:%M:%S 2>/dev/null || echo "+${RETRY_MINUTES}m")" >&2
  sleep "$RETRY_INTERVAL_SECONDS"
done

pod_id="$(jq -r '.id' <<<"$pod")"
[[ -n "$pod_id" && "$pod_id" != "null" ]] || die "pod created but no id returned: $pod"

save_state \
  POD_ID "$pod_id" \
  POD_NAME "$POD_NAME" \
  API_PORT "$API_PORT" \
  MODEL "$MODEL" \
  VLLM_API_KEY "$vllm_key" \
  GPU_TYPE "$chosen_gpu" \
  HOURLY_USD "$chosen_hourly" \
  CREATED_AT "$(date -u +%s)"

ok "pod $pod_id created on $chosen_gpu (\$$chosen_hourly/hr) — billing has started"
info "state written to $STATE_FILE (contains the API key; chmod 600)"

# --- watchdog ---------------------------------------------------------------

if (( MAX_HOURS > 0 )) || (( IDLE_MINUTES > 0 )); then
  nohup "$REPO_ROOT/scripts/watchdog.sh" >>"$WATCHDOG_LOG" 2>&1 &
  echo $! >"$WATCHDOG_PID_FILE"
  info "watchdog running (pid $(cat "$WATCHDOG_PID_FILE")), logging to $WATCHDOG_LOG"
fi

# --- wait for the model to load --------------------------------------------

url="$(proxy_url "$pod_id" "$API_PORT")"
ready_deadline=$(( $(date -u +%s) + READY_TIMEOUT_MINUTES * 60 ))
started="$(date -u +%s)"
info ""
if [[ -n "$volume_id" ]]; then
  info "waiting for vLLM at $url"
  info "(warm if the weights are already on $volume_name, ~10min if not)"
else
  info "waiting for vLLM at $url (cold start downloads ~33GB of weights)..."
fi

while :; do
  now="$(date -u +%s)"
  if (( now > ready_deadline )); then
    warn "not ready after ${READY_TIMEOUT_MINUTES}m — the pod is STILL RUNNING and BILLING."
    warn "check 'make logs', then 'make down' when finished."
    exit 1
  fi

  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url/health" || true)"
  if [[ "$code" == "200" ]]; then
    elapsed=$(( now - started ))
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
