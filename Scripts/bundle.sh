#!/usr/bin/env bash
# Builds build/Sparkish.app: Scripts/bundle.sh [debug|release]
#   VERSION=1.0.1        version shown in the app
#   SIGN_IDENTITY="…"    "Developer ID Application: …"; defaults to an ad-hoc signature for local use
set -euo pipefail

CONFIG="${1:-release}"
VERSION="${VERSION:-1.0.1}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Sparkish.app"

cd "$ROOT"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Sparkish"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Sparkish"
# Debug symbols carry the builder's home directory; keep them out of releases.
[ "$CONFIG" = release ] && strip -S -x "$APP/Contents/MacOS/Sparkish"

ICONSET="$ROOT/build/Sparkish.iconset"
rm -rf "$ICONSET"
swift "$ROOT/Scripts/make-icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Sparkish.icns"
rm -rf "$ICONSET"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Sparkish</string>
    <key>CFBundleDisplayName</key><string>Sparkish</string>
    <key>CFBundleIdentifier</key><string>com.ajensenwaud.Sparkish</string>
    <key>CFBundleExecutable</key><string>Sparkish</string>
    <key>CFBundleIconFile</key><string>Sparkish</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Anders Jensen-Waud. BSD 3-Clause License.</string>
    <key>NSLocalNetworkUsageDescription</key><string>Sparkish connects over SSH to the Sparks you add on your network.</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST

if [ "$SIGN_IDENTITY" = - ]; then
    codesign --force --options runtime --sign - "$APP"
else
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($VERSION)"
