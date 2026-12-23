#!/bin/sh
# Puts the engine's native addons (ios/EngineAddons, written by tool/copy_engine_bundle.sh) into the iOS app's Frameworks
# folder and signs them. The Runner target runs it as its last build phase; Xcode sets the variables.
set -eu

addons="$SRCROOT/EngineAddons"
if [ ! -d "$addons" ]; then
  echo "error: $addons is missing: run tool/copy_engine_bundle.sh in app/ first" >&2
  exit 1
fi
case "$PLATFORM_NAME" in
  iphoneos) slice=ios-arm64 ;;
  *) slice=ios-arm64_x86_64-simulator ;;
esac
out="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
mkdir -p "$out"
for xcframework in "$addons"/*.xcframework; do
  name=$(basename "$xcframework" .xcframework).framework
  # flutter_pear_bare embeds the same version of some addons.
  [ ! -d "$out/$name" ] || continue
  cp -R "$xcframework/$slice/$name" "$out/$name"
  if [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
    codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$out/$name"
  fi
done
