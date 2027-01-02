# Backup & Restore

## Overview

One script ([`scripts/backup.sh`](../../scripts/backup.sh)) on **every** node. local-path PVCs are node-local, and the Pis have no SSH to each other, so each node backs up only the data that sits on **its** disk. Same MQTT device, restic tags `--tag <service> --tag <node>`. Each node writes to **its own** `RESTIC_REPO_S3` (two buckets today — do not merge in the daily path).

| Data | How | Typical node today |
|---|---|---|
| Teslamate / Seafile / Paperless (DB dump + PVC) | `pg_dumpall` / `mariadb-dump` into the PVC, then Restic → S3 | Server-Node |
| Immich library (includes Immich's own DB dump) + HA config | Restic of the PVC → S3 | Agent-Node |

If a workload moves, the next cron on the **new** node picks up the PVC; the old node skips it. DB dumps need `kubectl` + kubeconfig on the node that holds the DB PVC (today: Server-Node).

StorageClass `local-path-bulk` (Server-Node 4 TB at `/mnt/k3s-bulk`) is not in `scripts/backup.sh` discovery yet (`STORAGE=/var/lib/rancher/k3s/storage`). Wire `/mnt/k3s-bulk` into the script **when the first bulk PVC exists**, or that volume is not backed up.

**Never** `restic forget` / `prune` / `init` / delete an existing repository from the daily path. USB/T7 is out of the cron; existing T7 and S3 repos stay until you decide otherwise.

**Hetzner project:** `k3s-homelab` — S3 bucket: `<your-bucket-name>`

---

## Critical secrets outside the cluster

These values **cannot** be recovered from the cluster if etcd is gone. Store them in Vaultwarden — independent of cluster state:

| Secret | Where to find it | Where to store |
|---|---|---|
| SOPS age private key | `~/.config/sops/age/keys.txt` on the laptop | Vaultwarden |
| Hetzner S3 credentials | Hetzner Console → k3s-homelab project | Vaultwarden |
| Restic repo password (S3) | `~/k3s/scripts/.restic.env` on k3s node | Vaultwarden |

> The age private key is the only secret that cannot be recovered from the cluster or from Git. Keep it in Vaultwarden. **Never commit it.**

---

## Restic Backup (all services)

### How it works

`scripts/backup.sh` on each node:
1. Lists known services whose PVCs exist under `/var/lib/rancher/k3s/storage` **on this node** (`--discover` prints that list and exits)
2. Dumps databases **only when the DB PVC is local** (needs kubeconfig):
   - **PostgreSQL** (Paperless, Teslamate): `pg_dumpall -f` into the PVC, gzip from the host path, delete the temp file in the pod. Never stream a large dump through the k3s exec proxy.
   - **MariaDB** (Seafile): same pattern (`mariadb-dump` into the PVC, gzip on the host).
   - **Immich**: no extra dump — Immich's worker writes `immich-db-backup-*.sql.gz` into the library around 02:00; agent cron is 03:03 so the dump is on disk.
3. `restic backup` of those paths to `RESTIC_REPO_S3` with `--tag <service> --tag <hostname>`
4. MQTT discovery/state/attributes: `sensor.backup_<service>` plus `sensor.backup_node_<hostname>` (hyphens → underscores)
5. Cleans the staging directory

MQTT `object_id` values (dashboard must use these, not `*_status` / `*_ngx` leftovers):
`backup_paperless`, `backup_seafile`, `backup_teslamate`, `backup_immich`, `backup_homeassistant`, `backup_node_k3s`, `backup_node_k3s_a1`.

> **Why Postgres dumps are written to the PVC.** Streaming a large `pg_dumpall`
> straight through `kubectl exec ... | gzip` fails once the dump grows past
> ~100 MB: the k3s API-server WebSocket exec proxy resets the connection
> mid-stream (`error: ... read: connection reset by peer` on `:6443`). Writing
> the dump to the PVC with `pg_dumpall -f` and reading it back from the host's
> local-path filesystem keeps the large transfer off the exec proxy entirely.
> Seafile's MariaDB dump is small enough to stream safely.
>
> Each PostgreSQL service runs in its own `set -e` subshell in the backup loop,
> so one service's failure is reported individually and no longer aborts the
> backups of the remaining services.

### Setup

**Prerequisite:** Hetzner S3 bucket exists (create in Hetzner Cloud Console, project `k3s-homelab`).

**Install dependencies on the k3s node:**

```bash
sudo apt install restic bc mosquitto-clients
```

**Set up the scripts:**

```bash
cd ~/k3s/scripts
chmod 700 backup.sh

cp .restic.env.example .restic.env
chmod 600 .restic.env
# Fill in: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, RESTIC_REPO_S3, RESTIC_PASSWORD_S3
# RESTIC_REPO_S3 format: s3:https://nbg1.your-objectstorage.com/YOUR_BUCKET/restic-repo
# Point at an EXISTING repo. Do not `restic init` over one that already has snapshots.

cp .mqtt_credentials.example .mqtt_credentials
chmod 600 .mqtt_credentials
# Fill in: MQTT_HOST, MQTT_PORT, MQTT_USER, MQTT_PASSWORD
# (legacy .mqtt.env is still accepted by backup.sh)
```

**Cron** (both nodes, live since 2026-12-11 — agent is S3-direct, T7 is not in the daily path):

```
30 2 * * * /home/stefan/k3s/scripts/backup.sh >> /home/stefan/logs/k3s-backup.log 2>&1
 3 3 * * * /home/stefan/k3s/scripts/backup.sh >> /home/stefan/k3s/logs/backup.log 2>&1
```

**Test detection only:**

```bash
~/k3s/scripts/backup.sh --discover
```

Verify snapshots:
```bash
cd ~/k3s/scripts && source .restic.env
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" snapshots
```

### Adding a new service

1. Add the name to `KNOWN_SERVICES` in `scripts/backup.sh`
2. Add `service_display_name`, `service_has_local_data` (PVC suffix), `backup_<service>()`, and the dispatch `case`
3. Commit; `git pull` on **both** nodes (the PVC may land on either)

Detection is PVC-local — no enable flag.

### Two S3 buckets (leave them)

Server and agent already have separate `RESTIC_REPO_S3` values. Keep it that way. A later S3↔S3 `restic copy` can unify them; that is a separate job and must not run as part of the daily backup. Do **not** delete, forget, prune, or re-init either repo.

Agent daily path (cut over 2026-12-11): `backup.sh` → the **existing** agent S3 repo. Parents matched the PVC paths (no Immich re-upload). T7 is out of cron; keep the disk as a cold copy until you decide otherwise. Do not `restic init` a new repo.

### Home Assistant dashboard

MQTT Discovery uses `object_id` `backup_<service>` / `backup_node_<hostname>`. **Live Lovelace must use HA entity-registry IDs**, which often differ:

- Node: `sensor.k3s_backup_node_k3s`, `sensor.k3s_backup_node_k3s_a1`
- Agent services: `sensor.k3s_backup_immich`, `sensor.k3s_backup_home_assistant`
- Server services (kept from first discovery): `sensor.backup_paperless_ngx`, `sensor.backup_seafile_status`, `sensor.backup_teslamate_status`

Git `apps/homeassistant/dashboards/homelab.yaml` is sanitized and uses the *script* object_ids — do **not** `ha_dashboard_sync.sh` it over the PVC (clobbers Powerline/Tibber IDs and the live registry names). Patch live YAML independently; confirm IDs with `GET /api/states` on k3s-a1 (`http://localhost:8123`).

---

## Restore — Teslamate

```bash
cd ~/k3s/scripts && source .restic.env

# 1. Restore staging directory from Restic
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" \
  restore latest --tag teslamate --target /tmp/restore

# 2. Scale down Teslamate, drop and recreate DB
kubectl scale deployment teslamate teslamate-grafana -n teslamate --replicas=0
kubectl wait --for=delete pod -n teslamate -l app=teslamate --timeout=60s
DB_POD=$(kubectl get pod -n teslamate -l app=teslamate-db -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n teslamate "$DB_POD" -- psql -U teslamate -c "DROP DATABASE teslamate;" postgres
kubectl exec -n teslamate "$DB_POD" -- psql -U teslamate -c "CREATE DATABASE teslamate OWNER teslamate;" postgres

# 3. Import dump
zcat /tmp/restore/tmp/k3s-backup/teslamate/teslamate_db_*.sql.gz \
  | kubectl exec -i -n teslamate "$DB_POD" -- psql -U teslamate teslamate

# 4. Scale back up and verify
kubectl scale deployment teslamate teslamate-grafana -n teslamate --replicas=1
kubectl exec -n teslamate "$DB_POD" -- psql -U teslamate -c 'SELECT count(*) FROM drives;' teslamate

rm -rf /tmp/restore
```

---

## Restore — Seafile

The backup contains: three MariaDB database dumps (in `BACKUP_TEMP_DIR/seafile/`)
plus the `seafile-data` PVC read directly from the local-path filesystem (library
blocks, commits, fs objects under `/shared/seafile`). Restic stores all paths in a
single snapshot tagged `seafile`. Restore databases first, then file data — this is
the order required by the [official Seafile backup guide](https://manual.seafile.com/latest/administration/backup_recovery/).

```bash
cd ~/k3s/scripts && source .restic.env

# 1. Restore snapshot (DB dumps + seafile-data PVC) to temp location
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" \
  restore latest --tag seafile --target /tmp/restore

# 2. Scale down Seafile app (keep MariaDB running for import)
kubectl scale deployment seafile -n seafile --replicas=0
kubectl wait --for=delete pod -n seafile -l app=seafile --timeout=60s

# 3. Import databases (dump includes CREATE DATABASE — drop first to start clean)
DB_POD=$(kubectl get pod -n seafile -l app=mariadb -o jsonpath='{.items[0].metadata.name}')
kubectl exec -n seafile "$DB_POD" -- \
  bash -c 'mariadb -u root -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS ccnet_db; DROP DATABASE IF EXISTS seafile_db; DROP DATABASE IF EXISTS seahub_db;"'
zcat /tmp/restore/tmp/k3s-backup/seafile/seafile_db_*.sql.gz \
  | kubectl exec -i -n seafile "$DB_POD" -- bash -c 'mariadb -u root -p"$MYSQL_ROOT_PASSWORD"'

# 4. Restore file data directly into the seafile-data PVC on the host
#    (app stays scaled down so nothing writes while we sync)
STORAGE="/var/lib/rancher/k3s/storage"
DATA_PVC=$(sudo find "$STORAGE" -maxdepth 1 -name "*_seafile_seafile-data" -type d)
sudo rsync -a --delete "/tmp/restore${DATA_PVC}/seafile/" "$DATA_PVC/seafile/"

# 5. Scale Seafile back up
kubectl scale deployment seafile -n seafile --replicas=1
kubectl wait --for=condition=Ready pod -n seafile -l app=seafile --timeout=90s
APP_POD=$(kubectl get pod -n seafile -l app=seafile -o jsonpath='{.items[0].metadata.name}')

# 6. Optional: repair any DB/file inconsistencies (safe to always run after restore)
kubectl exec -n seafile "$APP_POD" -- \
  bash -c "/opt/seafile/seafile-server-latest/seaf-fsck.sh --repair"

rm -rf /tmp/restore
```

---

## Restore — Paperless

The backup contains: a PostgreSQL dump (in `BACKUP_TEMP_DIR/paperless/`) plus the
`paperless-media` and `paperless-data` PVCs read directly from the local-path filesystem.
Restic stores all three paths in a single snapshot tagged `paperless`.

Notes on the procedure below (verified in a real restore on 2026-11-17):

- **Drop the database first.** The dump is a `pg_dumpall` and contains its own
  `CREATE DATABASE paperless` + `\connect paperless`. Importing it into the existing
  database collides with the existing schema. `CREATE ROLE ... already exists`
  errors are harmless.
- **Import from a file in the DB PVC, not via `kubectl exec -i`.** The dump is
  ~95 MB uncompressed; streaming it through the k3s API-server exec proxy hits the
  same `connection reset by peer` limit described for backups above.
- **Suspend the Flux `apps` Kustomization** while working, otherwise Flux resets
  the scaled-down replica count on its next reconcile.
- **DB-only restore** (e.g. rolling back a failed upgrade): skip step 5. Rolling back
  the image alone is not enough when the new version already ran its migrations —
  the old version then crashes in `init-migrations` (e.g. `column ... does not exist`).
  Restore the DB from a snapshot taken *before* the upgrade
  (`restic snapshots --tag paperless`).

```bash
cd ~/k3s/scripts && source .restic.env

# 1. Restore the snapshot to a temp location
#    (DB-only: add --include /tmp/k3s-backup/paperless to skip the large media PVC)
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" \
  restore latest --tag paperless --target /tmp/restore
# Adjust the path below if BACKUP_TEMP_DIR differs from /tmp/k3s-backup
DUMP=$(ls /tmp/restore/tmp/k3s-backup/paperless/paperless_db_*.sql.gz)
gzip -t "$DUMP" && echo "dump ok"

# 2. Stop Flux from interfering, scale down the webserver (DB keeps running)
flux suspend kustomization apps
kubectl scale deployment paperless-webserver -n paperless --replicas=0
kubectl wait --for=delete pod -n paperless -l app=paperless-webserver --timeout=90s
DB_POD=$(kubectl get pod -n paperless -l app=paperless-db -o jsonpath='{.items[0].metadata.name}')

# Optional: safety dump of the current state (stays in the DB PVC)
kubectl exec -n paperless "$DB_POD" -c postgres -- \
  pg_dumpall -U paperless -f /var/lib/postgresql/data/pre_restore.sql

# 3. Copy the uncompressed dump into the DB PVC on the host
STORAGE="/var/lib/rancher/k3s/storage"
PG_PVC=$(sudo find "$STORAGE" -maxdepth 1 -name "*_paperless_paperless-postgres" -type d)
zcat "$DUMP" | sudo tee "$PG_PVC/restore.sql" > /dev/null

# 4. Drop the database and import (connect to the `postgres` DB for both)
kubectl exec -n paperless "$DB_POD" -c postgres -- \
  psql -U paperless -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE paperless WITH (FORCE);"
kubectl exec -n paperless "$DB_POD" -c postgres -- \
  psql -U paperless -d postgres -q -f /var/lib/postgresql/data/restore.sql \
  2>&1 | grep -v 'already exists'

# Verify: migration state and document count
kubectl exec -n paperless "$DB_POD" -c postgres -- psql -U paperless -d paperless -tc \
  "SELECT name FROM django_migrations WHERE app='documents' ORDER BY id DESC LIMIT 1;
   SELECT count(*) FROM documents_document;"

# 5. Restore media and data PVCs directly to the local-path storage (full restore only)
MEDIA_PVC=$(sudo find "$STORAGE" -maxdepth 1 -name "*_paperless_paperless-media" -type d)
DATA_PVC=$(sudo find  "$STORAGE" -maxdepth 1 -name "*_paperless_paperless-data"  -type d)
sudo rsync -a --delete "/tmp/restore${MEDIA_PVC}/" "$MEDIA_PVC/"
sudo rsync -a --delete "/tmp/restore${DATA_PVC}/"  "$DATA_PVC/"

# 6. Scale back up, resume Flux, verify
kubectl scale deployment paperless-webserver -n paperless --replicas=1
flux resume kustomization apps
kubectl rollout status deployment/paperless-webserver -n paperless --timeout=300s
kubectl logs -n paperless -l app=paperless-webserver --tail=20   # look for "Paperless-ngx version"

# 7. Clean up (remove pre_restore.sql once the restore is confirmed)
sudo rm -f "$PG_PVC/restore.sql"
rm -rf /tmp/restore
```

---

## Before a cluster rebuild

```bash
cd ~/k3s/scripts && source .restic.env

# 1. Check last successful backup
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" snapshots --last

# 2. Verify age private key is in Vaultwarden
# 3. Verify Hetzner S3 credentials and Restic repo password are in Vaultwarden
```

---

## Troubleshooting

```bash
cd ~/k3s/scripts && source .restic.env

# Show snapshots
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" snapshots

# Check repository integrity
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" check

# Remove stale locks (after aborted backup)
RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" unlock

# View backup log
tail -100 ~/logs/k3s-backup.log

# Symptom: a Postgres service backup fails at "Dumping database" with
#   error: ... read tcp 127.0.0.1:...->127.0.0.1:6443: read: connection reset by peer
# Cause: the DB dump was streamed through the k3s API-server exec proxy and grew
#        past ~100 MB, which the proxy resets mid-stream.
# Fix:   already handled — backup_paperless / backup_teslamate write the dump into
#        the PVC via `pg_dumpall -f` and read the file from the host filesystem.
#        Only reintroduced if a new service streams a large dump via kubectl exec.

# Symptom: "no active services" despite pods running
# Cause: kubectl not found — cron PATH only contains /usr/bin:/bin
# Fix: backup.sh must use KUBECTL="/usr/local/bin/kubectl" (already the case)
export KUBECONFIG=~/.kube/config
/usr/local/bin/kubectl get pods -A
```
