#!/usr/bin/env bash
# Point this clone at the versioned hooks in scripts/githooks/.
# Run once per clone (workstation, k3s, k3s-a1). CI does not need this.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"
cd "$root"
git config core.hooksPath scripts/githooks
echo "core.hooksPath=$(git config --get core.hooksPath)"
echo "pre-commit → scripts/check-public-hygiene.sh --staged"
