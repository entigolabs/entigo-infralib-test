#!/usr/bin/env bash
# Publish a module repository's charts and OpenTofu modules as OCI packages,
# with an SBOM attached to each, plus a signed index of everything. Adapted
# from entigo-infralib's release workflow; the layout is what the agent
# consumes as an oci:// source:
#
#   <registry>/k8s/<chart>:<version>            Helm chart
#   <registry>/<type>/<module>:<version>        OpenTofu module (zip)
#   <registry>/index:<version>                  zip of the released tree, manifest.json, SBOM
#
# Environment:
#   REGISTRIES   comma separated registry paths; the first is pushed to, the
#                rest receive byte-identical copies (oras cp)
#   VERSION      bare semver of the release
#   SUPPLIER     organisation for the SBOMs
#   SBOM_TOOL_VERSION  optional framework version (vX.Y.Z) the SBOMs name their
#                generator with; the oci-publish action and test.sh publish set it
#   OUT          directory for manifest.json and the index zip (release assets)
#   OCI_IMAGES   optional JSON array of the container images that belong to
#                the release, written to manifest.json as "images" so that the
#                signed index pins them by digest the way it pins the
#                packages. Every image gets its tag (tag-images.sh) and
#                its cosign signature before the index is published, so a
#                release whose images cannot be tagged and signed
#                publishes no index. The script pushes no image; the
#                caller does:
#                  [{"name": "<image>", "registries": {"<label>": {
#                     "repository": "<registry>/<image>", "digest": "sha256:...",
#                     "sbom": {"linux/amd64": "sha256:...", ...}}}}]
#                sbom is optional. An entry without a tag gets v<VERSION>.
#   OCI_SIGN_IDENTITY  optional regexp of the certificate identity this run
#                signs with (module-release.yaml sets its own). With it an
#                image that identity already signed for this repository is
#                not signed again, and a new signature is verified.
#   OCI_SIGN     "false" skips the cosign signatures of the index and of the
#                images: keyless
#                signing needs an OIDC token (GitHub Actions provides one, a
#                GitLab job can through id_tokens as SIGSTORE_ID_TOKEN) and
#                a way to Sigstore's services
# Needs helm, oras, cosign (unless OCI_SIGN=false), python3, jq, yq, zip and
# rsync; login.sh next to this script does the registry logins, those of the
# images' registries included.
set -euo pipefail
cd "${GITHUB_WORKSPACE:-.}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=retry.sh
source "$HERE/retry.sh"

IFS=, read -r -a ALL <<<"${REGISTRIES}"
PRIMARY="${ALL[0]%/}"
MIRRORS=("${ALL[@]:1}")
export SBOM_REGISTRY="$PRIMARY" SBOM_SUPPLIER="${SUPPLIER:-Entigolabs}" SBOM_TOOL_VERSION="${SBOM_TOOL_VERSION:-}"
WORK=$(mktemp -d)
mkdir -p "$WORK/entries" "$WORK/charts" "$OUT"

# Checked before anything is pushed: a malformed list must not surface after
# every package is already published.
IMAGES_JSON=$(jq -c --arg tag "v$VERSION" '
  def digest: type == "string" and test("^sha256:[0-9a-f]{64}$");
  if type != "array" then error("not an array") else . end
  | map(
      if (.name | type) != "string" or (.name | length) == 0 then error("an image has no name") else . end
      | if (.registries | type) != "object" or (.registries | length) == 0 then error("image \(.name) has no registries") else . end
      | if all(.registries[]; (.repository | type) == "string" and (.digest | digest)
                              and ((.sbom // {}) | type == "object" and all(.[]; digest)))
        then . else error("image \(.name): every registry needs a repository and sha256 digests") end
      | {name, tag: (.tag // $tag), registries: (.registries | map_values({repository, digest} + (if .sbom then {sbom} else {} end)))}
    )' <<<"${OCI_IMAGES:-[]}") || { echo "ERROR: OCI_IMAGES is not a valid image list" >&2; exit 1; }

# label HOST -> short name used as key in manifest.json (ghcr, ecr, or the host)
label() {
  case "${1%%/*}" in
    ghcr.io) echo ghcr ;;
    public.ecr.aws) echo ecr ;;
    *) echo "${1%%/*}" ;;
  esac
}

# record NAME TYPE PKG_DIGEST SBOM_DIGEST: one manifest entry with every registry.
record() {
  local name=$1 type=$2 pkg=$3 sbom=$4 regs='{}' r
  for r in "$PRIMARY" "${MIRRORS[@]}"; do
    regs=$(jq -c --arg k "$(label "$r")" --arg repo "$r/$type/$name" --arg pkg "$pkg" --arg sbom "$sbom" \
      '. + {($k): {repository: $repo, package: $pkg, sbom: $sbom}}' <<<"$regs")
  done
  jq -nc --arg name "$name" --arg type "$type" --arg tag "$VERSION" --argjson regs "$regs" \
    '{name: $name, type: $type, tag: $tag, registries: $regs}' > "$WORK/entries/${type}__${name}.json"
}

# mirror REF: copy a tag (with referrers) from the primary to every mirror.
mirror() {
  local ref=$1 m
  for m in "${MIRRORS[@]}"; do
    retry oras cp -r --no-tty "$PRIMARY/$ref" "$m/$ref" >/dev/null
  done
}

publish_chart() {
  set -euo pipefail
  local dir=$1 name; name=$(basename "$dir")
  [ -f "$dir/Chart.yaml" ] || return 0
  trap 'rc=$?; echo "ERROR: k8s/'"$name"' failed (exit ${rc}) in: ${BASH_COMMAND}" >&2' ERR
  echo "Publishing k8s/$name"
  # SBOM first, while test/ (static values) still exists; then package without it.
  python3 "$HERE/sbom.py" helm "$dir" "$name" "$VERSION" > "$WORK/$name-sbom.spdx.json"
  rm -rf "$dir/test" "$dir/test.sh"
  helm package "$dir" --version "$VERSION" --destination "$WORK/charts" >/dev/null
  local log="$WORK/$name-push.log" digest sbom
  if ! retry helm push "$WORK/charts/$name-$VERSION.tgz" "oci://$PRIMARY/k8s" > "$log" 2>&1; then
    sed "s/^/  [$name] /" "$log" >&2; return 1
  fi
  grep '^WARN' "$log" >&2 || true
  digest=$(awk '/Digest:/ {print $2}' "$log" | tail -n1)
  [ -n "$digest" ] || { echo "ERROR: no digest for k8s/$name:" >&2; sed "s/^/  [$name] /" "$log" >&2; return 1; }
  # From inside $WORK: the path given here becomes the file's name in the
  # registry, and oras pull refuses an absolute one.
  sbom=$(cd "$WORK" && retry oras attach --artifact-type application/vnd.syft.sbom \
    --format go-template --template '{{.digest}}' "$PRIMARY/k8s/$name:$VERSION" "$name-sbom.spdx.json:application/spdx+json")
  [ -n "$sbom" ] || { echo "ERROR: failed to attach SBOM for k8s/$name" >&2; return 1; }
  mirror "k8s/$name:$VERSION"
  record "$name" k8s "$digest" "$sbom"
  echo "Published  k8s/$name ($digest)"
}

# The time every file of a module package and the package itself carry, so
# that the package depends on nothing but the module's content.
EPOCH_TOUCH=198001010000.00
EPOCH_CREATED=1980-01-01T00:00:00Z

# An OpenTofu module's package is built reproducibly: a module that did not
# change between two releases gets the digest it had, and the new release
# only adds its tag to it, the way an unchanged image is re-tagged. A digest
# that changes then means the module changed. What a zip takes from the
# checkout rather than from the content is fixed for that: the order of the
# entries (sorted), their times (EPOCH), their permissions (only the
# executable bit, the one git tracks, survives; the rest is the umask of
# whoever checked out) and the owner (-X). oras adds the creation time and
# the path of the file it was given to the manifest, so both are fixed too.
# Helm charts carry the release version in Chart.yaml and are new every time.
publish_module() {
  set -euo pipefail
  local dir=$1 type name; type=$(basename "$(dirname "$dir")"); name=$(basename "$dir")
  [ -f "$dir/main.tf" ] || return 0
  trap 'rc=$?; echo "ERROR: '"$type/$name"' failed (exit ${rc}) in: ${BASH_COMMAND}" >&2' ERR
  echo "Publishing $type/$name"
  rm -rf "$dir/test" "$dir/test.sh"
  local pkg="$WORK/pkg/$type/$name" digest sbom
  mkdir -p "$pkg/tree"
  # Packaged from a copy: permissions and times can only be set on files the
  # publishing user owns, and a checkout mounted into a container, or made by
  # another container of a CI job, belongs to somebody else. -L stores what a
  # symlink points at, as zip does.
  cp -RL "$dir/." "$pkg/tree/"
  (
    cd "$pkg/tree"
    chmod -R u=rwX,go=rX .
    find . -exec env TZ=UTC touch -t "$EPOCH_TOUCH" {} +
    find . -mindepth 1 | LC_ALL=C sort | TZ=UTC zip -X -q "$pkg/$name.zip" -@
  )
  # Pushed from its own directory under a name without the version: the file
  # name given to oras is the layer's title.
  digest=$(cd "$pkg" && retry oras push --artifact-type=application/vnd.opentofu.modulepkg \
    --annotation "org.opencontainers.image.created=$EPOCH_CREATED" \
    --format go-template --template '{{.digest}}' "$PRIMARY/$type/$name:$VERSION" "$name.zip:archive/zip")
  [ -n "$digest" ] || { echo "ERROR: no digest for $type/$name" >&2; return 1; }
  # A package that an earlier release already published has its SBOM, which
  # names the release the content first appeared in. Attaching another one on
  # every release would only pile them up on the same digest.
  sbom=$(retry oras discover --artifact-type application/vnd.syft.sbom --format json "$PRIMARY/$type/$name@$digest" \
    | jq -r '[(.referrers // .manifests // [])[].digest] | sort | first // ""')
  if [ -n "$sbom" ]; then
    echo "Unchanged  $type/$name, tagged $VERSION"
    # The index SBOM references this file by its checksum.
    retry oras blob fetch --output "$WORK/$type-$name-sbom.spdx.json" \
      "$PRIMARY/$type/$name@$(retry oras manifest fetch "$PRIMARY/$type/$name@$sbom" | jq -r '.layers[0].digest')"
  else
    python3 "$HERE/sbom.py" tofu "$dir" "$name" "$VERSION" "$type" > "$WORK/$type-$name-sbom.spdx.json"
    sbom=$(cd "$WORK" && retry oras attach --artifact-type application/vnd.syft.sbom \
      --format go-template --template '{{.digest}}' "$PRIMARY/$type/$name:$VERSION" "$type-$name-sbom.spdx.json:application/spdx+json")
    [ -n "$sbom" ] || { echo "ERROR: failed to attach SBOM for $type/$name" >&2; return 1; }
  fi
  mirror "$type/$name:$VERSION"
  record "$name" "$type" "$digest" "$sbom"
  echo "Published  $type/$name ($digest)"
}

export -f publish_chart publish_module record mirror label retry
export PRIMARY VERSION WORK HERE EPOCH_TOUCH EPOCH_CREATED
export MIRRORS_STR="${MIRRORS[*]:-}"
# Arrays do not export; workers rebuild MIRRORS from the string.
worker() { IFS=' ' read -r -a MIRRORS <<<"$MIRRORS_STR"; export MIRRORS; "$@"; }
export -f worker

# Charts, then modules, up to 6 at a time. xargs only says "123" on failure,
# so the missing-entry check below names what did not get published.
charts=(modules/k8s/*/); modules=()
for d in modules/*/; do [ "$(basename "$d")" = k8s ] || modules+=("$d"*/); done
rc=0
{ printf '%s\n' "${charts[@]}" | xargs -P 6 -I{} bash -c 'worker publish_chart "$@"' _ {}; } || rc=$?
{ printf '%s\n' "${modules[@]}" | xargs -P 6 -I{} bash -c 'worker publish_module "$@"' _ {}; } || rc=$?

expected=0; missing=""
for d in "${charts[@]}"; do [ -f "$d/Chart.yaml" ] && { expected=$((expected+1)); [ -f "$WORK/entries/k8s__$(basename "$d").json" ] || missing="$missing  k8s/$(basename "$d")"$'\n'; }; done
for d in "${modules[@]}"; do [ -f "$d/main.tf" ] && { expected=$((expected+1)); t=$(basename "$(dirname "$d")"); [ -f "$WORK/entries/${t}__$(basename "$d").json" ] || missing="$missing  $t/$(basename "$d")"$'\n'; }; done
if [ "$rc" -ne 0 ] || [ -n "$missing" ]; then
  echo "ERROR: publishing failed (xargs exit $rc). Without a published package:" >&2
  printf '%s' "${missing:-  (none missing, a worker failed after recording its entry)}" >&2
  exit 1
fi
cat "$WORK"/entries/*.json > "$WORK/entries.jsonl"
echo "Published $expected packages to $PRIMARY${MIRRORS[*]:+ and mirrored to ${MIRRORS[*]}}"

# Every mirror must resolve every tag to the recorded digest before the index is built.
for m in "${MIRRORS[@]}"; do
  fail=0
  while read -r entry; do
    repo=$(jq -r --arg k "$(label "$m")" '.registries[$k].repository' <<<"$entry")
    pkg=$(jq -r --arg k "$(label "$m")" '.registries[$k].package' <<<"$entry")
    got=$(oras resolve "$repo:$VERSION" 2>&1 | grep -oE 'sha256:[0-9a-f]{64}' | head -n1 || true)
    [ "$got" = "$pkg" ] || { echo "ERROR: $repo:$VERSION -> '${got:-<missing>}', expected '$pkg'" >&2; fail=1; }
  done < "$WORK/entries.jsonl"
  [ "$fail" -eq 0 ] || exit 1
  echo "Verified $expected packages in $m"
done

# The images are tagged and signed before there is an index: without them no
# index is published.
"$HERE/tag-images.sh" <<<"$IMAGES_JSON"
sign() { [ "${OCI_SIGN:-true}" = false ] || retry cosign sign --yes "$@"; }
# An image keeps its digest over many releases and cosign refuses to verify
# an artifact with too many signatures, so one that this identity already
# signed is left alone. Without OCI_SIGN_IDENTITY that cannot be told.
image_signed() {
  [ -n "${OCI_SIGN_IDENTITY:-}" ] && cosign verify --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    --certificate-identity-regexp "$OCI_SIGN_IDENTITY" ${GITHUB_REPOSITORY:+--certificate-github-workflow-repository "$GITHUB_REPOSITORY"} "$1" >/dev/null 2>&1
}
signed=()
if [ "${OCI_SIGN:-true}" != false ]; then
  while read -r ref; do
    if image_signed "$ref"; then echo "$ref is signed"; else sign "$ref"; signed+=("$ref"); fi
  done < <(jq -r '.[].registries[] | "\(.repository)@\(.digest)"' <<<"$IMAGES_JSON" | sort -u)
fi
# Checked after all of them are pushed, and retried: a registry does not
# always serve a signature it was just pushed, ECR Public in particular.
if [ -n "${OCI_SIGN_IDENTITY:-}" ]; then
  for ref in "${signed[@]}"; do
    retry image_signed "$ref" || { echo "ERROR: the signature of $ref does not verify" >&2; exit 1; }
  done
fi

# Index: the released tree (no charts/, tests, READMEs), manifest.json and an SBOM, signed.
stage=$(mktemp -d)
tree=(modules); [ -d providers ] && tree+=(providers)
rsync -a --exclude 'charts/' --exclude 'test/' --exclude 'test.sh' --exclude 'README.md' "${tree[@]}" "$stage/"
# "images" is there only when the release has images, so a repository without
# them publishes the manifest it always did.
jq -s --arg version "$VERSION" --argjson images "$IMAGES_JSON" \
  '{version: $version, modules: .} + (if ($images | length) > 0 then {images: $images} else {} end)' \
  "$WORK/entries.jsonl" > "$stage/manifest.json"
SBOM_IMAGES="$IMAGES_JSON" python3 "$HERE/sbom.py" agent "$WORK/entries.jsonl" "$VERSION" "$WORK" > "$stage/index-sbom.spdx.json"
cp "$stage/manifest.json" "$OUT/manifest.json"
( cd "$stage" && zip -r "index-$VERSION.zip" "${tree[@]}" manifest.json index-sbom.spdx.json >/dev/null )
cp "$stage/index-$VERSION.zip" "$OUT/"
cd "$stage"
digest=$(retry oras push --artifact-type=application/vnd.entigo.agentpkg --format go-template --template '{{.digest}}' \
  "$PRIMARY/index:$VERSION" "index-$VERSION.zip:archive/zip")
[ -n "$digest" ] || { echo "ERROR: no index digest" >&2; exit 1; }
sign "$PRIMARY/index@$digest"
sbom=$(retry oras attach --artifact-type application/vnd.syft.sbom --format go-template --template '{{.digest}}' \
  "$PRIMARY/index:$VERSION" index-sbom.spdx.json:application/spdx+json)
sign "$PRIMARY/index@$sbom"
for m in "${MIRRORS[@]}"; do
  retry oras cp -r --no-tty "$PRIMARY/index:$VERSION" "$m/index:$VERSION" >/dev/null
  # Copy the signatures instead of re-signing, so the mirror is byte-identical.
  if [ "${OCI_SIGN:-true}" != false ]; then
    retry oras cp "$PRIMARY/index:sha256-${digest#sha256:}.sig" "$m/index:sha256-${digest#sha256:}.sig"
    retry oras cp "$PRIMARY/index:sha256-${sbom#sha256:}.sig" "$m/index:sha256-${sbom#sha256:}.sig"
  fi
done

cat <<SUMMARY

Package index published: $PRIMARY/index:$VERSION ($digest)
Agent source:            oci://$PRIMARY${MIRRORS[*]:+ (mirrors: ${MIRRORS[*]})}

  oras pull $PRIMARY/index:$VERSION -o index-out && unzip index-out/index-$VERSION.zip -d index-$VERSION
  cat index-$VERSION/manifest.json      # every package with its digest

  cosign verify --certificate-oidc-issuer https://token.actions.githubusercontent.com \\
    --certificate-identity-regexp '^https://github\\.com/${GITHUB_REPOSITORY:-<org>/<repo>}/' \\
    $PRIMARY/index@$digest
SUMMARY
echo "index_digest=$digest" >> "${GITHUB_OUTPUT:-/dev/null}"
