# Two-Cluster Thanos Validation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build two isolated Kind clusters with independent Prometheus/Sidecar pipelines, two MinIO-backed Thanos storage shards, unified query, and executable acceptance checks.

**Architecture:** Kind A runs the center Query, MinIO, both Store Gateways, both Compactors, Grafana, and one Prometheus. Kind B runs only the second Prometheus. Static NodePort endpoints join both Sidecars and both storage shards into one Thanos Query.

**Tech Stack:** kind v0.25.0, Kubernetes, Helmfile v1.8.7, Prometheus Chart 27.52.0, Thanos Chart 17.3.1 (Thanos 0.39.2), MinIO Chart 17.0.21, Grafana Chart 10.5.15, Pushgateway Chart 3.11.2, jq, Bash.

---

## File Structure

- `kind/thanos-a.yaml`: center Kind cluster and host port mappings.
- `kind/thanos-b.yaml`: remote Kind cluster.
- `helmfile-a.yaml.gotmpl`: MinIO, Prometheus A, Thanos A/B, Grafana, Pushgateway releases for Kind A.
- `helmfile-b.yaml.gotmpl`: Prometheus B and Pushgateway releases for Kind B.
- `environments/`: values separated by component and cluster.
- `vendor/`: pinned chart packages.
- `scripts/bootstrap.sh`: create clusters, namespaces, secrets, and install releases.
- `scripts/verify-current.sh`: assert current metrics and Store registrations.
- `scripts/backfill.sh`: create old TSDB blocks for long-term verification.
- `scripts/verify-storage.sh`: assert bucket isolation, historical queries, and failure behavior.
- `scripts/cleanup.sh`: delete both Kind clusters.
- `README.md`: exact operation and cleanup instructions.

## Task 1: Pin charts and create the Kind topology

**Files:**
- Create: `kind/thanos-a.yaml`
- Create: `kind/thanos-b.yaml`
- Create: `vendor/`

- [ ] **Step 1: Pull the exact charts**

Run:

```bash
mkdir -p vendor .run
helm pull prometheus-community/prometheus --version 27.52.0 --destination vendor
helm pull prometheus-community/prometheus-pushgateway --version 3.11.2 --destination vendor
helm pull grafana/grafana --version 10.5.15 --destination vendor
curl -fL https://charts.bitnami.com/bitnami/thanos-17.3.1.tgz -o vendor/thanos-17.3.1.tgz
curl -fL https://charts.bitnami.com/bitnami/minio-17.0.21.tgz -o vendor/minio-17.0.21.tgz
```

Expected: all five packages exist under `vendor/`.

- [ ] **Step 2: Create the Kind configurations**

`kind/thanos-a.yaml`:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: thanos-a
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30900
        hostPort: 30900
      - containerPort: 30990
        hostPort: 30990
      - containerPort: 30300
        hostPort: 30300
```

`kind/thanos-b.yaml`:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: thanos-b
nodes:
  - role: control-plane
```

- [ ] **Step 3: Validate the configurations**

Run:

```bash
kind create cluster --config kind/thanos-a.yaml
kind create cluster --config kind/thanos-b.yaml
kubectl config get-contexts
```

Expected contexts: `kind-thanos-a`, `kind-thanos-b`.

- [ ] **Step 4: Commit**

```bash
git add kind vendor .gitignore
git commit -m 'chore: pin monitoring demo environment'
```

## Task 2: Create MinIO and object-storage secrets

**Files:**
- Create: `environments/a/minio-values.yaml`
- Create: `environments/shared/objstore-a.yaml`
- Create: `environments/shared/objstore-b.yaml`
- Create: `scripts/bootstrap.sh`

- [ ] **Step 1: Configure MinIO**

`environments/a/minio-values.yaml`:

```yaml
global:
  imageRegistry: docker.m.daocloud.io
  security:
    allowInsecureImages: true
image:
  repository: bitnamilegacy/minio
clientImage:
  repository: bitnamilegacy/minio-client
auth:
  existingSecret: minio-root
  rootUserSecretKey: root-user
  rootPasswordSecretKey: root-password
defaultBuckets: metrics-project-a-test metrics-project-b-test
mode: standalone
service:
  type: NodePort
  nodePorts:
    api: 30900
console:
  enabled: false
persistence:
  enabled: true
  size: 10Gi
resources:
  requests:
    cpu: 100m
    memory: 256Mi
  limits:
    cpu: "1"
    memory: 1Gi
```

- [ ] **Step 2: Generate credentials and create Secrets**

In `scripts/bootstrap.sh`, generate `MINIO_PASSWORD` with `openssl rand -base64 24` and create:

```bash
kubectl --context=kind-thanos-a -n monitoring create secret generic minio-root \
  --from-literal=root-user=admin \
  --from-literal=root-password="$MINIO_PASSWORD"
```

Do not echo the password or commit it.

- [ ] **Step 3: Generate per-shard object configuration**

Resolve the Kind A node IP:

```bash
A_NODE_IP=$(kubectl --context=kind-thanos-a get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
```

`environments/shared/objstore-a.yaml` and `objstore-b.yaml` must use `type: S3`, endpoint `${A_NODE_IP}:30900`, `insecure: true`, and their respective bucket names. Write them with `envsubst` into `.run/` and create `objstore-a` and `objstore-b` Secrets in both namespaces.

- [ ] **Step 4: Install MinIO and verify buckets**

Run:

```bash
helmfile --kube-context=kind-thanos-a -f helmfile-a.yaml.gotmpl --selector name=minio sync
kubectl --context=kind-thanos-a -n monitoring wait --for=condition=Ready pod -l app.kubernetes.io/name=minio --timeout=5m
kubectl --context=kind-thanos-a -n monitoring exec deploy/minio -- ls -1 /bitnami/minio/data
```

Expected: `metrics-project-a-test` and `metrics-project-b-test`.

- [ ] **Step 5: Commit**

```bash
git add environments scripts helmfile-a.yaml.gotmpl
git commit -m 'feat: add isolated object storage'
```

## Task 3: Deploy Prometheus and Sidecar in both clusters

**Files:**
- Create: `environments/a/prometheus-values.yaml`
- Create: `environments/b/prometheus-values.yaml`

- [ ] **Step 1: Configure Prometheus A**

Use StatefulSet, 10Gi PVC, retention `2d`, min/max block duration `2h`, and:

```yaml
global:
  external_labels:
    biz: project-a-test
    cmdb_biz: project-a
    cmdb_env: test
    prometheus: monitoring/prometheus-prometheus
    prometheus_replica: prometheus-prometheus-prometheus-0
```

Add Thanos Sidecar image `docker.m.daocloud.io/bitnamilegacy/thanos:0.39.2-debian-12-r2` with:

```text
sidecar
--prometheus.url=http://localhost:9090
--tsdb.path=/data
--objstore.config-file=/etc/thanos/objstore.yml
--grpc-address=0.0.0.0:10901
--http-address=0.0.0.0:10902
```

Mount Secret `objstore-a` at `/etc/thanos`. Add a NodePort Service on `10901/31991` selecting the Prometheus Pod.

- [ ] **Step 2: Configure Prometheus B identically except identity**

Use `biz=project-b-test`, `cmdb_biz=project-b`, and Secret `objstore-b`. Keep the same replica label `prometheus-prometheus-prometheus-0` because it only needs to distinguish replicas within one cluster.

- [ ] **Step 3: Disable unrelated subcharts**

For both clusters set:

```yaml
alertmanager:
  enabled: false
kube-state-metrics:
  enabled: false
prometheus-node-exporter:
  enabled: false
prometheus-pushgateway:
  enabled: false
```

The independently managed Pushgateway release remains enabled separately.

- [ ] **Step 4: Deploy and verify Sidecars**

Run:

```bash
helmfile --kube-context=kind-thanos-a -f helmfile-a.yaml.gotmpl --selector name=prometheus sync
helmfile --kube-context=kind-thanos-b -f helmfile-b.yaml.gotmpl --selector name=prometheus sync
```

Expected: `prometheus-server-0` in both clusters is 3/3 Ready with `prometheus-server`, `prometheus-server-configmap-reload`, and `thanos-sidecar` containers.

- [ ] **Step 5: Commit**

```bash
git add environments helmfile-a.yaml.gotmpl helmfile-b.yaml.gotmpl
git commit -m 'feat: deploy both Prometheus pipelines'
```

## Task 4: Deploy both Thanos shards and unified Query

**Files:**
- Create: `environments/a/thanos-a-values.yaml`
- Create: `environments/a/thanos-b-values.yaml`
- Create: `environments/a/grafana-values.yaml`

- [ ] **Step 1: Configure shard A**

Enable Query, Store Gateway, and Compactor. Disable Query Frontend, Ruler, Receiver, Bucket Web, and the embedded MinIO subchart.

Use Secret `objstore-a`, one Store Gateway, one active Compactor, and `compactor.consistencyDelay: 0m` for the test.

- [ ] **Step 2: Configure shard B**

Disable Query and Query Frontend. Enable one Store Gateway and one Compactor using Secret `objstore-b`. Keep one active Compactor per shard.

- [ ] **Step 3: Configure Query endpoints and deduplication**

In shard A set:

```yaml
query:
  enabled: true
  replicaLabel:
    - prometheus_replica
  dnsDiscovery:
    enabled: false
  stores:
    - <A_NODE_IP>:31991
    - <B_NODE_IP>:31991
    - thanos-a-storegateway.monitoring.svc:10901
    - thanos-b-storegateway.monitoring.svc:10901
```

Render actual Kind node IPs with `envsubst` into `.run/`; do not use placeholders in the applied values.

- [ ] **Step 4: Configure Grafana**

Use admin Secret `grafana-admin`, one replica, NodePort `30300`, and a Prometheus datasource pointing to:

```text
http://thanos-a-query.monitoring.svc:9090
```

- [ ] **Step 5: Deploy and verify stores**

Run:

```bash
helmfile --kube-context=kind-thanos-a -f helmfile-a.yaml.gotmpl sync
curl -s http://127.0.0.1:30990/api/v1/stores | jq
```

Expected: both Sidecars and both Store Gateways are `UP`.

- [ ] **Step 6: Commit**

```bash
git add environments helmfile-a.yaml.gotmpl
git commit -m 'feat: add unified query and two storage shards'
```

## Task 5: Verify current cross-cluster metrics

**Files:**
- Create: `scripts/verify-current.sh`

- [ ] **Step 1: Push one demo metric in each cluster**

Expose each Pushgateway on NodePort `30091` and submit:

```text
# TYPE demo_app_info gauge
demo_app_info{biz="project-a-test"} 1
```

Use `project-b-test` in Kind B. Scrape `pushgateway.monitoring.svc:9091` in each Prometheus.

- [ ] **Step 2: Assert current query output**

Run:

```bash
curl -sG http://127.0.0.1:30990/api/v1/query \
  --data-urlencode 'query=demo_app_info' | jq
```

Expected: one series for `project-a-test` and one for `project-b-test`.

- [ ] **Step 3: Assert aggregation**

Run:

```bash
curl -sG http://127.0.0.1:30990/api/v1/query \
  --data-urlencode 'query=sum by (biz) (demo_app_info)' | jq
```

Expected: two rows, each with value `1`.

- [ ] **Step 4: Commit**

```bash
git add scripts/verify-current.sh
git commit -m 'test: verify current cross-cluster metrics'
```

## Task 6: Backfill and verify long-term storage and isolation

**Files:**
- Create: `scripts/backfill.sh`
- Create: `scripts/verify-storage.sh`

- [ ] **Step 1: Backfill old blocks**

Create an OpenMetrics file containing `demo_app_info` with a timestamp three hours earlier. Run inside each Prometheus Pod:

```bash
promtool tsdb create-blocks-from openmetrics /tmp/demo.prom --output-dir /tmp/blocks
cp -r /tmp/blocks/* /data/
```

Sidecar must upload the generated uncompacted block to its assigned Bucket. Do not enable `shipper.upload-compacted` globally; use the natural upload path for the new block.

- [ ] **Step 2: Verify bucket isolation**

Inspect both MinIO bucket paths and assert:

- Bucket A contains only `project-a-test` Block metadata.
- Bucket B contains only `project-b-test` Block metadata.
- No Bucket contains the other project's External Labels.

- [ ] **Step 3: Verify historical query**

Query `demo_app_info` three hours earlier through `127.0.0.1:30990`. Expected: both projects return data through their Store Gateways.

- [ ] **Step 4: Verify shard failure isolation**

Scale Store Gateway A to zero and query `demo_app_info{biz="project-b-test"}`. Expected: successful result. Restore it to one and verify readiness.

Scale Compactor A to zero and query both projects. Expected: query remains available; no compaction write conflict. Restore it to one.

- [ ] **Step 5: Commit**

```bash
git add scripts/backfill.sh scripts/verify-storage.sh
git commit -m 'test: verify long-term storage and shard isolation'
```

## Task 7: Document reproducible operation and cleanup

**Files:**
- Create: `README.md`
- Create: `scripts/cleanup.sh`

- [ ] **Step 1: Document exact commands**

Include bootstrap, current verification, Backfill, storage verification, Grafana URL `http://127.0.0.1:30300`, credentials retrieval without printing secrets into committed files, and cleanup.

- [ ] **Step 2: Implement cleanup**

`scripts/cleanup.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail
kind delete cluster --name thanos-a
kind delete cluster --name thanos-b
```

Do not delete any context or resource outside the two Kind clusters.

- [ ] **Step 3: Run final checks**

Run:

```bash
helmfile -f helmfile-a.yaml.gotmpl template > .run/a.yaml
helmfile -f helmfile-b.yaml.gotmpl template > .run/b.yaml
bash -n scripts/bootstrap.sh scripts/verify-current.sh scripts/backfill.sh scripts/verify-storage.sh scripts/cleanup.sh
git diff --check
```

Expected: all commands succeed.

- [ ] **Step 4: Commit**

```bash
git add README.md scripts/cleanup.sh
git commit -m 'docs: add operation and cleanup guide'
```

## Plan Self-Review

- Both clusters, both Buckets, independent Store Gateways and single active Compactors are covered.
- Current query, long-term Backfill, aggregation, shard isolation, Compactor behavior, and cleanup all have executable checks.
- No task depends on cloud credentials, existing clusters, Federation, Query Frontend, or production HA.
