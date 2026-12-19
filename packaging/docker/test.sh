#!/usr/bin/env bash
# Tests packaging/docker/Dockerfile. It builds the image, checks that --version prints the stamped version, and
# runs the host for 5 seconds on a fresh volume. Then it checks the config directory: /config is mode 0700 and
# owned by the image user, app.key is mode 0600 and 65 bytes (64 hex digits and a newline), and host.json is
# mode 0600. It also checks that the host stopped cleanly on SIGTERM and that its log holds no key block and
# neither key, that the host starts again after a kill that leaves host.lock behind, and that the image carries
# the license texts under /usr/share/licenses/holebridge. The script never prints a key and never runs the
# container with -t.
#
# Usage: packaging/docker/test.sh
# Needs a running Docker daemon. The container, volume and image it creates are removed on exit, also on failure.
set -eu

root="$(cd "$(dirname "$0")/../.." && pwd)"
stamp="$$"
version="0.0.0-docker-test"
image="holebridge-test:$stamp"
container="holebridge-test-$stamp"
volume="holebridge-test-$stamp"
# The throwaway container for the checks. Pinned by digest, like the base images in the Dockerfile.
helper="busybox:1.37@sha256:bdf57e528e45e4433820e045b29b4597825a1c9e38353532d90a01445013f82e"
# The image user, which owns the config directory (see the Dockerfile).
uid_gid="65532:65532"

cleanup() {
  status=$?
  docker rm -f "$container" >/dev/null 2>&1 || true
  docker rm -fv "$container-lic" >/dev/null 2>&1 || true
  docker volume rm "$volume" >/dev/null 2>&1 || true
  docker image rm "$image" >/dev/null 2>&1 || true
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  echo "test.sh: FAIL: $*" >&2
  exit 1
}

docker info >/dev/null 2>&1 || fail "the Docker daemon is not running (docker info failed)"

echo "test.sh: docker build"
docker build --build-arg "VERSION=$version" -f "$root/packaging/docker/Dockerfile" -t "$image" "$root"

user="$(docker image inspect -f '{{.Config.User}}' "$image")"
[ "$user" = "$uid_gid" ] || fail "image user is '$user', want $uid_gid"

size="$(docker image inspect -f '{{.Size}}' "$image")"
[ "$size" -lt 30000000 ] || fail "image is $size bytes, want under 30 MB"
echo "test.sh: ok image size $size bytes"

out="$(docker run --rm "$image" --version)"
[ "$out" = "holebridge $version" ] || fail "--version printed '$out', want 'holebridge $version'"
echo "test.sh: ok --version"

docker volume create "$volume" >/dev/null
docker run -d --name "$container" -v "$volume:/config" "$image" host >/dev/null
sleep 5
running="$(docker inspect -f '{{.State.Running}}' "$container")"
if [ "$running" != true ]; then
  docker logs "$container" >&2 2>&1 || true
  fail "the host stopped within 5 seconds"
fi
echo "test.sh: ok host running after 5 seconds"

docker stop -t 15 "$container" >/dev/null
exit_code="$(docker inspect -f '{{.State.ExitCode}}' "$container")"
[ "$exit_code" = 0 ] || fail "the host exited with code $exit_code on SIGTERM, want 0"
echo "test.sh: ok host stopped cleanly on SIGTERM"

# The log: the banner prints without the key block (stdout is not a terminal), and no key appears in it.
docker logs "$container" 2>&1 | grep -q '^Hosting ' || fail "the log has no Hosting line"
if docker logs "$container" 2>&1 | grep -q -e '^Key: ' -e 'holebridge\.app/k#'; then
  fail "the log holds a key block, which must print only to a terminal"
fi
# The keys are read inside the helper container, so they never reach this shell. Exit status 2 means a key was
# not found, which would make the check meaningless; exit status 1 means a key is in the log.
set +e
docker logs "$container" 2>&1 | docker run -i --rm -v "$volume:/config:ro" "$helper" sh -c '
  appkey="$(cat /config/app.key)"
  hostkey="$(sed -n "s/.*\"key\": *\"\([^\"]*\)\".*/\1/p" /config/host.json)"
  [ -n "$appkey" ] && [ -n "$hostkey" ] || exit 2
  grep -qF -e "$appkey" -e "$hostkey" && exit 1
  exit 0
'
key_check=$?
set -e
case "$key_check" in
  0) echo "test.sh: ok log holds no key" ;;
  1) fail "the log holds a key" ;;
  *) fail "could not read the keys to check the log (status $key_check)" ;;
esac

modes="$(docker run --rm -v "$volume:/config:ro" "$helper" stat -c '%a %u:%g %s %n' /config /config/app.key /config/host.json)"
printf '%s\n' "$modes" | grep -qx "700 $uid_gid [0-9]* /config" || fail "/config is not mode 0700 owned by $uid_gid: $modes"
printf '%s\n' "$modes" | grep -qx "600 $uid_gid 65 /config/app.key" || fail "app.key is not mode 0600, 65 bytes, owned by $uid_gid: $modes"
printf '%s\n' "$modes" | grep -qx "600 $uid_gid [0-9]* /config/host.json" || fail "host.json is not mode 0600 owned by $uid_gid: $modes"
echo "test.sh: ok /config 0700, app.key 0600 (65 bytes), host.json 0600"

# The license texts, the same tree the release archives carry. Distroless has no shell, so the tree is listed through
# a created container that never starts. -v removes the anonymous volume the image declares (VOLUME /config), which
# a plain docker rm would leave behind.
docker create --name "$container-lic" "$image" >/dev/null
licenses="$(docker cp "$container-lic:/usr/share/licenses/holebridge" - 2>/dev/null | tar -t 2>/dev/null)" || licenses=""
docker rm -fv "$container-lic" >/dev/null
has_entry() { printf '%s\n' "$licenses" | grep -qFx -- "$1" || fail "the image has no license file $1"; }
has_pattern() { printf '%s\n' "$licenses" | grep -qEx -- "$1" || fail "the image has no license file matching $1"; }
has_entry holebridge/licenses/go-stdlib/LICENSE
has_entry holebridge/licenses/go-stdlib/PATENTS
has_pattern 'holebridge/licenses/go/golang\.org/x/crypto@[^/]+/LICENSE'
has_pattern 'holebridge/licenses/go/golang\.org/x/sys@[^/]+/LICENSE'
has_pattern 'holebridge/licenses/go/filippo\.io/edwards25519@[^/]+/LICENSE'
has_entry holebridge/licenses/ports/libudx/NOTICE
has_entry holebridge/licenses/ports/@hyperswarm/secret-stream/LICENSE
ports="$(printf '%s\n' "$licenses" | grep -cE '^holebridge/licenses/ports/.+/LICENSE$' || true)"
[ "$ports" -eq 14 ] || fail "the image has $ports ported library licenses, want 14"
echo "test.sh: ok license texts"

# An unclean stop (a crash, an out-of-memory kill, a power cut) leaves host.lock behind. The host in a
# container always has the same process ID, so the lock names the process that starts next, and the host must
# start over it, or the restart policy loops forever.
docker start "$container" >/dev/null
sleep 3
docker kill "$container" >/dev/null
docker start "$container" >/dev/null
sleep 5
running="$(docker inspect -f '{{.State.Running}}' "$container")"
if [ "$running" != true ]; then
  docker logs "$container" >&2 2>&1 || true
  fail "the host did not start again over the host.lock that a kill left behind"
fi
echo "test.sh: ok the host starts again after a kill"

echo "test.sh: PASS"
