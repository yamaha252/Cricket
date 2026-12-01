#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Flight controller stand-in for MSP tests on the nRF54L15 DK.

The DK's UART30 (P0.00 TX, P0.01 RX) is wired to its first virtual COM port,
so this script on the Mac answers the tag's MSP requests like Betaflight:
MSP_FC_VARIANT, MSP_BOXIDS, MSP_STATUS, MSP_RAW_GPS. Build the DK firmware with
msp-dk.overlay (firmware/README.md), then:

    firmware/fake-fc.py                      # disarmed, GPS fix
    firmware/fake-fc.py --armed --rxloss     # start armed without RC link
    firmware/fake-fc.py --garbage            # bytes that are not MSP

While it runs, type a line and Enter to change the state:
    armed on|off, beeper on|off, failsafe on|off, rxloss on|off, gps on|off,
    speed <cm/s>, mute on|off (stop answering), quit
"""
import argparse
import glob
import os
import select
import struct
import sys
import termios
import time

MSP_FC_VARIANT, MSP_STATUS, MSP_RAW_GPS, MSP_BOXIDS = 2, 101, 106, 119
# Permanent box ids in the order this FC reports them: the index is the flag bit
BOXIDS = [0, 1, 2, 13, 27]  # ARM, ANGLE, HORIZON, BEEPER, FAILSAFE
BIT_ARM, BIT_BEEPER, BIT_FAILSAFE = 0, 3, 4
ARMING_DISABLED_RX_FAILSAFE = 1 << 2


def open_port(path):
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    attrs = termios.tcgetattr(fd)
    attrs[0] = attrs[1] = attrs[3] = 0  # raw: no input, output or local processing
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    attrs[4] = attrs[5] = termios.B115200
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    return fd


def frame(cmd, payload):
    crc = len(payload) ^ cmd
    for b in payload:
        crc ^= b
    return b"$M>" + bytes([len(payload), cmd]) + payload + bytes([crc])


def answer(cmd, st):
    if cmd == MSP_FC_VARIANT:
        return frame(cmd, b"BTFL")
    if cmd == MSP_BOXIDS:
        return frame(cmd, bytes(BOXIDS))
    if cmd == MSP_STATUS:
        flags = (st["armed"] << BIT_ARM) | (st["beeper"] << BIT_BEEPER) | (st["failsafe"] << BIT_FAILSAFE)
        disable = ARMING_DISABLED_RX_FAILSAFE if st["rxloss"] else 0
        # cycle time, i2c errors, sensors, mode flags, profile, load, gyro cycle,
        # extra flag byte count, arming disable flag count, arming disable flags
        return frame(cmd, struct.pack("<HHHIBHHBBI", 125, 0, 0x21, flags, 0, 10, 125, 0, 26, disable))
    if cmd == MSP_RAW_GPS:
        fix, sats = (2, 11) if st["gps"] else (0, 0)
        # fix, satellites, lat, lon (1e-7 deg), altitude m, ground speed cm/s, course
        return frame(cmd, struct.pack("<BBiiHHH", fix, sats, 512345678, 712345678, 120, st["speed"], 0))
    return b"$M!" + bytes([0, cmd, cmd])  # not supported


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", help="serial port (default: the DK's first VCOM)")
    for flag in ("armed", "beeper", "failsafe", "rxloss"):
        ap.add_argument("--" + flag, action="store_true")
    ap.add_argument("--no-gps", action="store_true")
    ap.add_argument("--garbage", action="store_true", help="answer with bytes that are not MSP")
    args = ap.parse_args()

    port = args.port or next(iter(sorted(glob.glob("/dev/cu.usbmodem*1"))), None)
    if not port:
        sys.exit("fake-fc: no DK serial port found, give --port")
    st = {"armed": args.armed, "beeper": args.beeper, "failsafe": args.failsafe, "rxloss": args.rxloss,
          "gps": not args.no_gps, "speed": 0, "mute": False}
    fd = open_port(port)
    print(f"fake-fc on {port}: {st}", flush=True)

    buf = b""
    typed = b""
    requests = 0
    last_report = time.time()
    while True:
        ready, _, _ = select.select([fd, sys.stdin], [], [], 1.0)
        if sys.stdin in ready:
            # read the descriptor itself: a buffered readline() would keep the
            # second of two lines sent together until the next one arrives
            data = os.read(sys.stdin.fileno(), 1024)
            if not data:
                break
            typed += data
            *lines, typed = typed.split(b"\n")
            for line in lines:
                words = line.decode(errors="replace").split()
                if not words:
                    continue
                if words[0] == "quit":
                    return
                if words[0] == "speed" and len(words) == 2 and words[1].isdigit():
                    st["speed"] = int(words[1])
                elif words[0] in st and words[0] != "speed" and len(words) == 2:
                    st[words[0]] = words[1] == "on"
                else:
                    print(f"unknown: {line.decode(errors='replace')}", flush=True)
                    continue
                print(f"state: {st}", flush=True)
        if fd in ready:
            buf += os.read(fd, 256)
            # request: $M< size cmd [payload] crc
            while True:
                at = buf.find(b"$M<")
                if at < 0:
                    buf = buf[-2:]
                    break
                if len(buf) < at + 6:
                    buf = buf[at:]
                    break
                size, cmd = buf[at + 3], buf[at + 4]
                if len(buf) < at + 6 + size:
                    buf = buf[at:]
                    break
                buf = buf[at + 6 + size:]
                requests += 1
                if st["mute"]:
                    continue
                os.write(fd, b"\x55\xaa\x00\xff" if args.garbage else answer(cmd, st))
        if time.time() - last_report >= 5:
            print(f"requests answered: {requests}", flush=True)
            last_report = time.time()


if __name__ == "__main__":
    main()
