# Alertmanager → Telegram (prepared, not live)
#
# Copy to alertmanager-telegram.yaml, fill bot_token + chat_id, then:
#   sops --encrypt --in-place alertmanager-telegram.yaml
#   mv alertmanager-telegram.yaml alertmanager-telegram.sops.yaml
# gitignore the plaintext; commit only the .sops.yaml.
#
# Then merge the `alertmanager.config` + `alertmanagerSpec.secrets` block from
# docs/operations/monitoring.md §4 into kube-prometheus-stack.yaml.
# chat_id stays out of Helm YAML: Flux substituteFrom cluster-vars
# (TELEGRAM_ALERT_CHAT_ID) once that key exists in cluster-vars.sops.yaml.
