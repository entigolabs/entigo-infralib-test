#!/usr/bin/env bash
# Test of tag-images.sh against a throwaway local registry. Needs docker and
# jq; oras is taken from its image. Run from anywhere: scripts/oci/tag-images_test.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORAS_IMAGE=ghcr.io/oras-project/oras:v1.3.0
work=$(mktemp -d)
registry=$(docker run -d --rm -p 127.0.0.1::5000 registry:2)
trap 'docker rm -f "$registry" >/dev/null; rm -rf "$work"' EXIT
c=$(docker create "$ORAS_IMAGE"); docker cp "$c:/bin/oras" "$work/oras" >/dev/null; docker rm "$c" >/dev/null
export PATH="$work:$PATH" RETRY_ATTEMPTS=1
reg="localhost:$(docker port "$registry" 5000/tcp | head -n1 | cut -d: -f2)"
until oras repo ls "$reg" >/dev/null 2>&1; do sleep 0.2; done

# Two different artifacts, a and b, in two repositories.
push() { echo "$2" > "$work/f"; (cd "$work" && oras push "$reg/$1:seed-$2" f 2>/dev/null | grep -oE 'sha256:[0-9a-f]{64}' | tail -n1); }
a1=$(push one a); b1=$(push one b); a2=$(push two a)
images() { jq -nc --arg t "$1" --arg r1 "$reg/one" --arg d1 "$2" --arg r2 "$reg/two" --arg d2 "$3" \
  '[{name: "x", tag: $t, registries: {first: {repository: $r1, digest: $d1}, second: {repository: $r2, digest: $d2}}}]'; }
resolve() { oras resolve "$1" 2>/dev/null || echo missing; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# Missing tags are created in every registry.
images v1 "$a1" "$a2" | "$HERE/tag-images.sh" >/dev/null
[ "$(resolve "$reg/one:v1")" = "$a1" ] && [ "$(resolve "$reg/two:v1")" = "$a2" ] || fail "v1 was not created"

# A second run changes nothing and succeeds.
out=$(images v1 "$a1" "$a2" | "$HERE/tag-images.sh")
grep -q "one:v1 is $a1" <<<"$out" || fail "the re-run did not report the existing tag"

# A tag with another digest is an error, the tag is not moved, and no other
# tag of that run is created.
if images v1 "$b1" "$a2" | "$HERE/tag-images.sh" >/dev/null 2>&1; then fail "a moved tag was accepted"; fi
[ "$(resolve "$reg/one:v1")" = "$a1" ] || fail "v1 was moved"
if jq -nc --arg r1 "$reg/one" --arg b "$b1" --arg r2 "$reg/two" --arg a "$a2" \
  '[{name: "x", tag: "v1", registries: {first: {repository: $r1, digest: $b}}}, {name: "y", tag: "v2", registries: {second: {repository: $r2, digest: $a}}}]' \
  | "$HERE/tag-images.sh" >/dev/null 2>&1; then fail "a moved tag was accepted"; fi
[ "$(resolve "$reg/two:v2")" = missing ] || fail "v2 was created although the run had an error"

# A registry that cannot be asked is an error, not a missing tag.
if images v3 "$a1" "$a2" | sed "s#$reg/two#localhost:1/two#" | "$HERE/tag-images.sh" >/dev/null 2>&1; then fail "an unreachable registry was accepted"; fi
[ "$(resolve "$reg/one:v3")" = missing ] || fail "v3 was created although a registry was unreachable"

# No images, nothing to do.
echo '[]' | "$HERE/tag-images.sh"
echo "tag-images.sh: ok"
