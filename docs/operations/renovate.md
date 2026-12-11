# Renovate (automated dependency updates)

Renovate monitors all pinned versions in the repo (container images, GitHub Actions) and automatically creates PRs when updates are available. Minor and patch updates are auto-merged; major updates require manual confirmation.

---

## Setup: GitHub App

Renovate runs as a self-hosted GitHub App (via `renovatebot/github-action`). No Mend account required.

**Create a GitHub App** under Settings → Developer Settings → GitHub Apps → New GitHub App:

| Field | Value |
|---|---|
| Name | `Renovate - <repo-name>` |
| Homepage URL | URL of the repo |
| Webhooks | disable |
| **Repository permissions** | Contents: Read & Write, Issues: Read & Write, Pull requests: Read & Write, Workflows: Read & Write |
| **Repository permissions** | Dependabot alerts: Read-only (`vulnerability_alerts` internally) |
| **Where can this be installed** | Only on this account |

After creation: install the app on the repo (Settings → Applications → Configure).

**Secrets in the repo** (Settings → Secrets → Actions):
- `RENOVATE_APP_ID` — App ID (on the app page under "About")
- `RENOVATE_APP_PRIVATE_KEY` — generate a private key and save it in full (including header/footer) as a secret

> **Important:** New permissions on an existing app only take effect after the installation is re-approved: Settings → Applications → your app → "Review and accept new permissions".

---

## Workflow

`.github/workflows/renovate.yml`:

```yaml
name: Renovate

on:
  schedule:
    # Runs daily at 03:00 Europe/Berlin (= 02:00 UTC)
    - cron: "0 2 * * *"
  workflow_dispatch: # allow manual trigger

permissions:
  contents: read

jobs:
  renovate:
    runs-on: ubuntu-latest
    steps:
      - name: Generate GitHub App token
        id: app-token
        uses: actions/create-github-app-token@... # pin version
        with:
          app-id: ${{ secrets.RENOVATE_APP_ID }}
          private-key: ${{ secrets.RENOVATE_APP_PRIVATE_KEY }}

      - name: Run Renovate
        uses: renovatebot/github-action@... # pin version
        with:
          token: ${{ steps.app-token.outputs.token }}
        env:
          RENOVATE_AUTODISCOVER: "true"
```

> **No `actions/checkout`** — Renovate handles all git operations itself via the API token.
>
> **No `schedule` in `renovate.json`** — the internal Renovate schedule would also block `workflow_dispatch` runs. The cron time in the workflow file is sufficient.

---

## Configuration

`.github/renovate.json`:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["config:recommended"],
  "enabledManagers": ["github-actions", "kubernetes", "custom.regex"],
  "prHourlyLimit": 0,
  "prConcurrentLimit": 0,
  "customManagers": [
    {
      "description": "Track k3s releases",
      "customType": "regex",
      "fileMatch": ["^infrastructure/k3s-version\\.env$"],
      "matchStrings": ["K3S_VERSION=(?<currentValue>[^\\n]+)"],
      "datasourceTemplate": "github-releases",
      "depNameTemplate": "k3s-io/k3s",
      "versioningTemplate": "loose"
    }
  ],
  "kubernetes": {
    "fileMatch": ["apps/.+\\.yaml$", "infrastructure/.+\\.yaml$"]
  },
  "dependencyDashboard": false,
  "pinDigests": true,
  "packageRules": [
    {
      "description": "LinuxServer.io images use 1.x.y-lsNNN versioning — regex extracts build number for correct comparison",
      "matchPackagePrefixes": ["lscr.io/linuxserver/"],
      "versioning": "regex:^(?<major>\\d+)\\.(?<minor>\\d+)\\.(?<patch>\\d+)-ls(?<build>\\d+)$"
    },
    {
      "description": "Auto-merge minor, patch and digest updates",
      "matchUpdateTypes": ["minor", "patch", "digest"],
      "automerge": true,
      "automergeType": "pr"
    },
    {
      "description": "Major updates require manual review",
      "matchUpdateTypes": ["major"],
      "automerge": false
    }
  ]
}
```

### Key configuration decisions

**`enabledManagers` with explicit `fileMatch`**

The `kubernetes` manager has `fileMatch: []` by default — without explicit configuration it does not scan a single file. `enabledManagers` only activates the manager; where it looks must always be specified explicitly.

**LinuxServer.io: regex instead of loose versioning**

LinuxServer.io images (`lscr.io/linuxserver/*`) use the format `1.28.1-ls299`. With `loose` versioning, Renovate treats the `-ls299` suffix as a semver pre-release and suggests switching to the "stable" bare tag `1.28.1` — which is wrong. The `regex` pattern extracts `major`, `minor`, `patch`, and `build` (the `ls` number) separately, so `ls299 > ls298` is compared correctly.

**No PR rate limiting (`prHourlyLimit: 0`, `prConcurrentLimit: 0`)**

Renovate defaults to `prHourlyLimit: 2` and `prConcurrentLimit: 10`. With several services released at once, this silently *throttles* updates: in one run Renovate may open only the first two PRs and defer the rest to a later run. This happened when `teslamate/teslamate` and `teslamate/grafana` both moved to `4.0.1` — Renovate spent the two hourly slots on `grafana` and `freshrss`, so the `teslamate` PR was held back and looked like it had been skipped. Setting both limits to `0` (unlimited) avoids the backlog; since minor/patch/digest updates auto-merge anyway, no PR pile-up results.

---

## Digest Pinning

With `"pinDigests": true`, Renovate appends the SHA256 digest to every image tag:

```yaml
# before
image: lscr.io/linuxserver/freshrss:1.28.1-ls299

# after (Renovate PR)
image: lscr.io/linuxserver/freshrss:1.28.1-ls299@sha256:3f2a1b...
```

Kubernetes then uses exclusively the digest to pull — the tag is kept only for readability. This protects against tag mutability: a registry operator could theoretically push a different image to the same tag, while the digest remains immutable.

Renovate tracks two update types:

| Update type | When | Example |
|---|---|---|
| `patch` / `minor` | New tag available | `ls299` → `ls300` |
| `digest` | New SHA256 for the same tag | Base image patch without a new tag |

**Important:** Digest updates have their own `updateType: "digest"` — this must be explicitly listed in the automerge rule, otherwise digest PRs are not auto-merged:

```json
"matchUpdateTypes": ["minor", "patch", "digest"]
```

---

## Tracking the k3s version

k3s is installed via the `get.k3s.io` script, not as a container image — so the
Kubernetes manager cannot see it. A `custom.regex` manager tracks the pinned
version in `infrastructure/k3s-version.env` instead:

```json
{
  "customType": "regex",
  "fileMatch": ["^infrastructure/k3s-version\\.env$"],
  "matchStrings": ["K3S_VERSION=(?<currentValue>[^\\n]+)"],
  "datasourceTemplate": "github-releases",
  "depNameTemplate": "k3s-io/k3s",
  "versioningTemplate": "loose"
}
```

Renovate compares `K3S_VERSION` against GitHub releases of `k3s-io/k3s` and
opens a PR when a newer release appears (major updates stay manual, see above).

Merging the Renovate PR only changes the pinned version in git — the nodes are
**not** updated automatically. The update has to be run by hand on every node,
Server-Node first, then Agent-Node.

→ Update procedure (single source): [k3s — Updating k3s](../platform/k3s.md#9-updating-k3s)

---

## Tracking Helm charts (Flux HelmRelease)

Since `infrastructure/monitoring/kube-prometheus-stack.yaml` introduced the
first Flux-managed Helm chart (see [Decision: Cluster Monitoring](../decisions/cluster-monitoring.md)),
the `flux` manager is enabled (`fileMatch: ["infrastructure/.+\\.yaml$"]`) —
it tracks `HelmRelease.spec.chart.spec.version` against the chart's
`HelmRepository` and opens a PR on a new release, the same way the
`kubernetes` manager tracks plain `image:` fields.

Flux-managed Helm charts:

| Chart | HelmRelease | Note |
|-------|-------------|------|
| `kube-prometheus-stack` | `infrastructure/monitoring/kube-prometheus-stack.yaml` | every update reviewed, see below |
| `cert-manager` | `infrastructure/cert-manager-controller/cert-manager.yaml` | since 2026-12-11; read the cert-manager release notes before approving a minor/major update (CRD changes, removed flags). CRDs ship with the chart (`crds.enabled`) and are kept on uninstall (`crds.keep`) |

**`kube-prometheus-stack` never auto-merges, even patch/digest** — a chart
release can silently bump a sub-component to a broken image without a major
version bump (this happened with `prometheus-operator` v0.95.x never
publishing an arm64 image — see the comments in `kube-prometheus-stack.yaml`
and [Decision: Cluster Monitoring](../decisions/cluster-monitoring.md)).
Every chart update needs a manual look at what actually changed before
merging.

**The `prometheus-operator` arm64-pin itself has its own tracker** — a
`custom.regex` manager watches the `# renovate: prometheus-operator-arm64-pin`
marker comments in `kube-prometheus-stack.yaml` against
`prometheus-operator/prometheus-operator` GitHub releases. It only *notifies*
(no automerge): a new tag existing does not mean arm64 images are fixed —
verify via the chart's quay.io manifest list (see the ADR) before bumping.

**`fileMatch` extends, it does not replace** — the `flux` manager's built-in
pattern for `gotk-components.yaml` stays active, so Renovate also tracks the
Flux installation itself (`fluxcd/flux2`, via the `# Flux Version:` header in
`clusters/raspi/flux-system/gotk-components.yaml`). With `pinDigests: true` it
then tried to pin that dependency to a commit SHA, which the manifest has no
place for — every run logged
`WARN: Error updating branch: update failure (branch=renovate/pin-dependencies)`
(debug log: `Digest is not updated … foundValue: undefined`). A package rule
sets `pinDigests: false` for `fluxcd/flux2`; regular version updates are
unaffected.

---

## Debugging

If Renovate does not create a PR, first enable debug logging (temporarily):

```yaml
env:
  RENOVATE_AUTODISCOVER: "true"
  LOG_LEVEL: "debug"
```

Look for these entries in the log:

| What to search for | Meaning |
|---|---|
| `"managers": {...}` | Shows which managers ran and how many files/deps were found |
| `Package not scheduled` | Internal schedule is blocking the run → remove schedule from `renovate.json` |
| `newVersion` / `newValue` | Shows the proposed update — verify it is correct |
| `kubernetes` missing in managers | `fileMatch` is missing or misconfigured |

Remove `LOG_LEVEL: "debug"` after debugging.

---

## Pitfalls overview

| Problem | Cause | Fix |
|---|---|---|
| "No repositories found" | `RENOVATE_AUTODISCOVER` missing | Set `RENOVATE_AUTODISCOVER: "true"` |
| Kubernetes manifests not scanned | `fileMatch: []` default | Explicit `fileMatch` in `kubernetes` config |
| Wrong update (suffix removed) | `loose` versioning for LinuxServer.io | `regex` versioning with `ls` pattern |
| `workflow_dispatch` creates no PRs | Schedule in `renovate.json` | Remove schedule from `renovate.json` |
| GitHub App permissions not working | New permissions not re-approved | Re-approve the app installation |
