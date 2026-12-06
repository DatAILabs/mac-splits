#!/bin/bash
# Cuts a release of Splits: builds the app with a Developer ID signature, has Apple notarise it, staples
# the ticket, zips it, signs the zip with the update key, and writes the appcast that installed copies read.
# Prints what it made; with --publish it also tags the version and uploads the zip and appcast to a GitHub
# release, which is what installed copies update from. Without --publish nothing goes to GitHub, but the
# app is still sent to Apple's notary service.
#
# Needs: a "Developer ID Application" certificate in the login keychain (Apple Developer Program), the
# notary credentials saved once as the keychain profile below (xcrun notarytool store-credentials
# splits-notary --apple-id <id> --team-id <team>), the update key in the login keychain (Sparkle's
# generate_keys), and for --publish the GitHub CLI signed in. Bump VERSION first.
set -euo pipefail
cd "$(dirname "$0")/.."

SPARKLE_VERSION="2.10.1"   # keep equal to the version pinned in Package.swift
TOOLS="build/sparkle-tools"
OUT="build/release"
REPO="datailabs/mac-splits"
NOTARY_PROFILE="splits-notary"

publish=false
case "${1:-}" in
    "") ;;
    --publish) publish=true ;;
    *) echo "usage: scripts/release.sh [--publish]" >&2; exit 2 ;;
esac

if [[ -n "$(git status --porcelain)" ]]; then
    echo "Uncommitted changes here; commit them first so the release matches the source." >&2
    exit 1
fi
if [[ "$publish" == true ]]; then
    git fetch --quiet
    if [[ -n "$(git rev-list '@{upstream}..HEAD')" ]]; then
        echo "This branch has commits that are not on origin; push them before publishing." >&2
        exit 1
    fi
fi

VERSION="$(tr -d '[:space:]' < VERSION)"
TAG="v$VERSION"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    echo "$TAG already exists; bump VERSION first." >&2
    exit 1
fi
SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "No \"Developer ID Application\" certificate in the keychain; a release must be notarised, and only that" >&2
    echo "certificate can be. Create one under Certificates at developer.apple.com, or in Xcode's Accounts settings." >&2
    echo "If Keychain Access shows one as not trusted, install Apple's Developer ID intermediate certificate." >&2
    exit 1
fi
export SIGN_IDENTITY
export SIGN_TIMESTAMP=1
if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null; then
    echo "The notary service refused the saved credentials or could not be reached (above). To save them once:" >&2
    echo "  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <apple id> --team-id <team id>" >&2
    exit 1
fi

if [[ ! -x "$TOOLS/bin/sign_update" ]]; then
    mkdir -p "$TOOLS"
    gh release download "$SPARKLE_VERSION" -R sparkle-project/Sparkle -p "Sparkle-$SPARKLE_VERSION.tar.xz" -D "$TOOLS" --clobber
    tar -xf "$TOOLS/Sparkle-$SPARKLE_VERSION.tar.xz" -C "$TOOLS"
fi

scripts/build-app.sh
rm -rf "$OUT"
mkdir -p "$OUT/notary"

# Apple checks the app and issues a ticket; stapling the ticket into the app lets Gatekeeper accept it on a
# Mac that is offline. The zip sent to Apple is not the one released: that is made after stapling.
ditto -c -k --keepParent build/Splits.app "$OUT/notary/Splits.zip"
xcrun notarytool submit "$OUT/notary/Splits.zip" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 1h \
    --output-format json > "$OUT/notary/result.json" || true
STATUS="$(plutil -extract status raw -o - "$OUT/notary/result.json" 2>/dev/null || echo "no answer")"
if [[ "$STATUS" != "Accepted" ]]; then
    echo "Notarisation did not pass (status: $STATUS)." >&2
    SUBMISSION="$(plutil -extract id raw -o - "$OUT/notary/result.json" 2>/dev/null || true)"
    if [[ -n "$SUBMISSION" ]]; then
        xcrun notarytool log "$SUBMISSION" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    fi
    exit 1
fi
# The ticket can take a little while to reach Apple's servers after "Accepted", so stapling is retried.
for attempt in 1 2 3 4 5; do
    xcrun stapler staple build/Splits.app && break
    if [[ "$attempt" == 5 ]]; then
        echo "Could not staple the ticket; the submission was accepted, so rerun once Apple's servers have it." >&2
        exit 1
    fi
    sleep 20
done
# Captured first: piping spctl into grep -q under pipefail fails at random (spctl is cut off mid-write).
GATEKEEPER="$(spctl --assess --type execute -vv build/Splits.app 2>&1 || true)"
if ! grep -q "source=Notarized Developer ID" <<<"$GATEKEEPER"; then
    echo "Gatekeeper does not accept the stapled app as notarised:" >&2
    echo "$GATEKEEPER" >&2
    exit 1
fi

ZIP="$OUT/Splits-$VERSION.zip"
ditto -c -k --keepParent build/Splits.app "$ZIP"
rm -rf "$OUT/notary"

# The feed lists this version only: installed copies need just the newest. Its date is written in UTC, so the feed
# does not carry the releasing Mac's time zone.
TZ=UTC "$TOOLS/bin/generate_appcast" --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" "$OUT"
echo "Made $ZIP and $OUT/appcast.xml for $TAG."

if [[ "$publish" == true ]]; then
    git tag "$TAG"
    git push --quiet origin "$TAG"
    gh release create "$TAG" "$ZIP" "$OUT/appcast.xml" -R "$REPO" --title "Splits $VERSION" --generate-notes
    echo "Published $TAG."
else
    echo "Dry run: nothing tagged or uploaded to GitHub. Run with --publish to release."
fi
