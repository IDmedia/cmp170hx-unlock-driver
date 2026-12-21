#!/bin/bash
# Off-box tests for cmp.sh: system commands are stubbed, a local HTTP server plays the GitHub releases.
# Usage: bash tests/cmp_test.sh      Needs: bash, curl, jq, python3 (the test web server), md5sum/sha256sum.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CMP="$ROOT/source/usr/local/emhttp/plugins/cmp170hx-unlock-driver/include/cmp.sh"
T="$(mktemp -d)"
PORT=$((20000 + RANDOM % 20000))
KVER="$(uname -r)"          # the running kernel, so cmp.sh does not switch to dry-run
FAILS=0

# ---------------------------------------------------------------- stubs
mkdir -p "$T/bin" "$T/www"
stub() { printf '#!/bin/bash\n%s\n' "$2" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
stub lspci      'cat "$TEST_DIR/lspci" 2>/dev/null'
stub installpkg 'echo "$(basename "$1")" >> "$TEST_DIR/installed"'
stub modinfo    'grep -q . "$TEST_DIR/installed" 2>/dev/null'     # "installed" once a package was installed
# removepkg and nvidia-smi too, so the suite is safe to run on a server with the driver installed
for c in rmmod depmod logger nvidia-ctk removepkg nvidia-smi; do stub "$c" 'exit 0'; done
# sync: the PCIe crash guard syncs its markers; the real one flushes every disk of the host (minutes on a busy runner)
stub sync 'exit 0'
stub modprobe   '[ ! -f "$TEST_DIR/no_gpu_driver" ]'      # touch no_gpu_driver: the module fails to load
stub dmesg      'cat "$TEST_DIR/dmesg" 2>/dev/null'
stub crontab    'if [ "${1:-}" = -l ]; then cat "$TEST_DIR/crontab" 2>/dev/null; else cat > "$TEST_DIR/crontab"; fi'
export PATH="$T/bin:$PATH" TEST_DIR="$T"
export CMP_PLUGIN_DIR="$T/flash" CMP_RUN_DIR="$T/run" CMP_ETC="$T/etc" CMP_HAMMER="$T/none" \
       CMP_NOTIFY="$T/bin/notify" CMP_BASE_URL="http://127.0.0.1:$PORT" CMP_KVER="$KVER" \
       CMP_UNRAID_RELEASES="http://127.0.0.1:$PORT/os"
stub notify 'echo "$*" >> "$TEST_DIR/notifications"'

# PCIe speed-up: fuses per bus from $TEST_DIR/fuses-<bus>, LnkSta from $TEST_DIR/lnksta, the root port's LnkCap2
# from $TEST_DIR/portcap2 (default 16 GT/s), every step logged to $TEST_DIR/pcie-calls with its exit code from
# $TEST_DIR/rc-<step>. Used with CMP_HAMMER="$T/bin/hammer". Card 01:00.0 sits behind root port 0000:00:01.1.
stub setpci  'case "$*" in
  *"0000:00:01.1 CAP_EXP+2c.l"*) cat "$TEST_DIR/portcap2" 2>/dev/null || echo 00000010 ;;
  *CAP_EXP+2c.l*) echo 00000000 ;;
  *) cat "$TEST_DIR/lnksta" 2>/dev/null || echo 0042 ;;
esac'
mkdir -p "$T/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0" "$T/sys/bus/pci/devices"
ln -s "$T/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0" "$T/sys/bus/pci/devices/0000:01:00.0"
stub hammer  'echo hammer >> "$TEST_DIR/pcie-calls"'
stub speedhelper 'exit 0'
stub pcietool 'b="${2:5:2}"
case "$1" in
  fuses) cat "$TEST_DIR/fuses-$b" 2>/dev/null || exit 1 ;;
  e1) echo "e1 $b" >> "$TEST_DIR/pcie-calls"; exit "$(cat "$TEST_DIR/rc-e1" 2>/dev/null || echo 0)" ;;
  *) exit 1 ;;
esac'
mkdir -p "$T/pcie"
# shellcheck disable=SC2016   # the stubs expand their variables when they run
printf '#!/bin/bash\necho "rmwalk $1" >> "$TEST_DIR/pcie-calls"; exit "$(cat "$TEST_DIR/rc-rmwalk" 2>/dev/null || echo 0)"\n' > "$T/pcie/cmp-rmwalk"
# shellcheck disable=SC2016
printf '#!/bin/bash\necho "g4 $1" >> "$TEST_DIR/pcie-calls"; exit "$(cat "$TEST_DIR/rc-g4" 2>/dev/null || echo 0)"\n' > "$T/pcie/cmp-gen4retrain"
export CMP_PCIE_DIR="$T/pcie" CMP_PCIE_TOOL="$T/bin/pcietool" CMP_PCIE_SPEED="$T/bin/speedhelper" CMP_PCIE_LOGDIR="$T/pcielog" \
       CMP_SYSFS="$T/sys"

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$T/www" >/dev/null 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 50); do curl -s "$CMP_BASE_URL/" >/dev/null && break; sleep 0.1; done

# ---------------------------------------------------------------- fake releases
# publish <driver> <ref> <profile>...: a modules package per profile in release $KVER, plus nvidia-<driver>
publish() {
  local drv="$1" ref="$2" p f us; shift 2
  mkdir -p "$T/www/$KVER" "$T/www/nvidia-$drv"
  us="cmp170hx-nvidia-$drv-x86_64-1.txz"
  echo "userspace $drv" > "$T/www/nvidia-$drv/$us"
  entry() { jq -nc --arg f "$1" --arg p "$2/$1" --arg m "$(md5sum "$T/www/$2/$1" | cut -d' ' -f1)" \
              --arg s "$(sha256sum "$T/www/$2/$1" | cut -d' ' -f1)" --argjson z "$(stat -c %s "$T/www/$2/$1")" \
              '{file:$f, path:$p, md5:$m, sha256:$s, size:$z}'; }
  [ -f "$T/www/$KVER/manifest.json" ] || echo '{"schema":2,"packages":[],"userspace":{}}' > "$T/www/$KVER/manifest.json"
  for p in "$@"; do
    f="cmp170hx-modules-$drv-$ref-$p-$KVER-${BUILD:-1}.txz"      # BUILD=2 publish ...: a rebuilt package
    echo "modules $drv $ref $p ${BUILD:-1}" > "$T/www/$KVER/$f"
    jq --argjson e "$(entry "$f" "$KVER")" --arg d "$drv" --arg r "$ref" --arg p "$p" --argjson b "${BUILD:-1}" \
      '.packages += [$e + {driver:$d, cmpunlocker:$r, profile:$p, build:$b}]' "$T/www/$KVER/manifest.json" > "$T/m" && mv "$T/m" "$T/www/$KVER/manifest.json"
  done
  jq --argjson e "$(entry "$us" "nvidia-$drv")" --arg d "$drv" '.userspace[$d] = ($e + {driver:$d})' \
    "$T/www/$KVER/manifest.json" > "$T/m" && mv "$T/m" "$T/www/$KVER/manifest.json"
}

reset() { (cd "$T" && rm -rf flash run etc www/* installed notifications crontab lspci no_gpu_driver dmesg \
                           pcie-calls fuses-* rc-* lnksta portcap2 pcielog); }
card() { case "$1" in 8gb) echo '01:00.0 3D controller [0302]: NVIDIA Corporation GA100 [10de:20c2] (rev a1)' ;;
                      10gb) echo '02:00.0 3D controller [0302]: NVIDIA Corporation GA100 [10de:2082] (rev a1)' ;; esac >> "$T/lspci"; }
boot() { bash "$CMP" boot >/dev/null 2>&1; }
state() { sed -n 's/^status=//p' "$T/run/state"; }

check() { # <description> <command...>
  if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi
}
not() { ! "$@"; }
installed() { [ "$(tr '\n' ' ' < "$T/installed" 2>/dev/null)" = "$1" ]; }

# ---------------------------------------------------------------- tests
reset
boot
check "no card: nothing installed"                  [ "$(state)" = no_gpu ]

reset; card 8gb
boot
check "unpublished kernel: unsupported"             [ "$(state)" = unsupported ]
check "unpublished kernel: user notified"           grep -q "not supported yet" "$T/notifications"

reset; card 8gb; publish 615.71.09 v0.5 8gb 10gb mixed
boot
check "8gb card: installed"                         [ "$(state)" = installed ]
check "8gb card: userspace then 8gb modules"        installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-1.txz "
check "8gb card: both packages cached"              [ -f "$T/flash/packages/$KVER/cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-1.txz.json" ] && [ -f "$T/flash/packages/nvidia/cmp170hx-nvidia-615.71.09-x86_64-1.txz.md5" ]
check "8gb card: gen2 modprobe option"              grep -q RmForceEnableGen2 "$T/etc/modprobe.d/cmp-pcie-gen2.conf"
check "8gb card: first-install cold boot notice"    grep -q "cold boot" "$T/notifications"
check "no unlock marker in dmesg: none recorded"    [ ! -e "$T/run/pma-seen" ]
echo 'NVRM: late PMA extension status=0x0' > "$T/dmesg"; rm -rf "$T/run"
boot
check "unlock marker in dmesg: recorded at boot"    [ -e "$T/run/pma-seen" ]
printf '%s\n' 'NVRM: SEC2_DEBUG: FB geometry 0000:02:00: legacy 64 GiB, pre-unlock FB 0x200000000 is not a 10-partition size' \
  'NVRM: SEC2_DEBUG: FB geometry 0000:01:00: probe preFb=0x200000000' \
  'NVRM: SEC2_DEBUG: FB geometry 0000:01:00: legacy 64 GiB, first load' \
  'NVRM: SEC2_DEBUG: FB geometry 0000:02:00: legacy 64 GiB, pre-unlock FB 0x1000000000 is not a 10-partition size' \
  'NVRM: SEC2_DEBUG: FB geometry 0000:01:00: legacy 64 GiB, second load' > "$T/dmesg"; rm -rf "$T/run"
boot
check "80 GB check: one line per card, the last load" eval '[ "$(cat "$T/run/fb-geometry")" = "$(printf "%s\n" "FB geometry 0000:01:00: legacy 64 GiB, second load" "FB geometry 0000:02:00: legacy 64 GiB, pre-unlock FB 0x1000000000 is not a 10-partition size")" ]'
rm -f "$T/dmesg"

# next boot: tmpfs is fresh, flash cache stays, release server is gone
rm -rf "$T/run" "$T/installed"; kill $SERVER; wait $SERVER 2>/dev/null
boot
check "reboot offline: installed from cache"        [ "$(state)" = installed ]
check "reboot offline: same two packages"           installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-1.txz "
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$T/www" >/dev/null 2>&1 &
SERVER=$!
for _ in $(seq 50); do curl -s "$CMP_BASE_URL/" >/dev/null && break; sleep 0.1; done

reset; card 10gb; publish 615.71.09 v0.5 8gb 10gb; publish 615.78.08 v0.6 10gb
boot
check "latest: newest driver and tag"               installed "cmp170hx-nvidia-615.78.08-x86_64-1.txz cmp170hx-modules-615.78.08-v0.6-10gb-$KVER-1.txz "

reset; card 10gb; publish 615.71.09 v0.5 10gb; publish 615.78.08 v0.6 10gb
mkdir -p "$T/flash"; printf 'driver_version=615.71.09\n' > "$T/flash/settings.cfg"
boot
check "pinned driver is honored"                    installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-10gb-$KVER-1.txz "

reset; card 10gb; publish 615.71.09 v0.5 10gb
mkdir -p "$T/flash"; printf 'driver_version=999.1.1\n' > "$T/flash/settings.cfg"
boot
check "unavailable pin: falls back and notifies"    grep -q "Selected driver version unavailable" "$T/notifications"
check "unavailable pin: newest installed"           installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-10gb-$KVER-1.txz "

reset; card 8gb; publish 615.71.09 v0.5 8gb
echo corrupted >> "$T/www/nvidia-615.71.09/cmp170hx-nvidia-615.71.09-x86_64-1.txz"
boot
check "bad checksum: nothing installed"             [ ! -s "$T/installed" ] && [ "$(state)" = error ]
check "bad checksum: no partial file kept"          [ -z "$(find "$T/flash/packages" -name '*.part')" ]

reset; card 8gb; publish 615.71.09 v0.5 8gb 10gb
mkdir -p "$T/flash"; printf 'card_profile=10gb\n' > "$T/flash/settings.cfg"
boot
check "profile contradicting the card: refused"     [ "$(state)" = profile_mismatch ] && [ ! -s "$T/installed" ]

reset; publish 615.71.09 v0.5 8gb; touch "$T/no_gpu_driver"     # no card, profile forced (manual test on Hisa)
mkdir -p "$T/flash"; printf 'card_profile=8gb\n' > "$T/flash/settings.cfg"
boot
check "forced profile, no card: packages installed" installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-1.txz "
check "forced profile, no card: not_loaded state"   [ "$(state)" = not_loaded ]
boot
check "running boot again: still not_loaded"        [ "$(state)" = not_loaded ]

reset; card 8gb; publish 615.71.09 v0.5 8gb; boot
rm -rf "$T/run" "$T/installed"; echo 'driver_version=latest' >> "$T/flash/settings.cfg"
publish 615.78.08 v0.6 8gb
CMP_UNRAID_VERSION=7.3.4 bash "$CMP" check >/dev/null 2>&1
check "daily check: newer driver pre-downloaded"    [ -f "$T/flash/packages/$KVER/cmp170hx-modules-615.78.08-v0.6-8gb-$KVER-1.txz" ]
check "daily check: old packages dropped"           [ -z "$(find "$T/flash/packages" -name '*615.71.09*')" ]

# upgrade check: the next release's kernel comes from its changelog (7.3.4 only names it in the zfs line)
upgrade_to() { # <changelog line> -> status of the newer release
  rm -rf "$T/run"
  printf '{"version":"7.3.4","isNewer":true,"changelog":"%s/7.3.4.md"}' "$CMP_BASE_URL" > "$T/www/os"
  printf '# Version 7.3.4\n* php: version 8.4.26 -> 8.4.27\n%s\n' "$1" > "$T/www/7.3.4.md"
  CMP_UNRAID_VERSION=7.3.3 bash "$CMP" upgrade-check >/dev/null 2>&1
  jq -r '.results[0] | "\(.kernel) \(.status)"' "$T/run/upgrade.json"
}
reset; mkdir -p "$T/www/6.18.58-Unraid"; echo '{"packages":[{"file":"x"}]}' > "$T/www/6.18.58-Unraid/manifest.json"
check "upgrade check: kernel from zfs line, supported" [ "$(upgrade_to '* zfs: version 2.4.4_6.18.54_Unraid-1_LT -> 2.4.4_6.18.58_Unraid-1_LT')" = "6.18.58-Unraid supported" ]
check "upgrade check: unpublished kernel, unsupported" [ "$(upgrade_to '### Linux kernel'$'\n''* version 6.18.60')" = "6.18.60-Unraid unsupported" ]
check "upgrade check: no kernel in changelog, unknown" [ "$(upgrade_to '* curl: version 8.22 -> 8.23')" = " unknown" ]

# ---------------------------------------------------------------- rebuilt packages, 80 GB option, PCIe Gen3/Gen4
reset; card 8gb; publish 615.71.09 v0.5 8gb; BUILD=2 publish 615.71.09 v0.5 8gb
boot
check "two builds listed: the newest is installed"  installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-2.txz "

reset; card 8gb; publish 615.71.09 v0.5 8gb
mkdir -p "$T/flash"; printf 'fb_geometry=log\n' > "$T/flash/settings.cfg"
boot
check "80 GB log only: CmpFbGeometry=2 with the Gen2 keys" grep -q 'NVreg_RegistryDwords="RmForceEnableGen2=1;RMPcieLinkSpeed=0x1;CmpFbGeometry=2"' "$T/etc/modprobe.d/cmp-pcie-gen2.conf"

reset; card 8gb; publish 615.71.09 v0.5 8gb
mkdir -p "$T/flash"; printf 'fb_geometry=off\npcie_speed=off\n' > "$T/flash/settings.cfg"
boot
check "80 GB off, PCIe off: only CmpFbGeometry=0"   grep -qx 'options nvidia NVreg_RegistryDwords="CmpFbGeometry=0"' "$T/etc/modprobe.d/cmp-pcie-gen2.conf"

reset; card 8gb; publish 615.71.09 v0.5 8gb
mkdir -p "$T/flash"; printf 'gen2_enable=false\n' > "$T/flash/settings.cfg"
CMP_HAMMER="$T/bin/hammer" boot
check "old gen2_enable=false: becomes pcie_speed=off" grep -qx 'pcie_speed=off' "$T/flash/settings.cfg"
check "old gen2_enable=false: no options, no retrain" eval '[ ! -e "$T/etc/modprobe.d/cmp-pcie-gen2.conf" ] && [ ! -e "$T/pcie-calls" ]'

STOCK_FUSES='gen3_speed=00000001 boot_gen3=00000001 boot_gen23=00000001 magic_d=16680000'
GEN3_FUSES='gen3_speed=00000000 boot_gen3=00000000 boot_gen23=00000001 magic_d=16680000'
GEN4_FUSES='gen3_speed=00000000 boot_gen3=00000000 boot_gen23=00000000 magic_d=14680000'
g4() { echo "$GEN4_FUSES" > "$T/fuses-01"; mkdir -p "$T/flash"; echo card_pcie_01=gen4 >> "$T/flash/settings.cfg"; }   # Gen4 fuses, card set to Gen4
calls() { [ "$(tr '\n' ' ' < "$T/pcie-calls" 2>/dev/null)" = "$1" ]; }
pboot() { CMP_HAMMER="$T/bin/hammer" bash "$CMP" boot >/dev/null 2>&1; }
perdev() { grep -qx 'options nvidia NVreg_RegistryDwordsPerDevice="pci=0000:01:00.0;RMPcieLinkSpeed=0x5"' "$T/etc/modprobe.d/cmp-pcie-gen2.conf"; }

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$STOCK_FUSES" > "$T/fuses-01"
pboot
check "stock card: Gen2 retrain only"               calls "hammer "
check "stock card: no per-card speed option"        not grep -q PerDevice "$T/etc/modprobe.d/cmp-pcie-gen2.conf"
check "stock card: log says Gen2"                   grep -q "card 01: .*card allows Gen2" "$T/run/pcie.log"

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$GEN3_FUSES" > "$T/fuses-01"
pboot
check "Gen3 card: RMPcieLinkSpeed=0x5 for it alone" perdev
check "Gen3 card: Gen2 retrain, then the Gen3 walk" calls "hammer rmwalk 01 "
check "Gen3 card: no guard marker left"             [ -z "$(ls "$T/flash/pcie-guard" 2>/dev/null)" ]

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"
pboot
check "Gen4 card at Gen3: walk, E1 steps, retrain"  calls "hammer rmwalk 01 e1 01 g4 0000:01:00.0 "
check "Gen4 card at Gen3: Gen4 ok, slot not disabled" eval 'grep -q "card 01: Gen4 ok" "$T/run/pcie.log" && [ ! -e "$T/flash/pcie-guard/disabled-g4-01" ]'
check "Gen4 ok: the 5-minute Gen4 watch is on"      grep -q "cmp.sh g4-watch" "$T/crontab"
bash "$CMP" g4-watch
check "Gen4 watch, card fine: nothing changes"      eval '[ ! -e "$T/flash/pcie-guard/disabled-g4-01" ] && grep -q "cmp.sh g4-watch" "$T/crontab"'
echo 'NVRM: Xid (PCI:0000:01:00): 79, pid=0, name=, GPU has fallen off the bus.' >> "$T/dmesg"
bash "$CMP" g4-watch
check "card falls off the bus at Gen4: slot disabled" eval '[ -e "$T/flash/pcie-guard/disabled-g4-01" ] && grep -q "lost at Gen4" "$T/notifications"'
check "card falls off the bus at Gen4: watch off"   not grep -q "cmp.sh g4-watch" "$T/crontab"
rm -rf "$T/run" "$T/installed" "$T/pcie-calls" "$T/dmesg"; pboot
check "next boot after the drop: Gen3 only"         calls "hammer rmwalk 01 "

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$GEN4_FUSES" > "$T/fuses-01"; echo 0043 > "$T/lnksta"
pboot
check "Gen4 fuses, card not set to Gen4: Gen3 only" calls "hammer rmwalk 01 "
check "Gen4 fuses, card not set to Gen4: hint logged" grep -q "card 01: its fuses allow Gen4; to try it" "$T/run/pcie.log"
check "no Gen4 card: no Gen4 watch"                 not grep -q "cmp.sh g4-watch" "$T/crontab" 2>/dev/null

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"; echo 3 > "$T/rc-e1"
pboot
check "E1 stopped after a write: no retrain"         calls "hammer rmwalk 01 e1 01 "
check "E1 stopped after a write: Gen4 off for slot"  eval '[ -e "$T/flash/pcie-guard/disabled-g4-01" ] && grep -q "PCIe Gen4 not reached in slot 01" "$T/notifications"'

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"; echo 1 > "$T/rc-e1"
pboot
check "E1 refused (nothing written): slot stays on"  eval 'calls "hammer rmwalk 01 e1 01 " && [ ! -e "$T/flash/pcie-guard/disabled-g4-01" ]'

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"; echo 5 > "$T/rc-g4"
pboot
check "Gen4 not established: Gen4 off for the slot"  eval '[ -e "$T/flash/pcie-guard/disabled-g4-01" ] && [ ! -e "$T/flash/pcie-guard/disabled-01" ]'
rm -rf "$T/run" "$T/installed" "$T/pcie-calls"; pboot     # next boot: tmpfs fresh, flash (guard) kept
check "next boot: Gen3 only, no E1 writes again"     calls "hammer rmwalk 01 "

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"
printf 'pcie_speed=gen3\n' >> "$T/flash/settings.cfg"
pboot
check "Gen4 card, Up to Gen3: no Gen4 step"         calls "hammer rmwalk 01 "

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0042 > "$T/lnksta"
pboot
check "Gen4 card left at Gen2: Gen4 step skipped"   calls "hammer rmwalk 01 "

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4
echo 'gen3_speed=00000000 boot_gen3=00000000 boot_gen23=00000000 magic_d=16680000' > "$T/fuses-01"; echo 0043 > "$T/lnksta"
pboot
check "MAGIC_D bit 25 still set: Gen3 only"         calls "hammer rmwalk 01 "

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo 'gen3_speed=badf1100 boot_gen3=00000000 boot_gen23=00000000 magic_d=14680000' > "$T/fuses-01"
pboot
check "poisoned fuse read: stays at Gen2"           calls "hammer "

reset; card 8gb; publish 615.71.09 v0.5 8gb
pboot
check "fuses not readable: stays at Gen2"           calls "hammer "
check "fuses not readable: logged"                  grep -q "card 01: PCIe fuses not readable" "$T/run/pcie.log"

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$GEN3_FUSES" > "$T/fuses-01"
mkdir -p "$T/flash/pcie-guard"; touch "$T/flash/pcie-guard/inflight-01"
pboot
check "crash during last Gen3 step: slot disabled"  eval '[ -e "$T/flash/pcie-guard/disabled-01" ] && [ ! -e "$T/flash/pcie-guard/inflight-01" ]'
check "crash during last Gen3 step: no walk, no 0x5" eval 'calls "hammer " && not grep -q PerDevice "$T/etc/modprobe.d/cmp-pcie-gen2.conf"'
check "crash during last Gen3 step: user notified"  grep -q "PCIe speed-up disabled for slot 01" "$T/notifications"
bash "$CMP" pcie-retry >/dev/null
check "pcie-retry: slot allowed again"              [ ! -e "$T/flash/pcie-guard/disabled-01" ]

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"
mkdir -p "$T/flash/pcie-guard"; touch "$T/flash/pcie-guard/inflight-g4-01"
pboot
check "crash during last Gen4 step: Gen3 only"      eval '[ -e "$T/flash/pcie-guard/disabled-g4-01" ] && calls "hammer rmwalk 01 "'

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$GEN3_FUSES" > "$T/fuses-01"; echo 2 > "$T/rc-rmwalk"
pboot
check "card lost in the Gen3 walk: slot disabled"   eval '[ -e "$T/flash/pcie-guard/disabled-01" ] && [ ! -e "$T/flash/pcie-guard/inflight-01" ]'
check "card lost in the Gen3 walk: user notified"   grep -q "card lost during PCIe Gen3 step" "$T/notifications"
check "card lost in the Gen3 walk: boot completes"  [ "$(state)" = installed ]

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"; echo 2 > "$T/rc-g4"
pboot
check "card lost in the Gen4 retrain: Gen4 disabled" eval '[ -e "$T/flash/pcie-guard/disabled-g4-01" ] && [ ! -e "$T/flash/pcie-guard/disabled-01" ]'

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$GEN3_FUSES" > "$T/fuses-01"; rm -f "$T/bin/speedhelper"
pboot
check "no RM speed helper (older build): Gen2 only" eval 'calls "hammer " && grep -q "no PCIe tools" "$T/run/pcie.log"'
stub speedhelper 'exit 0'

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$GEN3_FUSES" > "$T/fuses-01"; mv "$T/bin/pcietool" "$T/pcietool.off"
pboot
check "no cmp-pcie-tool (older build): Gen2 only"   eval 'calls "hammer " && grep -q "no PCIe tools" "$T/run/pcie.log"'
mv "$T/pcietool.off" "$T/bin/pcietool"

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"; echo 00000008 > "$T/portcap2"
pboot
check "slot without 16 GT/s: Gen3, no E1 writes"    calls "hammer rmwalk 01 "
check "slot without 16 GT/s: logged"                grep -q "card 01: the slot (0000:00:01.1) does not support Gen4" "$T/run/pcie.log"

# per-card overrides (by bus) on the plugin page
reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"
mkdir -p "$T/flash"; printf 'card_pcie_01=gen2\n' > "$T/flash/settings.cfg"
pboot
check "card set to Gen2 only: no fuse read, no walk" eval 'calls "hammer " && grep -q "card 01: set to Gen2 only" "$T/run/pcie.log"'

reset; card 8gb; publish 615.71.09 v0.5 8gb; g4; echo 0043 > "$T/lnksta"
mkdir -p "$T/flash"; printf 'card_pcie_01=gen3\n' > "$T/flash/settings.cfg"
pboot
check "card set to Up to Gen3: no Gen4 step"        eval 'calls "hammer rmwalk 01 " && perdev'

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$STOCK_FUSES" > "$T/fuses-01"
mkdir -p "$T/flash"; printf 'card_fb_01=off\n' > "$T/flash/settings.cfg"
pboot
check "card 80 GB off: per-device CmpFbGeometry=0"  grep -qx 'options nvidia NVreg_RegistryDwordsPerDevice="pci=0000:01:00.0;CmpFbGeometry=0"' "$T/etc/modprobe.d/cmp-pcie-gen2.conf"
check "card 80 GB off: global keys unchanged"       grep -qx 'options nvidia NVreg_RegistryDwords="RmForceEnableGen2=1;RMPcieLinkSpeed=0x1"' "$T/etc/modprobe.d/cmp-pcie-gen2.conf"

reset; card 8gb; publish 615.71.09 v0.5 8gb; echo "$GEN3_FUSES" > "$T/fuses-01"
mkdir -p "$T/flash"; printf 'card_fb_01=log\n' > "$T/flash/settings.cfg"
pboot
check "Gen3 card with 80 GB log: both per-device keys" grep -qx 'options nvidia NVreg_RegistryDwordsPerDevice="pci=0000:01:00.0;RMPcieLinkSpeed=0x5;CmpFbGeometry=2"' "$T/etc/modprobe.d/cmp-pcie-gen2.conf"

reset; card 8gb; publish 615.71.09 v0.5 8gb
mkdir -p "$T/flash"; printf 'pcie_speed=off\ncard_fb_01=auto\nfb_geometry=off\n' > "$T/flash/settings.cfg"
boot
check "global 80 GB off, card Automatic: card keeps it" eval 'grep -qx "options nvidia NVreg_RegistryDwords=\"CmpFbGeometry=0\"" "$T/etc/modprobe.d/cmp-pcie-gen2.conf" && grep -qx "options nvidia NVreg_RegistryDwordsPerDevice=\"pci=0000:01:00.0;CmpFbGeometry=1\"" "$T/etc/modprobe.d/cmp-pcie-gen2.conf"'

# release channel: Testing reads manifest-testing.json, falls back to manifest.json
reset; card 8gb; publish 615.71.09 v0.5 8gb; cp "$T/www/$KVER/manifest.json" "$T/stable.json"
BUILD=2 publish 615.71.09 v0.5 8gb; mv "$T/www/$KVER/manifest.json" "$T/www/$KVER/manifest-testing.json"; mv "$T/stable.json" "$T/www/$KVER/manifest.json"
boot
check "channel stable: testing build ignored"       installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-1.txz "
rm -rf "$T/run" "$T/installed" "$T/flash/packages"; bash "$CMP" set driver_channel testing
boot
check "channel testing: testing build installed"    installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-2.txz "
rm -rf "$T/run" "$T/installed" "$T/flash/packages" "$T/www/$KVER/manifest-testing.json"
boot
check "channel testing, none published: stable used" installed "cmp170hx-nvidia-615.71.09-x86_64-1.txz cmp170hx-modules-615.71.09-v0.5-8gb-$KVER-1.txz "

reset; card 10gb; publish 615.71.09 v0.5 10gb
pboot
check "10 GB card: no fuse read, Gen2 retrain only" eval 'calls "hammer " && [ ! -s "$T/run/pcie.log" ]'

reset; card 8gb; publish 615.71.09 v0.5 8gb; mkdir -p "$T/flash"
check "set: pcie_speed accepts gen3"                bash "$CMP" set pcie_speed gen3
check "set: pcie_speed rejects gen5"                not bash "$CMP" set pcie_speed gen5 2>/dev/null
check "set: fb_geometry rejects other values"       not bash "$CMP" set fb_geometry on 2>/dev/null
bash "$CMP" set gen2_enable false
check "set: old gen2_enable maps to pcie_speed"     grep -qx 'pcie_speed=off' "$T/flash/settings.cfg"
check "set: card_pcie_<bus> accepts gen3"           eval 'bash "$CMP" set card_pcie_0a gen3 && grep -qx card_pcie_0a=gen3 "$T/flash/settings.cfg"'
check "set: card_pcie_<bus> default removes it"     eval 'bash "$CMP" set card_pcie_0a default && not grep -q card_pcie_0a "$T/flash/settings.cfg"'
check "set: card_pcie_<bus> accepts gen4"           eval 'bash "$CMP" set card_pcie_0a gen4 && grep -qx card_pcie_0a=gen4 "$T/flash/settings.cfg"'
check "set: card_pcie rejects gen5 and bad buses"   eval 'not bash "$CMP" set card_pcie_0a gen5 2>/dev/null && not bash "$CMP" set card_pcie_zz gen3 2>/dev/null && not bash "$CMP" set card_pcie_1 gen3 2>/dev/null'
check "set: card_fb_<bus> accepts off"              bash "$CMP" set card_fb_0a off
check "set: driver_channel only stable or testing"  eval 'bash "$CMP" set driver_channel testing && not bash "$CMP" set driver_channel beta 2>/dev/null'

reset; card 8gb; publish 615.71.09 v0.5 8gb; mkdir -p "$T/flash"
check "set: rejects bad values"                     not bash "$CMP" set card_profile 12gb 2>/dev/null
check "set: rejects unknown keys"                   not bash "$CMP" set foo bar 2>/dev/null
bash "$CMP" set update_check false
check "set: update_check=false removes cron"        not grep -q cmp.sh "$T/crontab" 2>/dev/null

bash "$CMP" uninstall >/dev/null
check "uninstall: flash and tmp state removed"      [ ! -e "$T/flash" ] && [ ! -e "$T/run" ]

echo
if [ "$FAILS" = 0 ]; then echo "all tests passed"; else echo "$FAILS test(s) failed"; exit 1; fi
