#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export KUBECONFIG="$ROOT_DIR/.run/kubeconfig"
BASE_URL="${NIGHTINGALE_URL:-http://127.0.0.1:30007}"
N9E_USER="${N9E_USER:-root}"
N9E_PASSWORD="${N9E_PASSWORD:-root.2020}"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

command -v kubectl >/dev/null 2>&1 || fail "kubectl is required"
command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v curl >/dev/null 2>&1 || fail "curl is required"

kubectl --context=kind-thanos-a -n monitoring wait \
  --for=condition=Ready pod -l 'app in (n9e)' --timeout=5m

if ! curl -fsS --max-time 15 "$BASE_URL" >/dev/null; then
  kubectl --context=kind-thanos-a -n monitoring port-forward svc/nightingale 30007:80 \
    > "$ROOT_DIR/.run/nightingale-port-forward.log" 2>&1 &
  PF_PID=$!
  trap 'kill "$PF_PID" 2>/dev/null || true' EXIT
  sleep 3
fi

LOGIN_JSON="$(curl -fsS -X POST "$BASE_URL/api/n9e/auth/login" \
  -H 'Content-Type: application/json' \
  --data "{\"username\":\"$N9E_USER\",\"password\":\"$N9E_PASSWORD\"}")"
TOKEN="$(jq -r '.dat.access_token // empty' <<<"$LOGIN_JSON")"
[[ -n "$TOKEN" ]] || fail "Nightingale login failed"

DATASOURCE_JSON="$(curl -fsS -H "Authorization: Bearer $TOKEN" \
  "$BASE_URL/api/n9e/datasource/brief")"
jq -e '.dat | length > 0 and .[0].name == "thanos-query"' \
  <<<"$DATASOURCE_JSON" >/dev/null || fail "Thanos datasource is missing"

RULES_JSON="$(curl -fsS -H "Authorization: Bearer $TOKEN" \
  "$BASE_URL/api/n9e/busi-group/1/alert-rules")"
jq -e '.dat | length > 0 and .[0].name == "Demo app missing"' \
  <<<"$RULES_JSON" >/dev/null || fail "Demo alert rule is missing"

RULE="$(jq -c '.dat[0]' <<<"$RULES_JSON")"
TEST_FIRE="$(jq -n --argjson config "$RULE" \
  '{event_type:"trigger",severity:2,skip_send:true,config:$config}' | \
  curl -fsS -X POST "$BASE_URL/api/n9e/busi-group/1/alert-rule/test-fire" \
    -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/json' \
    --data-binary @-)"

jq -e '
  .dat.event.rule_id > 0 and
  (.dat.stages | any(.stage == "query_check" and .status == "warn")) and
  (.dat.stages | any(.stage == "synthesize" and .status == "pass")) and
  (.dat.stages | any(.stage == "effective" and .status == "pass")) and
  (.dat.stages | any(.stage == "pipeline" and .status == "pass")) and
  (.dat.stages | any(.stage == "mute" and .status == "pass"))
' <<<"$TEST_FIRE" >/dev/null || fail "Test Fire did not pass all expected stages"

printf '%s\n' "$TEST_FIRE" > "$ROOT_DIR/.run/nightingale-test-fire.json"
printf 'PASS: Nightingale is Ready, Thanos datasource exists, and Demo alert Test Fire passed.\n'
printf 'NOTE: Notification delivery is not configured; no external alert was sent.\n'
