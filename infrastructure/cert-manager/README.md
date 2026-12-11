# cert-manager

Issues + auto-renews Let's Encrypt certs for the public services, replacing the
certbot container on the Docker host (edge flip). Since 2026-12-11 it issues the
single shared SAN certificate for all public hostnames — see
[Certificates in use](#certificates-in-use) and the [Roadmap](#roadmap).

Installed from the **static release manifest** (no Helm — the cluster has no Helm
tooling; plain manifests match the repo style and stay Flux-portable later).
Only the `ClusterIssuer` is a committed manifest here.

## Install

Version is pinned (bump deliberately; mirror the `k3s-version.env` idea).

```bash
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.21.2/cert-manager.yaml
kubectl -n cert-manager wait --for=condition=Available deploy --all --timeout=120s
```

## Issuer

`cluster-issuer.yaml` (real file, gitignored — holds the ACME account email) is
derived from `cluster-issuer.yaml.example`. HTTP-01 solver via Traefik.
`homelab-tls.yaml` (real file, gitignored — holds the real hostnames) contains
the `Certificate` and the `TLSStore`, see [Templates](#templates).

```bash
cp cluster-issuer.yaml.example cluster-issuer.yaml   # set EMAIL
kubectl apply -f cluster-issuer.yaml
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

**New public hostname:** add it to `dnsNames` in `homelab-tls.yaml`, then run
`kubectl apply -f homelab-tls.yaml`. cert-manager reissues the certificate. The
new Ingress gets `tls.hosts` without a `secretName`.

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
- Open: decide where the `Certificate`/`TLSStore` live. They contain the real
  hostnames, so either keep them local-only (gitignored, like the Ingresses) or
  make them Flux-managed via a hostname variable in `cluster-vars` (SOPS)
  plus a Flux Kustomization for `infrastructure/cert-manager`.

### Phase 2 — expiry monitoring

Let's Encrypt no longer sends expiry emails (discontinued 2025), so expiry must
be monitored independently:

- Scrape cert-manager metrics (PodMonitor on port 9402) and add an alert on
  `certmanager_certificate_expiration_timestamp_seconds - time() < 14d` and on
  `certmanager_certificate_ready_status{condition="False"} == 1`.
- External check: certificate expiry in the uptime monitor (see
  `docs/decisions/uptime-monitoring.md`).

### Phase 3 — optional

- Move the cert-manager install itself to Flux (HelmRelease or the static
  manifest under a Kustomization) and let Renovate track the version.

### Templates

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: homelab-tls
  namespace: kube-system
  labels:
    app: cert-manager
spec:
  secretName: homelab-tls
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  privateKey:
    rotationPolicy: Always
  dnsNames:
    - <public-hostname-1>
    - <public-hostname-2>
    # ... all public Ingress hostnames
---
apiVersion: traefik.io/v1alpha1
kind: TLSStore
metadata:
  name: default          # Traefik only honours a TLSStore named "default"
  namespace: kube-system # must be the namespace of the secret
  labels:
    app: traefik
spec:
  defaultCertificate:
    secretName: homelab-tls
```
