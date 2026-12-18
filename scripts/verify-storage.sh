#!/usr/bin/env bash
set -euo pipefail

umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="$ROOT_DIR/.run"
export KUBECONFIG="$RUN_DIR/kubeconfig"
QUERY_URL="http://127.0.0.1:30990/api/v1/query"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

for command in curl jq kubectl; do
  command -v "$command" >/dev/null 2>&1 || fail "$command is required"
done
[[ -f "$KUBECONFIG" ]] || fail "Kubeconfig not found: $KUBECONFIG"
[[ -f "$RUN_DIR/backfill-timestamps.env" ]] || fail "Run scripts/backfill.sh first"
# shellcheck disable=SC1091
source "$RUN_DIR/backfill-timestamps.env"
: "${BACKFILL_TIMESTAMP_3H:?Missing 3h backfill timestamp}"
: "${BACKFILL_TIMESTAMP_40H:?Missing 40h backfill timestamp}"
: "${BACKFILL_TIMESTAMP_10D:?Missing 10d backfill timestamp}"

bucket_ls() {
  local shard="$1"
  local context="kind-thanos-$shard"

  kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c thanos-sidecar -- thanos tools bucket ls \
    --objstore.config-file=/etc/thanos/objstore.yml -o json \
    2>>"$RUN_DIR/bucket-$shard-tools.log"
}

bucket_json() {
  local shard="$1"
  bucket_ls "$shard" | jq -s '.'
}

wait_for_upload() {
  local shard="$1"
  local biz="$2"
  local response=""
  local timestamp_ms=$((BACKFILL_TIMESTAMP_3H * 1000))
  local old_timestamp_ms=$((BACKFILL_TIMESTAMP_10D * 1000))

  : > "$RUN_DIR/bucket-$shard-tools.log"
  for ((attempt = 1; attempt <= 60; attempt++)); do
    if response="$(bucket_json "$shard")"; then
      if jq -e --arg biz "$biz" --argjson timestamp_ms "$timestamp_ms" \
        --argjson old_timestamp_ms "$old_timestamp_ms" '
        length > 0 and
        all(.[]; .thanos.labels.biz == $biz) and
        any(.[];
          .thanos.labels.biz == $biz and
          (.thanos.downsample.resolution // 0) == 0 and
          .minTime <= $timestamp_ms and
          .maxTime > $timestamp_ms
        ) and
        any(.[];
          .thanos.labels.biz == $biz and
          (.thanos.downsample.resolution // 0) == 0 and
          .minTime <= $old_timestamp_ms and
          .maxTime > $old_timestamp_ms
        )
      ' <<<"$response" >/dev/null; then
        printf '%s\n' "$response" > "$RUN_DIR/bucket-$shard.json"
        printf 'PASS: Bucket %s contains the Sidecar-uploaded 3h block and directly uploaded 10d1h block with only biz=%s metadata.\n' "$shard" "$biz"
        return 0
      fi
    fi
    sleep 5
  done

  printf '%s\n' "$response" | jq '.' >&2
  fail "Timed out waiting for Bucket $shard to contain both raw backfill blocks with isolated labels"
}

query() {
  local promql="$1"
  local timestamp="${2:-}"
  local args=(-fsSG "$QUERY_URL" --data-urlencode "query=$promql")

  if [[ -n "$timestamp" ]]; then
    args+=(--data-urlencode "time=$timestamp")
  fi
  curl "${args[@]}"
}

wait_for_query() {
  local name="$1"
  local promql="$2"
  local timestamp="$3"
  local expectation="$4"
  local response=""

  for ((attempt = 1; attempt <= 60; attempt++)); do
    if response="$(query "$promql" "$timestamp")" && \
      [[ "$(jq -r '.status // "missing"' <<<"$response")" == "success" ]]; then
      if [[ "$expectation" == "both" ]]; then
        if jq -e '
          .data.result | length == 2 and
          any(.[]; .metric.biz == "project-a-test" and .value[1] == "1") and
          any(.[]; .metric.biz == "project-b-test" and .value[1] == "1")
        ' <<<"$response" >/dev/null; then
          printf '%s\n' "$response" > "$RUN_DIR/$name.json"
          printf 'PASS: %s returned exactly one current/historical series for each project.\n' "$name"
          return 0
        fi
      elif jq -e '
        .data.result | length == 1 and
        .[0].metric.biz == "project-b-test" and
        .[0].value[1] == "1"
      ' <<<"$response" >/dev/null; then
        printf '%s\n' "$response" > "$RUN_DIR/$name.json"
        printf 'PASS: %s returned project-b-test while Store Gateway A was down.\n' "$name"
        return 0
      fi
    fi
    sleep 5
  done

  printf '%s\n' "$response" | jq '.' >&2
  fail "Query assertion failed: $name"
}

store_a_down=0
compactor_a_down=0
restore_on_exit() {
  local status=$?
  trap - EXIT INT TERM
  set +e
  if [[ "$compactor_a_down" -eq 1 ]]; then
    printf 'Restoring Compactor A after exit status %s.\n' "$status" >&2
    kubectl --context=kind-thanos-a -n monitoring scale deployment/thanos-a-compactor --replicas=1
    kubectl --context=kind-thanos-a -n monitoring rollout status deployment/thanos-a-compactor --timeout=5m
    if kubectl --context=kind-thanos-a -n monitoring wait \
      --for=condition=Ready pod -l app.kubernetes.io/component=compactor,app.kubernetes.io/instance=thanos-a --timeout=5m; then
      compactor_a_down=0
    fi
  fi
  if [[ "$store_a_down" -eq 1 ]]; then
    printf 'Restoring Store Gateway A after exit status %s.\n' "$status" >&2
    kubectl --context=kind-thanos-a -n monitoring scale statefulset/thanos-a-storegateway --replicas=1
    kubectl --context=kind-thanos-a -n monitoring rollout status statefulset/thanos-a-storegateway --timeout=5m
    if kubectl --context=kind-thanos-a -n monitoring wait \
      --for=condition=Ready pod/thanos-a-storegateway-0 --timeout=5m; then
      store_a_down=0
    fi
  fi
  if [[ "$status" -eq 0 && ( "$store_a_down" -ne 0 || "$compactor_a_down" -ne 0 ) ]]; then
    status=1
  fi
  exit "$status"
}
trap restore_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_for_upload a project-a-test
wait_for_upload b project-b-test

for shard in a b; do
  if [[ "$shard" == "a" ]]; then
    expected_cmdb="project-a"
    other="project-b-test"
    other_cmdb="project-b"
  else
    expected_cmdb="project-b"
    other="project-a-test"
    other_cmdb="project-a"
  fi
  jq -e --arg expected_cmdb "$expected_cmdb" --arg other "$other" --arg other_cmdb "$other_cmdb" '
    length > 0 and
    all(.[]; .thanos.labels.cmdb_biz == $expected_cmdb) and
    all(.[]; .thanos.labels.biz != $other and .thanos.labels.cmdb_biz != $other_cmdb)
  ' "$RUN_DIR/bucket-$shard.json" >/dev/null || fail "Bucket $shard contains cross-project metadata"
done

wait_for_query storage-historical-3h demo_app_info "$BACKFILL_TIMESTAMP_3H" both
wait_for_query storage-historical-10d1h demo_app_info "$BACKFILL_TIMESTAMP_10D" both

kubectl --context=kind-thanos-a -n monitoring scale statefulset/thanos-a-storegateway --replicas=0
store_a_down=1
kubectl --context=kind-thanos-a -n monitoring wait \
  --for=delete pod/thanos-a-storegateway-0 --timeout=3m
wait_for_query storage-store-a-down 'demo_app_info{biz="project-b-test"}' "$BACKFILL_TIMESTAMP_3H" project-b
kubectl --context=kind-thanos-a -n monitoring scale statefulset/thanos-a-storegateway --replicas=1
store_a_down=0
kubectl --context=kind-thanos-a -n monitoring rollout status statefulset/thanos-a-storegateway --timeout=5m
kubectl --context=kind-thanos-a -n monitoring wait \
  --for=condition=Ready pod/thanos-a-storegateway-0 --timeout=5m
printf 'PASS: Store Gateway A restored and Ready.\n'

kubectl --context=kind-thanos-a -n monitoring scale deployment/thanos-a-compactor --replicas=0
compactor_a_down=1
kubectl --context=kind-thanos-a -n monitoring rollout status deployment/thanos-a-compactor --timeout=3m
wait_for_query storage-compactor-a-down demo_app_info "" both
kubectl --context=kind-thanos-a -n monitoring scale deployment/thanos-a-compactor --replicas=1
compactor_a_down=0
kubectl --context=kind-thanos-a -n monitoring rollout status deployment/thanos-a-compactor --timeout=5m
printf 'PASS: Compactor A restored and Ready; current queries remained available while it was down.\n'

for shard in a b; do
  args="$(kubectl --context=kind-thanos-a -n monitoring get deployment "thanos-$shard-compactor" \
    -o json | jq -c '.spec.template.spec.containers[0].args')"
  for flag in '--retention.resolution-raw=30d' '--retention.resolution-5m=30d' '--retention.resolution-1h=1y'; do
    jq -e --arg flag "$flag" 'index($flag) != null' <<<"$args" >/dev/null || \
      fail "Compactor $shard does not have $flag"
  done
  printf 'PASS: Compactor %s retention is raw=30d, 5m=30d, 1h=1y.\n' "$shard"
done

for shard in a b; do
  response="$(bucket_json "$shard")"
  printf '%s\n' "$response" > "$RUN_DIR/bucket-$shard-after.json"
  summary="$(jq -c \
    --argjson old_40h_ms "$((BACKFILL_TIMESTAMP_40H * 1000))" \
    --argjson old_10d_ms "$((BACKFILL_TIMESTAMP_10D * 1000))" '
    {
      blocks: length,
      raw_41h: any(.[];
        (.thanos.downsample.resolution // 0) == 0 and
        .minTime <= $old_40h_ms and .maxTime > $old_40h_ms),
      raw_10d1h: any(.[];
        (.thanos.downsample.resolution // 0) == 0 and
        .minTime <= $old_10d_ms and .maxTime > $old_10d_ms),
      downsampled_5m_at_41h: any(.[];
        (.thanos.downsample.resolution // 0) == 300000 and
        .minTime <= $old_40h_ms and .maxTime > $old_40h_ms),
      downsampled_1h_at_10d1h: any(.[];
        (.thanos.downsample.resolution // 0) == 3600000 and
        .minTime <= $old_10d_ms and .maxTime > $old_10d_ms),
      resolutions: [.[].thanos.downsample.resolution] | unique
    }
  ' <<<"$response")"
  printf 'Bucket %s resolution evidence: %s\n' "$shard" "$summary"
  if [[ "$(jq -r '.downsampled_5m_at_41h or .downsampled_1h_at_10d1h' <<<"$summary")" != "true" ]]; then
    printf 'WARN: Bucket %s has no 5m/1h block covering the old backfill timestamps yet; downsampling is not claimed as verified.\n' "$shard" >&2
  else
    printf 'PASS: Bucket %s has downsampled Block metadata for at least one old backfill age.\n' "$shard"
  fi
done

printf 'PASS: Long-term storage, bucket isolation, and requested failure checks completed.\n'
