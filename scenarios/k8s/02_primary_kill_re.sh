#!/usr/bin/env bash
# 02_primary_kill_re.sh — Scenario 2: Primary Process Kill (Redis Software on k8s)
#
# Kills the REC pod hosting the active master shard and measures failover
# quality, recovery time, and client impact through the REDB proxy endpoint.
#
# Required environment variables:
#   LOCUST_FILE       - Path to the Locustfile to run
#
# Optional environment variables:
#   WORKLOAD_PROFILE      - Profile YAML (default: workloads/profiles/cache_read_heavy_k8s_re.yaml)
#   K8S_NAMESPACE         - Redis Software namespace (default: redis-enterprise)
#   K8S_REC_NAME          - REC StatefulSet name (default: rec-poc-lab)
#   K8S_REDB_SERVICE      - REDB service to port-forward (default: redb-poc-lab)
#   K8S_LOCAL_REDIS_PORT  - Local port for REDB port-forward (default: REDB port)
#   BASELINE_DURATION     - Pre-disruption baseline in seconds (default: 600)
#   WARMUP_DURATION       - Warmup duration in seconds (default: 60)
#   POST_RECOVERY_DURATION - Post-recovery observation in seconds (default: 120)
#   K8S_RE_RECOVERY_WAIT   - Max seconds to wait for recovery after pod kill (default: 180)
#
# Usage:
#   LOCUST_FILE=workloads/locustfiles/cache_read_heavy.py \
#     ./scenarios/k8s/02_primary_kill_re.sh

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/lib/k8s_re_helpers.sh"

PLATFORM="k8s-re"
WORKLOAD_PROFILE="${WORKLOAD_PROFILE:-workloads/profiles/cache_read_heavy_k8s_re.yaml}"
POST_RECOVERY_DURATION="${POST_RECOVERY_DURATION:-120}"
K8S_RE_RECOVERY_WAIT="${K8S_RE_RECOVERY_WAIT:-180}"

main() {
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║     Scenario 2: Primary Process Kill (k8s Redis Software)  ║"
    echo "╚══════════════════════════════════════════════════════════════╝"

    setup_run_dir "02_primary_kill"
    init_events_log

    k8s_re_check_environment

    local master_pod master_node pre_master_node remote_port
    master_pod=$(k8s_re_get_master_pod)
    master_node=$(k8s_re_get_pod_node "${master_pod}")
    pre_master_node=$(k8s_re_get_master_node)
    remote_port="${K8S_REDB_PORT}"

    log_info "Master REC pod: ${master_pod} on node: ${master_node}"
    log_info "Pre-disruption master node UID: ${pre_master_node:-unknown}"

    start_port_forward "${K8S_REDB_SERVICE}" "${K8S_LOCAL_REDIS_PORT}" "${remote_port}" "redb"
    wait_for_k8s_redis "${K8S_LOCAL_REDIS_PORT}"

    k8s_check_dataset "${K8S_LOCAL_REDIS_PORT}"

    log_step 3 "Warm up the workload"
    k8s_mark_event "warmup_start"
    k8s_re_capture_redis_info "pre_warmup"
    start_locust "${WARMUP_DURATION}s"
    wait_for_locust
    k8s_mark_event "warmup_end"
    log_ok "Warmup complete — discarding warmup data"
    for f in "${RUN_DIR}"/locust_*.csv; do
        [[ -f "$f" ]] && mv "$f" "${f%.csv}_warmup.csv"
    done

    log_step 4 "Run steady-state baseline (${BASELINE_DURATION}s)"
    k8s_re_capture_redis_info "pre_baseline"
    k8s_re_capture_topology "pre_baseline"
    k8s_mark_event "baseline_start"
    start_locust "${BASELINE_DURATION}s"
    wait_for_locust
    k8s_mark_event "baseline_end"
    k8s_re_capture_redis_info "post_baseline"
    log_ok "Baseline captured"
    for f in "${RUN_DIR}"/locust_*.csv; do
        [[ -f "$f" ]] && [[ "$f" != *_warmup.csv ]] && [[ "$f" != *_baseline.csv ]] && mv "$f" "${f%.csv}_baseline.csv"
    done

    log_info "Starting continuous workload for disruption and recovery phases"
    start_locust
    sleep 10

    log_step 5 "Inject disruption: kubectl delete pod ${master_pod}"
    k8s_re_capture_redis_info "pre_kill"
    k8s_re_capture_topology "pre_kill"
    local kill_epoch
    kill_epoch=$(ts_epoch)
    k8s_mark_event "primary_kill_start" "pod=${master_pod}" "${master_pod}" "${master_node}"
    kubectl delete pod "${master_pod}" -n "${K8S_NAMESPACE}" --grace-period=0 --force 2>/dev/null || true
    k8s_mark_event "primary_kill_done" "pod=${master_pod}" "${master_pod}" "${master_node}"
    log_ok "Master REC pod deleted: ${master_pod}"

    log_step 6 "Mark event in dashboard timeline"
    log_info "Kill event recorded at epoch ${kill_epoch}"

    log_step 7 "Observe degradation and recovery"
    log_info "Monitoring Redis Software recovery (promotion or pod recreation)..."
    if k8s_re_wait_for_recovery "${K8S_RE_RECOVERY_WAIT}" "${master_pod}" "${pre_master_node}"; then
        local recovery_duration=$(( $(ts_epoch) - kill_epoch ))
        log_ok "Recovery detected after ${recovery_duration}s total"
        k8s_mark_event "failover_complete" "duration=${recovery_duration}s"
    else
        log_warn "Recovery not confirmed within ${K8S_RE_RECOVERY_WAIT}s — continuing observation"
    fi

    k8s_re_capture_topology "post_failover"

    log_step 8 "Confirm post-recovery stability (${POST_RECOVERY_DURATION}s)"
    k8s_mark_event "post_recovery_observation_start"
    sleep "${POST_RECOVERY_DURATION}"
    k8s_mark_event "post_recovery_observation_end"
    log_ok "Post-recovery observation complete"

    stop_locust
    k8s_re_capture_topology "final"

    export_evidence

    log_step 10 "Compare with OSS results"
    log_info "Run paired lab: make k8s-primary-kill-lab"
    log_info "Or compare this session: LAB_SESSION_ID=${LAB_SESSION_ID:-<session>} make k8s-compare-primary-kill"
    log_info "Results saved to: ${RUN_DIR}"

    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║  Scorecard Questions (k8s Redis Software)                  ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  1. What happened?                                         ║"
    echo "║     → Master REC pod deleted; review events.jsonl          ║"
    echo "║  2. What did the application feel?                         ║"
    echo "║     → Review Locust CSV for errors, latency spikes         ║"
    echo "║  3. How does this compare to OSS on k8s?                  ║"
    echo "║     → make k8s-primary-kill-lab (or k8s-compare-primary-kill) ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  Results: ${RUN_DIR}"
    echo "╚══════════════════════════════════════════════════════════════╝"
}

main "$@"
