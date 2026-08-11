#!/usr/bin/env bash
# What can I actually get right now?
#
# Usage: scripts/gpus.sh [--all]
#   default  the GPUs in GPU_CANDIDATES, and where they are in stock
#   --all    every NVIDIA GPU with enough VRAM, ranked by price
#
# The datacenter holding your network volume is called out, because a pod can
# only mount a volume from its own region.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need curl
need jq
load_env
load_config

show_all=0
[[ "${1:-}" == "--all" ]] && show_all=1

catalog="$(rp_read "/catalog/gpus?include=AVAILABILITY")" \
  || die "cannot read the GPU catalog right now — try again in a moment"

home_dc=""
if [[ "$NETWORK_VOLUME_ID" != "none" ]] && volumes="$(rp_read "/network-volumes")"; then
  if [[ -n "$NETWORK_VOLUME_ID" ]]; then
    home_dc="$(jq -r --arg id "$NETWORK_VOLUME_ID" '(.networkVolumes[]? | select(.id == $id) | .dataCenter) // ""' <<<"$volumes")"
  else
    home_dc="$(jq -r 'if ([.networkVolumes[]?] | length) == 1 then .networkVolumes[0].dataCenter else "" end' <<<"$volumes")"
  fi
fi

price_key="$([[ "$CLOUD" == "COMMUNITY" ]] && echo community || echo secure)"

if (( show_all )); then
  gpu_list="$(jq -r '.gpus[] | select(.manufacturer == "NVIDIA" and .memory >= 80) | .id' <<<"$catalog")"
else
  gpu_list="$GPU_CANDIDATES"
fi

if [[ -n "$home_dc" ]]; then
  printf '\n  %sYour volume is in %s%s — a pod must run there to mount it.\n\n' \
    "$C_BOLD" "$home_dc" "$C_OFF" >&2
  printf '  %-8s %-8s %-34s %s\n' "$home_dc" "\$/HR" "GPU" "IN STOCK ELSEWHERE" >&2
else
  printf '\n  No network volume pinning a region.\n\n' >&2
  printf '  %-8s %-8s %-34s %s\n' "GLOBAL" "\$/HR" "GPU" "REGIONS WITH STOCK" >&2
fi
printf '  %s\n' "$(printf '%.0s-' {1..96})" >&2

while IFS= read -r gpu; do
  [[ -n "$gpu" ]] || continue
  row="$(jq -r --arg g "$gpu" --arg dc "$home_dc" --arg k "$price_key" '
    .gpus[] | select(.id == $g)
    | [ (if $dc == "" then (.availability // "?")
         else ((.dataCenters[]? | select(.id == $dc) | .availability) // "NONE") end),
        (.price[$k] // "-" | tostring),
        "\(.name) \(.memory)GB",
        ([ .dataCenters[]? | select(.availability != "NONE" and .id != $dc) | "\(.id):\(.availability[0:1])" ] | join(" "))
      ] | @tsv' <<<"$catalog")"

  if [[ -z "$row" ]]; then
    printf '  %-8s %-8s %-34s %s\n' "?" "-" "${gpu:0:34}" "not in catalog" >&2
    continue
  fi

  IFS=$'\t' read -r level price label elsewhere <<<"$row"
  case "$level" in
    HIGH|MEDIUM) colour="$C_GRN" ;;
    LOW)         colour="$C_YEL" ;;
    *)           colour="$C_RED" ;;
  esac
  [[ -n "$elsewhere" ]] || elsewhere="${C_DIM}nowhere${C_OFF}"
  printf '  %s%-8s%s $%-7s %-34s %s\n' \
    "$colour" "$level" "$C_OFF" "$price" "${label:0:34}" "$elsewhere" >&2
done <<<"$gpu_list"

printf '\n  %sStock is a snapshot — LOW often still fails to allocate. up.sh retries for\n' "$C_DIM" >&2
printf '  RETRY_MINUTES (currently %s) across every candidate before giving up.%s\n\n' "$RETRY_MINUTES" "$C_OFF" >&2
