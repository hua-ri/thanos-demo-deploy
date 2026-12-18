#!/usr/bin/env bash
set -euo pipefail

umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_DIR="$ROOT_DIR/.run"
export KUBECONFIG="$RUN_DIR/kubeconfig"

cd "$ROOT_DIR"
mkdir -p "$RUN_DIR"

for context in kind-thanos-a kind-thanos-b; do
  kubectl --context="$context" create namespace monitoring \
    --dry-run=client -o yaml | kubectl --context="$context" apply -f -
done

if kubectl --context=kind-thanos-a -n monitoring get secret minio-root >/dev/null 2>&1; then
  MINIO_PASSWORD="$(kubectl --context=kind-thanos-a -n monitoring get secret minio-root \
    -o jsonpath='{.data.root-password}' | openssl base64 -d -A)"
else
  MINIO_PASSWORD="$(openssl rand -base64 24)"
  kubectl --context=kind-thanos-a -n monitoring create secret generic minio-root \
    --from-literal=root-user=admin \
    --from-literal=root-password="$MINIO_PASSWORD"
fi

if [[ -z "$MINIO_PASSWORD" ]]; then
  printf 'MinIO root password is empty\n' >&2
  exit 1
fi
export MINIO_PASSWORD

if ! kubectl --context=kind-thanos-a -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  GRAFANA_PASSWORD="$(openssl rand -base64 24)"
  kubectl --context=kind-thanos-a -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$GRAFANA_PASSWORD"
  unset GRAFANA_PASSWORD
fi

A_NODE_IP="$(kubectl --context=kind-thanos-a get nodes \
  -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
if [[ -z "$A_NODE_IP" ]]; then
  printf 'Kind A node InternalIP was not found\n' >&2
  exit 1
fi
export A_NODE_IP

B_NODE_IP="$(kubectl --context=kind-thanos-b get nodes \
  -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
if [[ -z "$B_NODE_IP" ]]; then
  printf 'Kind B node InternalIP was not found\n' >&2
  exit 1
fi
export B_NODE_IP

envsubst '${A_NODE_IP} ${B_NODE_IP}' \
  < environments/a/thanos-a-values.yaml \
  > "$RUN_DIR/thanos-a-values.yaml"

for shard in a b; do
  envsubst '${A_NODE_IP} ${MINIO_PASSWORD}' \
    < "environments/shared/objstore-$shard.yaml" \
    > "$RUN_DIR/objstore-$shard.yaml"
  chmod 600 "$RUN_DIR/objstore-$shard.yaml"
done

for context in kind-thanos-a kind-thanos-b; do
  for shard in a b; do
    kubectl --context="$context" -n monitoring create secret generic "objstore-$shard" \
      --from-file=objstore.yml="$RUN_DIR/objstore-$shard.yaml" \
      --dry-run=client -o yaml | kubectl --context="$context" apply -f -
  done
done

helmfile --kube-context=kind-thanos-a -f helmfile-a.yaml.gotmpl \
  --selector name=minio sync

kubectl --context=kind-thanos-a -n monitoring wait \
  --for=condition=Ready pod -l app.kubernetes.io/name=minio --timeout=5m
kubectl --context=kind-thanos-a -n monitoring exec deploy/minio -- \
  ls -1 /bitnami/minio/data
