# Home Assistant — Heating Control

Part of [Home Assistant](README.md).

Automations live on the PVC, not in git (see [Configuration](README.md#configuration)). This doc describes the pattern, not the concrete entities.

---

## Pattern: desired state + reconciler

Same idea as a Kubernetes controller: helpers hold the **desired state**, one automation (`Heizung Regler`) compares it with the **actual state** of the thermostats and corrects differences.

```
Intent (helpers)              Facts                     Reconciler
input_number.soll_temp_<room> window sensors per room   Heizung Regler
input_boolean.sommerbetrieb   (open ≥ delay)        ──► per room: summer → off
        ▲                     vacuum cleaning                     vacuum → 5 °C/off
        │                                                         window → 5 °C/off
        │ set by                                                  else   → heat @ soll
presence automations (blueprint)                        sends only if actual ≠ desired
```

**Rule:** only the reconciler touches heating thermostats. Other automations change helpers, never thermostats and never other automations (`automation.turn_on/off/trigger`).

---

## Rules

| Situation | Action |
|---|---|
| Summer mode on | All thermostats off — **has priority** over window and target temperature; re-checked when a thermostat switches on and every 15 min |
| Vacuum robot cleaning (`binary_sensor.roborock_qrevo_maxv_reinigen` on) | All thermostats 5 °C / off — all doors are open during a run, so the flat is one thermal zone and per-room targets only push heat into colder rooms. Sensor stays `on` through mid-run mop washes (unlike `vacuum.*`, which goes `docked`). Back to `soll_temp` 2 min after the run ends. Unavailable = not cleaning |
| Window open ≥ room delay | Room thermostats 5 °C / off; optional `window_off` devices (e.g. AC) off — once, also in summer mode, never switched back on |
| All room windows closed | Heat at `soll_temp_<room>` |
| Otherwise | Heat at `soll_temp_<room>` |
| Manual change at valve | Reverted at the next hourly run (not immediately) |
| Thermostat / helper unavailable | Skipped |
| Window sensor unavailable | Treated as closed |

## Triggers → scope

| Trigger | Rooms reconciled |
|---|---|
| `soll_temp_<room>` changed (10 s debounce) | that room |
| window open (for delay) / closed | that room |
| summer mode toggled, vacuum cleaning (on ≥ 1 min / off ≥ 2 min), hourly, manual run | all |
| *summer mode only:* a thermostat was switched on (`to: heat` — Tado via HomeKit only knows `off`/`heat`), every 15 min | all → switched **off** again |

---

## Configuration

One room table in the automation's `variables.rooms`:

```yaml
rooms:
  <room>:
    climates: [climate.<trv>, ...]      # all thermostats of the room (also non-master TRVs,
                                        # room sync over HomeKit is not guaranteed)
    windows: [binary_sensor.<window>]   # binary_sensor (on) or cover (open)
    window_delay: 120                   # seconds
    window_off: [climate.<ac>]          # optional, switched off once on window open
```

**Add a room/window:** extend `rooms` **and** the matching trigger lists (triggers can't read variables). Window-open trigger `for:` must equal `window_delay`.

## Dependencies

- `input_number.soll_temp_<room>` per room — key `<room>` must match the helper suffix
- `input_boolean.sommerbetrieb`
- `input_boolean.gaestemodus` is read only by the presence automations (keeps shared rooms at home temperature), not by the reconciler
- Thermostats via `homekit_controller` (Tado cloud API too limited)
- [Presence automations](presence.md) (blueprint `blueprints/automation/local/anwesenheit.yaml` and the shared-rooms automation) only set `soll_temp_*`

---

## Change procedure

Backup, `check_config`, reload — see [Configuration](README.md#configuration). Rollback: copy a `.bak.*` back and reload.
