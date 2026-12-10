# cert-manager

Intended to issue + auto-renew Let's Encrypt certs for the public services,
replacing the certbot container on the Docker host (edge flip). Not wired to any
ingress today — see [Certificates in use](#certificates-in-use).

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
> Server-Node (cutover). Until then it stays `pending` (expected). The shared
> `edge-bridge-cert` serves TLS. See the edge-flip plan.

## Certificates in use

Public ingress TLS uses exactly **one** certificate: `edge-bridge-cert`. It is a
Let's Encrypt certificate (originally issued by certbot, imported manually) that
contains all public hostnames as Subject Alternative Names (SANs). It is not a
wildcard certificate, and there are no per-host certificates — this is by
design, so internet clients get no certificate errors on any public hostname.
Every public Ingress references this secret in `tls[].secretName`.

cert-manager and the `letsencrypt-prod` ClusterIssuer are installed and `Ready`,
but not wired to any ingress. Because `edge-bridge-cert` is imported manually,
it does **not** auto-renew and must be renewed and re-imported by hand. Check
its expiry and SAN list with:

```bash
kubectl get secret edge-bridge-cert -A \
  -o jsonpath='{.data.tls\.crt}' | base64 -d \
  | openssl x509 -noout -dates -ext subjectAltName
```
