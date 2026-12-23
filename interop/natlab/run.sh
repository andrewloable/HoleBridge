#!/usr/bin/env bash
# The NAT lab: a home server behind carrier NAT and a client at home or away, in one Docker container (see lab.js).
#
# Usage: interop/natlab/run.sh [scenario...]     (for example: interop/natlab/run.sh L3 L4; default: all)
# Needs: go and a running Docker that allows privileged containers (the lab makes network namespaces).
# HOLEBRIDGE_LAB_KEEP=1 prints the logs of every program when the run ends.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
image="holebridge-natlab"
name="holebridge-natlab-$$"
context="$(mktemp -d "${TMPDIR:-/tmp}/hbn.XXXXXX")"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$context"' EXIT

arch="$(docker version --format '{{.Server.Arch}}')"
mkdir -p "$context/app/engine" "$context/interop" "$context/spec"
(cd "$root" && CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -o "$context/holebridge" ./cmd/holebridge)
cp "$root"/app/engine/package.json "$root"/app/engine/package-lock.json "$root"/app/engine/index.js "$context/app/engine/"
cp -R "$root/app/engine/lib" "$context/app/engine/lib"
cp -R "$root/interop/engine" "$root/interop/natlab" "$context/interop/"
cp -R "$root/spec/vectors" "$context/spec/vectors"

docker build -q -t "$image" -f "$root/interop/natlab/Dockerfile" "$context" >/dev/null
status=0
docker run --privileged --name "$name" "$image" "$@" || status=$?
if [ "${HOLEBRIDGE_LAB_KEEP:-}" = 1 ]; then
  docker cp -q "$name:/work" "$context/work"
  tail -n 40 "$context"/work/*.log
fi
exit "$status"
