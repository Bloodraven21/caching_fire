BINARY      := server
CHART       := deploy/helm/caching-fire-go
COMPOSE     := docker compose -f deploy/docker-compose.yml
BASE_URL    ?= http://localhost:8080
DURATION    ?= 1m
FETCH_DELAY ?= 5

# kind / k8s
KIND_CLUSTER := caching-fire
APP_NS       := caching-fire
VALKEY_NS    := valkey
IMAGE        := caching-fire-go:local

.DEFAULT_GOAL := help

## help: list available targets
help:
	@grep -E '^## ' $(MAKEFILE_LIST) | sed 's/^## /  /' | column -t -s ':'

# --- build -----------------------------------------------------------------

## build: compile the server binary into bin/
build:
	go build -o bin/$(BINARY) ./cmd/server

## run: run the server locally (needs a collector and Valkey reachable)
run:
	go run ./cmd/server

## tidy: sync go.mod and go.sum
tidy:
	go mod tidy

## fmt: gofmt every package in place
fmt:
	gofmt -w .

## vet: run go vet
vet:
	go vet ./...

## check: fail if anything is unformatted, then vet and build
check:
	@unformatted=$$(gofmt -l .); \
	if [ -n "$$unformatted" ]; then \
		echo "gofmt needed:"; echo "$$unformatted"; exit 1; \
	fi
	go vet ./...
	go build ./...

# --- stack -----------------------------------------------------------------

## up: build and start app + Valkey + collector in the background
up:
	$(COMPOSE) up -d --build

## down: stop the stack and drop its volumes
down:
	$(COMPOSE) down -v

## logs: tail logs from every service
logs:
	$(COMPOSE) logs -f

## ps: show stack status
ps:
	$(COMPOSE) ps

## docker-build: build the app image on its own
docker-build:
	docker build -t caching-fire-go .

# --- exercising the cache --------------------------------------------------

## smoke: hit, fetch inside the TTL (expect 200), fetch after it (expect 404)
smoke:
	@set -e; \
	echo "POST /hit"; \
	key=$$(curl -sf -X POST $(BASE_URL)/hit | grep -o '"key":"[^"]*"' | cut -d'"' -f4); \
	echo "  key=$$key"; \
	echo "waiting $(FETCH_DELAY)s (TTL is 10s, so this must hit)"; \
	sleep $(FETCH_DELAY); \
	code=$$(curl -s -o /dev/null -w '%{http_code}' "$(BASE_URL)/fetch?key=$$key"); \
	echo "  GET /fetch -> $$code (want 200)"; \
	[ "$$code" = "200" ] || exit 1; \
	echo "waiting for the key to expire"; \
	sleep 6; \
	code=$$(curl -s -o /dev/null -w '%{http_code}' "$(BASE_URL)/fetch?key=$$key"); \
	echo "  GET /fetch -> $$code (want 404)"; \
	[ "$$code" = "404" ] || exit 1; \
	echo "smoke OK"

## load: run the k6 hit/fetch scenario against the stack
load:
	$(COMPOSE) run --rm -e DURATION=$(DURATION) -e FETCH_DELAY=$(FETCH_DELAY) k6

## load-expire: same run with the fetch pushed past the TTL — thresholds fail on purpose
load-expire:
	$(COMPOSE) run --rm -e DURATION=$(DURATION) -e FETCH_DELAY=12 k6

# --- deploy ----------------------------------------------------------------

## helm-minikube: install the chart with the minikube values
helm-minikube:
	helm upgrade --install caching-fire-go $(CHART) -f $(CHART)/values-minikube.yaml

## helm-eks: install the chart with the EKS values
helm-eks:
	helm upgrade --install caching-fire-go $(CHART) -f $(CHART)/values-eks.yaml

# --- kind / kubernetes -----------------------------------------------------

## kind-all: full local k8s demo — cluster, valkey operator+cluster, app, k6
kind-all: kind-up valkey-operator valkey-cluster kind-image deploy-app k6-job
	@echo "kind stack ready: Valkey + app deployed, k6 run finished (logs above)."

## kind-up: create the kind cluster if it does not already exist
kind-up:
	@kind get clusters | grep -qx $(KIND_CLUSTER) \
		|| kind create cluster --name $(KIND_CLUSTER) --config deploy/kind/kind-config.yaml

## kind-down: delete the kind cluster and everything in it
kind-down:
	kind delete cluster --name $(KIND_CLUSTER)

## valkey-operator: install the Valkey operator (creates its namespace)
valkey-operator:
	helm install valkey-operator valkey/valkey-operator -n valkey-operator-system --create-namespace
	kubectl -n valkey-operator-system wait --for=condition=available deploy --all --timeout=180s

## valkey-cluster: install the Valkey cluster CR and wait for its pods
valkey-cluster:
	helm install my-cluster valkey/valkey-resources -n $(VALKEY_NS) --create-namespace
	@echo "waiting for the operator to create Valkey pods in ns/$(VALKEY_NS)..."
	@for i in $$(seq 1 30); do \
		kubectl -n $(VALKEY_NS) get pods --no-headers 2>/dev/null | grep -q . && break; \
		sleep 5; \
	done
	kubectl -n $(VALKEY_NS) wait --for=condition=ready pod --all --timeout=300s

## valkey-svc: show the Service the operator created — confirm VALKEY_ADDR matches
valkey-svc:
	kubectl -n $(VALKEY_NS) get svc

## kind-image: build the app image and side-load it into the kind cluster
kind-image:
	docker build -t $(IMAGE) .
	kind load docker-image $(IMAGE) --name $(KIND_CLUSTER)

## deploy-app: install/upgrade the app chart with the kind values, wait for rollout
deploy-app:
	helm upgrade --install caching-fire-go $(CHART) -n $(APP_NS) --create-namespace -f $(CHART)/values-kind.yaml
	kubectl -n $(APP_NS) rollout status deploy/caching-fire-go --timeout=180s

## k6-job: (re)run the k6 hit/fetch Job in-cluster against the app, then tail logs
k6-job:
	kubectl -n $(APP_NS) delete job k6-hit-fetch --ignore-not-found
	kubectl -n $(APP_NS) create configmap k6-script \
		--from-file=hit-fetch.js=deploy/k6/hit-fetch.js --dry-run=client -o yaml | kubectl apply -f -
	kubectl apply -f deploy/kind/k6-job.yaml
	kubectl -n $(APP_NS) wait --for=condition=complete job/k6-hit-fetch --timeout=180s || true
	kubectl -n $(APP_NS) logs job/k6-hit-fetch

## app-forward: port-forward the app Service to host port 8080 for manual curling
app-forward:
	kubectl -n $(APP_NS) port-forward svc/caching-fire-go 8080:80

## clean: remove build artifacts
clean:
	rm -rf bin/

.PHONY: help build run tidy fmt vet check up down logs ps docker-build \
        smoke load load-expire helm-minikube helm-eks clean \
        kind-all kind-up kind-down valkey-operator valkey-cluster valkey-svc \
        kind-image deploy-app k6-job app-forward
