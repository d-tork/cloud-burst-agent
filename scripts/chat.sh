#!/usr/bin/env bash
# Smoke-test the running endpoint with one chat completion.
#
# Usage: scripts/chat.sh ["your prompt"]

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need curl
need jq
load_env
require_state

prompt="${1:-Write a Python function that reverses a linked list. Code only.}"
url="$(proxy_url "$POD_ID" "$API_PORT")"

body="$(jq -n --arg m "$MODEL" --arg p "$prompt" \
  '{ model: $m, messages: [ { role: "user", content: $p } ],
     max_tokens: 512, temperature: 0 }')"

response="$(curl --silent --show-error --max-time 180 \
  -X POST "$url/v1/chat/completions" \
  -H "Authorization: Bearer $VLLM_API_KEY" \
  -H "Content-Type: application/json" \
  -d "$body")" || die "request failed — is the pod still up? (make status)"

if ! jq -e '.choices' >/dev/null 2>&1 <<<"$response"; then
  die "unexpected response: $response"
fi

jq -r '.choices[0].message.content' <<<"$response"
printf '\n%stokens: %s prompt / %s completion%s\n' \
  "$C_DIM" \
  "$(jq -r '.usage.prompt_tokens' <<<"$response")" \
  "$(jq -r '.usage.completion_tokens' <<<"$response")" \
  "$C_OFF" >&2
