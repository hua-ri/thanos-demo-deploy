#!/usr/bin/env bash
set -euo pipefail

KUBECONFIG="${KUBECONFIG:-/Users/king/workspace-test/thanos-demo-deploy/.worktrees/feature-two-kind-thanos/.run/kubeconfig}"
RUN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.run"

kind delete cluster --name thanos-a --kubeconfig "$KUBECONFIG"
kind delete cluster --name thanos-b --kubeconfig "$KUBECONFIG"
rm -f -- "$KUBECONFIG" "$RUN_DIR/objstore-a.yaml" "$RUN_DIR/objstore-b.yaml"
