# CODEMAP — where things live

Routing only. **No line numbers, no rationale.** Line numbers go stale (the hot files change in
most commits); rationale lives in AGENT.md and the four companion notes.

Do not read a large file whole by reflex. Use this map for the file's role, grep for the symbol,
then read a slice. Read a file whole only when it is genuinely small or you are changing most of it.

---

## iOS app — `02_iOSApp/Soteria/Soteria/`

Xcode uses filesystem-synchronized groups: a new `.swift` file here is picked up automatically, no
`.xcodeproj` edit.

### Entry + chrome

| File | Holds |
|---|---|
| `SoteriaApp.swift` | `@main`, the single window |
| `ContentView.swift` | mode switch root, Find surface, flip-surviving scanner/survey/draft state, Inject visibility gating, scenePhase + SOS lifecycle guards |
| `BuildInfo.swift` | `stage` / `version` / `date` — **bump on every `.swift` edit** |
| `AppModeSwitcher.swift` | `AppMode`, `AppModePicker`, `AppModeSwitcher` (the top-left glass bubble) |
| `ModeTransition.swift` | the depth-push flip animation |
| `LaunchIntro.swift` | the launch intro — `IntroSequence` (when it plays), `LaunchIntroScenery` (sweep, staged rings, wordmark), the surface-entrance wrappers |
| `SoteriaDesign.swift` | visual contract, glass card, backdrops, dot grid, `SoteriaSectionHeader`, `BlinkingDots`, `SOSRingCascade`, `SOSCountdownLadder`, `SOSHoldState` |
| `BandSortMenu.swift` | `BandSortOption` + the sort bubble shared by both modes |
| `SignalScale.swift` | RSSI → `N/10` → colour, and `PersonIdentity.abbreviatedName` |

### Find mode

| File | Holds |
|---|---|
| `BLEScanner.swift` | Find-side CoreBluetooth: advert parsing, mesh keying, BNDI/BNDN, SOS-priority GATT queue, reachability |
| `BandModels.swift` | `PersonIdentity`, `DiscoveredBand`, `MeshEdge` — the Find-side wire/model types |
| `BandRow.swift` | the canonical band bubble (reused by the map's detail card) |
| `SOSDomeButton.swift` | `SOSHaptics` + the hold-to-arm SOS dome |
| `ScreenLockButton.swift` | the bottom-right hold-to-lock/tap-5x-to-unlock screen lock |
| `BandLiveActivityController.swift` | Live Activity start/update/end housekeeping |

### Inject mode

| File | Holds |
|---|---|
| `InjectView.swift` | `InjectModeView` — sections, toolbar, categorization |
| `InjectBandRow.swift` | the per-band expandable row + form (`Equatable` conformance is load-bearing) |
| `InjectScanner.swift` | Inject-side CoreBluetooth: peripheral keying, identity queue/confirmation/retries, visibility/work-gated scanning |
| `InjectModels.swift` | `BandState`, `InjectBand`, `InjectionStatus` |
| `IdentityDraft.swift` | the form draft **and `payload()`** — the single source of draft validity and the identity wire encoder; also `consentGiven` (GDPR tick, app-side only, never on the wire) and `isReadyToInject` |

### Survey / localization

| File | Holds |
|---|---|
| `SurveyEngine.swift` | ARKit/pedometer pose (AR poller runs only in AR mode), sample intake, solve scheduling, movement tiers, GPS stamping, status hints |
| `BandLocator.swift` | pure solver — grid posterior, multi-floor levels, mirror ambiguity, mesh trilateration |
| `SurveyMapView.swift` | the map: canvas, gestures, heading, auto-fit, Not Localized panel, status capsules |
| `SatelliteTileStore.swift` | web-fetched satellite tiles |
| `SurveyLog.swift` | JSONL raw log writer |

### Persistence + export

| File | Holds |
|---|---|
| `SessionStore.swift` | atomic JSON read/write in Application Support |
| `SessionReport.swift` | people report + `ActivityShareSheet` |

### Second target — `02_iOSApp/Soteria/SoteriaWidgets/`

`BandLiveActivity.swift` (lock screen + Dynamic Island), `SoteriaWidgetsBundle.swift` (`@main`),
`BandActivityAttributes.swift` (**compiled into both targets** — duplicates the SignalScale
thresholds).

---

## Firmware — `01_Band_nRF52/src/`

`main.cpp` (~3,000 lines) is organized by `// ---- Title ----` banners. In rough order: mesh logging → feedback actuator → shared BLE contract → state machine → manufacturer
payload/MAX17048 polling → dedup cache + relay queue → LittleFS identity/SOS persistence → GATT
service and callbacks → MAX30102 driver + beat detection → BNDI fragments → BNDN neighbour table →
advertising scheduler → `setup()` / `loop()` / serial keys.

Supporting files are safety-critical, not generated:

- `HRM-max17048.h` — dependency-free VERSION/VCELL/SOC decode and plausibility helpers.
- `HRM-HeartMeasurementSchedule.h` — rollover-safe start-to-start (600 s) / 10 s bounded MAX30102 window scheduler, plus the per-window grace used while a slow pulse is confirmed.
- `HRM-HeartIntervalFilter.h` — inter-beat plausibility bands: 300–2000 ms accepted alone, 2000–3000 ms (20–30 BPM) only with an agreeing second interval.
- `HRM-IdentityRecord.h` — `identityDropField6()`: empties the reserved field 6 (former blood type, D3) on every write and in the boot migration.
- `HRM-HeartMeasurementClock.h` — monotonic full measurement-age accumulator with explicit unknown and non-wrapping saturation.
- `HRM-LowBatteryWarning.h` — non-blocking three-pulse/ten-minute low-SOC scheduler with SOS
  suppression, actuator arbitration, and rollover-safe host-tested deadlines.
- `HRM-UsbPowerChime.h` — debounced VBUS level tracker and the USB plug (×3) / unplug (×2) chime,
  including the across-reboot decision from the persisted `/usb` marker and the reset reason.
- `HRM-InjectChime.h` — INJECT entry (×1) / exit (×2) beep cue, fed by `apply_state()`; buzzer
  builds are otherwise silent in INJECT.
- `HRM-twim-timeout.h` — rollover-safe/immediate deadline arithmetic, the fake-register-tested terminal finalizer (including SUSPENDED→RESUME→STOP), and safe receive-length bounds.
- `HRM-Wire-timeout.cpp` — complete bounded `TwoWire` override for every MAX17048/MAX30102
  shared-bus transaction; derived from the pinned Adafruit nRF52 core source.
- `../tools/build_stamp.py` — PlatformIO `extra_scripts` hook defining `BAND_BUILD_ID` (short SHA, `-dirty`) for `?` and the `/battlog` boot marker.
- `HRM-LOCATOR-ACOUSTIC-EVIDENCE.md` — source matrix, fixed-active-buzzer decision, 4 kHz passive
  baseline versus 1.25 kHz evaluation build, unsupported claims, and physical validation gates.

---

## Cross-cutting: things whose name you cannot grep for

Concepts named in AGENT.md and the thesis that do **not** appear literally in the source.

| If you're looking for… | Go to |
|---|---|
| **SOS lockout** (identity writes refused in ACTIVE) | firmware write-authorize callback in `main.cpp`; app side: `InjectBandRow` hides the form, `InjectScanner` gates the queue |
| **Wake flood** | it is the *state byte*, not a packet — firmware wake-sniff scan callback; no app code |
| **The P0 trick** (rubble attenuation cancels) | `BandLocator` — per-cell closed-form (P0, n) regression |
| **Mirror ambiguity / "walk an L"** | `BandLocator` second-mode detection → `secondaryPosition`; hint text in `SurveyEngine` |
| **Multi-floor levels** | `BandLocator.clusterLevels` + the band-floor hypothesis loop; `levelZ` on the estimate |
| **Movement tiers** (screen → confirm → hint → drop) | `SurveyEngine`, driven by `recentMismatch` out of `BandLocator` |
| **Localization gate** (≥12 samples, ≤20 m, no ambiguity) | `SurveyEngine.localizedIDs` |
| **Resume anchor** | `SurveyEngine` frame-anchor handling + `SessionStore` |
| **Reachability / "lost" thresholds** | constants at the top of both scanner classes (kept deliberately identical) |
| **Relay-only rows / `via N`** | `BLEScanner` mesh-originator keying; `BandRow` left column |
| **Why Inject ignores relayed packets** | `InjectScanner` advert handler, `hops > 0` drop |
| **Identity wire format** | writer: `IdentityDraft.payload()`; reader: `BLEScanner`; ceiling `IDENTITY_MAX` 192; field 6 reserved-empty: `HRM-IdentityRecord.h` + the boot migration in `identity_load()` |
| **Low signal** (BPM `0xFE`, "no skin contact") | firmware `hr_process_sample` presence gate + window-expiry rule in `hr_update`; app `bandBpmLowSignal` in `BandModels`, `HRMHeartMeasurementFreshness.presentation` |
| **Build stamp** (`build=` in `?`, stamped boot markers) | `01_Band_nRF52/tools/build_stamp.py` → `BAND_BUILD_ID` in `main.cpp`; parsed by `01_Band_nRF52/tools/battlog_plot.py` |
| **Per-state TX power** | `tx_dbm_for_state` / `tx_power_select` (called from `start_adv_with`) / `tx_power_apply_links` in `main.cpp` |
| **Depth-push flip** | `ModeTransition.swift` + `ContentView.modeBinding` |
| **Mode backdrops** | `SoteriaBackdrop` in `SoteriaDesign.swift` |
| **Launch intro / "why did the app just sweep?"** | `LaunchIntro.swift`; the replay rule lives in `IntroSequence.scenePhaseChanged` |
| **"No direct link" SOS case** | `ContentView` SOS activation returning false → `SOSDomeButton` hint |
| **Screen lock / "why is the app not responding to touch?"** | `ScreenLockButton.swift`; the actual touch-blocking shield is `ContentView.contentWithViewSwitch`, toolbar disabling is `.disabled(isScreenLocked)` in `findBody` |

---

## Lock-step change table

Touch one, touch all — otherwise the contract drifts silently.

| Change | Must also update |
|---|---|
| Advertising layout / new field | `main.cpp`, `BLEScanner`, `InjectScanner`, `01_Band_nRF52/tools/mesh_sniff*.py`, `TestVectors/ble_contract_vectors.json` + run `python3 TestVectors/test_contract_vectors.py` |
| GATT UUIDs / characteristic flags | `main.cpp`, `BLEScanner`, `InjectScanner`, AGENT.md's GATT table |
| Identity wire fields | `IdentityDraft.payload()`, `BLEScanner`'s parser, `main.cpp` `IDENTITY_MAX`, `HRM-IdentityRecord.h`, the people report, `HRM-test-identity-record.cpp` + `HRM-test-identity-draft.swift` |
| BPM byte codes (offset 7: `0` / `1–253` / `0xFE` low signal / `0xFF`) | `main.cpp` (`MFR_BPM_*`), `HRMHeartMeasurementFreshness`, `BandModels` (`bandBpmLowSignal`, `bandBpmReadingRange`), `BandRow` live + frozen heart, `ContentView` pulse sort, `SessionReport`, `01_Band_nRF52/tools/mesh_sniff.py` (`fmt_bpm`), `TestVectors/` (vector, reference parser, sniffer mirror, Swift freshness test) |
| HR interval bounds / window grace | `main.cpp` (`HR_PEAK_*`, `HR_SLOW_*`, `HR_SLOW_CONFIRM_EXTENSION_MS`) **and** the mirrored constants in `HRM-test-heart-interval-filter.cpp` (the harness cross-checks them) |
| STANDBY wake-sniff interval | `SOS_BURST_MS` must still outlast one sniff cycle, and `SOS_REARM_QUIET_MS` must outlast `SOS_BURST_PERIOD_MS` + one sniff cycle (`static_assert`s fail the build otherwise; the harness checks both configurations); the 20 s option is env `band_nrf52_active_buzzer_wake20` |
| TX power per state | `TX_DBM_*` in `main.cpp` (compile-time step check), `test_standby_tx_power_follows_state_on_every_advert_path`, POWER-CHANGELOG |
| SignalScale thresholds | `SignalScale.swift` **and** `BandActivityAttributes.swift` (widget target) |
| Backdrop ring radii / band alphas | `SoteriaBackdrop.findBackdrop`, `SOSRingCascade`, `SOSCountdownLadder` **and** `IntroRings` in `LaunchIntro.swift` |
| Battery colour thresholds | `BandRow.swift` **and** `InjectBandRow.swift` |
| SOS power tiers / scan duty / HR cadence | `main.cpp` (`SOS_*`, `SCAN_*`, `HR_MEASUREMENT_PERIOD_MS`) and `test_m5_sos_power_budget_guards`; raising the HR cadence also requires `BLEScanner.bpmDisplayStaleAfter` |
| Battery wire encoding (offset 10: gauge `0–100` vs SAADC estimate `128–228`) | `main.cpp` (`batt_wire_encode`/`batt_wire_percent`), `BLEScanner.swift`, `InjectScanner.swift`, `BandModels.swift`, `InjectModels.swift`, both row `batteryLabel`s, `SessionReport.swift`, `01_Band_nRF52/tools/mesh_sniff.py`, and `TestVectors/` |
| Battery empty / beep threshold | both row battery-symbol switches, `HRM-LowBatteryWarning.h`, and `test_low_battery_warning_integration_guards` |
| Feedback carrier / transducer mode | `main.cpp`, `01_Band_nRF52/platformio.ini`, `HRM-LOCATOR-ACOUSTIC-EVIDENCE.md`, source guards, and all affected PlatformIO builds |
| Any `.swift` file | `BuildInfo.swift` — `version` and `date` (real `date "+%Y-%m-%d %H:%M"` output) |
| `BandLocator` internals | replay-validate on **all** field logs (`AnalysisTools/multifloor_validate.py` part D must print `0.000000`) |
| PCB schematic | edit `04_Electronics/SoteriaBand/tools/gen_schematic.py` and rerun — never the `.kicad_sch` |
