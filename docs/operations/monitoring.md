# Monitoring

Prerequisite: cluster is running stably.

## Strategy

**Primary: Home Assistant integration** — the most important node and cluster metrics are pushed into HA via an MQTT script. HA serves as the central dashboard for smart home and infrastructure.

**Secondary: kube-prometheus-stack** — the full Prometheus/Grafana/Alertmanager stack for deep, per-pod/historical Kubernetes metrics (bottleneck detection), running permanently alongside the HA/MQTT layer. See [Decision: Cluster Monitoring](../decisions/cluster-monitoring.md) for placement, resource-limit, exposure and alerting decisions.

---

## 1. Home Assistant integration via MQTT

The script `scripts/k3s-monitor.sh` runs on the k3s server node, collects metrics, and pushes them via MQTT Discovery to Home Assistant — exactly like the existing `check_raspi_update.sh` on the Docker host.

### What is monitored

**Node metrics (Linux):**

| Sensor | Source |
|---|---|
| CPU Usage | `/proc/stat` |
| RAM Usage | `/proc/meminfo` |
| NVMe Disk Usage | `df /` |
| CPU Temperature | `hwmon` (`cpu_thermal`) |
| NVMe Temperature | `hwmon` (`nvme`) |
| Fan RPM | `hwmon` (`pwmfan/fan1_input`) |
| Fan PWM | `hwmon` (`pwmfan/pwm1`) |
| Undervoltage | `hwmon` (`rpi_volt`) |
| System Updates | `apt update` (cached 1 h) |
| EEPROM Status | `rpi-eeprom-update` |

**k3s cluster status:**

| Sensor | Source |
|---|---|
| Node Ready | `kubectl get nodes` |
| Unhealthy Pods | `kubectl get pods -A` |
| Unbound PVCs | `kubectl get pvc -A` |

**Flux CD:**

| Sensor | Source |
|---|---|
| Flux Ready | all kustomizations Ready? (problem class: ON = Problem) |
| Flux Git Revision | SHA Flux fetched from GitHub (`GitRepository status.artifact.revision`) |
| Flux Applied Revision | SHA last applied to the cluster (`Kustomization apps status.lastAppliedRevision`) |
| Flux Git Fetched At | When Flux last fetched from GitHub (`GitRepository status.artifact.lastUpdateTime`) |

> When `Flux Git Revision == Flux Applied Revision`, the cluster is fully up to date with the latest commit.

> All sensors are grouped under the **k3s Server Node** device in HA (Settings → Devices & Services → MQTT → k3s Server Node). Entity IDs are not predictable — look them up there.

> hwmon paths (`hwmon0`, `hwmon1` etc.) are resolved dynamically by name — no hardcoding, stays stable across reboots.

### Prerequisites

```bash
# On the k3s server node
sudo apt install -y mosquitto-clients
```

`kubectl` is already present, kubeconfig is at `~/.kube/config`.

The `System Updates` and `EEPROM Status` sensors require passwordless `sudo` for two commands:

```bash
sudo visudo -f /etc/sudoers.d/k3s-monitor
```

```
stefan ALL=(ALL) NOPASSWD: /usr/bin/apt update
stefan ALL=(ALL) NOPASSWD: /usr/bin/rpi-eeprom-update
```

> `apt update` results are cached in `scripts/.apt_updates_cache` for 1 hour — so only one `apt update` per hour despite the 5-minute cron interval.

### Setup

```bash
# 1. Create credentials & environment config
cp scripts/.mqtt_credentials.example scripts/.mqtt_credentials
chmod 600 scripts/.mqtt_credentials
# Fill in MQTT_HOST, MQTT_PORT, MQTT_USER, MQTT_PASSWORD
# (MQTT_HOST = hostname of the Mosquitto broker, credentials like check_raspi_update.sh)

# 2. Make script executable
chmod +x scripts/k3s-monitor.sh

# 3. Test once
bash scripts/k3s-monitor.sh
# Check output — all values should be plausible
# In HA: Settings → Devices & Services → MQTT → "k3s Server Node" appears automatically
```

### Set up cron

```bash
crontab -e
```

```
*/5 * * * * /home/<your-user>/k3s/scripts/k3s-monitor.sh >> /home/<your-user>/logs/k3s-monitor.log 2>&1
```

Create the log directory if needed:

```bash
mkdir -p ~/logs
```

### Result in Home Assistant

After the first run, the device **"k3s Server Node"** appears automatically in HA (MQTT Discovery). All sensors are immediately available — no manual setup needed.

> **Entity naming:** HA derives entity IDs from the `object_id` in the discovery config, sometimes prefixed with the device name (e.g. `sensor.k3s_server_node_flux_ready`) and sometimes not (e.g. `sensor.k3s_fan_pwm`). All entities end up grouped under the **k3s Server Node** device regardless. Look up the actual entity ID in Settings → Devices & Services → MQTT → k3s Server Node.

> **After adding new sensors:** HA only processes retained MQTT discovery messages on connect. If a new sensor doesn't appear after running the script, reload the MQTT integration: Settings → Devices & Services → MQTT → ⋮ → Reload.

Recommended HA automations:
- Notification when `binary_sensor.k3s_node_ready` switches to `OFF`
- Notification when `sensor.k3s_unhealthy_pods` > 0
- Notification when `binary_sensor.k3s_undervoltage` = `ON`
- Warning when CPU temperature > 75 °C or NVMe temperature > 60 °C

---

## 2. kube-prometheus-stack

The standard Kubernetes monitoring stack: **Prometheus + Grafana + Alertmanager**, installed via Helm for deep, per-pod/historical Kubernetes metrics and bottleneck detection. See [Decision: Cluster Monitoring](../decisions/cluster-monitoring.md) for the full rationale and the placement/limits/exposure/alerting design.

```bash
# Setup (one-time, see docs/decisions/cluster-monitoring.md for the full rationale):
cp infrastructure/monitoring/grafana-admin-secret.yaml.example infrastructure/monitoring/grafana-admin-secret.sops.yaml
#   fill in admin-password, then: sops --encrypt --in-place infrastructure/monitoring/grafana-admin-secret.sops.yaml
cp infrastructure/monitoring/grafana-ingress.yaml.example infrastructure/monitoring/grafana-ingress.yaml
#   set the real host, then: kubectl apply -f infrastructure/monitoring/grafana-ingress.yaml
# (both real files are gitignored — see infrastructure/monitoring/.gitignore)

git add infrastructure/monitoring/ clusters/raspi/monitoring.yaml
git commit -m "feat(monitoring): add kube-prometheus-stack via Flux HelmRelease"
git push
# Flux picks up the HelmRepository + HelmRelease automatically (interval: 10m,
# or force with: flux reconcile kustomization monitoring --with-source)

# Access Grafana: via the LAN-only Ingress (grafana-ingress.yaml), or for a
# quick check without DNS: kubectl port-forward -n monitoring svc/kube-prometheus-stack-grafana 3000:80
```

Ships with pre-built dashboards for nodes, pods, PVCs, and host metrics (including Raspi CPU temperature via `node_thermal_zone_temp`). Placement, resource limits, exposure and alerting scope are documented in [Decision: Cluster Monitoring](../decisions/cluster-monitoring.md); the actual Helm values live in `infrastructure/monitoring/kube-prometheus-stack.yaml`.

Glance dashboard **Cluster Health** (`infrastructure/monitoring/cluster-health-dashboard.yaml`) is a traffic-light overlay on those same scrapes (nodes/pods/targets/filtered mixin alerts, per-node CPU/RAM/disk, Traefik 5xx, Flux Ready). Click a tile to open the matching mixin dashboard (relative `/d/<uid>`). Grafana sidecar picks it up via `grafana_dashboard: "1"`. Pi-hardware (temp/fan/undervoltage) stays in Home Assistant. Do not add a PVC-fill tile: local-path has no quota, so kubelet volume stats repeat the node disk for every PVC.

---

## 3. Loki (Traefik access logs)

JSON access logs from Traefik, 7-day retention, Server-Node only. Manifests: `loki.yaml`, `alloy.yaml`, `grafana-datasource-loki.yaml`, `ingress-logs-dashboard.yaml`. Design: [Decision: Loki ingress logs](../decisions/loki-ingress-logs.md).

**Where:** Cluster Health tile **Ingress P0/P1** (click) → dashboard **Ingress logs** (`/d/ingress-logs`). Volume and who-downloaded-what: **Ingress traffic** (`/d/ingress-traffic`) — requests/bytes per `exported_service`, top `ClientHost` from Loki. P2 (404) is a collapsed row on Ingress logs, not on the glance view.

**Prio (what the tile counts, last 15 minutes, after dropping Flannel/Service CIDR):**

- **P0** — 5xx except `501` (Grafana quotas API is noise). Something is broken.
- **P1** — 401 / 403 / 429. Auth or rate-limit; maybe brute-force.
- **P2** — 404. Scanner noise. Counted on Ingress logs, not on Cluster Health.

Glance yellow from 5 events/15m, red from 20. Cluster-internal sources (`10.42.` / `10.43.` / `fd42:` / `fd43:`) are dropped at scrape — not WAN attacks; they are not the glance tile.

k3s does not expose kube-scheduler / controller-manager / kube-proxy / etcd as separate scrape targets. Those mixin groups and `CPUThrottlingHigh` are disabled in `kube-prometheus-stack.yaml` so Cluster Health is not stuck on false `Kube*Down`. `Watchdog` stays.

---

## 4. Alertmanager → Telegram (prepared, not enabled)

Alertmanager already runs in the stack. It has **no receiver** yet. Plug-in is Prometheus → Alertmanager → Telegram (not Grafana Alerting, not Hermes).

### What you do once (Telegram)

1. Talk to [@BotFather](https://t.me/BotFather) → `/newbot` (name e.g. `k3s-alerts`). **Do not reuse the Hermes bot token** — different blast radius, alerts must not land in the agent session.
2. `/start` the new bot from your phone (or add it to a private group).
3. Chat id: `curl -sS "https://api.telegram.org/bot<TOKEN>/getUpdates"` → `message.chat.id` (user) or `message.chat.id` negative for a group.

### What lands in Git (SOPS)

```bash
cd infrastructure/monitoring
cp alertmanager-telegram.yaml.example alertmanager-telegram.yaml
# fill bot_token + chat_id
sops --encrypt --in-place alertmanager-telegram.yaml
mv alertmanager-telegram.yaml alertmanager-telegram.sops.yaml
```

Add `TELEGRAM_ALERT_CHAT_ID` to `infrastructure/cluster-vars/cluster-vars.sops.yaml` (same numeric id; SOPS/YubiKey). Then Flux `monitoring` Kustomization needs `postBuild.substituteFrom` on `cluster-vars` (same pattern as `cert-manager`).

### What lands in Helm (`kube-prometheus-stack.yaml`)

Mount the secret and route **only** `severity=~"warning|critical"` (Watchdog / InfoInhibitor stay silent):

```yaml
alertmanager:
  alertmanagerSpec:
    secrets:
      - alertmanager-telegram
  config:
    route:
      receiver: blackhole
      group_by: ["alertname"]
      group_wait: 30s
      group_interval: 5m
      repeat_interval: 12h
      routes:
        - receiver: telegram
          matchers:
            - severity =~ "warning|critical"
    receivers:
      - name: blackhole
      - name: telegram
        telegram_configs:
          - bot_token_file: /etc/alertmanager/secrets/alertmanager-telegram/bot_token
            chat_id: ${TELEGRAM_ALERT_CHAT_ID}
            parse_mode: HTML
            disable_notifications: false
```

`${TELEGRAM_ALERT_CHAT_ID}` is substituted by Flux **before** apply — do not commit a real chat id. Enable this block only after the SOPS secret and cluster-vars key exist, otherwise Alertmanager will fail to start.

### After it is live

- Cluster Health **Alerts firing** = warning/critical that would page.
- Test: temporarily fire a dummy `PrometheusRule` with `severity: warning`, or use Alertmanager UI (port-forward 9093) → Silence / Status.
- Hermes stays the interactive bot; this bot is firehose-only.

---

## Next: [Backup & Restore](./backup-restore.md)

