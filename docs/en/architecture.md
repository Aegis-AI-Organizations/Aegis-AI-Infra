# Aegis AI Infrastructure: MVP Architecture

**Scope:** declared MVP configuration. The repository files do not establish what is currently deployed in production.
**Orchestration:** Kubernetes, with GitOps through Argo CD (app-of-apps).

`Aegis-AI-Infra` declares the deployment as YAML manifests and Helm values. Environments include Docker Compose, kind (`dev-core`, `dev-full`), the MVP and a production overlay.

## Platform logic flow

Public traffic reaches the platform through a Cloudflare Tunnel and an edge Nginx reverse proxy, which routes directly to the services.

```mermaid
graph TD
    User([Analyst]) --> Edge[Cloudflare Tunnel and edge proxy]
    Edge --> Gateway[API Gateway]
    Edge --> Dashboard[Dashboard]
    Gateway --> Brain[Brain]
    Gateway --> Data[(PostgreSQL, Redis, Neo4j, MinIO)]
    Brain --> Temporal[Temporal]
    Temporal --> Workers[Pentest, Ingest, Deployer, CrewAI workers]
    Brain --> PG[(PostgreSQL)]
    KEDA[KEDA] --> Workers
```

The Gateway is not limited to the Brain: it is configured with PostgreSQL, Redis and Neo4j, and its egress allows PostgreSQL, Temporal, the Brain, Redis and Neo4j. The ingestion path also uses MinIO, ClickHouse and Neo4j.

## Network posture

Network policies are declared with Cilium (see [network policies](./cilium-network.md)). PostgreSQL accepts the Gateway, the Brain and Temporal. Sandboxes get default-deny egress from the Deployer, with DNS and external-mock exceptions and declared topology flows; they do not receive general Internet access.

## Transport security

mTLS is partial, not cluster-wide: it covers specific Gateway to Brain gRPC links, and the worker values explicitly disable Temporal TLS. See [mTLS](./security-mtls.md).

## Continuous delivery (GitOps)

Argo CD watches the repository and reconciles the configured applications. Rollout health depends on the controller and on each workload; generic probes default to disabled and workers disable them, so do not assume universal readiness checks.
