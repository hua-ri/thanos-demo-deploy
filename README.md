# Two-Kind Thanos demo

This demo runs two isolated Kind clusters with separate Prometheus/Thanos Sidecar pipelines and two MinIO-backed storage shards. Thanos Query in Kind A provides current and historical queries across both projects.

## Prerequisites

Install and make available on `PATH`:

- Docker
- Kind
- kubectl
- Helmfile
- Helm
- jq
- OpenSSL
- curl
- `envsubst` (provided by gettext)

Docker must be running. The pinned Helm charts are already under `vendor/`; no cloud account or external object storage is required.

## Start the environment

Run all commands from this worktree. The dedicated kubeconfig prevents the demo from depending on or modifying the default kubeconfig file.

```bash
cd /Users/king/workspace-test/thanos-demo-deploy/.worktrees/feature-two-kind-thanos
mkdir -p .run
export KUBECONFIG=/Users/king/workspace-test/thanos-demo-deploy/.worktrees/feature-two-kind-thanos/.run/kubeconfig

kind create cluster --config kind/thanos-a.yaml --kubeconfig "$KUBECONFIG"
kind create cluster --config kind/thanos-b.yaml --kubeconfig "$KUBECONFIG"

scripts/bootstrap.sh

helmfile -f helmfile-a.yaml.gotmpl sync
helmfile -f helmfile-b.yaml.gotmpl sync
```

`scripts/bootstrap.sh` creates the monitoring namespaces and credentials, renders the node-specific Thanos and object-storage configuration into `.run/`, and starts MinIO. The two Helmfile syncs install the remaining releases.

Keep the same `KUBECONFIG` exported for all subsequent kubectl commands. The verification scripts set this worktree's kubeconfig themselves.

## Verify current metrics

The check expects one `demo_app_info` sample for each project. Submit samples through Pushgateway after a fresh installation by running each port-forward in a separate terminal and leaving it running:

```bash
kubectl --context=kind-thanos-a -n monitoring port-forward svc/pushgateway 19091:9091
```

```bash
kubectl --context=kind-thanos-b -n monitoring port-forward svc/pushgateway 19092:9091
```

From a third terminal, submit both samples:

```bash
printf '%s\n' \
  '# TYPE demo_app_info gauge' \
  'demo_app_info{biz="project-a-test"} 1' | \
  curl -fsS --data-binary @- http://127.0.0.1:19091/metrics/job/demo_app_info

printf '%s\n' \
  '# TYPE demo_app_info gauge' \
  'demo_app_info{biz="project-b-test"} 1' | \
  curl -fsS --data-binary @- http://127.0.0.1:19092/metrics/job/demo_app_info
```

Stop the two port-forwards after submitting the samples, then run:

```bash
scripts/verify-current.sh
```

The script queries Thanos on `127.0.0.1:30990` and first asserts that both project Sidecars are registered with no StoreAPI error. It then asserts exactly one series per project, including the `sum by (biz)` aggregation, so Store Gateway lookback alone cannot satisfy the check.

**Pushgateway samples are non-persistent. They must be resubmitted after either Pushgateway pod is recreated.**

## Backfill and verify storage and isolation

Create the historical blocks first:

```bash
scripts/backfill.sh
```

This creates blocks for both projects at approximately 3 hours, 41 hours, and 10 days 1 hour before the run. The 3h/41h blocks are copied into each Prometheus TSDB and uploaded by the normal Sidecar shipper path. The 10d1h block is staged outside the TSDB scan path and uploaded directly to its project's Bucket with `thanos tools bucket upload-blocks`, using the Sidecar's mounted `/etc/thanos/objstore.yml` and explicit project external labels. This avoids Prometheus's 2-day local retention deleting the old block before upload; `shipper.upload-compacted` remains disabled. Exact timestamps are saved in `.run/backfill-timestamps.env` for the verification step.

Then run:

```bash
scripts/verify-storage.sh
```

The script requires the 3h and 10d1h raw blocks in each correct Bucket, checks per-Bucket label isolation, and requires both projects at the exact 3h and 10d1h historical query timestamps. It also checks continued Bucket B queries while Store Gateway A is stopped and current-query availability while Compactor A is stopped. On success, failure, or interruption it restores any stopped component and waits for readiness without hiding the original failure. It also checks the configured retention settings and reports Block resolution evidence.

**5m/1h downsampling is not claimed as verified.** The generated backfill blocks span only 1ms, which is shorter than Thanos's downsampling eligibility thresholds. Their ages alone do not make them eligible; absence of 5m/1h blocks is therefore reported as a warning rather than proof of a configuration failure.

## Grafana

Open Grafana at <http://127.0.0.1:30300>. Its default Prometheus datasource points to Thanos Query.

Retrieve the admin username and password directly from the Kubernetes Secret when needed. These commands print the values only to the current terminal; the credentials are not stored in this README.

```bash
kubectl --context=kind-thanos-a -n monitoring get secret grafana-admin \
  -o jsonpath='{.data.admin-user}' | openssl base64 -d -A
printf '\n'

kubectl --context=kind-thanos-a -n monitoring get secret grafana-admin \
  -o jsonpath='{.data.admin-password}' | openssl base64 -d -A
printf '\n'
```

## Nightingale

The Kind A Helmfile also installs Nightingale 9.4.0 with its own MySQL and Redis. The built-in Prometheus and Categraf are not deployed; Nightingale uses the existing Thanos Query at `thanos-a-query.monitoring.svc.cluster.local:9090`.

Open Nightingale at <http://127.0.0.1:30007>. The demo login is `root` / `root.2020`.

The demo includes a `thanos-query` datasource and a `Demo app missing` alert rule. Run the complete verification:

```bash
scripts/verify-nightingale.sh
```

The script checks all Nightingale Pods, logs in through the API, verifies the Thanos datasource and alert rule, and runs Test Fire with `skip_send=true`. It validates query, event synthesis, effectiveness, pipeline, and mute stages without sending an external notification. Notification receivers are not configured, so a `no_targets` warning is expected.

The example rule is stored in `examples/nightingale-demo-alert-rule.json`. The datasource ID in that example is `1`, which is the ID created by this demo's API setup.

On ARM64 hosts, MySQL 5.7 must be pulled explicitly with `--platform linux/amd64`. If a registry is temporarily unreachable, pull the exact image references on the host and load them into Kind with `kind load docker-image`; do not replace the application version.

## Storage and query topology

- MinIO in Kind A contains two Buckets: `metrics-project-a-test` and `metrics-project-b-test`. Sidecar A writes only Bucket A through `objstore-a`; Sidecar B writes only Bucket B through `objstore-b`.
- Kind A runs two Store Gateways, one per Bucket. Each gateway uses only its shard's object-storage Secret, so a gateway serves only its own project's historical blocks.
- Kind A runs one active Compactor for each Bucket. Compactor A and Compactor B operate independently; there are not two active Compactors writing to the same Bucket. Both are configured with raw and 5m retention of 30 days and 1h retention of one year.
- Thanos Query runs only in Kind A and has DNS discovery disabled. Its four static StoreAPI endpoints are the two Sidecars at `<kind-node-ip>:31991` and the in-cluster Services `thanos-a-storegateway.monitoring.svc.cluster.local:10901` and `thanos-b-storegateway.monitoring.svc.cluster.local:10901`.
- Bootstrap renders the actual Kind node IPs into `.run/thanos-a-values.yaml`. The Sidecar endpoints use node IP plus NodePort because the two Kind clusters cannot resolve each other's Service DNS; the Store Gateway endpoints use Kind A's local Service DNS.

Current queries can use both Sidecars, while historical queries use the matching Store Gateways. External labels distinguish `project-a-test` from `project-b-test` and preserve Bucket isolation.

## Cleanup

**Warning: cleanup permanently deletes both Kind clusters and all test data in them, including Prometheus data, MinIO blocks, and persistent volumes. Both Kind commands explicitly use the fixed `.run/kubeconfig` path derived from the script directory; inherited `KUBECONFIG` values are ignored and the default kubeconfig is not modified. After deleting the clusters, cleanup deletes the generated local credentials `.run/kubeconfig`, `.run/objstore-a.yaml`, and `.run/objstore-b.yaml`. Other `.run` evidence and files outside this worktree are preserved.**

Run exactly:

```bash
scripts/cleanup.sh
```
