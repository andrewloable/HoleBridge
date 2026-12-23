#!/bin/sh
# Self-test for scripts/image-tags.sh: the references printed for a release and a pre-release, and the exit codes for a
# bad tag (1) and bad arguments (2).
#
# Usage: scripts/image-tags_test.sh
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/scripts/image-tags.sh"
image="ghcr.io/andrewloable/holebridge"
nl='
'

fail() {
  echo "image-tags_test: FAIL: $*" >&2
  exit 1
}

# expect_tags <expected output> <args...>: the script must exit 0 and print exactly the expected lines.
expect_tags() {
  want="$1"
  shift
  got="$("$script" "$@")" || fail "'$*' exited $?"
  [ "$got" = "$want" ] || fail "'$*' printed '$got', want '$want'"
}

# expect_exit <code> <message prefix or empty> <args...>: the script must exit with code, print nothing on stdout, and
# start its stderr with the prefix.
expect_exit() {
  code="$1"
  prefix="$2"
  shift 2
  set +e
  out="$("$script" "$@" 2>/dev/null)"
  status=$?
  err="$("$script" "$@" 2>&1 >/dev/null)"
  set -e
  [ "$status" -eq "$code" ] || fail "'$*' exited $status, want $code"
  [ -z "$out" ] || fail "'$*' printed '$out' on stdout"
  case "$err" in
    "$prefix"*) ;;
    *) fail "'$*' wrote '$err' on stderr, want it to start with '$prefix'" ;;
  esac
}

expect_tags "$image:1.2.3$nl$image:latest" v1.2.3 false
expect_tags "$image:1.2.3-rc.1" v1.2.3-rc.1 true
expect_tags "$image:1.2.3-rc.1$nl$image:latest" v1.2.3-rc.1 false

for tag in v01.2.3 v1.2 1.2.3 'v1.2.3;rm' v1.2.3- ''; do
  expect_exit 1 "image-tags: tag '" "$tag" false
done

expect_exit 2 "usage:" v1.2.3 maybe
expect_exit 2 "usage:"
expect_exit 2 "usage:" v1.2.3 false extra

echo "image-tags_test: ok"
