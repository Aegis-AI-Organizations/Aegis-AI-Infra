#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="${NAMESPACE:-aegis-system}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
SINCE="${DEMO_LOG_SINCE:-30m}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-1200}"
ARGOCD_POLL_INTERVAL_SECONDS="${ARGOCD_POLL_INTERVAL_SECONDS:-5}"
E2E_MIN_TIMEOUT_SECONDS="${E2E_MIN_TIMEOUT_SECONDS:-60}"
START_SECONDS="$SECONDS"

critical_apps=(
  aegis-api-gateway-mvp
  aegis-brain-mvp
  aegis-crewai-worker-mvp
  aegis-pentest-worker-mvp
  aegis-db-init-mvp
)

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "$1 is required" >&2
    exit 1
  fi
}

assert_argocd_healthy() {
  local app sync health
  local deadline=$((SECONDS + TIMEOUT_SECONDS))

  for app in "${critical_apps[@]}"; do
    while true; do
      sync="$(kubectl -n "$ARGOCD_NAMESPACE" get application "$app" -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
      health="$(kubectl -n "$ARGOCD_NAMESPACE" get application "$app" -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
      [[ "$sync" == "Synced" && "$health" == "Healthy" ]] && break

      if (( SECONDS >= deadline )); then
        echo "Timed out waiting for ArgoCD application $app: ${sync:-Unknown}/${health:-Unknown}, expected Synced/Healthy" >&2
        kubectl -n "$ARGOCD_NAMESPACE" get application "$app" -o wide >&2 || true
        exit 1
      fi

      echo "Waiting for ArgoCD application $app: ${sync:-Unknown}/${health:-Unknown}"
      sleep "$ARGOCD_POLL_INTERVAL_SECONDS"
    done
  done
  echo "ArgoCD critical applications are Synced/Healthy."
}

assert_no_image_pull_errors() {
  local bad_pods
  bad_pods="$(kubectl -n "$NAMESPACE" get pods -o wide | grep -E 'ImagePullBackOff|ErrImagePull' || true)"
  if [[ -n "$bad_pods" ]]; then
    echo "Found image pull failures:" >&2
    printf '%s\n' "$bad_pods" >&2
    exit 1
  fi
  echo "No ImagePullBackOff|ErrImagePull pods found."
}

run_e2e() {
  # TIMEOUT_SECONDS is the budget for the whole run: give the e2e whatever
  # the ArgoCD wait left, but never less than E2E_MIN_TIMEOUT_SECONDS.
  local remaining=$((TIMEOUT_SECONDS - (SECONDS - START_SECONDS)))
  if (( remaining < E2E_MIN_TIMEOUT_SECONDS )); then
    remaining="$E2E_MIN_TIMEOUT_SECONDS"
  fi
  echo "Running demo e2e through e2e-local-loop-port-forward (timeout ${remaining}s)..."
  TIMEOUT_SECONDS="$remaining" make e2e-local-loop-port-forward
}

collect_logs() {
  local selector="$1"
  kubectl -n "$NAMESPACE" logs -l "$selector" --since="$SINCE" --all-containers --tail=-1 2>/dev/null || true
}

assert_log_contains() {
  local name="$1"
  local selector="$2"
  local pattern="$3"
  local logs
  logs="$(collect_logs "$selector")"
  if ! grep -qF "$pattern" <<<"$logs"; then
    echo "Missing '$pattern' in recent $name logs selected by $selector" >&2
    exit 1
  fi
  echo "Found '$pattern' in $name logs."
}

assert_cleanup_evidence() {
  local logs
  logs="$(collect_logs 'app.kubernetes.io/name=deployer-worker')$(collect_logs 'app=deployer-worker-mvp')"
  if grep -qiE 'cleanup|delete.*sandbox|sandbox.*delete|Sandbox cleanup' <<<"$logs"; then
    echo "Found sandbox cleanup evidence in deployer logs."
  else
    echo "Missing sandbox cleanup evidence in recent deployer logs." >&2
    exit 1
  fi
}

main() {
  require_command kubectl
  require_command make

  assert_argocd_healthy
  assert_no_image_pull_errors
  run_e2e
  assert_log_contains "Brain" 'app=brain-mvp' 'CrewAI pentest analysis status=COMPLETED'
  assert_log_contains "Brain" 'app=brain-mvp' 'Stored PDF report'
  assert_cleanup_evidence
  echo "Demo readiness verified."
}

main "$@"
