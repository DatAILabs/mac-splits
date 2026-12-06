#!/bin/bash
# Builds the five demo apps the Splits film arranges into film/apps/. Each is a window showing one designed page.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="apps"; WORK="$(mktemp -d)"
mkdir -p "$OUT"
swiftc -O demo-app/DemoApp.swift -o "$WORK/DemoApp"
swiftc -O demo-app/make-icons.swift -o "$WORK/make-icons"
mkdir -p "$WORK/icons" && "$WORK/make-icons" "$WORK/icons"

# name  page  width  height  window title
APPS=(
  "Atlas atlas.html 980 660 Roadmap"
  "Loop loop.html 900 640 scroll.swift"
  "Ledger ledger.html 900 640 Revenue"
  "Compose compose.html 780 640 Untitled essay"
  "Pulse pulse.html 560 640 Slow Light"
)
for entry in "${APPS[@]}"; do
  read -r name page width height title <<<"$entry"
  APP="$OUT/$name.app"; rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  cp "$WORK/DemoApp" "$APP/Contents/MacOS/$name"
  cp "demo-app/pages/$page" "$APP/Contents/Resources/$page"
  ICONSET="$WORK/$name.iconset"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$WORK/icons/$name.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$WORK/icons/$name.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>us.taur.filmdemo.$(echo "$name" | tr A-Z a-z)</string>
<key>CFBundleName</key><string>$name</string><key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIconFile</key><string>AppIcon</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string><key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/><key>DemoPage</key><string>$page</string><key>DemoTitle</key><string>$title</string>
<key>DemoWidth</key><real>$width</real><key>DemoHeight</key><real>$height</real>
</dict></plist>
PLIST
  codesign --force --sign - "$APP"
  echo "built $APP"
done
