# Architecture Decision: Loki for Traefik access logs

**Date:** 2026-12-14
**Status:** Decided — implementation in `infrastructure/monitoring/`

---

## Context

kube-prometheus-stack (see [cluster-monitoring](cluster-monitoring.md)) gives
historical **metrics** (including Traefik request rates and 5xx). Traefik JSON
access logs exist only in the pod buffer (hours). That is not enough to answer
"which client, which path" after a scanner burst, and it is not CrowdSec.

**Hardware:** 2× Raspberry Pi 5, 8 GB. Server-Node (`k3s`) already runs
Prometheus/Grafana (~1.75 GB budget). Agent-Node (`k3s-a1`) carries apps +
Traefik. Loki must not land on a1.

---

## Decision

Add **Loki (monolithic / single binary) + Grafana Alloy** as a Traefik-only
log layer, Flux-managed next to kube-prometheus-stack.

### Sub-decisions

1. **Placement:** Loki and Alloy on the Server-Node (`nodeSelector`
   `kubernetes.io/hostname: k3s`). Alloy is a **Deployment**, not a DaemonSet —
   it tails Traefik via the Kubernetes API (`loki.source.kubernetes`), so it
   does not need to run on a1.
2. **Scope v1:** only `kube-system` Traefik container stdout (JSON access log).
   No other namespaces, no kube-events.
3. **Retention:** 7 days (`168h`), filesystem PVC **8 Gi** `local-path`.
   Revisit after measuring chunk size. **Not** in Restic (same as Prometheus:
   reproducible from Git; log history is disposable).
4. **Labels (cardinality):** `job=traefik`, `status`, `method`. Client IP, Host
   and Path stay **fields** in the JSON line. Alloy **drops** Flannel/Service
   CIDR at scrape (`10.42.` / `10.43.` / `fd42:` / `fd43:` — public k3s
   defaults). No live LAN/WAN addresses in public manifests. Cluster-internal
   hits are not WAN attacks; they stay out of the glance tile.
5. **Grafana:** Loki datasource via sidecar ConfigMap (`grafana_datasource=1`).
   Deep-dive dashboard **Ingress logs** (`uid: ingress-logs`). Cluster Health
   has **one** Stat tile (P0/P1, 15m, click-through). No extra text panel —
   P0/P1/P2 live in this ADR, not on the glance view.
6. **Criticality (Prio):**
   - **P0:** 5xx except `501` (Grafana quotas API is noise). Something broken.
   - **P1:** 401 / 403 / 429 — auth or rate-limit, maybe brute-force.
   - **P2:** 404 — scanner noise, collapsed on the Ingress logs dashboard.
   Ingress logs also has a table **By host and status** (`RequestHost` ×
   `401|403|404|429|5xx` including `501`, dashboard range, same CIDR
   filter). Glance stays P0+P1 only; `501` is not P0. No alert on the table.
   Glance tile and default Ingress view = P0+P1. Yellow from 5 events/15m,
   red from 20.
7. **Not CrowdSec:** Loki is look-back. Bans stay a separate ADR
   ([ingress-security](ingress-security.md)).
8. **Secrets:** none. In-cluster Loki without auth; Grafana remains LAN-only.
9. **Caches/canary/gateway/minio:** off. Query Grafana → `loki:3100` directly.
   Memcached sidecars would blow the RAM budget.

---

## Alternatives

- **Keep kubectl logs only** — rejected, no history.
- **Promtail DaemonSet** — rejected, extra footprint on a1; Alloy Deployment
  on k3s is enough for one Traefik pod.
- **k8s-monitoring umbrella chart** — rejected, too many collectors for v1.
- **Ship all pod logs** — rejected on 8 GB / 75% disk.

---

## Consequences

- Flux Kustomization `monitoring` already watches `./infrastructure/monitoring/`.
- Server-Node working set grows by roughly 400–650 Mi (limits: Loki 512 Mi,
  Alloy 128 Mi). Disk +8 Gi.
- Cluster Health stays a traffic light. Deep-dive is `/d/ingress-logs`.
- Follow-up (not v1): longer retention, cert-manager/Pi-hole logs, Alertmanager
  rules on P0, CrowdSec.

---

## Update 2026-12-14 — edge filter in LogQL

Alloy `stage.drop` with a `^`-anchored regex did not drop `fd42:` / `10.42.` as
intended. Dashboards (Cluster Health P0/P1, Ingress logs, Ingress traffic Who)
now exclude those prefixes in LogQL with the unanchored form
`(10[.]42[.]|10[.]43[.]|fd42:|fd43:)`. Alloy drop uses the same pattern. Old
chunks in Loki still contain cluster ClientHosts until retention expires.
