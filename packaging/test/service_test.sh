#!/usr/bin/env bash
# Installs the host as a service with the commands of docs/install.md, on Linux with systemd or on macOS with launchd, and
# checks that it starts, keeps its keys out of the log, comes back after a kill and stops for good. Then it removes all of
# it. A start at boot is left out: that takes a reboot.
#
# Usage: packaging/test/service_test.sh <holebridge binary>
# It uses sudo, and it stops at once on a machine that has a HoleBridge host already.
set -euo pipefail

binary="$1"
here="$(cd "$(dirname "$0")/.." && pwd)"
exe=/usr/local/bin/holebridge

die() {
  echo "service_test: FAIL: $*" >&2
  exit 1
}
ok() { echo "service_test: ok: $*"; }
# within <seconds> <what> <command...>: runs the command until it succeeds.
within() {
  local end=$((SECONDS + $1)) what="$2"
  shift 2
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || { { log || true; state || true; } 2>&1 | tail -n 30 >&2; die "$what"; }
    sleep 0.5
  done
}

if [ "$(uname)" = Darwin ]; then
  user=_holebridge
  config=/var/db/holebridge
  installed=/Library/LaunchDaemons/tech.loable.holebridge.host.plist
  logfile=$config/host.log
  job=system/tech.loable.holebridge.host
  # The first ID from 301 on that no user and no group has.
  used="$({ dscl . -list /Users UniqueID; dscl . -list /Groups PrimaryGroupID; } | awk '{print $NF}')"
  account=301
  while grep -qx "$account" <<<"$used"; do account=$((account + 1)); done
  [ "$account" -lt 500 ] || die "no account ID below 500 is free"
  add_user() {
    sudo dscl . -create /Groups/$user
    sudo dscl . -create /Groups/$user PrimaryGroupID "$account"
    sudo dscl . -create /Users/$user
    sudo dscl . -create /Users/$user UniqueID "$account"
    sudo dscl . -create /Users/$user PrimaryGroupID "$account"
    sudo dscl . -create /Users/$user UserShell /usr/bin/false
    sudo dscl . -create /Users/$user NFSHomeDirectory /var/empty
    sudo dscl . -create /Users/$user RealName "HoleBridge host"
    sudo dscl . -create /Users/$user IsHidden 1
  }
  start() {
    sudo install -o root -g wheel -m 0644 "$here/launchd/holebridge.plist" $installed
    sudo launchctl bootstrap system $installed
  }
  pid() { sudo launchctl print "$job" 2>/dev/null | sed -n 's/^[[:space:]]*pid = //p' | head -n 1; }
  crash() { sudo launchctl kill SIGKILL "$job"; }
  stop() { sudo launchctl bootout "$job"; }
  log() { sudo cat "$logfile"; }
  state() { sudo launchctl print "$job" | grep -E '^[[:space:]](state|runs|last exit code) ='; }
  remove() {
    sudo launchctl bootout "$job" 2>/dev/null
    sudo rm -f $installed
    sudo dscl . -delete /Users/$user
    sudo dscl . -delete /Groups/$user
  }
else
  user=holebridge
  config=/var/lib/holebridge
  installed=/etc/systemd/system/holebridge.service
  add_user() {
    sudo useradd --system --user-group --no-create-home --home-dir $config --shell /usr/sbin/nologin $user
  }
  start() {
    sudo install -m 0644 "$here/systemd/holebridge.service" $installed
    sudo systemctl daemon-reload
    sudo systemctl enable --now holebridge
  }
  pid() { systemctl show -p MainPID --value holebridge | grep -vx 0; }
  crash() { sudo systemctl kill -s KILL --kill-whom=main holebridge; }
  stop() { sudo systemctl disable --now holebridge; }
  # The time keeps an earlier run's lines out.
  since="$(date '+%Y-%m-%d %H:%M:%S')"
  log() { sudo journalctl -u holebridge --no-pager --since "$since"; }
  state() { systemctl status --no-pager --lines=0 holebridge; }
  remove() {
    sudo systemctl disable --now holebridge 2>/dev/null
    sudo rm -f $installed
    sudo systemctl daemon-reload
    sudo userdel $user
  }
fi

for path in "$exe" "$config" "$installed"; do
  if sudo test -e "$path"; then die "$path exists: this machine has a host already, so nothing was changed"; fi
done
if id "$user" >/dev/null 2>&1; then die "the account $user exists, so nothing was changed"; fi

cleanup() {
  set +e
  remove
  sudo rm -rf "$config" "$exe"
}
trap cleanup EXIT

as_host() { (cd / && sudo -u "$user" "$exe" --config "$config" "$@"); }
# Read whole first: grep -q ends early, and pipefail would then blame the command before it.
log_has() { grep -q "$@" <<<"$(log)"; }
listening() { log_has 'msg=listening'; }
restarted() { new="$(pid)" && [ -n "$new" ] && [ "$new" != "$old" ]; }
stopped() { [ -z "$(pid || true)" ]; }

sudo install -m 0755 "$binary" "$exe"
add_user
sudo install -d -m 0700 -o "$user" -g "$user" "$config"
as_host service add web 127.0.0.1:8080 >/dev/null
start
within 60 "the host did not start listening" listening
ok "the service runs and listens"

grep -q '^web ' <<<"$(as_host status)" || die "status does not show the service"
[ "$(sudo ls -ld "$config" | cut -c1-10)" = "drwx------" ] || die "$config is open to others"
ok "status answers, and only the host can read its folder"

log_has 'Hosting 1 service' || die "the log has no banner"
key="$(as_host key | grep -oE '[0-9A-Z]{3}-[0-9A-Z]{3}-[0-9A-Z]{3}' | head -n 1)"
app_key="$(sudo cat "$config/app.key")"
[ -n "$key" ] && [ -n "$app_key" ] || die "the keys could not be read"
if log_has -F -e "$key" -e "${key//-/}" -e "$app_key"; then die "the log holds a key"; fi
ok "the log holds the banner and no key"

old="$(pid)"
crash
within 30 "the host did not come back after a kill" restarted
ok "it comes back after a kill"

stop
within 30 "the host did not stop" stopped
ok "it stops for good"
