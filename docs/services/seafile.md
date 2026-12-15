# Seafile

Prerequisite: [SOPS + age](../platform/sops.md) must be set up.

Seafile is a self-hosted file sync and share platform. The stack consists of four pods: Seafile (`seafile-mc`), MariaDB, Redis, and Collabora Online (browser-based office document editing).

---

## Architecture

```
                       [Ingress/Traefik] — Host: seafile.example.com
                              │
              ┌───────────────┴────────────────────┐
              │ / (default)                         │ /browser, /cool, /hosting
              ▼                                      ▼
[Service: seafile]  →  [Pod: seafile-mc]     [Service: collabora] → [Pod: collabora]
                              │  mariadb.seafile.svc.cluster.local:3306
                              │  redis.seafile.svc.cluster.local:6379
                              │  WOPI discovery: https://<public-hostname>/hosting/discovery
                              │  (via Ingress, not the internal collabora Service — see below)
                              ▼
                    [Service: mariadb]  →  [Pod: mariadb]
                    [Service: redis]    →  [Pod: redis]
                                                │
                              ┌─────────────────┘
                              ▼
                    [PVC: mariadb-data]   [PVC: seafile-data]
                    (local-path)          (local-path)
```

`seafile-mc` contains both Seafile and Seahub. **Redis** is required as cache provider since Seafile 13. **Collabora** is stateless (no PVC) and shares the Seafile hostname via path-based Ingress routing — see [Collabora / Online-Office-Editing](#collabora--online-office-editing) below.

---

## Manifest overview

```
apps/seafile/
├── seafile.yaml                  ← Namespace, PVCs, StatefulSet (MariaDB), Deployments (Seafile, Redis, Collabora), Services
├── seafile-secrets.sops.yaml     ← all Secrets SOPS-encrypted
├── seafile-ingress.yaml          ← .gitignore (hostname stays local)
└── seafile-ingress.yaml.example  ← Ingress template (Seafile + Collabora paths)
```

**MariaDB runs as a StatefulSet** to get a stable, predictable pod name (`mariadb-0`) — standard practice for databases in Kubernetes.

**Startup order** is enforced via init containers: Seafile waits for MariaDB and Redis to be ready before starting.

---

## Secrets (SOPS)

| Key | Value |
|---|---|
| `MYSQL_ROOT_PASSWORD` | MariaDB root password |
| `MYSQL_PASSWORD` | Seafile DB user password |
| `SEAFILE_ADMIN_EMAIL` | Seafile admin email |
| `SEAFILE_ADMIN_PASSWORD` | Seafile admin password |
| `SEAFILE_SERVER_HOSTNAME` | Public hostname (e.g. `seafile.fritz.box`) — also used by Collabora (`net.server_hostname`, WOPI host allowlist), see below |
| `JWT_PRIVATE_KEY` | JWT signing key — `openssl rand -base64 40` |

Always use `stringData` — values are readable after decryption, no base64 step needed (see [SOPS — base64 trap](../platform/sops.md#️-base64-trap--never-use-kubectl-create---dry-run-for-sops-secrets)).

```bash
cat > apps/seafile/seafile-secrets.sops.yaml <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: seafile-secrets
  namespace: seafile
  labels:
    app: seafile
    managed-by: flux
stringData:
  MYSQL_ROOT_PASSWORD: "<password>"
  MYSQL_PASSWORD: "<password>"
  SEAFILE_ADMIN_EMAIL: "<your-email>"
  SEAFILE_ADMIN_PASSWORD: "<password>"
  SEAFILE_SERVER_HOSTNAME: "<hostname>"
  JWT_PRIVATE_KEY: "$(openssl rand -base64 40)"
EOF

sops --encrypt --in-place apps/seafile/seafile-secrets.sops.yaml
```

---

## Deploy

```bash
# 1. Prepare ingress
cp apps/seafile/seafile-ingress.yaml.example apps/seafile/seafile-ingress.yaml
# Fill in hostname, then:
kubectl apply -f apps/seafile/seafile-ingress.yaml

# 2. Commit and push → Flux reconciles automatically
git add apps/seafile/seafile-secrets.sops.yaml
git commit -m "feat(seafile): add encrypted secrets"
git push

# 3. Optional: trigger reconciliation manually
flux reconcile kustomization apps --with-source
```

Watch pod status:
```bash
kubectl get pods -n seafile -w
```

First startup takes ~1–2 minutes while Seahub initialises. The admin account is accessible via the web UI afterwards.

---

## Collabora / Online-Office-Editing

Architecture decision: [Collabora Online instead of OnlyOffice](../decisions/online-office.md). Documents (`.odt`, `.docx`, `.xlsx`, `.pptx`, …) open and save directly in the browser via the WOPI protocol — no download/upload round-trip.

**No new hostname, no new certificate.** Collabora is reachable under the *same* domain as Seafile — Collabora natively serves its own routes under the top-level paths `/browser`, `/cool`, `/hosting`, so Traefik just needs three extra path rules pointing at the `collabora` Service (see `seafile-ingress.yaml.example`). Traefik handles the whole domain (any path) directly and sets the WebSocket upgrade headers Collabora needs — no separate edge proxy involved.

- **`OFFICE_WEB_APP_BASE_URL` must be the public URL** (`https://<SEAFILE_SERVER_HOSTNAME>/hosting/discovery`), *not* the internal `collabora.seafile.svc` service name — despite the official Seafile manual's same-host example using the internal name. Seahub does not use the host embedded in Collabora's own discovery-XML response (`urlsrc`) to build the editor iframe URL; it reuses the host from `OFFICE_WEB_APP_BASE_URL` directly. Pointing it internally makes the *browser* try to resolve `collabora:9980` itself, which fails outside the cluster. This is reachable from the Seafile and Collabora pods too in this setup because local DNS (Pi-hole) resolves the public hostname to a LAN address (dual-stack: both an A and an AAAA record) — this requires working pod-egress NAT for **both** IPv4 and IPv6, see the `flannel-ipv6-masq` note in [k3s-install.md](../platform/k3s-install.md#1-create-the-configuration). Without it, WOPI calls that happen to resolve to the AAAA record hang for ~30s instead of connecting — this was the cause of intermittent "can't open/save document" errors after the initial rollout.
- Collabora's own `--o:net.server_hostname` (`extra_params`) still needs to be the same public hostname, so the discovery XML itself is internally consistent — some other WOPI-host implementations (unlike Seahub, per the above) do read the host from there.
- No shared JWT secret is needed between Seafile and Collabora. Seahub issues a WOPI access token per edit session (`WOPI_ACCESS_TOKEN_EXPIRATION`, **10 h**). Collabora's own auth is the WOPI host allowlist (`storage.wopi.host`). The existing `JWT_PRIVATE_KEY` is Seafile's internal Seahub↔fileserver auth, unrelated to Collabora. **Symptom if the token is 30 min:** after a long edit, Collabora `savefailed` / WOPI Lock **409** (token gone from Redis, leftover lock). Seahub has no refresh-token; bump the TTL (init-container `sed` in `seafile.yaml`).
- Collabora is **stateless** — no PVC, no database. `resources.limits` are set (2 GiB / 2 CPU) so a runaway rendering session can't starve the node; see the [ADR](../decisions/online-office.md) for the RAM budget this was sized against.
- Placement stays flexible — no `nodeAffinity`. If a third node joins later, it's a one-line `nodeSelector` change.
- Admin console is disabled (`--o:admin_console.enable=false`) — not needed for 1–3 home users, avoids an extra login surface.

```bash
kubectl logs -n seafile deploy/collabora        # watch for "Unauthorized WOPI host" during setup
kubectl exec -n seafile deploy/seafile -- curl -s -o /dev/null -w '%{http_code}\n' https://<hostname>/hosting/discovery
```

**Redis caches the resolved editor URL per file extension** (`wopi_edit_<ext>`, `wopi_view_<ext>`, TTL ~7 days) — Seahub doesn't refetch Collabora's discovery XML on every file open. If `OFFICE_WEB_APP_BASE_URL` (or the hostname) ever changes, a plain pod restart is **not enough**: the stale URL survives in Redis independently of the Seafile pod's lifecycle. Clear it explicitly:

```bash
kubectl exec -n seafile deploy/redis -- sh -c "redis-cli --scan --pattern ':1:wopi_*' | xargs redis-cli DEL"
```

---

## Notes

- **`SEAFILE_SERVER_PROTOCOL`** must be set in the Deployment (`http` or `https`) — without it the image generates incorrect `SERVICE_URL` and `FILE_SERVER_ROOT` values, causing upload errors in the browser.
- **`seafile-secrets.sops.yaml`** must not contain k8s runtime metadata (`uid`, `resourceVersion`, `creationTimestamp`) — these cause conflicts during Flux apply.
- **Readiness Probe**: The pod stays at `0/1` for up to ~2 minutes while Seahub starts. This is normal.
- **Collabora `OFFICE_WEB_APP_BASE_URL`**: must be the public hostname, not the internal service name — see above. Symptom if wrong: browser error "server not found" / "kann sich nicht mit `collabora:9980` verbinden" when opening a document.
- **Traefik entry-point timeout**: `readTimeout`/`writeTimeout` on the `web`/`websecure` entrypoints (`infrastructure/traefik/traefik-config.yaml`) are total-duration timeouts covering long-idle Collabora editing sessions too. `writeTimeout` is 3600s, so large full downloads over the home uplink finish. `readTimeout` stays at 300s; web uploads are chunked (`ENABLE_RESUMABLE_FILEUPLOAD`) so they fit within it. See [Ingress Connection Limiting](../decisions/ingress-connection-limiting.md).
- **Rate limit**: the ingress uses `rate-limit-seafile` (100 req/s, burst 200), not `rate-limit-general`. Safari streams videos as many small range requests (~70 req/s peak), and the general limit returned 429s that stalled playback.
