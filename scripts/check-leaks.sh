#!/usr/bin/env bash
# Leak check: scan a unified diff's added lines for secrets,
# plaintext Secret manifests, Fritzbox LAN host IPs, and real service hosts.
#
# Designed for this repo's conventions (placeholders, SOPS, gitignored
# ingress). Only ADDED lines are considered — historical files are not
# re-litigated. Conservative rules: prefer a miss over a false positive.
#
# Usage:
#   scripts/check-leaks.sh --staged
#   scripts/check-leaks.sh --range <from> <to>
#   scripts/check-leaks.sh --diff-file <path>
set -euo pipefail

usage() {
    sed -n '2,14p' "$0" | tr -d '#'
    exit 2
}

MODE=""
RANGE_FROM=""
RANGE_TO=""
DIFF_FILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --staged) MODE=staged; shift ;;
        --range)
            MODE=range
            RANGE_FROM="${2:-}"
            RANGE_TO="${3:-}"
            if [[ -z "$RANGE_FROM" || -z "$RANGE_TO" ]]; then
                echo "ERROR: --range requires <from> <to>" >&2
                exit 2
            fi
            shift 3
            ;;
        --diff-file)
            MODE=file
            DIFF_FILE="${2:-}"
            if [[ -z "$DIFF_FILE" ]]; then
                echo "ERROR: --diff-file requires a path" >&2
                exit 2
            fi
            shift 2
            ;;
        -h|--help) usage ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage ;;
    esac
done

if [[ -z "$MODE" ]]; then
    if [[ -n "${GITHUB_EVENT_NAME:-}" ]]; then
        echo "ERROR: in CI pass --range <from> <to>" >&2
        exit 2
    fi
    MODE=staged
fi

collect_diff() {
    case "$MODE" in
        staged)
            git diff --cached -U0 --no-color --diff-filter=ACMR
            ;;
        range)
            git diff "$RANGE_FROM" "$RANGE_TO" -U0 --no-color --diff-filter=ACMR
            ;;
        file)
            if [[ "$DIFF_FILE" == "-" ]]; then
                cat
            else
                cat "$DIFF_FILE"
            fi
            ;;
    esac
}

# Skip our own fixtures / pattern source so the check can be committed.
skip_path() {
    local p="$1"
    [[ "$p" == scripts/check-leaks.sh ]] && return 0
    [[ "$p" == scripts/tests/* ]] && return 0
    return 1
}

is_example_path() {
    local p="$1"
    [[ "$p" == *.example ]] && return 0
    [[ "$p" == *.example.* ]] && return 0
    return 1
}

is_sops_resource() {
    local p="$1"
    [[ "$p" == *.sops.yaml || "$p" == *.sops.yml ]] || return 1
    [[ "$p" == ".sops.yaml" || "$p" == ".sops.yml" ]] && return 1
    return 0
}

is_sensitive_path() {
    local p="$1" base
    base="$(basename "$p")"
    case "$base" in
        .mqtt_credentials|.mqtt.env|.restic.env|.ha.env|.env)
            return 0
            ;;
        hosts.yml)
            [[ "$p" == ansible/inventory/* ]] && return 0
            ;;
        cluster-issuer.yaml|cluster-issuer.yml)
            return 0
            ;;
        security-hardening-notes.md)
            return 0
            ;;
    esac
    # Real ingress manifests (templates are *.example).
    if [[ "$p" == *ingress.yaml || "$p" == *ingress.yml ]]; then
        is_example_path "$p" && return 1
        return 0
    fi
    if [[ "$p" == ansible/host_vars/* ]]; then
        is_example_path "$p" && return 1
        return 0
    fi
    return 1
}

# Fritzbox default LAN hosts, not the documented .0/24 or gateway .1
lan_host_in() {
    local s="$1"
    local n="${s//_/.}"
    if [[ "$n" =~ 192\.168\.178\.([2-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-4])([^0-9]|$) ]]; then
        return 0
    fi
    return 1
}

ALLOWED_EMAIL_DOMAINS='^(example\.com|example\.org|example\.net|github\.com|users\.noreply\.github\.com|noreply\.github\.com)$'
SVC_PREFIX='ha|photos|rss|files|paperless|tm|teslamate|pihole|grafana|freshrss|seafile|immich|vaultwarden|vw|collabora'

email_domain() {
    local addr="$1"
    echo "${addr##*@}" | tr '[:upper:]' '[:lower:]'
}

# True for hosts that are intentional in this public repo (not a personal domain).
allowed_service_host() {
    local h
    h="$(echo "$1" | tr '[:upper:]' '[:lower:]')"
    case "$h" in
        *.example.com|*.example.org|*.example.net) return 0 ;;
        *.fritz.box) return 0 ;;
        *.svc.cluster.local|*.cluster.local|*.svc) return 0 ;;
        *.github.io) return 0 ;;  # public Helm chart indexes
        *.example) return 0 ;;  # filename suffix, e.g. .ha.env.example
    esac
    return 1
}

# SOPS leaves metadata in cleartext; only data/stringData values are ciphertext.
SOPS_SKIP_KEYS='^(kms|gcp_kms|azure_kv|hc_vault|age|lastmodified|mac|pgp|unencrypted_suffix|encrypted_regex|path_regex|version|recipient|created_at|enc|unencrypted_regex|encrypted_suffix|shamir_threshold|mac_only_encrypted|name|namespace|app|managed-by|type|kind|apiVersion|labels|annotations|stringData|data|metadata|sops)$'

sops_plaintext_value() {
    local line="$1" key value
    [[ "$line" == *'ENC['* ]] && return 1
    [[ "$line" == *'${'* ]] && return 1
    [[ "$line" == *YOUR_* ]] && return 1
    [[ "$line" == *'<'* ]] && return 1
    if [[ "$line" =~ ^[[:space:]]+([A-Za-z0-9_.-]+):[[:space:]]+(.+)$ ]]; then
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        [[ "$key" =~ $SOPS_SKIP_KEYS ]] && return 1
        [[ "$value" == '|'* || "$value" == '>'* || "$value" == '{'* || "$value" == '['* ]] && return 1
        [[ "$value" == '[]' || "$value" == '{}' ]] && return 1
        value="${value%\"}"
        value="${value#\"}"
        value="${value%\'}"
        value="${value#\'}"
        [[ ${#value} -lt 6 ]] && return 1
        [[ "$value" =~ ^[0-9.]+$ ]] && return 1
        [[ "$value" == true || "$value" == false || "$value" == null ]] && return 1
        return 0
    fi
    return 1
}

FINDINGS=()

note() {
    FINDINGS+=("$1")
}

scan() {
    local path="" line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^\+\+\+[[:space:]]+b/(.+)$ ]]; then
            path="${BASH_REMATCH[1]}"
            if skip_path "$path"; then
                path=""
                continue
            fi
            if is_sensitive_path "$path"; then
                note "blocked path ${path} (credential, ingress, or local-only file)"
            fi
            continue
        fi
        if [[ "$line" =~ ^\+\+\+ ]]; then
            path=""
            continue
        fi
        [[ -z "$path" ]] && continue
        [[ "$line" != +* ]] && continue
        [[ "$line" == +++* ]] && continue
        line="${line:1}"

        if lan_host_in "$line"; then
            note "LAN host IP (192.168.178.*) in ${path}: ${line}"
        fi

        if [[ "$line" == *AGE-SECRET-KEY-* ]]; then
            note "AGE-SECRET-KEY in ${path}"
        fi
        if [[ "$line" == *'BEGIN OPENSSH PRIVATE KEY'* || \
              "$line" == *'BEGIN RSA PRIVATE KEY'* || \
              "$line" == *'BEGIN EC PRIVATE KEY'* || \
              "$line" == *'BEGIN PGP PRIVATE KEY'* ]]; then
            note "PRIVATE KEY block in ${path}"
        fi
        if [[ "$line" =~ ghp_[A-Za-z0-9_]{20,} || \
              "$line" =~ github_pat_[A-Za-z0-9_]{20,} || \
              "$line" =~ gho_[A-Za-z0-9_]{20,} ]]; then
            note "GitHub token prefix (ghp_/github_pat_/gho_) in ${path}"
        fi

        if [[ "$line" =~ ^kind:[[:space:]]*Secret[[:space:]]*$ ]]; then
            if ! is_example_path "$path" && ! is_sops_resource "$path" && [[ "$path" != docs/* ]]; then
                note "plaintext kind: Secret manifest in ${path} (use *.sops.yaml)"
            fi
        fi

        if is_sops_resource "$path" && ! is_example_path "$path"; then
            if sops_plaintext_value "$line"; then
                note "unencrypted value in sops file ${path}: ${line}"
            fi
        fi

        # Service-style hosts (ha.X.Y etc.) that are not an allowed suffix
        local host
        while read -r host; do
            [[ -z "$host" ]] && continue
            if ! allowed_service_host "$host"; then
                note "service host ${host} in ${path} (use example.com or a placeholder)"
            fi
        done < <(grep -oE "\b(${SVC_PREFIX})\.[A-Za-z0-9.-]+\.[A-Za-z]{2,}" <<<"$line" || true)

        local addr domain
        while read -r addr; do
            [[ -z "$addr" ]] && continue
            domain="$(email_domain "$addr")"
            if [[ ! "$domain" =~ $ALLOWED_EMAIL_DOMAINS ]]; then
                note "email address ${addr} in ${path}"
            fi
        done < <(grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' <<<"$line" || true)
    done
}

DIFF_TEXT="$(collect_diff || true)"
if [[ -n "$DIFF_TEXT" ]]; then
    scan <<<"$DIFF_TEXT"
fi

if [[ ${#FINDINGS[@]} -eq 0 ]]; then
    echo "check-leaks: OK"
    exit 0
fi

echo "check-leaks: FAIL (${#FINDINGS[@]} finding(s))"
for f in "${FINDINGS[@]}"; do
    echo "  - $f"
done
echo
echo "Public repo: use placeholders (YOUR_*, example.com), SOPS for Secrets,"
echo "and keep real ingress/credential files gitignored."
exit 1
