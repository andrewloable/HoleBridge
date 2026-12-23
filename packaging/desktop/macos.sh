#!/usr/bin/env bash
# Packages the macOS app that "flutter build macos --release" made in app/ as a disk image, for Apple silicon.
#
# Usage: packaging/desktop/macos.sh <version> <output directory>
#
# SIGN_IDENTITY names the "Developer ID Application" identity in the keychain. Every program file in the app is signed
# with it, for the hardened runtime, as notarization wants. Without it the image is signed ad hoc, for a test on the same
# Mac: another Mac refuses to open it.
# NOTARY_KEY (the path of an App Store Connect API key), NOTARY_KEY_ID and NOTARY_ISSUER send the image to Apple for
# notarization and staple the answer to it.
set -euo pipefail

version="$1"
mkdir -p "$2"
out="$(cd "$2" && pwd)"
app="$(cd "$(dirname "$0")/../../app" && pwd)"
built="$app/build/macos/Build/Products/Release/holebridge.app"
[ -d "$built" ] || {
  echo "package-macos: $built is missing: run flutter build macos --release in app/" >&2
  exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bundle="$work/image/HoleBridge.app"
mkdir "$work/image"
ditto "$built" "$bundle"

sign=(codesign --force --sign "${SIGN_IDENTITY:--}")
if [ -n "${SIGN_IDENTITY:-}" ]; then sign+=(--options runtime --timestamp); fi

# From the inside out: the engine's native addons, which are resources of App.framework and of the plugin's bundle, then
# the frameworks, then the app. The app's own entitlements leave out get-task-allow, which Xcode adds to a local build.
find "$bundle/Contents" -type f -name '*.bare' -exec "${sign[@]}" {} +
find "$bundle/Contents/Frameworks" -maxdepth 1 -name '*.framework' -exec "${sign[@]}" {} +
"${sign[@]}" --entitlements "$app/macos/Runner/Release.entitlements" "$bundle"
codesign --verify --deep --strict "$bundle"

ln -s /Applications "$work/image/Applications"
dmg="$out/holebridge-app-$version-macos-arm64.dmg"
rm -f "$dmg"
hdiutil create -quiet -volname HoleBridge -srcfolder "$work/image" -format UDZO "$dmg"
if [ -n "${SIGN_IDENTITY:-}" ]; then codesign --sign "$SIGN_IDENTITY" --timestamp "$dmg"; fi
if [ -n "${NOTARY_KEY:-}" ]; then
  xcrun notarytool submit "$dmg" --wait --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER"
  xcrun stapler staple "$dmg"
fi
echo "package-macos: wrote $dmg"
