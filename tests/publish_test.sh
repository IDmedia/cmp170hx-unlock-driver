#!/bin/bash
# Tests for the manifest logic of ci/publish.sh (stable / testing channel, --promote), run with PUBLISH_DRY=1:
# a local web server plays the published releases, nothing is uploaded.
# Usage: bash tests/publish_test.sh      Needs: bash, curl, jq, python3 (the test web server).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
PORT=$((20000 + RANDOM % 20000))
K=6.18.60-Unraid
FAILS=0
check() { if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }

mkdir -p "$T/repo/ci" "$T/www/nvidia-615.71.09"
cp "$ROOT/ci/publish.sh" "$T/repo/ci/"
echo '{"file":"cmp170hx-nvidia-615.71.09-x86_64-1.txz","driver":"615.71.09","sha256":"aa","md5":"bb","size":1}' > "$T/www/nvidia-615.71.09/userspace.json"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$T/www" >/dev/null 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 50); do curl -s "http://127.0.0.1:$PORT/" >/dev/null && break; sleep 0.1; done

entry() { # <profile> <build>
  jq -nc --arg p "$1" --argjson b "$2" --arg f "cmp170hx-modules-615.71.09-v0.5-$1-$K-$2.txz" \
    '{file:$f, path:("'"$K"'/" + $f), md5:"m", sha256:"s", size:1, driver:"615.71.09", cmpunlocker:"v0.5", profile:$p, build:$b}'; }
manifest() { # <name> <entries...>: publish a manifest
  mkdir -p "$T/www/$K"; local n="$1"; shift
  printf '%s\n' "$@" | jq -s '{schema:2, packages:., userspace:{}}' > "$T/www/$K/$n"; }
built() { # <build> <profiles...>: what the build jobs left in out/<kver>/
  local b="$1" p; shift; rm -rf "$T/repo/out"; mkdir -p "$T/repo/out/$K"
  for p in "$@"; do entry "$p" "$b" > "$T/repo/out/$K/cmp170hx-modules-615.71.09-v0.5-$p-$K-$b.txz.json"; done; }
reset() { rm -rf "$T/www/$K" "$T/repo/out" "$T/res"; }
pub() { # <channel> <build> [--promote]
  printf '{"build":%s,"channel":"%s"}' "$2" "$1" > "$T/repo/versions.json"
  PUBLISH_DRY=1 PUBLISH_OUT="$T/res" PUBLISH_PUBLIC="http://127.0.0.1:$PORT" GH_REPO=x/y bash "$T/repo/ci/publish.sh" "$K" ${3:+"$3"} >"$T/log" 2>&1; }
builds() { jq -r '[.packages[] | "\(.profile)-\(.build)"] | join(" ")' "$T/res/$1"; }

reset; manifest manifest.json "$(entry 8gb 1)" "$(entry 10gb 1)"; built 2 8gb 10gb
pub testing 2
check "testing: only manifest-testing.json written"      eval '[ -e "$T/res/manifest-testing.json" ] && [ ! -e "$T/res/manifest.json" ]'
check "testing: build 2 replaces build 1 there"          [ "$(builds manifest-testing.json)" = "10gb-2 8gb-2" ]
check "testing: userspace carried"                       eval '[ "$(jq -r ".userspace[\"615.71.09\"].sha256" "$T/res/manifest-testing.json")" = aa ]'

reset; manifest manifest.json "$(entry 8gb 1)" "$(entry 10gb 1)"; manifest manifest-testing.json "$(entry 8gb 1)" "$(entry 10gb 2)"; built 2 8gb
pub testing 2
check "testing again: merges into the testing manifest"  [ "$(builds manifest-testing.json)" = "10gb-2 8gb-2" ]

reset; built 2 8gb
pub testing 2
check "testing, new kernel: both manifests written"      eval '[ "$(builds manifest.json)" = 8gb-2 ] && [ "$(builds manifest-testing.json)" = 8gb-2 ]'

reset; manifest manifest.json "$(entry 8gb 1)" "$(entry 10gb 1)"; manifest manifest-testing.json "$(entry 8gb 2)" "$(entry 10gb 2)"
pub stable 2 --promote
check "promote: build 2 moves to manifest.json"          [ "$(builds manifest.json)" = "10gb-2 8gb-2" ]
check "promote: manifest-testing.json removed"           eval '[ -e "$T/res/dropped-testing" ] && [ ! -e "$T/res/manifest-testing.json" ]'

reset; manifest manifest.json "$(entry 8gb 1)"
pub stable 2 --promote
check "promote without a testing manifest: refused"      eval '! pub stable 2 --promote && grep -q "no manifest-testing.json" "$T/log"'

reset; manifest manifest.json "$(entry 8gb 1)"; manifest manifest-testing.json "$(entry 8gb 2)"; built 3 8gb
pub stable 3
check "stable: both manifests get the new build"         eval '[ "$(builds manifest.json)" = 8gb-3 ] && [ "$(builds manifest-testing.json)" = 8gb-3 ]'

reset; manifest manifest.json "$(entry 8gb 1)"; manifest manifest-testing.json "$(entry 8gb 2)"
pub testing 2
check "nothing built: both refreshed, unchanged"         eval '[ "$(builds manifest.json)" = 8gb-1 ] && [ "$(builds manifest-testing.json)" = 8gb-2 ]'

reset; built 1 8gb
printf '{"build":1,"channel":"beta"}' > "$T/repo/versions.json"
check "bad channel: refused"                             eval '! PUBLISH_DRY=1 PUBLISH_OUT="$T/res" PUBLISH_PUBLIC="http://127.0.0.1:$PORT" GH_REPO=x/y bash "$T/repo/ci/publish.sh" "$K" >/dev/null 2>&1'

echo
if [ "$FAILS" = 0 ]; then echo "all tests passed"; else echo "$FAILS test(s) failed"; exit 1; fi
