#!/usr/bin/env bash
set -euo pipefail

RUN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.run"
KUBECONFIG="$RUN_DIR/kubeconfig"

kind delete cluster --name thanos-a --kubeconfig "$KUBECONFIG"
kind delete cluster --name thanos-b --kubeconfig "$KUBECONFIG"
rm -f -- "$KUBECONFIG" "$RUN_DIR/objstore-a.yaml" "$RUN_DIR/objstore-b.yaml"
