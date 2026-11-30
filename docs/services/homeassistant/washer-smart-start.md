# Home Assistant — Washer Smart-Start

Part of [Home Assistant](README.md).

Automations/templates live on the PVC, not in git (see [Configuration](README.md#configuration)). This doc describes the pattern, not the concrete entity dump.

---

## Goal

Start the washer automatically at the cheapest Tibber price window within the next 48 h, once remote control has been armed at the machine (program selected, door closed).

## Entities (`lg_thinq` core integration)

| Entity | Role |
|---|---|
| `binary_sensor.waschmaschine_fernstart` | Remote control armed at the machine |
| `sensor.waschmaschine_aktueller_status` | Enum; trigger state `initial` = program selected, waiting to start |
| `sensor.waschmaschine_gesamtdauer` | Selected program duration (minutes) |
| `select.waschmaschine_betrieb` | Options `start / stop / power_off / wake_up` — **direct remote start**, confirmed via source of `thinqconnect.devices.washer.WasherSubDevice.set_washer_operation_mode()` |
| `number.waschmaschine_verzogertes_ende` | Separate, coarser mechanism (`relativeHourToStop`, 1 h steps) — *not* used here; direct start via `select` is more precise (matches the Tibber 15-min slot grid) |

Known limitation: the integration does not expose program/course selection — it must be set at the machine itself before arming remote control.

## Price basis

Own `tibber.get_prices` call with explicit `start`/`end` (today 00:00 → +2 days) feeding `sensor.waschmaschine_preise_heute_und_morgen`, deliberately **separate** from `sensor.tibber_preise_heute` (used by the "08 Keller" dashboard's price overview) so that view stays untouched. Tibber publishes tomorrow's prices roughly 13:00–15:00; the hourly refresh (+1 min offset) picks it up once available.

## Calculation

`sensor.waschmaschine_gunstigste_startzeit` (timestamp): sliding window search over all **future** quarter-hour slots, window length = `ceil(gesamtdauer / 15min)`, lowest average price wins. Recalculated hourly, on price/duration change, and every 5 min.

## Automation

`Waschmaschine Smart-Start (günstigster Strompreis)`:

1. Trigger: `sensor.waschmaschine_aktueller_status` → `initial`, or `binary_sensor.waschmaschine_fernstart` → `on`
2. Condition: `fernstart` is `on` AND `aktueller_status` is `initial` **or** `sleep` (device/display standby after a while armed — confirmed real value, see Lessons learned)
3. `delay` until the computed target timestamp
4. Re-check the same condition (door may have been reopened / fernstart cancelled meanwhile; status may now be `initial` or `sleep`)
5. If `aktueller_status` is `sleep`: send `wake_up` via `select.waschmaschine_betrieb` first, then a short delay (5 s) to let the device wake
6. `select.select_option` on `select.waschmaschine_betrieb` → `start`
7. Mobile push notification

## Dashboard

"08 Keller" (`dashboard_waschkuche`), Waschmaschine section: tile card showing `sensor.waschmaschine_gunstigste_startzeit` ("Geplanter Smart-Start"), purely additive next to the existing status/remaining-time/cycles tiles.

---

## Lessons learned (apply beyond this automation)

- **No browser session available for a one-off service call:** generate a temporary admin Long-Lived Access Token in the HA UI (Profile → Security), use it once against the REST API, then delete it. Never ask for or store a permanent token.
- **Lovelace storage dashboards (`.storage/lovelace.*`) must not be edited by overwriting the file on disk while HA is running.** HA keeps the dashboard in memory and flushes that (now stale) in-memory copy back to disk on shutdown — a direct file edit is silently reverted on the next restart. Use the `lovelace/config/save` WebSocket command instead (keeps memory and disk in sync, survives restarts). `automations.yaml`/`templates.yaml` are different: those are re-read from disk via the `automation.reload` / `template.reload` services, which work fine as a plain file edit + reload.
- **No admin token/UI session for `automation.reload`/`template.reload`?** `kubectl rollout restart deployment homeassistant -n homeassistant` works as a blunt substitute — full config reload, ~20–30s downtime, no credentials needed. Fine for a homelab single-replica deployment.
- **`time_pattern` trigger does not accept a comma list** (`minutes: "0,15,30,45"` → `Invalid config ... got None`). Only a single value, `*`, or a `/N` step pattern are valid. To align with Tibber's 15-min price grid use `minutes: "/15"` (+ `seconds: 0` to fire once, not every second of the matching minute).
- **`as_datetime()` result loses its native `datetime` type crossing automation action-step boundaries.** A value computed in one `variables:` step and consumed in a later `delay:`/`condition:` step can silently come back as a `str`, crashing with `TypeError: unsupported operand type(s) for -: 'str' and 'datetime.datetime'`. Fix: do the whole `set` + compute chain inside **one** template, inline in the consuming field (e.g. directly in `delay:`), never split a datetime computation across two action steps via `variables:`.
- **Trigger-based template sensors cache their state between their own trigger firings** — a consuming automation that just reads `states('sensor.x')` can see a value already stale by up to the trigger interval. Align the sensor's recalculation interval to the data's natural granularity (here: Tibber's 15-min slots) rather than trying to fix staleness by recomputing the same logic again in the consumer (duplicate logic, wasted cycles).

## Status (2026-11-14)

Automation fixed and confirmed working end-to-end (manual UI trigger → no errors → washer went to `Running`). Three bugs found and fixed in this session, all live on the PVC (not in git, see top of doc):

1. Entity-ID typo in the automation's `delay` template: referenced `sensor.waschmaschine_guenstigste_startzeit` (non-existent) instead of the real `sensor.waschmaschine_gunstigste_startzeit` → `as_datetime(unknown)` → `None - now()` TypeError, automation aborted before ever selecting the start option.
2. `sensor.waschmaschine_gunstigste_startzeit`'s `time_pattern` trigger recalculated only every 5 min (`templates.yaml`), wide enough to drift past a 15-min price slot boundary → automation's `max(diff, 0)` clamp could fire an immediate start instead of waiting for the real next cheap slot. Fixed by tightening the trigger to `/15` (+`seconds: 0`), aligned with Tibber's slot grid.
3. The entity-typo fix initially stored the parsed timestamp in a `variables:` step and consumed it one step later in `delay:` — triggered the native-type-loss bug above. Fixed by inlining the whole computation into the `delay:` template directly.

Backups of all three edited states remain on the pod's PVC: `automations.yaml.bak-20261114`, `automations.yaml.bak-20261114b`, `templates.yaml.bak-20261114`.

Open/possible follow-ups for a future session (not yet done):
- None required for correctness; optionally consider committing a sanitized copy of the automation/template YAML into this repo's docs for disaster-recovery reference (per repo convention these configs are PVC-only, deliberately not in git — revisit only if desired).
- **Known gap (confirmed by user, now fixed): washer in Sleep/standby mode.** Confirmed: `sleep` is a real value of `sensor.waschmaschine_aktueller_status` (German translation "Im Ruhezustand", verified in the `lg_thinq` integration's `translations/de.json` under `entity.sensor.current_state.state.sleep`). The device/display can drop into `sleep` while armed and waiting (e.g. during a long `delay` to the cheapest price slot) — the automation's condition checks only allowed `initial`, so on `sleep` the re-check silently failed and the washer never started, no error logged. Fixed: conditions now accept `initial` **or** `sleep`; if `sleep` at start time, the action sends `wake_up` via `select.waschmaschine_betrieb` first (+5s delay) before `start`.
