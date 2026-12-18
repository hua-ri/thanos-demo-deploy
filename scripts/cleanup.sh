#!/usr/bin/env bash
set -euo pipefail
kind delete cluster --name thanos-a
kind delete cluster --name thanos-b
