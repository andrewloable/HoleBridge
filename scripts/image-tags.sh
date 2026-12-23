#!/usr/bin/env bash
# Prints the host image references a release publishes, one per line: the version tag always, and :latest only for a
# release that is not a pre-release. The release workflow's image job passes the release tag and the release's
# prerelease flag. The tag must be v<major>.<minor>.<patch>, with an optional -suffix, as the build job checks.
#
# Usage: scripts/image-tags.sh <tag> <prerelease>    where <prerelease> is true or false
set -eu

image="ghcr.io/andrewloable/holebridge"

if [ "$#" -ne 2 ] || { [ "$2" != true ] && [ "$2" != false ]; }; then
  echo "usage: scripts/image-tags.sh <tag> <true|false>" >&2
  exit 2
fi
tag="$1"
if ! [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "image-tags: tag '$tag' is not v<major>.<minor>.<patch>, with an optional -suffix" >&2
  exit 1
fi
echo "$image:${tag#v}"
if [ "$2" = false ]; then
  echo "$image:latest"
fi
