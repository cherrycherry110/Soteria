#!/usr/bin/env python3
"""Battery endurance-log post-processor for the Soteria band.

The nRF52 firmware appends one CSV line per sample period to InternalFS
("/battlog", rotating to "/battlog.old"):

    <t_min>,<vddh_mV>,<vdd_mV>,<pct>,<S|A|I>

(10-min period since build 2705aea, 5 min through 0952024) plus a marker on
every boot, where t restarts at 0 -- a brownout at end-of-discharge looks
exactly like that:

    B,<boot_id>,<build>,<period_min>    stamped builds (after 3dbe811)
    B,<boot_id>                         builds up to and including 3dbe811

Serial key 'd' dumps both files oldest-first; capture that monitor output to a
text file (battlog_pull.py does exactly that) and feed it here. Any non-log
noise in the capture is ignored.

This script stitches the reboot segments into one monotonic timeline, writes
<name>.csv, and -- when matplotlib is importable -- <name>.png with VDDH
(battery) mV, VDD mV, the broadcast percentage (255 = unknown/external power,
plotted as gaps), boot markers as dashed verticals (labelled with the build
wherever it changes), and ACTIVE-state samples highlighted.

Segment spacing: within a segment, time is the logged t_min. The off-power time
BETWEEN segments is unrecorded, so each new segment starts one sample period
after the previous segment's last sample. That period comes, per segment, from
  1. the segment's own boot marker (stamped builds) -- authoritative;
  2. --period, for legacy markers that carry no period;
  3. `battlog_period=<n>min` from a serial `?` line in the capture (the
     pull-time build; battlog_pull.py records one before the dump);
  4. 5 min, with a warning.
A --period that contradicts a stamped marker is reported and ignored, so the
flag can no longer silently mis-stitch a stamped capture.

Usage:  python3 battlog_plot.py <capture.txt> [-o <prefix>] [--period <min>]

Pure stdlib apart from the optional matplotlib; no bleak needed.
"""

import argparse
import csv
import re
import sys

SAMPLE_RE = re.compile(r"^(\d+),(\d+),(\d+),(\d+),([SAI])$")
# Legacy "B,<boot>" or stamped "B,<boot>,<build>,<period_min>".
BOOT_RE = re.compile(r"^B,(\d+)(?:,([^,\s]+),(\d+))?$")
# Serial `?` reports the running build's real cadence (both status paths
# since 3dbe811).
STATUS_PERIOD_RE = re.compile(r"battlog_period=(\d+)min")

# Last resort for legacy markers only. Builds up to 0952024 logged every 5 min,
# 2705aea/3dbe811 every 10 -- a legacy capture cannot tell them apart, which is
# exactly the trap the stamped marker closes.
LEGACY_DEFAULT_PERIOD_MIN = 5


def parse(path, period_min=None):
    """Return (rows, segments, notes).

    rows      dicts with a stitched global t_min.
    segments  one dict per boot segment, in order: start (global t_min),
              boot (int; -1 = inferred because t went backwards without a
              marker; None = samples before the first marker), build (str or
              None), period (min), period_source ("marker", "--period",
              "status line", "default", or "previous segment").
    notes     warnings worth printing.
    """
    with open(path, encoding="utf-8", errors="replace") as f:
        lines = [raw.strip() for raw in f]

    status_periods = [int(m.group(1)) for m in map(STATUS_PERIOD_RE.search, lines) if m]
    status_period = status_periods[-1] if status_periods else None

    def unmarked_period():
        if period_min is not None:
            return period_min, "--period"
        if status_period is not None:
            return status_period, "status line"
        return LEGACY_DEFAULT_PERIOD_MIN, "default"

    rows, segments, notes = [], [], []
    last_global = None
    prev_local = None

    def open_segment(boot, build, period, source):
        # The previous segment's own period spaces the gap: its next sample
        # would have been due one period after its last one.
        start = 0
        if last_global is not None:
            start = last_global + (segments[-1]["period"] if segments else unmarked_period()[0])
        segments.append({"start": start, "boot": boot, "build": build,
                         "period": period, "period_source": source})

    for line in lines:
        m = BOOT_RE.match(line)
        if m:
            boot, build, marker_period = int(m.group(1)), m.group(2), m.group(3)
            if marker_period is not None:
                period, source = int(marker_period), "marker"
                if period_min is not None and period_min != period:
                    notes.append(f"--period {period_min} contradicts boot marker B,{boot} "
                                 f"(build {build}, {period} min) -- using the marker")
            else:
                period, source = unmarked_period()
            open_segment(boot, build, period, source)
            prev_local = None
            continue
        m = SAMPLE_RE.match(line)
        if not m:
            continue
        t_local = int(m.group(1))
        if not segments:
            # Samples before any marker (e.g. a clipped capture).
            open_segment(None, None, *unmarked_period())
        elif prev_local is not None and t_local < prev_local:
            # Marker lost but time went backwards: treat it as a reboot of the
            # same firmware.
            prev = segments[-1]
            open_segment(-1, prev["build"], prev["period"], "previous segment")
        prev_local = t_local
        t_global = segments[-1]["start"] + t_local
        last_global = t_global
        rows.append({
            "t_min": t_global,
            "vddh_mv": int(m.group(2)),
            "vdd_mv": int(m.group(3)),
            "pct": int(m.group(4)),
            "state": m.group(5),
        })

    if any(s["period_source"] == "default" for s in segments):
        notes.append(f"legacy boot marker(s) carry no period and neither --period nor a "
                     f"`battlog_period=` status line was found -- assumed "
                     f"{LEGACY_DEFAULT_PERIOD_MIN} min; pass --period to override")
    if any(s["period_source"] == "status line" for s in segments):
        notes.append(f"legacy boot marker(s) carry no period -- used {status_period} min from "
                     f"the capture's `battlog_period=` (the pull-time build); pass --period "
                     f"if older segments came from a different build")
    return rows, segments, notes


def write_csv(rows, path):
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["t_min", "vddh_mv", "vdd_mv", "pct", "state"])
        w.writeheader()
        w.writerows(rows)


def plot(rows, segments, path):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("matplotlib not installed -> skipping the PNG (CSV is written; "
              "pip install matplotlib for the chart)")
        return False

    h = [r["t_min"] / 60.0 for r in rows]
    vddh = [r["vddh_mv"] for r in rows]
    vdd = [r["vdd_mv"] for r in rows]
    pct = [r["pct"] if r["pct"] != 255 else None for r in rows]

    fig, ax = plt.subplots(figsize=(11, 5))
    ax.plot(h, vddh, color="tab:blue", lw=1.2, label="VDDH (battery) mV")
    ax.plot(h, vdd, color="tab:gray", lw=0.8, alpha=0.7, label="VDD (regulator) mV")
    act = [(x, y) for x, y, r in zip(h, vddh, rows) if r["state"] == "A"]
    if act:
        ax.scatter([a[0] for a in act], [a[1] for a in act],
                   s=10, color="tab:red", zorder=3, label="ACTIVE (SOS)")
    shown_build = None
    for seg in segments:
        if seg["boot"] is None:
            continue   # samples before the first marker: no reboot to draw
        x = seg["start"] / 60.0
        ax.axvline(x, color="k", ls="--", lw=0.6, alpha=0.4)
        if seg["build"] and seg["build"] != shown_build:
            ax.text(x, 1.0, " " + seg["build"], transform=ax.get_xaxis_transform(),
                    rotation=90, va="top", ha="right", fontsize=6, alpha=0.6)
            shown_build = seg["build"]
    ax.set_xlabel("hours since test start")
    ax.set_ylabel("mV")
    ax.grid(alpha=0.3)

    ax2 = ax.twinx()
    ax2.plot(h, pct, color="tab:green", lw=1.0, alpha=0.8, label="broadcast %")
    ax2.set_ylabel("battery %")
    ax2.set_ylim(0, 105)

    lines1, labels1 = ax.get_legend_handles_labels()
    lines2, labels2 = ax2.get_legend_handles_labels()
    ax.legend(lines1 + lines2, labels1 + labels2, loc="lower left", fontsize=8)
    ax.set_title("Soteria band battery endurance log")
    fig.tight_layout()
    fig.savefig(path, dpi=150)
    print(f"wrote {path}")
    return True


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("capture", help="serial capture containing the 'd' dump")
    ap.add_argument("-o", "--output", help="output prefix (default: capture name)")
    ap.add_argument("--period", type=int, default=None,
                    help="sample period in minutes for LEGACY boot markers "
                         "('B,<boot>' without a period); stamped markers carry "
                         "their own and win. Default: the capture's "
                         "battlog_period= status line, else "
                         f"{LEGACY_DEFAULT_PERIOD_MIN}")
    args = ap.parse_args()

    rows, segments, notes = parse(args.capture, args.period)
    if not rows:
        sys.exit("no battery-log lines found in the capture "
                 "(expected '<t>,<mV>,<mV>,<pct>,<S|A|I>' rows from the 'd' dump)")

    for note in notes:
        print(f"WARNING: {note}")
    for seg in segments:
        boot = {None: "(before first marker)", -1: "B,? (marker lost)"}.get(
            seg["boot"], f"B,{seg['boot']}")
        print(f"  segment {boot:<22} build={seg['build'] or '?':<14} "
              f"period={seg['period']} min ({seg['period_source']})")

    prefix = args.output or re.sub(r"\.[^.]*$", "", args.capture)
    write_csv(rows, prefix + ".csv")
    n_days = rows[-1]["t_min"] / 1440.0
    periods = sorted({s["period"] for s in segments})
    cadence = "/".join(str(p) for p in periods)
    n_markers = sum(1 for s in segments if s["boot"] is not None)
    print(f"{len(rows)} samples over {n_days:.2f} days "
          f"(at {cadence}-min cadence), "
          f"{n_markers} boot marker(s); wrote {prefix}.csv")
    plot(rows, segments, prefix + ".png")


if __name__ == "__main__":
    main()
