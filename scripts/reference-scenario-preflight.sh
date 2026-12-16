#!/usr/bin/env bash
# Aegis AI — reference scenario preflight.
#
# Checks every prerequisite the 5/5 reference run needs and reports exactly what
# is missing, so "launch" becomes a single gated command. Exits non-zero if any
# hard prerequisite is absent (soft warnings do not fail).
#
# Usage:
#   scripts/reference-scenario-preflight.sh
#
# Env overrides:
#   NAMESPACE   MVP namespace to inspect        (default: aegis-system)
#   SERVICE     API gateway service name        (default: api-gateway-mvp)
#   ENV_FILE    Path to the .env                 (default: <repo>/.env)
#   GVISOR_RUNTIMECLASS  Expected RuntimeClass  (default: gvisor)
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-aegis-system}"
SERVICE="${SERVICE:-api-gateway-mvp}"
ENV_FILE="${ENV_FILE:-$ROOT_DIR/.env}"
GVISOR_RUNTIMECLASS="${GVISOR_RUNTIMECLASS:-gvisor}"

HARD_FAIL=0
pass() { printf '  [OK]   %s\n' "$1"; }
warn() { printf '  [WARN] %s\n' "$1"; }
fail() { printf '  [FAIL] %s\n' "$1"; HARD_FAIL=1; }

echo "== Reference scenario preflight =="

# 1. Tooling
for cmd in kubectl curl python3; do
  if command -v "$cmd" >/dev/null 2>&1; then
    pass "command present: $cmd"
  else
    fail "missing command: $cmd"
  fi
done

# 2. Cluster reachability
ctx="$(kubectl config current-context 2>/dev/null || echo "")"
if [[ -z "$ctx" ]]; then
  fail "no kubectl context is set (kubectl config use-context ...)"
elif kubectl cluster-info >/dev/null 2>&1; then
  pass "cluster reachable (context: $ctx)"
else
  fail "cluster not reachable on context '$ctx'"
fi

# 3. .env with the seed credentials e2e-local-loop.sh logs in with
if [[ -f "$ENV_FILE" ]]; then
  pass ".env present: $ENV_FILE"
  for key in AEGIS_SEED_USER_EMAIL AEGIS_SEED_USER_PASSWORD; do
    val="$(grep -E "^${key}=" "$ENV_FILE" | head -n1 | cut -d= -f2- || true)"
    if [[ -z "$val" || "$val" == "change-me-now" ]]; then
      fail "$key is unset or still the placeholder in $ENV_FILE"
    else
      pass "$key is set"
    fi
  done
else
  fail ".env missing at $ENV_FILE (copy from .env.example and set the seed creds)"
fi

# The checks below need a reachable cluster; skip them cleanly otherwise.
if kubectl cluster-info >/dev/null 2>&1; then
  # 4. API gateway service
  if kubectl -n "$NAMESPACE" get "svc/$SERVICE" >/dev/null 2>&1; then
    pass "API gateway service present: $NAMESPACE/$SERVICE"
  else
    fail "API gateway service $NAMESPACE/$SERVICE not found"
  fi

  # 5. gVisor RuntimeClass (the attack runs sandboxed under it)
  if kubectl get runtimeclass "$GVISOR_RUNTIMECLASS" >/dev/null 2>&1; then
    pass "RuntimeClass present: $GVISOR_RUNTIMECLASS"
  else
    warn "RuntimeClass '$GVISOR_RUNTIMECLASS' not found — the sandboxed attack step will fail if SANDBOX_REQUIRE_RUNTIME_CLASS is enforced"
  fi

  # 6. Brain reference-mode env (strict). Soft: the client still asserts crew.
  brain_env="$(kubectl -n "$NAMESPACE" get deploy -l app.kubernetes.io/name=brain-mvp -o jsonpath='{.items[*].spec.template.spec.containers[*].env[*].name}' 2>/dev/null || true)"
  if [[ -z "$brain_env" ]]; then
    brain_env="$(kubectl -n "$NAMESPACE" get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[*].env[*].name} {end}' 2>/dev/null | tr ' ' '\n' | sort -u || true)"
  fi
  for key in CREWAI_REQUIRED FINDINGS_SCHEMA_STRICT; do
    if grep -qx "$key" <<<"$brain_env" 2>/dev/null; then
      pass "Brain env set: $key"
    else
      warn "Brain env '$key' not detected — run will not be in strict reference mode"
    fi
  done

  # 7. No pre-existing orphaned sandbox namespaces
  orphans="$(kubectl get namespaces -o name 2>/dev/null | grep 'namespace/aegis-war-room-' | grep -v 'aegis-war-room-test-' || true)"
  if [[ -z "$orphans" ]]; then
    pass "no pre-existing aegis-war-room-* orphan namespaces"
  else
    warn "orphaned sandbox namespaces already present (clean with scripts/test-teardown.sh --emergency):"
    echo "$orphans" | sed 's|namespace/|         - |'
  fi
fi

echo ""
if [[ "$HARD_FAIL" -ne 0 ]]; then
  echo "PREFLIGHT: BLOCKED — fix the [FAIL] items above before launching."
  exit 1
fi
echo "PREFLIGHT: READY — launch with 'make run-reference-scenario' (or the -port-forward variant)."
