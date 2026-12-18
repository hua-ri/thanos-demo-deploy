#!/usr/bin/env bash
set -euo pipefail

umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="$ROOT_DIR/.run"
export KUBECONFIG="$RUN_DIR/kubeconfig"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

command -v kubectl >/dev/null 2>&1 || fail "kubectl is required"
[[ -f "$KUBECONFIG" ]] || fail "Kubeconfig not found: $KUBECONFIG"
mkdir -p "$RUN_DIR"

NOW="$(date -u +%s)"
BACKFILL_TIMESTAMP_3H=$((NOW - 3 * 60 * 60))
BACKFILL_TIMESTAMP_40H=$((NOW - 41 * 60 * 60))
BACKFILL_TIMESTAMP_10D=$((NOW - (10 * 24 + 1) * 60 * 60))

cat > "$RUN_DIR/backfill-timestamps.env" <<EOF
BACKFILL_TIMESTAMP_3H=$BACKFILL_TIMESTAMP_3H
BACKFILL_TIMESTAMP_40H=$BACKFILL_TIMESTAMP_40H
BACKFILL_TIMESTAMP_10D=$BACKFILL_TIMESTAMP_10D
EOF
chmod 600 "$RUN_DIR/backfill-timestamps.env"

create_block() {
  local context="$1"
  local biz="$2"
  local timestamp="$3"
  local input_file="$4"
  local output_dir="$5"

  printf '%s\n' \
    '# HELP demo_app_info Backfilled demo application identity.' \
    '# TYPE demo_app_info gauge' \
    "demo_app_info{biz=\"$biz\"} 1 $timestamp" \
    '# EOF' | kubectl --context="$context" -n monitoring exec -i prometheus-server-0 \
    -c prometheus-server -- sh -c "cat > '$input_file'"

  kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c prometheus-server -- sh -c "rm -rf '$output_dir'"
  if ! kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c prometheus-server -- promtool tsdb create-blocks-from openmetrics \
    "$input_file" --output-dir "$output_dir"; then
    kubectl --context="$context" -n monitoring exec prometheus-server-0 \
      -c prometheus-server -- promtool tsdb create-blocks-from openmetrics \
      "$input_file" "$output_dir"
  fi
  kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c prometheus-server -- sh -c "cp -r '$output_dir'/* /data/"
}

upload_old_block() {
  local context="$1"
  local shard="$2"
  local timestamp="$3"
  local staging_dir="/data/thanos-direct-upload-$shard"
  local block_id

  create_block "$context" "$biz" "$timestamp" /tmp/demo-10d.prom /tmp/blocks-10d
  kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c prometheus-server -- sh -c \
    "rm -rf '$staging_dir' && mkdir -p '$staging_dir' && cp -r /tmp/blocks-10d/* '$staging_dir'/"
  block_id="$(kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c prometheus-server -- ls -1 "$staging_dir")"
  [[ "$block_id" =~ ^[0-9A-Z]{26}$ ]] || fail "Unexpected generated Block ID: $block_id"

  kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c thanos-sidecar -- thanos tools bucket upload-blocks \
    --objstore.config-file=/etc/thanos/objstore.yml \
    --path="$staging_dir" \
    --label="biz=\"$biz\"" \
    --label="cmdb_biz=\"project-$shard\"" \
    --label='cmdb_env="test"' \
    --label='prometheus="monitoring/prometheus-prometheus"' \
    --label='prometheus_replica="prometheus-prometheus-prometheus-0"'
  kubectl --context="$context" -n monitoring exec prometheus-server-0 \
    -c prometheus-server -- rm -rf "$staging_dir"
  printf 'Directly uploaded 10d1h Block %s for %s.\n' "$block_id" "$biz"
}

for shard in a b; do
  context="kind-thanos-$shard"
  biz="project-$shard-test"

  kubectl --context="$context" -n monitoring wait \
    --for=condition=Ready pod/prometheus-server-0 --timeout=2m
  create_block "$context" "$biz" "$BACKFILL_TIMESTAMP_3H" /tmp/demo.prom /tmp/blocks
  create_block "$context" "$biz" "$BACKFILL_TIMESTAMP_40H" /tmp/demo-40h.prom /tmp/blocks-40h
  printf 'Created uncompacted 3h/41h backfill blocks for %s in %s.\n' "$biz" "$context"
  upload_old_block "$context" "$shard" "$BACKFILL_TIMESTAMP_10D"
done

printf 'Saved exact backfill timestamps (epoch seconds) in %s.\n' "$RUN_DIR/backfill-timestamps.env"
printf '3h=%s 41h=%s 10d1h=%s\n' \
  "$BACKFILL_TIMESTAMP_3H" "$BACKFILL_TIMESTAMP_40H" "$BACKFILL_TIMESTAMP_10D"
