# 🔐 Zero Trust Infrastructure: mTLS & internal Security

Aegis AI targets a **Zero Trust** networking model. Internal mTLS is **partial**,
not a blanket guarantee for the cluster. The Gateway gRPC client requires mTLS;
Brain validates client certificates when its TLS listener is enabled. Verify the
running configuration, mounted certificates and trust roots before a pilot.

---

## 🏗️ The Dual-Path Trust Model

Aegis uses a layered security approach for traffic:

1. **Edge Security (Ingress TLS)**: Public traffic reaching our Nginx Ingress is secured using standard TLS certificates (managed by **Cert-Manager** with Let's Encrypt or corporate CAs).
2. **Internal Security**: Gateway-to-Brain gRPC uses mTLS when correctly configured.
   This does not establish mTLS for Temporal, data stores or every worker.

```mermaid
graph LR
    User([User Workspace]) -- "HTTPS (Ingress TLS)" --> Nginx[Nginx Ingress]
    Nginx -- "HTTP upstream (verify ingress configuration)" --> Gateway[API Gateway]
    Gateway -- "mTLS (Internal CA)" --> Brain[Brain Orchestrator]
```

---

## 🛠️ Key Components

### 1. Internal Root CA
The root of all trust for service-to-service communication. This CA is used to sign certificates for:
- **Server Identity**: Proves the Brain is really the Brain.
- **Client Identity**: Proves the Gateway is authorized to speak to the Brain.

### 2. Cert-Manager
Can manage certificate issuance and renewal when the Issuer and Certificate
resources are installed. Check renewal, Secret mounts and application reloads;
the presence of cert-manager alone does not establish effective rotation.

### 3. Envoy Sidecars (Future)
While current mTLS is handled at the application layer (Go/Python), future versions of Aegis will leverage **Cilium Service Mesh** or **Envoy** to handle this transparently.

---

## 🚦 Internal mTLS Flow

When the `API-Gateway` connects to the `Brain`:

1. **Server Hello**: The Brain presents its certificate signed by the Internal CA.
2. **Client Validation**: The Gateway verifies the Brain's certificate against the Internal CA root.
3. **Client Hello**: The Gateway presents its own certificate.
4. **Server Validation**: With TLS enabled, Brain requires a certificate signed by
   its configured CA. Do not infer a separate application-level CN/SAN authorization
   allowlist from chain validation alone.
5. **Secure Handshake**: A bi-directional encrypted tunnel is established.

---

## ⚙️ Configuration (Helm)

The current MVP values configure environment variables and Secret mounts, not a
generic `tls` block. See `kubernetes/envs/mvp/{api-gateway,brain}/values.yaml`.

| Variable | Gateway | Brain |
| --- | --- | --- |
| `BRAIN_TLS_CA_CERT` | `/etc/brain/certs/ca.crt` | `/etc/brain/certs/ca.crt` |
| `BRAIN_TLS_CLIENT_CERT` / `BRAIN_TLS_CLIENT_KEY` | `/etc/brain/certs/tls.crt` / `tls.key` | Not used for the server identity |
| `BRAIN_TLS_SERVER_CERT` / `BRAIN_TLS_SERVER_KEY` | Not used for the client identity | `/etc/brain/certs/tls.crt` / `tls.key` |
| `BRAIN_TLS_SERVER_NAME` | `brain-mvp.aegis-system.svc.cluster.local` | Must match the server certificate SAN |
| `BRAIN_TLS_ENABLE` | Current Gateway client requires TLS regardless of this flag | Enables Brain's TLS listener |

These are configured paths, not proof of effective mounts or a successful handshake.

---

## 🛡️ Validation & Troubleshooting

If you encounter `context deadline exceeded` or an authentication handshake failure, follow these steps:

### 1. Verify Trust Roots
Ensure both pods have the correct `ca.crt` mounted.
```bash
kubectl exec -it <pod_name> -n aegis-system -- cat /etc/brain/certs/ca.crt
```

### 2. Inspect Certificate Validity
Check the expiration and SANs of the generated secrets:
```bash
kubectl get secret brain-server-tls -n aegis-system -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -text -noout
```

### 3. Log Inspection
Inspect both services' startup logs and verify an authenticated RPC. A configured
environment variable alone does not demonstrate a successful TLS connection.

---

*Aegis AI Security Engineering Team — 2026*
