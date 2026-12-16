# Rotation du mot de passe Neo4j

## Source unique

Le mot de passe Neo4j vient d'une seule source : `NEO4J_PASSWORD` dans le
`.env` du nœud. `scripts/setup-env.sh` (et `scripts/dev-deploy.sh` en dev)
l'écrivent dans deux secrets :

| Secret | Clé | Lu par |
|---|---|---|
| `aegis-env` | `NEO4J_PASSWORD` | Brain, api-gateway, ingest-worker, Job `aegis-neo4j-schema` |
| `aegis-neo4j-credentials` | `NEO4J_AUTH=neo4j/<mot de passe>` | chart Neo4j (`neo4j.passwordFromSecret`) |

Le mot de passe n'est jamais versionné. `scripts/validate-envs.sh` refuse
tout mot de passe en clair dans `kubernetes/envs/{mvp,prod}`.

## Pourquoi une procédure

Neo4j n'applique `NEO4J_AUTH` qu'à l'initialisation d'une base vide.
Changer le secret ne change donc **pas** le mot de passe d'une base
existante : il faut d'abord un `ALTER USER` dans Neo4j, puis mettre à jour
les secrets, puis redémarrer les clients.

Entre l'étape 1 et l'étape 4, les clients utilisent encore l'ancien mot de
passe. Neo4j bloque brièvement le compte après trop d'échecs
(`AuthenticationRateLimit`). Faites la rotation d'une traite, **sans scan
en cours**.

## Procédure (sur le nœud, depuis le dépôt Aegis-AI-Infra)

Le nouveau mot de passe est généré sur place et ne doit être ni affiché, ni
collé ailleurs.

```bash
cd ~/src/Aegis-AI-Infra
NS=aegis-system
OLD="$(kubectl -n $NS get secret aegis-env -o jsonpath='{.data.NEO4J_PASSWORD}' | base64 -d)"
NEW="$(openssl rand -hex 24)"

# 1. Changer le mot de passe dans Neo4j (lu sur stdin, absent de l'historique)
printf '%s\n%s\n' "$OLD" "$NEW" | kubectl -n $NS exec -i aegis-neo4j-mvp-0 -- sh -c '
  read -r OLD; read -r NEW
  cypher-shell -u neo4j -p "$OLD" -d system \
    "ALTER CURRENT USER SET PASSWORD FROM \"$OLD\" TO \"$NEW\""'

# 2. Vérifier que le nouveau mot de passe fonctionne
printf '%s\n' "$NEW" | kubectl -n $NS exec -i aegis-neo4j-mvp-0 -- sh -c '
  read -r NEW; cypher-shell -u neo4j -p "$NEW" "RETURN 1 AS ok"'

# 3. Mettre à jour la source (.env), puis les deux secrets
if grep -q '^NEO4J_PASSWORD=' .env; then
  sed -i "s/^NEO4J_PASSWORD=.*/NEO4J_PASSWORD=$NEW/" .env
else
  printf 'NEO4J_PASSWORD=%s\n' "$NEW" >> .env
fi
kubectl -n $NS get secret aegis-env -o json \
  | NEW="$NEW" python3 -c 'import base64,json,os,sys; d=json.load(sys.stdin); d["data"]["NEO4J_PASSWORD"]=base64.b64encode(os.environ["NEW"].encode()).decode(); print(json.dumps(d))' \
  | kubectl apply -f -
source scripts/lib/neo4j-credentials.sh
push_neo4j_credentials $NS "$NEW"

# 4. Redémarrer les clients (les variables d'environnement sont lues au démarrage)
kubectl -n $NS rollout restart deployment/brain-mvp deployment/api-gateway-mvp deployment/ingest-worker-mvp
kubectl -n $NS rollout status deployment/brain-mvp --timeout=180s
kubectl -n $NS rollout status deployment/api-gateway-mvp --timeout=180s

unset OLD NEW
```

## Vérifications

```bash
# Brain s'authentifie avec le mot de passe de son environnement (doit afficher 200)
kubectl -n aegis-system exec deploy/brain-mvp -- python3 -c "
import base64, os, urllib.request
req = urllib.request.Request(os.environ['NEO4J_URL'] + '/db/neo4j/tx/commit')
auth = base64.b64encode(f\"neo4j:{os.environ['NEO4J_PASSWORD']}\".encode()).decode()
req.add_header('Authorization', 'Basic ' + auth)
req.add_header('Content-Type', 'application/json')
req.data = b'{\"statements\":[{\"statement\":\"RETURN 1\"}]}'
print(urllib.request.urlopen(req, timeout=5).status)
"

# Plus aucun échec d'authentification côté Neo4j
kubectl -n aegis-system logs aegis-neo4j-mvp-0 --since=2m | grep -c unauthorized

TIMEOUT_SECONDS=1800 make verify-demo-readiness
```

## En cas d'échec à l'étape 1

Rien n'a changé : l'ancien mot de passe reste valide partout. Si Neo4j
répond `AuthenticationRateLimit`, attendez une minute et relancez.
