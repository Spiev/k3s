# cert-manager

Issues + auto-renews Let's Encrypt certs for the public services, replacing the
certbot container on the Docker host (edge flip). Wiring it to the ingresses is
the planned next step for the evening of 2026-12-10 — see
[Certificates in use](#certificates-in-use).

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

```bash
cp cluster-issuer.yaml.example cluster-issuer.yaml   # set EMAIL
kubectl apply -f cluster-issuer.yaml
```

> **Timing:** the issuer can be applied anytime, but a `Certificate` only goes
> `Ready` once Traefik holds :80 — i.e. AFTER the Fritzbox forward points at the
> Server-Node (cutover). Until then it stays `pending` (expected). Until
> cert-manager is wired to the ingresses, the shared `edge-bridge-cert` serves
> TLS. See the edge-flip plan.

## Certificates in use

Public ingress TLS currently uses exactly **one** certificate:
`edge-bridge-cert`. It is a Let's Encrypt certificate (originally issued by
certbot, imported manually) that contains all public hostnames as Subject
Alternative Names (SANs). It is not a wildcard certificate, and there are no
per-host certificates — this is by design, so internet clients get no
certificate errors on any public hostname. Every public Ingress references this
secret in `tls[].secretName`.

cert-manager (v1.21.2) and the `letsencrypt-prod` ClusterIssuer (HTTP-01 via
Traefik) are installed and `Ready`. Wiring cert-manager to the ingresses —
migrating from the manually imported `edge-bridge-cert` to cert-manager-issued,
auto-renewed certificates — is the planned next step for the evening of
2026-12-10. Until then, `edge-bridge-cert` serves public TLS. Because it is
imported manually, it does **not** auto-renew until cert-manager takes over.
Check its expiry and SAN list with:

```bash
kubectl get secret edge-bridge-cert -A \
  -o jsonpath='{.data.tls\.crt}' | base64 -d \
  | openssl x509 -noout -dates -ext subjectAltName
```

> **Warning:** Do **not** uncomment the `cert-manager.io/cluster-issuer`
> annotation on the individual Ingresses. cert-manager would then create one
> `Certificate` per annotated Ingress, in that Ingress's namespace, covering
> only the host(s) listed in that Ingress — i.e. five separate per-host
> certificates (one per Ingress/namespace) instead of the single shared SAN
> certificate. The planned approach is one shared `Certificate` (e.g.
> `homelab-tls` in `kube-system`, the Traefik namespace) whose `dnsNames` list
> all public hostnames, used by Traefik as its default certificate (TLSStore
> default). Note: an Ingress that sets `tls[].secretName` (today
> `edge-bridge-cert`) serves that secret instead of Traefik's default
> certificate.

Example only — not a committed manifest:

```yaml
# Example: one shared SAN Certificate for all public hostnames
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: homelab-tls
  namespace: kube-system
spec:
  secretName: homelab-tls
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  dnsNames:
    - <public-hostname-1>
    - <public-hostname-2>
    # ... all public hostnames
```
