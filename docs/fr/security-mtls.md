# 🔐 Infrastructure Zero Trust : mTLS et Sécurité Interne

Aegis AI vise un modèle réseau **Zero Trust**. Le mTLS interne reste **partiel**,
pas une garantie généralisée au cluster. Le client gRPC Gateway exige le mTLS ;
Brain vérifie les certificats client lorsque son écoute TLS est activée. Vérifiez
configuration réelle, certificats montés et racines de confiance avant un pilote.

---

## 🏗️ Le Modèle de Confiance à Double Voie

Aegis utilise une approche de sécurité multicouche pour le trafic :

1. **Sécurité en Bordure (Ingress TLS)** : Le trafic public atteignant notre Ingress Nginx est sécurisé par des certificats TLS standard (gérés par **Cert-Manager** avec Let's Encrypt ou des CA d'entreprise).
2. **Sécurité interne** : le gRPC Gateway → Brain utilise le mTLS si correctement
   configuré. Cela ne démontre pas sa présence pour Temporal, les bases et tous les workers.

```mermaid
graph LR
    User([Espace Utilisateur]) -- "HTTPS (Ingress TLS)" --> Nginx[Nginx Ingress]
    Nginx -- "HTTP upstream (vérifier la configuration ingress)" --> Gateway[Gateway API]
    Gateway -- "mTLS (CA Interne)" --> Brain[Brain Orchestrator]
```

---

## 🛠️ Composants Clés

### 1. CA Racine Interne
La racine de toute confiance pour la communication de service à service. Cette CA est utilisée pour signer les certificats pour :
- **Identité du Serveur** : Prouve que le Brain est bien le Brain.
- **Identité du Client** : Prouve que la Gateway est autorisée à parler au Brain.

### 2. Cert-Manager
Peut gérer émission et renouvellement si les ressources Issuer et Certificate sont
installées. Vérifiez renouvellement, montages des Secrets et rechargement applicatif ;
la présence de cert-manager ne garantit pas une rotation effective.

### 3. Sidecars Envoy (Futur)
Bien que le mTLS actuel soit géré au niveau de la couche applicative (Go/Python), les futures versions d'Aegis exploiteront **Cilium Service Mesh** ou **Envoy** pour gérer cela de manière transparente.

---

## 🚦 Flux mTLS Interne

Lorsque la `Gateway API` se connecte au `Brain` :

1. **Server Hello** : Le Brain présente son certificat signé par la CA Interne.
2. **Validation Client** : La Gateway vérifie le certificat du Brain par rapport à la racine de la CA Interne.
3. **Client Hello** : La Gateway présente son propre certificat.
4. **Validation serveur** : si TLS est activé, Brain exige un certificat signé
   par la CA configurée. La validation de chaîne ne prouve pas une liste
   d'autorisation applicative distincte fondée sur le CN/SAN.
5. **Handshake Sécurisé** : Un tunnel chiffré bidirectionnel est établi.

---

## ⚙️ Configuration (Helm)

Les valeurs MVP actuelles configurent des variables d'environnement et des
montages de Secrets, pas un bloc `tls` générique. Voir
`kubernetes/envs/mvp/{api-gateway,brain}/values.yaml`.

| Variable | Gateway | Brain |
| --- | --- | --- |
| `BRAIN_TLS_CA_CERT` | `/etc/brain/certs/ca.crt` | `/etc/brain/certs/ca.crt` |
| `BRAIN_TLS_CLIENT_CERT` / `BRAIN_TLS_CLIENT_KEY` | `/etc/brain/certs/tls.crt` / `tls.key` | Pas l'identité serveur |
| `BRAIN_TLS_SERVER_CERT` / `BRAIN_TLS_SERVER_KEY` | Pas l'identité client | `/etc/brain/certs/tls.crt` / `tls.key` |
| `BRAIN_TLS_SERVER_NAME` | `brain-mvp.aegis-system.svc.cluster.local` | Doit correspondre au SAN du certificat serveur |
| `BRAIN_TLS_ENABLE` | Le client Gateway actuel exige TLS indépendamment de ce flag | Active l'écoute TLS de Brain |

Ces chemins configurés ne prouvent ni les montages effectifs, ni un handshake réussi.

---

## 🛡️ Validation et Dépannage

En cas d'erreur `context deadline exceeded` ou d'échec du handshake d'authentification, suivez ces étapes :

### 1. Vérifier les Racines de Confiance
Assurez-vous que les deux pods ont le bon `ca.crt` monté.
```bash
kubectl exec -it <nom_du_pod> -n aegis-system -- cat /etc/brain/certs/ca.crt
```

### 2. Inspecter la Validité des Certificats
Vérifiez l'expiration et les SAN des secrets générés :
```bash
kubectl get secret brain-server-tls -n aegis-system -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -text -noout
```

### 3. Inspection des Logs
Examinez les logs de démarrage des deux services et vérifiez un RPC authentifié.
Une variable configurée ne démontre pas à elle seule une connexion TLS réussie.

---

*Équipe Ingénierie Sécurité Aegis AI — 2026*
