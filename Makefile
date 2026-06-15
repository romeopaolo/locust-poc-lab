.PHONY: help setup lint clean export-summary test-smoke demo
.PHONY: re-up re-down re-status
.PHONY: k8s-scenario-baseline k8s-scenario-primary-kill k8s-scenario-primary-kill-re
.PHONY: k8s-primary-kill-lab k8s-compare-primary-kill k8s-list-comparisons
.PHONY: oss-sentinel-up oss-sentinel-down oss-sentinel-status
.PHONY: oss-cluster-up oss-cluster-down oss-cluster-status
.PHONY: vm-up vm-down vm-status
.PHONY: k3d-up k3d-down gke-up gke-down gke-status
.PHONY: k8s-re-up k8s-re-down k8s-re-status
.PHONY: k8s-oss-up k8s-oss-down k8s-oss-status
.PHONY: k8s-up k8s-down k8s-status
.PHONY: obs-up obs-down obs-status
.PHONY: validate cleanup-all
.PHONY: k8s-sentinel-bitnami-up k8s-sentinel-bitnami-down k8s-sentinel-bitnami-test
.PHONY: k8s-sentinel-opstree-up k8s-sentinel-opstree-down k8s-sentinel-opstree-test
.PHONY: k8s-cluster-bitnami-up k8s-cluster-bitnami-down k8s-cluster-bitnami-test
.PHONY: k8s-cluster-opstree-up k8s-cluster-opstree-down k8s-cluster-opstree-test
.PHONY: k8s-comparison k8s-comparison-cleanup

COMPOSE = docker compose

# --- k8s Configuration ---
RE_OPERATOR_VERSION ?= v7.8.2-6
RE_OPERATOR_BUNDLE_REMOTE ?= https://raw.githubusercontent.com/RedisLabs/redis-enterprise-k8s-docs/$(RE_OPERATOR_VERSION)/bundle.yaml
RE_OPERATOR_BUNDLE ?= infra/k8s/re-operator/operator-bundle.yaml
RE_NAMESPACE ?= redis-enterprise
OSS_NAMESPACE ?= redis-oss

help: ## Show available targets
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-25s\033[0m %s\n", $$1, $$2}'

setup: ## Bootstrap environment (prerequisites + venv + pinned deps)
	@bash scripts/bootstrap.sh

lint: ## Run linters
	@echo "TODO: configure linters"

export-summary: ## Export run summary (JSON + markdown) from a results directory. Usage: make export-summary RUN_DIR=results/<run_id>
	python3 observability/exporters/run_summary_exporter.py $(RUN_DIR)

test-smoke: ## Run smoke tests (non-Docker)
	.venv/bin/pytest tests/smoke/ -k "not docker" -v

clean: ## Remove caches and temporary files
	find . -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || true
	find . -type f -name '*.pyc' -delete 2>/dev/null || true
	rm -rf .venv

# ── Redis Enterprise Software (3-node cluster) ─────────────────────
re-up: ## Start Redis Enterprise 3-node cluster
	$(COMPOSE) -f infra/docker/re-cluster/docker-compose.yml -p re-cluster up -d

re-bootstrap: ## Bootstrap RE cluster (create cluster + join nodes + create database)
	bash infra/docker/re-cluster/bootstrap.sh

re-down: ## Stop Redis Enterprise cluster and remove containers
	$(COMPOSE) -f infra/docker/re-cluster/docker-compose.yml -p re-cluster down

re-status: ## Show Redis Enterprise cluster container status
	$(COMPOSE) -f infra/docker/re-cluster/docker-compose.yml -p re-cluster ps

# ── OSS Redis with Sentinel (1 primary + 2 replicas + 3 sentinels) ─
oss-sentinel-up: ## Start OSS Redis Sentinel stack
	$(COMPOSE) -f infra/docker/oss-sentinel/docker-compose.yml -p oss-sentinel up -d

oss-sentinel-down: ## Stop OSS Redis Sentinel stack and remove containers
	$(COMPOSE) -f infra/docker/oss-sentinel/docker-compose.yml -p oss-sentinel down

oss-sentinel-status: ## Show OSS Redis Sentinel container status
	$(COMPOSE) -f infra/docker/oss-sentinel/docker-compose.yml -p oss-sentinel ps

# ── OSS Redis Cluster (6 nodes: 3 primaries + 3 replicas) ──────────
oss-cluster-up: ## Start OSS Redis Cluster (6 nodes)
	$(COMPOSE) -f infra/docker/oss-cluster/docker-compose.yml -p oss-cluster up -d

oss-cluster-down: ## Stop OSS Redis Cluster and remove containers
	$(COMPOSE) -f infra/docker/oss-cluster/docker-compose.yml -p oss-cluster down

oss-cluster-status: ## Show OSS Redis Cluster container status
	$(COMPOSE) -f infra/docker/oss-cluster/docker-compose.yml -p oss-cluster ps

# ── Convenience: all VM stacks ──────────────────────────────────────
vm-up: re-up oss-sentinel-up oss-cluster-up ## Start all VM-path stacks
vm-down: re-down oss-sentinel-down oss-cluster-down ## Stop all VM-path stacks
vm-status: re-status oss-sentinel-status oss-cluster-status ## Status of all VM-path stacks



# ── k3d Cluster ────────────────────────────────────────────────────
k3d-up: ## Create k3d cluster for k8s comparison paths
	@bash infra/scripts/k3d-setup.sh create

k3d-down: ## Delete k3d cluster
	@bash infra/scripts/k3d-setup.sh delete

gke-up: ## Create a GKE practice cluster for k8s comparison paths
	@bash infra/scripts/gke-setup.sh create

gke-down: ## Delete the GKE practice cluster
	@bash infra/scripts/gke-setup.sh delete

gke-status: ## Show GKE practice cluster status
	@bash infra/scripts/gke-setup.sh status

# ── Redis Enterprise Operator on k8s (Architecture #2) ────────────
k8s-re-up: ## Deploy Redis Enterprise Operator + cluster + database on k8s
	kubectl apply -f infra/k8s/re-operator/namespace.yaml
	@echo "Installing Redis Enterprise Operator bundle $(RE_OPERATOR_VERSION)..."
	kubectl apply -f $(RE_OPERATOR_BUNDLE) -n $(RE_NAMESPACE)
	@echo "Waiting for operator to be ready..."
	kubectl rollout status deployment/redis-enterprise-operator -n $(RE_NAMESPACE) --timeout=180s || true
	@echo "Creating Redis Enterprise Cluster..."
	kubectl apply -f infra/k8s/re-operator/rec.yaml
	@echo "Waiting for REC pods (this may take several minutes)..."
	kubectl rollout status statefulset/rec-poc-lab -n $(RE_NAMESPACE) --timeout=600s || true
	@echo "Creating Redis Enterprise Database..."
	kubectl apply -f infra/k8s/re-operator/redb.yaml
	@echo "Redis Enterprise deployed. Run 'make k8s-re-status' to check."

k8s-re-down: ## Tear down Redis Enterprise from k8s
	kubectl delete -f infra/k8s/re-operator/redb.yaml --ignore-not-found
	kubectl delete -f infra/k8s/re-operator/rec.yaml --ignore-not-found
	kubectl delete -f $(RE_OPERATOR_BUNDLE) -n $(RE_NAMESPACE) --ignore-not-found || true
	kubectl delete -f infra/k8s/re-operator/namespace.yaml --ignore-not-found

k8s-re-status: ## Show Redis Enterprise k8s status
	@echo "=== Redis Enterprise Cluster ==="
	@kubectl get rec -n $(RE_NAMESPACE) 2>/dev/null || echo "No REC found"
	@echo ""
	@echo "=== Redis Enterprise Database ==="
	@kubectl get redb -n $(RE_NAMESPACE) 2>/dev/null || echo "No REDB found"
	@echo ""
	@echo "=== Pods ==="
	@kubectl get pods -n $(RE_NAMESPACE) 2>/dev/null || echo "No pods found"

# ── OSS Redis on k8s with Sentinel (Architecture #5) ──────────────
k8s-oss-up: ## Deploy OSS Redis with Sentinel on k8s
	kubectl apply -f infra/k8s/oss-k8s/namespace.yaml
	kubectl apply -f infra/k8s/oss-k8s/configmap.yaml
	kubectl apply -f infra/k8s/oss-k8s/redis-statefulset.yaml
	@echo "Waiting for Redis pods..."
	kubectl rollout status statefulset/redis -n $(OSS_NAMESPACE) --timeout=180s
	kubectl apply -f infra/k8s/oss-k8s/sentinel-deployment.yaml
	@echo "Waiting for Sentinel pods..."
	kubectl rollout status deployment/redis-sentinel -n $(OSS_NAMESPACE) --timeout=120s
	@echo "OSS Redis with Sentinel deployed. Run 'make k8s-oss-status' to check."

k8s-oss-down: ## Tear down OSS Redis from k8s
	kubectl delete -f infra/k8s/oss-k8s/sentinel-deployment.yaml --ignore-not-found
	kubectl delete -f infra/k8s/oss-k8s/redis-statefulset.yaml --ignore-not-found
	kubectl delete -f infra/k8s/oss-k8s/configmap.yaml --ignore-not-found
	kubectl delete -f infra/k8s/oss-k8s/namespace.yaml --ignore-not-found

k8s-oss-status: ## Show OSS Redis k8s status
	@echo "=== Redis Pods ==="
	@kubectl get pods -n $(OSS_NAMESPACE) -l app=redis 2>/dev/null || echo "No Redis pods found"
	@echo ""
	@echo "=== Sentinel Pods ==="
	@kubectl get pods -n $(OSS_NAMESPACE) -l app=redis-sentinel 2>/dev/null || echo "No Sentinel pods found"
	@echo ""
	@echo "=== Services ==="
	@kubectl get svc -n $(OSS_NAMESPACE) 2>/dev/null || echo "No services found"

# ── Convenience: all k8s stacks ───────────────────────────────────
k8s-up: k8s-re-up k8s-oss-up ## Start all k8s-path stacks
k8s-down: k8s-oss-down k8s-re-down ## Stop all k8s-path stacks
k8s-status: k8s-re-status k8s-oss-status ## Status of all k8s-path stacks

# ── Observability stack (Prometheus + Grafana) ────────────────────
obs-up: ## Start observability stack (Prometheus + Grafana + exporters)
	$(COMPOSE) -f observability/docker-compose.yml -p obs-stack up -d

obs-down: ## Stop observability stack and remove containers
	$(COMPOSE) -f observability/docker-compose.yml -p obs-stack down

obs-status: ## Show observability stack container status
	$(COMPOSE) -f observability/docker-compose.yml -p obs-stack ps

# ── k8s Scenario Targets ─────────────────────────────────────────────
k8s-scenario-baseline: ## Run k8s baseline scenario (requires k8s-oss-up). Usage: make k8s-scenario-baseline LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
	@bash scenarios/k8s/01_baseline.sh

k8s-scenario-primary-kill: ## Run k8s primary kill scenario (requires k8s-oss-up). Usage: make k8s-scenario-primary-kill LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
	@bash scenarios/k8s/02_primary_kill.sh

k8s-scenario-primary-kill-re: ## Run k8s Redis Software primary kill (requires k8s-re-up). Usage: make k8s-scenario-primary-kill-re LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
	@bash scenarios/k8s/02_primary_kill_re.sh

# Run OSS + Redis Software primary-kill scenarios, then save a timestamped comparison.
# Optional: LAB_SESSION_ID=my-run-01  SKIP_OSS=1  SKIP_RE=1  SKIP_COMPARE=1
k8s-primary-kill-lab: ## Run OSS + RE primary-kill scenarios and save comparison under results/comparisons/
	@bash scenarios/k8s/run_primary_kill_comparison.sh

# Compare primary-kill runs. Saves to results/comparisons/<id>/ (never overwrites prior comparisons).
# Optional: LAB_SESSION_ID=...  RE_RUN_DIR=results/...  OSS_RUN_DIR=results/...
k8s-compare-primary-kill: ## Compare Redis Software vs OSS primary-kill runs and archive the report
	@SKIP_OSS=1 SKIP_RE=1 bash scenarios/k8s/run_primary_kill_comparison.sh

k8s-list-comparisons: ## List archived primary-kill comparison reports
	@REPO_ROOT="$$(git rev-parse --show-toplevel 2>/dev/null || pwd)"; \
	COMPARISONS_DIR="$$REPO_ROOT/results/comparisons"; \
	if [[ ! -d "$$COMPARISONS_DIR" ]]; then \
		echo "No comparisons yet. Run: make k8s-primary-kill-lab"; \
		exit 0; \
	fi; \
	echo "Archived comparisons (newest first):"; \
	ls -1dt "$$COMPARISONS_DIR"/primary_kill_* 2>/dev/null | while read -r dir; do \
		manifest="$$dir/comparison_manifest.json"; \
		if [[ -f "$$manifest" ]]; then \
			python3 -c "import json,sys; m=json.load(open(sys.argv[1])); print(f\"  {m.get('comparison_id','?')}: RE={m['baseline']['run_id']} vs OSS={m['candidate']['run_id']}\")" "$$manifest"; \
		else \
			echo "  $$(basename "$$dir")"; \
		fi; \
	done; \
	if [[ -L "$$COMPARISONS_DIR/latest" ]]; then \
		echo ""; \
		echo "Latest -> $$(readlink "$$COMPARISONS_DIR/latest")"; \
	fi

# ── K8s OSS Comparison Variants ──────────────────────────────────────
k8s-sentinel-bitnami-up: ## Deploy Redis Sentinel (Bitnami) on k8s
	@bash infra/k8s/oss-sentinel-bitnami/deploy.sh

k8s-sentinel-bitnami-down: ## Tear down Redis Sentinel (Bitnami)
	@bash infra/k8s/oss-sentinel-bitnami/teardown.sh

k8s-sentinel-bitnami-test: ## Run failover test for Sentinel (Bitnami)
	@bash infra/k8s/oss-sentinel-bitnami/test-failover.sh

k8s-sentinel-opstree-up: ## Deploy Redis Sentinel (Opstree) on k8s
	@bash infra/k8s/oss-sentinel-opstree/deploy.sh

k8s-sentinel-opstree-down: ## Tear down Redis Sentinel (Opstree)
	@bash infra/k8s/oss-sentinel-opstree/teardown.sh

k8s-sentinel-opstree-test: ## Run failover test for Sentinel (Opstree)
	@bash infra/k8s/oss-sentinel-opstree/test-failover.sh

k8s-cluster-bitnami-up: ## Deploy Redis Cluster (Bitnami) on k8s
	@bash infra/k8s/oss-cluster-bitnami/deploy.sh

k8s-cluster-bitnami-down: ## Tear down Redis Cluster (Bitnami)
	@bash infra/k8s/oss-cluster-bitnami/teardown.sh

k8s-cluster-bitnami-test: ## Run failover test for Cluster (Bitnami)
	@bash infra/k8s/oss-cluster-bitnami/test-failover.sh

k8s-cluster-opstree-up: ## Deploy Redis Cluster (Opstree) on k8s
	@bash infra/k8s/oss-cluster-opstree/deploy.sh

k8s-cluster-opstree-down: ## Tear down Redis Cluster (Opstree)
	@bash infra/k8s/oss-cluster-opstree/teardown.sh

k8s-cluster-opstree-test: ## Run failover test for Cluster (Opstree)
	@bash infra/k8s/oss-cluster-opstree/test-failover.sh

k8s-comparison: ## Run full k8s OSS comparison (deploy + test all variants)
	@bash infra/k8s/run-k8s-comparison.sh

k8s-comparison-cleanup: ## Tear down all k8s OSS comparison variants
	@bash infra/k8s/cleanup-all.sh

# ── Validation & Cleanup ─────────────────────────────────────────────
validate: ## Validate all project artifacts (Compose, Python, Bash, YAML, Makefile)
	@bash infra/scripts/validate_all.sh

cleanup-all: ## Tear down all Docker stacks, k8s resources, and clean results
	@bash infra/scripts/cleanup_all.sh

# ── Full Demo ────────────────────────────────────────────────────────
demo: ## Run full end-to-end demo (baseline + primary kill on RE & OSS, compare, RTO/RPO)
	@bash scripts/run_full_demo.sh