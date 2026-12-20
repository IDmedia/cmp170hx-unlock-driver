#!/bin/bash
# Works out what is missing on the GitHub releases and writes the child pipeline that builds it.
#   wanted  = every Unraid kernel >= min_kernel with an ich777 kernel tree
#             x every cmpunlocker tag in versions.json
#             x the newest drivers_per_tag drivers that tag supports (its driver/VERSION) and that have a
#               stock unraid-nvidia-driver package on any kernel (the userspace source)
#             x every profile
#   missing = wanted minus what the kernel's manifest already lists at the current build: manifest.json, or with
#             versions.json "channel": "testing" manifest-testing.json (see publish.sh)
# With channel stable, a missing package that manifest-testing.json lists at the current build is promoted
# (publish.sh --promote), not rebuilt.
# FORCE_KVER=<kver> rebuilds everything for that one kernel.
# Usage: ci/discover.sh <child-pipeline.yml>      Needs: gh (GH_TOKEN, GH_REPO), jq, curl.
set -euo pipefail
YML="${1:?output file}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
# GitHub hands out the odd 503: retry those (curl's --retry skips 404, so absent files fail at once)
RETRY=(--retry 5 --retry-delay 15)
MIN_KTREE_BYTES=$((50 * 1024 * 1024))   # smaller linux-<kver>.tar.xz assets hold no pre-compiled tree

MIN="$(jq -r .min_kernel versions.json)"
PER_TAG="$(jq -r .drivers_per_tag versions.json)"
mapfile -t REFS < <(jq -r '.cmpunlocker[]' versions.json)
mapfile -t PROFILES < <(jq -r '.profiles[]' versions.json)
BUILD="$(jq -r '.build // 1' versions.json)"   # a listed package of an older build counts as missing
CHANNEL="$(jq -r '.channel // "stable"' versions.json)"
[[ "$CHANNEL" =~ ^(stable|testing)$ ]] || { echo "ERROR: versions.json channel must be stable or testing" >&2; exit 1; }
STOCK="$(gh api --paginate repos/unraid/unraid-nvidia-driver/releases --jq '.[].assets[].name')"

# "<driver> <ref>" pairs we build
: > "$WORK/pairs"
for ref in "${REFS[@]}"; do
  for drv in $(curl -fsSL "${RETRY[@]}" "https://raw.githubusercontent.com/amoghmunikote/cmpunlocker/refs/tags/$ref/driver/VERSION" \
               | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -rV); do
    if ! grep -qE "^nvidia-${drv//./\\.}-.*-Unraid-1\.txz$" <<<"$STOCK"; then
      echo "notice: driver $drv (cmpunlocker $ref) has no stock unraid-nvidia-driver package anywhere, skipped" >&2
    elif [ "$(grep -c " $ref\$" "$WORK/pairs")" -lt "$PER_TAG" ]; then
      echo "$drv $ref" >> "$WORK/pairs"
    fi
  done
done

if [ -n "${FORCE_KVER:-}" ]; then
  KERNELS="$FORCE_KVER"
else
  KERNELS="$(gh api --paginate repos/ich777/unraid_kernel/releases --jq '.[].tag_name' \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+-Unraid$' || true)"
fi

: > "$WORK/userspace"
: > "$WORK/listed"
: > "$WORK/building"
: > "$WORK/jobs"
for kver in $KERNELS; do
  [ "$(printf '%s\n%s\n' "$MIN" "${kver%%-*}" | sort -V | head -1)" = "$MIN" ] || continue
  have_s=""; have_t=""; has_t=0
  # published manifests only, as the plugin sees them (gh would also find drafts).
  # Only a 404 means "nothing built yet": on any other error we would queue a rebuild of everything.
  if [ -z "${FORCE_KVER:-}" ]; then
    for mf in manifest.json manifest-testing.json; do
      code="$(curl -sSL "${RETRY[@]}" -o "$WORK/$mf" -w '%{http_code}' \
        "https://github.com/$GH_REPO/releases/download/$kver/$mf")"
      case "$code" in
        200) list="$(jq -r '.packages[] | "\(.driver) \(.cmpunlocker) \(.profile) \(.build // 1)"' "$WORK/$mf")"
             jq -r '.packages[].driver' "$WORK/$mf" >> "$WORK/listed"
             if [ "$mf" = manifest.json ]; then have_s="$list"; cp "$WORK/$mf" "$WORK/m-$kver.json"
             else have_t="$list"; has_t=1; cp "$WORK/$mf" "$WORK/t-$kver.json"; fi ;;
        404) ;;
        *) echo "ERROR: fetching $kver/$mf: HTTP $code" >&2; exit 1 ;;
      esac
    done
  fi
  have="$have_s"; if [ "$CHANNEL" = testing ] && [ "$has_t" = 1 ]; then have="$have_t"; fi
  builds=""; promote=0
  while read -r drv ref; do
    for profile in "${PROFILES[@]}"; do
      grep -qxF "$drv $ref $profile $BUILD" <<<"$have" && continue
      if [ "$CHANNEL" = stable ] && grep -qxF "$drv $ref $profile $BUILD" <<<"$have_t"; then promote=1; continue; fi
      builds+="      KVER=$kver DRV=$drv CMPUNLOCKER_REF=$ref PROFILE=$profile BUILD=$BUILD bash ci/build.sh && ok=\$((ok+1)) || failed=\$((failed+1))"$'\n'
      echo "$drv" >> "$WORK/userspace"
    done
  done < "$WORK/pairs"
  if [ -z "$builds" ]; then
    if [ "$promote" = 1 ]; then
      echo "$kver: build $BUILD to be promoted from manifest-testing.json to manifest.json" >&2
      echo "$kver" >> "$WORK/building"
      printf '\npublish:%s:\n  extends: .gh\n  stage: publish\n  script:\n    - bash ci/publish.sh %s --promote\n' "$kver" "$kver" >> "$WORK/jobs"
    fi
    continue
  fi
  rel="$(gh release view "$kver" --repo ich777/unraid_kernel --json body,assets || true)"
  gcc="$(jq -r '.body // ""' <<<"$rel" | grep -oE 'gcc_[0-9.]+' || true)"; gcc="${gcc%%$'\n'*}"
  if [ -z "$gcc" ]; then
    echo "warning: $kver: no gcc version in the ich777/unraid_kernel release body, skipped" >&2
    continue
  fi
  # A pre-compiled tree is ~300 MB. ich777 has published one with only the Unraid sources and patches
  # (6.18.68, ~1 MB), which build.sh cannot use: skip such a kernel until the asset is replaced.
  size="$(jq -r --arg f "linux-$kver.tar.xz" '[(.assets // [])[] | select(.name == $f) | .size][0] // 0' <<<"$rel")"
  if [ "$size" -lt "$MIN_KTREE_BYTES" ]; then
    echo "warning: $kver: linux-$kver.tar.xz is $size bytes, too small for a pre-compiled kernel tree, skipped" >&2
    continue
  fi
  echo "$kver: $(grep -c . <<<"$builds") package(s) to build with $gcc" >&2
  echo "$kver" >> "$WORK/building"
  cat >> "$WORK/jobs" <<EOF

build:$kver:
  stage: build
  image:
    name: ghcr.io/ich777/unraid_kernel:$gcc
    entrypoint: [""]    # the image's own entrypoint starts sshd and waits forever; ci/build.sh fetches the tree
  script:
    - |
      ok=0 failed=0
$builds      echo "built \$ok, failed \$failed"
      [ "\$ok" -gt 0 ] || exit 1
      [ "\$failed" = 0 ] || exit 3
  allow_failure:
    exit_codes: [3]
  artifacts:
    when: always
    paths: [out/$kver/]
    expire_in: 1 week

publish:$kver:
  extends: .gh
  stage: publish
  needs: ["build:$kver"]
  script:
    - bash ci/publish.sh $kver
EOF
  [ "$promote" = 0 ] || echo "    - bash ci/publish.sh $kver --promote" >> "$WORK/jobs"
done

# Every driver a published manifest lists needs its userspace release, and the manifest must carry that
# release's checksums (the plugin verifies against them). A missing release is republished; a manifest
# with other checksums, or listing a release being republished, gets refreshed by publish.sh.
: > "$WORK/stale"
for drv in $(sort -u "$WORK/listed"); do
  code="$(curl -sSL "${RETRY[@]}" -o "$WORK/u.json" -w '%{http_code}' \
    "https://github.com/$GH_REPO/releases/download/nvidia-$drv/userspace.json")"
  case "$code" in
    200) sha="$(jq -r .sha256 "$WORK/u.json")" ;;
    404) echo "nvidia-$drv: listed in a manifest but not published, republishing" >&2
         echo "$drv" >> "$WORK/userspace"; sha="" ;;
    *) echo "ERROR: fetching nvidia-$drv/userspace.json: HTTP $code" >&2; exit 1 ;;
  esac
  for m in "$WORK"/[mt]-*.json; do    # m-<kver>.json manifest.json, t-<kver>.json manifest-testing.json
    [ -e "$m" ] || continue
    cur="$(jq -r --arg d "$drv" 'if any(.packages[]; .driver == $d) then .userspace[$d].sha256 // "none" else empty end' "$m")"
    [ -z "$cur" ] || [ "$cur" = "$sha" ] || { m="${m##*/[mt]-}"; echo "${m%.json}" >> "$WORK/stale"; }
  done
done
for kver in $(sort -u "$WORK/stale"); do
  grep -qxF "$kver" "$WORK/building" && continue    # its publish job refreshes the manifest anyway
  echo "$kver: manifest has outdated userspace checksums, refreshing" >&2
  cat >> "$WORK/jobs" <<EOF

publish:$kver:
  extends: .gh
  stage: publish
  script:
    - bash ci/publish.sh $kver
EOF
done

# The generated pipeline: userspace releases first, then per kernel build -> publish. One failed
# combination does not hold back the others: the build job continues and, if anything was built, ends
# with exit 3 (an allowed failure, shown as a warning) so publish still runs for what was built.
{
  cat <<'EOF'
# generated by ci/discover.sh
stages: [userspace, build, publish]

default:
  tags: [linux]

.gh:
  image: alpine:3.22
  before_script:
    - apk add --no-cache bash coreutils curl git jq tar xz github-cli
EOF
  for drv in $(sort -u "$WORK/userspace"); do
    cat <<EOF

userspace:$drv:
  extends: .gh
  stage: userspace
  script:
    - bash ci/userspace.sh $drv
EOF
  done
  if [ -s "$WORK/jobs" ]; then
    cat "$WORK/jobs"
  else
    printf '\nnothing-to-do:\n  stage: build\n  image: alpine:3.22\n  script: [echo "All wanted packages are published."]\n'
  fi
} > "$YML"
echo "wrote $YML" >&2
