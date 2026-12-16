#!/usr/bin/env bash
# Aegis AI — Reference scenario 5/5 runner.
#
# Runs the MVP SQLi reference scenario (scripts/e2e-local-loop.sh) N times with
# NO manual intervention and proves, for every run:
#   - the full pipeline progressed through its phases to COMPLETED;
#   - a SQL injection finding was recorded (single sqlmap attack under gVisor);
#   - findings carry the proof-contract core fields (schema surface check);
#   - CrewAI produced a successful result (when REQUIRE_CREW=true);
#   - the report (PDF) is served and references the SQLi;
#   - the seed flag (aegis-flag-1234) was extracted;
#   - teardown left NO orphaned aegis-war-room-* namespace.
#
# It records per-step / per-phase timing, writes a machine report (JSON) and a
# human report (Markdown), and exits non-zero unless ALL runs passed with no
# orphans. The exact same script proves 5/5 or 50/50 — just change RUNS.
#
# Usage:
#   scripts/run-reference-scenario.sh            # 5 runs (default)
#   scripts/run-reference-scenario.sh 50         # 50 runs
#   RUNS=10 scripts/run-reference-scenario.sh
#
# Key env overrides (plus everything e2e-local-loop.sh honours — API_BASE_URL,
# REQUIRE_CREW, EXPECTED_FLAG, TIMEOUT_SECONDS, SCAN_TARGET_REF, ...):
#   RUNS                  Number of iterations                 (default: 5)
#   OUT_DIR               Report output directory              (default: reports/reference-scenario)
#   WAR_ROOM_PREFIX       Sandbox namespace prefix to scan     (default: aegis-war-room-)
#   AEGIS_ALLOWED_CONTEXT kubectl context guard for orphan check(default: unset → warn only)
#   SKIP_ORPHAN_CHECK     Set to "true" to skip the kubectl orphan check
#   FINDING_SCHEMA        Path to finding.schema.json for full jsonschema check
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Overridable so the runner can be smoke-tested against a stub scenario script.
E2E_SCRIPT="${E2E_SCRIPT:-$ROOT_DIR/scripts/e2e-local-loop.sh}"

RUNS="${RUNS:-${1:-5}}"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/reports/reference-scenario}"
RUN_DIR="$OUT_DIR/$TIMESTAMP"
WAR_ROOM_PREFIX="${WAR_ROOM_PREFIX:-aegis-war-room-}"
SKIP_ORPHAN_CHECK="${SKIP_ORPHAN_CHECK:-false}"

if ! [[ "$RUNS" =~ ^[0-9]+$ ]] || [[ "$RUNS" -lt 1 ]]; then
  echo "RUNS must be a positive integer (got: '$RUNS')" >&2
  exit 2
fi

require_command() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing required command: $1" >&2; exit 127; }
}
require_command bash
require_command python3
[[ -f "$E2E_SCRIPT" ]] || { echo "Cannot find $E2E_SCRIPT" >&2; exit 1; }

mkdir -p "$RUN_DIR"
RESULTS_JSONL="$RUN_DIR/runs.jsonl"
: > "$RESULTS_JSONL"

# ── orphan check (read-only; reuses test-teardown.sh's war-room listing idea) ──
KUBECTL_OK=false
if [[ "$SKIP_ORPHAN_CHECK" != "true" ]] && command -v kubectl >/dev/null 2>&1; then
  ctx="$(kubectl config current-context 2>/dev/null || echo "")"
  if [[ -n "${AEGIS_ALLOWED_CONTEXT:-}" && "$ctx" != "${AEGIS_ALLOWED_CONTEXT:-}" ]]; then
    echo "WARNING: kubectl context '$ctx' != AEGIS_ALLOWED_CONTEXT='$AEGIS_ALLOWED_CONTEXT' — skipping orphan check." >&2
  elif kubectl get namespaces -o name >/dev/null 2>&1; then
    KUBECTL_OK=true
  else
    echo "WARNING: kubectl present but cluster unreachable — skipping orphan check." >&2
  fi
fi

# Echoes residual (non-test) war-room namespaces, one per line.
list_orphan_namespaces() {
  kubectl get namespaces -o name 2>/dev/null \
    | grep "namespace/${WAR_ROOM_PREFIX}" \
    | sed 's|namespace/||' \
    | grep -v "^${WAR_ROOM_PREFIX}test-" || true
}

echo "=============================================================="
echo " Aegis reference scenario runner"
echo "   runs           : $RUNS"
echo "   e2e script     : $E2E_SCRIPT"
echo "   orphan check   : $([[ "$KUBECTL_OK" == true ]] && echo "enabled (ctx=$(kubectl config current-context 2>/dev/null))" || echo "DISABLED")"
echo "   output         : $RUN_DIR"
echo "=============================================================="

overall_rc=0

for ((i = 1; i <= RUNS; i++)); do
  echo ""
  echo "---- run $i / $RUNS ----"
  log_file="$RUN_DIR/run-${i}.log"
  start_epoch="$(date +%s)"

  run_rc=0
  # e2e-local-loop.sh exits non-zero on any unproven step; capture without
  # aborting the whole harness so we can record and continue.
  bash "$E2E_SCRIPT" >"$log_file" 2>&1 || run_rc=$?
  end_epoch="$(date +%s)"

  scan_id="$(grep -m1 '^AEGIS_SCAN_ID=' "$log_file" 2>/dev/null | cut -d= -f2- || true)"

  # ── orphan check for this run ────────────────────────────────────────────
  orphan_checked=false
  orphan_residual=0
  orphan_list=""
  if [[ "$KUBECTL_OK" == true ]]; then
    orphan_checked=true
    # Give teardown a brief grace window to finish namespace deletion.
    for _w in 1 2 3 4 5 6; do
      orphan_list="$(list_orphan_namespaces)"
      if [[ -n "$scan_id" ]] && grep -q "^${WAR_ROOM_PREFIX}${scan_id}$" <<<"$orphan_list"; then
        sleep 5
        continue
      fi
      break
    done
    if [[ -n "$orphan_list" ]]; then
      orphan_residual="$(grep -c . <<<"$orphan_list" || echo 0)"
    fi
  fi

  if [[ "$run_rc" -eq 0 ]]; then
    echo "run $i: scenario PASS (scan=${scan_id:-unknown}, $((end_epoch - start_epoch))s)"
  else
    echo "run $i: scenario FAIL (exit $run_rc) — see $log_file" >&2
    overall_rc=1
  fi
  if [[ "$orphan_checked" == true && "$orphan_residual" -gt 0 ]]; then
    echo "run $i: ORPHANS — $orphan_residual residual ${WAR_ROOM_PREFIX}* namespace(s):" >&2
    echo "$orphan_list" | sed 's/^/        - /' >&2
    overall_rc=1
  fi

  # ── append a structured record (python owns the JSON + phase timing) ─────
  RUN_IDX="$i" SCAN_ID="$scan_id" RUN_RC="$run_rc" \
  START_EPOCH="$start_epoch" END_EPOCH="$end_epoch" LOG_FILE="$log_file" \
  ORPHAN_CHECKED="$orphan_checked" ORPHAN_RESIDUAL="$orphan_residual" \
  ORPHAN_LIST="$orphan_list" \
  python3 - >>"$RESULTS_JSONL" <<'PY'
import json, os, re

log = open(os.environ["LOG_FILE"], encoding="utf-8", errors="replace").read()

phases = []
for m in re.finditer(r"^AEGIS_PHASE (\S+) (\d+)$", log, re.M):
    phases.append([m.group(1), int(m.group(2))])

# Per-phase duration = gap to the next phase marker; last phase runs to end.
end_epoch = int(os.environ["END_EPOCH"])
phase_timing = []
for idx, (name, ts) in enumerate(phases):
    nxt = phases[idx + 1][1] if idx + 1 < len(phases) else end_epoch
    phase_timing.append({"phase": name, "epoch": ts, "duration_s": max(0, nxt - ts)})

report_sqli = "unknown"
m = re.search(r"^AEGIS_REPORT_SQLI=(\w+)$", log, re.M)
if m:
    report_sqli = m.group(1)

rc = int(os.environ["RUN_RC"])
orphan_checked = os.environ["ORPHAN_CHECKED"] == "true"
orphan_residual = int(os.environ["ORPHAN_RESIDUAL"] or 0)
orphan_list = [n for n in os.environ.get("ORPHAN_LIST", "").splitlines() if n.strip()]
start_epoch = int(os.environ["START_EPOCH"])

passed = rc == 0 and not (orphan_checked and orphan_residual > 0)

rec = {
    "run": int(os.environ["RUN_IDX"]),
    "scan_id": os.environ.get("SCAN_ID") or None,
    "exit_code": rc,
    "scenario_result": "PASS" if rc == 0 else "FAIL",
    "passed": passed,
    "duration_s": end_epoch - start_epoch,
    "phases_seen": [p[0] for p in phases],
    "phase_timing": phase_timing,
    "report_sqli": report_sqli,
    "orphan": {
        "checked": orphan_checked,
        "residual": orphan_residual,
        "namespaces": orphan_list,
    },
    "log": os.path.basename(os.environ["LOG_FILE"]),
}
print(json.dumps(rec))
PY
done

# ── aggregate → report.json + report.md ──────────────────────────────────────
REPORT_JSON="$RUN_DIR/report.json"
REPORT_MD="$RUN_DIR/report.md"

RUNS="$RUNS" TIMESTAMP="$TIMESTAMP" RESULTS_JSONL="$RESULTS_JSONL" \
REPORT_JSON="$REPORT_JSON" REPORT_MD="$REPORT_MD" \
API_BASE_URL="${API_BASE_URL:-}" REQUIRE_CREW="${REQUIRE_CREW:-true}" \
EXPECTED_FLAG="${EXPECTED_FLAG:-aegis-flag-1234}" \
ORPHAN_ENABLED="$KUBECTL_OK" \
python3 - <<'PY'
import json, os

runs = []
with open(os.environ["RESULTS_JSONL"], encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if line:
            runs.append(json.loads(line))

total = int(os.environ["RUNS"])
passed = sum(1 for r in runs if r.get("passed"))
all_pass = passed == total and len(runs) == total

summary = {
    "timestamp": os.environ["TIMESTAMP"],
    "api_base_url": os.environ.get("API_BASE_URL") or None,
    "require_crew": os.environ.get("REQUIRE_CREW") == "true",
    "expected_flag": os.environ.get("EXPECTED_FLAG"),
    "orphan_check_enabled": os.environ.get("ORPHAN_ENABLED") == "true",
    "runs_total": total,
    "runs_recorded": len(runs),
    "runs_passed": passed,
    "success": all_pass,
    "runs": runs,
}

with open(os.environ["REPORT_JSON"], "w", encoding="utf-8") as fh:
    json.dump(summary, fh, indent=2)
    fh.write("\n")

def fmt_dur(s):
    s = int(s)
    return f"{s // 60}m{s % 60:02d}s" if s >= 60 else f"{s}s"

lines = []
verdict = "✅ SUCCESS" if all_pass else "❌ FAILURE"
lines.append(f"# Reference scenario report — {verdict} ({passed}/{total})")
lines.append("")
lines.append(f"- Date : `{summary['timestamp']}`")
lines.append(f"- API  : `{summary['api_base_url'] or '(e2e default)'}`")
lines.append(f"- CrewAI required : `{summary['require_crew']}`")
lines.append(f"- Expected flag   : `{summary['expected_flag']}`")
lines.append(f"- Orphan check    : `{'enabled' if summary['orphan_check_enabled'] else 'disabled'}`")
lines.append("")
lines.append("## Pass criteria")
lines.append("")
lines.append("A run passes only if `e2e-local-loop.sh` proved every step "
             "(pipeline progression, SQLi finding, finding schema, CrewAI, "
             "report/PDF, flag) **and** left no orphaned sandbox namespace.")
lines.append("")
lines.append("## Runs")
lines.append("")
lines.append("| Run | Result | Duration | Phases seen | Report SQLi | Orphans | Scan |")
lines.append("| --- | --- | --- | --- | --- | --- | --- |")
for r in runs:
    orphan = r.get("orphan", {})
    if not orphan.get("checked"):
        orphan_cell = "n/a"
    elif orphan.get("residual", 0) > 0:
        orphan_cell = f"⚠️ {orphan['residual']}"
    else:
        orphan_cell = "0"
    result = "✅ PASS" if r.get("passed") else "❌ FAIL"
    phases = ", ".join(r.get("phases_seen") or []) or "—"
    lines.append(
        f"| {r['run']} | {result} | {fmt_dur(r.get('duration_s', 0))} | "
        f"{phases} | {r.get('report_sqli', 'unknown')} | {orphan_cell} | "
        f"`{(r.get('scan_id') or 'unknown')[:8]}` |"
    )
lines.append("")

# Per-phase timing detail (first run as representative, all runs listed).
lines.append("## Per-phase timing (seconds)")
lines.append("")
for r in runs:
    pt = r.get("phase_timing") or []
    if not pt:
        continue
    detail = ", ".join(f"{p['phase']}={p['duration_s']}" for p in pt)
    lines.append(f"- Run {r['run']}: {detail}")
lines.append("")

if not all_pass:
    lines.append("## Failures")
    lines.append("")
    for r in runs:
        if r.get("passed"):
            continue
        reason = []
        if r.get("exit_code", 0) != 0:
            reason.append(f"scenario exit {r['exit_code']}")
        orphan = r.get("orphan", {})
        if orphan.get("checked") and orphan.get("residual", 0) > 0:
            reason.append(f"{orphan['residual']} orphan namespace(s): {', '.join(orphan.get('namespaces', []))}")
        lines.append(f"- Run {r['run']}: {'; '.join(reason) or 'unknown'} (log: `{r.get('log')}`)")
    lines.append("")

with open(os.environ["REPORT_MD"], "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines))

print(f"{passed}/{total} runs passed.")
PY

echo ""
echo "=============================================================="
echo "Reports:"
echo "  JSON     : $REPORT_JSON"
echo "  Markdown : $REPORT_MD"
echo "  Logs     : $RUN_DIR/run-*.log"
echo "=============================================================="

if [[ "$overall_rc" -ne 0 ]]; then
  echo "RESULT: FAILURE — not all runs passed cleanly (see report)." >&2
  exit 1
fi
echo "RESULT: SUCCESS — $RUNS/$RUNS runs passed with no orphans."
