#!/bin/sh
# Self-test for collect-licenses.sh --vendored, which the Docker image build runs. The collected tree must hold the
# same license texts that the release archives carry (the entries that release-build_test.sh checks), and every
# ported library's text must be byte-identical to its vendored copy in packaging/licenses/. It must pass on the real
# tree, and it fails naming the entry that is missing.
set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

out="$tmp/out"
mkdir -p "$out"
if ! "$root/scripts/collect-licenses.sh" --vendored "$out" > "$tmp/log" 2>&1; then
	cat "$tmp/log" >&2
	fail "collect-licenses.sh --vendored exited non-zero"
fi

listing="$(cd "$out" && find licenses -type f | sort)"

check_entry() {
	printf '%s\n' "$listing" | grep -qFx -- "$1" || fail "the collected tree has no $1"
}

check_pattern() {
	printf '%s\n' "$listing" | grep -qEx -- "$1" || fail "the collected tree has no file matching $1"
}

check_entry licenses/go-stdlib/LICENSE
check_entry licenses/go-stdlib/PATENTS
check_pattern 'licenses/go/filippo\.io/edwards25519@[^/]+/LICENSE'
check_pattern 'licenses/go/golang\.org/x/crypto@[^/]+/LICENSE'
check_pattern 'licenses/go/golang\.org/x/sys@[^/]+/LICENSE'
check_entry licenses/ports/libudx/NOTICE
check_entry licenses/ports/@hyperswarm/secret-stream/LICENSE

ports="$(printf '%s\n' "$listing" | grep -cE '^licenses/ports/.+/LICENSE$' || true)"
[ "$ports" -eq 14 ] || fail "the collected tree has $ports licenses/ports/*/LICENSE files, want 14"

# Each ported text is a byte-for-byte copy of its vendored file.
for rel in $(printf '%s\n' "$listing" | grep -E '^licenses/ports/.+/LICENSE$'); do
	lib="${rel#licenses/ports/}"
	lib="${lib%/LICENSE}"
	cmp -s "$out/$rel" "$root/packaging/licenses/$lib/LICENSE" \
		|| fail "$rel is not byte-identical to packaging/licenses/$lib/LICENSE"
done

echo "ok: collect-licenses.sh --vendored collects every license text and copies each port byte for byte"
