# Architecture Decision: No per-IP connection limiting (inFlightReq) in Traefik

**Date:** 2026-05-10
**Status:** Decided

---

## Context

nginx enforced `limit_conn` per service (10–20 concurrent connections per IP) to protect against connection exhaustion on fixed hardware. Traefik's equivalent is the `inFlightReq` middleware, which limits concurrent in-flight requests per IP.

**Constraints:**

- Single-node cluster (pi2, Raspberry Pi 5) — no auto-scaling
- CrowdSec + rate limiting are part of the middleware stack (see `ingress-security.md`)
- Immich gallery view generates a high number of parallel requests from a single client IP under normal use

---

## Decision

**Do not use `inFlightReq`** in any IngressRoute middleware chain.

---

## Evaluation of Alternatives

| Option | Protects against | Downside | Assessment |
|---|---|---|---|
| **No `inFlightReq`** | — | No per-IP concurrency cap | ✅ Chosen |
| `inFlightReq` per service | Connection exhaustion from single IP | Breaks legitimate high-concurrency clients (Immich gallery); caused service disruptions in practice | ❌ Rejected |

---

## Rationale

1. **Cloud-native philosophy.** In Kubernetes, the response to overload is horizontal scaling, not client throttling. Pod resource limits (CPU/memory) prevent a single service from overloading the node — the correct control point.

2. **CrowdSec covers the abuse scenario.** An attacker holding many connections from a single IP is a known scanner/DoS pattern. CrowdSec detects and bans it. `inFlightReq` would be a redundant second layer for this case.

3. **Rate limiting covers the flood scenario.** `rate-limit-general` (20 req/s) and `rate-limit-login` (5 req/min) throttle high-volume traffic before connection exhaustion can occur.

4. **Causes false positives under normal use.** Immich's gallery view loads thumbnails in parallel — a single user session can generate 50–200 concurrent requests. `inFlightReq` limits of 10–20 trigger 503 errors under normal gallery browsing. This was confirmed in practice.

5. **Operational complexity without security gain.** Tuning per-service limits to avoid false positives while still providing protection is difficult to get right and creates ongoing maintenance burden.

---

## Slowloris: covered by entry-point timeouts, not `inFlightReq`

The one legitimate scenario `limit_conn`/`inFlightReq` is sometimes used for is **Slowloris** — a client opening many connections and sending the request very slowly to exhaust the connection pool. `inFlightReq` is the wrong tool here (it caps concurrency, not slow connections) and would still hit the Immich false-positive above.

The correct control is **entry-point timeouts**. Two factors:

1. **Traefik (Go `net/http`) is inherently more Slowloris-resistant** than thread-pool servers (Apache): each connection is a cheap goroutine, so idle/slow connections do not exhaust a worker pool.
2. **`respondingTimeouts` bound the worst case.** Traefik's default `readTimeout` is `0` (unlimited) — a slow client could hold a connection open indefinitely. Both entry points (`web`, `websecure`) therefore set explicit timeouts in `infrastructure/traefik/traefik-config.yaml`:

   | Timeout | Value | Purpose |
   |---|---|---|
   | `readTimeout` | 300s | Max time to read the full request incl. body |
   | `writeTimeout` | 3600s | Max time to write the response (raised 2026-11-06, see below) |
   | `idleTimeout` | 180s | Close idle keep-alive connections |

   `readTimeout` covers the **entire** request (including body), so it is sized to the largest legitimate slow upload (Seafile/Immich had no size limit and `client_body_timeout 300s` in nginx) rather than tighter — a lower value would break legitimate large/slow uploads. This bounds a Slowloris connection to 5 minutes instead of forever, with Go's connection model and CrowdSec (banning IPs that open many connections) as the real backstop.

### Migration note: total vs. inactivity timeout — the edge-flip has happened

**Update (2026-09-30): Traefik is now the edge.** nginx has been fully
decommissioned along with the rest of the Docker Compose homelab. The
flip-check below, originally written as a future to-do, is now due.

Traefik's `readTimeout`/`writeTimeout` are **total** durations for the whole
request/response. nginx's equivalents (`client_body_timeout`,
`proxy_read_timeout`) were **inactivity** timeouts — the clock reset on
every chunk of data transferred. Now that Traefik receives internet traffic
directly (no nginx LAN hop absorbing the difference), a very large Seafile
transfer over a slow line could exceed the 300s **total** limit even though
it streamed fine under nginx's old inactivity model.

**Resolved (2026-11-06):**

- **Per-route timeout is not possible.** Traefik's `respondingTimeouts` exist
  only per entry point. `ServersTransport` timeouts govern the Traefik → backend
  connection, not the client side, so they can't extend a client download.
- **`writeTimeout` raised to 3600s** on both entry points. Home upload bandwidth
  limits external downloads: at ~5 MB/s, 300s allowed only ~1.5 GB, so full
  share-link downloads of large videos were cut off. The value stays bounded
  (never `0`).
- **`readTimeout` stays at 300s.** Seafile web uploads are now chunked
  (`ENABLE_RESUMABLE_FILEUPLOAD = True`, set by the `patch-seahub-settings`
  init container), so no single upload request needs to last longer.
- **Accepted risk: slow-read.** A client can read a large response very
  slowly and hold a connection for up to 1h. A large response requires a
  share link or a login, because anonymous responses are small and the kernel
  send buffer absorbs them. Each held connection is cheap (goroutines).
  Nothing limits concurrent connections per IP: the rate limit counts new
  requests, not open ones. CrowdSec (open) remains the intended backstop.
  Mitigation until then: give share links for large files an expiry date
  and/or a password.

Video streaming (Safari range requests) never came close to either timeout.
The playback stalls seen on 2026-11-06 were 429s from `rate-limit-general`,
fixed with the dedicated `rate-limit-seafile` middleware.

Tracked alongside the other open edge-flip items: CrowdSec + Traefik
bouncer (open), cert-manager ClusterIssuer (installed and `Ready`; wiring to
the ingresses is the planned next step for the evening of 2026-12-10 — until
then public TLS uses the shared, manually-imported Let's Encrypt SAN
certificate `edge-bridge-cert`, see `infrastructure/cert-manager/README.md` and `docs/security-hardening-notes.md`. Warning: do not uncomment the `cert-manager.io/cluster-issuer` annotation per Ingress (that would create five separate per-host certificates); planned is one shared `Certificate` (e.g. `homelab-tls` in `kube-system`) as Traefik's default certificate — see `infrastructure/cert-manager/README.md`.)

## Consequences

- No `inFlightReq` middlewares are created or referenced
- Abuse/DoS protection relies on CrowdSec (IP banning, not yet implemented — see `docs/decisions/ingress-security.md`) and rate limiting (request throttling, implemented)
- Slowloris is bounded by entry-point `respondingTimeouts`, not connection limiting
- **Pod resource limits are assumed here as a backstop against resource exhaustion, but none are currently set on any Deployment in the cluster** — this assumption does not hold today. Tracked as an open item in `docs/security-hardening-notes.md` (local-only).
