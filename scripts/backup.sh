#!/bin/bash
# k3s Restic backup — one script, every node, whatever PVCs live HERE.
#
# local-path-provisioner pins data to the node that holds the PVC. There is
# no SSH between the Pis, so a server-only orchestrator cannot read the
# agent's disks. Each node runs this script (cron) and backs up the PVCs
# present under /var/lib/rancher/k3s/storage on THAT node. S3 target is
# RESTIC_REPO_S3 from this node's .restic.env (buckets may differ per node).
# Same MQTT device, --tag <service> --tag <node>.
#
# NEVER forget / prune / init / delete a Restic repository from this script.
# Destination is RESTIC_REPO_S3 only (no USB/T7 in the daily path).
#
# Flags:
#   --discover       print locally-detected services and exit (no backup, no MQTT)
#   --only <service> back up one service (must have local data)
#
# Cron (both nodes; agent after Immich's ~02:00 DB dump):
#   30 2 * * * /home/stefan/k3s/scripts/backup.sh >> /home/stefan/logs/k3s-backup.log 2>&1
#    3 3 * * * /home/stefan/k3s/scripts/backup.sh >> /home/stefan/k3s/logs/backup.log 2>&1

set -euo pipefail

echo "Backup script started at $(date --iso-8601=ns)"

# ============================================================================
# Known services (cluster-wide). A service is backed up HERE iff its data
# PVC(s) exist on this node's local-path storage.
# ============================================================================

KNOWN_SERVICES="paperless seafile teslamate immich homeassistant"

service_display_name() {
    case "$1" in
        paperless)     echo "Paperless-ngx" ;;
        seafile)       echo "Seafile" ;;
        teslamate)     echo "Teslamate" ;;
        immich)        echo "Immich" ;;
        homeassistant) echo "Home Assistant" ;;
        *)             echo "$1" ;;
    esac
}

# ============================================================================
# Configuration
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NODE_NAME="$(hostname)"
NODE_SLUG="${NODE_NAME//-/_}"
NODE_SENSOR="node_${NODE_SLUG}"

export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
KUBECTL="/usr/local/bin/kubectl"
STORAGE="/var/lib/rancher/k3s/storage"

DISCOVER_ONLY=false
ONLY_SERVICE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --discover) DISCOVER_ONLY=true; shift ;;
        --only)
            ONLY_SERVICE="${2:-}"
            if [[ -z "$ONLY_SERVICE" ]]; then
                echo "ERROR: --only requires a service name" >&2
                exit 1
            fi
            shift 2
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

mqtt_state_topic()      { echo "homeassistant/sensor/backup_${1}/state"; }
mqtt_attributes_topic() { echo "homeassistant/sensor/backup_${1}/attributes"; }
mqtt_discovery_topic()  { echo "homeassistant/sensor/backup_${1}/config"; }

# ============================================================================
# Load credentials
# ============================================================================

MQTT_ENV=""
for candidate in "$SCRIPT_DIR/.mqtt_credentials" "$SCRIPT_DIR/.mqtt.env"; do
    if [[ -f "$candidate" ]]; then
        MQTT_ENV="$candidate"
        break
    fi
done
if [[ -z "$MQTT_ENV" ]]; then
    echo "ERROR: MQTT config not found (.mqtt_credentials or .mqtt.env) in $SCRIPT_DIR" >&2
    exit 1
fi
if [[ "$(stat -c %a "$MQTT_ENV")" != "600" ]]; then
    echo "WARNING: Insecure permissions on $MQTT_ENV (expected 600)" >&2
fi
# shellcheck disable=SC1090
source "$MQTT_ENV"
if [[ -z "${MQTT_HOST:-}" ]] || [[ -z "${MQTT_PORT:-}" ]] || \
   [[ -z "${MQTT_USER:-}" ]] || [[ -z "${MQTT_PASSWORD:-}" ]]; then
    echo "ERROR: MQTT_HOST, MQTT_PORT, MQTT_USER or MQTT_PASSWORD not set in $MQTT_ENV" >&2
    exit 1
fi

RESTIC_ENV="$SCRIPT_DIR/.restic.env"
if [[ ! -f "$RESTIC_ENV" ]]; then
    echo "ERROR: Restic config not found at $RESTIC_ENV" >&2
    exit 1
fi
if [[ "$(stat -c %a "$RESTIC_ENV")" != "600" ]]; then
    echo "WARNING: Insecure permissions on $RESTIC_ENV (expected 600)" >&2
fi
# shellcheck disable=SC1090
source "$RESTIC_ENV"

BACKUP_TEMP_DIR="${BACKUP_TEMP_DIR:-/tmp/k3s-backup}"

for VAR in RESTIC_REPO_S3 RESTIC_PASSWORD_S3 AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
    if [[ -z "${!VAR:-}" ]]; then
        echo "ERROR: $VAR is not set in $RESTIC_ENV" >&2
        exit 1
    fi
done

# Do not let leftover local-repo vars steer restic at the T7 / old path.
unset RESTIC_REPOSITORY RESTIC_PASSWORD RESTIC_REPOSITORY2 RESTIC_PASSWORD2

has_kubectl() {
    [[ -x "$KUBECTL" ]] && [[ -f "$KUBECONFIG" ]]
}

# ============================================================================
# Helper: local-path PVC lookup (root-only storage dir)
# ============================================================================

find_pvc() {
    local suffix="$1"
    sudo find "$STORAGE" -maxdepth 1 -name "*_${suffix}" -type d 2>/dev/null | head -1
}

pvc_ok() {
    local path="$1"
    [[ -n "$path" ]] && sudo test -d "$path"
}

service_has_local_data() {
    local svc="$1"
    case "$svc" in
        paperless)
            pvc_ok "$(find_pvc "paperless_paperless-media")" && \
            pvc_ok "$(find_pvc "paperless_paperless-data")" && \
            pvc_ok "$(find_pvc "paperless_paperless-postgres")"
            ;;
        seafile)
            pvc_ok "$(find_pvc "seafile_seafile-data")" && \
            pvc_ok "$(find_pvc "seafile_mariadb-data")"
            ;;
        teslamate)
            pvc_ok "$(find_pvc "teslamate_teslamate-db")"
            ;;
        immich)
            pvc_ok "$(find_pvc "immich_immich-library")"
            ;;
        homeassistant)
            pvc_ok "$(find_pvc "homeassistant_homeassistant-config")"
            ;;
        *)
            return 1
            ;;
    esac
}

# ============================================================================
# Helper: MQTT (never fatal — reporting must not abort a backup)
# ============================================================================

mqtt_pub() {
    local topic="$1" message="$2" retain="${3:-}"
    local retain_flag=""
    [[ -n "$retain" ]] && retain_flag="-r"
    mosquitto_pub -h "$MQTT_HOST" -p "$MQTT_PORT" \
        -u "$MQTT_USER" -P "$MQTT_PASSWORD" \
        -t "$topic" -m "$message" $retain_flag \
        2>/dev/null || echo "WARN: MQTT publish failed (non-fatal) topic=$topic"
}

send_discovery() {
    local service="$1" display_name="$2"
    local payload
    payload=$(cat <<EOF
{
  "name": "${display_name}",
  "object_id": "backup_${service}",
  "unique_id": "backup_${service}",
  "state_topic": "$(mqtt_state_topic "$service")",
  "json_attributes_topic": "$(mqtt_attributes_topic "$service")",
  "icon": "mdi:backup-restore",
  "device": {
    "identifiers": ["k3s_backup"],
    "name": "k3s Backup",
    "model": "Restic → Hetzner S3",
    "manufacturer": "Homelab"
  }
}
EOF
)
    mqtt_pub "$(mqtt_discovery_topic "$service")" "$payload" retain
}

send_state() {
    local service="$1" state="$2"
    echo "MQTT [$service]: $state"
    mqtt_pub "$(mqtt_state_topic "$service")" "$state" retain
}

send_attributes() {
    local service="$1" json="$2"
    echo "MQTT [$service]: sending attributes"
    mqtt_pub "$(mqtt_attributes_topic "$service")" "$json" retain
}

# ============================================================================
# Helper: Restic
# ============================================================================

restic_env() {
    # Inline env so sudo does not need -E (and does not inherit a local RESTIC_REPO).
    sudo RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" \
        AWS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" \
        AWS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY" \
        restic -r "$RESTIC_REPO_S3" "$@"
}

parse_restic_stats() {
    local output="$1"
    local files_new files_changed dirs_new
    files_new=$(echo    "$output" | grep "Files:" | awk '{print $2}' | grep -o '[0-9]*' || echo "0")
    files_changed=$(echo "$output" | grep "Files:" | awk '{print $4}' | grep -o '[0-9]*' || echo "0")
    dirs_new=$(echo     "$output" | grep "Dirs:"  | awk '{print $2}' | grep -o '[0-9]*' || echo "0")
    echo "${files_new:-0}|${files_changed:-0}|${dirs_new:-0}"
}

run_restic_backup() {
    local service="$1"
    shift
    local extra_paths=("$@")

    echo ""
    echo "--- Restic backup: $service (node $NODE_NAME) ---"
    local output
    output=$(restic_env backup "${extra_paths[@]}" \
        --tag "$service" \
        --tag "$NODE_NAME" \
        --verbose 2>&1)
    echo "$output"

    IFS='|' read -r \
        "LAST_FILES_NEW" "LAST_FILES_CHANGED" "LAST_DIRS_NEW" \
        <<< "$(parse_restic_stats "$output")"

    LAST_SNAPSHOT_COUNT=$(restic_env snapshots --tag "$service" --json 2>/dev/null \
        | jq '. | length' || echo "0")
}

publish_service_success() {
    local svc="$1"
    send_state "$svc" "success"
    send_attributes "$svc" "$(cat <<EOF
{
  "last_run": "$(date --iso-8601=seconds)",
  "status": "success",
  "node": "$NODE_NAME",
  "files_new": ${LAST_FILES_NEW:-0},
  "files_changed": ${LAST_FILES_CHANGED:-0},
  "snapshot_count": ${LAST_SNAPSHOT_COUNT:-0}
}
EOF
)"
}

# ============================================================================
# Helper: kubectl
# ============================================================================

get_pod() {
    local namespace="$1" selector="$2"
    $KUBECTL get pod -n "$namespace" -l "$selector" \
        --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null
}

require_kubectl() {
    local svc="$1"
    if ! has_kubectl; then
        echo "ERROR: $svc needs kubectl for the DB dump, but $KUBECTL / $KUBECONFIG is missing on $NODE_NAME" >&2
        echo "       Put a kubeconfig on this node (or move the PVC back to the server node)." >&2
        return 1
    fi
}

# ============================================================================
# Service backup functions
# ============================================================================

backup_paperless() {
    local svc="paperless"
    local staging="$BACKUP_TEMP_DIR/$svc"
    mkdir -p "$staging"
    require_kubectl "$svc" || return 1

    echo ""
    echo "=========================================="
    echo "Backing up: Paperless-ngx on $NODE_NAME"
    echo "=========================================="

    local db_pod
    db_pod=$(get_pod "paperless" "app=paperless-db")
    if [[ -z "$db_pod" ]]; then
        echo "ERROR: No running paperless-db pod found" >&2
        return 1
    fi

    local media_pvc data_pvc pg_pvc
    media_pvc=$(find_pvc "paperless_paperless-media")
    data_pvc=$(find_pvc "paperless_paperless-data")
    pg_pvc=$(find_pvc "paperless_paperless-postgres")

    echo "Media PVC: $media_pvc"
    echo "Data PVC:  $data_pvc"

    local dump_in_pod="/var/lib/postgresql/data/k3s_backup.sql"
    echo "Dumping database into PVC..."
    $KUBECTL exec -n paperless "$db_pod" -- \
        pg_dumpall -U paperless -f "$dump_in_pod"

    echo "Compressing dump..."
    sudo gzip -c "$pg_pvc/k3s_backup.sql" \
        > "$staging/paperless_db_$(date +%Y-%m-%d_%H%M%S).sql.gz"

    $KUBECTL exec -n paperless "$db_pod" -- rm -f "$dump_in_pod"

    run_restic_backup "$svc" "$staging" "$media_pvc" "$data_pvc"
    publish_service_success "$svc"
}

backup_seafile() {
    local svc="seafile"
    local staging="$BACKUP_TEMP_DIR/$svc"
    mkdir -p "$staging"
    require_kubectl "$svc" || return 1

    echo ""
    echo "=========================================="
    echo "Backing up: Seafile on $NODE_NAME"
    echo "=========================================="

    local db_pod
    db_pod=$(get_pod "seafile" "app=mariadb")
    if [[ -z "$db_pod" ]]; then
        echo "ERROR: No running seafile mariadb pod found" >&2
        return 1
    fi

    local db_pvc data_pvc
    db_pvc=$(find_pvc "seafile_mariadb-data")
    data_pvc=$(find_pvc "seafile_seafile-data")
    if ! pvc_ok "$db_pvc" || ! pvc_ok "$data_pvc"; then
        echo "ERROR: seafile PVCs missing on $NODE_NAME" >&2
        return 1
    fi

    local dump_in_pod="/var/lib/mysql/k3s_backup.sql"
    echo "Dumping databases (ccnet_db, seafile_db, seahub_db)..."
    $KUBECTL exec -n seafile "$db_pod" -- \
        bash -c 'mariadb-dump -u root -p"$MYSQL_ROOT_PASSWORD" --databases ccnet_db seafile_db seahub_db > '"$dump_in_pod"

    echo "Compressing dump..."
    sudo gzip -c "$db_pvc/k3s_backup.sql" \
        > "$staging/seafile_db_$(date +%Y-%m-%d_%H%M%S).sql.gz"

    $KUBECTL exec -n seafile "$db_pod" -- rm -f "$dump_in_pod"

    echo "Data PVC: $data_pvc/seafile"
    run_restic_backup "$svc" "$staging" "$data_pvc/seafile"
    publish_service_success "$svc"
}

backup_teslamate() {
    local svc="teslamate"
    local staging="$BACKUP_TEMP_DIR/$svc"
    mkdir -p "$staging"
    require_kubectl "$svc" || return 1

    echo ""
    echo "=========================================="
    echo "Backing up: Teslamate on $NODE_NAME"
    echo "=========================================="

    local db_pod
    db_pod=$(get_pod "teslamate" "app=teslamate-db")
    if [[ -z "$db_pod" ]]; then
        echo "ERROR: No running teslamate-db pod found" >&2
        return 1
    fi

    local db_pvc
    db_pvc=$(find_pvc "teslamate_teslamate-db")
    echo "DB PVC: $db_pvc"

    local dump_in_pod="/var/lib/postgresql/data/k3s_backup.sql"
    echo "Dumping database into PVC..."
    $KUBECTL exec -n teslamate "$db_pod" -- \
        pg_dumpall -U teslamate -f "$dump_in_pod"

    echo "Compressing dump..."
    sudo gzip -c "$db_pvc/k3s_backup.sql" \
        > "$staging/teslamate_db_$(date +%Y-%m-%d_%H%M%S).sql.gz"

    $KUBECTL exec -n teslamate "$db_pod" -- rm -f "$dump_in_pod"

    run_restic_backup "$svc" "$staging"
    publish_service_success "$svc"
}

backup_immich() {
    local svc="immich"
    echo ""
    echo "=========================================="
    echo "Backing up: Immich on $NODE_NAME"
    echo "=========================================="

    local lib
    lib=$(find_pvc "immich_immich-library")
    if ! pvc_ok "$lib"; then
        echo "ERROR: immich library PVC not found on $NODE_NAME" >&2
        return 1
    fi
    if [[ -z "$(sudo ls -A "$lib" 2>/dev/null)" ]]; then
        echo "FATAL: immich library dir is EMPTY — refusing (scheinbackup)" >&2
        return 1
    fi
    echo "Library PVC: $lib"
    # Immich DB dump is written into the library by Immich's own worker (~02:00).
    run_restic_backup "$svc" "$lib"
    publish_service_success "$svc"
}

backup_homeassistant() {
    local svc="homeassistant"
    echo ""
    echo "=========================================="
    echo "Backing up: Home Assistant on $NODE_NAME"
    echo "=========================================="

    local cfg
    cfg=$(find_pvc "homeassistant_homeassistant-config")
    if ! pvc_ok "$cfg"; then
        echo "ERROR: HA config PVC not found on $NODE_NAME" >&2
        return 1
    fi
    echo "Config PVC: $cfg"

    echo ""
    echo "--- Restic backup: $svc (node $NODE_NAME) ---"
    local output exit_code=0
    output=$(restic_env backup "$cfg" \
        --tag "$svc" \
        --tag "$NODE_NAME" \
        --ignore-inode \
        --exclude="*.log" \
        --exclude="*.db" \
        --exclude="*.db-shm" \
        --exclude="*.db-wal" \
        --exclude=".storage" \
        --exclude=".cloud" \
        --verbose 2>&1) || exit_code=$?

    if [[ $exit_code -eq 3 ]]; then
        echo "Warning: Home Assistant backup incomplete (locked files), continuing..."
        exit_code=0
    elif [[ $exit_code -ne 0 ]]; then
        echo "$output"
        echo "ERROR: Home Assistant backup failed with exit code $exit_code" >&2
        return "$exit_code"
    fi
    echo "$output"

    IFS='|' read -r \
        "LAST_FILES_NEW" "LAST_FILES_CHANGED" "LAST_DIRS_NEW" \
        <<< "$(parse_restic_stats "$output")"

    LAST_SNAPSHOT_COUNT=$(restic_env snapshots --tag "$svc" --json 2>/dev/null \
        | jq '. | length' || echo "0")

    publish_service_success "$svc"
}

# ============================================================================
# Discover local services
# ============================================================================

echo "Node: $NODE_NAME  storage: $STORAGE"
echo "Detecting services with local PVCs..."
ACTIVE_SERVICES=""
for svc in $KNOWN_SERVICES; do
    if service_has_local_data "$svc"; then
        echo "  + $svc (local data)"
        ACTIVE_SERVICES="$ACTIVE_SERVICES $svc"
    else
        echo "  - $svc (no local PVC, skip)"
    fi
done
ACTIVE_SERVICES="${ACTIVE_SERVICES# }"

if [[ -n "$ONLY_SERVICE" ]]; then
    if [[ " $KNOWN_SERVICES " != *" $ONLY_SERVICE "* ]]; then
        echo "ERROR: unknown service '$ONLY_SERVICE' (known: $KNOWN_SERVICES)" >&2
        exit 1
    fi
    if [[ " $ACTIVE_SERVICES " != *" $ONLY_SERVICE "* ]]; then
        echo "ERROR: $ONLY_SERVICE has no local PVC on $NODE_NAME — not backing up from the wrong node" >&2
        exit 1
    fi
    ACTIVE_SERVICES="$ONLY_SERVICE"
fi

if [[ "$DISCOVER_ONLY" == "true" ]]; then
    if [[ -z "$ACTIVE_SERVICES" ]]; then
        echo "No local services."
    else
        echo "Would back up: $ACTIVE_SERVICES"
    fi
    exit 0
fi

if [[ -z "$ACTIVE_SERVICES" ]]; then
    echo "No local services found — nothing to back up on $NODE_NAME."
    exit 0
fi

echo "Active local services: $ACTIVE_SERVICES"

# ============================================================================
# Cleanup / error handler
# ============================================================================

START_TIME=$(date +%s)
NODE_REPORTED=0

cleanup() {
    local exit_code=$?
    if [[ $exit_code -ne 0 && "${NODE_REPORTED:-0}" != "1" ]]; then
        echo "ERROR: Backup aborted unexpectedly (exit $exit_code)"
        send_state "$NODE_SENSOR" "failed" || true
    fi
    if [[ -d "$BACKUP_TEMP_DIR" ]]; then
        echo "Cleaning up $BACKUP_TEMP_DIR..."
        rm -rf "$BACKUP_TEMP_DIR"
    fi
    unset RESTIC_PASSWORD_S3 MQTT_PASSWORD AWS_SECRET_ACCESS_KEY
}

trap cleanup EXIT

# ============================================================================
# Main
# ============================================================================

send_discovery "$NODE_SENSOR" "Node ${NODE_NAME}"
send_state "$NODE_SENSOR" "running"

for svc in $ACTIVE_SERVICES; do
    send_discovery "$svc" "$(service_display_name "$svc")"
    send_state "$svc" "running"
done

mkdir -p "$BACKUP_TEMP_DIR"

STATS_DIR="$BACKUP_TEMP_DIR/.stats"
mkdir -p "$STATS_DIR"
FAILED_SERVICES=""

for svc in $ACTIVE_SERVICES; do
    rc=0
    (
        set -e
        case "$svc" in
            paperless)     backup_paperless ;;
            seafile)       backup_seafile ;;
            teslamate)     backup_teslamate ;;
            immich)        backup_immich ;;
            homeassistant) backup_homeassistant ;;
            *) echo "WARNING: No backup function for '$svc' — skipping"; exit 0 ;;
        esac
        printf '%s|%s\n' "${LAST_FILES_NEW:-0}" "${LAST_FILES_CHANGED:-0}" \
            > "$STATS_DIR/$svc"
    ) &
    wait $! || rc=$?

    if [[ $rc -ne 0 ]]; then
        echo "ERROR: Backup for '$svc' failed (exit $rc) — continuing with remaining services"
        FAILED_SERVICES="$FAILED_SERVICES $svc"
        send_state "$svc" "failed" || true
        send_attributes "$svc" "$(cat <<EOF
{
  "last_run": "$(date --iso-8601=seconds)",
  "status": "failed",
  "node": "$NODE_NAME",
  "error": "exit code $rc",
  "last_error_time": "$(date --iso-8601=seconds)"
}
EOF
)" || true
    fi
done
FAILED_SERVICES="${FAILED_SERVICES# }"

TOTAL_FILES_NEW=0
TOTAL_FILES_CHANGED=0
for svc in $ACTIVE_SERVICES; do
    [[ -f "$STATS_DIR/$svc" ]] || continue
    IFS='|' read -r n c < "$STATS_DIR/$svc"
    TOTAL_FILES_NEW=$((TOTAL_FILES_NEW         + ${n:-0}))
    TOTAL_FILES_CHANGED=$((TOTAL_FILES_CHANGED + ${c:-0}))
done

echo ""
echo "=========================================="
echo "Repository Statistics"
echo "=========================================="

REPO_STATS=$(restic_env stats --mode raw-data --json 2>/dev/null || echo "{}")
REPO_SIZE_BYTES=$(echo "$REPO_STATS" | jq -r '.total_size // 0')
REPO_SIZE_GB=$(echo "scale=2; $REPO_SIZE_BYTES / 1024 / 1024 / 1024" | bc | awk '{printf "%.2f", $0}')
SNAPSHOT_COUNT=$(restic_env snapshots --json 2>/dev/null | jq '. | length' || echo "0")

echo "Repository size: ${REPO_SIZE_GB} GB — Snapshots: $SNAPSHOT_COUNT"

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

echo ""
echo "=========================================="
if [[ -n "$FAILED_SERVICES" ]]; then
    echo "Backup finished with failures — ${DURATION}s"
    echo "Failed services: $FAILED_SERVICES"
    NODE_STATE="failed"
else
    echo "Backup complete — ${DURATION}s"
    NODE_STATE="success"
fi
echo "=========================================="

TIME_KEY="last_success_time"
[[ "$NODE_STATE" == "success" ]] || TIME_KEY="last_error_time"

send_state "$NODE_SENSOR" "$NODE_STATE"
send_attributes "$NODE_SENSOR" "$(cat <<EOF
{
  "last_run": "$(date --iso-8601=seconds)",
  "$TIME_KEY": "$(date --iso-8601=seconds)",
  "status": "$NODE_STATE",
  "node": "$NODE_NAME",
  "failed_services": "$FAILED_SERVICES",
  "duration_seconds": $DURATION,
  "files_new": $TOTAL_FILES_NEW,
  "files_changed": $TOTAL_FILES_CHANGED,
  "repository_size_gb": $REPO_SIZE_GB,
  "snapshot_count": $SNAPSHOT_COUNT,
  "active_services": "$ACTIVE_SERVICES"
}
EOF
)"
NODE_REPORTED=1

echo "Backup script finished at $(date --iso-8601=ns)"

if [[ -n "$FAILED_SERVICES" ]]; then
    exit 1
fi
