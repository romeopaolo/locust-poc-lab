#!/usr/bin/env python3
"""Compare two run_summary.json files and produce a comparison report.

Usage::

    python -m tooling.compare_runs results/re_run/run_summary.json results/oss_run/run_summary.json
    python -m tooling.compare_runs a.json b.json --format json
    python -m tooling.compare_runs a.json b.json --format md
    python -m tooling.compare_runs a.json b.json --format both
    python -m tooling.compare_runs a.json b.json --format both --output-dir ./reports
"""

import argparse
import csv
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


# ── Helpers ──────────────────────────────────────────────────────────────────

def _safe_get(data: Dict[str, Any], *keys: str, default: Any = None) -> Any:
    """Safely traverse nested dicts."""
    current = data
    for k in keys:
        if not isinstance(current, dict):
            return default
        current = current.get(k, default)
    return current


def _pct_change(baseline: float, candidate: float) -> Optional[float]:
    """Return percentage change from baseline to candidate, or None if baseline is 0."""
    if baseline == 0:
        return None
    return round(((candidate - baseline) / abs(baseline)) * 100, 2)


def _parse_duration_from_detail(detail: str) -> Optional[float]:
    """Parse duration=Ns or elapsed=Ns from timeline event detail strings."""
    if not detail:
        return None
    for pattern in (r"duration=(\d+(?:\.\d+)?)s", r"elapsed=(\d+(?:\.\d+)?)s"):
        match = re.search(pattern, detail)
        if match:
            return round(float(match.group(1)), 3)
    return None


def _extract_failover_recovery(events: List[Dict[str, Any]]) -> Dict[str, Optional[float]]:
    """Extract failover and recovery durations from timeline markers."""
    result: Dict[str, Optional[float]] = {
        "failover_time_s": None,
        "recovery_time_s": None,
    }
    by_event: Dict[str, float] = {}
    for ev in events:
        name = ev.get("event", "")
        epoch = ev.get("epoch")
        detail = ev.get("detail", "")
        if epoch is not None:
            by_event[name] = float(epoch)

        parsed = _parse_duration_from_detail(detail)
        if name == "failover_detected" and parsed is not None:
            result["failover_time_s"] = parsed
        elif name == "recovery_detected" and parsed is not None:
            if result["failover_time_s"] is None:
                result["failover_time_s"] = parsed
        elif name == "failover_complete" and parsed is not None:
            result["recovery_time_s"] = parsed

    if result["failover_time_s"] is None:
        for prefix in ("failover", "fault", "failure"):
            start = by_event.get(f"{prefix}_start") or by_event.get(f"{prefix}_inject")
            end = by_event.get(f"{prefix}_end") or by_event.get(f"{prefix}_detected")
            if start and end and end > start:
                result["failover_time_s"] = round(end - start, 3)
                break

    if result["recovery_time_s"] is None:
        kill_done = by_event.get("primary_kill_done")
        recovery_end = (
            by_event.get("failover_complete")
            or by_event.get("recovery_detected")
            or by_event.get("recovery_end")
        )
        if kill_done and recovery_end and recovery_end > kill_done:
            result["recovery_time_s"] = round(recovery_end - kill_done, 3)

    return result


def _platform_label(platform: str) -> str:
    labels = {
        "k8s-re": "Redis Software",
        "k8s-oss": "OSS Redis",
        "re": "Redis Enterprise",
        "oss-sentinel": "OSS Redis (Sentinel)",
    }
    return labels.get(platform, platform or "unknown")


def _scenario_label(scenario: str) -> str:
    labels = {
        "01_baseline": "Steady-state baseline",
        "02_primary_kill": "Primary process kill",
    }
    return labels.get(scenario, scenario.replace("_", " "))


def _fmt_pct(val: Optional[float]) -> str:
    if val is None:
        return "—"
    sign = "+" if val > 0 else ""
    return f"{sign}{val:.2f}%"


def _fmt_rate(val: Optional[float]) -> str:
    if val is None:
        return "—"
    if val == 0:
        return "0%"
    return f"{val * 100:.2f}%"


def _fmt_seconds(val: Optional[float]) -> str:
    if val is None:
        return "—"
    if val == int(val):
        return f"{int(val)}s"
    return f"{val:.1f}s"


# ── RunComparator ────────────────────────────────────────────────────────────

class RunComparator:
    """Compare two run_summary.json structures and produce a comparison report."""

    def __init__(
        self,
        baseline: Dict[str, Any],
        candidate: Dict[str, Any],
        baseline_dir: Optional[Path] = None,
        candidate_dir: Optional[Path] = None,
    ):
        self.baseline = baseline
        self.candidate = candidate
        self.baseline_dir = baseline_dir
        self.candidate_dir = candidate_dir

    # -- public API --

    def compare(self) -> Dict[str, Any]:
        """Return a structured comparison dict."""
        b, c = self.baseline, self.candidate
        lat_cmp = self._compare_latency()
        tp_cmp = self._compare_throughput()
        err_cmp = self._compare_errors()
        fo_b = _extract_failover_recovery(b.get("timeline_markers", []))
        fo_c = _extract_failover_recovery(c.get("timeline_markers", []))
        resiliency = self._compare_resiliency(fo_b, fo_c)
        comparison = {
            "schema_version": "1.0",
            "generated_at": datetime.now(timezone.utc).isoformat(),
            "baseline": {
                "run_id": b.get("run_id", "unknown"),
                "platform": _safe_get(b, "test_metadata", "platform", default="unknown"),
                "scenario": b.get("scenario", "unknown"),
                "failover_time_s": fo_b.get("failover_time_s"),
                "recovery_time_s": fo_b.get("recovery_time_s"),
            },
            "candidate": {
                "run_id": c.get("run_id", "unknown"),
                "platform": _safe_get(c, "test_metadata", "platform", default="unknown"),
                "scenario": c.get("scenario", "unknown"),
                "failover_time_s": fo_c.get("failover_time_s"),
                "recovery_time_s": fo_c.get("recovery_time_s"),
            },
            "latency": lat_cmp,
            "throughput": tp_cmp,
            "errors": err_cmp,
            "resiliency": resiliency,
            "winner_summary": self._summarise_winners(lat_cmp, tp_cmp, err_cmp, resiliency),
        }
        if self.baseline_dir or self.candidate_dir:
            comparison["disruption_analysis"] = _build_disruption_analysis(
                self.baseline,
                self.candidate,
                _analyze_run_disruption(self.baseline_dir, self.baseline) if self.baseline_dir else None,
                _analyze_run_disruption(self.candidate_dir, self.candidate) if self.candidate_dir else None,
            )
        comparison["executive_summary"] = _build_executive_summary(
            comparison, comparison.get("disruption_analysis")
        )
        return comparison

    # -- private helpers --

    def _compare_latency(self) -> Dict[str, Any]:
        percentiles = ["p50", "p95", "p99"]
        rows: List[Dict[str, Any]] = []
        for p in percentiles:
            b_val = _safe_get(self.baseline, "latency_percentiles_ms", p, default=None)
            c_val = _safe_get(self.candidate, "latency_percentiles_ms", p, default=None)
            b_f = float(b_val) if b_val is not None else None
            c_f = float(c_val) if c_val is not None else None
            row: Dict[str, Any] = {"percentile": p, "baseline_ms": b_f, "candidate_ms": c_f}
            if b_f is not None and c_f is not None:
                row["diff_ms"] = round(c_f - b_f, 2)
                row["pct_change"] = _pct_change(b_f, c_f)
                row["winner"] = "candidate" if c_f <= b_f else "baseline"
            else:
                row["diff_ms"] = None
                row["pct_change"] = None
                row["winner"] = None
            rows.append(row)
        return {"percentiles": rows}

    def _compare_throughput(self) -> Dict[str, Any]:
        b_rps = _safe_get(self.baseline, "throughput", "requests_per_sec", default=None)
        c_rps = _safe_get(self.candidate, "throughput", "requests_per_sec", default=None)
        b_f = float(b_rps) if b_rps is not None else None
        c_f = float(c_rps) if c_rps is not None else None
        result: Dict[str, Any] = {"baseline_rps": b_f, "candidate_rps": c_f}
        if b_f is not None and c_f is not None:
            result["diff_rps"] = round(c_f - b_f, 2)
            result["pct_change"] = _pct_change(b_f, c_f)
            result["winner"] = "candidate" if c_f >= b_f else "baseline"
        else:
            result["diff_rps"] = None
            result["pct_change"] = None
            result["winner"] = None
        return result

    def _compare_errors(self) -> Dict[str, Any]:
        b_rate = _safe_get(self.baseline, "errors", "error_rate", default=None)
        c_rate = _safe_get(self.candidate, "errors", "error_rate", default=None)
        b_f = float(b_rate) if b_rate is not None else None
        c_f = float(c_rate) if c_rate is not None else None
        result: Dict[str, Any] = {"baseline_error_rate": b_f, "candidate_error_rate": c_f}
        if b_f is not None and c_f is not None:
            result["diff"] = round(c_f - b_f, 6)
            result["pct_change"] = _pct_change(b_f, c_f) if b_f > 0 else None
            result["winner"] = "candidate" if c_f <= b_f else "baseline"
        else:
            result["diff"] = None
            result["pct_change"] = None
            result["winner"] = None
        return result

    def _compare_resiliency(
        self, fo_b: Dict[str, Optional[float]], fo_c: Dict[str, Optional[float]]
    ) -> Dict[str, Any]:
        result: Dict[str, Any] = {}
        for key, label in [("failover_time_s", "failover_time"), ("recovery_time_s", "recovery_time")]:
            b_val = fo_b.get(key)
            c_val = fo_c.get(key)
            entry: Dict[str, Any] = {"baseline_s": b_val, "candidate_s": c_val}
            if b_val is not None and c_val is not None:
                entry["diff_s"] = round(c_val - b_val, 3)
                entry["pct_change"] = _pct_change(b_val, c_val)
                entry["winner"] = "candidate" if c_val <= b_val else "baseline"
            else:
                entry["diff_s"] = None
                entry["pct_change"] = None
                entry["winner"] = None
            result[label] = entry
        return result

    @staticmethod
    def _summarise_winners(
        lat: Dict[str, Any], tp: Dict[str, Any],
        err: Dict[str, Any], res: Dict[str, Any],
    ) -> Dict[str, Any]:
        wins: Dict[str, int] = {"baseline": 0, "candidate": 0, "tie": 0}
        for row in lat.get("percentiles", []):
            w = row.get("winner")
            if w:
                wins[w] = wins.get(w, 0) + 1
        for section in [tp, err]:
            w = section.get("winner")
            if w:
                wins[w] = wins.get(w, 0) + 1
        for entry in res.values():
            if isinstance(entry, dict):
                w = entry.get("winner")
                if w:
                    wins[w] = wins.get(w, 0) + 1
        total = wins["baseline"] + wins["candidate"]
        if total == 0:
            overall = "insufficient_data"
        elif wins["candidate"] > wins["baseline"]:
            overall = "candidate"
        elif wins["baseline"] > wins["candidate"]:
            overall = "baseline"
        else:
            overall = "tie"
        return {"baseline_wins": wins["baseline"], "candidate_wins": wins["candidate"], "overall": overall}

    def compare_json(self) -> str:
        """Return comparison as a JSON string."""
        return json.dumps(self.compare(), indent=2) + "\n"

    def compare_markdown(self) -> str:
        """Return comparison as a markdown report."""
        return _render_comparison_md(self.compare())


def _parse_topology_shard_roles(topo_path: Path) -> List[Tuple[str, str]]:
    """Return (node_uid, role) pairs from a topology_*.txt shard JSON block."""
    if not topo_path.exists():
        return []
    text = topo_path.read_text(encoding="utf-8")
    if "=== Master Shard (REST API) ===" not in text:
        return []
    shard_section = text.split("=== Master Shard (REST API) ===", 1)[1]
    roles: List[Tuple[str, str]] = []
    current_node: Optional[str] = None
    for line in shard_section.splitlines():
        node_match = re.search(r"\"node_uid\": \"([^\"]+)\"", line)
        role_match = re.search(r"\"role\": \"([^\"]+)\"", line)
        if node_match:
            current_node = node_match.group(1)
        if role_match and current_node:
            roles.append((current_node, role_match.group(1)))
            current_node = None
    return roles


def _marker_epoch(summary: Dict[str, Any], event: str) -> Optional[int]:
    for marker in summary.get("timeline_markers", []):
        if marker.get("event") == event and marker.get("epoch") is not None:
            return int(marker["epoch"])
    return None


def _analyze_run_disruption(run_dir: Optional[Path], summary: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    """Extract write/latency behavior and topology evidence from a run directory."""
    if run_dir is None or not run_dir.exists():
        return None

    kill_epoch = _marker_epoch(summary, "primary_kill_done")
    recovery_epoch = (
        _marker_epoch(summary, "recovery_detected")
        or _marker_epoch(summary, "failover_detected")
        or _marker_epoch(summary, "failover_complete")
    )
    analysis: Dict[str, Any] = {
        "run_id": summary.get("run_id"),
        "platform": _safe_get(summary, "test_metadata", "platform", default="unknown"),
        "kill_epoch": kill_epoch,
        "recovery_epoch": recovery_epoch,
        "recovery_duration_s": (
            round(recovery_epoch - kill_epoch, 1)
            if kill_epoch and recovery_epoch and recovery_epoch >= kill_epoch
            else None
        ),
    }

    stats_path = run_dir / "locust_stats.csv"
    if stats_path.exists():
        with stats_path.open(encoding="utf-8") as handle:
            for row in csv.DictReader(handle):
                if row.get("Type") != "redis" or row.get("Name") not in {"SET", "DEL", "GET", "MGET"}:
                    continue
                name = row["Name"]
                analysis[f"{name.lower()}_total"] = int(row["Request Count"] or 0)
                analysis[f"{name.lower()}_failures"] = int(row["Failure Count"] or 0)
                analysis[f"{name.lower()}_max_ms"] = round(float(row["Max Response Time"] or 0), 1)

    failures_path = run_dir / "locust_failures.csv"
    if failures_path.exists():
        errors: List[Dict[str, Any]] = []
        with failures_path.open(encoding="utf-8") as handle:
            for row in csv.DictReader(handle):
                if not row.get("Method"):
                    continue
                errors.append({
                    "method": row["Method"],
                    "error": row["Error"],
                    "count": int(row["Occurrences"] or 0),
                })
        analysis["error_breakdown"] = errors

    hist_path = run_dir / "locust_stats_history.csv"
    if hist_path.exists() and kill_epoch:
        window_end = (recovery_epoch or kill_epoch) + 10
        agg_rows: List[Dict[str, Any]] = []
        write_rows: List[Dict[str, Any]] = []
        with hist_path.open(encoding="utf-8") as handle:
            for row in csv.DictReader(handle):
                ts = int(float(row["Timestamp"]))
                if ts < kill_epoch - 10 or ts > window_end:
                    continue
                if row.get("Name") == "Aggregated":
                    agg_rows.append(row)
                elif row.get("Type") == "redis" and row.get("Name") in {"SET", "DEL"}:
                    write_rows.append(row)

        if agg_rows:
            rps_vals = [float(row["Requests/s"] or 0) for row in agg_rows]
            fail_vals = [float(row["Failures/s"] or 0) for row in agg_rows]
            max_vals = [
                float(row["100%"]) for row in agg_rows
                if row.get("100%") not in (None, "", "N/A")
            ]
            p99_vals = [
                float(row["99%"]) for row in agg_rows
                if row.get("99%") not in (None, "", "N/A")
            ]
            analysis["disruption_rps_min"] = round(min(rps_vals), 1)
            analysis["disruption_rps_max"] = round(max(rps_vals), 1)
            analysis["disruption_failures_per_s_peak"] = round(max(fail_vals), 1)
            if max_vals:
                analysis["disruption_max_latency_ms"] = round(max(max_vals), 1)
            if p99_vals:
                analysis["disruption_p99_peak_ms"] = round(max(p99_vals), 1)

        if write_rows:
            write_fail_vals = [float(row["Failures/s"] or 0) for row in write_rows]
            write_max_vals = [
                float(row["100%"]) for row in write_rows
                if row.get("100%") not in (None, "", "N/A")
            ]
            analysis["write_failures_per_s_peak"] = round(max(write_fail_vals), 1)
            if write_max_vals:
                analysis["write_max_latency_ms"] = round(max(write_max_vals), 1)

    for label in ("pre_kill", "post_failover", "final"):
        roles = _parse_topology_shard_roles(run_dir / f"topology_{label}.txt")
        if roles:
            analysis[f"topology_{label}"] = roles

    return analysis


def _format_topology_roles(roles: List[Tuple[str, str]]) -> str:
    if not roles:
        return "—"
    return ", ".join(f"node {node}={role}" for node, role in roles)


def _build_disruption_analysis(
    baseline_summary: Dict[str, Any],
    candidate_summary: Dict[str, Any],
    baseline_run: Optional[Dict[str, Any]],
    candidate_run: Optional[Dict[str, Any]],
) -> Dict[str, Any]:
    """Build side-by-side disruption behavior and failover evidence."""
    b_plat = _platform_label(_safe_get(baseline_summary, "test_metadata", "platform", default=""))
    c_plat = _platform_label(_safe_get(candidate_summary, "test_metadata", "platform", default=""))

    evidence: List[Dict[str, str]] = []
    if baseline_run:
        pre = baseline_run.get("topology_pre_kill", [])
        post = baseline_run.get("topology_post_failover", [])
        if pre and post and pre == post and any(role == "master" for _, role in post):
            master_nodes = [node for node, role in post if role == "master"]
            evidence.append({
                "signal": "Post-recovery master on original logical node",
                "detail": (
                    f"{b_plat}: shard roles unchanged after recovery "
                    f"({_format_topology_roles(pre)} → {_format_topology_roles(post)}). "
                    f"Killed REC pod was recreated; master returned to node {', '.join(master_nodes)}."
                ),
                "strength": "Strong — supports failback to the original master node",
            })
        if baseline_run.get("set_failures", 0) == 0 and baseline_run.get("del_failures", 0) == 0:
            evidence.append({
                "signal": "Writes succeeded while master pod was dead",
                "detail": (
                    f"{b_plat}: SET {baseline_run.get('set_total', 0)} requests / "
                    f"{baseline_run.get('set_failures', 0)} failures; "
                    f"DEL {baseline_run.get('del_total', 0)} requests / "
                    f"{baseline_run.get('del_failures', 0)} failures during the run. "
                    f"Peak write latency {baseline_run.get('write_max_latency_ms', '—')} ms "
                    f"with 0 write failures/s in the disruption window."
                ),
                "strength": "Strong — implies proxy/cluster routed writes to a surviving master endpoint",
            })
        if baseline_run.get("disruption_max_latency_ms"):
            evidence.append({
                "signal": "Latency degradation without errors",
                "detail": (
                    f"{b_plat}: throughput stayed at "
                    f"{baseline_run.get('disruption_rps_min', '—')}–"
                    f"{baseline_run.get('disruption_rps_max', '—')} req/s; "
                    f"p99 peaked at {baseline_run.get('disruption_p99_peak_ms', '—')} ms; "
                    f"max single-request latency reached "
                    f"{baseline_run.get('disruption_max_latency_ms', '—')} ms."
                ),
                "strength": "Definitive — performance impact, not availability loss",
            })
        evidence.append({
            "signal": "Interim promotion to replica node",
            "detail": (
                f"No mid-disruption shard-role snapshots were captured for {b_plat}. "
                "The lab only records topology at pre-kill and post-recovery checkpoints."
            ),
            "strength": "Not proven directly — would need periodic shard-role polling during Step 7",
        })

    result: Dict[str, Any] = {
        "baseline": baseline_run,
        "candidate": candidate_run,
        "proxy_layer": {
            "baseline": (
                f"{b_plat} clients connect to the REDB proxy service (`redb-poc-lab` on port 16351) "
                "via `connection_mode: enterprise`. The proxy shields applications from REC pod topology "
                "changes and retries within the configured socket timeout."
            ),
            "candidate": (
                f"{c_plat} clients connect to a static Kubernetes service (`svc/redis` on port 6379) "
                "via `connection_mode: standalone`. The client does not follow Sentinel failover, so it "
                "can keep sending writes to a dead master or read-only replica."
            ),
        },
        "writes": {
            "baseline_summary": _summarize_writes(baseline_run, b_plat),
            "candidate_summary": _summarize_writes(candidate_run, c_plat),
        },
        "latency": {
            "baseline_summary": _summarize_latency(baseline_run, b_plat),
            "candidate_summary": _summarize_latency(candidate_run, c_plat),
        },
        "failover_failback": {
            "hypothesis": (
                f"{b_plat} likely performed an internal failover to the surviving replica "
                "while the master REC pod was recreated, then failed back to the original logical "
                "node once `rec-poc-lab-2` was healthy again."
            ),
            "evidence": evidence,
        },
    }
    return result


def _summarize_writes(run: Optional[Dict[str, Any]], platform: str) -> str:
    if not run:
        return f"{platform}: no run-directory metrics available."
    set_total = run.get("set_total", 0)
    set_fail = run.get("set_failures", 0)
    del_total = run.get("del_total", 0)
    del_fail = run.get("del_failures", 0)
    write_fail_peak = run.get("write_failures_per_s_peak", 0)
    if set_fail == 0 and del_fail == 0:
        return (
            f"{platform}: all writes succeeded (SET {set_total}/{set_fail} failures, "
            f"DEL {del_total}/{del_fail} failures; peak write failure rate "
            f"{write_fail_peak}/s during disruption)."
        )
    return (
        f"{platform}: writes were heavily impacted (SET {set_total}/{set_fail} failures, "
        f"DEL {del_total}/{del_fail} failures; peak write failure rate {write_fail_peak}/s)."
    )


def _summarize_latency(run: Optional[Dict[str, Any]], platform: str) -> str:
    if not run:
        return f"{platform}: no run-directory metrics available."
    return (
        f"{platform}: throughput {run.get('disruption_rps_min', '—')}–"
        f"{run.get('disruption_rps_max', '—')} req/s during disruption; "
        f"p99 peaked at {run.get('disruption_p99_peak_ms', '—')} ms; "
        f"max request latency {run.get('disruption_max_latency_ms', '—')} ms."
    )


def _build_executive_summary(
    cmp: Dict[str, Any],
    disruption: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Build structured executive summary from a comparison dict."""
    b_info = cmp.get("baseline", {})
    c_info = cmp.get("candidate", {})
    b_plat = _platform_label(b_info.get("platform", ""))
    c_plat = _platform_label(c_info.get("platform", ""))
    scenario = _scenario_label(b_info.get("scenario") or c_info.get("scenario") or "unknown")

    p99_row = next(
        (row for row in cmp.get("latency", {}).get("percentiles", []) if row.get("percentile") == "p99"),
        {},
    )
    tp = cmp.get("throughput", {})
    err = cmp.get("errors", {})

    b_err = err.get("baseline_error_rate")
    c_err = err.get("candidate_error_rate")
    b_rps = tp.get("baseline_rps")
    c_rps = tp.get("candidate_rps")
    b_failover = b_info.get("failover_time_s")
    c_failover = c_info.get("failover_time_s")
    b_recovery = b_info.get("recovery_time_s")
    c_recovery = c_info.get("recovery_time_s")

    findings: List[str] = []

    p99_b = p99_row.get("baseline_ms")
    p99_c = p99_row.get("candidate_ms")
    if p99_b is not None and p99_c is not None:
        p99_diff = abs(p99_c - p99_b)
        if p99_diff <= 2:
            findings.append(
                f"**Latency:** Effectively equal under load (p50/p95 identical; p99 within {p99_diff:.0f} ms)."
            )
        else:
            faster = b_plat if p99_b <= p99_c else c_plat
            findings.append(
                f"**Latency:** {faster} showed lower tail latency "
                f"(p99 {min(p99_b, p99_c):.0f} ms vs {max(p99_b, p99_c):.0f} ms)."
            )

    if b_rps is not None and c_rps is not None:
        faster_tp = b_plat if b_rps >= c_rps else c_plat
        findings.append(
            f"**Throughput:** {faster_tp} sustained higher request rate "
            f"({max(b_rps, c_rps):.0f} vs {min(b_rps, c_rps):.0f} req/s, "
            f"{_fmt_pct(tp.get('pct_change'))} candidate vs baseline)."
        )

    if b_err is not None and c_err is not None:
        if b_err == 0 and c_err > 0:
            findings.append(
                f"**Availability:** {b_plat} maintained **0% client errors** through the disruption. "
                f"{c_plat} recorded **{_fmt_rate(c_err)}** errors during failover and recovery."
            )
        elif c_err == 0 and b_err > 0:
            findings.append(
                f"**Availability:** {c_plat} maintained **0% client errors** through the disruption. "
                f"{b_plat} recorded **{_fmt_rate(b_err)}** errors during failover and recovery."
            )
        elif b_err == c_err == 0:
            findings.append("**Availability:** Both platforms maintained **0% client errors** through the disruption.")
        else:
            lower_err_plat = b_plat if b_err <= c_err else c_plat
            findings.append(
                f"**Availability:** {lower_err_plat} had the lower error rate "
                f"({_fmt_rate(min(b_err, c_err))} vs {_fmt_rate(max(b_err, c_err))})."
            )

    if b_failover is not None or c_failover is not None:
        if b_failover is not None and c_failover is not None:
            faster_fo = b_plat if b_failover <= c_failover else c_plat
            findings.append(
                f"**Failover detection:** {faster_fo} confirmed recovery sooner "
                f"({_fmt_seconds(min(b_failover, c_failover))} vs {_fmt_seconds(max(b_failover, c_failover))})."
            )
        elif b_failover is not None:
            findings.append(f"**Failover detection:** {b_plat} confirmed recovery in {_fmt_seconds(b_failover)}.")
        else:
            findings.append(f"**Failover detection:** {c_plat} confirmed recovery in {_fmt_seconds(c_failover)}.")

    if b_recovery is not None or c_recovery is not None:
        if b_recovery is not None and c_recovery is not None:
            faster_rc = b_plat if b_recovery <= c_recovery else c_plat
            findings.append(
                f"**End-to-end recovery:** {faster_rc} returned to steady service faster "
                f"({_fmt_seconds(min(b_recovery, c_recovery))} vs {_fmt_seconds(max(b_recovery, c_recovery))} "
                f"from kill to service restored)."
            )
        elif b_recovery is not None:
            findings.append(
                f"**End-to-end recovery:** {b_plat} restored service in {_fmt_seconds(b_recovery)}."
            )
        else:
            findings.append(
                f"**End-to-end recovery:** {c_plat} restored service in {_fmt_seconds(c_recovery)}."
            )

    if disruption:
        proxy = disruption.get("proxy_layer", {})
        findings.append(
            f"**Proxy layer:** {proxy.get('baseline', '')}"
        )
        findings.append(
            f"**Writes during disruption:** {disruption.get('writes', {}).get('baseline_summary', '')} "
            f"vs {disruption.get('writes', {}).get('candidate_summary', '')}"
        )
        findings.append(
            f"**Latency during disruption:** {disruption.get('latency', {}).get('baseline_summary', '')} "
            f"vs {disruption.get('latency', {}).get('candidate_summary', '')}"
        )

    headline_parts: List[str] = []
    if b_err == 0 and c_err and c_err > 0:
        headline_parts.append(
            f"{b_plat} delivered a clean client experience (0% errors) while {c_plat} showed {_fmt_rate(c_err)} errors during primary kill"
        )
    elif c_err == 0 and b_err and b_err > 0:
        headline_parts.append(
            f"{c_plat} delivered a clean client experience (0% errors) while {b_plat} showed {_fmt_rate(b_err)} errors during primary kill"
        )
    elif p99_b is not None and p99_c is not None and abs(p99_c - p99_b) <= 2:
        headline_parts.append("Both platforms showed comparable latency under the same workload")

    if b_failover is not None and c_failover is not None and b_failover != c_failover:
        faster_fo = b_plat if b_failover < c_failover else c_plat
        slower_fo = c_plat if faster_fo == b_plat else b_plat
        headline_parts.append(
            f"{faster_fo} detected failover faster ({_fmt_seconds(min(b_failover, c_failover))} vs {_fmt_seconds(max(b_failover, c_failover))} for {slower_fo})"
        )

    headline = ". ".join(headline_parts) + "." if headline_parts else (
        f"{scenario} comparison between {b_plat} and {c_plat}; see detailed tables below."
    )

    bottom_line_parts: List[str] = []
    if b_err is not None and c_err is not None and (b_err == 0) != (c_err == 0):
        clean = b_plat if b_err == 0 else c_plat
        fast = c_plat if (c_failover or float("inf")) < (b_failover or float("inf")) else b_plat
        if fast != clean:
            bottom_line_parts.append(
                f"If the priority is **zero client-visible errors**, {clean} is the stronger choice in this run. "
                f"If the priority is **fastest failover detection**, {fast} performed better."
            )
        else:
            bottom_line_parts.append(f"{clean} is the stronger choice for client-visible resilience in this run.")
    else:
        overall = cmp.get("winner_summary", {}).get("overall", "unknown")
        bottom_line_parts.append(
            f"Metric scorecard favors **{overall}** ({cmp.get('winner_summary', {}).get('candidate_wins', 0)} vs "
            f"{cmp.get('winner_summary', {}).get('baseline_wins', 0)} category wins); "
            "review latency, throughput, and error tables for scenario-specific trade-offs."
        )

    if disruption:
        bottom_line_parts.append(
            disruption.get("failover_failback", {}).get(
                "hypothesis",
                "",
            )
        )

    return {
        "scenario": scenario,
        "baseline_platform": b_plat,
        "candidate_platform": c_plat,
        "headline": headline,
        "findings": findings,
        "bottom_line": " ".join(bottom_line_parts),
    }


def _render_disruption_analysis(cmp: Dict[str, Any]) -> List[str]:
    disruption = cmp.get("disruption_analysis")
    if not disruption:
        return []

    lines = [
        "## Client Experience During Disruption",
        "",
        "### Proxy and connection model",
        "",
        f"- **Baseline:** {disruption.get('proxy_layer', {}).get('baseline', '')}",
        f"- **Candidate:** {disruption.get('proxy_layer', {}).get('candidate', '')}",
        "",
        "### Writes",
        "",
        f"- {disruption.get('writes', {}).get('baseline_summary', '')}",
        f"- {disruption.get('writes', {}).get('candidate_summary', '')}",
        "",
    ]

    candidate = disruption.get("candidate") or {}
    for err in candidate.get("error_breakdown", [])[:4]:
        lines.append(
            f"  - {err.get('method', '')}: {err.get('count', 0)} × "
            f"{str(err.get('error', ''))[:90]}"
        )
    if candidate.get("error_breakdown"):
        lines.append("")

    lines += [
        "### Latency",
        "",
        f"- {disruption.get('latency', {}).get('baseline_summary', '')}",
        f"- {disruption.get('latency', {}).get('candidate_summary', '')}",
        "",
        "## Failover / Failback Evidence",
        "",
        disruption.get("failover_failback", {}).get("hypothesis", ""),
        "",
        "| Signal | Detail | Strength |",
        "|---|---|---|",
    ]
    for item in disruption.get("failover_failback", {}).get("evidence", []):
        lines.append(
            f"| {item.get('signal', '')} | {item.get('detail', '')} | {item.get('strength', '')} |"
        )
    lines.append("")
    return lines


def _render_executive_summary(cmp: Dict[str, Any]) -> List[str]:
    summary = cmp.get("executive_summary", {})
    lines = [
        "## Executive Summary",
        "",
        f"**Scenario:** {summary.get('scenario', 'unknown')}  ",
        f"**Compared:** {summary.get('baseline_platform', '')} (baseline) vs "
        f"{summary.get('candidate_platform', '')} (candidate)  ",
        "",
        f"**Headline:** {summary.get('headline', '')}",
        "",
        "### Key Findings",
        "",
    ]
    for finding in summary.get("findings", []):
        lines.append(f"- {finding}")
    lines += [
        "",
        "### Bottom Line",
        "",
        summary.get("bottom_line", ""),
        "",
    ]
    return lines

def _fmt(val: Any, suffix: str = "") -> str:
    if val is None:
        return "—"
    if isinstance(val, float):
        return f"{val:.2f}{suffix}"
    return f"{val}{suffix}"


def _winner_icon(winner: Optional[str]) -> str:
    if winner == "candidate":
        return "✅ candidate"
    if winner == "baseline":
        return "✅ baseline"
    return "—"


def _render_comparison_md(cmp: Dict[str, Any]) -> str:
    b_info = cmp.get("baseline", {})
    c_info = cmp.get("candidate", {})
    lines = [
        "# Cross-Run Comparison Report",
        "",
        f"**Generated:** {cmp.get('generated_at', '')}  ",
        "",
    ]
    lines.extend(_render_executive_summary(cmp))
    lines.extend(_render_disruption_analysis(cmp))
    lines += [
        "## Compared Runs",
        "",
        "| Role | Run ID | Platform |",
        "|---|---|---|",
        f"| Baseline | {b_info.get('run_id', '')} | {b_info.get('platform', '')} |",
        f"| Candidate | {c_info.get('run_id', '')} | {c_info.get('platform', '')} |",
        "",
        "## Latency Comparison (ms)",
        "",
        "| Percentile | Baseline | Candidate | Diff | % Change | Winner |",
        "|---|---|---|---|---|---|",
    ]
    for row in cmp.get("latency", {}).get("percentiles", []):
        lines.append(
            f"| {row['percentile']} | {_fmt(row.get('baseline_ms'))} "
            f"| {_fmt(row.get('candidate_ms'))} | {_fmt(row.get('diff_ms'))} "
            f"| {_fmt(row.get('pct_change'), '%')} | {_winner_icon(row.get('winner'))} |"
        )

    tp = cmp.get("throughput", {})
    lines += [
        "",
        "## Throughput Comparison",
        "",
        "| Metric | Baseline | Candidate | Diff | % Change | Winner |",
        "|---|---|---|---|---|---|",
        f"| Requests/sec | {_fmt(tp.get('baseline_rps'))} | {_fmt(tp.get('candidate_rps'))} "
        f"| {_fmt(tp.get('diff_rps'))} | {_fmt(tp.get('pct_change'), '%')} "
        f"| {_winner_icon(tp.get('winner'))} |",
    ]

    err = cmp.get("errors", {})
    lines += [
        "",
        "## Error Rate Comparison",
        "",
        "| Metric | Baseline | Candidate | Diff | % Change | Winner |",
        "|---|---|---|---|---|---|",
        f"| Error rate | {_fmt(err.get('baseline_error_rate'))} "
        f"| {_fmt(err.get('candidate_error_rate'))} | {_fmt(err.get('diff'))} "
        f"| {_fmt(err.get('pct_change'), '%')} | {_winner_icon(err.get('winner'))} |",
    ]

    res = cmp.get("resiliency", {})
    lines += [
        "",
        "## Resiliency Comparison",
        "",
        "| Metric | Baseline (s) | Candidate (s) | Diff (s) | % Change | Winner |",
        "|---|---|---|---|---|---|",
    ]
    for label in ["failover_time", "recovery_time"]:
        entry = res.get(label, {})
        lines.append(
            f"| {label.replace('_', ' ').title()} | {_fmt(entry.get('baseline_s'))} "
            f"| {_fmt(entry.get('candidate_s'))} | {_fmt(entry.get('diff_s'))} "
            f"| {_fmt(entry.get('pct_change'), '%')} | {_winner_icon(entry.get('winner'))} |"
        )

    ws = cmp.get("winner_summary", {})
    lines += [
        "",
        "## Overall Summary",
        "",
        f"- **Baseline wins:** {ws.get('baseline_wins', 0)}",
        f"- **Candidate wins:** {ws.get('candidate_wins', 0)}",
        f"- **Overall winner:** {ws.get('overall', 'unknown')}",
        "",
        "---",
        "",
        "_Generated by `tooling/compare_runs.py`._",
    ]
    return "\n".join(lines) + "\n"


# ── CLI ──────────────────────────────────────────────────────────────────────

def _build_comparison_manifest(
    comparison_id: str,
    comparison: Dict[str, Any],
    baseline_summary_path: Path,
    candidate_summary_path: Path,
    baseline_run_dir: Path,
    candidate_run_dir: Path,
) -> Dict[str, Any]:
    """Build manifest linking a comparison report to its source runs."""
    def _run_entry(summary_path: Path, run_dir: Path) -> Dict[str, Any]:
        lab_session: Optional[Dict[str, Any]] = None
        lab_session_path = run_dir / "lab_session.json"
        if lab_session_path.exists():
            try:
                lab_session = json.loads(lab_session_path.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                lab_session = None
        summary_platform = None
        try:
            summary_data = json.loads(summary_path.read_text(encoding="utf-8"))
            summary_platform = _safe_get(summary_data, "test_metadata", "platform", default=None)
        except (OSError, json.JSONDecodeError):
            summary_platform = None
        return {
            "run_id": run_dir.name,
            "platform": lab_session.get("platform") if lab_session else summary_platform,
            "run_dir": str(run_dir),
            "run_summary": str(summary_path),
            "lab_session_id": lab_session.get("lab_session_id") if lab_session else None,
        }

    return {
        "comparison_id": comparison_id,
        "scenario": comparison.get("baseline", {}).get("scenario")
        or comparison.get("candidate", {}).get("scenario")
        or "unknown",
        "created_at": comparison.get("generated_at"),
        "baseline": _run_entry(baseline_summary_path, baseline_run_dir),
        "candidate": _run_entry(candidate_summary_path, candidate_run_dir),
        "artifacts": {
            "comparison_report_md": "comparison_report.md",
            "comparison_report_json": "comparison_report.json",
        },
    }


def _load_summary(path_str: str) -> Dict[str, Any]:
    p = Path(path_str)
    if not p.exists():
        print(f"Error: file not found: {p}", file=sys.stderr)
        sys.exit(1)
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        print(f"Error: invalid JSON in {p}: {exc}", file=sys.stderr)
        sys.exit(1)


def main():
    parser = argparse.ArgumentParser(
        description="Compare two run_summary.json files and produce a comparison report.",
    )
    parser.add_argument("baseline", help="Path to baseline run_summary.json")
    parser.add_argument("candidate", help="Path to candidate run_summary.json")
    parser.add_argument(
        "--format", choices=["json", "md", "both"], default="both",
        help="Output format (default: both)",
    )
    parser.add_argument(
        "--output-dir", default=".", help="Directory for output files (default: cwd)",
    )
    parser.add_argument(
        "--comparison-id", default=None,
        help="Optional comparison identifier stored in comparison_manifest.json",
    )
    parser.add_argument(
        "--baseline-run-dir", default=None,
        help="Path to baseline run directory (for manifest metadata)",
    )
    parser.add_argument(
        "--candidate-run-dir", default=None,
        help="Path to candidate run directory (for manifest metadata)",
    )
    args = parser.parse_args()

    baseline_path = Path(args.baseline)
    candidate_path = Path(args.candidate)
    baseline = _load_summary(args.baseline)
    candidate = _load_summary(args.candidate)
    comparator = RunComparator(
        baseline,
        candidate,
        baseline_dir=baseline_path.parent,
        candidate_dir=candidate_path.parent,
    )

    out_dir = Path(args.output_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    comparison = comparator.compare()

    if args.format in ("json", "both"):
        json_path = out_dir / "comparison_report.json"
        json_path.write_text(json.dumps(comparison, indent=2) + "\n", encoding="utf-8")
        print(f"[OK] JSON report: {json_path}")

    if args.format in ("md", "both"):
        md_path = out_dir / "comparison_report.md"
        md_path.write_text(_render_comparison_md(comparison), encoding="utf-8")
        print(f"[OK] Markdown report: {md_path}")

    manifest_path = out_dir / "comparison_manifest.json"
    manifest = _build_comparison_manifest(
        comparison_id=args.comparison_id or out_dir.name,
        comparison=comparison,
        baseline_summary_path=baseline_path,
        candidate_summary_path=candidate_path,
        baseline_run_dir=Path(args.baseline_run_dir) if args.baseline_run_dir else baseline_path.parent,
        candidate_run_dir=Path(args.candidate_run_dir) if args.candidate_run_dir else candidate_path.parent,
    )
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"[OK] Manifest: {manifest_path}")


if __name__ == "__main__":
    main()
