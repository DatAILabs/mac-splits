#!/bin/bash
# Builds Splits.app into build/. Signs with $SIGN_IDENTITY, else a "Developer ID Application"
# certificate in the keychain (what releases need, since only it can be notarised), else the
# "Splits Dev" certificate from scripts/make-signing-cert.sh, else ad hoc. An ad hoc signature
# changes on every build, so macOS asks for Accessibility again each time.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Splits"

# Where the app looks for updates, and the public half of the key that signs them. The private half is the
# release workflow's SPARKLE_PRIVATE_KEY secret (.github/workflows/release.yml), and a release cut on a Mac needs
# it in the login keychain; only a release signed with it is accepted.
FEED_URL="https://github.com/datailabs/mac-splits/releases/latest/download/appcast.xml"
UPDATE_PUBLIC_KEY="gAJivzw9jgfycNidgSc9bdimiyluHkEKhvMO1pyLZ3s="
VERSION="$(tr -d '[:space:]' < VERSION)"
# The commits made before the history was restarted for publishing, so every build number stays above those of the
# releases made from it (0.4.1 was 388).
EARLIER_COMMITS=432
BUILD_NUMBER="$(( $(git rev-list --count HEAD) + EARLIER_COMMITS ))"
# Named in the recording's header, so a recording says which code it came from.
COMMIT="$(git rev-parse --short HEAD)$([ -n "$(git status --porcelain)" ] && echo -dirty || true)"

APP="build/Splits.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Splits"
cp -R "$(dirname "$BIN")/Sparkle.framework" "$APP/Contents/Frameworks/"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Splits"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>us.taur.splits</string>
    <key>CFBundleName</key><string>Splits</string>
    <key>CFBundleExecutable</key><string>Splits</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>SplitsCommit</key><string>$COMMIT</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>LSMultipleInstancesProhibited</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>SUFeedURL</key><string>$FEED_URL</string>
    <key>SUPublicEDKey</key><string>$UPDATE_PUBLIC_KEY</string>
    <key>SUEnableAutomaticChecks</key><true/>
</dict>
</plist>
PLIST

if [ -z "${SIGN_IDENTITY:-}" ]; then
    DEVELOPER_ID="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
    if [ -n "$DEVELOPER_ID" ]; then
        SIGN_IDENTITY="$DEVELOPER_ID"
    elif security find-identity -p codesigning | grep -q "Splits Dev"; then
        SIGN_IDENTITY="Splits Dev"
    else
        SIGN_IDENTITY="-"
        echo "WARNING: signing ad hoc. macOS will treat every build as a new app and the Accessibility" >&2
        echo "         grant will stop matching (Splits shows as on but cannot read windows)." >&2
        echo "         Run scripts/make-signing-cert.sh once, and unlock the login keychain, then rebuild." >&2
    fi
fi
# Notarisation needs a Developer ID signature to carry the hardened runtime on every executable, so every
# Developer ID build has it and a local build runs the way a release will. Other signatures do not: the
# hardened runtime loads the bundled Sparkle framework only when it and the app share an Apple-issued Team
# ID, which a self-made certificate or an ad hoc signature lacks, so such a build would not start.
# scripts/release.sh also sets SIGN_TIMESTAMP=1 for the secure timestamp notarisation needs, which takes a
# call to Apple per signature, so ordinary builds skip it and still work offline.
SIGN_FLAGS=(--force --sign "$SIGN_IDENTITY")
case "$SIGN_IDENTITY" in
    "Developer ID Application: "*) SIGN_FLAGS+=(--options runtime) ;;
esac
if [ "${SIGN_TIMESTAMP:-}" = 1 ]; then
    SIGN_FLAGS+=(--timestamp)
fi
# Sign from the inside out: Sparkle's helpers, then its framework, then the app. Downloader.xpc keeps the
# entitlements Sparkle ships it with (Sparkle's own instructions for 2.6 and later).
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign "${SIGN_FLAGS[@]}" "$SPARKLE/XPCServices/Installer.xpc"
codesign "${SIGN_FLAGS[@]}" --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc"
for part in "$SPARKLE/Autoupdate" "$SPARKLE/Updater.app" "$APP/Contents/Frameworks/Sparkle.framework" "$APP"; do
    codesign "${SIGN_FLAGS[@]}" "$part"
done
echo "Built $APP, signed by $SIGN_IDENTITY"
