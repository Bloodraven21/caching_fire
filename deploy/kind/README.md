# Local Kubernetes test — kind + Valkey operator

Runs the whole `caching-fire-go` cache demo on a local [kind](https://kind.sigs.k8s.io/)
cluster: a Valkey cluster managed by the Valkey operator, the Go app pointed at
it, and a k6 Job driving the `/hit` → wait → `/fetch` pattern from inside the
cluster.

```
┌─ kind cluster: caching-fire ─────────────────────────────────────────────┐
│                                                                           │
│  ns/valkey-operator-system     ns/valkey            ns/caching-fire       │
│  ┌───────────────────┐         ┌──────────────┐     ┌──────────────────┐  │
│  │  valkey-operator  │ ─CRDs─▶ │ ValkeyCluster│     │ Deploy: app x5   │  │
│  └───────────────────┘         │ 3 shards     │◀────┤ VALKEY_ADDR ─────┼┐ │
│                                │ 6 pods       │ 6379│ Svc :80 (ClusterIP)│ │
│                                │ headless Svc │     └────────▲─────────┘│ │
│                                └──────────────┘              │ http     │ │
│                                                     ┌────────┴─────────┐│ │
│                                                     │ Job: k6-hit-fetch││ │
│                                                     └──────────────────┘│ │
└───────────────────────────────────────────────────────────────────────────┘
```

## Prerequisites

- `docker`, `kind`, `kubectl`, `helm`
- A Helm repo named **`valkey`** already added (the one the operator/resources
  charts are installed from). The Makefile invokes `helm install … valkey/valkey-operator`
  and `valkey/valkey-resources` verbatim.

## One command

From the repo root:

```bash
make kind-all
```

That runs, in order:

| Step | Target | What it does |
|------|--------|--------------|
| 1 | `kind-up` | Create the `caching-fire` kind cluster (skipped if it exists) |
| 2 | `valkey-operator` | `helm install valkey-operator valkey/valkey-operator -n valkey-operator-system --create-namespace`, wait for the operator Deployment |
| 3 | `valkey-cluster` | `helm install my-cluster valkey/valkey-resources -n valkey --create-namespace`, wait for the ValkeyCluster pods to be Ready |
| 4 | `kind-image` | `docker build` the app image and `kind load` it into the cluster |
| 5 | `deploy-app` | `helm upgrade --install` the app chart with `values-kind.yaml` into `ns/caching-fire`, wait for rollout |
| 6 | `k6-job` | Build a ConfigMap from `deploy/k6/hit-fetch.js`, apply the k6 Job, and tail its logs |

Each target also runs standalone — see `make help`.

## Teardown

```bash
make kind-down     # deletes the whole kind cluster
```

## How the app finds Valkey

The Valkey operator does **not** name its Service after the Helm release. For
release `my-cluster` in `ns/valkey`, it creates a **headless** Service
(`CLUSTER-IP: None`) named:

```
valkey-my-cluster-valkey-resources
```

so the in-cluster DNS name is:

```
valkey-my-cluster-valkey-resources.valkey.svc.cluster.local:6379
```

That value is set as `VALKEY_ADDR` in
[`deploy/helm/caching-fire-go/values-kind.yaml`](../helm/caching-fire-go/values-kind.yaml)
under `configMap.extraData`. Being headless, the DNS name resolves to the
ValkeyCluster pod IPs; `valkey-go` connects to one and auto-discovers the rest of
the 3-shard topology. The connection is plaintext with no auth.

> **If you re-run against a differently-named release/namespace**, confirm the
> Service name first and update that one line:
> ```bash
> make valkey-svc          # kubectl -n valkey get svc
> ```
> The app fail-fasts on a bad Valkey address — pods will `CrashLoopBackOff` with
> `no such host` rather than start. After editing `VALKEY_ADDR`:
> ```bash
> make deploy-app
> kubectl -n caching-fire rollout restart deploy/caching-fire-go
> ```

## Running / re-running the load test

```bash
make k6-job
```

Re-runnable any time: it deletes the previous Job, rebuilds the script ConfigMap
from `deploy/k6/hit-fetch.js`, applies the Job, and prints the k6 summary. The
Job runs `DURATION=30s`, `FETCH_DELAY=5` against a 10s TTL, so every fetch should
land inside the window and `cache_misses` should be `0`. Tune those by editing
the `env` block in [`k6-job.yaml`](./k6-job.yaml).

## Poking at the app by hand

```bash
make app-forward     # forwards svc/caching-fire-go -> localhost:8080
# in another shell:
KEY=$(curl -s -X POST localhost:8080/hit | grep -o '"key":"[^"]*"' | cut -d'"' -f4)
curl -s "localhost:8080/fetch?key=$KEY"
```

## Notes

- **No OTel collector** is deployed here. The app's OTLP exporter dials lazily, so
  it still runs; it just logs periodic export errors. Deploy a Service named
  `otel-collector` (or change `config.otlpEndpoint` in `values-kind.yaml`) to
  silence them.
- The image uses `pullPolicy: Never` and tag `local` — it is side-loaded with
  `kind load`, never pulled from a registry. Rebuild and reload after code
  changes with `make kind-image && make deploy-app`.
