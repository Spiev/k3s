# Architecture Decision: local-path instead of Longhorn

**Date:** 2026-04-06
**Status:** Decided

> **Update 2026-09-12 — hardware change, decision unchanged.** A 4 TB NVMe was
> added to the Server-Node (replacing its 256 GB). The node/disk layout below now
> reads: Server-Node 4 TB, Agent-Node 2 TB. The storage-heavy service (Immich)
> now lands on the **Server-Node** (largest disk) via `nodeSelector`, not the
> Agent-Node as the original constraints assumed. This does **not** change the
> local-path-vs-Longhorn decision — services are still pinned per node, so
> Longhorn's replication/migration still adds no value. Only the *which node gets
> the big volume* mapping flipped. See [architecture.md](../architecture.md) and
> [immich.md](../services/immich.md) for the current placement.
>
> **Update 2026-12-29 — 4 TB is a second disk, not the boot disk.** The Server-Node
> still boots from the 256 GB NVMe. The 4 TB NVMe is in a dual-slot HAT, formatted
> and mounted at `/mnt/k3s-bulk`. Default `local-path` remains on the OS disk.
> Immich stayed on the Agent-Node. local-path vs Longhorn is unchanged.
>
> **Update 2026-12-31 — StorageClass `local-path-bulk`.** A second local-path
> provisioner (`rancher.io/local-path-bulk`) serves `/mnt/k3s-bulk` on the
> Server-Node only. Default class is still `local-path`. Bound PVCs cannot
> change class in place.

---

## Context

Longhorn was chosen as the storage backend during initial setup. After running two services (FreshRSS, Pi-hole), the decision was revisited.

**Constraints:**

- Two Raspberry Pi 5 nodes with different NVMe sizes (256 GB / 2 TB)
- Services must be explicitly pinned to nodes anyway — either due to hardware (Zigbee dongle, 2 TB for Immich) or storage capacity
- The Agent-Node is not yet part of the cluster at the time of this decision
- DNS redundancy is handled via two Pi-hole instances with a MetalLB VIP, not via storage replication

---

## Decision

**local-path-provisioner** (k3s built-in) instead of Longhorn.

---

## Evaluation of Alternatives

| Option | Replication | ARM64 | Complexity | Assessment |
|---|---|---|---|---|
| `local-path` (k3s built-in) | ❌ | ✅ | minimal | ✅ Chosen |
| Longhorn | ✅ | ✅ | medium | Overkill — see below |
| Rook/Ceph | ✅ | ✅ | very high | Overkill for 2 nodes |
| NFS | ❌ (SPOF) | ✅ | low | No |

---

## Rationale

**Why Longhorn adds no value here:**

1. **Services are pinned anyway.** Every service is assigned to a fixed node due to hardware or storage constraints. Longhorn's strength (pods can migrate between nodes, data follows automatically) is irrelevant here.

2. **Backup is simpler without Longhorn.** `local-path` stores files directly on the filesystem (`/var/lib/rancher/k3s/storage/<pvc-name>/`) — readable like Docker volumes. Longhorn stores data in its own block-device format, which is not directly accessible. With `local-path`, Restic can back up files directly.

3. **No automatic failover needed.** Manual migration on node failure is acceptable for a 2-node homelab. Automatic failover only pays off with real HA requirements.

4. **Longhorn complexity without benefit:** iSCSI driver, a dedicated namespace with ~30 pods, LUKS encryption via custom crypto secrets, buggy `fromBackup` integration — all overhead with no concrete benefit in single-node operation.

**When Longhorn would make sense:**
- Automatic pod failover between nodes is a hard requirement
- Both nodes are running productively in the cluster
- Services are allowed to move dynamically between nodes

Both nodes now run productively in the cluster (Agent-Node `k3s-a1` joined
after the Docker migration completed), but automatic pod failover between
nodes still isn't a requirement here — so this decision stands as-is.
Longhorn remains an option to revisit only if that requirement changes.

---

## Consequences

- PVCs automatically receive `nodeAffinity` for the node on which they were created → technically enforces what was already planned
- "Moving" a service means: delete PVC, copy data, recreate — a manual operation
- Backup: Restic backs up files directly from the filesystem, no snapshot mechanism required
- DNS redundancy: two Pi-hole instances (one per node) behind a MetalLB VIP — storage backend is irrelevant for this
- **No Longhorn migration needed:** The decision was made before any Longhorn deployment. FreshRSS and Pi-hole were set up directly with `local-path` — no data migration was required.

---

## Next: [SOPS + age](../platform/sops.md)
