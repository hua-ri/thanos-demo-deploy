#!/usr/bin/env bash
set -euo pipefail
kind delete cluster --name thanos-a --kubeconfig /Users/king/workspace-test/thanos-demo-deploy/.worktrees/feature-two-kind-thanos/.run/kubeconfig
kind delete cluster --name thanos-b --kubeconfig /Users/king/workspace-test/thanos-demo-deploy/.worktrees/feature-two-kind-thanos/.run/kubeconfig
