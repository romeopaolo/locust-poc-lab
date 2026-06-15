#!/usr/bin/env bash
# k8s_re_helpers.sh — Shared helpers for Redis Software (RE) k8s scenario scripts
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
source "${REPO_ROOT}/scenarios/scripts/lib/common.sh"

# ── Redis Software on k8s defaults ───────────────────────────────────────────
K8S_NAMESPACE="${K8S_NAMESPACE:-redis-enterprise}"
K8S_REC_NAME="${K8S_REC_NAME:-rec-poc-lab}"
K8S_REDB_NAME="${K8S_REDB_NAME:-redb-poc-lab}"
K8S_REDB_SERVICE="${K8S_REDB_SERVICE:-redb-poc-lab}"
K8S_REC_LABEL="${K8S_REC_LABEL:-redis.io/cluster=rec-poc-lab,redis.io/role=node}"
K8S_REDB_PORT="${K8S_REDB_PORT:-16351}"
K8S_LOCAL_REDIS_PORT="${K8S_LOCAL_REDIS_PORT:-16351}"
K8S_API_PORT="${K8S_API_PORT:-9443}"

PLATFORM="${PLATFORM:-k8s-re}"
LOCUST_HOST="${LOCUST_HOST:-redis://localhost:${K8S_LOCAL_REDIS_PORT}}"
export REDIS_PORT="${K8S_LOCAL_REDIS_PORT}"

RE_API_PORT="${RE_API_PORT:-9443}"
# Docker defaults from common.sh are overridden by k8s_re_load_secrets for GKE runs.
K8S_REC_SECRET="${K8S_REC_SECRET:-${K8S_REC_NAME}}"

_PF_PIDS=()
_PF_WATCHDOG_PID=""
_PF_WATCH_TARGET=""

_k8s_re_secret_field() {
    local secret="$1" field="$2"
    kubectl get secret "${secret}" -n "${K8S_NAMESPACE}" \
        -o "jsonpath={.data.${field}}" 2>/dev/null | base64 -d 2>/dev/null || true
}

k8s_re_load_secrets() {
    if [[ -z "${REDIS_PASSWORD:-}" ]]; then
        local db_secret
        db_secret=$(kubectl get redb "${K8S_REDB_NAME}" -n "${K8S_NAMESPACE}" \
            -o jsonpath='{.spec.databaseSecretName}' 2>/dev/null || true)
        if [[ -n "${db_secret}" ]]; then
            REDIS_PASSWORD="$(_k8s_re_secret_field "${db_secret}" password)"
            export REDIS_PASSWORD
            [[ -n "${REDIS_PASSWORD}" ]] && log_ok "Loaded REDB credentials from secret ${db_secret}"
        fi
    fi

    if kubectl get secret "${K8S_REC_SECRET}" -n "${K8S_NAMESPACE}" &>/dev/null; then
        local api_user api_pass
        api_user="$(_k8s_re_secret_field "${K8S_REC_SECRET}" username)"
        api_pass="$(_k8s_re_secret_field "${K8S_REC_SECRET}" password)"
        if [[ -n "${api_user}" && -n "${api_pass}" ]]; then
            RE_API_USER="${api_user}"
            RE_API_PASS="${api_pass}"
            export RE_API_USER RE_API_PASS
            log_ok "Loaded REC API credentials from secret ${K8S_REC_SECRET}"
        fi
    fi
}

_k8s_re_redis_cli() {
    local port="$1"
    shift
    if [[ -n "${REDIS_PASSWORD:-}" ]]; then
        REDISCLI_AUTH="${REDIS_PASSWORD}" redis-cli -p "${port}" "$@"
    else
        redis-cli -p "${port}" "$@"
    fi
}

_launch_port_forward() {
    local service="$1" local_port="$2" remote_port="$3"
    kubectl port-forward "svc/${service}" "${local_port}:${remote_port}" \
        -n "${K8S_NAMESPACE}" > /dev/null 2>&1 &
    echo $!
}

_kill_port_forward() {
    local service="$1" local_port="$2" remote_port="$3"
    pkill -f "kubectl port-forward svc/${service} ${local_port}:${remote_port} -n ${K8S_NAMESPACE}" 2>/dev/null || true
    for pid in "${_PF_PIDS[@]:-}"; do
        if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
            kill "${pid}" 2>/dev/null || true
            wait "${pid}" 2>/dev/null || true
        fi
    done
    _PF_PIDS=()
}

_ensure_port_forward_watchdog() {
    local service="$1" local_port="$2" remote_port="$3"
    _PF_WATCH_TARGET="${service}:${local_port}:${remote_port}"
    if [[ -n "${_PF_WATCHDOG_PID:-}" ]] && kill -0 "${_PF_WATCHDOG_PID}" 2>/dev/null; then
        return 0
    fi
    (
        local target="${service}:${local_port}:${remote_port}"
        while [[ "${_PF_WATCH_TARGET}" == "${target}" ]]; do
            sleep 5
            if _k8s_re_redis_cli "${local_port}" PING 2>/dev/null | grep -q PONG; then
                continue
            fi
            log_warn "Port-forward unhealthy on localhost:${local_port} — restarting"
            pkill -f "kubectl port-forward svc/${service} ${local_port}:${remote_port} -n ${K8S_NAMESPACE}" 2>/dev/null || true
            kubectl port-forward "svc/${service}" "${local_port}:${remote_port}" \
                -n "${K8S_NAMESPACE}" > /dev/null 2>&1 &
            sleep 2
        done
    ) &
    _PF_WATCHDOG_PID=$!
}

start_port_forward() {
    local service="$1" local_port="$2" remote_port="$3"
    log_info "Starting port-forward: ${service} ${local_port}:${remote_port} in ${K8S_NAMESPACE}"
    local pf_pid
    pf_pid=$(_launch_port_forward "${service}" "${local_port}" "${remote_port}")
    _PF_PIDS+=("${pf_pid}")
    sleep 2
    if ! kill -0 "${pf_pid}" 2>/dev/null; then
        log_error "Port-forward failed for ${service}"
        return 1
    fi
    log_ok "Port-forward active: localhost:${local_port} → ${service}:${remote_port} (PID: ${pf_pid})"
    _ensure_port_forward_watchdog "${service}" "${local_port}" "${remote_port}"
}

stop_port_forwards() {
    local watch_target="${_PF_WATCH_TARGET}"
    _PF_WATCH_TARGET=""
    if [[ -n "${_PF_WATCHDOG_PID:-}" ]] && kill -0 "${_PF_WATCHDOG_PID}" 2>/dev/null; then
        kill "${_PF_WATCHDOG_PID}" 2>/dev/null || true
        wait "${_PF_WATCHDOG_PID}" 2>/dev/null || true
        _PF_WATCHDOG_PID=""
    fi
    if [[ -n "${watch_target}" ]]; then
        IFS=: read -r svc local_port remote_port <<< "${watch_target}"
        _kill_port_forward "${svc}" "${local_port}" "${remote_port}"
    else
        for pid in "${_PF_PIDS[@]:-}"; do
            if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
                kill "${pid}" 2>/dev/null || true
                wait "${pid}" 2>/dev/null || true
            fi
        done
        _PF_PIDS=()
    fi
    log_info "All port-forwards stopped"
}

k8s_re_resolve_redb_port() {
    local port
    port=$(kubectl get redb "${K8S_REDB_NAME}" -n "${K8S_NAMESPACE}" \
        -o jsonpath='{.status.port}' 2>/dev/null | tr -d '\r')
    if [[ -z "${port}" ]]; then
        port=$(kubectl get redb "${K8S_REDB_NAME}" -n "${K8S_NAMESPACE}" \
            -o jsonpath='{.spec.databasePort}' 2>/dev/null | tr -d '\r')
    fi
    if [[ -z "${port}" ]]; then
        port="${K8S_REDB_PORT}"
    fi
    echo "${port}"
}

k8s_re_get_rec_pods() {
    kubectl get pods -n "${K8S_NAMESPACE}" -l "${K8S_REC_LABEL}" \
        -o jsonpath='{.items[*].metadata.name}' 2>/dev/null
}

k8s_re_get_pod_node() {
    local pod="$1"
    kubectl get pod "${pod}" -n "${K8S_NAMESPACE}" \
        -o jsonpath='{.spec.nodeName}' 2>/dev/null
}

wait_for_pod_ready() {
    local pod="$1" timeout="${2:-180}"
    log_info "Waiting for pod ${pod} to be ready (timeout: ${timeout}s)..."
    if kubectl wait --for=condition=Ready "pod/${pod}" \
        -n "${K8S_NAMESPACE}" --timeout="${timeout}s" 2>/dev/null; then
        log_ok "Pod ${pod} is ready"
        return 0
    fi
    log_warn "Pod ${pod} not ready within ${timeout}s"
    return 1
}

wait_for_k8s_redis() {
    local port="${1:-${K8S_LOCAL_REDIS_PORT}}" timeout="${2:-120}" elapsed=0
    log_info "Waiting for Redis PING on localhost:${port} (timeout: ${timeout}s)..."
    while ! _k8s_re_redis_cli "${port}" PING 2>/dev/null | grep -q PONG; do
        sleep 1; elapsed=$((elapsed + 1))
        [[ $elapsed -ge $timeout ]] && { log_error "Redis not responding on port ${port} within ${timeout}s"; return 1; }
    done
    log_ok "Redis responding on localhost:${port}"
}

k8s_re_api() {
    local method="${1:-GET}" endpoint="$2"
    shift 2
    local pod result
    for pod in $(k8s_re_get_rec_pods); do
        [[ -z "${pod}" ]] && continue
        result=$(kubectl exec "${pod}" -n "${K8S_NAMESPACE}" -c redis-enterprise-node -- \
            curl -sk -u "${RE_API_USER}:${RE_API_PASS}" \
            -X "${method}" \
            -H "Content-Type: application/json" \
            "https://localhost:${RE_API_PORT}${endpoint}" "$@" 2>/dev/null) && {
            echo "${result}"
            return 0
        }
    done
    return 1
}

k8s_re_get_master_node() {
    k8s_re_api GET "/v1/shards" 2>/dev/null | python3 -c "
import sys, json
try:
    shards = json.load(sys.stdin)
    masters = [s for s in shards if s.get('role') == 'master' and s.get('status') == 'active']
    if masters:
        print(masters[0].get('node_uid', ''))
    else:
        print('')
except Exception:
    print('')
" 2>/dev/null
}

k8s_re_get_master_pod() {
    local node_uid="${1:-$(k8s_re_get_master_node)}"
    if [[ -n "${node_uid}" ]] && kubectl get pod "${node_uid}" -n "${K8S_NAMESPACE}" &>/dev/null; then
        echo "${node_uid}"
        return 0
    fi
    if [[ "${node_uid}" =~ ([0-9]+)$ ]]; then
        local candidate="${K8S_REC_NAME}-${BASH_REMATCH[1]}"
        if kubectl get pod "${candidate}" -n "${K8S_NAMESPACE}" &>/dev/null; then
            echo "${candidate}"
            return 0
        fi
    fi
    echo "${K8S_REC_NAME}-0"
}

k8s_re_all_shards_active() {
    k8s_re_api GET "/v1/shards" 2>/dev/null | python3 -c "
import sys, json
try:
    shards = json.load(sys.stdin)
    total = len(shards)
    active = sum(1 for s in shards if s.get('status') == 'active')
    masters = sum(1 for s in shards if s.get('role') == 'master' and s.get('status') == 'active')
    if total > 0 and active == total and masters >= 1:
        print('OK')
    else:
        print('WAITING')
except Exception:
    print('ERROR')
" 2>/dev/null | grep -q OK
}

k8s_re_pod_ready() {
    local pod="$1"
    kubectl get pod "${pod}" -n "${K8S_NAMESPACE}" -o jsonpath='{.status.phase},{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null \
        | grep -q '^Running,True$'
}

# Wait for Redis Software recovery after a REC pod kill on k8s.
# Detects either cross-node promotion (master node_uid changes) or the
# common GKE path where Kubernetes recreates the deleted pod and the REDB
# proxy accepts traffic again on the same logical node.
k8s_re_wait_for_recovery() {
    local max_wait="${1:-180}" killed_pod="${2:-}" pre_master_node="${3:-}"
    local elapsed=0 last_log=0
    log_info "Waiting for Redis Software recovery (timeout: ${max_wait}s)..."

    while [[ $elapsed -lt $max_wait ]]; do
        sleep 2
        elapsed=$(( elapsed + 2 ))

        local current_master
        current_master=$(k8s_re_get_master_node)

        if [[ -n "${pre_master_node}" && -n "${current_master}" && "${current_master}" != "${pre_master_node}" ]]; then
            log_ok "Master promoted to node ${current_master} (was ${pre_master_node}, elapsed: ${elapsed}s)"
            k8s_mark_event "failover_detected" "promoted_node=${current_master} elapsed=${elapsed}s"
            return 0
        fi

        if [[ -n "${killed_pod}" ]] && k8s_re_pod_ready "${killed_pod}"; then
            if k8s_re_all_shards_active && _k8s_re_redis_cli "${K8S_LOCAL_REDIS_PORT}" PING 2>/dev/null | grep -q PONG; then
                log_ok "REDB recovered: ${killed_pod} ready and accepting traffic (elapsed: ${elapsed}s)"
                k8s_mark_event "recovery_detected" "pod=${killed_pod} elapsed=${elapsed}s"
                return 0
            fi
        fi

        if [[ $((elapsed - last_log)) -ge 10 ]]; then
            log_info "Waiting for Redis Software recovery... (${elapsed}s / ${max_wait}s)"
            last_log=$elapsed
        fi
    done

    log_warn "Redis Software recovery not confirmed within ${max_wait}s"
    k8s_mark_event "failover_timeout" "max_wait=${max_wait}s"
    return 1
}

k8s_re_check_environment() {
    log_step 1 "Verify Redis Software k8s environment"
    [[ -z "${LOCUST_FILE}" ]] && { log_error "LOCUST_FILE must be set"; exit 1; }
    [[ ! -f "${LOCUST_FILE}" ]] && { log_error "Locustfile not found: ${LOCUST_FILE}"; exit 1; }

    if ! kubectl get namespace "${K8S_NAMESPACE}" &>/dev/null; then
        log_error "Namespace ${K8S_NAMESPACE} not found. Run 'make k8s-re-up' first."
        exit 1
    fi

    local rec_count redb_status
    rec_count=$(kubectl get pods -n "${K8S_NAMESPACE}" -l "${K8S_REC_LABEL}" \
        --field-selector=status.phase=Running -o name 2>/dev/null | wc -l | tr -d ' ')
    if [[ "${rec_count}" -eq 0 ]]; then
        log_error "No running REC pods found in ${K8S_NAMESPACE}"
        exit 1
    fi
    log_ok "Found ${rec_count} running REC pod(s) in ${K8S_NAMESPACE}"

    redb_status=$(kubectl get redb "${K8S_REDB_NAME}" -n "${K8S_NAMESPACE}" \
        -o jsonpath='{.status.status}' 2>/dev/null || echo "")
    if [[ "${redb_status}" != "active" ]]; then
        log_error "REDB ${K8S_REDB_NAME} is not active (status: ${redb_status:-unknown})"
        exit 1
    fi
    log_ok "REDB ${K8S_REDB_NAME} is active"

    k8s_re_load_secrets

    K8S_REDB_PORT="$(k8s_re_resolve_redb_port)"
    K8S_LOCAL_REDIS_PORT="${K8S_LOCAL_REDIS_PORT:-${K8S_REDB_PORT}}"
    export REDIS_PORT="${K8S_LOCAL_REDIS_PORT}"
    LOCUST_HOST="${LOCUST_HOST:-redis://localhost:${K8S_LOCAL_REDIS_PORT}}"

    local env_file="${RUN_DIR}/environment.json"
    local master_pod master_node redb_version
    master_pod=$(k8s_re_get_master_pod)
    master_node=$(k8s_re_get_pod_node "${master_pod}")
    redb_version=$(kubectl get redb "${K8S_REDB_NAME}" -n "${K8S_NAMESPACE}" \
        -o jsonpath='{.status.redisVersion}' 2>/dev/null || echo "unavailable")
    cat > "${env_file}" <<ENVEOF
{
  "platform": "k8s-re",
  "timestamp": "$(ts_now)",
  "locust_file": "${LOCUST_FILE}",
  "workload_profile": "${WORKLOAD_PROFILE}",
  "locust_users": ${LOCUST_USERS},
  "locust_spawn_rate": ${LOCUST_SPAWN_RATE},
  "locust_host": "${LOCUST_HOST}",
  "k8s_namespace": "${K8S_NAMESPACE}",
  "rec_name": "${K8S_REC_NAME}",
  "redb_name": "${K8S_REDB_NAME}",
  "redb_port": ${K8S_REDB_PORT},
  "pod_name": "${master_pod}",
  "node_name": "${master_node}",
  "redis_version": "${redb_version}"
}
ENVEOF
    log_ok "Environment metadata saved to ${env_file}"
}

k8s_re_capture_redis_info() {
    local label="${1:-snapshot}"
    local outfile="${RUN_DIR}/redis_info_${label}_$(date '+%H%M%S').txt"
    _k8s_re_redis_cli "${K8S_LOCAL_REDIS_PORT}" INFO ALL > "${outfile}" 2>/dev/null || true
    log_info "Redis INFO captured via REDB port-forward: ${outfile}"
}

k8s_re_capture_topology() {
    local label="${1:-snapshot}"
    local outfile="${RUN_DIR}/topology_${label}.txt"
    {
        echo "=== REC Pods (${label}) ==="
        kubectl get pods -n "${K8S_NAMESPACE}" -l "${K8S_REC_LABEL}" -o wide 2>/dev/null || echo "(unavailable)"
        echo ""
        echo "=== REDB Status ==="
        kubectl get redb "${K8S_REDB_NAME}" -n "${K8S_NAMESPACE}" -o wide 2>/dev/null || echo "(unavailable)"
        echo ""
        echo "=== Services ==="
        kubectl get svc -n "${K8S_NAMESPACE}" -o wide 2>/dev/null || echo "(unavailable)"
        echo ""
        echo "=== Master Shard (REST API) ==="
        k8s_re_api GET "/v1/shards" 2>/dev/null | python3 -m json.tool 2>/dev/null || echo "(unavailable)"
    } > "${outfile}" 2>/dev/null
    log_info "Topology captured: ${outfile}"
}

k8s_mark_event() {
    local event_name="$1" detail="${2:-}"
    local pod_name="${3:-}" node_name="${4:-}"
    local extra=""
    [[ -n "${pod_name}" ]] && extra="${extra},\"pod_name\":\"${pod_name}\""
    [[ -n "${node_name}" ]] && extra="${extra},\"node_name\":\"${node_name}\""
    echo "{\"timestamp\":\"$(ts_now)\",\"epoch\":$(ts_epoch),\"event\":\"${event_name}\",\"detail\":\"${detail}\",\"namespace\":\"${K8S_NAMESPACE}\"${extra}}" >> "${EVENTS_FILE}"
    log_info "Event marked: ${event_name} ${detail}"
}

k8s_check_dataset() {
    local port="${1:-${K8S_LOCAL_REDIS_PORT}}"
    log_step 2 "Verify dataset is primed"
    local key_count
    key_count=$(_k8s_re_redis_cli "${port}" DBSIZE 2>/dev/null | grep -o '[0-9]*' || echo "0")
    log_info "Current key count: ${key_count}"
    if [[ "${key_count}" -eq 0 ]]; then
        log_warn "Database is empty — workload seeding will run during warmup"
    fi
    k8s_mark_event "dataset_check" "key_count=${key_count}"
}

k8s_re_cleanup() {
    stop_locust
    stop_port_forwards
    log_info "k8s Redis Software cleanup complete"
}
trap k8s_re_cleanup EXIT
