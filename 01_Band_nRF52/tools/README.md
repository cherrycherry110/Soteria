# tools — Mac-side BLE mesh sniffers

Python scripts (need `bleak`: `pip install bleak` in any venv outside the Proton tree) that use
the Mac's own Bluetooth radio to observe the band mesh on air. Used 2026-07-13 to diagnose and
verify the BNDN/BNDI starvation fix (the 5 s guarantee deadlines); keep for the still-pending
4-band saturation retest.

- `mesh_sniff.py` — ~18 s capture; collects unique mfr payloads per advertiser, then decodes
  and prints each with its count. Good for a quick "who is emitting what" snapshot.
- `mesh_sniff_long.py` — 60 s capture; live-prints every BAND/BNDI/BNDN packet with a
  timestamp and per-originator packet-type counts at the end. Good for verifying emission
  cadence (e.g. BNDN every ~3 s per band, BNDI fragments cycling) under relay load.

**Offset note:** **bleak** strips the 2-byte company ID (0xFFFF) from manufacturer data (it
becomes the `manufacturer_data` dict key), so all offsets in these scripts are **2 less** than
the on-air tables in CLAUDE.md (`m[0:4]` = magic, BAND state at `m[4]`, mesh header from
`m[10]`). Not a contract mismatch — and note this is bleak's normalization, NOT CoreBluetooth's:
the iOS apps receive the company ID in-payload and use the on-air table offsets unchanged.

Run with cwd outside the Proton tree (see CLAUDE.md / memory: Proton dir enumeration EPERMs),
e.g. `cd /tmp && <venv>/bin/python "<this folder>/mesh_sniff_long.py"`. macOS will prompt for
Bluetooth permission on first run of the host terminal.

Both scripts' pure parse functions (`mesh_sniff.decode`, `mesh_sniff_long.classify`) are
importable without bleak (the scan only starts under `__main__`), and are regression-tested
against the shared golden packets in `TestVectors/` at the repo root:
`python3 TestVectors/test_contract_vectors.py`. Run that after touching any payload offsets
here.
