#!/usr/bin/env bash
# Single source of truth for the Neo4j password: NEO4J_PASSWORD in the .env.
# It feeds both aegis-env (read by Brain, api-gateway, ingest-worker and the
# schema Job) and aegis-neo4j-credentials (read by the Neo4j chart through
# neo4j.passwordFromSecret), so the two can no longer drift apart.
#
# Note: Neo4j only applies NEO4J_AUTH when it initialises an empty database.
# Rotating the password of an existing database needs an ALTER USER first;
# see docs/fr/neo4j-password-rotation.md.

# Prints the NEO4J_PASSWORD value from an env file (last occurrence wins).
neo4j_password_from_env_file() {
  local env_file="$1"
  grep -E '^NEO4J_PASSWORD=' "$env_file" | tail -n 1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"
}

# push_neo4j_credentials <namespace> <password>
push_neo4j_credentials() {
  local namespace="$1"
  local password="$2"

  if [[ -z "$password" || "$password" == "change-me-now" ]]; then
    echo "ERROR: NEO4J_PASSWORD is empty or still the .env.example placeholder." >&2
    return 1
  fi

  echo "🔒 Pushing NEO4J_PASSWORD into Secret 'aegis-neo4j-credentials' (namespace $namespace)..."
  # --from-file with a process substitution keeps the password out of argv.
  kubectl create secret generic aegis-neo4j-credentials \
    --from-file=NEO4J_AUTH=<(printf 'neo4j/%s' "$password") \
    --namespace "$namespace" \
    --dry-run=client -o yaml | kubectl apply -f -
}
