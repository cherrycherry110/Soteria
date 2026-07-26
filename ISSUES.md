# Open Engineering Issues

This file records the main technical issues to address in future Soteria work.

## 1. Missing automated regression tests

There is no maintained firmware test suite or iOS test target. The BLE contract is duplicated across the nRF52840 firmware, `BLEScanner`, `InjectScanner`, and the Python mesh sniffers, so packet or state-machine changes can drift silently.

Suggested first step: add shared golden packet vectors for `BAND`, `BNDI`, and `BNDN`, followed by tests for command precedence, SOS lockout, identity fragmentation, persistence recovery, deduplication, TTL, and scheduler fairness.

## 2. Four-band mesh saturation retest is pending

The BNDI/BNDN starvation fix has not yet received the documented four-band saturation retest. The fixed-size relay queue and deduplication cache may still drop traffic under dense load.

The retest should verify wake latency, own-beacon cadence, BNDI/BNDN service within the intended deadlines, queue loss, reset-inhibit behavior, and power-cycle recovery. Use `01_Band_nRF52/tools/mesh_sniff_long.py` to capture the over-the-air results.

## 3. Large Swift source files

Several central files have grown large, particularly `SurveyEngine.swift`, `ContentView.swift`, `SurveyMapView.swift`, `BLEScanner.swift`, and `InjectView.swift`. Their responsibilities are documented, but their size makes isolated testing and safe modification increasingly difficult.

Refactoring should be incremental and behavior-preserving: extract protocol parsing, queue/state logic, localization support, and reusable UI sections only after regression coverage exists.

## 4. PCB documentation needs reconciliation

`05_PCB/SoteriaBand/tools/SCHEMATIC-WIP.md` contains schematic corrections that have not been folded back into `DESIGN.md`, including the VSYS protection circuit, corrected charger part and `/CHG` signal, external 32.768 kHz crystal, and resolved MAX17048 logic-level question.

Reconcile those documents before beginning PCB layout. The generated schematic is the current electrical implementation; the old `05_PCB/Soteria_Schematic1/` project is superseded.
