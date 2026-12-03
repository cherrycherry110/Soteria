# tools — Mac-side BLE mesh sniffers

Python scripts (need `bleak`: `pip install bleak` in any venv outside the Proton tree) that use
the Mac's own Bluetooth radio to observe the band mesh on air. Used 2026-07-13 to diagnose and
verify the BNDN/BNDI starvation fix (the 5 s guarantee deadlines); keep for the still-pending
4-band saturation retest.

- `mesh_sniff.py` — ~18 s capture; collects unique mfr payloads per advertiser, then decodes
  and prints each with its count. Good for a quick "who is emitting what" snapshot. The
  BAND line's `batt=` field shows the decoded percent, suffixed `?` when the band is
  broadcasting a SAADC estimate because its MAX17048 is not answering.
- `mesh_sniff_long.py` — 60 s capture; live-prints every BAND/BNDI/BNDN packet with a
  timestamp and per-originator packet-type counts at the end. Good for verifying emission
  cadence (e.g. BNDN every ~3 s per band, BNDI fragments cycling) under relay load.
- `battlog_pull.py` — captures the endurance log off the board over USB serial (needs pyserial,
  which the PlatformIO venv already has; no bleak, no Bluetooth). Sends `?` then `d` and writes
  `FieldLogs/Soteria-Battlog_<stamp>.txt`, which is exactly what `battlog_plot.py` consumes. It
  is **read-only** — it never sends `x` (erase) or a state command. Warns if the dump looks
  truncated or if the board reports `state=ACTIVE` while bus-powered.
  **Before plugging in: put the band in STANDBY from the phone, and only pull AFTER a run ends**
  — a band left in SOS boots back into ACTIVE, which is the documented macOS-freeze trigger, and
  USB feeds VDDH from VBUS so a mid-run dump recharges the cell and pollutes the experiment.
- `battlog_plot.py` — battery endurance-log post-processor (no Bluetooth, no bleak): feed it a
  serial capture containing the firmware's `d` dump, it ignores the noise, stitches the boot-marker
  reboot segments into one timeline, and writes `<name>.csv` plus `<name>.png` when matplotlib
  is installed (pure stdlib otherwise). It prints one line per segment with its build and period.
  **The period is read from the dump itself** on stamped builds: each boot marker is
  `B,<boot>,<build>,<period_min>`, and the period only spaces reboot segments apart (within-segment
  time comes from the logged `t_min`). Legacy captures (builds up to `3dbe811`, bare `B,<boot>`)
  carry no period, so for those segments the script takes `--period`, else the capture's
  `battlog_period=` status line (the pull-time build), else 5 min with a warning. A wrong value
  silently stretched or squashed one chart before; a `--period` that contradicts a stamped marker
  is now reported and ignored. Legacy cadences: up to `0952024` 5 min, `2705aea`/`3dbe811` 10 min.
  Note `battlog_t=` in `?` is minutes *since boot*, not the period.
- `build_stamp.py` — not a Mac tool: the PlatformIO `extra_scripts` hook that defines
  `BAND_BUILD_ID` (short HEAD SHA, `-dirty` when `src/`/`platformio.ini`/the script differ from it,
  `unknown` without git) and `BAND_BUILD_ENV` (the PlatformIO env). The firmware prints them as
  `build=` and `env=` in `?` and writes the build into every `/battlog` boot marker.

**Offset note:** **bleak** strips the 2-byte company ID (0xFFFF) from manufacturer data (it
becomes the `manufacturer_data` dict key), so all offsets in these scripts are **2 less** than
the on-air tables in AGENT.md (`m[0:4]` = magic, BAND state at `m[4]`, mesh header from
`m[10]`). Not a contract mismatch — and note this is bleak's normalization, NOT CoreBluetooth's:
the iOS apps receive the company ID in-payload and use the on-air table offsets unchanged.

Run with cwd outside the Proton tree (see AGENT.md / memory: Proton dir enumeration EPERMs),
e.g. `cd /tmp && <venv>/bin/python "<this folder>/mesh_sniff_long.py"`. macOS will prompt for
Bluetooth permission on first run of the host terminal.

Both scripts' pure parse functions (`mesh_sniff.decode`, `mesh_sniff_long.classify`) are
importable without bleak (the scan only starts under `__main__`), and are regression-tested
against the shared golden packets in `TestVectors/` at the repo root:
`python3 TestVectors/test_contract_vectors.py`. Run that after touching any payload offsets
here.
