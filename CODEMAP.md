# CODEMAP — where things live

Routing only. **No line numbers, no rationale.** Line numbers go stale (the hot files change in
most commits); rationale lives in CLAUDE.md and the four companion notes.

**Get line numbers by generating them, never by looking them up here:**

```bash
tools/skeleton.sh 03_iOSApp/Soteria/Soteria/SurveyEngine.swift   # one file's structure
tools/skeleton.sh                                                # the whole iOS app
tools/skeleton.sh --all                                          # app + firmware + tooling
```

The skeleton of a 1,700-line file is ~700 tokens against ~24,000 to read it whole. Normal loop:
**skeleton → grep for the symbol → `Read` with `offset`/`limit`.** Read a file whole only when it
is genuinely small or you are changing most of it.

---

## iOS app — `03_iOSApp/Soteria/Soteria/`

Xcode uses filesystem-synchronized groups: a new `.swift` file here is picked up automatically, no
`.xcodeproj` edit.

### Entry + chrome

| File | Holds |
|---|---|
| `SoteriaApp.swift` | `@main`, the single window |
| `ContentView.swift` | mode switch root, Find surface, the scanners/survey/draft state that must survive a mode flip, scenePhase + SOS lifecycle guards |
| `BuildInfo.swift` | `stage` / `version` / `date` — **bump on every `.swift` edit** |
| `AppModeSwitcher.swift` | `AppMode`, `AppModePicker`, `AppModeSwitcher` (the top-left glass bubble) |
| `ModeTransition.swift` | the depth-push flip animation |
| `SoteriaDesign.swift` | visual contract, glass card, backdrops, dot grid, `SoteriaSectionHeader`, `BlinkingDots`, `SOSRingCascade`, `SOSCountdownLadder`, `SOSHoldState` |
| `BandSortMenu.swift` | `BandSortOption` + the sort bubble shared by both modes |
| `SignalScale.swift` | RSSI → `N/10` → colour, and `PersonIdentity.abbreviatedName` |

### Find mode

| File | Holds |
|---|---|
| `BLEScanner.swift` | Find-side CoreBluetooth: advert parsing, mesh keying, BNDI reassembly, BNDN edges, GATT op queue, reachability |
| `BandModels.swift` | `PersonIdentity`, `DiscoveredBand`, `MeshEdge` — the Find-side wire/model types |
| `BandRow.swift` | the canonical band bubble (reused by the map's detail card) |
| `SOSDomeButton.swift` | `SOSHaptics` + the hold-to-arm SOS dome |
| `BandLiveActivityController.swift` | Live Activity start/update/end housekeeping |

### Inject mode

| File | Holds |
|---|---|
| `InjectView.swift` | `InjectModeView` — sections, toolbar, categorization |
| `InjectBandRow.swift` | the per-band expandable row + form (`Equatable` conformance is load-bearing) |
| `InjectScanner.swift` | Inject-side CoreBluetooth: peripheral keying, identity write queue, advert-based confirmation, retries |
| `InjectModels.swift` | `BandState`, `InjectBand`, `InjectionStatus` |
| `IdentityDraft.swift` | the form draft **and `payload()`** — the single source of draft validity and the identity wire encoder |

### Survey / localization

| File | Holds |
|---|---|
| `SurveyEngine.swift` | ARKit/pedometer pose, sample intake, solve scheduling, movement tiers, GPS stamping, status hints |
| `BandLocator.swift` | pure solver — grid posterior, multi-floor levels, mirror ambiguity, mesh trilateration |
| `SurveyMapView.swift` | the map: canvas, gestures, heading, auto-fit, Not Localized panel, status capsules |
| `SatelliteTileStore.swift` | web-fetched satellite tiles |
| `SurveyLog.swift` | JSONL raw log writer |

### Persistence + export

| File | Holds |
|---|---|
| `SessionStore.swift` | atomic JSON read/write in Application Support |
| `SessionReport.swift` | people report + `ActivityShareSheet` |

### Second target — `03_iOSApp/Soteria/SoteriaWidgets/`

`BandLiveActivity.swift` (lock screen + Dynamic Island), `SoteriaWidgetsBundle.swift` (`@main`),
`BandActivityAttributes.swift` (**compiled into both targets** — duplicates the SignalScale
thresholds).

---

## Firmware — `01_Band_nRF52/src/main.cpp`

One file, ~1,700 lines, organized by `// ---- Title ----` banners. `tools/skeleton.sh` lists them.
In rough order: mesh logging → LED → shared BLE contract → state machine → manufacturer payload →
dedup cache + relay queue → LittleFS identity/SOS persistence → GATT service and callbacks →
MAX30102 driver + beat detection → BNDI fragments → BNDN neighbour table → advertising scheduler →
`setup()` / `loop()` / serial keys.

`01_Band/` is the **frozen** ESP32 port — never edit (`01_Band/FROZEN.md`).

---

## Cross-cutting: things whose name you cannot grep for

Concepts named in CLAUDE.md and the thesis that do **not** appear literally in the source.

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
| **Identity wire format** | writer: `IdentityDraft.payload()`; reader: `BLEScanner`; ceiling `IDENTITY_MAX` 192 |
| **Depth-push flip** | `ModeTransition.swift` + `ContentView.modeBinding` |
| **Mode backdrops** | `SoteriaBackdrop` in `SoteriaDesign.swift` |
| **"No direct link" SOS case** | `ContentView` SOS activation returning false → `SOSDomeButton` hint |

---

## Lock-step change table

Touch one, touch all — otherwise the contract drifts silently.

| Change | Must also update |
|---|---|
| Advertising layout / new field | `main.cpp`, `BLEScanner`, `InjectScanner`, `01_Band_nRF52/tools/mesh_sniff*.py`, `TestVectors/ble_contract_vectors.json` + run `python3 TestVectors/test_contract_vectors.py` |
| GATT UUIDs / characteristic flags | `main.cpp`, `BLEScanner`, `InjectScanner`, CLAUDE.md's GATT table |
| Identity wire fields | `IdentityDraft.payload()`, `BLEScanner`'s parser, `main.cpp` `IDENTITY_MAX`, the people report |
| SignalScale thresholds | `SignalScale.swift` **and** `BandActivityAttributes.swift` (widget target) |
| Battery colour thresholds | `BandRow.swift` **and** `InjectBandRow.swift` |
| Any `.swift` file | `BuildInfo.swift` — `version` and `date` (real `date "+%Y-%m-%d %H:%M"` output) |
| `BandLocator` internals | replay-validate on **all** field logs (`AnalysisTools/multifloor_validate.py` part D must print `0.000000`) |
| PCB schematic | edit `05_PCB/SoteriaBand/tools/gen_schematic.py` and rerun — never the `.kicad_sch` |
