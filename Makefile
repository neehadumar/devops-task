# Convenience targets. Every target is a thin wrapper around the commands
# documented in README.md - nothing here is required, it just saves typing.

SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

IMAGE   ?= devops-task
VERSION ?= 0.1.0
CLUSTER ?= devops-task

.PHONY: help
help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"} /^[a-zA-Z0-9_-]+:.*##/ {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---------------------------------------------------------------- local dev --
.PHONY: env
env: ## Create .env (random Grafana password), a placeholder Slack secret, and the k8s secrets.env
	@if [ ! -f .env ]; then \
	  cp .env.example .env; \
	  pw="$$(openssl rand -base64 18 | tr -d '/+=')"; \
	  sed -i.bak "s|^GRAFANA_ADMIN_PASSWORD=.*|GRAFANA_ADMIN_PASSWORD=$$pw|" .env && rm -f .env.bak; \
	  echo "Created .env - Grafana login: admin / $$pw"; \
	else echo ".env already exists (Grafana password is in it)"; fi
	@mkdir -p secrets
	@[ -f secrets/slack_webhook_url ] || { echo "https://hooks.slack.com/services/REPLACE/ME/PLEASE" > secrets/slack_webhook_url; \
	  echo "Created secrets/slack_webhook_url placeholder - put a real webhook in it to receive alerts"; }
	@[ -f k8s/overlays/local/secrets.env ] || cp k8s/overlays/local/secrets.env.example k8s/overlays/local/secrets.env

.PHONY: up
up: env ## Start app + full observability stack + demo traffic
	docker compose --profile monitoring --profile demo up -d --build
	@echo "App:     http://localhost:8080"
	@echo "Grafana: http://localhost:3000  (credentials in .env)"

.PHONY: up-app
up-app: env ## Start only the app
	docker compose up -d --build app

.PHONY: down
down: ## Stop everything (keeps volumes)
	docker compose --profile monitoring --profile demo down

.PHONY: clean
clean: ## Stop everything and delete volumes
	docker compose --profile monitoring --profile demo down -v

.PHONY: logs
logs: ## Tail app logs
	docker compose logs -f app

.PHONY: spike
spike: ## Generate an error spike (needs ENABLE_FAULT_ENDPOINT=true)
	@for i in $$(seq 1 300); do curl -s -o /dev/null http://localhost:8080/error; done; echo "sent 300 requests to /error"

# --------------------------------------------------------------- quality ----
.PHONY: test
test: ## Run unit tests with race detector and coverage
	go test -race -cover ./...

.PHONY: lint
lint: ## gofmt, go vet, hadolint, shellcheck
	@test -z "$$(gofmt -l .)" || { gofmt -l .; exit 1; }
	go vet ./...
	hadolint Dockerfile
	shellcheck scripts/*.sh terraform/app/files/deploy-app.sh

.PHONY: build
build: ## Build the image locally (VERSION=x.y.z)
	docker build --build-arg VERSION=$(VERSION) --build-arg COMMIT=$$(git rev-parse --short HEAD 2>/dev/null || echo local) \
	  -t $(IMAGE):$(VERSION) .
	@docker image ls $(IMAGE):$(VERSION) --format 'Image size: {{.Size}}'

.PHONY: scan
scan: build ## Trivy scan of the local image (fails on CRITICAL)
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:0.65.0 \
	  image --severity CRITICAL --exit-code 1 $(IMAGE):$(VERSION)

.PHONY: health
health: ## Run the health script once (text output)
	./scripts/system_health.sh

# ------------------------------------------------------------- kubernetes ---
.PHONY: k8s-up
k8s-up: env ## Create the k3d cluster, build+import 0.1.0 and 0.2.0, deploy 0.1.0
	k3d cluster list $(CLUSTER) >/dev/null 2>&1 || k3d cluster create --config k8s/k3d-cluster.yaml
	$(MAKE) build VERSION=0.1.0
	$(MAKE) build VERSION=0.2.0
	k3d image import $(IMAGE):0.1.0 $(IMAGE):0.2.0 -c $(CLUSTER)
	kubectl apply -k k8s/overlays/local
	kubectl -n devops-task annotate deployment/devops-task kubernetes.io/change-cause="initial deploy 0.1.0" --overwrite
	kubectl -n devops-task rollout status deployment/devops-task --timeout=120s
	@echo "Try: curl http://devops-task.localtest.me:8081/"

.PHONY: k8s-demo
k8s-demo: ## Zero-downtime rolling update 0.1.0 -> 0.2.0, then kubectl rollout undo
	./scripts/k8s-rollout-demo.sh

.PHONY: k8s-down
k8s-down: ## Delete the k3d cluster
	k3d cluster delete $(CLUSTER)
