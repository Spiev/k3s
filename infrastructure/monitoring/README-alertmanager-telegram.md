# Alertmanager → Telegram

SOPS Secret `alertmanager-telegram.sops.yaml` (`bot_token`, `chat_id`).
HelmRelease `kube-prometheus-stack` mounts the token file and injects
`chat_id` via `valuesFrom` (see `docs/operations/monitoring.md` §4).

```bash
cp alertmanager-telegram.yaml.example alertmanager-telegram.sops.yaml
# fill values, then:
sops --encrypt --in-place alertmanager-telegram.sops.yaml
```

Do not commit plaintext `alertmanager-telegram.yaml`.
