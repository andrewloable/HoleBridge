#!/bin/sh
# Installs the holebridge host binary from a release (docs/cli.md#install).
#
# Usage: sh install.sh, or pipe the published copy to sh.
#
# Optional environment:
#   HOLEBRIDGE_VERSION   the release to install, such as 0.1.0 (default: the latest release). Used with
#                        the default release location; it must match the version in SHA256SUMS.
#   HOLEBRIDGE_BASE_URL  the directory URL that holds SHA256SUMS and the archives. Replaces the default
#                        release location.
#   HOLEBRIDGE_BIN_DIR   where the binary goes (default: /usr/local/bin if writable, else ~/.local/bin).
#   HOLEBRIDGE_ARCH      amd64 or arm64, instead of the detected architecture.
#   HOLEBRIDGE_CONFIG    the config directory (default: $XDG_CONFIG_HOME/holebridge, else ~/.config/holebridge).
#
# The archive is checked against SHA256SUMS before anything is unpacked or installed. app.key is created
# by "holebridge app-key --new" only when it is absent, and its value is never printed. The script never
# runs sudo. Running it again upgrades the binary and keeps app.key.
set -eu

default_base=https://github.com/andrewloable/HoleBridge/releases/latest/download
release_base=https://github.com/andrewloable/HoleBridge/releases/download

tmp=
stage=

# cleanup removes the temporary directory, and a staged binary that was not moved into place.
cleanup() {
  if [ -n "$stage" ]; then
    rm -f "$stage"
  fi
  if [ -n "$tmp" ]; then
    rm -rf "$tmp"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

die() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

# fetch <url> <file>: downloads one file, or stops the script.
fetch() {
  curl -fsSL -o "$2" "$1" </dev/null || die "cannot download $1"
}

# sha256_file <file>: prints the file's SHA-256 in lowercase hex.
sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha_out=$(sha256sum "$1") || return 1
  else
    sha_out=$(shasum -a 256 "$1") || return 1
  fi
  printf '%s\n' "${sha_out%% *}"
}

for tool in curl tar awk mktemp uname wc; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    die "$tool is required"
  fi
done
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  die "sha256sum or shasum is required"
fi

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) die "unsupported operating system $(uname -s): this script installs on Linux and macOS" ;;
esac

arch=${HOLEBRIDGE_ARCH:-}
if [ -z "$arch" ]; then
  machine=$(uname -m)
  case "$machine" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) arch=$machine ;;
  esac
fi
case "$arch" in
  amd64|arm64) ;;
  *) die "unsupported architecture $arch: holebridge is built for amd64 and arm64" ;;
esac

want_version=
if [ -n "${HOLEBRIDGE_VERSION:-}" ]; then
  want_version=${HOLEBRIDGE_VERSION#v}
  case "$want_version" in
    ''|-*|*[!A-Za-z0-9._+-]*) die "HOLEBRIDGE_VERSION '$HOLEBRIDGE_VERSION' must be a version such as 0.1.0" ;;
  esac
fi

if [ -n "${HOLEBRIDGE_BASE_URL:-}" ]; then
  base=${HOLEBRIDGE_BASE_URL%/}
elif [ -n "$want_version" ]; then
  base=$release_base/v$want_version
else
  base=$default_base
fi

if [ -n "${HOLEBRIDGE_BIN_DIR:-}" ]; then
  bindir=$HOLEBRIDGE_BIN_DIR
elif [ -w /usr/local/bin ]; then
  bindir=/usr/local/bin
else
  if [ -z "${HOME:-}" ]; then
    die "HOME is not set, so there is no ~/.local/bin: set HOLEBRIDGE_BIN_DIR"
  fi
  bindir=$HOME/.local/bin
fi

# The config directory, resolved as holebridge does (internal/config Dir, without --config).
if [ -n "${HOLEBRIDGE_CONFIG:-}" ]; then
  cfg=$HOLEBRIDGE_CONFIG
elif [ -n "${XDG_CONFIG_HOME:-}" ]; then
  cfg=$XDG_CONFIG_HOME/holebridge
elif [ -n "${HOME:-}" ]; then
  cfg=$HOME/.config/holebridge
else
  die "HOME is not set: set HOLEBRIDGE_CONFIG to the config directory"
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/holebridge-install.XXXXXX") || die "cannot create a temporary directory"

fetch "$base/SHA256SUMS" "$tmp/SHA256SUMS"

# The line for this OS and architecture: "<sha256>  holebridge_<version>_<os>_<arch>.tar.gz".
awk -v os="$os" -v arch="$arch" '
  {
    name = $2
    sub(/^\*/, "", name)
    if (name ~ ("^holebridge_[A-Za-z0-9._+-]+_" os "_" arch "\\.tar\\.gz$")) {
      print $1, name
    }
  }
' "$tmp/SHA256SUMS" > "$tmp/match" || die "cannot read SHA256SUMS"
matches=$(wc -l < "$tmp/match" | tr -d ' ')
if [ "$matches" -ne 1 ]; then
  die "SHA256SUMS lists $matches archives for $os/$arch, want exactly one"
fi
read -r want_sum archive_name < "$tmp/match"
case "$want_sum" in
  *[!0-9a-f]*) die "SHA256SUMS has a malformed line for $archive_name" ;;
esac
if [ "${#want_sum}" -ne 64 ]; then
  die "SHA256SUMS has a malformed line for $archive_name"
fi

version=${archive_name#holebridge_}
version=${version%_"$os"_"$arch".tar.gz}
if [ -n "$want_version" ] && [ "$version" != "$want_version" ]; then
  die "SHA256SUMS is for holebridge $version, not the requested $want_version"
fi

archive=$tmp/archive.tar.gz
fetch "$base/$archive_name" "$archive"
got_sum=$(sha256_file "$archive") || die "cannot compute the checksum of $archive_name"
if [ "$got_sum" != "$want_sum" ]; then
  die "checksum mismatch for $archive_name: SHA256SUMS has $want_sum, the download has $got_sum; nothing was installed"
fi

mkdir "$tmp/unpack"
tar -xzf "$archive" -C "$tmp/unpack" holebridge || die "cannot unpack $archive_name"
if [ ! -f "$tmp/unpack/holebridge" ]; then
  die "$archive_name has no holebridge binary"
fi

# The binary is staged next to its destination and moved into place, so a running copy is replaced whole.
mkdir -p "$bindir" || die "cannot create $bindir"
stage=$(mktemp "$bindir/.holebridge.XXXXXX") || die "cannot write to $bindir"
cp "$tmp/unpack/holebridge" "$stage" || die "cannot write to $bindir"
chmod 755 "$stage"
"$stage" --version </dev/null >/dev/null || die "the downloaded holebridge does not run on this machine"
mv -f "$stage" "$bindir/holebridge" || die "cannot install $bindir/holebridge"
stage=

# app.key is created only when it is absent. Its value is never printed here.
if [ -e "$cfg/app.key" ]; then
  key_state="kept the application key in $cfg"
else
  "$bindir/holebridge" app-key --new </dev/null >/dev/null || die "could not create the application key in $cfg"
  key_state="created the application key in $cfg"
fi

printf 'installed holebridge %s to %s (%s/%s)\n' "$version" "$bindir/holebridge" "$os" "$arch"
printf '%s\n' "$key_state"
case ":${PATH:-}:" in
  *":$bindir:"*) ;;
  *) printf 'note: %s is not on your PATH; add it to run holebridge by name\n' "$bindir" ;;
esac
printf '%s\n' \
  "" \
  "Next steps:" \
  "  holebridge service add <name> <target>   add a service (repeat for each one)" \
  "  holebridge host                          run the host" \
  "  holebridge app-key                       show the application key to pair apps (a secret)"
