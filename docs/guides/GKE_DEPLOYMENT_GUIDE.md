# GKE Deployment Guide — Quick Deploy + Step-by-Step Lab

**Purpose:** Run the Kubernetes comparison path on Google Kubernetes Engine (GKE), deploy both Redis Software and OSS Redis on k8s, execute matching primary-kill scenarios, and compare failover evidence.
**Output:** A working GKE cluster, deployed Redis stacks, OSS + Redis Software failover evidence packs, a side-by-side comparison report, and a clean teardown.
**Time budget:** 90–120 minutes for a first run (both platforms + comparison).
**Cost:** Roughly **$0.90-$1.50/hour** for the default cluster (`3 x e2-standard-8`, `100 GB pd-balanced` per node). Billing continues until you run `make gke-down`.
**Source:** [POC Lab Execution Blueprint](../POC_LAB_EXECUTION_BLUEPRINT.md), Motion A (k8s path), [Kubernetes Comparison Lab](K8S_COMPARISON_LAB.md).

> ⚠️ **Billing warning:** `make k8s-down` removes Redis resources, but the GKE cluster still bills until `make gke-down` completes.

---

## Architecture Overview

```text
┌──────────────────────────────────────────────────────────────┐
│ GKE cluster: locust-poc-lab (default: 3 x e2-standard-8)    │
│                                                              │
│  ┌─────────────────────┐  ┌───────────────────────────────┐  │
│  │ ns: redis-enterprise│  │ ns: redis-oss                │  │
│  │ RE Operator         │  │ redis-0, redis-1, redis-2    │  │
│  │ REC (3 pods)        │  │ redis-sentinel (3 pods)      │  │
│  │ REDB                │  │ redis-sentinel (3 pods)      │  │
│  │ primary-kill lab    │  │ primary-kill lab             │  │
│  └─────────────────────┘  └───────────────────────────────┘  │
│                                                              │
│ Locust runs from the host and reaches Redis via port-forward.│
└──────────────────────────────────────────────────────────────┘
```

---

## Section A — Quick Deploy

Before your first run:
- Copy `infra/gke/environment.example` to `infra/gke/environment` and adjust zone/size settings.
- Export the shared Locust workload once per shell:

```bash
export LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
```

```bash
# Prereqs
gcloud auth list && gcloud config get project

# Create cluster (~5 min)
make gke-up

# Deploy both stacks + run paired primary-kill lab (OSS + Redis Software + comparison)
make k8s-up && make k8s-status
export LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
make k8s-primary-kill-lab

# Teardown ⚠️
make k8s-down && make gke-down
```

> **If the Redis Enterprise operator install fails with RBAC/forbidden on GKE:** jump to Phase 2.1 for the exact `kubectl create clusterrolebinding ...` fix.

---

## Section B — Step-by-Step Learning Lab

## Phase 0 — Prerequisites (10 minutes)

### 0.1 Verify required CLIs and repo access

```bash
gcloud version
kubectl version --client
command -v gke-gcloud-auth-plugin
python3 --version
git status -sb
```

**Expected output:** Version information prints for `gcloud`, `kubectl`, and `python3`; `command -v gke-gcloud-auth-plugin` prints a path; `git status -sb` confirms you are in this repo.

> **Troubleshooting:** If `gcloud` or `kubectl` is missing, install it before continuing; `make gke-up` exits early when prerequisites are missing.
>
> **`gke-gcloud-auth-plugin`:** GKE uses this binary for `kubectl` authentication. If `command -v` prints nothing, install it with `gcloud components install gke-gcloud-auth-plugin`, then reopen your shell. Without it, the cluster may be created but `kubectl` fails with `executable gke-gcloud-auth-plugin not found`.

### 0.2 Verify Google Cloud auth and active project

```bash
gcloud auth list
gcloud config get project
```

**Expected output:** One account is marked `ACTIVE`, and `gcloud config get project` prints a non-empty project ID.

> **Troubleshooting:** If no account is active, run `gcloud auth login`. If the project is `(unset)`, run `gcloud config set project <PROJECT_ID>`.

### 0.3 Seed the GKE configuration file

```bash
cp infra/gke/environment.example infra/gke/environment
grep -E '^(GKE_|# Rough cost)' infra/gke/environment
```

**Expected output:** You see `GKE_CLUSTER_NAME`, location, node count, machine type, disk settings, and the rough hourly cost note.

> **Troubleshooting:** If `infra/gke/environment` already exists, keep it and review it instead of overwriting local settings.

### 0.4 Review cost-sensitive settings

```bash
grep -E '^GKE_(ZONE|REGION|NODE_COUNT|MACHINE_TYPE|DISK_SIZE_GB|DISK_TYPE)' infra/gke/environment
```

**Expected output:** A small block showing the cluster location and sizing you are about to pay for.

Set **either** `GKE_ZONE` **or** `GKE_REGION`, not both. With `GKE_REGION`, `GKE_NODE_COUNT` is **per zone** (default `3` → ~9 nodes).

### 0.5 Verify GCP quota

Default zonal setup (`GKE_ZONE`, 3 × `e2-standard-8`): **≥ 24 vCPUs**, **≥ 300 GB SSD**, **≥ 4 IPs** free in the region. Sized for REC + OSS Redis (3 × 2 vCPU / 4 Gi each, anti-affinity). With `GKE_REGION`, multiply by ~3.

---

## Phase 1 — Create GKE Cluster (10 minutes)

### 1.1 Create the GKE practice cluster

```bash
make gke-up
```

**Expected output (final lines):**

```text
[gke-setup] Creating GKE cluster 'locust-poc-lab' ...
[gke-setup] Waiting for nodes to be ready...
[gke-setup] Cluster is ready.
[gke-setup]   Nodes:      3
[gke-setup]   Context:    gke_<project>_<zone>_locust-poc-lab
[gke-setup]   Namespaces: redis-enterprise, redis-oss
```

> **Troubleshooting:** If the script says the cluster already exists, either run `make gke-down` first or change `GKE_CLUSTER_NAME` in `infra/gke/environment`.

### 1.2 Verify cluster status from GKE

```bash
make gke-status
```

**Expected output:** A table showing the cluster name, `RUNNING` status, versions, and location.

> **Troubleshooting:** If the cluster is reported missing, confirm the same `infra/gke/environment` file is being used for both `gke-up` and `gke-status`.

### 1.3 Verify nodes and namespaces from kubectl

```bash
kubectl get nodes -o wide
kubectl get ns redis-enterprise redis-oss
```

**Expected output:** Three nodes in `Ready` state and two namespaces in `Active` state.

> **Troubleshooting:** If nodes are not `Ready` yet, wait 1–2 minutes and rerun the command; `kubectl wait` may complete before every status line has refreshed.

---

## Phase 2 — Deploy Redis (20 minutes)

### 2.1 Deploy Redis Enterprise Operator + cluster + database

```bash
make k8s-re-up
```

**Expected output (final lines):**

```text
Installing Redis Enterprise Operator bundle v7.8.2-6...
Waiting for operator to be ready...
Creating Redis Enterprise Cluster...
Waiting for REC pods (this may take several minutes)...
Creating Redis Enterprise Database...
Redis Enterprise deployed. Run 'make k8s-re-status' to check.
```

> **Troubleshooting:** If you get RBAC or `forbidden` errors on GKE, run `kubectl create clusterrolebinding gke-cluster-admin-binding --clusterrole=cluster-admin --user="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' | head -n 1)"` once, then retry.

### 2.2 Verify Redis Enterprise status

```bash
make k8s-re-status
```

**Expected output:** A `rec-poc-lab` cluster in `Running` state, an active `redb-poc-lab`, and three REC pods in `Running` status.

> **Troubleshooting:** REC pods can take several minutes to settle. If pods stay `Pending`, inspect node capacity before retrying.

### 2.3 Deploy OSS Redis with Sentinel

```bash
make k8s-oss-up
```

**Expected output (final lines):**

```text
Waiting for Redis pods...
statefulset.apps/redis condition met
Waiting for Sentinel pods...
deployment.apps/redis-sentinel condition met
OSS Redis with Sentinel deployed. Run 'make k8s-oss-status' to check.
```

> **Troubleshooting:** If Sentinel pods enter `CrashLoopBackOff`, wait for the Redis StatefulSet to stabilize, then rerun `make k8s-oss-status`.

### 2.4 Verify OSS Redis status

```bash
make k8s-oss-status
```

**Expected output:** Three `redis-*` pods, three `redis-sentinel-*` pods, and the `redis` / `redis-sentinel` services.

> **Troubleshooting:** If you see "No Redis pods found" or "No services found", rerun `make k8s-oss-up` and confirm the `redis-oss` namespace is still `Active`.

### 2.5 Check both stacks together

```bash
make k8s-status
```

**Expected output:** The Redis Enterprise and OSS status sections print back-to-back with running pods in both namespaces.

> **Troubleshooting:** If one half is healthy and the other is not, fix the failing namespace first instead of tearing the whole cluster down.

---

## Phase 3 — Run Scenarios (45 minutes)

Each primary-kill scenario runs the same phases: warmup → 10-minute baseline → continuous workload → kill primary → observe recovery → export evidence. Open **http://localhost:8089** during each run to watch Locust live.

### 3.1 Run the OSS primary-kill scenario

```bash
export LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
WORKLOAD_PROFILE=workloads/profiles/cache_read_heavy.yaml \
  make k8s-scenario-primary-kill
```

**Expected output:** The script records a baseline, deletes `redis-0`, logs the kill event epoch, waits for Sentinel failover, then saves results under `results/02_primary_kill_k8s-oss_<timestamp>/`.

> **Troubleshooting:** If failover times out, run `kubectl get pods -n redis-oss -o wide` and `kubectl get svc -n redis-oss` to confirm the StatefulSet and Sentinel pods recovered.

### 3.2 Verify OSS failover evidence

```bash
tail -n 8 "$(ls -1dt results/02_primary_kill_k8s-oss_* | head -n 1)/events.jsonl"
```

**Expected output:** Event lines include `primary_kill_start`, `primary_kill_done`, `failover_detected` or `failover_complete`, and post-recovery observation events.

### 3.3 Run the Redis Software primary-kill scenario

```bash
export LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
WORKLOAD_PROFILE=workloads/profiles/cache_read_heavy_k8s_re.yaml \
  make k8s-scenario-primary-kill-re
```

**Expected output:** The script port-forwards the `redb-poc-lab` service, runs the same workload shape as OSS, deletes the REC pod hosting the active master shard, waits for recovery (cross-node promotion or pod recreation), then saves results under `results/02_primary_kill_k8s-re_<timestamp>/`. Post-recovery observation defaults to **120 seconds** (override with `POST_RECOVERY_DURATION=300` if you want a longer tail).

> **Troubleshooting:** Confirm Redis Software is healthy with `make k8s-re-status` before running. The REDB must be `active` and the `redb-poc-lab` service must exist in `redis-enterprise`. The scenario auto-loads the REDB password and REC API credentials from Kubernetes secrets (`redb-redb-poc-lab`, `rec-poc-lab`); if PING fails, verify those secrets exist with `kubectl get secrets -n redis-enterprise`. On GKE, recovery often means Kubernetes recreates the deleted REC pod on the **same logical node** — the script detects that path instead of waiting for the master `node_uid` to change permanently.

### 3.4 Verify Redis Software failover evidence

```bash
tail -n 8 "$(ls -1dt results/02_primary_kill_k8s-re_* | head -n 1)/events.jsonl"
```

**Expected output:** Event lines include `primary_kill_start`, `failover_detected`, `failover_complete`, and post-recovery observation events.

### 3.5 What to watch during each kill

| Metric | OSS Sentinel on GKE (expected) | Redis Software on GKE (expected) |
|---|---|---|
| Throughput drop | Dip during pod recreation + Sentinel election | Brief dip; proxy endpoint usually recovers faster |
| Error burst | Higher — port-forward + replica write errors common | Lower — REDB proxy handles shard failover |
| p99 latency spike | Spike during failover, slower return | Shorter spike, faster return |
| Failover detection | Sentinel quorum (~10–30s typical) | REST API shard role change (often seconds) |
| Operator action | None (Sentinel automatic) | None (operator automatic) |

Record the **kill event epoch** printed by each script — use it to set Grafana or Locust time ranges for screenshots.

### 3.6 Optional — OSS-only baseline

If you want a standalone steady-state baseline without disruption:

```bash
WORKLOAD_PROFILE=workloads/profiles/cache_read_heavy.yaml \
  make k8s-scenario-baseline
```

Results land in `results/01_baseline_k8s-oss_<timestamp>/`.

---

## Phase 4 — Compare & Export (15 minutes)

### 4.1 Compare Redis Software vs OSS primary-kill results

**Recommended — one command for both scenarios + archived comparison:**

```bash
export LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py
make k8s-primary-kill-lab
```

This runs OSS and Redis Software primary-kill scenarios under a shared `LAB_SESSION_ID`, tags each run with `lab_session.json`, and saves the comparison under `results/comparisons/<session_id>/`.

**Compare only** (after scenarios already ran):

```bash
# Latest RE + OSS runs (fallback when no session tag exists)
make k8s-compare-primary-kill

# Re-compare or compare a specific paired session
LAB_SESSION_ID=primary_kill_20260615_171756 make k8s-compare-primary-kill

# Compare explicit run directories
RE_RUN_DIR=results/02_primary_kill_k8s-re_<timestamp> \
OSS_RUN_DIR=results/02_primary_kill_k8s-oss_<timestamp> \
LAB_SESSION_ID=my_comparison_v2 \
  make k8s-compare-primary-kill
```

**List archived comparisons:**

```bash
make k8s-list-comparisons
```

**Expected output:** Each comparison directory contains `comparison_report.md`, `comparison_report.json`, and `comparison_manifest.json` linking the paired runs. `results/comparisons/latest` points to the most recent comparison; `comparison_report.md` at the repo root is a copy for quick access.

To compare specific runs manually:

```bash
python3 -m tooling.compare_runs \
  results/02_primary_kill_k8s-re_<timestamp>/run_summary.json \
  results/02_primary_kill_k8s-oss_<timestamp>/run_summary.json \
  --format both \
  --output-dir results/comparisons/my_manual_comparison \
  --comparison-id my_manual_comparison
```

### 4.2 Review individual run summaries

```bash
sed -n '1,80p' "$(ls -1dt results/02_primary_kill_k8s-re_* | head -n 1)/run_summary.md"
sed -n '1,80p' "$(ls -1dt results/02_primary_kill_k8s-oss_* | head -n 1)/run_summary.md"
```

**Expected output:** Each report shows latency, throughput, errors, timeline markers, and evidence file links for its platform.

### 4.3 Re-export a run summary (if needed)

```bash
make export-summary RUN_DIR="$(ls -1dt results/02_primary_kill_k8s-oss_* | head -n 1)"
make export-summary RUN_DIR="$(ls -1dt results/02_primary_kill_k8s-re_* | head -n 1)"
```

### 4.4 Answer the scorecard questions

Open both `run_summary.md` files and fill in [POC Scorecard Template](../templates/POC_SCORECARD_TEMPLATE.md):

1. **What happened?** — Describe how each platform responded to the primary kill.
2. **What did the application feel?** — Compare error counts, latency spikes, and recovery duration.
3. **Which platform recovered faster/simpler?** — Use `make k8s-compare-primary-kill` output as evidence.

### 4.5 Metrics to compare

| Metric | Where to find it | What it tells you |
|---|---|---|
| Failover duration | `events.jsonl` → `failover_complete` detail | Infrastructure recovery time |
| Time to first error | `events.jsonl` around `primary_kill_start` | How quickly the client noticed disruption |
| Peak p99 latency | `run_summary.json` → `latency_percentiles_ms.p99` | Worst-case user experience during failover |
| Total errors | `run_summary.json` → `errors.total_failures` | Overall client impact |
| Error rate | `run_summary.json` → `errors.error_rate` | Normalized client impact across run length |
| Operator effort | Your notes | Manual steps required on GKE |

---

## Phase 5 — Cleanup (5 minutes)

### 5.1 Remove the Redis resources from the cluster

```bash
make k8s-down
```

**Expected output:** `kubectl delete` lines remove the OSS and Redis Enterprise resources and namespaces.

> **Troubleshooting:** If deletions hang, rerun `make k8s-down` once; Kubernetes resource deletion is usually idempotent here.

### 5.2 Delete the GKE cluster ⚠️ critical

```bash
make gke-down
```

**Expected output:** `gke-setup` logs that the cluster is being deleted, followed by `Cluster deleted.`

> **Troubleshooting:** If the command says the cluster does not exist, verify that your current `infra/gke/environment` location matches the one used during creation.

### 5.3 Verify the cluster is gone

```bash
make gke-status
```

**Expected output:** `Cluster 'locust-poc-lab' does not exist ...` (or the custom name from your environment file).

> **Troubleshooting:** GKE deletion can take a few minutes to propagate. If you still see the cluster immediately after deletion, wait briefly and rerun the status check.

---

## Quick Reference: Makefile Targets

| Target | Description |
|---|---|
| `make gke-up` / `gke-down` / `gke-status` | Create, delete, or inspect the GKE practice cluster |
| `make k8s-re-up` / `k8s-re-down` / `k8s-re-status` | Redis Enterprise Operator on k8s |
| `make k8s-oss-up` / `k8s-oss-down` / `k8s-oss-status` | OSS Redis with Sentinel on k8s |
| `make k8s-up` / `k8s-down` / `k8s-status` | Both k8s stacks together |
| `make k8s-scenario-baseline` | Run the k8s OSS baseline scenario (optional) |
| `make k8s-primary-kill-lab` | Run OSS + RE primary-kill scenarios and archive comparison |
| `make k8s-scenario-primary-kill` | Run the k8s OSS primary-kill scenario only |
| `make k8s-scenario-primary-kill-re` | Run the k8s Redis Software primary-kill scenario only |
| `make k8s-compare-primary-kill` | Compare and archive Redis Software vs OSS primary-kill summaries |
| `make k8s-list-comparisons` | List archived comparison reports |
| `make export-summary RUN_DIR=...` | Re-export a run summary |

## Quick Reference: Results Artifacts

| Artifact | Why it matters |
|---|---|
| `environment.json` | Captures namespace, workload, pod, node, and Redis version |
| `events.jsonl` | Timeline of warmup, baseline, kill, failover, and recovery markers |
| `locust_stats.csv` / `locust_stats_history.csv` | Throughput and latency over time |
| `locust_failures.csv` | Error breakdown during disruption |
| `topology_*.txt` | Pod, service, and Sentinel snapshots before/after failure |
| `run_summary.json` / `run_summary.md` | Final machine-readable + human-readable evidence pack |

## Quick Reference: GKE Configuration Knobs

| Variable | Default | Purpose |
|---|---|---|
| `GKE_CLUSTER_NAME` | `locust-poc-lab` | Cluster name used by `make gke-*` |
| `GKE_ZONE` | `us-central1-a` | Zonal deployment target |
| `GKE_REGION` | unset | Regional deployment target (use instead of zone) |
| `GKE_NODE_COUNT` | `3` | Worker node count |
| `GKE_MACHINE_TYPE` | `e2-standard-8` | Per-node CPU/RAM profile |
| `GKE_DISK_SIZE_GB` | `100` | Per-node persistent disk size |
| `GKE_DISK_TYPE` | `pd-balanced` | Per-node disk type |
