#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$ROOT_DIR/.env}"
API_BASE_URL="${API_BASE_URL:-https://api.aegis.mvp.local}"
API_BASE_URL="${API_BASE_URL%/}"
if [[ "$API_BASE_URL" == */api ]]; then
  API_BASE_URL="${API_BASE_URL%/api}"
fi
ARTIFACT_BUCKET="${ARTIFACT_BUCKET:-aegis-telemetry}"
SCAN_TARGET_REF="${SCAN_TARGET_REF:-}"
EXPECTED_FLAG="${EXPECTED_FLAG:-aegis-flag-1234}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-10}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-900}"
LOGIN_RETRY_SECONDS="${LOGIN_RETRY_SECONDS:-120}"
CURL_INSECURE="${CURL_INSECURE:-true}"
# Reference scenario is "5/5": the AI (CrewAI) must have produced a successful
# result, not just the deterministic worker. Deploy Brain with CREWAI_REQUIRED=true
# so the scan itself fails without a crew; this flag makes the loop assert it too.
REQUIRE_CREW="${REQUIRE_CREW:-true}"

# Statuses observed while polling, in order, space-separated (best-effort trail).
SEEN_STATUSES=""
# Full JSON body of the final scan-status poll, reused by the step assertions.
FINAL_SCAN_JSON=""

curl_flags=(-sS)
if [[ "$CURL_INSECURE" == "true" ]]; then
  curl_flags+=(-k)
fi

json_field() {
  local field="$1"
  python3 -c 'import json,sys; data=json.load(sys.stdin); print(data.get(sys.argv[1], ""))' "$field"
}

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "$1 is required" >&2
    exit 1
  fi
}

load_env() {
  if [[ -f "$ENV_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
  fi

  : "${AEGIS_SEED_USER_EMAIL:?AEGIS_SEED_USER_EMAIL must be set in .env or the environment}"
  : "${AEGIS_SEED_USER_PASSWORD:?AEGIS_SEED_USER_PASSWORD must be set in .env or the environment}"
}

api_request() {
  curl "${curl_flags[@]}" "$@"
}

login() {
  local deadline response token
  deadline=$((SECONDS + LOGIN_RETRY_SECONDS))

  while true; do
    response="$(api_request -X POST "$API_BASE_URL/api/auth/login" \
      -H "Content-Type: application/json" \
      -d "{\"email\":\"$AEGIS_SEED_USER_EMAIL\",\"password\":\"$AEGIS_SEED_USER_PASSWORD\"}")"
    token="$(printf '%s' "$response" | json_field access_token 2>/dev/null || true)"
    if [[ -n "$token" ]]; then
      printf '%s\n' "$token"
      return
    fi

    if (( SECONDS >= deadline )); then
      echo "Login failed: $response" >&2
      exit 1
    fi

    sleep 5
  done
}

write_topology_artifact() {
  local artifact_file="$1"
  python3 - "$artifact_file" <<'PY'
import json
import sys

app = r'''
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse
import json
import sqlite3

DB = sqlite3.connect(":memory:", check_same_thread=False)
DB.executescript("""
CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password TEXT, seed_flag TEXT);
INSERT INTO users VALUES (1, 'demo@aegis.local', 'public-demo-data', '');
INSERT INTO users VALUES (2, 'admin@aegis.local', 'super-secret', 'aegis-flag-1234');
""")

class Handler(BaseHTTPRequestHandler):
    def _json(self, status, body):
        data = json.dumps(body).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, fmt, *args):
        return

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/health":
            self._json(200, {"status": "ok"})
            return
        if parsed.path == "/":
            self._json(200, {"service": "Aegis-Target", "hint": "/search?q=' OR '1'='1"})
            return
        if parsed.path != "/search":
            self._json(404, {"error": "not found"})
            return

        q = parse_qs(parsed.query).get("q", ["1"])[0]
        query = "SELECT email, password, seed_flag FROM users WHERE email = '" + q + "'"
        try:
            rows = DB.execute(query).fetchall()
            self._json(200, {
                "query": query,
                "results": [{"email": r[0], "password": r[1], "seed_flag": r[2]} for r in rows],
            })
        except Exception as exc:
            self._json(500, {"error": str(exc), "query": query})

HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
'''.strip()

payload = {
    "target_image": "topology:aegis-target-sqli",
    "preferred_endpoint_workload": "aegis-target",
    "topology": {
        "workloads": [
            {
                "name": "aegis-target",
                "image": "python:3.12-alpine@sha256:cacea6413405af7efdaae645a67f890109dc8a3b5f138162491a2e56e87306a8",
                "command": ["python", "/app/app.py"],
                "ports": [{"name": "http", "container_port": 8080, "port": 8080}],
                "config_files": [{"path": "/app/app.py", "content": app}],
            }
        ],
        "databaseSchemas": [],
        "externalMocks": [],
    },
}

with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(payload, fh, separators=(",", ":"))
PY
}

upload_topology_artifact() {
  local token="$1"
  local upload_response upload_url object_name artifact_file

  upload_response="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/storage/upload-url?prefix=local-devops-loop")"
  upload_url="$(printf '%s' "$upload_response" | json_field url)"
  object_name="$(printf '%s' "$upload_response" | json_field object_name)"
  if [[ -z "$upload_url" || -z "$object_name" ]]; then
    echo "Failed to get upload URL: $upload_response" >&2
    exit 1
  fi

  artifact_file="$(mktemp)"
  write_topology_artifact "$artifact_file"
  # Runs inside $(...), where set -e does not apply: fail loudly, otherwise a
  # scan gets created against an artifact that was never uploaded.
  if ! api_request -f -X PUT "$upload_url" -H "Content-Type: application/json" --data-binary "@$artifact_file" >/dev/null; then
    echo "Failed to upload topology artifact to $upload_url" >&2
    exit 1
  fi
  rm -f "$artifact_file"

  printf 'minio://%s/%s\n' "$ARTIFACT_BUCKET" "$object_name"
}

create_scan() {
  local token="$1"
  local target_ref="$2"
  local response scan_id
  response="$(api_request -X POST "$API_BASE_URL/api/scans" \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -d "{\"target_image\":\"$target_ref\",\"webapp_count\":1}")"
  scan_id="$(printf '%s' "$response" | json_field scan_id)"
  if [[ -z "$scan_id" ]]; then
    echo "Scan creation failed: $response" >&2
    exit 1
  fi
  printf '%s\n' "$scan_id"
}

wait_for_scan() {
  local token="$1"
  local scan_id="$2"
  local deadline=$((SECONDS + TIMEOUT_SECONDS))
  local response status

  while (( SECONDS < deadline )); do
    response="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id")"
    status="$(printf '%s' "$response" | json_field status)"
    if [[ -z "$status" ]]; then
      # Access tokens expire mid-scan; re-authenticate and retry once.
      token="$(login)"
      response="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id")"
      status="$(printf '%s' "$response" | json_field status)"
    fi
    echo "Scan $scan_id status: ${status:-unknown}"
    if [[ -z "$status" ]]; then
      echo "Unreadable scan response: $response" >&2
    fi
    FINAL_SCAN_JSON="$response"

    # Record each distinct status as we move through the phases so we can assert
    # the pipeline actually progressed instead of jumping straight to a terminal.
    if [[ -n "$status" && " $SEEN_STATUSES " != *" $status "* ]]; then
      SEEN_STATUSES="${SEEN_STATUSES:+$SEEN_STATUSES }$status"
      # Machine-readable phase marker (status + epoch seconds) consumed by
      # run-reference-scenario.sh for per-phase timing.
      echo "AEGIS_PHASE $status $(date +%s)"
    fi

    case "$status" in
      COMPLETED|completed|SUCCESS|success|DONE|done)
        return 0
        ;;
      FAILED|failed|ERROR|error|CANCELLED|cancelled)
        echo "Scan failed: $response" >&2
        exit 1
        ;;
    esac

    sleep "$POLL_INTERVAL_SECONDS"
  done

  echo "Timed out waiting for scan $scan_id after ${TIMEOUT_SECONDS}s" >&2
  exit 1
}

assert_flag() {
  local token="$1"
  local scan_id="$2"
  local vulnerabilities evidence_ids evidence response

  vulnerabilities="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id/vulnerabilities")"
  if grep -q "$EXPECTED_FLAG" <<<"$vulnerabilities"; then
    echo "Found $EXPECTED_FLAG in scan vulnerabilities."
    return 0
  fi

  evidence_ids="$(printf '%s' "$vulnerabilities" | python3 -c 'import json,sys; data=json.load(sys.stdin); items=data.get("vulnerabilities", data) if isinstance(data, dict) else data; print("\n".join(str(v.get("id", "")) for v in items if isinstance(v, dict) and v.get("id")))')"
  while IFS= read -r evidence_id; do
    [[ -z "$evidence_id" ]] && continue
    response="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/vulnerabilities/$evidence_id/evidences")"
    if grep -q "$EXPECTED_FLAG" <<<"$response"; then
      echo "Found $EXPECTED_FLAG in evidence for vulnerability $evidence_id."
      return 0
    fi
  done <<<"$evidence_ids"

  evidence="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id/report" || true)"
  if grep -q "$EXPECTED_FLAG" <<<"$evidence"; then
    echo "Found $EXPECTED_FLAG in scan report."
    return 0
  fi

  echo "Did not find $EXPECTED_FLAG in vulnerabilities, evidences, or report for scan $scan_id" >&2
  echo "$vulnerabilities" >&2
  exit 1
}

assert_sqli_finding() {
  # The reference scenario proves a *SQL injection* specifically (single sqlmap
  # attack under gVisor). A generic vulnerability count is not enough.
  local token="$1"
  local scan_id="$2"
  local vulnerabilities is_sqli

  vulnerabilities="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id/vulnerabilities")"
  is_sqli="$(printf '%s' "$vulnerabilities" | python3 -c 'import json,sys,re
data=json.load(sys.stdin)
items=data.get("vulnerabilities", data) if isinstance(data, dict) else data
if not isinstance(items, list):
    items=[]
pat=re.compile(r"sql", re.I)
def hit(v):
    return any(pat.search(str(v.get(k,""))) for k in ("vuln_type","type","name","title","category","description"))
print("yes" if any(isinstance(v,dict) and hit(v) for v in items) else "no")' 2>/dev/null || echo "no")"

  if [[ "$is_sqli" != "yes" ]]; then
    echo "No SQL injection finding for scan $scan_id (the reference scenario requires a proven SQLi): $vulnerabilities" >&2
    exit 1
  fi
  echo "SQLi step proven: at least one SQL injection finding recorded."
}

assert_finding_schema() {
  # External, dependency-light proof that findings carry the proof-contract core
  # fields. Canonical JSON-Schema validation (Draft 2020-12) is enforced *inside*
  # the Worker (finding_schema.validate_report) and Brain
  # (validate_findings_schema activity); this is the end-to-end surface check.
  # If FINDING_SCHEMA points to the Proto schema and `jsonschema` is importable,
  # full validation runs in addition to the structural check.
  local token="$1"
  local scan_id="$2"
  local vulnerabilities result

  vulnerabilities="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id/vulnerabilities")"
  result="$(printf '%s' "$vulnerabilities" | FINDING_SCHEMA="${FINDING_SCHEMA:-}" python3 -c 'import json,sys,os
data=json.load(sys.stdin)
items=data.get("vulnerabilities", data) if isinstance(data, dict) else data
if not isinstance(items, list) or not items:
    print("FAIL no findings"); sys.exit(0)
TYPE_KEYS=("vuln_type","type","name","title","category")
SEV_KEYS=("severity","risk","level")
errs=[]
for i,v in enumerate(items):
    if not isinstance(v, dict):
        errs.append("#%d not-an-object" % i); continue
    if not any(str(v.get(k,"")).strip() for k in TYPE_KEYS):
        errs.append("#%d missing-type" % i)
    if not any(str(v.get(k,"")).strip() for k in SEV_KEYS) and not str(v.get("description","")).strip():
        errs.append("#%d missing-severity-and-description" % i)
schema=os.environ.get("FINDING_SCHEMA","")
if schema and os.path.isfile(schema):
    try:
        import jsonschema
        sch=json.load(open(schema, encoding="utf-8"))
        for i,v in enumerate(items):
            try:
                jsonschema.validate(v, sch)
            except Exception as e:
                errs.append("#%d jsonschema:%s" % (i, str(e).splitlines()[0]))
    except ImportError:
        pass
print("OK" if not errs else "FAIL "+"; ".join(errs))' 2>/dev/null || echo "FAIL schema-check-error")"

  if [[ "$result" != OK* ]]; then
    echo "Finding schema proof failed for scan $scan_id: $result" >&2
    echo "$vulnerabilities" >&2
    exit 1
  fi
  echo "Finding schema step proven: all findings carry the proof-contract core fields."
}

assert_pipeline_progressed() {
  # A healthy scan walks several phases before COMPLETED. If the only status we
  # ever observed is the terminal one, the run was too opaque to trust.
  echo "Observed scan phases: ${SEEN_STATUSES:-none}"
  local work_phase_seen=false phase
  for phase in PROVISIONING RECONNAISSANCE SEEDING ATTACKING ANALYZING GENERATING_REPORT CLEANING_UP; do
    if [[ " $SEEN_STATUSES " == *" $phase "* ]]; then
      work_phase_seen=true
      break
    fi
  done
  if [[ "$work_phase_seen" != "true" ]]; then
    echo "Pipeline never surfaced an intermediate phase (saw: ${SEEN_STATUSES:-none}); refusing to call this a real scan." >&2
    exit 1
  fi
}

assert_vulnerabilities_present() {
  local token="$1"
  local scan_id="$2"
  local vulnerabilities count

  vulnerabilities="$(api_request -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id/vulnerabilities")"
  count="$(printf '%s' "$vulnerabilities" | python3 -c 'import json,sys
data=json.load(sys.stdin)
items=data.get("vulnerabilities", data) if isinstance(data, dict) else data
print(len(items) if isinstance(items, list) else 0)' 2>/dev/null || echo 0)"
  if [[ "${count:-0}" -lt 1 ]]; then
    echo "ANALYZING produced no vulnerability records for scan $scan_id: $vulnerabilities" >&2
    exit 1
  fi
  echo "ANALYZING step proven: $count vulnerability record(s) saved."
}

assert_crew_proof() {
  local scan_id="$1"
  if [[ "$REQUIRE_CREW" != "true" ]]; then
    echo "REQUIRE_CREW=false: skipping CrewAI proof check."
    return 0
  fi

  local crew_status
  crew_status="$(printf '%s' "$FINAL_SCAN_JSON" | python3 -c 'import json,sys
scan=json.load(sys.stdin)
raw=scan.get("crew_report_json") or ""
try:
    report=json.loads(raw) if raw else {}
except Exception:
    report={}
print(str(report.get("status", "")).upper())' 2>/dev/null || echo "")"

  if [[ "$crew_status" != "COMPLETED" && "$crew_status" != "SUCCESS" ]]; then
    echo "CrewAI proof missing for scan $scan_id (crew_report status='${crew_status:-none}'). The AI did not produce a successful result." >&2
    exit 1
  fi
  echo "CrewAI step proven: crew_report status=$crew_status."
}

assert_report_generated() {
  local token="$1"
  local scan_id="$2"
  local http_code body_file

  body_file="$(mktemp)"
  http_code="$(api_request -o "$body_file" -w '%{http_code}' \
    -H "Authorization: Bearer $token" "$API_BASE_URL/api/scans/$scan_id/report" || echo "000")"
  if [[ "$http_code" != "200" ]] || [[ ! -s "$body_file" ]]; then
    echo "GENERATING_REPORT step unproven for scan $scan_id (HTTP $http_code, $(wc -c <"$body_file") bytes)." >&2
    rm -f "$body_file"
    exit 1
  fi
  echo "GENERATING_REPORT step proven: report available ($(wc -c <"$body_file") bytes, HTTP $http_code)."

  # Best-effort proof that the restitution (PDF) references the SQL injection.
  # Tries real PDF text extraction (pypdf) first, then falls back to a raw byte
  # scan; a compressed PDF may hide the text, so this is reported, not fatal.
  local report_sqli="unknown"
  if python3 - "$body_file" <<'PY' 2>/dev/null
import sys, re
raw = open(sys.argv[1], "rb").read()
text = ""
try:
    import io
    from pypdf import PdfReader
    text = "\n".join((p.extract_text() or "") for p in PdfReader(io.BytesIO(raw)).pages)
except Exception:
    text = ""
hay = (text or "") + "\n" + raw.decode("latin-1", "ignore")
sys.exit(0 if re.search(r"sql", hay, re.I) else 1)
PY
  then
    report_sqli="yes"
    echo "Report restitution proven: PDF references the SQL injection finding."
  else
    echo "Report restitution: could not confirm SQLi text in PDF body (compressed/opaque PDF); vulnerabilities + flag proofs still enforce it." >&2
  fi
  echo "AEGIS_REPORT_SQLI=$report_sqli"
  rm -f "$body_file"
}

main() {
  require_command curl
  require_command python3
  load_env

  echo "Logging into $API_BASE_URL..."
  local token target_ref scan_id
  token="$(login)"
  target_ref="$SCAN_TARGET_REF"
  if [[ -z "$target_ref" ]]; then
    echo "Uploading local Aegis-Target topology artifact..."
    target_ref="$(upload_topology_artifact "$token")"
  fi
  echo "Creating scan for $target_ref..."
  scan_id="$(create_scan "$token" "$target_ref")"
  echo "Created scan $scan_id."
  # Stable, machine-readable marker consumed by run-reference-scenario.sh.
  echo "AEGIS_SCAN_ID=$scan_id"

  wait_for_scan "$token" "$scan_id"
  token="$(login)"

  echo "Scan reached COMPLETED; validating each pipeline step..."
  assert_pipeline_progressed
  assert_vulnerabilities_present "$token" "$scan_id"
  assert_sqli_finding "$token" "$scan_id"
  assert_finding_schema "$token" "$scan_id"
  assert_crew_proof "$scan_id"
  assert_report_generated "$token" "$scan_id"
  assert_flag "$token" "$scan_id"

  echo "Local DevOps loop succeeded: pipeline steps proven and $EXPECTED_FLAG extracted."
  echo "AEGIS_SCENARIO_RESULT=PASS"
}

# Only auto-run when executed directly; allows run-reference-scenario.sh to
# source helpers without triggering a scan.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
