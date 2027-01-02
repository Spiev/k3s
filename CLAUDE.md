# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Private k3s (lightweight Kubernetes) infrastructure repository. Hardware: 2× Raspberry Pi 5 (8 GB RAM). Migration from the Docker-based homelab in `../docker-runtime` is complete — Docker Compose and its nginx/fail2ban edge proxy have been fully decommissioned.

## Architecture

- **OS**: Raspberry Pi OS Lite (64-bit, Trixie) — keeps native hardware tools (`raspi-config`, `vcgencmd`, `rpi-eeprom-update`)
- **Hardware**: 2× Raspberry Pi 5 (8 GB RAM) — Server-Node `k3s` (256 GB OS NVMe + 4 TB data NVMe at `/mnt/k3s-bulk`, control plane), Agent-Node `k3s-a1` (2 TB NVMe, all workloads incl. Immich and Traefik — joined the cluster after the Docker migration completed)
- **k3s**: both nodes joined, Agent-Node runs the workloads
- **local-path-provisioner** (k3s built-in) for persistent storage — files stored directly on node filesystem
- **Traefik** (k3s built-in) as ingress controller — the sole internet-facing entry point (public TLS uses one shared Let's Encrypt SAN certificate `homelab-tls` covering all public hostnames — not a wildcard, no per-host certs, by design. It is issued and auto-renewed by cert-manager (Flux HelmRelease in `infrastructure/cert-manager-controller`, Renovate-tracked; ClusterIssuer `letsencrypt-prod`, HTTP-01) as a single `Certificate` in `kube-system` (Flux-managed, Kustomization `cert-manager`; domain via SOPS variable `PUBLIC_DOMAIN` in `cluster-vars`) and served as Traefik's default certificate via `TLSStore default`; Ingresses set no `tls[].secretName`. Live since 2026-12-11, see `infrastructure/cert-manager/README.md`. Warning: do not add the `cert-manager.io/cluster-issuer` annotation per Ingress (that would create separate per-host certificates); a new public hostname goes into the `dnsNames` of `homelab-tls`.)
- **Flux CD** for GitOps (pull-based, bootstrapped from this repo)
- **SOPS + age** for encrypting secrets that can be committed to this public repo (built into Flux's kustomize-controller, no extra controller needed)

### Repository Structure

```
clusters/raspi/     ← Flux entrypoint for the cluster
apps/               ← per-service Kubernetes manifests (Deployments, PVCs, IngressRoutes, Secrets)
infrastructure/     ← shared infrastructure (cert-manager, Traefik config)
docs/               ← learning path and setup guides
```

## Services Migration Status

Current status is tracked in the [README — Migration Status](README.md#migration-status). All services have been migrated from `../docker-runtime`; that repo's Docker Compose stack is decommissioned.

## Conventions

- Commit messages: Conventional Commits (English)
- YAML indentation: 2 spaces
- All Kubernetes resources need `namespace` and `labels` set explicitly
- Service Namespaces must have `type: service` label — enables `kubectl get ns -l type=service` for bulk operations (e.g. shutdown)
- Secrets: always use SOPS (`sops --encrypt --in-place`), file suffix `*.sops.yaml`, never plain `Secret` objects in git
- Storage: default `storageClassName: local-path` (OS NVMe, `/var/lib/rancher/k3s/storage/<pvc-name>/`). Bulk data on the Server-Node 4 TB: `storageClassName: local-path-bulk` (path `/mnt/k3s-bulk`, node `k3s` only).
- **No Kustomize** — single manifest file per service (e.g. `apps/freshrss/freshrss.yaml`), Ingress in separate `*-ingress.yaml` excluded via `.gitignore`; deploy with `kubectl apply -f apps/<service>/`
