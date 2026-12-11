# cert-manager

Issues + auto-renews Let's Encrypt certs for the public services, replacing the
certbot container on the Docker host (edge flip). Since 2026-12-11 it issues the
single shared SAN certificate for all public hostnames — see
[Certificates in use](#certificates-in-use) and the [Roadmap](#roadmap).

Everything is Flux-managed:

- **Controller:** HelmRelease `cert-manager` (chart from `charts.jetstack.io`) in
  `infrastructure/cert-manager-controller/`, Kustomization
  `cert-manager-controller`. Renovate tracks the chart version (flux manager).
  CRDs are part of the release (`crds.enabled`) and are never deleted
  (`crds.keep`). Namespace and HelmRelease are prune-disabled.
- **Configuration:** this directory, Kustomization `cert-manager`
  (`clusters/raspi/cert-manager.yaml`), which depends on `cluster-vars` and
  `cert-manager-controller`:

| File | Content |
|------|---------|
| `letsencrypt-prod.yaml` | `ClusterIssuer` `letsencrypt-prod` (HTTP-01 via Traefik) |
| `homelab-tls.yaml` | the shared SAN `Certificate` `homelab-tls` |
| `../traefik/traefik-tlsstore.yaml` | `TLSStore default` → `homelab-tls` (Kustomization `infrastructure`) |

Private values come from the SOPS-encrypted `cluster-vars` Secret
(`infrastructure/cluster-vars/cluster-vars.sops.yaml`) via Flux substitution:
`PUBLIC_DOMAIN` (hostnames are `<prefix>.${PUBLIC_DOMAIN}`) and `ACME_EMAIL`.
Strict substitution: both must be defined, or the Kustomization fails. Issuer
and Certificate carry `kustomize.toolkit.fluxcd.io/prune: disabled`, so
deleting a file from git never deletes them (that would break public TLS).

## Install / upgrade

Via Flux: bump `version` in the HelmRelease (Renovate opens the PR). Read the
cert-manager release notes before a minor/major upgrade.

History: until 2026-12-11 cert-manager was installed from the static release
manifest (`kubectl apply -f …/v1.21.2/cert-manager.yaml`). Helm adopted the
existing resources (same names, release `cert-manager` in namespace
`cert-manager`) after these annotations/labels were set on every object of that
manifest (except the Namespace):

```bash
kubectl annotate <kind> <name> [-n <ns>] --overwrite \
  meta.helm.sh/release-name=cert-manager meta.helm.sh/release-namespace=cert-manager
kubectl label <kind> <name> [-n <ns>] --overwrite app.kubernetes.io/managed-by=Helm
```

## Certificates in use

Public ingress TLS uses exactly **one** certificate: `homelab-tls` in
`kube-system`, a Let's Encrypt certificate issued and auto-renewed by
cert-manager (`letsencrypt-prod`, HTTP-01). It contains all public hostnames as
Subject Alternative Names (SANs). It is not a wildcard certificate, and there
are no per-host certificates — this is by design, so internet clients get no
certificate errors on any public hostname.

How Traefik serves it: a `TLSStore` named `default` in `kube-system` sets
`homelab-tls` as Traefik's default certificate. Public Ingresses keep `tls.hosts`
and `router.tls: "true"` but set **no** `tls[].secretName`. Traefik selects a
certificate by SNI from all certificates that routers reference, and falls back
to the default certificate only if none matches. Any `secretName` would win
for its host.

Side effect: the LAN-only `*.fritz.box` TLS Ingresses also get `homelab-tls`
(name mismatch → browser warning, accepted for these apps, like Traefik's
self-signed cert before).

Check status, expiry and SAN list:

```bash
kubectl -n kube-system get certificate homelab-tls
kubectl -n kube-system get secret homelab-tls \
  -o jsonpath='{.data.tls\.crt}' | base64 -d \
  | openssl x509 -noout -issuer -dates -ext subjectAltName
```

**New public hostname:** add `<prefix>.${PUBLIC_DOMAIN}` to `dnsNames` in
`homelab-tls.yaml` and merge — Flux applies it, cert-manager reissues the
certificate. The new Ingress gets `tls.hosts` without a `secretName`.

> **Warning:** Do **not** add the `cert-manager.io/cluster-issuer` annotation
> to individual Ingresses. cert-manager would then create one `Certificate` per
> annotated Ingress, in that Ingress's namespace, covering only that Ingress's
> host(s) — i.e. separate per-host certificates instead of the shared SAN
> certificate.

History: until 2026-12-11 the manually imported certbot certificate
`edge-bridge-cert` (copied into each app namespace) served public TLS. It
expired on 2026-12-11 11:24 UTC and its secrets were deleted after the switch.
A leftover test hostname was dropped from the SAN list at that point.

## Roadmap

Target state: **one** cert-manager `Certificate` `homelab-tls` in `kube-system`
(the Traefik namespace) whose `dnsNames` contain every public hostname. A
`TLSStore` named `default` makes it Traefik's default certificate, and no
Ingress sets `tls[].secretName` any more. Traefik then serves the same SAN cert
for every public hostname, and cert-manager renews it automatically (at 2/3 of
its lifetime).

Why every Ingress must drop `secretName`: Traefik loads all certificates that
routers reference and selects one by SNI **before** it falls back to the default
certificate. A stale `edge-bridge-cert` that is still referenced would keep
winning for its hostnames, even after it has expired.

### Phase 0 — switch the edge ✅ done 2026-12-11

1. **Pre-checks:** the ClusterIssuer is `Ready`. The Fritzbox forwards :80 to
   the Server-Node. Every public hostname resolves publicly to the home IP.
   Decide the SAN list: all public Ingress hosts, and only those (see
   `docs/security-hardening-notes.md`, local-only, for the real names).
2. **Issue the certificate.** Apply the `Certificate` (see the template below)
   and wait:
   `kubectl -n kube-system wait certificate/homelab-tls --for=condition=Ready --timeout=10m`.
   If it hangs, debug with `kubectl get order,challenge -A` and
   `kubectl describe challenge -A`. Typical causes are port 80 not reaching
   Traefik or a DNS name that points elsewhere. HTTP-01 runs through the
   existing catch-all redirect, which excludes `/.well-known/acme-challenge/`.
   Users see no change in this step.
3. **Make it the default certificate.** Apply the `TLSStore default` (template
   below). Side effect: the LAN-only `*.fritz.box` TLS Ingresses now get this
   cert instead of Traefik's self-signed one. That is still a name-mismatch
   warning, which was accepted for these apps.
4. **Switch the Ingresses.** Remove `secretName: edge-bridge-cert` from the
   `tls:` block of every public Ingress: freshrss, homeassistant, immich,
   paperless (2×) and seafile. Keep `tls.hosts` and the `router.tls`
   annotation. Change the local `*-ingress.yaml` files and re-apply them. For
   Ingresses without a local file, recreate the file from the live object first
   (`kubectl get ingress … -o yaml`) so that live and local do not drift.
5. **Verify.** For each host, run
   `openssl s_client -connect <host>:443 -servername <host> </dev/null 2>/dev/null | openssl x509 -noout -issuer -dates -ext subjectAltName`.
   Test from outside (mobile data) as well, because LAN clients reach Traefik
   via split DNS.
6. **Clean up.** Delete the five `edge-bridge-cert` secrets.

### Phase 1 — repo and docs consistency

- ✅ Ingress `*.example` templates: no `secretName`, no commented-out
  `cert-manager.io/cluster-issuer` annotation.
- ✅ `CLAUDE.md`, `docs/architecture.md`,
  `docs/decisions/ingress-connection-limiting.md`, this README and
  `docs/security-hardening-notes.md` updated.
- ✅ Local `*-ingress.yaml` files re-exported from the live cluster (the
  paperless one had drifted; freshrss/homeassistant/immich had none).
- ✅ `Certificate`, `ClusterIssuer` and `TLSStore` are Flux-managed; domain
  and ACME email via SOPS variables in `cluster-vars` (best practice for
  public GitOps repos: domain encrypted, subdomain prefixes in clear text —
  hostnames are public anyway via DNS and Certificate Transparency logs).

### Phase 2 — expiry monitoring

Let's Encrypt no longer sends expiry emails (discontinued 2025), so expiry must
be monitored independently:

- Scrape cert-manager metrics (PodMonitor on port 9402) and add an alert on
  `certmanager_certificate_expiration_timestamp_seconds - time() < 14d` and on
  `certmanager_certificate_ready_status{condition="False"} == 1`.
- External check: certificate expiry in the uptime monitor (see
  `docs/decisions/uptime-monitoring.md`).

### Phase 3 — cert-manager via Flux + Renovate ✅ done 2026-12-11

- HelmRelease in `infrastructure/cert-manager-controller/`, existing resources
  adopted by Helm (see [Install / upgrade](#install--upgrade)).
