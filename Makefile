.PHONY: setup-dns deploy-local-target delete-local-target build-local-mvp-images e2e-local-loop e2e-local-loop-port-forward verify-demo-readiness verify-mvp-pipeline verify-mvp-redeploy-resilience verify-mvp-fresh-cluster temporal-list-graph-pentest-workflows temporal-cleanup-stale-graph-pentest-workflows validate-local-devops-loop validate run-reference-scenario run-reference-scenario-port-forward reference-scenario-preflight reference-scenario-preflight-dev run-reference-scenario-dev dev-create dev-build dev-deploy dev-deploy-argocd dev-status dev-logs dev-destroy render-dev render-prod prod-render

PROFILE ?= dev-core
# Reference scenario: require the CrewAI proof by default (faithful 5/5). Pass
# REQUIRE_CREW=false for a local dev run without a host Ollama.
REQUIRE_CREW ?= true

# --- dev/prod split (see docs/en/kubernetes.md and docs/fr/kubernetes.md) ---

validate:
	bash scripts/validate-envs.sh

dev-create:
	bash scripts/dev-create.sh

dev-build:
	PROFILE=$(PROFILE) bash scripts/dev-build-images.sh

dev-deploy:
	PROFILE=$(PROFILE) bash scripts/dev-deploy.sh

dev-deploy-argocd:
	bash scripts/dev-deploy-argocd.sh

dev-status:
	bash scripts/dev-status.sh

dev-logs:
	bash scripts/dev-logs.sh

dev-destroy:
	bash scripts/dev-destroy.sh

render-dev:
	bash scripts/render-env.sh dev/$(PROFILE)

render-prod:
	bash scripts/render-env.sh prod

# Kept distinct from render-prod for discoverability under the "prod-*" name
# operators will reach for.
prod-render: render-prod

setup-dns:
	bash scripts/setup-dns.sh

deploy-local-target:
	kubectl apply -k kubernetes/local-target

delete-local-target:
	kubectl delete -k kubernetes/local-target --ignore-not-found=true

build-local-mvp-images:
	bash scripts/build-local-mvp-images.sh

e2e-local-loop:
	bash scripts/e2e-local-loop.sh

e2e-local-loop-port-forward:
	bash scripts/e2e-local-loop-port-forward.sh

# Reference scenario 5/5 (override count: make run-reference-scenario RUNS=50)
run-reference-scenario:
	bash scripts/run-reference-scenario.sh $(RUNS)

# Same, but port-forwards the MVP API gateway first (no DNS needed).
run-reference-scenario-port-forward:
	bash scripts/run-reference-scenario-port-forward.sh $(RUNS)

# Gate + diagnose: checks every prerequisite before launching.
reference-scenario-preflight:
	bash scripts/reference-scenario-preflight.sh

# --- Fully-local variants: target the kind "aegis-dev" cluster (PROFILE=dev-full) ---
# API is reached through the nip.io ingress; sandboxes run under plain runc (no
# gVisor on kind). CrewAI needs Ollama on the host (host.docker.internal:11434);
# without it, pass REQUIRE_CREW=false. Override runs with RUNS=.
reference-scenario-preflight-dev:
	NAMESPACE=aegis-dev SERVICE=api-gateway-dev GVISOR_RUNTIMECLASS=__absent-on-kind__ \
	bash scripts/reference-scenario-preflight.sh

run-reference-scenario-dev:
	API_BASE_URL=http://api.aegis-dev.127.0.0.1.nip.io NAMESPACE=aegis-dev \
	SERVICE=api-gateway-dev REQUIRE_CREW=$(REQUIRE_CREW) \
	bash scripts/run-reference-scenario.sh $(RUNS)

verify-demo-readiness:
	bash scripts/verify-demo-readiness.sh

verify-mvp-pipeline:
	bash scripts/verify-mvp-pipeline.sh

verify-mvp-redeploy-resilience:
	bash scripts/verify-mvp-redeploy-resilience.sh

verify-mvp-fresh-cluster:
	bash scripts/verify-mvp-fresh-cluster.sh

temporal-list-graph-pentest-workflows:
	bash scripts/temporal-list-graph-pentest-workflows.sh

temporal-cleanup-stale-graph-pentest-workflows:
	bash scripts/temporal-cleanup-stale-graph-pentest-workflows.sh

validate-local-devops-loop:
	bash scripts/validate-local-devops-loop.sh
