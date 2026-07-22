# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

A `Makefile` at the repo root wraps everything below — `make help` lists the targets. The most useful ones are `make up` (start the stack), `make smoke` (assert the TTL boundary end to end), `make load` (k6), and `make check` (gofmt + vet + build). Note that `make check` currently fails on the pre-existing formatting of `internal/observability/logger.go`; run `make fmt` to clear it.

The raw commands:

```bash
# Run locally (requires an OTLP collector on localhost:4317)
cp .env.example .env
go run ./cmd/server

# Run with full observability stack (app + OTel collector)
cd deploy && docker compose up

# Build binary
go build -o /bin/server ./cmd/server

# Build Docker image
docker build -t caching-fire-go .

# Tidy dependencies
go mod tidy

# Format and vet
gofmt -l .
go vet ./...

# Deploy to Kubernetes — the chart has NO base values.yaml, so one of the
# two environment files is mandatory (a bare `helm install` will fail).
helm install caching-fire-go deploy/helm/caching-fire-go -f deploy/helm/caching-fire-go/values-minikube.yaml
helm install caching-fire-go deploy/helm/caching-fire-go -f deploy/helm/caching-fire-go/values-eks.yaml

# Test endpoints
curl localhost:8080/example
curl localhost:8080/healthz

# Cache endpoints — /hit returns the key that /fetch needs
KEY=$(curl -s -X POST localhost:8080/hit | grep -o '"key":"[^"]*"' | cut -d'"' -f4)
curl -s "localhost:8080/fetch?key=$KEY"

# Load test (needs the compose stack up; k6 is behind the `load` profile so it
# does not start with `docker compose up`)
cd deploy && docker compose run --rm k6
cd deploy && docker compose run --rm -e DURATION=30s -e FETCH_DELAY=5 k6
```

There is no test suite in this repo yet — `go test ./...` will find nothing.

## Architecture

This is a Go HTTP service (Gin) with OpenTelemetry traces, metrics, and logs all wired at startup and exported via OTLP gRPC to an OTel collector.

**Startup flow** (`cmd/server/main.go`):
1. `config.Load()` reads env vars into a `Config` struct.
2. `observability.Setup(ctx, serviceName, otlpEndpoint)` initialises all three OTel providers (trace, metric, log) and returns a single `shutdown` func that flushes all three.
3. Gin engine is created with `otelgin` middleware for automatic per-request spans.
4. On `SIGINT`/`SIGTERM`: HTTP server drains (10 s), then `shutdown()` flushes OTel buffers.

**Observability package** (`internal/observability/`):
- `setup.go` — the single public entry point; composes tracer, meter, and logger providers and returns one shutdown func.
- `tracer.go` — OTLP gRPC trace exporter; registers the global `otel.TracerProvider` and a `TraceContext`+`Baggage` propagator.
- `meter.go` — OTLP gRPC metric exporter with a periodic reader; registers the global `otel.MeterProvider`.
- `logger.go` — OTLP gRPC log exporter; also installs a `multiHandler` on `slog.Default` that fans records to **both** stdout (JSON) and the OTel collector simultaneously.

All three exporters are constructed with `WithInsecure()` — plaintext gRPC, no TLS. This assumes the collector is a localhost sidecar or in-cluster service. Adding TLS means changing all three files.

The instrumentation scope name `"caching-fire-go"` is hardcoded in `handler/example.go`, `handler/cache.go`, and `logger.go` rather than derived from `cfg.ServiceName`. Renaming the service via `OTEL_SERVICE_NAME` changes the resource attribute but not these scope names.

**Known gaps** (present in the starter, not bugs to work around silently):
- `LOG_LEVEL` is read into `Config` but never applied — `logger.go` hardcodes `slog.LevelInfo` on the stdout handler. Wiring it up means parsing `cfg.LogLevel` and threading it into `Setup`.
- The `metric.Int64Counter` / `Float64Histogram` constructor errors in `handler.NewExample` and `handler.NewCache` are discarded with `_`.
- `internal/cache` has no OTel instrumentation of its own — Valkey round trips show up as latency recorded by the handler, not as child spans. `valkey-go` ships a `valkeyotel` submodule if real client spans are wanted.

## Cache endpoints

`internal/cache/valkey.go` wraps `valkey-go` with three operations (`Set`, `Get`, `Ping`) and translates the Valkey nil reply into a sentinel `cache.ErrMiss` — callers use `errors.Is`, never a nil-string check.

`internal/handler/cache.go` serves both endpoints:
- `POST|GET /hit` — generates 1536 random bytes, base64-encodes them to exactly 2048 chars (that is where the "2 KB" comes from), stores under `payload:<16 random hex bytes>` with `cfg.CacheTTL`, and returns the key plus `stored_at`/`expires_at`.
- `GET /fetch?key=` — **200** on hit, **404** on miss, **400** if `key` is absent. The 404-on-miss is load-bearing: the k6 script distinguishes hit from miss by status code alone.

Metrics: `cache_hits_total`, `cache_misses_total`, `cache_stores_total`, and `cache_operation_latency_seconds` (tagged `operation=set|get`). Spans: `cache.hit` and `cache.fetch`, both carrying a `cache.key` attribute and `cache.hit` bool.

`CACHE_TTL_SECONDS` (default 10) and `VALKEY_ADDR` (default `localhost:6379`) drive this. Startup fails fast if Valkey is unreachable.

## Load testing

`deploy/k6/hit-fetch.js` models the intended access pattern: `/hit`, `sleep(FETCH_DELAY)`, `/fetch`. With the default 5 s delay against a 10 s TTL, every fetch lands inside the window, so the script asserts `cache_misses: ['count==0']` — a miss means the value went away early, not that the test is flaky.

It uses a `constant-arrival-rate` executor, so **VU count must cover `rate × FETCH_DELAY`** concurrent parked iterations (10/s × 5 s = 50, preallocated 100). Raising `FETCH_DELAY` or `rate` without raising `preAllocatedVUs`/`maxVUs` makes k6 warn about insufficient VUs and drop iterations.

Setting `FETCH_DELAY` above the TTL is the interesting failure demo: fetches then miss and the threshold fails on purpose.

**Handler pattern** (`internal/handler/example.go`):
- Initialise `metric.Int64Counter` and `metric.Float64Histogram` in the constructor via `otel.Meter(...)`.
- In `Handle`: pull `ctx` from `c.Request.Context()`, start a child span via `otel.Tracer(...).Start(ctx, "span.name")`, log with `slog.InfoContext(ctx, ...)` (trace ID is correlated automatically), record metrics, then call `span.End()` via defer.

**Deploy** (`deploy/`):
- `docker-compose.yml` — runs the app, `valkey/valkey:9.1.0`, and `otel/opentelemetry-collector-contrib` together; the collector listens on `:4317` (gRPC) and `:4318` (HTTP), exposes Prometheus scrape at `:8889`, and health-check at `:13133`. Valkey runs with persistence off (`--save "" --appendonly no`) — this is a cache, and a restart is meant to lose everything. The app waits on `service_healthy`, not just `service_started`, because it dials Valkey during startup and exits if that fails.
- The `k6` service sits behind the `load` profile so `docker compose up` does not start generating traffic. Run it with `docker compose run --rm k6`.
- The Helm chart does **not** deploy Valkey — `values-minikube.yaml`/`values-eks.yaml` have no `VALKEY_ADDR`, so a Helm install needs one pointed at an external instance (ElastiCache, a Bitnami Valkey release, etc.).
- `otel-collector.yaml` — OTLP receiver → batch processor → `debug` exporter (traces/logs) and `prometheus` exporter (metrics).
- `deploy/helm/caching-fire-go/` — Helm chart for Kubernetes with separate `values-minikube.yaml` and `values-eks.yaml`.

## Adding a handler

1. Create `internal/handler/yourhandler.go` following `example.go`.
2. Register the route in `cmd/server/main.go`.
3. Always pass `ctx` from `c.Request.Context()` downstream — this carries the trace context.

## Renaming the module

```bash
find . -type f -name "*.go" | xargs sed -i 's|github.com/your-org/caching-fire-go|github.com/you/your-service|g'
sed -i 's|github.com/your-org/caching-fire-go|github.com/you/your-service|g' go.mod
```
