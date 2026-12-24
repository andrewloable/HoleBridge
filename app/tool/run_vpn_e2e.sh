#!/usr/bin/env bash
# VPN mode end to end on an Android emulator (HoleBridge-hb5.5.10). It starts, on this machine:
#   - a HyperDHT testnet on this machine's LAN address (tool/vpn_e2e_testnet.js), which the emulator reaches too;
#   - an HTTP test target on 127.0.0.1 whose page holds a random marker;
#   - holebridge host (built from this repo) on that testnet, with the test key and the spec's test application key,
#     sharing the target as the http service "web";
# then builds integration_test/vpn_mode_test.dart as the app (flutter build apk -t), installs and starts it on the
# emulator; it adds the host by link and turns VPN mode on. Its lines and result are read from logcat. (Not flutter
# test: its device discovery also asks Xcode, which can hang on a Mac.)
# With the app in the background, it checks from the emulator's shell that:
#   - http://web.host.internal/ returns the target's page (the name resolves through the VPN, the request reaches the
#     service through the tunnel);
#   - example.com still resolves (the VPN forwards other DNS queries).
# It checks this again after the host gets a new service, after the app is swiped away, after the device leaves its Wi-Fi
# (when it has one), and after the app is opened again and sent to the background.
# Every process it started is stopped on exit, the emulator too when this script booted it.
#
# Usage: cd app && tool/run_vpn_e2e.sh
# Needs: go, node, python3, flutter and the Android SDK (adb, emulator); npm ci in app/engine.
# Environment (all optional):
#   HOLEBRIDGE_E2E_ADDRESS  this machine's IPv4 address that the emulator can reach (default: the first LAN address)
#   HOLEBRIDGE_AVD          the AVD to boot when no emulator is running (default: the first one listed)
#   ANDROID_HOME            the Android SDK (default: ~/Library/Android/sdk on macOS, ~/Android/Sdk elsewhere)
#   HOLEBRIDGE_E2E_KEEP=1   keep the work directory (logs, host config with the test key) and print where it is
set -euo pipefail

app="$(cd "$(dirname "$0")/.." && pwd)"
root="$(cd "$app/.." && pwd)"
pkg="tech.loable.holebridge"
key="7KQ-M4X-9TR" # the test key of the engine tests

if [ -z "${ANDROID_HOME:-}" ]; then
  if [ "$(uname)" = Darwin ]; then ANDROID_HOME="$HOME/Library/Android/sdk"; else ANDROID_HOME="$HOME/Android/Sdk"; fi
fi
adb="$(command -v adb || echo "$ANDROID_HOME/platform-tools/adb")"
emulator="$ANDROID_HOME/emulator/emulator"

work="$(mktemp -d "${TMPDIR:-/tmp}/hbv.XXXXXX")"
pids=()
serial=""
booted=""

say() { echo "run_vpn_e2e: $*"; }
die() {
  echo "run_vpn_e2e: FAIL: $*" >&2
  exit 1
}

cleanup() {
  set +e
  for ((i = ${#pids[@]} - 1; i >= 0; i--)); do
    kill -TERM "${pids[$i]}" 2>/dev/null
  done
  sleep 1
  for pid in "${pids[@]}"; do kill -KILL "$pid" 2>/dev/null; done
  if [ "${HOLEBRIDGE_E2E_KEEP:-}" = 1 ] && [ -n "$serial" ]; then "$adb" -s "$serial" logcat -d >"$work/logcat.txt" 2>&1; fi
  if [ -n "$booted" ]; then
    "$adb" -s "$serial" emu kill >/dev/null 2>&1
    sleep 3
    kill "$booted" 2>/dev/null
  fi
  if [ "${HOLEBRIDGE_E2E_KEEP:-}" = 1 ]; then echo "run_vpn_e2e: kept $work"; else rm -rf "$work"; fi
}
trap cleanup EXIT

# wait_for <seconds> <what> <command...>: runs the command every half second until it succeeds.
wait_for() {
  local seconds="$1" what="$2"
  shift 2
  local end=$((SECONDS + seconds))
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || die "$what did not happen within $seconds s"
    sleep 0.5
  done
}

# The address the emulator reaches this machine by. 10.0.2.2 would not do: the DHT nodes hand out the addresses they
# see each other at, so every node, the host and the emulator have to meet on one address.
address="${HOLEBRIDGE_E2E_ADDRESS:-}"
if [ -z "$address" ]; then
  if [ "$(uname)" = Darwin ]; then
    address="$(ipconfig getifaddr en0 || ipconfig getifaddr en1 || true)"
  else
    address="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
fi
[[ "$address" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "no LAN address found; set HOLEBRIDGE_E2E_ADDRESS"

[ -d "$app/engine/node_modules/hyperdht" ] || die "app/engine has no node_modules; run npm ci in app/engine"

# The emulator: the one running, or a new one.
serial="$("$adb" devices | awk '$1 ~ /^emulator-/ && $2 == "device" {print $1; exit}')"
if [ -z "$serial" ]; then
  avd="${HOLEBRIDGE_AVD:-$("$emulator" -list-avds | head -n 1)}"
  [ -n "$avd" ] || die "no AVD found; create one or set HOLEBRIDGE_AVD"
  say "booting $avd"
  "$emulator" -avd "$avd" -no-window -no-audio -no-snapshot-save -no-boot-anim >"$work/emulator.log" 2>&1 &
  booted=$!
  serial="emulator-5554"
  wait_for 120 "the emulator coming up" "$adb" -s "$serial" get-state
  wait_for 240 "the emulator booting" sh -c "[ \"\$('$adb' -s $serial shell getprop sys.boot_completed | tr -d '\r')\" = 1 ]"
fi
shell() { "$adb" -s "$serial" shell "$@"; }
say "emulator $serial"

# The testnet.
node "$app/tool/vpn_e2e_testnet.js" "$address" >"$work/testnet.log" 2>&1 &
pids+=($!)
wait_for 30 "the testnet starting" grep -q bootstrap "$work/testnet.log"
bootstrap="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).bootstrap.join(","))' "$work/testnet.log")"

# The HTTP target: one page holding a marker that no other page has.
marker="holebridge-vpn-e2e-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
mkdir "$work/www"
echo "$marker" >"$work/www/index.html"
python3 -u -m http.server --bind 127.0.0.1 --directory "$work/www" 0 >"$work/http.log" 2>&1 &
pids+=($!)
wait_for 15 "the HTTP target starting" grep -q "port" "$work/http.log"
http_port="$(sed -nE 's/.*port ([0-9]+).*/\1/p' "$work/http.log" | head -n 1)"

# The host: the test key, the spec's test application key, the target as "web", no LAN route (the first connect of an
# app goes over the DHT anyway, and the default LAN ports may be taken on this machine).
app_key="$(node -e 'console.log(require(process.argv[1]).keys[0].appKey)' "$root/spec/vectors/key-derivation.json")"
(cd "$root" && CGO_ENABLED=0 go build -o "$work/holebridge" ./cmd/holebridge)
mkdir -m 700 "$work/host"
(
  umask 077
  printf '{"key":"%s","services":{"web":{"target":"127.0.0.1:%s","kind":"http"}},"lan":{"enabled":false}}\n' \
    "$key" "$http_port" >"$work/host/host.json"
  echo "$app_key" >"$work/host/app.key"
)
HOLEBRIDGE_BOOTSTRAP="$bootstrap" "$work/holebridge" --config "$work/host" host >"$work/host.log" 2>&1 &
pids+=($!)
wait_for 60 "the host starting" grep -q "^Hosting" "$work/host.log"
link="https://holebridge.loable.tech/k#${key//-/}.$app_key"
say "testnet, target and host are up"

# The app: the integration test built as the app, freshly installed so the store holds no host and the new host is
# named "Host". The VPN consent and the notification permission are granted ahead, so no system dialog stops it.
# The engine bundle is rebuilt first, so the run tests the engine as it is in this tree.
cd "$app"
tool/copy_engine_bundle.sh >"$work/bundle.log" 2>&1 || { tail -n 30 "$work/bundle.log"; die "the engine bundle build failed"; }
flutter build apk --debug -t integration_test/vpn_mode_test.dart \
  --dart-define=HOLEBRIDGE_TEST_BOOTSTRAP="$bootstrap" --dart-define=HOLEBRIDGE_E2E_LINK="$link" >"$work/build.log" 2>&1 ||
  { tail -n 30 "$work/build.log"; die "the test build failed"; }
shell pm uninstall "$pkg" >/dev/null 2>&1 || true
"$adb" -s "$serial" install build/app/outputs/flutter-apk/app-debug.apk >/dev/null
shell appops set "$pkg" ACTIVATE_VPN allow
shell pm grant "$pkg" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
"$adb" -s "$serial" logcat -c
shell am start -n "$pkg/.MainActivity" >/dev/null
applog() { "$adb" -s "$serial" logcat -d -s flutter:I; }
say "the test app is running"

wait_for 240 "VPN mode turning on in the app" sh -c \
  "'$adb' -s $serial logcat -d -s flutter:I | grep -qE 'HB_VPN_E2E READY|Some tests failed'"
if ! applog | grep -q 'HB_VPN_E2E READY'; then
  applog | tail -n 40
  die "the test failed before VPN mode was on"
fi
dir="$(applog | sed -nE 's/.*HB_VPN_E2E READY ([^ ]+).*/\1/p' | head -n 1 | tr -d '\r')"

# The checks, from the emulator's shell (uid shell, which the VPN covers; the app itself is left out of it).
failed=0
check() { # check <what> <command...>
  local what="$1"
  shift
  if "$@"; then say "ok: $what"; else say "not ok: $what"; failed=1; fi
}
# serves <service>: http://<service>.host.internal/ returns the target's page, within 30 s.
serves() {
  local end=$((SECONDS + 30)) page
  while :; do
    page="$(shell "printf 'GET / HTTP/1.0\r\nHost: $1.host.internal\r\n\r\n' | nc -w 5 $1.host.internal 80" 2>/dev/null | tr -d '\r' || true)"
    if grep -qF "$marker" <<<"$page"; then return 0; fi
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}
pinged() { shell ping -c 1 -W 2 "$1" 2>&1 | head -n 1 | tr -d '\r' || true; }
named() { [[ "$(pinged web.host.internal)" =~ \(198\.18\.[0-9]+\.[0-9]+\) ]]; }
others() { [[ "$(pinged example.com)" =~ ^PING\ example\.com\ \( ]]; }

shell input keyevent KEYCODE_HOME
sleep 3
check "http://web.host.internal/ returned the target's page" serves web
check "web.host.internal resolves to its VPN address" named
check "example.com still resolves (DNS forwarding)" others

# A service the host gets while VPN mode is on.
"$work/holebridge" --config "$work/host" service add extra "127.0.0.1:$http_port" --kind http >/dev/null
check "a service added while VPN mode is on is reached by name" serves extra
check "the service from before is still reached" serves web

# The app swiped away from the recent apps: its task goes, the VPN service keeps the process.
task="$(shell dumpsys activity activities | sed -nE "s/.*Task\{[0-9a-f]+ #([0-9]+) .*$pkg.*/\1/p" | head -n 1)"
[ -n "$task" ] || die "the app's task was not found"
shell am stack remove "$task" >/dev/null
sleep 3
check "with the app closed, web is still reached by name" serves web
check "with the app closed, example.com still resolves" others
if [ "$(shell settings get global wifi_on | tr -d '\r')" = 1 ]; then
  shell svc wifi disable
  sleep 5
  check "after a move from Wi-Fi to mobile data, example.com still resolves" others
  check "after a move from Wi-Fi to mobile data, web is still reached by name" serves web
  shell svc wifi enable
  sleep 5
fi

# The app opened again: it must know that VPN mode is on, and leave the engine running in the background.
shell run-as "$pkg" touch "$dir/reopened"
"$adb" -s "$serial" logcat -c
shell am start -n "$pkg/.MainActivity" >/dev/null
wait_for 120 "the reopened app's answer" sh -c \
  "'$adb' -s $serial logcat -d -s flutter:I | grep -qE 'HB_VPN_E2E REOPENED|Some tests failed'"
if applog | grep -q 'HB_VPN_E2E REOPENED'; then
  say "ok: the reopened app shows VPN mode on"
  shell input keyevent KEYCODE_HOME
  sleep 5
  check "with the reopened app in the background, web is still reached by name" serves web
  shell run-as "$pkg" touch "$dir/done"
  # The test can only finish in the foreground: a backgrounded app draws no frames.
  shell am start -n "$pkg/.MainActivity" >/dev/null 2>&1
  wait_for 60 "the test finishing" sh -c "'$adb' -s $serial logcat -d -s flutter:I | grep -qE 'All tests passed|Some tests failed'"
fi
if applog | grep -q 'All tests passed'; then
  say "ok: the integration test passed"
else
  say "not ok: the integration test failed; its output:"
  applog | tail -n 40
  failed=1
fi
[ "$failed" -eq 0 ] || die "VPN mode end to end failed"
say "ok: VPN mode end to end"
