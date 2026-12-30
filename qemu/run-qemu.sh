#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Scorpions CUDA — QEMU/OVMF smoke-test harness (test fixture, not shipped).
#
# Boots an ESP tree under OVMF and prints the serial console, stripped of the
# firmware's ANSI/box-drawing noise. Everything lives on E: by design.
#
# Usage: ./run-qemu.sh <esp-dir> [timeout-seconds] [second-esp-dir]
#
# A second ESP dir attaches a second volume, so cross-volume chainload and the
# own-volume exclusion can be exercised (upstream issue #135 runs this shape:
# loader on its own disk, OS loader on the system disk).
#
# Notes:
#  - OVMF here is CODE-only (no x86_64 vars file ships with QEMU for Windows),
#    so there is no vars pflash and OVMF falls back to EMU Variable FVB:
#    variables work but do not persist across runs. A zero/0xFF-filled vars
#    file does NOT work - OVMF asserts VariableStore->Size == VariableStoreLength.
#  - A timeout exit (124) is normal: after the chain returns, OVMF drops to its
#    boot menu and sits there until killed. Judge the run by the serial log.

set -u

QEMU_DIR=${QEMU_DIR:-E:/tools/qemu}
ESP=${1:?usage: run-qemu.sh <esp-dir> [timeout-seconds]}
SECS=${2:-60}
ESP2=${3:-}
OUT="$(dirname "$0")/out"
mkdir -p "$OUT"

# QEMU is a Windows binary: hand it drive-letter paths, not /e/... ones.
esp_win=$(cd "$ESP" && pwd -W 2>/dev/null || echo "$ESP")
DISK2=()
if [ -n "$ESP2" ]; then
    esp2_win=$(cd "$ESP2" && pwd -W 2>/dev/null || echo "$ESP2")
    DISK2=(-drive "file=fat:rw:$esp2_win,format=raw,if=ide")
fi

: > "$OUT/serial.log"
: > "$OUT/ovmf-debug.log"

timeout "$SECS" "$QEMU_DIR/qemu-system-x86_64.exe" \
  -machine q35 -m 512 -accel tcg \
  -drive "if=pflash,unit=0,format=raw,readonly=on,file=$QEMU_DIR/share/edk2-x86_64-code.fd" \
  -drive "file=fat:rw:$esp_win,format=raw,if=ide" \
  ${DISK2[@]+"${DISK2[@]}"} \
  -display none \
  -serial "file:$(cd "$OUT" && pwd -W)/serial.log" \
  -debugcon "file:$(cd "$OUT" && pwd -W)/ovmf-debug.log" \
  -global isa-debugcon.iobase=0x402 \
  -no-reboot > "$OUT/qemu.stdout" 2> "$OUT/qemu.stderr"
rc=$?

echo "--- qemu exit: $rc  (124 = hit the ${SECS}s cap, usually fine)"
if [ -s "$OUT/qemu.stderr" ]; then
    echo "--- qemu stderr:"
    head -20 "$OUT/qemu.stderr"
fi
echo "--- serial console:"
# Drop ANSI escapes, then the firmware's box-drawing menu, then blank lines.
sed -e 's/\x1b\[[0-9;=]*[A-Za-z]//g' -e 's/\x1b[=>]//g' "$OUT/serial.log" \
  | tr -d '\r' \
  | sed -e 's/[\xe2][\x94-\x95][\x80-\xbf]//g' \
  | grep -vE '^[[:space:]]*$' \
  | grep -vE 'to move selection|ENTER to select|ESC to exit|Please select boot device|EFI Firmware Setup|EFI Internal Shell|UEFI QEMU HARDDISK'
exit "$rc"
