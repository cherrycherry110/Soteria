#!/usr/bin/env python3
"""Pull the Soteria band's endurance log over USB serial into a capture file.

Automates the manual `pio device monitor` + '?' + 'd' dance so a finished run
is captured reproducibly instead of by copy-pasting a terminal buffer.

    <pio-venv>/bin/python battlog_pull.py [-p /dev/cu.usbmodemXXXX] [-o out.txt]

Writes the raw capture (status block + the full 'd' dump) to
FieldLogs/Soteria-Battlog_<YYYY-MM-DD_HHMM>.txt by default, which is exactly
what battlog_plot.py expects as input.

SAFETY — read before plugging the board in:
  * Put the band in STANDBY from the phone BEFORE connecting USB. A band left
    in SOS boots straight back into ACTIVE, and ACTIVE while bus-powered is the
    documented macOS-freeze trigger (AGENT.md).
  * Pull only AFTER the run has ended. USB feeds VDDH from VBUS and recharges
    the cell, so any dump taken mid-run pollutes the experiment.
  * This script never sends 'x' (erase) and never sends 's'/'w' (state changes).
    It only reads. Arm the next run explicitly, as a separate deliberate step.
"""

import argparse
import glob
import os
import sys
import time

try:
    import serial  # pyserial; present in the PlatformIO venv
except ImportError:
    sys.exit("pyserial not found — run with the PlatformIO venv python, e.g.\n"
             "  ~/.platformio/penv/bin/python battlog_pull.py")

BAUD = 115200
DUMP_END = "---- dump end ----"


def pick_port(explicit):
    if explicit:
        return explicit
    ports = sorted(glob.glob("/dev/cu.usbmodem*"))
    if not ports:
        sys.exit("no /dev/cu.usbmodem* found — is the board plugged in?")
    if len(ports) > 1:
        sys.exit("multiple usbmodem ports found, pass -p explicitly:\n  "
                 + "\n  ".join(ports))
    return ports[0]


def read_until(ser, sentinel, timeout_s):
    """Accumulate serial text until sentinel appears or timeout elapses."""
    buf, deadline = "", time.time() + timeout_s
    while time.time() < deadline:
        chunk = ser.read(4096).decode("utf-8", errors="replace")
        if chunk:
            buf += chunk
            if sentinel and sentinel in buf:
                # let any trailing bytes land
                time.sleep(0.3)
                buf += ser.read(8192).decode("utf-8", errors="replace")
                break
        else:
            time.sleep(0.1)
    return buf


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("-p", "--port", help="serial port (default: sole /dev/cu.usbmodem*)")
    ap.add_argument("-o", "--output", help="capture path (default: FieldLogs/Soteria-Battlog_<stamp>.txt)")
    ap.add_argument("--timeout", type=float, default=90.0,
                    help="seconds to wait for the dump to finish (default 90)")
    args = ap.parse_args()

    port = pick_port(args.port)
    out = args.output
    if not out:
        here = os.path.dirname(os.path.abspath(__file__))
        stamp = time.strftime("%Y-%m-%d_%H%M")
        out = os.path.join(here, os.pardir, "FieldLogs", f"Soteria-Battlog_{stamp}.txt")
        out = os.path.normpath(out)

    print(f"port   : {port}")
    print(f"capture: {out}")

    with serial.Serial(port, BAUD, timeout=0.5) as ser:
        time.sleep(1.5)          # let the CDC port settle after open
        ser.reset_input_buffer()

        ser.write(b"?")          # status block — firmware identification
        ser.flush()
        status = read_until(ser, "feedback=", 10.0)

        ser.write(b"d")          # the endurance-log dump
        ser.flush()
        dump = read_until(ser, DUMP_END, args.timeout)

    text = status + dump
    with open(out, "w", encoding="utf-8") as f:
        f.write(text)

    samples = sum(1 for line in text.splitlines()
                  if line.strip().count(",") == 4 and line.strip()[0].isdigit())
    boots = sum(1 for line in text.splitlines() if line.strip().startswith("B,"))
    print(f"\nwrote {out}\n  {samples} sample line(s), {boots} boot marker(s)")

    if DUMP_END not in text:
        print("\n⚠️  dump-end sentinel NOT seen — the capture may be truncated.\n"
              "    Re-run with a larger --timeout before using this data.")
    if "state=ACTIVE" in text:
        print("\n⚠️  board reports state=ACTIVE while bus-powered — this is the\n"
              "    macOS-freeze condition. Drop it to STANDBY from the phone.")

    for line in text.splitlines():
        if line.startswith("[status]") or "feedback=" in line:
            print("\nstatus snapshot (record this with the result):")
            print("  " + line.strip())
            break


if __name__ == "__main__":
    main()
