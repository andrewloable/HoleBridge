#!/usr/bin/env bash
# The desktop app against a real Go host (HoleBridge-9be.2). It starts, all on 127.0.0.1:
#   - a HyperDHT testnet (tool/vpn_e2e_testnet.js);
#   - a web page and a TCP echo service, the targets of the host's services "web" and "ssh";
#   - holebridge host (built from this repo) on that testnet, with the test key and the spec's test application key;
# then runs integration_test/app_flow_test.dart, which adds the host by its link, opens "web" in the app and reaches
# "ssh" at the copied address. A window of the app shows while it runs. Nothing is stored in the keychain.
# Every process it started is stopped on exit.
#
# Usage: cd app && tool/run_app_e2e.sh [device]     (default: macos)
# Needs: go, node, flutter with desktop support; npm ci in app/engine.
set -euo pipefail

app="$(cd "$(dirname "$0")/.." && pwd)"
root="$(cd "$app/.." && pwd)"
device="${1:-macos}"
key="7KQ-M4X-9TR" # the test key of the engine tests
work="$(mktemp -d "${TMPDIR:-/tmp}/hba.XXXXXX")"
pids=()

say() { echo "run_app_e2e: $*"; }
die() {
  echo "run_app_e2e: FAIL: $*" >&2
  exit 1
}

# shellcheck disable=SC2329 # run by the trap
cleanup() {
  set +e
  for pid in "${pids[@]}"; do kill -TERM "$pid" 2>/dev/null; done
  for _ in $(seq 1 30); do
    kill -0 "${pids[@]}" 2>/dev/null || break
    sleep 0.1
  done
  for pid in "${pids[@]}"; do kill -KILL "$pid" 2>/dev/null; done
  wait "${pids[@]}" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

# wait_for <seconds> <what> <command...>: runs the command until it succeeds.
wait_for() {
  local end=$((SECONDS + $1)) what="$2"
  shift 2
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || die "$what did not happen in time"
    sleep 0.2
  done
}

[ -d "$app/engine/node_modules/hyperdht" ] || die "app/engine has no node_modules; run npm ci in app/engine"

node "$app/tool/vpn_e2e_testnet.js" 127.0.0.1 >"$work/testnet.log" 2>&1 &
pids+=($!)
cat >"$work/targets.js" <<'JS'
// the page reports its title from its own script, so the title is written only when a browser has shown the page
const fs = require('fs')
const page = `<!doctype html><title>HoleBridge test page</title><h1>It works</h1>
<script>fetch('/seen', { method: 'POST', body: document.title })</script>`
const web = require('http').createServer((req, res) => {
  if (req.method === 'POST' && req.url === '/seen') {
    let body = ''
    req.on('data', (d) => { body += d }).on('end', () => { fs.writeFileSync(process.argv[2], body); res.end() })
    return
  }
  res.setHeader('Content-Type', 'text/html')
  res.end(page)
})
const echo = require('net').createServer((s) => s.on('error', () => {}).pipe(s))
web.listen(0, '127.0.0.1', () => echo.listen(0, '127.0.0.1', () =>
  console.log(`${web.address().port} ${echo.address().port}`)))
JS
node "$work/targets.js" "$work/seen" >"$work/targets.log" 2>&1 &
pids+=($!)
wait_for 30 "the testnet starting" grep -q bootstrap "$work/testnet.log"
wait_for 15 "the test services starting" grep -qE '^[0-9]+ [0-9]+$' "$work/targets.log"
bootstrap="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).bootstrap.join(","))' "$work/testnet.log")"
read -r web_port ssh_port <"$work/targets.log"

app_key="$(node -e 'console.log(require(process.argv[1]).keys[0].appKey)' "$root/spec/vectors/key-derivation.json")"
(cd "$root" && CGO_ENABLED=0 go build -o "$work/holebridge" ./cmd/holebridge)
mkdir -m 700 "$work/host"
(
  umask 077
  printf '{"key":"%s","services":{"web":{"target":"127.0.0.1:%s","kind":"http"},"ssh":{"target":"127.0.0.1:%s","kind":"tcp"}},"lan":{"enabled":false}}\n' \
    "$key" "$web_port" "$ssh_port" >"$work/host/host.json"
  echo "$app_key" >"$work/host/app.key"
)
HOLEBRIDGE_BOOTSTRAP="$bootstrap" "$work/holebridge" --config "$work/host" host >"$work/host.log" 2>&1 &
pids+=($!)
wait_for 60 "the host starting" grep -q "^Hosting" "$work/host.log"
say "testnet, services and host are up"

# The engine bundle is rebuilt first, so the run tests the engine as it is in this tree.
cd "$app"
tool/copy_engine_bundle.sh >"$work/bundle.log" 2>&1 || { tail -n 30 "$work/bundle.log"; die "the engine bundle build failed"; }
flutter test integration_test/app_flow_test.dart -d "$device" \
  --dart-define=HOLEBRIDGE_TEST_BOOTSTRAP="$bootstrap" \
  --dart-define=HOLEBRIDGE_E2E_LINK="https://holebridge.loable.tech/k#${key//-/}.$app_key" \
  --dart-define=HOLEBRIDGE_E2E_SEEN="$work/seen" || die "the app flow failed"
say "ok: the app added the host by link, opened web and reached ssh"
