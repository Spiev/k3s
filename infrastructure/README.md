# infrastructure/

Platform-level components managed by Flux CD — shared across all services.

Unlike `apps/`, these are not user-facing services but the building blocks everything else depends on.

```
infrastructure/
  cert-manager/     ← ClusterIssuer + shared SAN Certificate homelab-tls
  cert-manager-controller/ ← cert-manager HelmRelease (Renovate-tracked)
  cluster-vars/     ← cluster-specific variables (IPs, domains) — SOPS encrypted
  flux/             ← kustomize-controller patch to enable SOPS decryption
  metallb/          ← LoadBalancer IP pool for bare-metal services
  monitoring/       ← kube-prometheus-stack (Namespace, HelmRepository, HelmRelease) — see docs/decisions/cluster-monitoring.md
  storage/          ← StorageClass local-path-bulk (Server-Node 4 TB data NVMe)
  traefik/          ← Traefik ingress controller configuration
  k3s-version.env   ← pinned k3s version, tracked by Renovate for update notifications
```

## Deployment order

Flux deploys `cluster-vars` first (no dependencies), then `infrastructure` and `cert-manager` (both depend on `cluster-vars`; `cert-manager` also on `cert-manager-controller`). This ensures cluster-specific variables are available as substitution inputs before Traefik config is applied.

See `clusters/raspi/infrastructure.yaml` and `clusters/raspi/cluster-vars.yaml` for the Flux Kustomization definitions.
