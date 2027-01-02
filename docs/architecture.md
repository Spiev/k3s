# Architecture Overview

---

## Hardware

| Node | Hostname | Role | RAM | NVMe |
|---|---|---|---|---|
| Raspi 5 "new" | `k3s` | Control Plane (Server-Node) | 8 GB | 256 GB OS + 4 TB data |
| Raspi 5 "old" | `k3s-a1` | Agent-Node — all workloads | 8 GB | 2 TB |

Both nodes are identical hardware (Raspberry Pi 5, 8 GB RAM). The Server-Node (`k3s`) runs the control plane. Traefik is pinned to the Agent-Node (`k3s-a1`) via `nodeSelector` so `externalTrafficPolicy: Local` preserves the real client IP (see `infrastructure/traefik/traefik-config.yaml`) — the Fritzbox forwards :80/:443 there. Every application workload, including Immich, also runs on `k3s-a1`.

---

## Big picture (current state)

```
                           Internet
                               │
                        ┌──────▼──────┐
                        │   Router    │  IPv4 NAT 80/443 → k3s-a1 (public A-only)
                        └──────┬──────┘
                               │
               ┌───────────────▼──────────────────────────────────────┐
               │                   k3s Cluster                        │
               │                                                      │
               │  ┌─────────────────────┐  ┌──────────────────────┐   │
               │  │  Server-Node (k3s)  │  │  Agent-Node (k3s-a1) │   │
               │  │  256 GB OS + 4 TB   │  │  2 TB NVMe           │   │
               │  │                     │  │                      │   │
               │  │  Control Plane      │  │  Traefik (Ingress)   │   │
               │  │  CoreDNS            │  │  [immich] (1.5 TB)   │   │
               │  │  cert-manager       │  │  [pihole] (DNS)      │   │
               │  │                     │  │  [freshrss]          │   │
               │  │                     │  │  [seafile]           │   │
               │  │                     │  │  [paperless]         │   │
               │  │                     │  │  [teslamate]         │   │
               │  │                     │  │  [homeassistant] ←┐  │   │
               │  └─────────────────────┘  │  [mosquitto]      │  │   │
               │                           └───────────────────┼──┘   │
               │                                               │      │
               │                                                      │
               └──────────────────────────────────────────────────────┘
                                                    │
                                            Zigbee USB dongle
                                            plugged into Agent-Node
```

There is no Docker Compose homelab anymore, and no separate nginx edge proxy — that migration is complete. Traefik on the Agent-Node is the single internet-facing entry point. From the internet that path is **IPv4 only** (Fritzbox NAT). Cluster dual-stack (pod/service ULA, node ULA) is for the LAN and in-cluster IPv6, not for public AAAA.

**Why not public IPv6:** the ISP prefix on a residential line is dynamic. The CPE has no NAT66, so inbound IPv6 is the node's global address (GUA). k3s ServiceLB / kube-proxy DNAT `:80`/`:443` only to the node's InternalIP. If that InternalIP is the GUA, every prefix change leaves Traefik advertising a dead address until someone rewrites `node-ip`. If InternalIP is the stable ULA instead, WAN packets to the live GUA never hit Traefik. There is no set-and-forget dual-stack publish with this CPE plus ServiceLB, so public DNS stays A-only and the Agent-Node InternalIP is LAN IPv4 plus ULA.

---

## Network: how a request flows through the cluster

```
Browser: https://<service>.example.com
         │
         ▼
    Router (Fritzbox) → IPv4 NAT 80/443 → Traefik (Agent-Node k3s-a1)
         │  Public DNS is A-only; the cluster stays dual-stack (ULA) for LAN/Matter.
         │  TLS termination (one shared Let's Encrypt SAN cert homelab-tls for
         │  all public hostnames, issued + renewed by cert-manager, Traefik
         │  default cert; see infrastructure/cert-manager/README.md)
         │  rate limiting + security headers + LAN-only IP allowlist via Traefik
         │  Middleware (infrastructure/traefik/traefik-middlewares.yaml)
         ▼
    Service (ClusterIP, cluster-internal)
         │
         ▼
    Pod (scheduled on the Agent-Node; only the control plane pins to
         the Server-Node)
         │
         ▼
    PVC → local-path volume → NVMe (on whichever node the pod lives on)
```

Brute-force/scanner protection (CrowdSec) is decided but not yet implemented — see [Decision: Ingress Security](decisions/ingress-security.md).

---

## Storage

`local-path-provisioner` (k3s built-in) stores data at `/var/lib/rancher/k3s/storage/<pvc-name>/` — directly on the **OS** NVMe, directly backupable with Restic. PVCs automatically get `nodeAffinity` for the node they were created on.

**Live (2026-12-29):** the Server-Node boots from a 256 GB NVMe. A second 4 TB NVMe is installed in a dual-slot HAT, formatted, and mounted at `/mnt/k3s-bulk` (fstab, `nofail`). Default `local-path` stays on the OS disk — do not bind-mount the 4 TB over `/var/lib/rancher/k3s/storage`. StorageClass `local-path-bulk` (Flux Kustomization `storage`) provisions on that data disk, Server-Node only.

Immich (~1.5 TB) and the other app volumes live on the Agent-Node's 2 TB NVMe. The 4 TB on the Server-Node is empty capacity, not the control-plane root.

→ [Storage Decision](decisions/storage.md) · [Immich Migration](services/immich.md) · [Backup & Restore](operations/backup-restore.md)

---

## GitOps: how changes reach the cluster

```
  Local laptop
       │  git push
       ▼
  GitHub repository (this repo)
       │
       │  Flux CD (running in the cluster) polls every 1 minute
       ▼
  Flux detects change → applies manifests
       │
       ▼
  k3s cluster (target state = Git state)
```

No webhook needed. Flux pulls actively — works behind NAT without a public IP for the cluster ingress.

Secrets are encrypted with SOPS + age and committed as `*.sops.yaml` files. Flux decrypts them in memory during reconciliation — decrypted values never touch disk or Git. → [SOPS + age](platform/sops.md)

**Not everything is Flux-managed.** The real per-service Ingress manifests (`apps/*/**-ingress.yaml`) are gitignored by design (they'd otherwise leak real hostnames into this public repo) and are applied manually via `kubectl apply -f` from a workstation copy — this is a known gap, tracked in `docs/security-hardening-notes.md` (local-only).

---

## Component overview

| Component | Type | Purpose | Where |
|---|---|---|---|
| k3s | Kubernetes distribution | Cluster orchestration | Both Raspi 5 nodes |
| Traefik | Ingress Controller | Internet-facing entry point, TLS, rate limiting, security headers | k3s built-in, pinned to Agent-Node (`k3s-a1`) |
| CoreDNS | DNS | Cluster-internal DNS | k3s built-in |
| Flannel | CNI | Pod networking | k3s built-in |
| MetalLB | Load Balancer | External IPs for services on bare metal (replaces k3s ServiceLB) | Installed via kubectl |
| local-path-provisioner | Storage | Persistent volumes directly on node filesystem | k3s built-in |
| cert-manager | Controller | Let's Encrypt TLS — issues and auto-renews the single shared SAN certificate `homelab-tls` (all public hostnames, by design), served by Traefik as its default certificate (`TLSStore default`); no per-Ingress annotation — see `infrastructure/cert-manager/README.md` | `cert-manager` namespace |
| Flux CD | GitOps | Automated deployment | Installed via flux CLI |
| SOPS + age | Tool | Secret encryption (built into kustomize-controller) | Flux built-in, age key bootstrapped manually |
| Prometheus + Grafana | Monitoring | Metrics & dashboards | kube-prometheus-stack |
| Ansible | Host/OS config | Firewall (UFW), sysctl — the layer below Flux | `ansible/`, see [Node Configuration](decisions/node-configuration.md) |

→ Current migration progress: [README — Migration Status](../README.md#migration-status)
