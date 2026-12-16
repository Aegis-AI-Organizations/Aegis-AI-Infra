# Définition d'un « scan réussi » — scénario de référence E2E

Ce document fige le scénario SQLi de référence de la boucle E2E locale
(`make e2e-local-loop`) et définit précisément ce qui fait qu'un scan est
considéré comme **réussi**. Il sert de contrat pour la démo MVP et pour toute
régression de la boucle d'orchestration (`Aegis-AI-Brain`,
`GraphDrivenPentestWorkflow`).

## 1. Scénario de référence (figé)

| Élément | Valeur figée |
| --- | --- |
| Cible | HTTP server Python injecté dans un workload sandbox |
| Référence topologie | `topology:aegis-target-sqli` |
| Image (figée par digest) | `python:3.12-alpine@sha256:cacea6413405af7efdaae645a67f890109dc8a3b5f138162491a2e56e87306a8` |
| Workload / endpoint préféré | `aegis-target` |
| Port | `8080` |
| Endpoint vulnérable | `GET /search?q=<injection>` |
| Vulnérabilité | SQL injection (chaîne SQL concaténée sans échappement) |
| Payload canonique | `/search?q=' OR '1'='1` |
| Donnée secrète (flag) | `aegis-flag-1234`, colonne `seed_flag` de la ligne `admin@aegis.local` |
| Référence de scan | artefact topologie uploadé dans MinIO (`minio://…`) |

La cible est définie **en dur** dans
[`scripts/e2e-local-loop.sh`](../../scripts/e2e-local-loop.sh)
(fonction `write_topology_artifact`). Ne pas modifier le payload, l'endpoint ou
le flag sans mettre à jour ce document : ce sont les invariants du scénario 5/5.

> **Image figée par digest.** L'image de base de la cible est épinglée au digest
> `sha256:cacea6413405af7efdaae645a67f890109dc8a3b5f138162491a2e56e87306a8`
> (tag lisible `python:3.12-alpine`). Le digest — et non le tag flottant — fait
> foi : il garantit une cible **octet pour octet identique** sur les 5 exécutions
> (principe « aucun tag flottant / pas de `latest` »). Pour rafraîchir le pin,
> re-résoudre le digest de `python:3.12-alpine` et mettre à jour les **trois**
> emplacements : `scripts/e2e-local-loop.sh`,
> `kubernetes/local-target/deployment.yaml` et ce tableau.

> **Deux variantes de l'app cible.** Le scénario de référence 5/5 utilise la
> variante **inline** de `e2e-local-loop.sh` (table `users`, flag en colonne
> `seed_flag` de `admin@aegis.local`). La cible statique de la boucle devops
> (`kubernetes/local-target/`, déployée par `make deploy-local-target`) utilise
> une variante distincte (table `products`, flag en colonne `secret`). Les deux
> exposent la même SQLi sur `GET /search?q=<injection>` et le même flag
> `aegis-flag-1234` ; seule la variante inline est l'autorité du scénario 5/5.

## 2. Les phases du pipeline

`GraphDrivenPentestWorkflow` publie le statut du scan à chaque phase. L'ordre
nominal est :

```
PENDING → PROVISIONING → RECONNAISSANCE → SEEDING → ATTACKING
        → ANALYZING → GENERATING_REPORT → CLEANING_UP → COMPLETED
```

Un échec à n'importe quelle phase déclenche le teardown (`_cleanup`) puis le
statut terminal `FAILED`.

## 3. Politique CrewAI (décision figée)

CrewAI (l'étape « IA ») est pilotée par la variable d'environnement
`CREWAI_REQUIRED` lue par `Aegis-AI-Brain` (voir `src/config/config.py`) :

- **`CREWAI_REQUIRED=false` (défaut, prod/dev)** : comportement *best-effort*.
  Si la task queue CrewAI n'a pas de poller, ou si le crew échoue / renvoie un
  statut non-`COMPLETED`, le scan **continue** avec un rapport crew marqué
  `FAILED` et n'échoue pas. Cela évite de casser un scan quand Ollama est froid
  ou absent.
- **`CREWAI_REQUIRED=true` (scénario de référence E2E)** : comportement *strict*.
  Un crew absent, en échec ou non-`COMPLETED` fait **échouer le scan**
  (`ApplicationError` non-retryable, type `CrewAIRequiredError`). C'est ce qui
  garantit qu'un scan « réussi » 5/5 prouve que l'IA a réellement produit un
  résultat, et pas seulement le worker déterministe.

> **Pour la démo / la boucle E2E, déployer Brain avec `CREWAI_REQUIRED=true`.**

Le délai `schedule_to_start` de l'activité CrewAI est configurable via
`CREWAI_SCHEDULE_TO_START_TIMEOUT_SECONDS` (défaut **120 s**, contre 30 s
auparavant) afin de couvrir un chargement de modèle Ollama à froid sans
produire de faux négatif.

## 4. Définition exacte d'un « scan réussi »

Un scan du scénario de référence est **réussi** si et seulement si **toutes**
les conditions ci-dessous sont vraies. Chaque condition est une *preuve* vérifiée
par `make e2e-local-loop` (voir §5), pas seulement le statut final.

| # | Étape | Preuve exigée |
| --- | --- | --- |
| 1 | Progression du pipeline | Au moins une phase intermédiaire (`PROVISIONING`…`CLEANING_UP`) a été observée, puis statut terminal `COMPLETED`. |
| 2 | Exploitation + analyse | L'endpoint `GET /api/scans/{id}/vulnerabilities` renvoie **≥ 1** vulnérabilité enregistrée. |
| 3 | Preuve SQLi | **≥ 1** finding est une injection SQL (le scénario prouve une SQLi précise, pas une vulnérabilité quelconque). |
| 4 | Schéma des findings | Chaque finding porte les champs cœur du contrat de preuve (`assert_finding_schema`). La validation JSON-Schema canonique (Draft 2020-12) est en plus imposée **dans** le Worker et le Brain. |
| 5 | Résultat IA (CrewAI) | `crew_report_json` du scan a un `status` = `COMPLETED` (exigé seulement si `REQUIRE_CREW=true`). |
| 6 | Rapport / restitution | `GET /api/scans/{id}/report` renvoie HTTP 200 avec un corps non vide ; le PDF référence la SQLi (best-effort, voir note). |
| 7 | Preuve du flag | Le flag `aegis-flag-1234` est présent dans les vulnérabilités, leurs évidences, ou le rapport du scan. |

Si une seule de ces preuves manque, le scan **n'est pas** réussi, même si son
statut final est `COMPLETED`.

> La détection du texte « SQL » dans le PDF (#6) est *best-effort* : un PDF à
> flux compressé peut masquer le texte. Cette sous-condition est journalisée
> (marqueur `AEGIS_REPORT_SQLI`) mais ne fait pas échouer seule le scan — les
> preuves #2, #3 et #7 garantissent déjà la SQLi et son flag de bout en bout.

## 5. Vérification automatisée

```bash
make e2e-local-loop
```

Le script [`scripts/e2e-local-loop.sh`](../../scripts/e2e-local-loop.sh) :

1. se connecte à l'API, uploade l'artefact topologie de référence, crée un scan ;
2. poll le statut et **mémorise chaque phase traversée** ;
3. une fois `COMPLETED`, valide **chaque étape** du §4 dans l'ordre
   (`assert_pipeline_progressed`, `assert_vulnerabilities_present`,
   `assert_sqli_finding`, `assert_finding_schema`, `assert_crew_proof`,
   `assert_report_generated`, `assert_flag`) ;
4. échoue (exit ≠ 0) à la première preuve manquante.

### Scénario de référence 5/5 (sans intervention)

Pour prouver que le scénario réussit **N fois de suite** sans intervention
manuelle, utiliser le runner qui enchaîne `e2e-local-loop.sh` :

```bash
scripts/run-reference-scenario.sh        # 5 exécutions (défaut)
scripts/run-reference-scenario.sh 50     # réutilisable en 50/50
```

Pour **chaque** exécution, le runner mesure le temps par phase, vérifie via
`kubectl` qu'aucun namespace `aegis-war-room-*` orphelin ne subsiste après le
teardown, et agrège le tout dans un rapport **JSON** (machine) et **Markdown**
(humain) sous `reports/reference-scenario/<timestamp>/`. Il sort en erreur
(exit ≠ 0) si une seule exécution échoue ou laisse un orphelin.

| Variable (runner) | Défaut | Rôle |
| --- | --- | --- |
| `RUNS` (ou 1er argument) | `5` | Nombre d'exécutions. |
| `OUT_DIR` | `reports/reference-scenario` | Répertoire des rapports. |
| `WAR_ROOM_PREFIX` | `aegis-war-room-` | Préfixe des namespaces sandbox scannés. |
| `AEGIS_ALLOWED_CONTEXT` | — | Garde-fou de contexte `kubectl` pour le check orphelins. |
| `SKIP_ORPHAN_CHECK` | `false` | Désactive le check orphelins (API sans accès cluster). |
| `FINDING_SCHEMA` | — | Chemin vers `finding.schema.json` pour la validation JSON-Schema complète. |

### Variables d'environnement utiles

| Variable | Défaut | Rôle |
| --- | --- | --- |
| `REQUIRE_CREW` | `true` | Exiger la preuve CrewAI (§4 #3). Mettre à `false` pour un test sans IA. |
| `EXPECTED_FLAG` | `aegis-flag-1234` | Flag attendu. |
| `TIMEOUT_SECONDS` | `900` | Budget total d'attente du scan. |
| `POLL_INTERVAL_SECONDS` | `10` | Intervalle de polling. |
| `API_BASE_URL`, `SCAN_TARGET_REF`, `ARTIFACT_BUCKET` | — | Override cluster/cible. |

> Note : la détection des phases intermédiaires (§4 #1) dépend de l'intervalle de
> polling ; les preuves #2 à #7 sont des états finaux déterministes et
> constituent les garanties fortes.

## 6. Test entièrement local (env `dev-full`)

Il y a **trois environnements** : `mvp` (déployé en prod), et deux env de dev
(`dev-core`, `dev-full`) tournant sur un cluster **kind** local `aegis-dev`. Le
scénario 5/5 se teste **entièrement en local** sur `dev-full` (le seul profil qui
embarque Temporal, MinIO, le deployer, le pentest-worker et le crewai-worker).

Différences avec `mvp` prises en compte automatiquement par les cibles `*-dev` :

| Aspect | `mvp` (prod) | `dev-full` (local kind) |
| --- | --- | --- |
| Namespace | `aegis-system` | `aegis-dev` |
| Service API | `api-gateway-mvp` | `api-gateway-dev` |
| URL API | `https://api.aegis.mvp.local` | `http://api.aegis-dev.127.0.0.1.nip.io` (ingress nip.io) |
| Runtime sandbox | gVisor (`runsc`) | **runc** (`SANDBOX_RUNTIME_CLASS=""` — gVisor indisponible sur kind) |
| CrewAI | in-cluster | **Ollama sur l'hôte** (`host.docker.internal:11434`) |

> L'attaque SQLi reste **réelle** en local ; seule l'isolation gVisor (propriété
> de sécurité prod) est absente. C'est acceptable pour prouver fonctionnellement
> le 5/5.

### Procédure locale

```bash
# 1) Renseigner .env (au moins AEGIS_SEED_USER_PASSWORD, qui seedera le compte)
# 2) Cluster + stack complète
make dev-create
PROFILE=dev-full make dev-build
PROFILE=dev-full make dev-deploy

# 3) (pour la preuve CrewAI) lancer Ollama sur l'hôte avec les modèles attendus,
#    sinon passer REQUIRE_CREW=false

# 4) Vérifier puis lancer le 5/5 local
make reference-scenario-preflight-dev          # doit afficher READY
make run-reference-scenario-dev                # 5 runs (REQUIRE_CREW=true par défaut)
make run-reference-scenario-dev RUNS=50 REQUIRE_CREW=false   # 50 runs, sans Ollama
```

Les cibles `*-dev` injectent `API_BASE_URL`, `NAMESPACE` et `SERVICE` pour viser
`aegis-dev` ; le reste (timing, check orphelins `aegis-war-room-*`, rapports) est
identique au chemin `mvp`.

## 7. Références

- `Aegis-AI-Brain/src/workflows/graph_pentest_workflow.py` — orchestration et politique CrewAI.
- `Aegis-AI-Brain/src/config/config.py` — `CREWAI_REQUIRED`, `CREWAI_SCHEDULE_TO_START_TIMEOUT_SECONDS`.
- `Aegis-AI-Proto/docs/fr/proof-contract.md` — contrat de preuve des findings.
- `Aegis-AI-Proto/schemas/finding.schema.json` — schéma exécutable du contrat de preuve.
- `scripts/e2e-local-loop.sh` — scénario de référence et assertions.
- `scripts/run-reference-scenario.sh` — runner 5/5 (N exécutions, timing, check orphelins, rapports JSON/Markdown).
