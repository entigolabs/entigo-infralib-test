#!/usr/bin/env bash
# Gives the container images of a release their tag. Reads the image list of
# manifest.json ("images", as publish.sh normalises OCI_IMAGES) on stdin and
# makes <repository>:<tag> resolve to the listed digest in every registry.
#
# publish.sh runs it before the index is built: consumers learn about a
# release from the index and then pull its images by tag, so an index whose
# images have no tag breaks their updates, while a tag without an index is
# seen by nobody.
#
# A tag the registry does not have is created. One that already resolves to
# the digest is left alone, so a re-run is harmless. One that resolves to
# another digest is an error: a version tag is never moved. Every image is
# checked before the first tag is created.
# Needs oras, logged in to the images' registries (login.sh), and jq.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=retry.sh
source "$HERE/retry.sh"

todo=() fail=0
while read -r repo tag digest; do
  if out=$(oras resolve "$repo:$tag" 2>&1); then
    got=$(grep -oE 'sha256:[0-9a-f]{64}' <<<"$out" | head -n1 || true)
    if [ "$got" = "$digest" ]; then
      echo "$repo:$tag is $digest"
    else
      echo "ERROR: $repo:$tag is ${got:-unreadable}, the release says $digest; a version tag is never moved" >&2; fail=1
    fi
  # Only a tag the registry says it does not have is created: after any
  # other failure it may exist with another digest.
  elif grep -qiE 'not found|manifest unknown' <<<"$out"; then
    todo+=("$repo $tag $digest")
  else
    echo "ERROR: cannot resolve $repo:$tag: $out" >&2; fail=1
  fi
done < <(jq -r '.[] | .tag as $t | .registries[] | "\(.repository) \($t) \(.digest)"')
[ "$fail" -eq 0 ] || exit 1

for entry in "${todo[@]}"; do
  read -r repo tag digest <<<"$entry"
  retry oras tag "$repo@$digest" "$tag" >/dev/null
  echo "Tagged $repo@$digest as $tag"
done
