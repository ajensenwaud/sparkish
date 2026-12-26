#!/usr/bin/env bash
# Builds, signs, notarises and packages a release as build/Sparkish-<version>.dmg.
#
#   VERSION=1.0.0 \
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" \
#   NOTARY_PROFILE=sparkish \
#   Scripts/release.sh
#
# Create the notary profile once with: xcrun notarytool store-credentials sparkish
# ALLOW_UNSIGNED=1 makes a test image without an Apple account; macOS will warn anyone who downloads it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export VERSION="${VERSION:-1.0.0}"
DMG="$ROOT/build/Sparkish-$VERSION.dmg"

if [ "${ALLOW_UNSIGNED:-0}" != 1 ]; then
    : "${SIGN_IDENTITY:?set SIGN_IDENTITY, or ALLOW_UNSIGNED=1 for a test image}"
    : "${NOTARY_PROFILE:?set NOTARY_PROFILE, or ALLOW_UNSIGNED=1 for a test image}"
    export SIGN_IDENTITY
else
    unset SIGN_IDENTITY
fi

"$ROOT/Scripts/bundle.sh" release

if strings -a "$ROOT/build/Sparkish.app/Contents/MacOS/Sparkish" | grep -q "/Users/"; then
    echo "error: the binary contains a home directory path" >&2
    exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$ROOT/build/Sparkish.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Sparkish $VERSION" -srcfolder "$STAGE" -format UDZO "$DMG"

if [ "${ALLOW_UNSIGNED:-0}" != 1 ]; then
    codesign --timestamp --sign "$SIGN_IDENTITY" "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    spctl --assess --type open --context context:primary-signature "$DMG"
fi
shasum -a 256 "$DMG"
