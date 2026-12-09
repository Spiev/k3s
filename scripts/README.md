# scripts/

Operational scripts that run directly on the k3s nodes (not inside the cluster).
Credential files (`.env`, `.mqtt_credentials`) are excluded from git via `.gitignore` — only `.example` templates are tracked.

```
scripts/
  backup.sh                  ← Restic backup (PVC-local, S3-direct) on every node
  backup-agent.sh            ← DEPRECATED T7 path; keep until S3-repo merge + cron cutover
  check_agent_update.sh      ← Report apt/EEPROM updates to HA via MQTT (k3s-a1)
  ha_dashboard_sync.sh       ← Deploy dashboard YAMLs from repo into HA PVC and reload
  k3s-monitor.sh             ← Cluster health metrics → Home Assistant via MQTT
  check-public-hygiene.sh    ← Staged/CI scan: secrets, LAN host IPs, real hosts (public repo)
  install-git-hooks.sh       ← Once per clone: core.hooksPath → scripts/githooks/
  githooks/pre-commit        ← Runs check-public-hygiene.sh --staged
  tests/                     ← Unit tests for the hygiene checker
  .mqtt_credentials.example  ← MQTT credentials template (copy to .mqtt_credentials, chmod 600)
  .restic.env.example        ← Restic + S3 credentials template (copy to .restic.env, chmod 600)
  .ha.env.example            ← HA API token template (copy to .ha.env, chmod 600)
```

## Setup (on the node)

```bash
# Clone the repo onto the node
git clone https://github.com/Spiev/k3s.git ~/k3s

# Create and fill credential files from the examples
cd ~/k3s/scripts
cp .mqtt_credentials.example .mqtt_credentials && chmod 600 .mqtt_credentials
cp .restic.env.example       .restic.env       && chmod 600 .restic.env
cp .ha.env.example           .ha.env           && chmod 600 .ha.env
# Edit each file and fill in real values

# Make scripts executable
chmod 700 backup.sh check_agent_update.sh ha_dashboard_sync.sh
```

## Scripts

### backup.sh

One script on every node. It backs up whichever known-service PVCs exist on
**this** node's local-path storage (`/var/lib/rancher/k3s/storage`). Data is
node-local (local-path-provisioner); there is no SSH between the Pis, so a
server-only orchestrator cannot see the other node's disks. Cron therefore
runs on **both** nodes, same MQTT device. Each node keeps its own
`RESTIC_REPO_S3` (two buckets for now; merge later, not in this path).

```
# Server-Node (after 02:30 is fine; workloads here are small)
30 2 * * * /home/stefan/k3s/scripts/backup.sh >> /home/stefan/logs/k3s-backup.log 2>&1

# Agent-Node — AFTER Immich's built-in DB dump (~02:00)
3 3 * * * /home/stefan/k3s/scripts/backup.sh >> /home/stefan/k3s/logs/backup.log 2>&1
```

Dry-run detection (no restic, no MQTT writes besides none):

```
~/k3s/scripts/backup.sh --discover
```

See [docs/operations/backup-restore.md](../docs/operations/backup-restore.md)
for the cutover (do **not** delete existing Restic repos) and restore.

### check_agent_update.sh

Checks for available apt package updates and EEPROM firmware updates on the node,
then reports the counts to Home Assistant via MQTT discovery.

```
0 8 * * * /home/stefan/k3s/scripts/check_agent_update.sh >> /home/stefan/k3s/logs/check_agent_update.log 2>&1
```

### ha_dashboard_sync.sh

Copies dashboard YAMLs from `apps/homeassistant/dashboards/` in this repo into
the Home Assistant config PVC and triggers a HA reload via the REST API.

Run manually after updating a dashboard:

```bash
~/k3s/scripts/ha_dashboard_sync.sh
```

Or via cron after a scheduled `git pull`:

```
0 * * * * cd ~/k3s && git pull --ff-only && ~/k3s/scripts/ha_dashboard_sync.sh >> ~/k3s/logs/ha_dashboard_sync.log 2>&1
```

### check-public-hygiene.sh

The repo is public. This script scans **added** lines of a unified diff (not the whole tree) for the mistakes that actually leak here: Fritzbox LAN host IPs in dashboards, real service hosts/emails instead of `example.com`, plaintext `kind: Secret`, unencrypted `*.sops.yaml` values, credential filenames, gitignored ingress files, and a few high-confidence token prefixes.

False-positive-averse: CIDRs, `192.168.178.1`, `YOUR_*` placeholders, `*.example` templates, Flux `substituteFrom: kind: Secret`, encrypted SOPS files, SOPS metadata (`name`/`namespace`/`labels`), `*.fritz.box`, in-cluster DNS (`*.svc.cluster.local`), and `kind: Secret` in `docs/` are allowed.

```bash
# After cloning the workstation (or any) checkout, once:
./scripts/install-git-hooks.sh

# Same check CI runs on the staged diff:
./scripts/check-public-hygiene.sh --staged

# Tests
./scripts/tests/check-public-hygiene-test.sh
```

CI: `.github/workflows/public-hygiene.yml` (pull requests + push to `main`). The hook is local convenience; CI is the gate (Renovate and other clones included). Bypass with `git commit --no-verify` only if you know why.
