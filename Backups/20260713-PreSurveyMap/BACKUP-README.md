# Backup 2026-07-13 — Pre-SurveyMap snapshot

Taken immediately BEFORE implementing the sensor-fusion "Survey mode" (ARKit/pedometer +
RSSI localization) in the Soteria app. To revert the app, copy `03_iOSApp/Soteria/` from
here back over the live tree.

## Provenance / caveats (Proton Drive kept some files hostage)

- **`03_iOSApp/Soteria/` — AUTHORITATIVE.** Finder-duplicated from the live tree; all
  source files, `project.pbxproj`, and both Info.plists verified byte-identical
  (`cmp`) at backup time. App state: v3.5 (2026-07-13 10:39), incl. the mesh-map
  readability rework. This is the only tree the Survey work modifies.
- **`04_SoteriaInject/`, `CLAUDE.md` — AUTHORITATIVE** (copied + intact; CLAUDE.md is the
  pre-survey-docs version, v3.5-era).
- **`01_Band/src/main.c`, `01_Band_nRF52/src/main.cpp` — AUTHORITATIVE** (copied from the
  live tree, `cmp`-verified). These carry the 2026-07-13 mesh + starvation-fix state.
- **Firmware config files (`platformio.ini`, `sdkconfig.*`, `CMakeLists.txt`, READMEs) —
  BACKFILLED from the staging build dirs** (`~/.claude/jobs/0955e3e9/tmp/band_*_build/`),
  because the live copies were Proton-evicted and unreadable (EPERM) at backup time.
  Staging is what actually built the images flashed on all four boards. KNOWN DIFFERENCE:
  live `01_Band/platformio.ini` says `BAND_LIGHT_SLEEP=1`; this backup's (staging) copy
  says `=0` — the flashed configuration. The `include/lib/test` READMEs are PlatformIO
  boilerplate and were not recoverable (placeholder dirs kept).
- **NOT in this backup** (Proton-evicted, unreadable by every tool tried — rsync, cp,
  ditto, Finder): `05_PCB/SoteriaBand/DESIGN.md` (known issue, see memory
  `pcb-reva-pending-decisions`), `soteria-icon-1024-light.png`, the `.pages` manifesto.
  None of these are code and none are touched by the Survey work.
