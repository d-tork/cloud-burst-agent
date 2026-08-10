#!/usr/bin/env bash
# Shared helpers. Sourced by every script in this directory.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_FILE="$REPO_ROOT/.pod"
WATCHDOG_LOG="$REPO_ROOT/.watchdog.log"
WATCHDOG_PID_FILE="$REPO_ROOT/.watchdog.pid"
RUNPOD_API="https://api.runpod.io/v2"

if [[ -t 1 ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_DIM=$'\033[2m'; C_BOLD=$'\033[1m'; C_OFF=$'\033[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_DIM=''; C_BOLD=''; C_OFF=''
fi

die()  { printf '%serror:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }
warn() { printf '%swarning:%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
info() { printf '%s\n' "$*" >&2; }
ok()   { printf '%s%s%s\n' "$C_GRN" "$*" "$C_OFF" >&2; }

load_env() {
  if [[ -f "$REPO_ROOT/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    . "$REPO_ROOT/.env"
    set +a
  fi
  [[ -n "${RUNPOD_API_KEY:-}" ]] || die "RUNPOD_API_KEY is not set. Put it in $REPO_ROOT/.env"
}

load_config() {
  # shellcheck disable=SC1091
  . "$REPO_ROOT/config.sh"
}

need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed"; }

# rp METHOD PATH [JSON_BODY] — call the Runpod REST v2 API, print the response
# body on success, die with the API's error text otherwise.
rp() {
  local method="$1" path="$2" body="${3:-}"
  local curl_args=(
    --silent --show-error --location
    -X "$method"
    -H "Authorization: Bearer $RUNPOD_API_KEY"
    -H "Content-Type: application/json"
    -w $'\n%{http_code}'
  )
  [[ -n "$body" ]] && curl_args+=(--data "$body")

  local response status payload
  response="$(curl "${curl_args[@]}" "$RUNPOD_API$path")" || die "request to $path failed"
  status="${response##*$'\n'}"
  payload="${response%$'\n'*}"

  case "$status" in
    2*) printf '%s' "$payload" ;;
    *)  die "runpod API $method $path -> HTTP $status: $payload" ;;
  esac
}

# rp_try METHOD PATH [JSON_BODY] — like rp, but never exits. Prints
# "HTTP_STATUS<TAB>BODY" and returns non-zero on failure, so callers can decide
# whether an error is worth retrying.
rp_try() {
  local method="$1" path="$2" body="${3:-}"
  local curl_args=(
    --silent --show-error --location
    -X "$method"
    -H "Authorization: Bearer $RUNPOD_API_KEY"
    -H "Content-Type: application/json"
    -w $'\n%{http_code}'
  )
  [[ -n "$body" ]] && curl_args+=(--data "$body")

  local response status payload
  if ! response="$(curl "${curl_args[@]}" "$RUNPOD_API$path" 2>&1)"; then
    printf '000\t%s' "$response"
    return 1
  fi
  status="${response##*$'\n'}"
  payload="${response%$'\n'*}"
  printf '%s\t%s' "$status" "$(tr -d '\n' <<<"$payload")"
  [[ "$status" == 2* ]]
}

# rp_read PATH [ATTEMPTS] — a GET that tolerates a flaky API, for read-only
# commands where crashing is worse than waiting. Retries transient failures
# (429, 5xx, connection errors) with a short backoff.
#
# Prints the body and returns 0 on success; returns 2 when the resource is
# genuinely gone (404); returns 1 when we could not find out. Callers MUST
# distinguish 1 from an empty result — "we could not reach the API" is not the
# same as "nothing is running", and reporting the latter would be a lie about
# billing. Mutating paths (up/down) deliberately keep using `rp` and fail loudly.
rp_read() {
  local path="$1" attempts="${2:-3}"
  local i=0 result rc http payload
  while :; do
    i=$(( i + 1 ))
    result="$(rp_try GET "$path")" && rc=0 || rc=$?
    http="${result%%$'\t'*}"
    payload="${result#*$'\t'}"

    if (( rc == 0 )); then
      printf '%s' "$payload"
      return 0
    fi

    case "$http" in
      404)     return 2 ;;
      401|403) warn "Runpod rejected the API key (HTTP $http)"; return 1 ;;
    esac

    if (( i >= attempts )); then
      warn "Runpod API unreachable after $attempts attempts (last: HTTP $http)"
      return 1
    fi
    sleep "$i"
  done
}

# --- pod state -------------------------------------------------------------

save_state() {  # save_state KEY VALUE ...
  local tmp="$STATE_FILE.tmp"
  : >"$tmp"
  while (($# >= 2)); do
    printf '%s=%q\n' "$1" "$2" >>"$tmp"
    shift 2
  done
  chmod 600 "$tmp"
  mv "$tmp" "$STATE_FILE"
}

load_state() {
  [[ -f "$STATE_FILE" ]] || return 1
  # shellcheck disable=SC1090
  . "$STATE_FILE"
  [[ -n "${POD_ID:-}" ]]
}

clear_state() { rm -f "$STATE_FILE"; }

require_state() {
  load_state || die "no pod recorded in $STATE_FILE — run 'make up' first (or 'make status' to look for orphans)"
}

# The Runpod HTTP proxy exposes any /http port publicly at this hostname.
# Anyone who knows the pod id can reach it, which is why we always start vLLM
# with an API key.
proxy_url() { printf 'https://%s-%s.proxy.runpod.net' "$1" "${2:-8000}"; }

fmt_duration() {  # seconds -> "1h 04m"
  local s="$1"
  printf '%dh %02dm' $((s / 3600)) $(((s % 3600) / 60))
}
