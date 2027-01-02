# Server-Node 4 TB data disk (Kingston, `/mnt/k3s-bulk`)
#
# Flux Kustomization `storage` deploys a **second** local-path-provisioner
# (`rancher.io/local-path-bulk`) and StorageClass `local-path-bulk`.
# Default `local-path` stays the k3s addon on the OS NVMe.
#
# PVCs: `storageClassName: local-path-bulk`. Pods must run on node `k3s`
# (`allowedTopologies` + WaitForFirstConsumer). The Agent-Node has no
# access to this disk. Do not bind-mount the data disk over
# `/var/lib/rancher/k3s/storage`.
#
# Existing PVCs cannot change class in place. Backup: Restic on the Server-Node
# must include `/mnt/k3s-bulk` once a bulk PVC exists (not wired in
# `scripts/backup.sh` until then).
