# Primary-kill comparison archives

Each comparison run is stored in its own timestamped directory:

```
results/comparisons/
  primary_kill_20260615_171756/
    comparison_manifest.json   # links to the paired RE + OSS run directories
    comparison_report.md
    comparison_report.json
  latest -> primary_kill_20260615_171756
```

Individual scenario runs remain under `results/02_primary_kill_k8s-re_<timestamp>/` and
`results/02_primary_kill_k8s-oss_<timestamp>/`. When produced via `make k8s-primary-kill-lab`,
each run also contains `lab_session.json` with the shared session ID.

## Commands

```bash
# Run both scenarios and archive one comparison (recommended)
make k8s-primary-kill-lab

# Custom session name (useful for multiple runs on the same day)
LAB_SESSION_ID=primary_kill_lab_v2 make k8s-primary-kill-lab

# Compare specific runs or re-compare a session
LAB_SESSION_ID=primary_kill_20260615_171756 make k8s-compare-primary-kill
RE_RUN_DIR=results/02_primary_kill_k8s-re_... OSS_RUN_DIR=results/02_primary_kill_k8s-oss_... make k8s-compare-primary-kill

# List archived comparisons
make k8s-list-comparisons
```

The repo root `comparison_report.md` is a copy of the most recent comparison for quick access.
