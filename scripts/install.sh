#!/bin/bash
# Installs the built app into /Applications and starts it, replacing any copy that is running.
# Run scripts/build-app.sh first. Launch Splits from Applications or Spotlight afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID="us.taur.splits"
QUIT_WAIT_SECONDS=10
DEST="/Applications/Splits.app"

if [[ ! -d build/Splits.app ]]; then
    echo "build/Splits.app is missing; run scripts/build-app.sh first." >&2
    exit 1
fi

# A failed build leaves a bundle that looks complete but is not signed, and installing that loses the app's Accessibility
# grant, so the signature is checked before anything is quit or removed.
if ! codesign --verify --deep --strict build/Splits.app; then
    echo "build/Splits.app is not properly signed, so nothing was installed; run scripts/build-app.sh again." >&2
    exit 1
fi

# Quit through the app's own quit so it puts macOS's edge tiling back. If the main thread is stuck the app cannot answer
# that, or a plain kill (it handles those on the main thread too), so the last resort is a forced kill.
if pgrep -xq Splits; then
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 "$QUIT_WAIT_SECONDS"); do
        pgrep -xq Splits || break
        sleep 1
    done
    if pgrep -xq Splits; then
        echo "Splits did not quit within ${QUIT_WAIT_SECONDS}s; stopping it." >&2
        pkill -x Splits || true
        for _ in $(seq 1 "$QUIT_WAIT_SECONDS"); do
            pgrep -xq Splits || break
            sleep 1
        done
        if pgrep -xq Splits; then
            echo "Splits ignored the request to stop; killing it." >&2
            pkill -KILL -x Splits || true
            sleep 1
        fi
    fi
fi

rm -rf "$DEST"
ditto build/Splits.app "$DEST"
open "$DEST"
echo "Installed and started $DEST."
