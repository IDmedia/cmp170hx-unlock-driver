#!/bin/bash
# Adds the modules packages built in out/<kver>/ to the GitHub release <kver> and merges them into its manifest.
# Two manifests per release:
#   manifest.json          what every plugin installs (stable)
#   manifest-testing.json  stable plus builds not released to everyone yet; read only by plugins set to the
#                          Testing channel (2026.12.20 and later), which fall back to manifest.json without it
# versions.json "channel" picks where new builds go:
#   stable   manifest.json (and manifest-testing.json too, if the release has one, so it stays a superset)
#   testing  manifest-testing.json only. A kernel with no manifest.json yet gets both: there is nothing released
#            for it that a test build could replace, and its users would otherwise have no driver at all.
# --promote moves the testing entries of the current build into manifest.json and removes manifest-testing.json:
# the files are already in the release, nothing is rebuilt. discover.sh asks for it once "channel" is back to stable.
# Existing packages stay; manifests are uploaded last, so they only list packages whose files are already
# downloadable, and every listed driver has a published userspace release. With nothing built it only rewrites the
# manifests that exist, picking up the current userspace checksums.
# Usage: ci/publish.sh <kver> [--promote]      Needs: gh (GH_TOKEN, GH_REPO), git, jq.
# PUBLISH_DRY=1 (tests): no prepare-release.sh and no release changes; the manifests go to $PUBLISH_OUT.
set -euo pipefail
KVER="${1:?kver}"; MODE="${2:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/out/$KVER"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
die() { echo "ERROR: $*" >&2; exit 1; }
# GitHub hands out the odd 503: retry those (curl's --retry skips 404, so absent files fail at once)
RETRY=(--retry 5 --retry-delay 15)
CHANNEL="$(jq -r '.channel // "stable"' "$ROOT/versions.json")"
BUILD="$(jq -r '.build // 1' "$ROOT/versions.json")"
[[ "$CHANNEL" =~ ^(stable|testing)$ ]] || die "versions.json channel must be stable or testing, not $CHANNEL"
[ -z "$MODE" ] || [ "$MODE" = --promote ] || die "unknown option $MODE"
DRY="${PUBLISH_DRY:-0}"

mapfile -t BUILT < <(ls "$OUT"/*.txz.json 2>/dev/null)
PUBLIC="${PUBLISH_PUBLIC:-https://github.com/$GH_REPO/releases/download}"   # what the plugin sees: published only

if [ "$DRY" = 0 ]; then
  bash "$(dirname "$0")/prepare-release.sh" "$KVER"
  if ! gh release view "$KVER" >/dev/null 2>&1; then
    gh release create "$KVER" --target "$CI_COMMIT_SHA" --title "$KVER" \
      --notes "Patched Nvidia kernel modules for Unraid kernel ${KVER}, built from cmpunlocker (GPL-2.0, https://github.com/amoghmunikote/cmpunlocker) on NVIDIA open-gpu-kernel-modules. manifest.json lists them with their userspace packages (manifest-testing.json: pre-release builds). Installed by the CMP 170HX Unlock Driver plugin; do not install by hand."
  fi
fi

# fetch <name>: the published manifest's packages into $WORK/<name>.pk ([] when there is none); prints the HTTP
# code. Only a 404 means "none yet": on any other error, starting empty would drop the listed packages.
fetch() {
  local code
  code="$(curl -sSL "${RETRY[@]}" -o "$WORK/$1" -w '%{http_code}' "$PUBLIC/$KVER/$1")"
  case "$code" in
    200) jq '.packages' "$WORK/$1" > "$WORK/$1.pk" ;;
    404) echo '[]' > "$WORK/$1.pk" ;;
    *) die "fetching $KVER/$1: HTTP $code" ;;
  esac
  echo "$code"
}
S="$(fetch manifest.json)"
T="$(fetch manifest-testing.json)"

# compose <manifest name> <package arrays and entry files...>: later entries replace earlier ones with the same file
# name; a newer build replaces older builds of the same driver, tag and profile (their files stay, unlisted).
compose() {
  local out="$1" drv; shift
  jq -s '[.[] | if type == "array" then .[] else . end] | reverse | unique_by(.file)
         | group_by([.driver, .cmpunlocker, .profile]) | map(max_by(.build // 1))
         | sort_by(.driver, .cmpunlocker, .profile)' "$@" > "$WORK/packages.json"
  echo '{}' > "$WORK/userspace.json"
  for drv in $(jq -r '.[].driver' "$WORK/packages.json" | sort -u); do
    curl -fsSL "${RETRY[@]}" -o "$WORK/u.json" "$PUBLIC/nvidia-$drv/userspace.json" || die "userspace release nvidia-$drv is not published"
    jq --arg d "$drv" --slurpfile u "$WORK/u.json" '.[$d] = $u[0]' "$WORK/userspace.json" > "$WORK/tmp" && mv "$WORK/tmp" "$WORK/userspace.json"
  done
  jq -n --arg k "$KVER" --arg t "$(date -u +%FT%TZ)" --slurpfile p "$WORK/packages.json" --slurpfile u "$WORK/userspace.json" \
    '{schema:2, kernel:$k, updated:$t, packages:$p[0], userspace:$u[0]}' > "$WORK/new-$out"
}

UPLOAD=(); DROP_TESTING=0
if [ "$MODE" = --promote ]; then
  [ "$T" = 200 ] || die "$KVER has no manifest-testing.json to promote"
  jq --argjson b "$BUILD" '[.[] | select((.build // 1) == $b)]' "$WORK/manifest-testing.json.pk" > "$WORK/promote.pk"
  [ "$(jq length "$WORK/promote.pk")" -gt 0 ] || die "manifest-testing.json of $KVER has no build $BUILD entries"
  compose manifest.json "$WORK/manifest.json.pk" "$WORK/promote.pk"; UPLOAD+=(manifest.json); DROP_TESTING=1
elif [ "${#BUILT[@]}" = 0 ]; then
  [ "$S" = 200 ] || [ "$T" = 200 ] || die "nothing built in $OUT and no manifest to refresh"
  if [ "$S" = 200 ]; then compose manifest.json "$WORK/manifest.json.pk"; UPLOAD+=(manifest.json); fi
  if [ "$T" = 200 ]; then compose manifest-testing.json "$WORK/manifest-testing.json.pk"; UPLOAD+=(manifest-testing.json); fi
elif [ "$CHANNEL" = stable ]; then
  compose manifest.json "$WORK/manifest.json.pk" "${BUILT[@]}"; UPLOAD+=(manifest.json)
  if [ "$T" = 200 ]; then compose manifest-testing.json "$WORK/manifest-testing.json.pk" "${BUILT[@]}"; UPLOAD+=(manifest-testing.json); fi
else
  base="$WORK/manifest-testing.json.pk"; [ "$T" = 200 ] || base="$WORK/manifest.json.pk"
  compose manifest-testing.json "$base" "${BUILT[@]}"; UPLOAD+=(manifest-testing.json)
  if [ "$S" = 404 ]; then compose manifest.json "${BUILT[@]}"; UPLOAD+=(manifest.json); fi
fi

if [ "$DRY" = 1 ]; then
  mkdir -p "${PUBLISH_OUT:?}"
  for m in "${UPLOAD[@]}"; do cp "$WORK/new-$m" "$PUBLISH_OUT/$m"; done
  [ "$DROP_TESTING" = 0 ] || touch "$PUBLISH_OUT/dropped-testing"
  exit 0
fi
if [ "${#BUILT[@]}" -gt 0 ] && [ "$MODE" != --promote ]; then
  gh release upload "$KVER" --clobber "$OUT"/*.txz "$OUT"/*.txz.md5
fi
for m in "${UPLOAD[@]}"; do
  cp "$WORK/new-$m" "$WORK/$m"
  gh release upload "$KVER" --clobber "$WORK/$m"
  echo "==> $KVER: $m lists $(jq '.packages | length' "$WORK/$m") packages"
done
if [ "$DROP_TESTING" = 1 ]; then
  gh release delete-asset "$KVER" manifest-testing.json --yes
  echo "==> $KVER: build $BUILD promoted to stable, manifest-testing.json removed"
fi
