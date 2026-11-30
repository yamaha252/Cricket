#!/bin/sh
# Send input-simulation commands to the nRF54L15 DK shell on VCOM1 (inputs.c).
# Usage: firmware/dk-sim.sh "sim vin on" "sim armed on" "sim vin off"
# Commands: sim vin on|off, sim armed on|off, sim msp <bits>|off, sim impact,
#           sim freefall, sim vibration on|off, sim btn short|hold <s>.
# The port is the DK's second VCOM (CRICKET_DK_PORT overrides it); read the
# log with any terminal on the same port, 115200 8N1.
set -e
PORT=${CRICKET_DK_PORT:-$(ls /dev/cu.usbmodem*3 2>/dev/null | head -1)}
[ -c "$PORT" ] || { echo "dk-sim.sh: DK VCOM1 not found, set CRICKET_DK_PORT" >&2; exit 1; }
stty -f "$PORT" 115200 raw -echo 2>/dev/null || true
for cmd in "$@"; do
  printf '%s\r' "$cmd" > "$PORT"
  sleep 0.3
done
