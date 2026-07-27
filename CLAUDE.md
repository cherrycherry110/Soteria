# CLAUDE.md

Guidance for Claude Code (claude.ai/code) working in this repository.

> **Reporting convention (user preference):** at the **end of every response**, state in **bold**
> whether the iOS app needs rebuilding and whether the firmware needs flashing. Firmware-only
> changes don't touch the app (contract unchanged); `.swift` or contract changes do. Always say so
> explicitly.

**Detail lives in companion files — read the relevant one before editing what it covers:**

| File | Covers |
|---|---|
| `CODEMAP.md` | **Where things live** — file-by-file roles, concepts you can't grep for, lock-step change table |
| `03_iOSApp/Soteria/IMPLEMENTATION-NOTES.md` | Mode-flip animation, SOS dome/ladder/cascade, Live Activity, session persistence + resume anchor, map gestures/heading, satellite tiles, design-handoff provenance |
| `03_iOSApp/Soteria/SURVEY-NOTES.md` | Solver internals: fit constants, multi-floor clustering, movement-detector tiers, sampling constants, rejected approaches |
| `01_Band/FROZEN.md` | The retired ESP32-C3 port (toolchain, wiring, build commands, power experiment) |
| `05_PCB/SoteriaBand/DESIGN.md` | PCB rev A spec — authoritative for hardware |
| `05_PCB/POWER-ROADMAP.md` | 2026-06 power/hardware design direction, superseded items marked |

**Navigating the source: skeleton first, never read a big file whole by reflex.** `SurveyEngine`,
`SurveyMapView`, `BLEScanner`, `InjectScanner` and `main.cpp` are each ~900–1,700 lines. Run
`tools/skeleton.sh <file>` for its declarations with **current** line numbers (~700 tokens versus
~24,000 to read the file), grep for the symbol, then `Read` with `offset`/`limit`. `tools/skeleton.sh`
with no argument does the whole app, `--all` the whole repo. Never record line numbers in a
document — they go stale; regenerate them.

## Project vision

Bachelor-thesis project: a wearable bracelet that helps first responders locate people trapped in
collapsed buildings.

- **The Band** — `01_Band_nRF52/` is the **primary nRF52840 target and the ONLY maintained
  firmware**. `01_Band/` is a **RETIRED ESP32-C3 test-fleet port, FROZEN 2026-07-24 — never edit,
  build, or flash it again** (see `01_Band/FROZEN.md`). A band broadcasts a MAX30102 life signal
  over BLE; an SOS wake-floods through the mesh; ACTIVE bands relay vitals, identity fragments,
  and neighbour reports. Both targets spoke an identical BLE contract as of the freeze, so the iOS
  app still works with an already-flashed ESP32 board, but **contract changes now go into
  `01_Band_nRF52/` + the app only** and the frozen port simply falls behind.
- **Soteria** (`03_iOSApp/Soteria/`): the ONE iOS app, two modes. **Find mode** = rescuer surface
  (band list, global SOS, find-me ping, localization map). **Inject mode** = setup surface (writes
  name/birthday/gender/SSN/blood type/predispositions/emergency contact over BLE, categorizes
  bands Open vs Injected, wipes, pings; refuses to inject during SOS). The standalone **Soteria
  Inject** app (`04_SoteriaInject/`) was absorbed as Inject mode on 2026-07-18 (v6.0) and its
  directory deleted — recoverable from git before that date.
- **`02_SearchDevice/`**: empty placeholder for a dedicated handheld scanner. Not started.

**Always design with battery life as a first-class constraint** — the band must spend almost all
its life asleep. A solar cell supplements it. Firmware: VSCode (PlatformIO); iOS app: Xcode.

## Repository layout

One git monorepo (root `.git`), GitHub private repo **`cherrycherry110/Soteria`**. Working copies:
`Desktop\Soteria` (Windows) and a Mac clone, synced via push/pull. Former nested per-app repos were
absorbed 2026-07-13 — **git history is authoritative from 2026-07-13 onward**.

```
01_Band/                    # RETIRED ESP32-C3 port; FROZEN — see FROZEN.md; src/main.c, [env:band]
01_Band_nRF52/              # nRF52840 primary firmware (Arduino/Bluefruit); src/main.cpp;
                            #  [env:band_nrf52]; tools/ = Mac-side bleak mesh sniffers (see README)
02_SearchDevice/            # empty
03_iOSApp/Soteria/          # THE iOS app. Soteria/ target — 25 files, per-file roles in CODEMAP.md;
                            #  SoteriaApp (@main), ContentView (mode-switch root + Find surface +
                            #  flip-surviving state), BLEScanner (Find), InjectScanner + InjectView,
                            #  SurveyEngine, BandLocator, SurveyMapView, SoteriaDesign,
                            #  Info.plist (UIBackgroundModes ONLY).
                            #  SoteriaWidgets/ = SECOND TARGET (Live Activity):
                            #  BandLiveActivity.swift, SoteriaWidgetsBundle.swift (@main
                            #  WidgetBundle), Info.plist (NSExtensionPointIdentifier ONLY).
                            #  AnalysisTools/ = offline solver replay harness + FieldLogs/
                            #  (canonical field-test .jsonl) — NOT app code; see its README.
                            #  IMPLEMENTATION-NOTES.md = hard-won UI/persistence detail
05_PCB/SoteriaBand/         # PCB rev A — DESIGN.md spec + CAPTURED schematic. The .kicad_sch is
                            #  GENERATED by tools/gen_schematic.py; edit the generator, not the
                            #  .sch. Board LAYOUT not started.
05_PCB/Soteria_Schematic1/  # separate KiCad project — early sketch (5 symbols), superseded;
                            #  .kicad_pcb still an empty stub
TestVectors/                # shared golden packets for the BLE contract + host harness
tools/skeleton.sh           # prints any source file's declarations with current line numbers
Backups/                    # pre-GitHub dated snapshots — gitignored, NEVER in git history
CLAUDE.md / Rescue Bracelet Project Manifesto.pages / soteria-icon-1024-light.png
```

The iOS app uses Xcode **filesystem-synchronized groups** — new `.swift` files under `Soteria/`
are auto-discovered into the app target, no `.xcodeproj` edit required.

## Band behaviour + BLE contract (shared: nRF52 firmware ⇄ both iOS scanners)

Live for the nRF52 and the app; flashed ESP32 boards still obey it but never receive changes.

### State machine

Three states, broadcast in the manufacturer-data state byte:

| State    | byte | Adv interval | LED         | HR sensor | Identity write |
|----------|------|--------------|-------------|-----------|----------------|
| STANDBY  | 0x00 | 3000–3200 ms | off         | shutdown  | accepted |
| ACTIVE   | 0x01 | 100–150 ms   | steady dim  | running   | **refused** (SOS lockout) |
| INJECT   | 0x02 | 100–150 ms   | fast strobe | shutdown  | accepted |

TX power is max in **every** state: +8 dBm on the nRF52, +9 dBm on the frozen ESP32 port.

Transitions come from `CMD_*` writes, the SOS wake flood, and the persisted latch. Autonomous
behaviour:

- A band ACTIVE at power loss boots back into ACTIVE. SOS persists on each real ACTIVE↔STANDBY
  transition (nRF52: LittleFS `/sos`) — a one-bit latch written only on change, for flash wear. A
  confirmed reset also persists a wake-flood inhibit (`/sos_block`) so ACTIVE neighbours can't
  instantly re-wake it; it rearms after 60 s without hearing an ACTIVE neighbour. A failed
  transition write retries every 10 s, only while RAM and persistent state differ.
- INJECT auto-returns to STANDBY on a successful identity write, or after `INJECT_TIMEOUT_MS`
  (10 min since the v1.6-era firmware; was 5) with none — an abandoned band must not burn cell at
  the fast adv rate.

**SOS lockout (stated once, applies everywhere):** in ACTIVE the band refuses (a) identity writes
(ATT "write not permitted", via the nRF52 write-authorize callback) and (b) `CMD_INJECT` — the
wearer's data must not change underneath a rescue. Inject mode mirrors this (form hidden, lock
label). A pending wake request also counts as locked, and a deferred identity transaction is
discarded if SOS becomes ACTIVE after GATT authorization but before the LittleFS write runs.

### GATT

Change the contract in lock-step across the nRF52 firmware, `BLEScanner`, `InjectScanner`, the
bleak sniffers in `01_Band_nRF52/tools/`, and `TestVectors/`.

| Role     | UUID                                   | Flags         | Notes |
|----------|----------------------------------------|---------------|-------|
| Service  | `12345678-1234-5678-1234-56789abcdef0` | primary       | iOS scan filter |
| Counter  | `…56789abcdef1`                        | read + notify | string `"#N"`, liveness/test channel |
| Command  | `…56789abcdef2`                        | write         | single-byte CMD codes |
| Identity | `…56789abcdef3`                        | read + write  | pipe-delimited UTF-8, persisted to LittleFS |

Identity: **read** only in ACTIVE (else ATT "read not permitted" — sealed until a rescuer wakes the
band); **write** accepted in STANDBY/INJECT, refused in ACTIVE; zero-length clears. Max
`IDENTITY_MAX` = **192 B** on nRF52 + app since app v1.14 (was 96). The ceiling is the BNDI
fragment header's 4-bit fragment-count field — 15 × 13 B chunks — so **don't raise past 192
without a fragment-format change**. Writes commit before runtime state changes (verified temp-file
replacement `/identity.tmp` → `/identity`; interrupted renames recover on boot; a failed commit
leaves INJECT visible for retry) and, from INJECT, drop to STANDBY.

| Cmd           | Code | Effect |
|---------------|------|--------|
| `CMD_WAKE`    | 0x01 | → ACTIVE |
| `CMD_BLINK`   | 0x02 | 10 s LED find-me pulse; allowed in any state |
| `CMD_STANDBY` | 0x03 | → STANDBY and clear the persisted SOS latch (Inject mode's confirmed `RST`) |
| `CMD_INJECT`  | 0x04 | → INJECT (ignored in ACTIVE — SOS lockout) |

### Advertising packet

Primary advert = flags + **19 bytes** manufacturer data. Scan response = name `SOTE-AABBCC` +
128-bit service UUID, exactly filling the 31-byte legacy budget; the UUID is both scanners' scan
filter, so it must stay there.

| Offset | Meaning |
|--------|---------|
| 0–1  | Company ID `0xFFFF` (test/unassigned) |
| 2–5  | Magic `"BAND"` — iOS filters on this |
| 6    | State (0x00 STANDBY / 0x01 ACTIVE / 0x02 INJECT) |
| 7    | BPM: 0 = waiting/stale, 1–254 = reading, **0xFF = sensor malfunction** |
| 8    | Beat age in seconds since last detected heartbeat (cap 254; 0xFF = none yet) |
| 9    | uint8 counter — bumped each tick, proves liveness |
| 10   | Battery % 0–100 (0xFF = unknown). **Placeholder: randomized 20–100 per boot** — ADC not wired |
| 11   | Identity present: 0 = store empty (Open), 1 = injected |
| 12–14 | Mesh: originator ID (== name suffix `AABBCC`) |
| 15   | Mesh: boot ID (random per power-cycle) |
| 16–17 | Mesh: sequence (uint16 LE, bumped per fresh life packet, 1 Hz) |
| 18   | Mesh: hops (0 = originator) |

Bytes 0–11 are the legacy 12-byte layout; both app parsers keep a name-derived hop-0 fallback for
old 12-byte firmware. CoreBluetooth delivers manufacturer data **including** the company ID, so app
parsers use these offsets unchanged; bleak strips it (it keys the dict by it), so the sniffers'
offsets are 2 less. All "live" bytes are read passively — no GATT connection needed.

> **Naming note (Soteria rebrand):** the advertised *name* is `SOTE-AABBCC` (was `BAND-`), but the
> manufacturer **magic stays `"BAND"`** (sub-tags `"BNDI"`/`"BNDN"`) — internal on-wire signatures,
> never user-visible, deliberately left alone to avoid a lock-step break for zero benefit. Don't
> "fix" the mismatch unless you change the nRF52 firmware and both app parsers together. The name
> must stay ≤ 11 chars (4-char prefix): the nRF52 packs name + UUID into the 31-byte scan response
> with zero headroom, and Bluefruit's `addName()` silently truncates.

### Why STANDBY's adv interval is 3 s (not 10 s)

iOS marks a band unreachable after 30 s without an advert. 10 s gave ~3 chances per window (one
missed packet flickered stationary bands); 3 s gives ~10 at low duty. All states use max TX for
obstruction tolerance. If you tune `unreachableAfter` in either scanner, keep this ratio.

### Advertising ownership (don't add competing publishers)

The main loop owns state changes and advertising swaps; BLE callbacks only stage requests. ACTIVE
guarantees a fresh own life beacon once per second between relay/BNDI/BNDN trains, and never swaps
relay payloads under a GATT session. STANDBY keeps the last payload advertising while the CPU only
wake-sniffs. **Do not add a second task that stops/restarts advertising** — earlier races caused
phantom unreachable bands.

### MAX30102 semantics

Sensor runs only in ACTIVE. On ACTIVE entry: PART_ID probe + register-level configure (SpO2 100 Hz
/ 18-bit, RED + IR current); re-runs whenever `hr_present` clears, so it is **hot-pluggable**
(replug → readings within ~1 s). A missing or failed sensor latches BPM to `0xFF`. Reserved BPM
byte values: `0x00` waiting / no reading right now, `0x01..0xFE` real reading, `0xFF` malfunction
(latched by firmware).

Pulse detection: EMA DC baseline (~640 ms), peak detection with half-peak hysteresis, intervals
300–2000 ms (30–200 BPM), median-of-5. The beat-age byte survives finger-off glitches; it resets
only on `hr_wake()` / `hr_sleep()`.

## Tests (project-wide)

**Almost no automated tests.** The ONE exception (2026-07-27): `TestVectors/` holds shared golden
packets for the advertising contract plus a dependency-free harness —
`python3 TestVectors/test_contract_vectors.py` — regression-testing a reference parser (the offset
table above as code) and the Mac-side sniffers' `decode`/`classify`. **Run it after any change to
packet layouts, the sniffers, or the vectors; wire-contract changes must update the vectors in the
same change.** The Swift parsers and firmware builders are NOT yet executed against the vectors
(inspection only) — no XCTest target, and no firmware suite (the frozen port carries only a
PlatformIO-generated stub `test/README`).

Everything else is verified **on real hardware**: flash, drive from the serial monitor (nRF52 keys
`w`/`s`/`b`/`i`/`o`/`?`) or the phone, watch logs. Future firmware unit tests would live in a
to-be-created `01_Band_nRF52/test/` (`pio test -e band_nrf52`) and should consume the same JSON.

## nRF52840 firmware (`01_Band_nRF52/`) — PRIMARY; M5 POWER TUNING PENDING

Functionally complete through M7; measured low-power work remains. **Toolchain:** PlatformIO +
`framework = arduino` (Adafruit nRF52 / **Bluefruit**) — NOT ESP-IDF/NimBLE.

```bash
cd 01_Band_nRF52
~/.platformio/penv/bin/pio run -e band_nrf52              # build
~/.platformio/penv/bin/pio run -e band_nrf52 -t upload    # flash (serial DFU)
~/.platformio/penv/bin/pio device monitor -e band_nrf52   # serial @115200
```

**Dev board:** AYWHP "Pro Micro nRF52840" (nice!nano-class clone, Adafruit UF2 bootloader), built
as `board = adafruit_feather_nrf52840` (same BSP/bootloader/S140; only the pin map differs).
Upload via adafruit-nrfutil serial DFU — 1200 bps touch-reset; if it fails, double-tap RESET.
Enumerates as `/dev/cu.usbmodem*` (`nice!nano`, VID 239A); the glob is ambiguous with a second
usbmodem device attached — plug in one at a time, or pass `--upload-port`.

**Board-specific gotchas (hard-won):**

- **Onboard blue LED = nRF P0.15 = Arduino pin 24** in the Feather map; `LED_BUILTIN` (D3 = P1.15)
  has **no** LED here. **Active-HIGH** (opposite the nice!nano reference, and opposite the frozen
  ESP32 board). The red LED is a hardware charge indicator, not GPIO.
- **MAX30102 I²C: SDA = P0.17 (pad "017"), SCL = P0.20 (pad "020")** via `-D HR_SDA_PIN=29
  -D HR_SCL_PIN=28` in `platformio.ini` (the Feather default SDA P0.12 isn't broken out here, plus
  a pull-down/bootloader quirk on some clones). Those flags take **Feather-map Arduino numbers,
  not P0.xx**. Only mapped pins are addressable — pads P1.00/P1.04/P1.06/P1.11/P1.13 are absent
  from `g_ADigitalPinMap` and can never carry I²C. P0.17/P0.20/P0.22 (Arduino 29/28/30) are free;
  avoid P0.09/P0.10 (NFC) and P0.24/P0.25 (UART).
- **Mac-freeze precaution:** entering ACTIVE (fast adv + full-duty scan + HR) can glitch a marginal
  bus-powered USB port and **freeze macOS**. **Power the board from a charger or battery, not the
  Mac, when exercising modes; drive SOS/inject from the phone.** `TX_DBM_FAST` is a `#define` —
  drop it (e.g. to 0) when bench-testing on USB.

**Milestone status:**

- **M1/M2 done** — beacon; GATT + 3 chars + `CMD_*` + state machine + 10-min INJECT timeout.
- **M3 done** — MAX30102 ported (Arduino `Wire`, ~50 Hz FIFO-drain gate in `loop()`, no task); same
  contract as ESP32. Beat detection: **SparkFun MAX3010x PBA** (`heartRate.h` via `lib_deps`; our
  register driver stays, the MAX30105 class is unused) plus our interval window and median-of-5.
  Samples are fed as `ir >> 2` — the PBA DC estimator computes `(x << 15)` in 32-bit and overflows
  on raw 18-bit samples ≥ 2^16.
- **M4 done** — identity via **`InternalFS` (LittleFS)**: `/identity` + verified `/identity.tmp`
  replacement, full per-state gating (`mfr[11]` mirrors storage). Authorize callbacks run with
  `useAdaCallback=false` (synchronous SD context); flash writes are deferred into `loop()`.
- **M6 done** — mesh relay; extended the mfr payload 12 → 19 bytes.
- **M6b done — identity over the mesh.** An ACTIVE band with stored identity also broadcasts
  **"BNDI" fragment adverts** (own magic; ≤13-byte chunks, 192 B → ≤15 fragments, exactly filling
  the 4-bit total field; version bumped per write): `[6..8]` originator id, `[9]` boot id, `[10]`
  identity version, `[11]` total<<4|index, `[12]` hops, `[13..]` chunk. One per ~1.2 s as a 250 ms
  train (lowest priority) — a full 15-fragment cycle ≈ 18 s. Relayed like life packets (same
  TTL/backoff; dedup key `0xF000|ver<<4|idx` folded into the seq field); dedup expiry **30 s** lets
  stable-keyed fragments re-relay for phones arriving mid-rescue. The Find scanner reassembles them
  (a direct GATT read stays authoritative); the Inject scanner ignores "BNDI" by magic.
  **Privacy:** broadcast only in SOS, but readable by any BLE listener — accepted tradeoff,
  document in the thesis.
- **M7 done — mesh neighbour reporting.** Each ACTIVE band tracks bands heard **directly** (hop-0
  only; 8-entry table, RSSI EMA α=1/4, 10 s staleness) and broadcasts **"BNDN" adverts** every
  ~3 s: `[6..8]` reporter id, `[9]` boot id, `[10]` seq, `[11]` hops, `[12]` count (1–3), `[13..]`
  4-byte entries (neighbour id + RSSI as −dBm). Seq bumps per emission so reports are always
  dedup-fresh; >3 fresh neighbours rotate round-robin; dedup nibble 0xE, same TTL. **Airtime
  priority: relays > own beacon > identity frags > neighbour table.** Soteria folds reports plus
  its own receptions into a published `meshEdges` graph (rebuilt 1 Hz, 15 s edge staleness); the
  `MeshMapView` topology UI was removed in v4.6, but the graph stays live for the people report and
  mesh-assisted survey placement.
- **M5 pending** — light sleep, tiered SOS (beacon vs engaged), burst HR. M6 scans even in STANDBY
  (wake sniff ~8 %); the standby-µA win needs duty tuning + measurement (the Adafruit core's
  tickless idle already gates the CPU during `delay()` via `sd_app_evt_wait()`).

### Mesh: SOS wake-flood + vitals relay (M6/M7)

Find mode consumes the mesh. Inject mode keys bands by CBPeripheral and **ignores relayed foreign
payloads** (`hops > 0`): an ACTIVE band re-advertises neighbours' payloads under its own address,
so ingesting them would spoof state/id-present — flipping Open/Injected, or revealing the inject
form on an SOS-locked band. It categorizes only from a band's own hop-0 adverts.

- **Wake flood:** travels via the **state byte**, not a separate packet. STANDBY bands run a
  low-duty **wake sniff** (scan interval 2 s / window 160 ms, ~8 %); hearing any `state==ACTIVE`
  packet promotes them to ACTIVE, rippling the SOS outward ~2 s/hop. A woken band stays woken — no
  loops or storms. Pre-mesh 12-byte firmware still carries the state byte and can wake a current
  sniffer, but without the mesh header its vitals can't be relayed. Trigger: the phone's SOS
  (`CMD_WAKE` over GATT to direct bands) or serial `w`. No broadcast stand-down — Inject mode
  resets bands individually (confirmed `RST`; the reset band persists the wake-flood inhibit).
  STANDBY bands only sniff, never relay, so phones see them only directly.
- **Vitals relay (ACTIVE only):** full-duty scan (100/50 ms, passive, −95 dBm RSSI floor); floods
  every other **ACTIVE** band's life packet. Drops its own; drops non-ACTIVE packets (keeping
  foreign STANDBY payloads from spawning phantom rows or spoofing Inject mode); drops already-seen
  `(orig,boot,seq)` via a **32-entry dedup cache, 30 s expiry**; drops at TTL (**8 hops** — the
  wake flood itself is unlimited via the state byte); else re-advertises with `hops+1` after a
  **20–120 ms random backoff**. Relays flow through an 8-entry queue with a 2 s staleness drop,
  airing as ~400 ms adv trains (own BNDI/BNDN: 250 ms). **Own-beacon fairness:** the own hop-0
  packet takes priority once per second (250 ms `OWN_HOLD_MS` hold) so a surrounded band can't
  starve its own advert. Per-RX serial logging sits behind `MESH_LOG`, default **off** — blocking
  USB-CDC writes in the BLE task stall relaying in a dense fleet; build with `-D MESH_LOG=1` for
  per-RX logs. Low-rate TX/wake/state logs stay on regardless.
- **TX power / range:** all states **+8 dBm** (nRF52840 max). STANDBY was raised −12 → +8 dBm
  (`TX_DBM_STANDBY`) after a plain glass door killed the −12 dBm beacon (coated glass attenuates
  20–40 dB); it costs a few µA, and 0 dBm reclaims them. More range = Coded PHY + more hops, not
  more dBm.
- **Serial keys** (into `pio device monitor`): `w` = wake into SOS/ACTIVE (as the phone's SOS; the
  band then wake-floods its neighbours), `s` = standby, `b` = blink, `i` = inject, `?` = status,
  `o` = **hidden originator** test mode (emits only, **omits the service UUID**, no scan/relay, so
  Soteria can't see it directly — forces a clean multi-hop topology for the hop demo without
  relying on RF distance).
- **Find-mode mesh behaviour (`BLEScanner`):** bands are keyed by the **mesh originator id in the
  payload**, not CBPeripheral — a relay-only band gets its own row with a `via N` badge. A direct
  CBPeripheral is recorded **only** for hop-0 packets (GATT ops are hidden for relay-only bands)
  and **dropped after ~10 s without a hop-0 packet**. RSSI/hops use a best-path window (lowest hops
  in the last 5 s, mean RSSI on that route). Legacy (<19 B) packets → name-derived id + hop 0.
  Serial GATT queue: **6 s per-op timeout** — iOS never times out a pending connect, and without it
  an out-of-range connect wedges the queue and the SOS button. SOS "busy" counts only pending
  `CMD_WAKE` ops (a ping doesn't disable SOS). Identity re-fetches on a **5 s throttle** while a
  band is in SOS with identity stored but unread. INJECT uses the fast-adv **5 s "lost"** threshold,
  not 15 s. Per-advert publishes coalesce to **~5 fps** so allow-duplicates can't freeze the UI.
- **Caveats:** relayed RSSI is distance to the nearest relay, not the victim. Per-band commands
  (ping, and the *initial* SOS) are single-hop GATT — only the SOS *state* floods, so you can't
  ping a band you can't reach directly (identity does arrive via BNDI).

**Bluefruit notes:** short writes (≤MTU) hit the write-**authorize** callback (we send the reply);
long writes are buffered into the regular write callback. The advert republishes only on
state/id-present change — the SoftDevice keeps advertising the last payload, and liveness flows via
the GATT counter notify.

## iOS app (one app, Find + Inject modes since v6.0)

- SwiftUI, single-window, `@main` in `SoteriaApp.swift`. `ContentView.swift` owns the mode switch
  and the Find surface; `InjectView.swift` + `InjectScanner.swift` are Inject mode. CLI
  verification build (no signing):
  `xcodebuild build -scheme Soteria -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO`
  (run from the `.xcodeproj` folder; a lone `appintentsmetadataprocessor` warning is normal noise).
  Real testing needs a **physical iPhone** — the simulator has no CoreBluetooth.
- **`BuildInfo`** (`BuildInfo.swift`: `stage`, `version`, `date`) renders since
  v1.1.1 INSIDE the unfolded mode-switcher menu — a disabled title+subtitle row ("BETA v1.1.1" over
  the build date) in its own Section under the two mode entries. The collapsed bubble is plain
  "Find ⌄"/"Inject ⌄" (the v1.0.1 tiny-lines variant was reverted by user request). There is NO
  bottom footer anymore (`SoteriaBuildFooter` was deleted, the short-lived barless BETA 1.0 footer
  included) — the mode backdrop runs to the screen's bottom edge. **The version counter was RESET 2026-07-18: ALPHA 6.2.1 → `stage = "BETA"`,
  `version = "1.0"`** — v6.x references in this file are that pre-reset ALPHA line; bumps continue
  1.0.1, 1.1, … under BETA. **MANDATORY on every `.swift` edit: bump `BuildInfo.version` AND
  refresh `BuildInfo.date` to the actual current date+time from the `date` command**
  (`date "+%Y-%m-%d %H:%M"`) — never a guess, in the same edit.
- **App identity:** target/scheme **`Soteria`**, bundle id **`TP.Soteria`**; widget extension
  **`SoteriaWidgetsExtension`**, bundle id **`TP.Soteria.SoteriaWidgets`**. The standalone Soteria
  Inject app (`TP.Soteria.Inject`) is **retired** as of 2026-07-18 — delete it from phones.
  Soteria's own bundle id is unchanged, so the merge needs no fresh install or permission re-grant.

### Mode switch (v6.0)

- `AppMode` + `AppModePicker` + `AppModeSwitcher` (`AppModeSwitcher.swift`): a top-left toolbar glass
  bubble on BOTH pages (v6.0.4, `ToolbarItem(placement: .topBarLeading)`, the same native glass as
  every other toolbar control). Tapping opens the two-entry menu, which also carries the
  `BuildInfo` row. There is NO navigation title on either page (v6.0.5 — the bubble already names
  the mode; both set `.navigationBarTitleDisplayMode(.inline)` with no title string). **iOS 26
  gotcha, why it is NOT the title:** a LARGE title no longer presents `.toolbarTitleMenu` (no
  chevron, taps ignored; only INLINE titles keep the affordance) — v6.0–6.0.2 used
  `.toolbarTitleMenu` as the only switch and shipped with Inject mode unreachable. Don't regress.
  Find mode's share menu sits RIGHTMOST in the top-right toolbar group (after refresh, v6.0.4 — it
  was top-left before the switcher took that slot).
  Each mode keeps its own NavigationStack, toolbar, and alerts.
- **Depth-push flip animation** (BETA 1.13, `ModeTransition.swift`) — outgoing surface scales toward
  the camera and fades, incoming content lands and staggers in. **Full mechanics in
  IMPLEMENTATION-NOTES.md; read it before touching the transition.** The rules that must not
  regress: flips go through ContentView's **`modeBinding`** (stamps `modeFlipAt` before `appMode`);
  `body`'s root is a **ZStack** with Find at `zIndex(1)`; the ONE `.ignoresSafeArea(.container)`
  lives on that root, never inside a surface, and must be `.container` (the default also ignores
  the keyboard, killing Inject's keyboard avoidance); insertions are **opacity-only** (geometry in
  a combined transition gets cut short); both NavigationStacks carry
  `.containerBackground(Color.clear, for: .navigation)`; backdrops live in `modeBackdropBase` and
  never ride the surfaces; entrance/exit modifiers must stay visually inert once settled; Reduce
  Motion collapses everything to a 300 ms crossfade.
- ContentView owns everything that must survive a flip: both scanners (`@StateObject`), the
  `SurveyEngine`, and the Inject form drafts (`injectDrafts: [UUID: IdentityDraft]`, passed as a
  `@Binding`, so half-typed wearer forms survive flips). Cosmetic Inject state (expanded rows,
  section collapse, confirmation alerts) is view-local and deliberately resets on a flip — known
  consequence: a failed injection that resolves while Find mode is up is only visible after
  re-expanding the row.
- **The survey keeps RUNNING through mode flips** (headless, like Find's map→list switch). The
  scenePhase/hasSOSBand lifecycle guards (freeze on background, freeze + return-to-list on SOS
  loss) are hoisted onto the root in `ContentView.body` so they fire in both modes; they rely on
  ContentView observing the Find `BLEScanner` as `@StateObject`, so do NOT move that observation
  into a child view without re-homing the handlers.
- Audited and accepted: every Find-scanner publish (~5 fps in a live fleet) re-evaluates the root
  switch and the Inject container while it shows. The typing path is shielded by
  `InjectBandRow: Equatable` — that conformance is load-bearing, keep it.

### Two scanner classes, one radio

`BLEScanner` (Find) and `InjectScanner` (Inject) are SEPARATE classes on SEPARATE
`CBCentralManager`s, deliberately NOT merged: Find keys bands by mesh originator id (relay rows,
BNDI/BNDN, session persistence, Live Activity feed); Inject keys by CBPeripheral (GATT
identity-write queue, advert-based write confirmation). iOS shares the underlying radio scan, so
the duplicate cost is per-advert parsing only.

`InjectScanner` is created at launch but radio-silent until `activate()` on the first switch into
Inject mode; after that it is never stopped by mode flips (stopping would tear down in-flight GATT
ops and the 10 s advert-based identity confirmations). It IS paused on backgrounding when idle
(`pauseForBackground()` — no op in flight or queued, no pending confirmation) and re-armed on
foreground, because the merged binary runs under Soteria's `bluetooth-central` background mode,
which the standalone Inject app never had.

Deliberately near-identical behaviour: same UUID/characteristics/parser; same reachability
thresholds (**30 s unreachable; "lost" at 5 s for fast-adv states ACTIVE/INJECT, 15 s for
STANDBY** — "lost" greys the row but keeps it visible); same RSSI smoothing (5 s sliding-window
mean, since raw RSSI is too jittery for sort order); same serial-op queue (one BLE op in flight:
connect → discover → op → disconnect → next); both pass
`CBCentralManagerScanOptionAllowDuplicatesKey: true` (without it iOS delivers one packet per
peripheral and byte changes stop arriving).

**Deliberate queue divergence (v1.5.1):** Inject's per-op timeout is **12 s** while Find keeps 6 s
— Find's ops target fast-adv ACTIVE bands, but Inject's Start Injection connects to STANDBY bands
advertising every ~3 s, where 6 s ≈ two connect chances and healthy bands timed out. Inject's
status-tracked ops also **auto-retry transient failures** (timeout, failed connect, mid-op
disconnect): 3 attempts total, re-enqueued at the BACK of the queue so a bulk SOS reset works
through every band instead of permanently dropping whichever hit a busy radio moment. Retries only
run while the band is still reachable AND its advertised state still warrants the op
(`shouldRetry`). GATT-level errors (write not permitted, char not found) fail immediately; pings
never retry.

### Find mode + app-wide services

- **Background scanning:** `UIBackgroundModes = bluetooth-central` lives in a real
  `Soteria/Info.plist` — there is **no** `INFOPLIST_KEY_UIBackgroundModes` build setting (tried; it
  is silently dropped) — merged via `INFOPLIST_FILE`, with a folder-sync membership exception so it
  isn't also copied as a bundle resource. The central uses restore identifier `"SoteriaCentral"`
  plus a deliberately empty `willRestoreState`. iOS coalesces adverts in the background, so
  reachability switches to `unreachableAfterBackground` (**180 s**) while backgrounded — otherwise
  every band flaps unreachable between wakeups.
- **Session persistence (v5.2):** the whole search session survives app restarts —
  `SessionStore.swift` (atomic JSON in Application Support/Session/), `bands.json`, `survey.json`,
  `surveylog.jsonl`. Only the toolbar Refresh wipes it. A restored survey wakes FROZEN and
  re-anchors on map entry rather than wiping, GPS-bounded since v1.7, with a 20 s watchdog so the
  gate can never hang. **Full rules — save triggers, unreadable-file handling, resume-anchor
  geometry — in IMPLEMENTATION-NOTES.md.**
- **Live Activity** (lock-screen banner + Dynamic Island): reachable count, SOS count, closest
  directly-heard band. Lives in the `SoteriaWidgetsExtension` target;
  `BandActivityAttributes.swift` compiles into both targets and duplicates the SignalScale colour
  thresholds — **keep the two in sync**. **Its housekeeping invariants are hard-won and easy to
  break — see IMPLEMENTATION-NOTES.md before editing `BandLiveActivityController`.**
- **Global SOS = the bottom SOS dome** (BETA 1.1): `CMD_WAKE` to every reachable band, armed by a
  **3 s HOLD, not a tap**, counting 3-2-1 with a Taptic click and a backdrop ring "ladder" per
  tick, then a 15 s ring-cascade radiate phase if ≥1 band was commanded (zero bands → "no direct
  link" hint and NO radiate, because mesh-only/restored bands have no direct peripheral and
  radiating would lie). Grey and inert when nothing is commandable. Mounted on every Find surface
  EXCEPT the survey map; the band list keeps 88 pt bottom padding. **Geometry, gesture choice,
  haptics plumbing and timing rules are in IMPLEMENTATION-NOTES.md — read it before editing
  `SOSDomeButton`, `SOSCountdownLadder` or `SOSRingCascade`.** The old toolbar SOS pill and its
  confirm popover were removed in 1.1 — don't resurrect them. Refresh also ends a running radiate.
- **Band rows:** the refresh control is a **`Menu`** whose destructive action clears + rescans
  (replaced the old modal `.alert`). Per-band `bell.fill` writes `CMD_BLINK`, only when in SOS +
  reachable. Rows show identity only when ACTIVE with identity stored; collapsed SOS rows show the
  compact `A. Reich`; non-SOS rows never expose a name. Identity is fetched once per SOS session
  (on the false→true ACTIVE transition), cached, and nil when the band drops out of ACTIVE. Sort
  modes ID / Signal / Pulse, default Pulse, via the shared `BandSortMenu` (also used by Inject).
  Since v1.6 the reachable list splits into two collapsible sections, both expanded by default:
  **SOS** on top (red, text-only header) then **STBY** (blue). INJECT-state bands deliberately live
  in the STBY list with the row badge reading `INJECT` (renamed from `SETUP` in v1.6 to match
  Inject mode). Unreachable bands stay in a collapsed section with last-broadcast BPM frozen. Left
  column: signal icon + `N/10` for direct bands, mesh icon + `via N` for relayed. The
  RSSI→`N/10`→colour mapping lives in the shared `SignalScale` enum (`SignalScale.swift`) — change it
  there only.
- **Session export** (`SessionReport.swift`): the share button offers **People report** (priority
  table, per-band detail, deduped mesh topology, and a legend covering RSSI≠distance and "no
  reading"≠"no pulse" — written as `Soteria-Report_<stamp>.md`) or **Collected map data** (survey
  JSONL). **NOT a `ShareLink`** — ShareLink+Transferable froze for 10–15 s. Instead
  `SessionReport.writeReportFile` writes immediately and a wrapped `UIActivityViewController`
  (`ActivityShareSheet`) presents via `.sheet(item:)`, with an `isExporting` spinner covering the
  gap. Since v1.9 both actions defer the write by one 150 ms MainActor beat: the write plus sheet
  construction used to run in the SAME runloop turn as the `isExporting` state change, so the
  toolbar's loading ring never rendered and the tap looked dead. The entry point is a native `Menu`
  (not a confirmation dialog), so the share bubble expands like Sort.

### App design identity (since v5.0)

- `SoteriaDesign.swift` is the visual contract (it also hosts the shared `BlinkingDots`): **red** is
  only SOS, destructive, or genuinely dangerous; **blue** is operational emphasis (STBY/INJECT
  badges, the primary injection workflow, the locator bell); **purple** is mesh; **grey** is
  lost/unavailable. Ordinary toolbar/glass controls and menu symbols use the system primary colour
  rather than inheriting a global blue tint. Intentional exceptions: the direct-signal scale (0–3
  red, 4–6 orange, 7–10 green, grey when lost; its `N/10` text is primary while live and grey only
  when lost — keep the Live Activity's duplicated thresholds in sync via
  `BandActivityAttributes.signalColor`), the battery traffic light, and the mode backdrops. The
  battery **icon** is green above 50 %, yellow 20–50 %, red below 20 %, grey when the band is lost;
  its percentage stays primary while live and greys only when lost. Those thresholds are duplicated
  in the Find `BandRow` and `InjectBandRow` — change both together.
- Both modes' lists are `ScrollView`/`LazyVStack` collections of the canonical
  `.soteriaBandBubble()` treatment. **Do not regress them to plain table rows.** Row content
  differs per mode, but outer padding, radius, and glass are shared.
- **List section headers are `SoteriaSectionHeader`** (v1.2.1) — plain text, NO glass bubble:
  headline title in the section's semantic colour, count in secondary on the right; passing an
  `isExpanded` binding makes the whole header the collapse toggle with a rotating trailing chevron.
  Since v1.4 all four sectioned lists are collapsible: Inject Open (blue, `tray.fill`) is the ONLY
  one expanded by default; Inject SOS (red, text-only — no symbol, user request), Inject Injected
  (blue, `checkmark.circle.fill`), and Find Unreachable (grey, `wifi.slash`) start collapsed. The
  former glass-bubble collapse buttons (Find "Unreachable", Inject "Injected") were replaced by user
  request in 1.2.1 — don't reintroduce them.
- Prefer native SwiftUI controls and `.buttonStyle(.glass)` / `.glassProminent`. Custom cards use
  `.glassEffect(.regular.interactive())` (v6.2.1 — plain `.regular` renders a milkier frosted
  platter than the `.glass` buttons; interactive matches them, verified side-by-side).
  `SoteriaGlassCard` explicitly substitutes an opaque system grouped surface when
  `accessibilityReduceTransparency` is set. **Do not hard-code translucent backgrounds that bypass
  the user's accessibility setting.**
- `SoteriaBackdrop(mode:)` (v6.2, geometry and alphas implemented verbatim from the
  `design_handoff_mode_backgrounds` README) renders the mode-identifying page backgrounds: **Find**
  = red bottom-anchored stepped "target rings" plus a fine red dot grid fading in from the
  top-left; **Inject** = a soft blue glow rising from the bottom plus the same dot grid in blue.
  Both sit on a flat `systemGroupedBackground` base, static and non-interactive. In dark mode every
  accent alpha is multiplied ×1.5 (capped). `SoteriaBackdrop()` with no mode is the original
  restrained blue/purple gradient, kept ONLY for the survey map — the map draws its own metric
  grid, and a second screen-fixed pattern underneath reads as broken while the map pans and rotates
  (v6.1's short-lived square line grid was replaced by this). System navigation/toolbars, alerts,
  menus, sheets, pickers and date controls stay native so iOS owns their Liquid Glass behaviour.

### Sole map UI (since v5.0)

- Unavailable until at least one band reports ACTIVE/SOS; the map/list switch is a floating 50 pt
  bottom-right button. `MeshMapView.swift` was removed in v4.6 — `SurveyMapView` is the only map,
  and `SurveyEngine.start(scanner:)` runs automatically on first entry. Switching to the list
  preserves running evidence; Refresh clears it; loss or reset of the final SOS band returns to the
  list and freezes the survey (report and data stay exportable).
- **Visuals:** red person bubbles, blue `iphone` rescuer bubble. The rescuer ("You") bubble draws
  ONLY while `SurveyEngine.posePrecise` (v1.12, user request — after an indoor relaunch the pose
  jumps wildly until trust is re-established): AR tracking normal ≥1 s with any resume anchor
  resolved, or the pedometer fallback. A 1.5 s grace bridges momentary AR dips; a frame break or
  pending resume anchor drops it instantly. This is display-only — sample intake keeps its own
  `poseValid` gate; while the bubble is hidden the auto-fit frames the estimates alone or keeps the
  last viewport, and heading-up centering falls back to the bounds center. Sizes scale with clamped
  `sqrt(zoom)`; node radius is 14 pt since v1.5 (was 18 — the user found the map cluttered); 95 %
  ellipses are deliberately FAINT (fill 0.06 / stroke 0.32 — at the old 0.13/0.65, overlapping
  ellipses painted the map solid red). Under each bubble: the name, the ± search radius (primary
  colour), then — multi-floor only — the ▲/▼ floor offset on its own line in blue.
- The canvas + backdrop are FULL-BLEED since v1.5 (`.ignoresSafeArea()`; the grid draws behind the
  toolbar bubbles and home-indicator zone), with control overlays on a clear safe-area-sized
  sibling and the scale bar compensated via `bottomInset` — don't re-inset the canvas.
- **Solo mode (v1.5):** selecting a person hides everyone else (draw and hit-test both use
  `soloEstimates`; auto-fit frames just phone + soloed person; hidden bands keep their display-blend
  state because pruning runs against the FULL visible set). Tapping empty map deselects and brings
  everyone back; if the soloed person delocalizes, the filter falls back to showing all. The
  decorative blue sonar rings radiating from the phone were **removed** — don't reintroduce
  `drawRangeRings`. The visible survey elapsed timer was also removed; JSONL timestamps remain.
- **Localization gate: ≥12 spatial samples, no unresolved mirror ambiguity, 95 % confidence radius
  ≤20 m**; passing latches into `SurveyEngine.localizedIDs`. Mesh-only, ambiguous, low-confidence
  and under-sampled bands stay off-map behind a glass **Not Localized** button. Button and list are
  **one morphing glass bubble** (no popover, no sheet): a `GlassEffectContainer` with a shared
  `glassEffectID` inflates the capsule into a panel spanning the full width at **2/3 of the map
  height**, same 12 pt bottom edge as the button, deflating on close (header ✕, scrim tap, or when
  the list empties). The collapsed button is `.buttonStyle(.plain)` plus our own
  `.glassEffect(.regular.interactive(), in: Capsule())` — NOT `.buttonStyle(.glass)` — because the
  morph needs the glass surface to be our `glassEffect` shape. The panel holds scrolling canonical
  band bubbles plus the localization reason. The inflated panel covers the bottom-right corner, so
  `showNotLocalized` is a **Binding owned by ContentView** (`mapNotLocalizedOpen`) that hides the
  floating list/map switch (drawn above the map in ContentView's ZStack) while open; the map's
  `onDisappear` resets it.
- A localized person is never removed because its radio dies: the position stays, the bubble greys,
  and a compact last-seen timer replaces the icon. A confirmed movement revokes the latch and
  re-promotes only if the recent-only estimate independently re-passes the gate; an AR frame break
  may also revoke coordinates.
- SOS labels use compact names (`Arthur Reich` → `A. Reich`); tapping shows the shared `BandRow`;
  non-SOS is ID-only.
- **Gestures, orientation modes, heading, motion smoothing, auto-fit and the satellite underlay all
  have hard-won rules — see IMPLEMENTATION-NOTES.md before editing `SurveyMapView`,
  `SurveyMapMotion`, `MapGestureSurface` or `SatelliteTileStore`.** Headlines: gestures live on a
  UIKit surface (SwiftUI's Drag+Magnification pair cannot do simultaneous pan/pinch/rotate — don't
  regress); the compass button toggles north-up ↔ heading-up while a twist or pinch enters a third
  manual mode; **map points, inverse hit-testing, grid, uncertainty ellipses and the north arrow all
  share the same rotation** — any new map layer must use it too; the metric grid is drawn on
  EAST/NORTH axes, not the survey frame's x/y; heading
  follows the ARKit `phoneHeading` (two earlier designs failed — camera-forward-only, then raw
  CLHeading, which rubber-bands indoors); auto-fit sizes to a bounding CIRCLE so rotation never
  changes zoom; satellite tiles are web-fetched, multi-source and progressive, nothing bundled. All
  of it is display-only and must never alter solver samples or exported poses.
- **Status capsules:** two stacked top-left since v1.9 — the pose-quality label, and under it a
  **GPS-quality pill** (green ≤15 m hAcc / yellow ≤40 m / red worse, no fix, or >15 s stale; fed by
  `SurveyEngine.latestGPS`, the raw latest fix, deliberately unfiltered, display-only and never
  geometry; a 2 s periodic TimelineView keeps staleness honest when fixes simply stop arriving,
  since nothing publishes then). The operator-hint text bubble ("position ambiguous", "keep
  walking", …) was REMOVED in v5.4.1 by request — `SurveyEngine.statusHint` still computes the
  guidance and its inputs stay live, but nothing renders it. While `SurveyEngine.cameraObscured` is
  set — ARKit reporting `insufficientFeatures` for ≥1 s in AR mode, i.e. a physically covered
  camera — the pose capsule BECOMES a flashing red glass "Camera covered" warning, reverting the
  instant usable frames return. While covered, the pose is IMU-only dead reckoning (position
  freezes or creeps, heading stays gyro-true); BLE scanning and sampling are unaffected; GPS
  remains display/report-only, never victim geometry.

### Survey mode (`SurveyEngine` + `BandLocator`) — sensor-fusion victim localization

The rescuer's own MOVEMENT is the measuring instrument; firmware and BLE contract untouched. (The
v4.0→v4.5 tuning history is not retold here — per-log field-test analysis lives in
`03_iOSApp/Soteria/AnalysisTools/README.md` and the `v4x_validate.py` docstrings.)

- **Pose:** ARKit world tracking (headless `ARSession`, `worldAlignment = .gravity`, POLLED at
  10 Hz off `currentFrame`); fallback `CMPedometer` + fused compass (~1–2 % drift); accelerometer
  dead reckoning rejected (drifts meters in seconds). A mid-survey AR→pedometer fallback rotates
  steps through the AR-era `northAngle`, which is kept, not reset. CoreLocation is
  display/report-only (north arrow + GPS origin stamp — since v1.7 each fix is shifted back to the
  survey ORIGIN through the phone's survey position, with stored accuracy inflated by ~2 % of the
  offset, so the stamp no longer drifts with the walk), with ONE scoped exception since v1.7: GPS
  may re-pin the RESUME anchor's phone position — **never** victim geometry, samples, or the live
  pose. Sensors are foreground-only: the survey freezes on `.background` (a resumed ARSession gets a
  new arbitrary origin, and mixing frames silently misaligns samples); `.inactive` is allowed, and
  so is a Find↔Inject mode flip. Intake pauses during `.limited(.relocalizing)`; a pose jump > 2 m
  at > 8 m/s is a frame break → geometry resets with an operator hint.
- **Sampling:** RAW hop-0 RSSI per advert (`BLEScanner.directSampleHandler`; relayed packets are
  excluded — their RSSI measures the nearest relay). APPEND only after ≥0.3 m of movement; while
  stationary, MERGE into the newest sample as a capped running mean — one vantage = one sample's
  evidence, since uncapped stationary appends made ellipses inflate and drift. Every sample carries
  the phone altitude for the multi-floor model. **Exact intake constants in SURVEY-NOTES.md.**
- **Solver (`BandLocator` — pure math, no UI/BLE imports, `nonisolated`):** a per-band GRID
  POSTERIOR over (x, y), each cell fitting the log-distance model `rssi = P0 − 10·n·log10(d)`.
  **Key trick:** P0 and n are per-band unknowns, so constant rubble attenuation lands in P0 and
  cancels — the band is localized by how RSSI *changes* along the walk, not by absolute level.
  Posterior mean = estimate; covariance = honest uncertainty ellipse; a distant second mode flags
  the straight-trail MIRROR AMBIGUITY (UI: "walk an L") and ships as `secondaryPosition`. Bands with
  no direct fix but BNDN links to ≥2 confident bands get a rough dashed trilateration. Gates: **≥8
  samples, ≥3 m trail diagonal**; solves every 1.5 s on a detached utility task. **All fit
  constants, the P0 physical cap, refine grid, bimodal/lobe handling and display smoothing are in
  SURVEY-NOTES.md.**
- **Multi-floor level model (v1.3):** the P0 trick only cancels attenuation CONSTANT over the walk,
  so an operator changing floors (measured **10–17 dB/storey**) used to read as "the band moved".
  `solve()` therefore dwell-clusters sample altitudes into walk LEVELS, gives each its own intercept
  with the slope pooled, and scores one grid pass per **band-floor hypothesis**, shipping the winner
  as `BandLocationEstimate.levelZ`. The movement detector predicts each sample with ITS level's
  intercept, so floor changes no longer read as moves. **Regression invariant: one level ≡ the
  historical 2-D solver bit-identical** — `AnalysisTools/multifloor_validate.py` part D must print
  0.000000, and that script is the current baseline. **The 7 dB detector threshold must not be
  raised** (real moves run 7.0–9.4 dB; a raise blinds them). UI: the map draws a `▲/▼ N m` line
  under the ± radius when the fitted level differs from the operator's CURRENT altitude by >1.5 m;
  the people report quotes `level ≈ ±N m above the survey origin` — meters, never "floors", since
  storey heights vary. **Clustering params and the field-log incident in SURVEY-NOTES.md.**
- **Movement handling:** the solver assumes a STATIC band, so movement escalates in tiers — a
  residual-statistic SCREEN (the operator's body alone shadows the link 10–20 dB, so the flag never
  acts on its own), then CONFIRMATION in position space against a recent-only fix before anything is
  adopted, then a "re-walk to verify" hint, and only at the far end a drop-and-`relocating`. A
  stationary phone can't trigger any of it. **Don't reintroduce v4.1's flag-and-drop** —
  field-tested WORSE than v4.0. A proactive straight-trail hint fires before ambiguity develops.
  **Thresholds, streak counts and windows in SURVEY-NOTES.md.**
- **Raw survey log (`SurveyLog`, JSONL):** `meta`; 10 Hz `pose` rows (incl. `z` + `pitch`); EVERY
  hop-0 packet as an `rssi` row (band, dBm, phone x/y, sampler action, `z` + `lat` ms — record-only,
  the solver stays 2-D); `solve` rows (incl. viaMesh + recentMismatch); `event` rows. **Collected
  map data** writes `Soteria-SurveyLog_<stamp>.jsonl`; the log's `t` column matches the status bar's
  elapsed capsule, so filming the screen aligns video with log.
- **Standing rule: no `BandLocator` change ships without replay-validating on ALL field logs** (five
  as of v1.3; `AnalysisTools/multifloor_validate.py` is the regression baseline) — paper-correct
  ideas regressed there twice, and the harness caught a lobe-teleport bug that review missed.
- **Tested and REJECTED — don't reintroduce without new evidence** (numbers in SURVEY-NOTES.md, the
  AnalysisTools README and validate-script docstrings): MAP n-prior scoring, grid
  boundary-expansion, raised nMax 8–10, TX-power AD parsing, particle filter, per-channel RSSI (iOS
  doesn't expose the adv channel), percentile-RSSI filters, Huber/RANSAC, the always-on peak-anchor
  term, peak-consistency lobe selection, and a frozen 30–60 s detector reference.
- **Export:** `SurveyReportData` puts only confidence-gated localized estimates in the people report
  (x/y meters from survey origin, ±radius, method, GPS origin when known). **Info.plist** carries
  `NSCameraUsageDescription`, `NSMotionUsageDescription`, `NSLocationWhenInUseUsageDescription`;
  `import Combine` is required explicitly in SurveyEngine (this SDK doesn't get `@Published` through
  SwiftUI alone).
- **Physics floor (be honest in the thesis):** RSSI through rebar and concrete caps this at a
  few-meter blob; iOS exposes no BLE phase/AoA and the band has no UWB, so quiet-band precision is a
  hardware problem, not a solver problem. Pipeline: coarse (mesh) → fine (survey ellipse +
  warmer/colder) → pinpoint (find-me blink/buzzer).

### Inject mode (`InjectView.swift` + `InjectScanner.swift`)

- No SOS button — this is the setup surface. Per-band expandable row: First/Last Name, Birthday,
  Gender, plus optional Social No. (SSN), Blood Type (menu picker, "Unknown" default),
  Predispositions (Vorerkrankungen, free text) and Emergency Contact (free text, name + number) —
  the four optional fields feed identity wire fields 5–8 (v1.14). The form **stays hidden until the
  band confirms INJECT state** (only "Start Injection" before). The top-bar refresh is a morphing
  `Menu`, not a modal alert, matching Find mode; per-band clear/reset stay second-confirmation
  alerts. Refresh clears the scanner and row expansion but keeps `injectDrafts` (owned by
  ContentView).
- Buttons by state: **STANDBY** → "Start Injection" (`CMD_INJECT`). **INJECT** → "Cancel"
  (`CMD_STANDBY`) + "Inject" (writes identity); if `hasIdentity`, also destructive "Clear injected
  data" (empty write). **ACTIVE** → no form; locked label + destructive **RST** behind a second
  confirmation (`CMD_STANDBY`; clears the SOS latch, inhibits the wake flood).
- Categories (order and defaults reworked v1.4 by user request): **Open** (reachable non-ACTIVE, no
  identity) sits on TOP and is the only section expanded by default, since injecting is this page's
  job; **SOS** (reachable ACTIVE) and **Injected** follow, both collapsed. All three headers are
  collapsible `SoteriaSectionHeader`s, same design as Find's Unreachable. The toolbar carries the
  shared `BandSortMenu` — the same
  bubble as Find minus Pulse (ID / Signal, default Signal; `InjectBand` has no BPM) — applied within
  each section with a name tie-break. Unreachable bands just disappear (they return in range). Ping
  (`bell.fill`, `CMD_BLINK`, the same 36 pt glass circle as Find's bell) works in any state. Display
  IDs strip `SOTE-` (and legacy `BAND-`) to the six-hex serial. Restored or already-running
  CoreBluetooth scans reconcile the published `isScanning` flag (same fix as the Find scanner).
- Inject mode shares Find's glass bubble list, backdrop, native glass buttons and semantic palette.
  Reset/clear stay red; Start Injection, Inject, completed state and STBY stay blue; ordinary
  controls stay primary; the ping bell is explicitly blue. In both modes the `ID` label is always
  bold (v6.2.1 — it briefly toggled bold-only-when-expanded).
- Identity writes don't show "Saved" from the GATT callback alone: Inject mode waits for the band's
  own advert to transition INJECT→STANDBY with the expected identity-present bit (set for
  inject/update, clear for wipe). No durable confirmation within 10 s = retryable failure — this
  covers the nRF52's intentionally deferred flash transaction.
- **Identity wire format** (8 fields since v1.14):
  `"<First> <Last>|<Age>|<Gender>|<YYYY-MM-DD>|<SSN>|<Blood>|<Predispositions>|<Contact>"`. The 4th
  field (birthday) and fields 5–8 (SSN; blood type "A+"…"O-" ASCII; predispositions; emergency
  contact) are all **optional on the read side**. Inject mode always writes the birthday; of the
  optional tail it writes an EMPTY placeholder for a blank field that has a filled one after it
  (position is meaning) and drops trailing blanks entirely, so an SSN-only identity encodes
  byte-identically to pre-v1.14. The Find-side parser treats missing and empty fields both as "not
  recorded" and falls back to the shorter legacy shapes. Find mode shows SSN, blood,
  predispositions and contact on the expanded band card and in the people report; free text is
  sanitized like the names (`|` stripped) and everything counts against the same 192-byte
  `IDENTITY_MAX`. The birthday is written by `IdentityDraft.payload()` as literal Gregorian Y/M/D in
  the writer's **local calendar/timezone** via `String(format:)` — deliberately no `DateFormatter`,
  so a non-Gregorian locale or timezone edge can't shift the date; the Find side parses with UTC +
  en_US_POSIX and formats for the reader's locale. `payload()` is the single source of draft
  validity: it strips `|` from free-text fields and enforces the 192-byte `IDENTITY_MAX`
  UTF-8-aware (the form shows a too-long warning).

## Known gotcha: iOS GATT cache

iOS caches the GATT layout per peripheral and does **not** invalidate it when firmware changes a
characteristic's flags (e.g. read-only → read+write on the identity char). Symptom: "Writing is not
permitted" — or a write succeeding in one mode and failing in the other — long after a firmware
update. Inject mode translates `CBATTError.writeNotPermitted` into a user-actionable instruction
(the Find-side write path ignores the error and fails silently). Fix: toggle Bluetooth off/on, or
"Forget" the band in Settings → Bluetooth. The nRF52 port does not register Service-Changed
(Bluefruit's `configServiceChanged(true)` is never called), so that toggle is the only flush.
**Debugging a "write not permitted" the code clearly permits? Toggle Bluetooth first.**

## Hardware (PCB rev A)

`05_PCB/SoteriaBand/DESIGN.md` is authoritative: round Ø 30 mm 4-layer board around the Raytac
MDBT50Q-1MV2, BQ25570 solar harvester, tabbed LIR3048 (~300 mAh), permanent USB-C with data,
BQ21040DBVR charger + NTC, MAX17048 fuel gauge, no LEDs (an SMD piezo buzzer is the find-me/INJECT
actuator — `CMD_BLINK` beeps instead of blinking, BLE contract unchanged), TC2030 pads for the
one-time bootloader flash. Component selection locked 2026-07-11; schematic captured 2026-07-14;
**board layout (pcbnew) not started.**

The schematic is **code-generated**: `tools/gen_schematic.py` emits `SoteriaBand.kicad_sch` with
every symbol embedded and nets explicit per pin (69 symbols / 43 nets, ERC 0/0, netlist `--check`
PASS). **Edit `build()` in that script and rerun — never hand-edit the `.kicad_sch`, it is
overwritten.** Verify with `kicad-cli sch erc --severity-all` plus `sch export netlist` piped back
through `gen_schematic.py --check`.

**Power target: SOS/ACTIVE must last ≥96 h on battery alone** — a victim under rubble gets no
light, so solar contributes 0 mAh during an entombment. That allows roughly 1–5 mA average, against
~30 mA for continuous ACTIVE: **duty-cycling is the whole game**, and the dominant cost is the CPU
awake for HR polling, not the sensor. The staged plan (tiered SOS beacon vs engaged, HR off the
INT pin, burst HR, per-sub-state adv/TX) and all remaining 2026-06 hardware direction — module
choice rationale, battery-% paths, SWD/APPROTECT flashing notes — live in `05_PCB/POWER-ROADMAP.md`.
Roadmap figures are design targets, **never** measured nRF52 results.

## Repo conventions

- **Git:** one monorepo at the tree root; GitHub private repo **`cherrycherry110/Soteria`**. Former
  nested per-app repos were absorbed 2026-07-13; **history is authoritative from 2026-07-13
  onward** — anything earlier is not in git. **Don't commit without being asked.**
- **Working copies:** `Desktop\Soteria` (Windows) and a Mac clone, synced via GitHub push/pull.
  Keep the repo path free of whitespace — PlatformIO/ESP-IDF refuse to build when project paths
  contain spaces; don't reintroduce one.
- **`Backups/` is gitignored and NEVER in git history.** The pre-GitHub dated full-tree snapshots
  (e.g. `20260512-V1.0`, `20260710-PreMeshMap`, `20260713-PreSurveyMap`) are archived only in the
  old Dropbox tree — `C:\Users\tompr\Dropbox\02_Coding\Backups` on the Windows box. Pre-migration
  baselines and the old `Search.png`/`Inject.png` icon sources exist solely there. It's a frozen
  archive — never edit it.
- Canonical field-test survey logs live in `03_iOSApp/Soteria/AnalysisTools/FieldLogs/` (the old
  top-level `Real World Data/` duplicates were removed).
- Numbered prefixes (`01_`–`05_`) are organizational, not load-bearing — don't renumber casually.
  `04_SoteriaInject/` was deleted 2026-07-18 when the standalone Inject app was absorbed; its
  history stays in git.
- The app's `BuildInfo.date` is a real `date`-command timestamp, not a guess.
