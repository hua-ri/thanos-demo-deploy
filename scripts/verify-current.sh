#!/usr/bin/env bash
set -euo pipefail

QUERY_URL="http://127.0.0.1:30990/api/v1/query"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

query() {
  local promql="$1"
  local response

  if ! response="$(curl -sG "$QUERY_URL" --data-urlencode "query=$promql")"; then
    fail "Query request failed: $promql"
  fi
  if [[ "$(jq -r '.status // "missing"' <<<"$response")" != "success" ]]; then
    printf '%s\n' "$response" >&2
    fail "Query was unsuccessful: $promql"
  fi

  printf '%s' "$response"
}

command -v jq >/dev/null 2>&1 || fail "jq is required"

stores_response="$(curl -fsS http://127.0.0.1:30990/api/v1/stores)" || fail "Store status request failed"
[[ "$(jq -r '.status // "missing"' <<<"$stores_response")" == "success" ]] || {
  printf '%s\n' "$stores_response" >&2
  fail "Store status was unsuccessful"
}
for biz in project-a-test project-b-test; do
  healthy="$(jq --arg biz "$biz" '[.data.sidecar[] |
    select(any(.labelSets[]; .biz == $biz) and .lastError == null)] | length' <<<"$stores_response")"
  [[ "$healthy" -eq 1 ]] || {
    jq '.data.sidecar' <<<"$stores_response" >&2
    fail "Expected exactly one healthy Sidecar for biz=$biz; found $healthy"
  }
done
printf 'PASS: both Sidecars are registered and healthy.\n'

raw_response="$(query 'demo_app_info')"
raw_total="$(jq '.data.result | length' <<<"$raw_response")"
[[ "$raw_total" -eq 2 ]] || {
  jq -c '.data.result' <<<"$raw_response" >&2
  fail "demo_app_info returned $raw_total series; expected exactly 2"
}

for biz in project-a-test project-b-test; do
  count="$(jq --arg biz "$biz" '[.data.result[] | select(.metric.biz == $biz)] | length' <<<"$raw_response")"
  [[ "$count" -eq 1 ]] || {
    jq -c '.data.result' <<<"$raw_response" >&2
    fail "demo_app_info returned $count series for biz=$biz; expected exactly 1"
  }
done

sum_response="$(query 'sum by (biz) (demo_app_info)')"
sum_total="$(jq '.data.result | length' <<<"$sum_response")"
[[ "$sum_total" -eq 2 ]] || {
  jq -c '.data.result' <<<"$sum_response" >&2
  fail "sum by (biz) returned $sum_total rows; expected exactly 2"
}

for biz in project-a-test project-b-test; do
  count="$(jq --arg biz "$biz" '[.data.result[] | select(.metric.biz == $biz)] | length' <<<"$sum_response")"
  value="$(jq -r --arg biz "$biz" '.data.result[] | select(.metric.biz == $biz) | .value[1]' <<<"$sum_response")"
  [[ "$count" -eq 1 && "$value" == "1" ]] || {
    jq -c '.data.result' <<<"$sum_response" >&2
    fail "sum by (biz) for biz=$biz returned count=$count value=$value; expected count=1 value=1"
  }
done

printf 'PASS: demo_app_info has exactly one series for each biz; sum by (biz) returned project-a-test=1 and project-b-test=1.\n'
