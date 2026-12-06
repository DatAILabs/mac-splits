#!/bin/bash
# Makes the disk image people download: the app beside a link to /Applications, signed with the Developer ID
# certificate, notarised by Apple and stapled, then checked with Gatekeeper. The app must already be notarised and
# stapled; the image only carries it. Installed copies update from the zip, never from the image.
#
# Usage: scripts/make-dmg.sh <Splits.app> <out.dmg> <notarytool credentials...>
#   for example: scripts/make-dmg.sh build/Splits.app build/release/Splits-0.5.0.dmg --keychain-profile splits-notary
# Needs SIGN_IDENTITY, the "Developer ID Application: ..." identity to sign with (release.sh sets it).
set -euo pipefail

if [[ $# -lt 3 ]]; then
    echo "usage: scripts/make-dmg.sh <Splits.app> <out.dmg> <notarytool credentials...>" >&2
    exit 2
fi
APP="$1"
DMG="$2"
shift 2
NOTARY_AUTH=("$@")
: "${SIGN_IDENTITY:?SIGN_IDENTITY must name the Developer ID Application identity}"
VOLUME_NAME="Splits"

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
CONTENT="$STAGING/content"
mkdir "$CONTENT"
ditto "$APP" "$CONTENT/$(basename "$APP")"
ln -s /Applications "$CONTENT/Applications"

rm -f "$DMG"
# macOS 27 refuses "hdiutil create -srcfolder" ("Resource busy", even for a one-file folder) and names diskutil
# image as its replacement; a system without diskutil image still has hdiutil.
if diskutil image create from --help >/dev/null 2>&1; then
    diskutil image create from --format UDZO --volumeName "$VOLUME_NAME" "$CONTENT" "$DMG" >/dev/null
else
    hdiutil create -volname "$VOLUME_NAME" -srcfolder "$CONTENT" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
fi
codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"

xcrun notarytool submit "$DMG" "${NOTARY_AUTH[@]}" --wait --timeout 1h --output-format json \
    > "$STAGING/result.json" || true
STATUS="$(plutil -extract status raw -o - "$STAGING/result.json" 2>/dev/null || echo "no answer")"
if [[ "$STATUS" != "Accepted" ]]; then
    echo "Notarisation of the disk image did not pass (status: $STATUS)." >&2
    SUBMISSION="$(plutil -extract id raw -o - "$STAGING/result.json" 2>/dev/null || true)"
    if [[ -n "$SUBMISSION" ]]; then
        xcrun notarytool log "$SUBMISSION" "${NOTARY_AUTH[@]}" >&2 || true
    fi
    exit 1
fi
# As for the app, the ticket can take a little while to reach Apple's servers after "Accepted".
for attempt in 1 2 3 4 5; do
    xcrun stapler staple "$DMG" && break
    if [[ "$attempt" == 5 ]]; then
        echo "Could not staple the ticket to the disk image; the submission was accepted, so rerun once Apple's servers have it." >&2
        exit 1
    fi
    sleep 20
done
# Captured first, as in release.sh: piping spctl into grep -q under pipefail fails at random.
GATEKEEPER="$(spctl --assess --type open --context context:primary-signature -vv "$DMG" 2>&1 || true)"
if ! grep -q "source=Notarized Developer ID" <<<"$GATEKEEPER"; then
    echo "Gatekeeper does not accept the disk image as notarised:" >&2
    echo "$GATEKEEPER" >&2
    exit 1
fi
echo "Made $DMG, notarised and stapled."
