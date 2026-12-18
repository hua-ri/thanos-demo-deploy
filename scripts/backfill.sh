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
  if [[ "$output_dir" == "/tmp/blocks" ]]; then
    kubectl --context="$context" -n monitoring exec prometheus-server-0 \
      -c prometheus-server -- sh -c 'cp -r /tmp/blocks/* /data/'
  else
    kubectl --context="$context" -n monitoring exec prometheus-server-0 \
      -c prometheus-server -- sh -c "cp -r '$output_dir'/* /data/"
  fi
}

for shard in a b; do
  if [[ "$shard" == "a" ]]; then
    context="kind-thanos-a"
    biz="project-a-test"
  else
    context="kind-thanos-b"
    biz="project-b-test"
  fi

  kubectl --context="$context" -n monitoring wait \
    --for=condition=Ready pod/prometheus-server-0 --timeout=2m
  create_block "$context" "$biz" "$BACKFILL_TIMESTAMP_3H" /tmp/demo.prom /tmp/blocks
  create_block "$context" "$biz" "$BACKFILL_TIMESTAMP_40H" /tmp/demo-40h.prom /tmp/blocks-40h
  create_block "$context" "$biz" "$BACKFILL_TIMESTAMP_10D" /tmp/demo-10d.prom /tmp/blocks-10d
  printf 'Created uncompacted backfill blocks for %s in %s.\n' "$biz" "$context"
done

printf 'Saved exact backfill timestamps (epoch seconds) in %s.\n' "$RUN_DIR/backfill-timestamps.env"
printf '3h=%s 41h=%s 10d1h=%s\n' \
  "$BACKFILL_TIMESTAMP_3H" "$BACKFILL_TIMESTAMP_40H" "$BACKFILL_TIMESTAMP_10D"
