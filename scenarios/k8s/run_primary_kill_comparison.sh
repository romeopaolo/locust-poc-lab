#!/usr/bin/env bash
# run_primary_kill_comparison.sh — Run OSS + Redis Software primary-kill scenarios
# and save a timestamped comparison report under results/comparisons/.
#
# Usage:
#   make k8s-primary-kill-lab
#   LAB_SESSION_ID=my-run-01 make k8s-primary-kill-lab
#   SKIP_OSS=1 make k8s-primary-kill-lab    # compare only (requires prior runs + SESSION)
#
# Optional environment variables:
#   LAB_SESSION_ID   - Identifier linking OSS/RE runs and comparison (default: generated)
#   LOCUST_FILE      - Locustfile path (default: workloads/locustfiles/cache_read_heavy.py)
#   SKIP_OSS         - Set to 1 to skip OSS scenario (reuse existing run in session)
#   SKIP_RE          - Set to 1 to skip RE scenario (reuse existing run in session)
#   SKIP_COMPARE     - Set to 1 to run scenarios only, no comparison report
#   OSS_RUN_DIR      - Explicit OSS run directory (overrides session lookup)
#   RE_RUN_DIR       - Explicit RE run directory (overrides session lookup)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
RESULTS_DIR="${RESULTS_DIR:-${REPO_ROOT}/results}"
COMPARISONS_DIR="${RESULTS_DIR}/comparisons"
LOCUST_FILE="${LOCUST_FILE:-workloads/locustfiles/cache_read_heavy.py}"

LAB_SESSION_ID="${LAB_SESSION_ID:-primary_kill_$(date '+%Y%m%d_%H%M%S')}"
COMPARISON_DIR="${COMPARISONS_DIR}/${LAB_SESSION_ID}"

source "${REPO_ROOT}/scenarios/scripts/lib/common.sh"
trap - EXIT

log_info()  { echo -e "${CYAN}[INFO]${NC}  $(date '+%Y-%m-%dT%H:%M:%S%z') $*" >&2; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $(date '+%Y-%m-%dT%H:%M:%S%z') $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $(date '+%Y-%m-%dT%H:%M:%S%z') $*" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%dT%H:%M:%S%z') $*" >&2; }
log_step()  { echo -e "\n${CYAN}━━━ Step $1: $2 ━━━${NC}" >&2; }

_latest_run_dir() {
    local platform="$1"
    ls -1dt "${RESULTS_DIR}/02_primary_kill_${platform}_"* 2>/dev/null | head -n 1 || true
}

_find_session_run_dir() {
    local platform="$1"
    local session="$2"
    local run_dir run_id
    while IFS= read -r run_dir; do
        [[ -z "${run_dir}" ]] && continue
        run_id=$(python3 - <<'PY' "${run_dir}/lab_session.json" "${session}" "${platform}"
import json, sys
path, session, platform = sys.argv[1:4]
try:
    data = json.load(open(path))
except (OSError, json.JSONDecodeError):
    raise SystemExit(1)
if data.get("lab_session_id") == session and data.get("platform") == platform:
    print(data.get("run_id", ""))
PY
) || continue
        echo "${run_dir}"
        return 0
    done < <(ls -1dt "${RESULTS_DIR}/02_primary_kill_${platform}_"* 2>/dev/null || true)
    return 1
}

_resolve_run_dir() {
    local platform="$1"
    local explicit_var="$2"
    local explicit_dir="${!explicit_var:-}"

    if [[ -n "${explicit_dir}" ]]; then
        [[ -f "${explicit_dir}/run_summary.json" ]] || {
            log_error "Missing run_summary.json in ${explicit_dir}"
            exit 1
        }
        echo "${explicit_dir}"
        return 0
    fi

    if _find_session_run_dir "${platform}" "${LAB_SESSION_ID}"; then
        return 0
    fi

    local latest
    latest="$(_latest_run_dir "${platform}")"
    if [[ -n "${latest}" && -f "${latest}/run_summary.json" ]]; then
        log_warn "No ${platform} run tagged with session ${LAB_SESSION_ID}; using latest: ${latest}"
        echo "${latest}"
        return 0
    fi

    log_error "No ${platform} primary-kill run found"
    exit 1
}

_run_oss() {
    if [[ "${SKIP_OSS:-0}" == "1" ]]; then
        log_info "Skipping OSS scenario (SKIP_OSS=1)"
        return 0
    fi

    local before after
    before="$(_latest_run_dir "k8s-oss")"
    log_step "A" "Run OSS primary-kill scenario (session: ${LAB_SESSION_ID})"
    LAB_SESSION_ID="${LAB_SESSION_ID}" LOCUST_FILE="${LOCUST_FILE}" \
        bash "${SCRIPT_DIR}/02_primary_kill.sh"
    after="$(_latest_run_dir "k8s-oss")"
    if [[ -z "${after}" || "${after}" == "${before}" ]]; then
        log_error "OSS scenario did not produce a new results directory"
        exit 1
    fi
    log_ok "OSS run complete: ${after}"
}

_run_re() {
    if [[ "${SKIP_RE:-0}" == "1" ]]; then
        log_info "Skipping RE scenario (SKIP_RE=1)"
        return 0
    fi

    local before after
    before="$(_latest_run_dir "k8s-re")"
    log_step "B" "Run Redis Software primary-kill scenario (session: ${LAB_SESSION_ID})"
    LAB_SESSION_ID="${LAB_SESSION_ID}" LOCUST_FILE="${LOCUST_FILE}" \
        bash "${SCRIPT_DIR}/02_primary_kill_re.sh"
    after="$(_latest_run_dir "k8s-re")"
    if [[ -z "${after}" || "${after}" == "${before}" ]]; then
        log_error "Redis Software scenario did not produce a new results directory"
        exit 1
    fi
    log_ok "Redis Software run complete: ${after}"
}

_compare_runs() {
    if [[ "${SKIP_COMPARE:-0}" == "1" ]]; then
        log_info "Skipping comparison (SKIP_COMPARE=1)"
        return 0
    fi

    local re_run oss_run
    re_run="$(_resolve_run_dir "k8s-re" "RE_RUN_DIR")"
    oss_run="$(_resolve_run_dir "k8s-oss" "OSS_RUN_DIR")"

    mkdir -p "${COMPARISON_DIR}"
    log_step "C" "Compare runs and save report to ${COMPARISON_DIR}"
    log_info "RE (baseline): ${re_run}"
    log_info "OSS (candidate): ${oss_run}"

    python3 -m tooling.compare_runs \
        "${re_run}/run_summary.json" \
        "${oss_run}/run_summary.json" \
        --format both \
        --output-dir "${COMPARISON_DIR}" \
        --comparison-id "${LAB_SESSION_ID}" \
        --baseline-run-dir "${re_run}" \
        --candidate-run-dir "${oss_run}"

    ln -sfn "${COMPARISON_DIR}" "${COMPARISONS_DIR}/latest"
    cp -f "${COMPARISON_DIR}/comparison_report.md" "${REPO_ROOT}/comparison_report.md"

    log_ok "Comparison saved: ${COMPARISON_DIR}/comparison_report.md"
    log_ok "Latest symlink: ${COMPARISONS_DIR}/latest"
}

main() {
    if [[ "${SKIP_OSS:-0}" == "1" && "${SKIP_RE:-0}" == "1" ]]; then
        echo "╔══════════════════════════════════════════════════════════════╗"
        echo "║     k8s Primary-Kill Comparison (compare only)             ║"
        echo "╚══════════════════════════════════════════════════════════════╝"
        log_info "Lab session ID: ${LAB_SESSION_ID}"
        _compare_runs
        return 0
    fi

    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║     k8s Primary-Kill Comparison Lab                        ║"
    echo "╚══════════════════════════════════════════════════════════════╝"
    log_info "Lab session ID: ${LAB_SESSION_ID}"
    log_info "Locust file: ${LOCUST_FILE}"
    log_warn "Each scenario takes ~25–40 minutes (baseline + kill + recovery)"

    _run_oss
    _run_re
    _compare_runs

    echo ""
    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║  Lab complete                                              ║"
    echo "╠══════════════════════════════════════════════════════════════╣"
    echo "║  Session:     ${LAB_SESSION_ID}"
    echo "║  Comparison:  ${COMPARISON_DIR}/comparison_report.md"
    echo "║  List runs:   make k8s-list-comparisons"
    echo "╚══════════════════════════════════════════════════════════════╝"
}

main "$@"
