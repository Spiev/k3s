# GitOps with Flux CD

Prerequisite: [k3s](./k3s.md) and [SOPS + age](./sops.md) completed, cluster is running.

Flux monitors this Git repository and automatically deploys any change pushed to `main`. The cluster state always mirrors the repo state — no manual `kubectl apply` needed for managed services.

---

## How authentication works

Flux authenticates against GitHub using a **GitHub App** (`k3s-flux`), installed on this repository. The App's private key is stored as a Kubernetes Secret in the cluster — no static tokens, no SSH deploy keys.

```
  flux-system namespace
 ┌─────────────────────────────────────────────┐
 │                                             │
 │  ┌──────────────────────┐                  │
 │  │  github-app-auth     │                  │
 │  │  Secret              │                  │
 │  │                      │                  │
 │  │  - App ID            │                  │
 │  │  - Installation ID   │                  │
 │  │  - Private Key (.pem)│                  │
 │  └──────────┬───────────┘                  │
 │             │ reads                         │
 │  ┌──────────▼───────────┐                  │
 │  │  source-controller   │                  │
 │  └──────────┬───────────┘                  │
 │             │                               │
 └─────────────┼───────────────────────────────┘
               │
               │ 1) POST /app/installations/{id}/access_tokens
               │    (JWT signed with private key)
               ▼
        ┌──────────────┐
        │  GitHub API  │  ──────────────────────────────────┐
        └──────────────┘                                    │
                                    2) short-lived token    │
               ┌────────────────────────────────────────────┘
               │
               │ 3) git fetch via HTTPS + token  (every 1 min)
               ▼
        ┌──────────────────────┐
        │  github.com/Spiev/k3s│
        └──────────────────────┘

  Token expires after 1h → source-controller repeats step 1 automatically
```

**Why GitHub App instead of a Personal Access Token or SSH key?**

| | PAT | SSH Deploy Key | GitHub App |
|---|---|---|---|
| Expires | optional / never | never | auto-refreshed (1h) |
| Scope | account-wide | per repo | per repo |
| Revokable without impact | no | yes | yes |
| Audit trail | no | no | yes |

The private key never leaves the cluster Secret — Flux generates a fresh token via the GitHub API before each token expiry.

---

## Why Flux instead of ArgoCD?

- Lighter resource footprint (fits on a Raspi)
- Pull-based: no webhook needed, works behind NAT
- SOPS decryption built into `kustomize-controller` — no extra controller needed
- Native `HelmRelease` support → Renovate can track Helm chart versions automatically

---

## Step 1 — Create a GitHub App

Flux needs write access to the repo to commit its own manifests during bootstrap.

**Create a new GitHub App** under Settings → Developer Settings → GitHub Apps → New GitHub App:

| Field | Value |
|---|---|
| Name | `k3s-flux` (or similar) |
| Homepage URL | `https://github.com/Spiev/k3s` |
| Webhooks | disable |

**Repository Permissions:**

| Permission | Level |
|---|---|
| Contents | Read & write |
| Metadata | Read |

After creation:
1. Note the **App ID** (shown on the app page under "About")
2. Generate a **private key** (bottom of the app page) → save the `.pem` file in Vaultwarden
3. **Install the app** on the `k3s` repository (Settings → Install App)
4. Note the **Installation ID** from the URL after installation: `github.com/settings/installations/<INSTALLATION_ID>`

---

## Step 2 — Bootstrap Flux (on the Pi)

Copy the private key `.pem` to the Pi:

```bash
scp k3s-flux.pem k3s:~/.config/flux-github-app.pem
ssh k3s "chmod 600 ~/.config/flux-github-app.pem"
```

Install Flux CLI on the Pi:

```bash
ssh k3s "curl -s https://fluxcd.io/install.sh | sudo bash"
```

`flux bootstrap github` does not support GitHub App flags directly — a short-lived installation token must be generated first. The token is only used for the bootstrap push itself; after bootstrap, Flux uses the GitHub App secret for all ongoing pulls (see Step 3).

> **Branch Protection:** On personal GitHub accounts, bypass actors are not available. Temporarily disable the branch protection rule for `main` before running bootstrap, then re-enable it afterwards.

```bash
ssh k3s "
APP_ID=<APP_ID>
INSTALLATION_ID=<INSTALLATION_ID>
PEM=~/.config/flux-github-app.pem

NOW=\$(date +%s)
IAT=\$((NOW - 60))
EXP=\$((NOW + 600))
HEADER=\$(echo -n '{\"alg\":\"RS256\",\"typ\":\"JWT\"}' | base64 -w0 | tr -d '=' | tr '/+' '_-')
PAYLOAD=\$(echo -n \"{\\\"iat\\\":\${IAT},\\\"exp\\\":\${EXP},\\\"iss\\\":\\\"\${APP_ID}\\\"}\" | base64 -w0 | tr -d '=' | tr '/+' '_-')
SIG_INPUT=\"\${HEADER}.\${PAYLOAD}\"
SIG=\$(echo -n \"\$SIG_INPUT\" | openssl dgst -sha256 -sign \$PEM | base64 -w0 | tr -d '=' | tr '/+' '_-')
JWT=\"\${SIG_INPUT}.\${SIG}\"

TOKEN=\$(curl -s -X POST \
  -H \"Authorization: Bearer \$JWT\" \
  -H \"Accept: application/vnd.github+json\" \
  https://api.github.com/app/installations/\${INSTALLATION_ID}/access_tokens | jq -r '.token')

GITHUB_TOKEN=\$TOKEN flux bootstrap github \
  --owner=Spiev \
  --repository=k3s \
  --branch=main \
  --path=clusters/raspi \
  --personal
"
```

> **Do not use `--token-auth`** — that flag stores the short-lived installation token in the cluster, which expires after 1 hour and breaks Flux pulls. Without the flag, bootstrap creates an SSH deploy key by default, which we immediately replace in Step 3.

Flux:
1. Installs itself into the cluster (`flux-system` namespace)
2. Commits `clusters/raspi/flux-system/` to the repo
3. Starts watching the repo from that point on

Verify:

```bash
ssh k3s "flux check"
ssh k3s "KUBECONFIG=~/.kube/config kubectl get pods -n flux-system"
```

---

## Step 3 — Switch to GitHub App auth (no SSH keys)

After bootstrap, Flux uses an SSH deploy key by default. Replace it immediately with the GitHub App for proper token rotation and no static keys.

**Create the GitHub App secret on the cluster:**

```bash
ssh k3s "KUBECONFIG=~/.kube/config kubectl create secret generic github-app-auth \
  --namespace=flux-system \
  --from-literal=githubAppID=<APP_ID> \
  --from-literal=githubAppInstallationID=<INSTALLATION_ID> \
  --from-file=githubAppPrivateKey=\$HOME/.config/flux-github-app.pem"
```

**Delete the SSH deploy key secret:**

```bash
ssh k3s "KUBECONFIG=~/.kube/config kubectl delete secret flux-system -n flux-system"
```

**Patch the GitRepository to use the GitHub App secret** (and HTTPS, not SSH):

```bash
ssh k3s "KUBECONFIG=~/.kube/config kubectl patch gitrepository flux-system -n flux-system \
  --type=merge \
  -p '{\"spec\":{\"provider\":\"github\",\"url\":\"https://github.com/Spiev/k3s\",\"secretRef\":{\"name\":\"github-app-auth\"}}}'"
```

**Update `clusters/raspi/flux-system/gotk-sync.yaml`** to match (so the next bootstrap doesn't revert this):

```yaml
spec:
  interval: 1m0s
  provider: github
  ref:
    branch: main
  secretRef:
    name: github-app-auth
  url: https://github.com/Spiev/k3s
```

Commit and push, then re-enable branch protection.

**Delete the SSH deploy key** from GitHub → Repository Settings → Deploy keys.

**Delete the `.pem` from the node filesystem** — Flux reads the private key from the Kubernetes Secret, not from disk. The file is no longer needed:

```bash
ssh k3s "rm ~/.config/flux-github-app.pem"
```

> The private key is backed up in Bitwarden. For a cluster rebuild: temporarily copy it back, recreate the Secret, then delete it again.

Verify:

```bash
ssh k3s "KUBECONFIG=~/.kube/config flux get sources git -A"
# READY=True, MESSAGE: stored artifact for revision 'main@sha1:...'
```

Flux now auto-refreshes GitHub App tokens — no expiry, no static keys.

---

## Step 4 — Set up age keys for SOPS

Two keys are needed:
- **YubiKey age identity** — for local encryption/decryption on the laptop (hardware-bound, private key never leaves YubiKey)
- **Software age key** — for the cluster (Flux decrypts without a physical YubiKey)

### Prerequisites

```bash
# Arch Linux
sudo pacman -S age-plugin-yubikey yubikey-manager ccid pcsc-tools
sudo systemctl start pcscd
```

> **Note:** The YubiKey PIV PIN is **separate** from the FIDO2/WebAuthn PIN used for passkeys and Windows Hello. Default PIV PIN: `123456`, default PUK: `12345678`. Change both before use:
> ```bash
> ykman piv access change-pin
> ykman piv access change-puk
> ```
> Store both in Vaultwarden.

### Generate YubiKey age identity

```bash
age-plugin-yubikey --generate --slot 1 --pin-policy once --touch-policy cached
```

> On first use, the tool migrates the YubiKey to a PIN-protected management key automatically. A physical touch is required during key generation.

The identity file line (`AGE-PLUGIN-YUBIKEY-...`) is needed later for local decryption — store it in Vaultwarden alongside the PIN.

### Generate software age key (for cluster)

```bash
# Arch Linux
sudo pacman -S age

mkdir -p ~/.config/sops/age
age-keygen -o ~/.config/sops/age/keys.txt
# Public key is shown in output: age1abc...
# Private key → back up to Vaultwarden immediately
# Do NOT delete the file yet — it is needed to bootstrap the cluster secret below
```

### Update .sops.yaml

Add both public keys as recipients:

```yaml
creation_rules:
  - path_regex: .*\.sops\.yaml$
    encrypted_regex: ^(data|stringData)$
    age: >-
      age1yubikey1...,
      age1abc...
```

Commit:

```bash
git add .sops.yaml
git commit -m "feat(sops): add age public keys (YubiKey + cluster)"
git push
```

### Bootstrap cluster key into flux-system

Run from the laptop — pipes the local key file directly into the cluster via SSH:

```bash
cat ~/.config/sops/age/keys.txt | \
  ssh k3s "KUBECONFIG=~/.kube/config kubectl create secret generic sops-age \
    --namespace=flux-system \
    --from-file=age.agekey=/dev/stdin"
```

Verify:
```bash
ssh k3s "KUBECONFIG=~/.kube/config kubectl get secret sops-age -n flux-system \
  -o jsonpath='{.data.age\.agekey}' | base64 -d | head -2"
# Should show: # public key: age1abc...
```

After bootstrapping the cluster secret, **delete the private key from disk** — the YubiKey is sufficient for all local SOPS operations:

```bash
rm ~/.config/sops/age/keys.txt
# Private key is safely stored in Vaultwarden
```

### Apply kustomize-controller SOPS patch

The patch is managed via `clusters/raspi/flux-system/kustomization.yaml` — Flux applies it automatically and keeps it stable across upgrades:

```yaml
patches:
  - target:
      kind: Deployment
      name: kustomize-controller
      namespace: flux-system
    patch: |
      - op: add
        path: /spec/template/spec/containers/0/args/-
        value: --sops-age-secret=sops-age
```

This is already committed to the repo — no manual `kubectl apply` needed.

---

## Step 5 — Point Flux at the apps directory

Create `clusters/raspi/apps.yaml`:

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: apps
  namespace: flux-system
spec:
  interval: 10m
  sourceRef:
    kind: GitRepository
    name: flux-system
  path: ./apps
  prune: true
  wait: true
  decryption:
    provider: sops
    secretRef:
      name: sops-age
```

> `decryption` is required for Flux to apply `*.sops.yaml` files — without it, reconciliation fails with "configuring decryption is required".

```bash
git add clusters/raspi/apps.yaml
git commit -m "feat(flux): add apps Kustomization"
git push
```

Flux picks this up within 1 minute and begins managing everything under `apps/`.

---

## Repository structure after bootstrap

```
clusters/raspi/
├── flux-system/
│   ├── gotk-components.yaml     ← auto-generated by flux bootstrap
│   ├── gotk-sync.yaml           ← GitRepository + Kustomization (edited: GitHub App auth)
│   └── kustomization.yaml       ← patches kustomize-controller with --sops-age-secret
├── apps.yaml                    ← points Flux at apps/, enables SOPS decryption + cluster-vars substitution
├── cluster-vars.yaml            ← decrypts infrastructure/cluster-vars (SOPS) → Secret cluster-vars
├── infrastructure.yaml          ← infrastructure/traefik (config, middlewares, TLSStore)
├── cert-manager-controller.yaml ← infrastructure/cert-manager-controller (cert-manager HelmRelease)
├── cert-manager.yaml            ← infrastructure/cert-manager (ClusterIssuer + SAN Certificate, cluster-vars substitution)
└── monitoring.yaml              ← infrastructure/monitoring (kube-prometheus-stack)
```

---

## cluster-vars: variable substitution for app manifests

Some values are the same across multiple services but must not be hardcoded in manifests (e.g. internal IPs, hostnames). These live in `infrastructure/cluster-vars/cluster-vars.sops.yaml` — a SOPS-encrypted Secret — and are injected into manifests at reconcile time via Flux's `postBuild` substitution.

Kustomizations with `substituteFrom: cluster-vars`: `apps`, `infrastructure` and `cert-manager`. Notable variables: `MQTT_HOST` (apps), `PUBLIC_DOMAIN` (public hostnames as `<prefix>.${PUBLIC_DOMAIN}`, keeps the domain out of the public repo) and `ACME_EMAIL` (Let's Encrypt account) for cert-manager.

> **Editing on a workstation:** sops needs an age identity. For the YubiKey recipient install `age-plugin-yubikey` and run `age-plugin-yubikey --identity >> ~/.config/sops/age/keys.txt` once (the stub only references the YubiKey, no secret). Otherwise sops fails with "failed to load age identities".

### How it works

```
infrastructure/cluster-vars/cluster-vars.sops.yaml
  → Flux decrypts (SOPS) → cluster-vars Secret in flux-system namespace
        │
        │  postBuild.substituteFrom in apps.yaml
        ▼
  apps/**/*.yaml: ${VAR} placeholders replaced before kubectl apply
```

The current `apps.yaml` already has this configured:

```yaml
postBuild:
  substituteFrom:
    - kind: Secret
      name: cluster-vars
```

### Adding a new variable

1. Open the encrypted file with SOPS (YubiKey must be plugged in):

```bash
sudo systemctl start pcscd
sops infrastructure/cluster-vars/cluster-vars.sops.yaml
```

2. Add the new key under `stringData`:

```yaml
stringData:
  K3S_IP: "..."          # already there
  MQTT_HOST: "..."       # example — add new vars here
```

3. Save and close — SOPS re-encrypts automatically.

4. Commit and push:

```bash
git add infrastructure/cluster-vars/cluster-vars.sops.yaml
git commit -m "feat(cluster-vars): add <VAR_NAME>"
git push
```

5. Reference in any manifest under `apps/`:

```yaml
- name: MQTT_HOST
  value: "${MQTT_HOST}"
```

Flux substitutes the value before applying. The placeholder is never sent to the cluster.

> **Pitfall:** If `postBuild.substituteFrom` is missing from `apps.yaml`, Flux applies the literal string `${MQTT_HOST}` to the cluster — the substitution silently does nothing. Always verify with `kubectl get deployment <name> -o jsonpath='{...}'` that the value was resolved.

> **Pitfall (the opposite problem):** substitution is active for *every* manifest under `apps/`, and it matches `${VAR}` anywhere in the text — including inside embedded shell scripts (init container `command:` blocks) that were never meant for Flux at all, e.g. a container's own env var expanded at *runtime* like `${SEAFILE_HOSTNAME}`. If that name isn't a key in `cluster-vars`, Flux doesn't leave it alone — it silently substitutes an **empty string**, and the broken manifest still applies cleanly (no error, no warning). This bit the Collabora integration: `${SEAFILE_HOSTNAME}` in a `patch-seahub-settings` init container script got emptied out before the shell ever ran, producing a malformed URL. Fix: escape it as `$${SEAFILE_HOSTNAME}` — Flux renders that as the literal `${SEAFILE_HOSTNAME}`, which the *shell* then expands correctly at container runtime. Rule of thumb: any `${VAR}` written for shell/runtime expansion (not Flux) needs the `$$` escape, every time, in any manifest under `apps/`.

> **Pitfall: every `*.yaml` under `apps/` must be a Kubernetes manifest.** `apps/` has no `kustomization.yaml`, so Flux auto-generates one from *all* YAML files it finds recursively. A non-Kubernetes YAML (e.g. Home Assistant dashboards) makes the whole `apps` Kustomization fail with `failed to decode Kubernetes YAML … missing Resource metadata` — no service gets updated until it's fixed. Non-manifest YAML either lives outside `apps/`, uses a non-YAML suffix (like `*.yaml.example`), or is excluded via the repo-root [`.sourceignore`](../../.sourceignore) (gitignore syntax, evaluated by source-controller). Check before pushing: `flux build kustomization apps --path ./apps --kustomization-file clusters/raspi/apps.yaml --dry-run` on a clean checkout (`flux build` does not read `.sourceignore` — pass the same paths via `--ignore-paths`).

---

## Traefik: move from k3s built-in to Flux HelmRelease (optional)

k3s ships Traefik as a built-in component — version tied to k3s, not trackable by Renovate. Moving it to a Flux `HelmRelease` enables independent version management.

> **Note:** This requires a short maintenance window — Traefik is briefly unavailable during the switchover.

**Step 1 — Disable built-in Traefik** on the Pi (`/etc/rancher/k3s/config.yaml`):

```yaml
disable:
  - traefik
```

```bash
sudo systemctl restart k3s
# Traefik pod is removed from the cluster
```

**Step 2 — Add Traefik as HelmRelease** (`infrastructure/traefik/helmrelease.yaml`):

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: traefik
  namespace: kube-system
spec:
  interval: 24h
  url: https://traefik.github.io/charts
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: traefik
  namespace: kube-system
spec:
  interval: 1h
  chart:
    spec:
      chart: traefik
      version: "34.x.x"   # pin to current version, Renovate tracks this
      sourceRef:
        kind: HelmRepository
        name: traefik
```

**Step 3 — Add to Flux** via a `Kustomization` in `clusters/raspi/infrastructure.yaml`:

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: infrastructure
  namespace: flux-system
spec:
  interval: 10m
  sourceRef:
    kind: GitRepository
    name: flux-system
  path: ./infrastructure
  prune: true
```

Push → Flux deploys Traefik automatically within 1 minute.

> **Important:** Disable Traefik in k3s *before* deploying via Flux — otherwise CRD ownership conflicts occur.

---

## Flux CLI (local)

The Flux CLI is installed on the Pi during bootstrap, but for day-to-day use install it locally — `kubectl` is already configured against the Pi cluster, so Flux works directly:

```bash
sudo pacman -S fluxcd
```

---

## Verify Flux is managing everything

```bash
# Show all Flux Kustomizations and their sync status
flux get kustomizations

# Show all HelmReleases
flux get helmreleases -A

# Force a manual reconciliation
flux reconcile kustomization apps --with-source

# Watch Flux logs
flux logs --follow
```

---

## Next: [Deploy FreshRSS](../services/freshrss.md)
