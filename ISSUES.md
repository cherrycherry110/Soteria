# Open Engineering Issues

This file records the main technical issues to address in future Soteria work.

## 1. Missing automated regression tests — FIRST STEP DONE 2026-07-27, remainder open

There is no maintained firmware test suite or iOS test target. The BLE contract is duplicated across the nRF52840 firmware, `BLEScanner`, `InjectScanner`, and the Python mesh sniffers, so packet or state-machine changes can drift silently.

**Done 2026-07-27:** shared golden packet vectors for `BAND`, `BNDI`, and `BNDN` now live in `TestVectors/` (`ble_contract_vectors.json`) with a dependency-free host harness (`python3 TestVectors/test_contract_vectors.py`) that regression-tests a reference parser plus the mesh sniffers' real `decode`/`classify` (the sniffers were made importable for this; CLI behavior unchanged). All 10 vectors pass.

**Still open:** executing the Swift parsers and firmware builders against the same vectors (needs an XCTest target / `pio test -e band_nrf52` native tests), then tests for command precedence, SOS lockout, identity fragmentation, persistence recovery, deduplication, TTL, and scheduler fairness.

## 2. Four-band mesh saturation retest is pending — BLOCKED on hardware session

The BNDI/BNDN starvation fix has not yet received the documented four-band saturation retest. The fixed-size relay queue and deduplication cache may still drop traffic under dense load.

The retest should verify wake latency, own-beacon cadence, BNDI/BNDN service within the intended deadlines, queue loss, reset-inhibit behavior, and power-cycle recovery. Use `01_Band_nRF52/tools/mesh_sniff_long.py` to capture the over-the-air results.

## 3. Large Swift source files — RELOCATION PASS DONE 2026-07-27, restructuring still gated

**Done 2026-07-27 (pure relocations, compile-verified, zero logic changes).** Whole top-level types were moved into files named after themselves. Nothing was rewritten, no access level changed except `InjectBandRow` (`private` → internal, required by the move) and no `fileprivate` existed to entangle the splits.

- `ContentView.swift` 1498 → 660: extracted `BuildInfo.swift`, `AppModeSwitcher.swift` (+`AppMode`, `AppModePicker`), `BandSortMenu.swift` (+`BandSortOption`), `SOSDomeButton.swift` (+`SOSHaptics`), `SignalScale.swift` (+`PersonIdentity.abbreviatedName`), `BandRow.swift`.
- `InjectView.swift` 1021 → 352: extracted `IdentityDraft.swift`, `InjectBandRow.swift`.
- `BLEScanner.swift` 1177 → 1107: extracted `BandModels.swift` (`PersonIdentity`, `DiscoveredBand`, `MeshEdge`).
- `InjectScanner.swift` 929 → 875: extracted `InjectModels.swift` (`BandState`, `InjectBand`, `InjectionStatus`).

Filesystem-synchronized groups picked the new files up with no `.xcodeproj` edit. `xcodebuild build -scheme Soteria` succeeded after each pass.

**Still open, and still gated on issue 1's remaining coverage:** the three files whose bulk is a single oversized type — `SurveyEngine.swift` (1737), `SurveyMapView.swift` (1435, of which ~1155 is one view), `BLEScanner.swift`/`InjectScanner.swift` (the class plus its CoreBluetooth delegate extensions). Reducing these means *restructuring* — extracting subviews, splitting the delegate extensions out and widening the private members they touch — not relocating. That is exactly the class of change that needs regression tests first.

Navigation pressure in the meantime is handled by `tools/skeleton.sh` (declarations with current line numbers) and `CODEMAP.md` (per-file roles), not by reading these files whole.

## 4. PCB documentation needs reconciliation — RESOLVED 2026-07-27

All seven capture-time corrections from `05_PCB/SoteriaBand/tools/SCHEMATIC-WIP.md` were folded back into `DESIGN.md`: VSYS load-switch protection (Q2/Q3, VBAT_OK-gated, VBAT_UV is fixed 1.95 V and battery-only), charger corrected to BQ21040DBVR with its `/CHG` → `CHG_STAT` (P0.17), USBLC6-2SC6 package fix, resolved MAX17048 logic-level question, external 32.768 kHz crystal (X1 on P0.00/P0.01), NTC β=3370 spec, and the MAX30102 N.C. pins 5/6 note. The signal table now carries the assigned `BOARD_SOTERIA_A` pins. SCHEMATIC-WIP.md is marked as a historical capture-time record (DESIGN.md wins on conflicts), and CLAUDE.md's pointers were updated. Ready for board layout.
