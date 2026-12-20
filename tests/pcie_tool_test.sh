#!/bin/bash
# Tests for ci/tools/cmp-pcie-tool.c: builds it, then runs it against a fake sysfs whose resource0 is a plain file
# (mmap works the same on it) with setpci, dmesg and nvidia-smi stubbed. No hardware is touched.
# Usage: bash tests/pcie_tool_test.sh      Needs: bash, a C compiler (CC, default cc), od, dd.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAILS=0
check() { if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }
not() { ! "$@"; }

"${CC:-cc}" -std=gnu11 -O2 -Wall -Wextra -Werror "$ROOT/ci/tools/cmp-pcie-tool.c" -o "$T/tool" || { echo "FAIL build"; exit 1; }
echo "ok   builds with -Wall -Wextra -Werror"

# fake sysfs: card 0000:01:00.0 behind root port 0000:00:01.1
DEV="$T/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0"
mkdir -p "$DEV" "$T/sys/bus/pci/devices" "$T/bin"
ln -s "$DEV" "$T/sys/bus/pci/devices/0000:01:00.0"
BAR="$DEV/resource0"
poke() { # <offset> <32-bit value>, little endian
  local v=$(( $2 )); printf '%b' "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' $((v & 255)) $(((v >> 8) & 255)) $(((v >> 16) & 255)) $(((v >> 24) & 255)))" \
    | dd of="$BAR" bs=1 seek=$(( $1 )) conv=notrunc status=none; }
peek() { od -An -tx4 -j $(( $1 )) -N4 "$BAR" | tr -d ' \n'; }
card() { # a cold-booted burned card with the Gen4 gate open, at Gen3 x16
  rm -f "$BAR"; truncate -s $((0x824000)) "$BAR"; echo 0x20c2 > "$DEV/device"
  poke 0x820250 0; poke 0x820580 0; poke 0x82057c 0; poke 0x820520 0x14680000; poke 0x820084 0x00000001
  poke 0x88610 0x00000000; poke 0x8841c 0xc0005000; poke 0x8c2c0 0x00802ffd; poke 0x88ce4 0x00000003
  poke 0x88ce0 0x00000001; poke 0x8c1c0 0x00030000; poke 0x8c040 0x000c0000
  rm -f "$T/setpci.log" "$T/port-ue" "$T/lnksta" "$T/xid"
}
# setpci: reads from files (LnkSta 0103 = Gen3 x16, UE 0), writes logged; dmesg prints $T/xid Xid lines
cat > "$T/bin/setpci" <<'EOF'
#!/bin/bash
echo "$*" >> "$TT/setpci.log"
case "$*" in
  *=*) ;;
  "-s 0000:00:01.1 ECAP_AER+04.l") cat "$TT/port-ue" 2>/dev/null || echo 00000000 ;;
  *ECAP_AER*) echo 00000000 ;;
  *CAP_EXP+12.w) cat "$TT/lnksta" 2>/dev/null || echo 0103 ;;
  *) echo 0000 ;;
esac
EOF
cat > "$T/bin/dmesg" <<'EOF'
#!/bin/bash
for _ in $(seq "$(cat "$TT/xid" 2>/dev/null || echo 0)"); do echo "NVRM: Xid (PCI:0000:01:00): 79"; done
EOF
cat > "$T/bin/nvidia-smi" <<'EOF'
#!/bin/bash
cat "$TT/apps" 2>/dev/null
exit "$(cat "$TT/smi-rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$T/bin"/*
export PATH="$T/bin:$PATH" CMP_SYSFS="$T/sys" TT="$T"
run() { "$T/tool" "$@" > "$T/out" 2>&1; echo $? > "$T/rc"; }
rc() { [ "$(cat "$T/rc")" = "$1" ]; }
has() { grep -q "$1" "$T/out"; }

# ---------------------------------------------------------------- fuses
card; poke 0x820250 1; poke 0x820580 1; poke 0x82057c 1; poke 0x820520 0x16680000
run fuses 0000:01:00.0
check "fuses: stock card line"                     eval 'rc 0 && [ "$(cat "$T/out")" = "gen3_speed=00000001 boot_gen3=00000001 boot_gen23=00000001 magic_d=16680000" ]'
card; run fuses 0000:01:00.0
check "fuses: Gen4 card line"                      eval 'rc 0 && [ "$(cat "$T/out")" = "gen3_speed=00000000 boot_gen3=00000000 boot_gen23=00000000 magic_d=14680000" ]'
card; md5="$(md5sum < "$BAR")"; run fuses 0000:01:00.0
check "fuses: nothing written"                     [ "$(md5sum < "$BAR")" = "$md5" ]
check "fuses: no setpci"                           [ ! -e "$T/setpci.log" ]
card; echo 0x2082 > "$DEV/device"; run fuses 0000:01:00.0
check "fuses: refuses another card"                eval 'rc 1 && has "not a 10de:20c2"'
run fuses '0000:01:00.0;reboot'
check "fuses: refuses a malformed address"         eval 'rc 1 && has "not a PCI address"'
run fuses 0000:02:00.0
check "fuses: missing device"                      rc 1

# ---------------------------------------------------------------- e1
card; run e1 0000:01:00.0
check "e1: completes"                              eval 'rc 0 && has "done:"'
check "e1: VSEC_HIER |= 0x1001"                    [ "$(peek 0x88610)" = 00001001 ]
check "e1: PRIV_MISC_1 set 11,13 clr 12,14,30,31"  [ "$(peek 0x8841c)" = 00002800 ]
check "e1: CYA_0 clr 0,2,3,13,23"                  [ "$(peek 0x8c2c0)" = 00000ff0 ]
check "e1: 88CE4 low byte 0x14"                    [ "$(peek 0x88ce4)" = 00000014 ]
check "e1: 88CE0 bits 5:0 = 6"                     [ "$(peek 0x88ce0)" = 00000006 ]
check "e1: PL_LINK_RATE bits 19:16 = 4"            [ "$(peek 0x8c1c0)" = 00040000 ]
check "e1: LINK_CONFIG_0 bits 19:18 = 0"           [ "$(peek 0x8c040)" = 00000000 ]
check "e1: HASD set on the port, then the card" eval 'grep "CAP_EXP+30.w=0020:0020" "$T/setpci.log" | tr "\n" " " | grep -qx -- "-s 0000:00:01.1 CAP_EXP+30.w=0020:0020 -s 0000:01:00.0 CAP_EXP+30.w=0020:0020 "'
check "e1: never retrains"                         not grep -q "CAP_EXP+10.w" "$T/setpci.log"
check "e1: never writes target speed"              not grep -q "CAP_EXP+30.w=000" "$T/setpci.log"
check "e1: every write read back as stuck"         eval '[ "$(grep -c "(stuck)" "$T/out")" = 7 ]'
run e1 0000:01:00.0
check "e1: second run skips all seven"             eval 'rc 0 && [ "$(grep -c "^.* skip " "$T/out")" = 7 ]'

card; poke 0x82057c 1; md5="$(md5sum < "$BAR")"; run e1 0000:01:00.0
check "e1: GEN23 still set: refused"               eval 'rc 1 && has "PCIE_BOOT_GEN23_DISABLE reads 00000001"'
check "e1: GEN23 still set: nothing written"       [ "$(md5sum < "$BAR")" = "$md5" ]
card; poke 0x820084 0; md5="$(md5sum < "$BAR")"; run e1 0000:01:00.0
check "e1: DSOV bit 0 clear: refused, no write"    eval 'rc 1 && [ "$(md5sum < "$BAR")" = "$md5" ]'
card; echo 0102 > "$T/lnksta"; md5="$(md5sum < "$BAR")"; run e1 0000:01:00.0
check "e1: link at Gen2: refused, no write"        eval 'rc 1 && has "not Gen3 at both ends" && [ "$(md5sum < "$BAR")" = "$md5" ]'
card; echo ffff > "$T/lnksta"; run e1 0000:01:00.0
check "e1: link unreadable: refused"               eval 'rc 1 && has "(LOST/LOST)"'
card; echo "00000000:01:00.0" > "$T/apps"; md5="$(md5sum < "$BAR")"; run e1 0000:01:00.0; rm -f "$T/apps"
check "e1: compute process: refused, no write"     eval 'rc 1 && has "compute process" && [ "$(md5sum < "$BAR")" = "$md5" ]'
card; echo 9 > "$T/smi-rc"; md5="$(md5sum < "$BAR")"; run e1 0000:01:00.0; rm -f "$T/smi-rc"
check "e1: nvidia-smi failing: refused, no write"  eval 'rc 1 && has "nvidia-smi did not answer" && [ "$(md5sum < "$BAR")" = "$md5" ]'
card; poke 0x8c2c0 0xbadf1100; run e1 0000:01:00.0
check "e1: poisoned register: stops before it"     eval 'rc 2 && has "STOP before CYA_0" && [ "$(peek 0x8c2c0)" = badf1100 ] && [ "$(peek 0x88ce4)" = 00000003 ]'
card; echo 00004000 > "$T/port-ue"; run e1 0000:01:00.0
check "e1: port UE after write 7: exit 4"          eval 'rc 4 && has "port not healthy after write 7"'
# a new Xid after the first write: stop, nothing more written
card; cat > "$T/bin/dmesg" <<'EOF'
#!/bin/bash
[ -s "$TT/xidarm" ] && echo "NVRM: Xid (PCI:0000:01:00): 79"; [ "$(od -An -tx4 -j $((0x88610)) -N4 "$TT/sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0/resource0" | tr -d ' ')" = 00001001 ] && echo 1 > "$TT/xidarm"; exit 0
EOF
rm -f "$T/xidarm"; run e1 0000:01:00.0
check "e1: new Xid after a write: stops there"     eval 'rc 3 && has "STOP after VSEC_HIER" && [ "$(peek 0x8841c)" = c0005000 ]'

echo
if [ "$FAILS" = 0 ]; then echo "all tests passed"; else echo "$FAILS test(s) failed"; exit 1; fi
