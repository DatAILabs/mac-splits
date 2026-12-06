#!/bin/bash
# Brings Splits up to date: pulls the latest source, rebuilds, and reinstalls the app into /Applications.
# Does nothing when already current (use --force to rebuild anyway). Refuses to run over
# uncommitted changes, so local work is never overwritten.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" != "" && "${1:-}" != "--force" ]]; then
    echo "usage: scripts/update.sh [--force]" >&2
    exit 2
fi
force=false
[[ "${1:-}" == "--force" ]] && force=true

if [[ -n "$(git status --porcelain)" ]]; then
    echo "Uncommitted changes here; commit or stash them first." >&2
    exit 1
fi

git fetch --quiet
if [[ -n "$(git rev-list '@{upstream}..HEAD')" ]]; then
    echo "This branch has commits that are not on origin; push them or rebase first." >&2
    exit 1
fi

before=$(git rev-parse HEAD)
git pull --ff-only --quiet
after=$(git rev-parse HEAD)

if [[ "$before" == "$after" && "$force" == false ]]; then
    echo "Already up to date ($(git rev-parse --short HEAD))."
    exit 0
fi

if [[ "$before" != "$after" ]]; then
    echo "Updated $(git rev-parse --short "$before") to $(git rev-parse --short "$after"):"
    git log --oneline "$before..$after"
fi

scripts/build-app.sh

scripts/install.sh
echo "Splits is running $(git rev-parse --short HEAD)."
