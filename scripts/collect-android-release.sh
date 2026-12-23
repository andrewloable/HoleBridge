#!/usr/bin/env bash
# Collects the Android release that "flutter build apk --release --split-per-abi" and "flutter build appbundle
# --release" made in app/, after checking that every file is signed with one release key and not with the debug key.
#
# Usage: scripts/collect-android-release.sh <version> <output directory>
# Needs: ANDROID_HOME (for apksigner) and a JDK (for keytool).
set -euo pipefail

version="$1"
out="$2"
built="$(cd "$(dirname "$0")/.." && pwd)/app/build/app/outputs"

die() {
  echo "collect-android-release: $*" >&2
  exit 1
}

apksigner="$(find "${ANDROID_HOME:?}/build-tools" -name apksigner | sort -V | tail -1)"
[ -n "$apksigner" ] || die "no apksigner under ANDROID_HOME"
mkdir -p "$out"

signer=""
# same <file> <owner and SHA-256 of its signer>: every file must have the signer of the first one.
same() {
  [ -n "$2" ] || die "$1 is not signed"
  case "$2" in *"CN=Android Debug"*) die "$1 is signed with the debug key: app/android/key.properties is missing" ;; esac
  [ -z "$signer" ] || [ "$signer" = "${2##* }" ] || die "$1 has another signer than the files before it"
  signer="${2##* }"
}

for abi in arm64-v8a armeabi-v7a x86_64; do
  apk="$built/flutter-apk/app-$abi-release.apk"
  [ -s "$apk" ] || die "missing $apk"
  certs="$("$apksigner" verify --print-certs "$apk")"
  same "$(basename "$apk")" "$(sed -n 's/^.*certificate DN: //p' <<< "$certs" | head -1) $(sed -n 's/^.*certificate SHA-256 digest: //p' <<< "$certs" | head -1)"
  cp "$apk" "$out/holebridge-$version-android-$abi.apk"
done

aab="$built/bundle/release/app-release.aab"
[ -s "$aab" ] || die "missing $aab"
certs="$(keytool -printcert -jarfile "$aab")"
same app-release.aab "$(sed -n 's/^Owner: //p' <<< "$certs" | head -1) $(sed -n 's/^.*SHA256: //p' <<< "$certs" | head -1 | tr -d ':' | tr 'A-F' 'a-f')"
cp "$aab" "$out/holebridge-$version-android.aab"

(cd "$out" && ls -l)
