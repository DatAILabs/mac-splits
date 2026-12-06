#!/bin/bash
# Cuts a release of Splits: builds the app with a Developer ID signature, has Apple notarise it, staples
# the ticket, zips it, signs the zip with the update key, and writes the appcast that installed copies read.
# Before anything is published it checks the zip's update signature against the public key built into the
# app. It then makes the disk image people download (scripts/make-dmg.sh), which Apple notarises too. Prints
# what it made; with --publish it also creates a GitHub release, tagged with the version, holding the disk
# image, the zip and the appcast: installed copies update from the zip. Without --publish nothing goes to
# GitHub, but the app and the disk image are still sent to Apple's notary service.
#
# Needs: a "Developer ID Application" certificate in a keychain (Apple Developer Program), the notary
# credentials, the update key, and for --publish the GitHub CLI signed in. Bump VERSION first.
#
# The release workflow (.github/workflows/release.yml) runs this on a GitHub-hosted Mac and gives the notary
# key and the update key as files: NOTARY_KEY_FILE (an App Store Connect API key, .p8) with NOTARY_KEY_ID and
# NOTARY_ISSUER_ID, and SPARKLE_KEY_FILE (the private update key as Sparkle's generate_keys -x writes it).
# Without them it reads the notary credentials from the keychain profile below (xcrun notarytool
# store-credentials splits-notary --key <key.p8> --key-id <id> --issuer <issuer>) and the update key from
# the login keychain, which must hold the key whose public half build-app.sh carries (import it once with
# Sparkle's generate_keys -f <private key file>).
set -euo pipefail
cd "$(dirname "$0")/.."

SPARKLE_VERSION="2.10.1"   # keep equal to the version pinned in Package.swift
# GitHub's SHA-256 of that release's Sparkle-2.10.1.tar.xz. Its tools are handed the private update key, so a
# download that differs is never unpacked. Change it together with SPARKLE_VERSION.
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
TOOLS="build/sparkle-tools"
OUT="build/release"
REPO="datailabs/mac-splits"
NOTARY_PROFILE="splits-notary"

if [[ -n "${NOTARY_KEY_FILE:-}" ]]; then
    NOTARY_AUTH=(--key "$NOTARY_KEY_FILE" --key-id "${NOTARY_KEY_ID:?NOTARY_KEY_ID is needed with NOTARY_KEY_FILE}" \
        --issuer "${NOTARY_ISSUER_ID:?NOTARY_ISSUER_ID is needed with NOTARY_KEY_FILE}")
else
    NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
fi
UPDATE_KEY=()
if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
    UPDATE_KEY=(--ed-key-file "$SPARKLE_KEY_FILE")
fi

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
if ! xcrun notarytool history "${NOTARY_AUTH[@]}" >/dev/null; then
    echo "The notary service refused the credentials or could not be reached (above). To save them once:" >&2
    echo "  xcrun notarytool store-credentials $NOTARY_PROFILE --key <key.p8> --key-id <key id> --issuer <issuer id>" >&2
    exit 1
fi

if [[ ! -x "$TOOLS/bin/sign_update" ]]; then
    mkdir -p "$TOOLS"
    gh release download "$SPARKLE_VERSION" -R sparkle-project/Sparkle -p "Sparkle-$SPARKLE_VERSION.tar.xz" -D "$TOOLS" --clobber
    if ! echo "$SPARKLE_SHA256  $TOOLS/Sparkle-$SPARKLE_VERSION.tar.xz" | shasum -a 256 -c - >/dev/null; then
        echo "Sparkle-$SPARKLE_VERSION.tar.xz does not match its pinned SHA-256; not unpacking it." >&2
        rm -f "$TOOLS/Sparkle-$SPARKLE_VERSION.tar.xz"
        exit 1
    fi
    tar -xf "$TOOLS/Sparkle-$SPARKLE_VERSION.tar.xz" -C "$TOOLS"
fi

scripts/build-app.sh
rm -rf "$OUT"
mkdir -p "$OUT/notary"

# Apple checks the app and issues a ticket; stapling the ticket into the app lets Gatekeeper accept it on a
# Mac that is offline. The zip sent to Apple is not the one released: that is made after stapling.
ditto -c -k --keepParent build/Splits.app "$OUT/notary/Splits.zip"
xcrun notarytool submit "$OUT/notary/Splits.zip" "${NOTARY_AUTH[@]}" --wait --timeout 1h \
    --output-format json > "$OUT/notary/result.json" || true
STATUS="$(plutil -extract status raw -o - "$OUT/notary/result.json" 2>/dev/null || echo "no answer")"
if [[ "$STATUS" != "Accepted" ]]; then
    echo "Notarisation did not pass (status: $STATUS)." >&2
    SUBMISSION="$(plutil -extract id raw -o - "$OUT/notary/result.json" 2>/dev/null || true)"
    if [[ -n "$SUBMISSION" ]]; then
        xcrun notarytool log "$SUBMISSION" "${NOTARY_AUTH[@]}" >&2 || true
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
# (The empty-array form keeps macOS's bash 3.2 from calling UPDATE_KEY unbound when it holds nothing.)
TZ=UTC "$TOOLS/bin/generate_appcast" ${UPDATE_KEY[@]+"${UPDATE_KEY[@]}"} \
    --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" "$OUT"

# Installed copies accept an update only if its signature matches the public key built into them, so the zip's
# signature is checked against the key in the app just built: a release signed with any other key stops here.
SIGNATURE="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$OUT/appcast.xml" | head -1)"
APP_KEY="$(plutil -extract SUPublicEDKey raw -o - build/Splits.app/Contents/Info.plist)"
if [[ -z "$SIGNATURE" ]] || ! swift scripts/verify-update-signature.swift "$APP_KEY" "$SIGNATURE" "$ZIP"; then
    echo "The zip's update signature does not match the public key built into the app ($APP_KEY)." >&2
    echo "The update key used is not the one build-app.sh names; nothing was published." >&2
    exit 1
fi
echo "Made $ZIP and $OUT/appcast.xml for $TAG; the update signature matches the app's key."

# The disk image is made after the appcast: generate_appcast reads every archive in its folder, and installed
# copies are to update from the zip alone.
DMG="$OUT/Splits-$VERSION.dmg"
scripts/make-dmg.sh build/Splits.app "$DMG" "${NOTARY_AUTH[@]}"

if [[ "$publish" == true ]]; then
    # The release creates the tag at this commit, so a failed upload leaves no tag behind to block a rerun.
    gh release create "$TAG" "$DMG" "$ZIP" "$OUT/appcast.xml" -R "$REPO" --target "$(git rev-parse HEAD)" \
        --title "Splits $VERSION" --generate-notes
    echo "Published $TAG."
else
    echo "Dry run: nothing tagged or uploaded to GitHub. Run with --publish to release."
fi
