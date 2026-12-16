# Infrastructure Aegis AI : architecture MVP

**Périmètre :** configuration MVP déclarée. Les fichiers du dépôt n'établissent pas ce qui est actuellement déployé en production.
**Orchestration :** Kubernetes, avec GitOps via Argo CD (app-of-apps).

`Aegis-AI-Infra` déclare le déploiement sous forme de manifests YAML et de valeurs Helm. Les environnements incluent Docker Compose, kind (`dev-core`, `dev-full`), le MVP et un overlay de production.

## Flux logique de la plateforme

Le trafic public atteint la plateforme via un Cloudflare Tunnel et un reverse proxy Nginx d'edge, qui route directement vers les services.

```mermaid
graph TD
    User([Analyste]) --> Edge[Cloudflare Tunnel et proxy edge]
    Edge --> Gateway[API Gateway]
    Edge --> Dashboard[Dashboard]
    Gateway --> Brain[Brain]
    Gateway --> Data[(PostgreSQL, Redis, Neo4j, MinIO)]
    Brain --> Temporal[Temporal]
    Temporal --> Workers[Workers Pentest, Ingest, Deployer, CrewAI]
    Brain --> PG[(PostgreSQL)]
    KEDA[KEDA] --> Workers
```

La Gateway ne se limite pas à Brain : elle est configurée avec PostgreSQL, Redis et Neo4j, et son egress autorise PostgreSQL, Temporal, Brain, Redis et Neo4j. Le chemin d'ingestion utilise aussi MinIO, ClickHouse et Neo4j.

## Posture réseau

Les network policies sont déclarées avec Cilium (voir [network policies](./cilium-network.md)). PostgreSQL accepte la Gateway, Brain et Temporal. Les sandboxes reçoivent du Deployer un egress refusé par défaut, avec des exceptions DNS et mock externe et les flux de topologie déclarés ; elles n'ont pas d'accès Internet général.

## Sécurité du transport

mTLS est partiel, pas à l'échelle du cluster : il couvre des liens gRPC précis Gateway vers Brain, et les valeurs des workers désactivent explicitement le TLS Temporal. Voir [mTLS](./security-mtls.md).

## Livraison continue (GitOps)

Argo CD surveille le dépôt et réconcilie les applications configurées. La santé du déploiement dépend du contrôleur et de chaque workload ; les sondes génériques sont désactivées par défaut et les workers les désactivent : ne présumez pas de contrôles de disponibilité universels.
