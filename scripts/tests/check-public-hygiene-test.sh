#!/usr/bin/env bash
# Tests for scripts/check-public-hygiene.sh
# Run from anywhere: scripts/tests/check-public-hygiene-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK="$ROOT/scripts/check-public-hygiene.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0

run_check() {
    local diff_file="$1"
    "$CHECK" --diff-file "$diff_file" >"$TMP/out" 2>&1
}

assert_pass() {
    local name="$1"
    local diff_file="$2"
    local rc=0
    run_check "$diff_file" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        echo "PASS  $name"
        pass=$((pass + 1))
    else
        echo "FAIL  $name (expected pass, exit $rc)"
        sed 's/^/      /' "$TMP/out"
        fail=$((fail + 1))
    fi
}

assert_fail() {
    local name="$1"
    local diff_file="$2"
    local needle="$3"
    local rc=0
    run_check "$diff_file" || rc=$?
    if [[ "$rc" -ne 0 ]] && grep -q -- "$needle" "$TMP/out"; then
        echo "PASS  $name"
        pass=$((pass + 1))
    else
        echo "FAIL  $name (expected fail mentioning '$needle', exit $rc)"
        sed 's/^/      /' "$TMP/out"
        fail=$((fail + 1))
    fi
}

write_diff() {
    local path="$1"
    local body="$2"
    local dest="$3"
    cat >"$dest" <<EOF
diff --git a/${path} b/${path}
new file mode 100644
--- /dev/null
+++ b/${path}
@@ -0,0 +1,$(( $(printf '%s\n' "$body" | wc -l) )) @@
$(printf '%s\n' "$body" | sed 's/^/+/')
EOF
}

# --- empty / benign ----------------------------------------------------------

cat >"$TMP/empty.diff" <<'EOF'
EOF
assert_pass "empty diff" "$TMP/empty.diff"

write_diff "docs/services/pihole.md" \
    '`LAN-CIDR` is the Fritz!Box default 192.168.178.0/24.' \
    "$TMP/cidr.diff"
assert_pass "RFC1918 CIDR" "$TMP/cidr.diff"

write_diff "docs/platform/os-setup.md" \
    '[ -z "${GATEWAY:-}" ] && GATEWAY=192.168.178.1' \
    "$TMP/gw.diff"
assert_pass "Fritzbox default gateway" "$TMP/gw.diff"

write_diff "apps/homeassistant/dashboards/homelab.yaml" \
    'entity: sensor.8_8_4_4_jitter
entity: binary_sensor.YOUR_MYFRITZ_ID_myfritz_net
entity: sensor.YOUR_POWERLINE_IP_paketverlust' \
    "$TMP/placeholders.diff"
assert_pass "dashboard placeholders and public DNS entity" "$TMP/placeholders.diff"

write_diff "docs/platform/k3s.md" \
    'cluster-cidr: "10.42.0.0/16,fd42::/56"
service-cidr: "10.43.0.0/16"
resolver 10.43.0.10
image: apache/tika:3.4.0.0@sha256:abc123
multicast 224.0.0.251:5353
blocked → 0.0.0.0
ansible_host: 192.0.2.10' \
    "$TMP/benign-ips.diff"
assert_pass "pod CIDR, versions, multicast, TEST-NET, kube-dns" "$TMP/benign-ips.diff"

write_diff "apps/freshrss/freshrss-ingress.yaml.example" \
    '        - freshrss.example.com
    - host: ha.example.com
    email: you@example.com' \
    "$TMP/example-domain.diff"
assert_pass "example.com hosts and email" "$TMP/example-domain.diff"

write_diff "clusters/raspi/apps.yaml" \
    '    substituteFrom:
      - kind: Secret
        name: cluster-vars' \
    "$TMP/flux-secret-ref.diff"
assert_pass "Flux substituteFrom kind: Secret" "$TMP/flux-secret-ref.diff"

write_diff "apps/pihole/pihole-secret.yaml.example" \
    'kind: Secret
stringData:
  FTLCONF_webserver_api_password: "<admin-passwort>"' \
    "$TMP/example-secret.diff"
assert_pass "example Secret template" "$TMP/example-secret.diff"

write_diff "apps/pihole/pihole-secret.sops.yaml" \
    'kind: Secret
stringData:
  FTLCONF_webserver_api_password: ENC[AES256_GCM,data:abc,type:str]
sops:
  version: 3.12.2' \
    "$TMP/sops-ok.diff"
assert_pass "encrypted sops Secret" "$TMP/sops-ok.diff"

write_diff "scripts/.restic.env.example" \
    'export RESTIC_PASSWORD_S3="a_strong_random_passphrase_for_the_s3_repo"
export AWS_SECRET_ACCESS_KEY="YOUR_HETZNER_S3_SECRET_ACCESS_KEY"' \
    "$TMP/env-example.diff"
assert_pass "credential .example template" "$TMP/env-example.diff"

write_diff "apps/seafile/seafile.yaml" \
    '          env:
            - name: MYSQL_PASSWORD
              valueFrom:
                secretKeyRef:
                  key: MYSQL_PASSWORD' \
    "$TMP/secret-keyref.diff"
assert_pass "secretKeyRef / env var names without values" "$TMP/secret-keyref.diff"

write_diff "scripts/backup.sh" \
    'source "$MQTT_ENV"
restic_env() {
    sudo RESTIC_PASSWORD="$RESTIC_PASSWORD_S3" restic -r "$RESTIC_REPO_S3" "$@"
}' \
    "$TMP/var-refs.diff"
assert_pass "shell variable references to secrets" "$TMP/var-refs.diff"

write_diff ".sops.yaml" \
    'creation_rules:
  - path_regex: .*\\.sops\\.yaml$
    age: age1yubikey1qvj2qyvcuk9a5h4mnw5g2kx29ar6r76jxf70z7p6ueywvs5x5pjy6veqz6s' \
    "$TMP/sops-config.diff"
assert_pass "root .sops.yaml age public keys" "$TMP/sops-config.diff"

write_diff "docs/operations/renovate.md" \
    'See https://github.com/Spiev/k3s and https://docs.github.com/en/actions' \
    "$TMP/github-urls.diff"
assert_pass "github.com URLs" "$TMP/github-urls.diff"

write_diff "apps/pihole/pihole-secret.sops.yaml" \
    'metadata:
  name: pihole-secret
  namespace: pihole
  labels:
    app: pihole
stringData:
  FTLCONF_webserver_api_password: ENC[AES256_GCM,data:abc,type:str]' \
    "$TMP/sops-metadata.diff"
assert_pass "sops metadata name/namespace/labels" "$TMP/sops-metadata.diff"

write_diff "apps/pihole/pihole-ingress.yaml.example" \
    '    - host: pihole.fritz.box
        - grafana.fritz.box
        - teslamate.fritz.box' \
    "$TMP/fritz-box.diff"
assert_pass "fritz.box LAN example hosts" "$TMP/fritz-box.diff"

write_diff "apps/pihole/pihole.yaml" \
    'value: pihole.svc.cluster.local
args: ["--host", "collabora.seafile.svc"]
url: http://seafile.seafile.svc.cluster.local' \
    "$TMP/k8s-dns.diff"
assert_pass "in-cluster service DNS" "$TMP/k8s-dns.diff"

write_diff "docs/platform/sops.md" \
    '```yaml
apiVersion: v1
kind: Secret
metadata:
  name: pihole-secret
```' \
    "$TMP/docs-secret.diff"
assert_pass "kind: Secret in documentation" "$TMP/docs-secret.diff"

write_diff "scripts/README.md" \
    'cp .ha.env.example .ha.env && chmod 600 .ha.env' \
    "$TMP/ha-env-example.diff"
assert_pass "filename .ha.env.example is not a host" "$TMP/ha-env-example.diff"

# --- violations --------------------------------------------------------------

write_diff "apps/homeassistant/dashboards/homelab.yaml" \
    '              - entity: binary_sensor.fahrradkeller_192_168_178_183
              - entity: sensor.192_168_178_183_jitter' \
    "$TMP/lan-underscore.diff"
assert_fail "LAN IP in HA entity id" "$TMP/lan-underscore.diff" "192.168.178."

write_diff "docs/architecture.md" \
    'The agent node is at 192.168.178.113 on the LAN.' \
    "$TMP/lan-dotted.diff"
assert_fail "LAN host IPv4" "$TMP/lan-dotted.diff" "192.168.178."

write_diff "docs/architecture.md" \
    'Public UI: https://ha.not-example.org/lovelace' \
    "$TMP/real-host.diff"
assert_fail "service host not example.com" "$TMP/real-host.diff" "ha.not-example.org"

write_diff "docs/architecture.md" \
    'Contact: admin@homelab.invalid' \
    "$TMP/email.diff"
assert_fail "non-example email" "$TMP/email.diff" "@"

write_diff "apps/pihole/pihole-secret.yaml" \
    'apiVersion: v1
kind: Secret
metadata:
  name: pihole-secret
stringData:
  FTLCONF_webserver_api_password: "hunter2hunter2"' \
    "$TMP/plain-secret.diff"
assert_fail "plaintext Secret manifest" "$TMP/plain-secret.diff" "kind: Secret"

write_diff "apps/pihole/pihole-secret.sops.yaml" \
    'kind: Secret
stringData:
  FTLCONF_webserver_api_password: "plaintext-password-here"' \
    "$TMP/sops-plain.diff"
assert_fail "unencrypted value in sops file" "$TMP/sops-plain.diff" "sops"

write_diff "scripts/.restic.env" \
    'export RESTIC_PASSWORD_S3="supersecretvalue"' \
    "$TMP/cred-file.diff"
assert_fail "credential file path" "$TMP/cred-file.diff" ".restic.env"

write_diff "apps/freshrss/freshrss-tls-ingress.yaml" \
    '    - host: freshrss.example.com' \
    "$TMP/real-ingress.diff"
assert_fail "gitignored ingress filename staged" "$TMP/real-ingress.diff" "ingress"

write_diff "docs/notes.md" \
    'token: "ghp_abcdefghijklmnopqrstuvwxyz0123456789"' \
    "$TMP/gh-token.diff"
assert_fail "GitHub token prefix" "$TMP/gh-token.diff" "ghp_"

write_diff "docs/notes.md" \
    'AGE-SECRET-KEY-1ABCDEFGHIJKLMNOPQRSTUVWXYZ' \
    "$TMP/age-secret.diff"
assert_fail "age private key" "$TMP/age-secret.diff" "AGE-SECRET-KEY"

write_diff "docs/notes.md" \
    '-----BEGIN OPENSSH PRIVATE KEY-----' \
    "$TMP/ssh-key.diff"
assert_fail "OpenSSH private key" "$TMP/ssh-key.diff" "PRIVATE KEY"

echo
echo "$pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
