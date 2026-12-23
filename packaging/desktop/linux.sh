#!/usr/bin/env bash
# Packages the Linux app that "flutter build linux --release" made in app/ as a Debian package, for x86-64.
#
# Usage: packaging/desktop/linux.sh <version> <output directory>
#
# The package is holebridge-app and its command is holebridge-app, since "holebridge" is the host. curl and tar are
# there for flutter_pear_bare, which fetches the Bare runtime on the first start. EGL and GLES are loaded by name at run
# time, so no tool lists them. The recommended packages are password stores, where the app keeps host keys.
set -euo pipefail

version="$1"
root="$(cd "$(dirname "$0")/../.." && pwd)"
bundle="$root/app/build/linux/x64/release/bundle"
[ -d "$bundle" ] || {
  echo "package-linux: $bundle is missing: run flutter build linux --release in app/" >&2
  exit 1
}
mkdir -p "$2"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
pkg="$work/pkg"
install -d "$pkg/DEBIAN" "$pkg/opt" "$pkg/usr/bin" "$pkg/usr/share/applications" "$pkg/usr/share/doc/holebridge-app" \
  "$pkg/usr/share/icons/hicolor/512x512/apps"
cp -R "$bundle" "$pkg/opt/holebridge-app"
ln -s /opt/holebridge-app/holebridge "$pkg/usr/bin/holebridge-app"
install -m 644 "$root/app/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_512.png" \
  "$pkg/usr/share/icons/hicolor/512x512/apps/app.holebridge.holebridge.png"
cat "$root/LICENSE" "$root/THIRD_PARTY_NOTICES.md" > "$pkg/usr/share/doc/holebridge-app/copyright"
cat > "$pkg/usr/share/applications/app.holebridge.holebridge.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=HoleBridge
Comment=Reach the services of your home server
Exec=holebridge-app
Icon=app.holebridge.holebridge
Categories=Network;
StartupWMClass=app.holebridge.holebridge
DESKTOP
# A Debian version sorts "1.0.0~rc.1" before "1.0.0".
cat > "$pkg/DEBIAN/control" <<CONTROL
Package: holebridge-app
Version: ${version/-/\~}
Architecture: amd64
Maintainer: HoleBridge <https://github.com/andrewloable/HoleBridge>
Homepage: https://github.com/andrewloable/HoleBridge
Section: net
Priority: optional
Installed-Size: $(du -sk "$pkg" | cut -f1)
Depends: libgtk-3-0 | libgtk-3-0t64, libegl1, libgles2, libgl1, libsecret-1-0, libx11-6, libxi6, libayatana-appindicator3-1 | libappindicator3-1, curl, tar
Recommends: gnome-keyring | kwalletd6 | libkf5wallet-bin | keepassxc
Description: HoleBridge app
 Reaches the services of your home server from anywhere, over a direct encrypted tunnel.
CONTROL
deb="$2/holebridge-app-$version-linux-amd64.deb"
dpkg-deb --root-owner-group --build "$pkg" "$deb"
echo "package-linux: wrote $deb"
