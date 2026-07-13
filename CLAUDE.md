# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project vision

Bachelor-thesis project: a wearable bracelet that helps first responders locate people trapped in
collapsed buildings after attacks or natural disasters. Three halves:

- **The Band** (`01_Band_nRF52/`, with `01_Band/` as an ESP32-C3 test-fleet port): broadcasts a
  MAX30102 life signal over BLE. An emergency ping moves directly reached bands into ACTIVE; their
  SOS state wake-floods through the bracelet mesh and ACTIVE bands relay vitals, identity fragments,
  and neighbour reports. The nRF52840 is the product direction. The two ESP32-C3 boards run a
  feature-parity mesh port for testing and are not the low-power production target.
- **Soteria iOS app** (`03_iOSApp/Soteria/`): the rescuer-side tool. On launch it scans for all
  reachable bands and lists them with signal strength, battery, heart rate (when active), and the
  wearer's identity (when active). A single global SOS button wakes every visible band into
  emergency mode. Per-band: a "find this one" LED ping. Stretch goal — an AirTag-style directional
  compass — has not been attempted.
- **Soteria Inject iOS app** (`04_SoteriaInject/SoteriaInject/`): the setup-side tool. Used once, by the
  bracelet's eventual wearer (or the person fitting it), to write personal data — name, birthday,
  gender — into the band's persistent storage over BLE. Categorizes bands as Open (not yet injected) or Injected
  (already configured). Can also wipe a band back to a blank state, and ping a band to physically
  locate it. Refuses to inject while a band is in SOS mode.
- **`02_SearchDevice/`**: empty placeholder for a dedicated rescuer-side handheld scanner, distinct
  from the iOS app. Not started.

**Always design with battery life as a first-class constraint.** The band must spend almost all of
its life asleep; anything that runs in standby has to justify itself. A solar cell is being
considered as a supplement to the battery.

The band firmware is developed in VSCode (PlatformIO). Both iOS apps are developed in Xcode.

## Repository layout

```
02_Coding/
├── 01_Band/                     # ESP32-C3 mesh test-fleet port (PlatformIO + ESP-IDF + NimBLE)
│   ├── src/main.c               # whole firmware lives here, ~1.6 k lines
│   ├── platformio.ini           # one env: [env:band]
│   ├── sdkconfig.defaults       # edit this for global ESP-IDF config changes
│   └── sdkconfig.band           # generated per-env, do not hand-edit
├── 01_Band_nRF52/               # nRF52840 primary firmware (PlatformIO + Arduino/Bluefruit)
│   ├── src/main.cpp             # whole firmware; see "nRF52840 port" section below
│   ├── platformio.ini           # one env: [env:band_nrf52]
│   └── tools/                   # Mac-side bleak mesh sniffers (BAND/BNDI/BNDN decode) — see README
├── 02_SearchDevice/             # empty
├── 03_iOSApp/Soteria/          # rescuer-side SwiftUI app (its own git repo)
│   ├── Soteria/                # app-target sources; folder is filesystem-synchronized in Xcode
│   │   ├── SoteriaApp.swift    # @main
│   │   ├── ContentView.swift    # UI + BandRow + SignalScale + BuildInfo
│   │   ├── BLEScanner.swift     # CoreBluetooth wiring, DiscoveredBand model, mesh ingest
│   │   ├── SurveyEngine.swift   # v4.0 survey mode: ARKit/pedometer pose + RSSI recorder + solver driver
│   │   ├── BandLocator.swift    # v4.0 survey solver — grid posterior over path-loss fits (pure math)
│   │   ├── SurveyMapView.swift  # v4.7 sole map: auto survey, confidence gate, lost-person retention
│   │   ├── SurveyLog.swift      # raw survey recorder (JSONL; main share-button export)
│   │   ├── SessionReport.swift  # Markdown session export + ActivityShareSheet
│   │   ├── BandLiveActivityController.swift  # app side of the lock-screen Live Activity
│   │   └── Info.plist           # ONLY UIBackgroundModes; merged into the generated plist
│   ├── SoteriaWidgets/         # SECOND TARGET: Live Activity widget extension
│   │   ├── BandActivityAttributes.swift  # shared with the app target (membership exception)
│   │   ├── BandLiveActivity.swift        # lock-screen banner + Dynamic Island UI
│   │   ├── SoteriaWidgetsBundle.swift   # @main WidgetBundle
│   │   └── Info.plist                    # NSExtensionPointIdentifier only
│   └── AnalysisTools/           # offline survey-solver replay harness (python + all four
│                                # 2026-07-13 field logs) — NOT app code, not in any target; see its README
├── 04_SoteriaInject/SoteriaInject/  # setup-side SwiftUI app (its own git repo)
│   └── SoteriaInject/             # source files; filesystem-synchronized
│       ├── SoteriaInjectApp.swift # @main
│       ├── ContentView.swift    # UI + BandRow + IdentityDraft + BuildInfo
│       └── BLEScanner.swift     # CoreBluetooth wiring (writes-only flavour)
├── 05_PCB/SoteriaBand/          # custom PCB rev A — DESIGN.md spec only so far (KiCad 10 capture not started)
├── Backups/                     # manual dated snapshots (e.g. 20260512-V1.0) — full tree copies
├── Real World Data/             # field-test survey logs as AirDropped off the phone (durable
│                                # copies live in 03_iOSApp/Soteria/AnalysisTools/FieldLogs/)
├── CLAUDE.md                    # this file
├── Rescue Bracelet Project Manifesto.pages  # thesis manifesto document, not code
└── soteria-icon-1024-light.png  # current app icon source (1024×1024); the old
                                 # Search.png / Inject.png sources exist only in Backups/ now
```

Both iOS apps use Xcode's **filesystem-synchronized groups** — new `.swift` files dropped in the
source folder are auto-discovered, no `.xcodeproj` edit required. Each app's source root is a
**separate git repository**; the top-level `02_Coding/` directory is not.

## Band firmware (`01_Band/`)

**Toolchain:** PlatformIO + Espressif **ESP-IDF** framework (not Arduino). BLE stack is **NimBLE**
(`CONFIG_BT_NIMBLE_ENABLED=y`); Bluedroid is disabled. Target board is `esp32-c3-devkitm-1`.
Logs/console are routed over the built-in **USB Serial/JTAG** (not UART0). On macOS the board
enumerates as `/dev/cu.usbmodem*` — `platformio.ini` globs that pattern, so the exact suffix doesn't
matter.

**Generic firmware, one env.** A single `[env:band]` builds the same image for any ESP32-C3.
Identity is derived at boot from `esp_read_mac(ESP_MAC_BT)` — the advertised name is `SOTE-` plus
the last 3 hex bytes of the BLE MAC (e.g. `SOTE-A1B2C3`), so flashing a fresh board produces a
unique band with no source or config edits.

`sdkconfig.band` is the generated full sdkconfig for the env. Only edit `sdkconfig.defaults` for
changes that should apply globally; the per-env file is regenerated by PlatformIO from defaults.

The ESP32 test-fleet firmware lives in one file (`src/main.c`). It mirrors the nRF52 M1–M7 mesh
behaviour and shared wire contract. Big sections inside it:

- **BLE / GAP / GATT** — NimBLE wiring, advertising, GATT service & 3 characteristics, connect
  callbacks.
- **State machine / mesh scheduler** — `band_state_t`; `mesh_task` is the sole state/advertising
  owner, while BLE callbacks stage requests.
- **LED** — LEDC PWM on GPIO 8 (active-low), updated non-blockingly by `mesh_task` for ACTIVE,
  find-me, and INJECT patterns.
- **MAX30102 HR sensor** — I²C bus init, register-level configure, FIFO drain at ~50 Hz, pulse
  detection (EMA DC baseline + peak detection + median-of-N intervals).
- **NVS identity + SOS latch** — transactional identity writes, persisted rescue state, and the
  post-reset wake-flood inhibit.
- **Mesh radio** — wake sniff, life-packet relay/dedup/TTL, BNDI identity fragments, BNDN neighbour
  reports, own-beacon fairness, and once-per-second liveness/GATT updates.

### State machine

The band has **three states**, all broadcast in the manufacturer-data state byte:

| State    | byte | Adv interval | TX power     | LED               | HR sensor | Identity write |
|----------|------|--------------|--------------|-------------------|-----------|----------------|
| STANDBY  | 0x00 | 3000–3200 ms | +9 ESP / +8 nRF | off            | shutdown  | accepted       |
| ACTIVE   | 0x01 | 100–150 ms   | +9 ESP / +8 nRF | steady dim     | running   | **refused** (SOS lockout) |
| INJECT   | 0x02 | 100–150 ms   | +9 ESP / +8 nRF | fast strobe    | shutdown  | accepted       |

Transitions are driven by `CMD_*` writes from the apps, the SOS wake flood, and the persisted rescue
latch. Autonomous transitions are limited to:

- A band that was in ACTIVE/SOS when power was lost boots back into ACTIVE. SOS is persisted on each
  real ACTIVE↔STANDBY transition (`01_Band`: NVS `namespace="band", key="sos"`;
  `01_Band_nRF52`: LittleFS marker `/sos`). This is deliberately a one-bit latch and is written only
  when it changes to avoid needless flash wear. A confirmed reset also persists a temporary
  wake-flood inhibit (`sos_block` / `/sos_block`) so nearby ACTIVE neighbours cannot instantly
  re-wake the band; it automatically rearms after 60 s without hearing an ACTIVE neighbour. If a
  transition write fails, both targets retry every 10 s only while RAM and persistent state differ,
  so a transient flash error cannot silently leave SOS volatile without adding steady-state wear.

- INJECT auto-returns to STANDBY on a successful identity write (the whole point of INJECT is to
  enable that one write quickly).
- INJECT auto-returns to STANDBY after `INJECT_TIMEOUT_MS` (5 min) with no identity write — safety
  net so an abandoned band doesn't burn cell at the fast adv rate.

**SOS lockout:** while in ACTIVE the band refuses (a) identity writes — `id_access_cb` returns
`BLE_ATT_ERR_WRITE_NOT_PERMITTED`; and (b) the `CMD_INJECT` command. Rationale: the wearer's data
must not change underneath a rescue. The Soteria Inject UI mirrors this — the form is hidden and a
lock label is shown in place of the Inject button. The firmware also treats a pending wake request
as locked; on nRF52, a deferred identity transaction is discarded if SOS becomes ACTIVE after GATT
authorization but before the LittleFS write runs.

### BLE contract

These UUIDs and the manufacturer-data layout are the **shared contract** between the firmware and
the two iOS apps. If you change them, change them in lock-step in all three places.

**Service & characteristics:**

| Role     | UUID                                       | Flags          | Notes |
|----------|--------------------------------------------|----------------|-------|
| Service  | `12345678-1234-5678-1234-56789abcdef0`     | primary        | scan filter on the iOS side |
| Counter  | `…56789abcdef1`                            | read + notify  | string `"#N"`, mostly a liveness/test channel |
| Command  | `…56789abcdef2`                            | write          | single-byte CMD codes (see below) |
| Identity | `…56789abcdef3`                            | read + write   | pipe-delimited UTF-8 string; persisted in NVS |

Identity characteristic semantics:
- **Read**: returns the stored identity, but only in ACTIVE; in STANDBY/INJECT it returns
  `BLE_ATT_ERR_READ_NOT_PERMITTED`. Personal data stays sealed until a rescuer wakes the band.
- **Write**: accepted in STANDBY or INJECT, refused in ACTIVE. Zero-length write = clear identity.
  Max length is `IDENTITY_MAX` (96 B). Successful writes are committed before runtime state changes
  (ESP32: NVS `namespace="band", key="identity"`; nRF52: verified LittleFS temp-file replacement)
  and, if the band was in INJECT, drop it to STANDBY. A failed nRF52 commit deliberately leaves
  INJECT visible so the operator can retry.

Production-integrity audit (2026-07-13): the ESP buffer is `IDENTITY_MAX + 1`, so the documented
96-byte UTF-8 payload and its NUL terminator both fit; it returns a GATT error and keeps the old
runtime value if NVS set/commit fails. The nRF52 writes and verifies `/identity.tmp` before replacing
`/identity`, recovers a verified temp file after an interrupted rename, and does not advertise the
new id-present state or exit INJECT unless the commit succeeds.

**Command bytes (single byte written to the command char):**

| Cmd          | Code | Effect |
|--------------|------|--------|
| `CMD_WAKE`   | 0x01 | → ACTIVE |
| `CMD_BLINK`  | 0x02 | 10 s LED find-me pulse; allowed in any state |
| `CMD_STANDBY`| 0x03 | → STANDBY and clear the persisted SOS latch (Soteria Inject's confirmed `RST`) |
| `CMD_INJECT` | 0x04 | → INJECT (ignored in ACTIVE — SOS lockout) |

**Advertising packet (current mesh format):** the primary advert contains flags plus **19 bytes**
of manufacturer data. The scan response contains the complete local name `SOTE-AABBCC` and the
128-bit service UUID (exactly filling its 31-byte legacy budget). The first 12 manufacturer bytes
remain the backward-compatible vitals layout:

  | Offset | Bytes | Meaning |
  |--------|-------|---------|
  | 0–1    | 2     | Company ID `0xFFFF` (test/unassigned) |
  | 2–5    | 4     | Magic `"BAND"` — iOS filters on this |
  | 6      | 1     | State (0x00 STANDBY / 0x01 ACTIVE / 0x02 INJECT) |
  | 7      | 1     | BPM: 0 = waiting/stale, 1–254 = reading, **0xFF = sensor malfunction** |
  | 8      | 1     | Beat age in seconds since last detected heartbeat (cap 254; 0xFF = none yet) |
  | 9      | 1     | uint8 counter — bumped each tick, proves liveness |
  | 10     | 1     | Battery % 0–100 (0xFF = unknown). **Hardcoded to 54 right now** — ADC not wired |
  | 11     | 1     | Identity present: 0 = persistent store empty (Open), 1 = injected |

The mesh header is appended at bytes 12–18: originator ID (3 B), boot ID (1 B), sequence (uint16
little-endian), and hop count (1 B). Both current firmware targets emit this 19-byte form. Both app
parsers retain a name-derived hop-0 fallback for older 12-byte firmware.

> **Naming note (Soteria rebrand):** the advertised local *name* is `SOTE-AABBCC` (rebranded from the
> old `BAND-` prefix as part of naming the whole project **Soteria**). The 4-byte manufacturer
> **magic stays `"BAND"`** (and the mesh sub-tags stay `"BNDI"` / `"BNDN"`) — those are internal
> on-wire signatures the apps filter on, never shown to a user, so they were deliberately left
> unchanged to avoid a lock-step contract break for zero visible benefit. Don't "fix" the mismatch
> by renaming the magic unless you change it in **both firmwares and both app parsers together**.
> The name suffix must stay ≤ 11 chars total (a 4-char prefix): the nRF52 packs name + 128-bit UUID
> into the 31-byte scan response with zero headroom, and Bluefruit's `addName()` silently truncates
> if it overflows.

All "live" bytes are picked up passively by iOS — no GATT connection needed to see state, BPM,
battery, or whether a band is "Open" vs "Injected". This is what lets the Soteria Inject categorize the
fleet without opening one connection per band.

### Why STANDBY's adv interval is 3 s (not 10 s)

iOS treats a band as unreachable if it hasn't seen an adv for 30 s. The original 10 s STANDBY
interval gave iOS only ~3 chances per window, so a single missed packet (channel collision, brief
RF interference, central scan duty cycle) could flicker a stationary band into and out of the
reachable list. 3 s gives ~10 chances per window while keeping advertising duty low. The current
firmware uses maximum TX power in every state for obstruction tolerance; STANDBY energy must be
validated on hardware together with its low-duty wake sniff.

If you tune `unreachableAfter` in either iOS scanner, keep this ratio in mind.

### Advertising ownership (don't add competing publishers)

The firmware's main loop/`mesh_task` owns state changes and advertising swaps. BLE callbacks only
stage requests. In ACTIVE, the airtime scheduler guarantees a fresh own life beacon once per second
while interleaving relay, BNDI, and BNDN trains; while a phone is connected it does not swap relay
payloads under the GATT session. In STANDBY the controller keeps the last payload advertising and
the CPU performs only the low-duty wake sniff. Do not introduce a second task that repeatedly
stops/restarts advertising: earlier controller races caused phantom unreachable bands.

### Power management (light sleep)

The ESP32 mesh release environment deliberately sets `BAND_LIGHT_SLEEP=0`. A `=1` build stopped
advertising after the USB serial port was closed during untethered radio verification on
2026-07-13, and ACTIVE's continuous relay scan leaves little idle time anyway. Reliability wins
until the failure is understood. `sdkconfig.defaults` still compiles PM, tickless-idle, and BLE
modem-sleep support so a controlled `BAND_LIGHT_SLEEP=1` A/B build remains possible without a full
configuration rewrite. Do not ship that experiment without verifying advertising, scanning, GATT,
and current draw while untethered.

Deep sleep is not compatible with the current BLE wake contract: it powers down the controller, so
neither a phone command nor a bracelet wake flood can reach the device. The nRF52 power work is
separate and remains measurement-driven; do not copy ESP current estimates into the product thesis
as measured nRF52 results.

### MAX30102 heart-rate sensor

Wired to the ESP32-C3 super mini:

| Sensor pin | ESP32-C3 | Notes |
|------------|----------|-------|
| SDA        | GPIO 4   | I²C @ 400 kHz |
| SCL        | GPIO 3   |              |
| VIN        | 3V3      |              |
| GND        | GND      |              |

The sensor only runs in ACTIVE. `hr_task` watches `band_state` and shuts the chip down on
STANDBY/INJECT. On ACTIVE entry it probes (PART_ID read), does a full register-level configure
(soft reset, FIFO config, SpO2 mode at 100 Hz / 18-bit, RED + IR LED current), then takes the chip
out of shutdown. This re-runs every time `hr_present` clears — **the sensor is hot-pluggable**:
unplug → silence → replug → readings resume within ~1 s, no user action needed.

If the sensor is missing or fails I/O, the BPM byte latches to `0xFF` (the malfunction sentinel)
until a real reading comes through. Reserved BPM byte values:
- `0x00` — waiting / no reading right now
- `0x01..0xFE` (1–254) — real reading
- `0xFF` — sensor malfunction (latched by firmware)

Pulse detection: EMA DC baseline (~640 ms time constant), peak detection in (sample − DC) with a
half-peak hysteresis on the way down, intervals filtered to 300–2000 ms (30–200 BPM), median of the
last 5 intervals drives BPM. Inter-beat intervals also let the firmware broadcast a "seconds since
last beat" byte that survives momentary finger-off events — the iOS-side timer keeps counting up
across glitches and only resets on `hr_wake()` / `hr_sleep()`.

### Common commands

Run all `pio` commands from `01_Band/`:

```bash
# Build
pio run -e band

# Flash + open serial monitor (115200, /dev/cu.usbmodem*)
pio run -e band -t upload
pio device monitor -e band        # or: pio run -e band -t monitor

# Clean
pio run -e band -t clean

# Open ESP-IDF menuconfig (writes back to sdkconfig.band)
pio run -e band -t menuconfig
```

`upload_port` and `monitor_port` glob `/dev/cu.usbmodem*`, which is ambiguous when two ESP32-C3
boards are plugged in at once. Plug them in one at a time, or override on the command line:

```bash
pio run -e band -t upload --upload-port /dev/cu.usbmodem<location_id>
```

The CLI for invoking PlatformIO is at `/Users/cherry/.platformio/penv/bin/pio` if `pio` isn't on
PATH.

### Tests

**There is no automated test suite anywhere in this project** — not for the firmware, not for
either iOS app. The `01_Band/test/`, `include/`, and `lib/` directories contain only PlatformIO's
default stub `README` files (no `test_*` sources), so `pio test` has nothing to run. The iOS apps
have no XCTest targets. Verification is done **on real hardware**: flash a board, drive it from the
serial monitor (nRF52 serial keys `w`/`s`/`b`/`i`/`o`/`?`) or from the phone, and watch the logs.
Don't go looking for a test command to gate a change — there isn't one. If you add firmware unit
tests later, they'd live under `01_Band/test/` and run with `pio test -e band`.

## nRF52840 firmware (`01_Band_nRF52/`) — PRIMARY; M5 POWER TUNING PENDING

The MCU move (ESP32-C3 → Nordic nRF52840, see the roadmap section) is functionally complete through
M7 in `01_Band_nRF52/`; measured low-power work remains. The ESP32 `01_Band/` is a feature-parity
test-fleet/A-B port, not the product direction. Both targets speak the identical BLE contract
(service UUIDs, 19-byte life packet with legacy fallback, CMD bytes, identity), so both iOS apps
interoperate with either board.

**Toolchain:** PlatformIO + **`framework = arduino`** (Adafruit nRF52 / **Bluefruit** BLE stack) —
NOT ESP-IDF/NimBLE. One env `[env:band_nrf52]`. Whole firmware is `src/main.cpp` (one file, like the
ESP32 build). Build/flash:

```bash
cd 01_Band_nRF52
~/.platformio/penv/bin/pio run -e band_nrf52              # build
~/.platformio/penv/bin/pio run -e band_nrf52 -t upload    # flash (serial DFU)
~/.platformio/penv/bin/pio device monitor -e band_nrf52   # serial @115200
```

**Dev board:** AYWHP "Pro Micro nRF52840" (a **nice!nano-class clone** with the Adafruit UF2
bootloader). PlatformIO has no nice!nano definition, so we build against the built-in
`board = adafruit_feather_nrf52840` (same BSP/bootloader/S140; only the pin map differs). Upload is
adafruit-nrfutil **serial DFU** over the CDC port — the 1200 bps touch-reset auto-enters the
bootloader; if it fails, double-tap RESET and retry. Enumerates as `/dev/cu.usbmodem*` (shows as
`nice!nano`, VID 239A).

**Board-specific gotchas (hard-won):**
- **Onboard blue LED = nRF P0.15 = Arduino pin 24** in the Feather map (Feather labels it "SPI
  MISO"). `LED_BUILTIN` (D3 = P1.15) has **no** LED on this board. The LED is **active-HIGH**
  (HIGH = on), opposite the nice!nano reference. The red LED is a hardware charge indicator, not GPIO.
- **I²C for the MAX30102 is pinned to SDA = P0.17 (pad "017"), SCL = P0.20 (pad "020")** via
  `-D HR_SDA_PIN=29 -D HR_SCL_PIN=28` in `platformio.ini`. The Feather variant's default I²C is
  SDA = P0.12 / SCL = P0.11, but the ProMicro/nice!nano-class header does **not** break out P0.12
  (which also has a documented pull-down/bootloader quirk on some clones). The flags take
  **Feather-map Arduino numbers, not P0.xx** — and only mapped pins are addressable: header pads
  P1.00/P1.04/P1.06/P1.11/P1.13 are absent from `g_ADigitalPinMap` and can never carry I²C.
  P0.17/P0.20/P0.22 (Arduino 29/28/30 — "QSPI" on a real Feather) are free GPIOs on this board;
  avoid P0.09/P0.10 (NFC-configured by default) and P0.24/P0.25 (UART).
- **Mac-freeze precaution:** every state now uses +8 dBm, but entering ACTIVE adds fast advertising,
  full-duty scanning, and the HR sensor; that load step can glitch a marginal bus-powered USB port
  and **freeze macOS**. **Power the board from a charger/battery (not the Mac) when exercising the
  modes; drive SOS/inject from the phone.** `TX_DBM_FAST` is a `#define` — drop it (e.g. to 0) if
  bench-testing on USB. Firmware logic itself cannot hang the host; the channel is USB
  power/enumeration.

**Milestone status:**
- **M1 done** — BLE beacon (name + 12-byte mfr payload + service UUID).
- **M2 done** — GATT service + 3 chars + `CMD_*` handling + STANDBY/ACTIVE/INJECT state machine +
  per-state adv interval/TX/LED + 5-min INJECT timeout.
- **M4 done** — identity persistence via **`InternalFS` (LittleFS)**, committed file `/identity`
  plus verified replacement `/identity.tmp`, with the full
  per-state gating: write refused in ACTIVE (real `WRITE_NOT_PERMITTED` via a write-authorize
  callback), read sealed outside ACTIVE, zero-length write clears, successful INJECT write drops to
  STANDBY, `mfr[11]` id-present mirrors storage. **The Soteria Inject fully works.** Authorize callbacks
  run with `useAdaCallback=false` (synchronous SD context) so they can reply immediately; flash
  writes are deferred into `loop()`. The loop verifies the temp file before rename; interrupted
  commits recover on boot, and a failed commit leaves INJECT visible for retry.
- **M6 v1 done (relay test)** — managed-flooding **mesh relay** between bands. See "Mesh relay
  (M6)" below. **This extended the mfr payload 12 → 19 bytes and changed Soteria** (it now keys
  bands by the originator id in the payload + shows a hop count). Soteria needed a reflash.
- **M3 done** — MAX30102 heart-rate sensor ported (Arduino `Wire`, driven from `loop()` with a
  ~50 Hz FIFO-drain gate — no task). Same contract as the ESP32 build (SpO2 100 Hz/18-bit,
  BPM 0/1–254/0xFF, hot-pluggable, ACTIVE-only). Beat detection uses the **SparkFun MAX3010x
  library's PBA algorithm** (`heartRate.h`, pulled via `lib_deps`; our register-level driver
  stays — the library's MAX30105 class is deliberately unused): adaptive DC estimator + 12-tap
  FIR low-pass + zero-crossing trigger + AC-amplitude artifact gate, with our 300–2000 ms
  interval window and median-of-5 smoothing on top. Samples are fed as `ir >> 2` — the PBA DC
  estimator computes `(x << 15)` in 32-bit and would overflow on raw 18-bit samples ≥ 2^16.
  Wiring on the ProMicro board: **SDA = P0.17 (pad "017"), SCL = P0.20 (pad "020")**, set via
  `-D HR_SDA_PIN=29 -D HR_SCL_PIN=28` in `platformio.ini` — the header doesn't expose the
  Feather-default SDA P0.12; see the board-gotchas bullet above for the pin-map rules.
- **M6b done — identity over the mesh.** In ACTIVE, a band with a stored identity ALSO broadcasts
  it as **"BNDI" fragment adverts** (own magic so every life-packet parser skips them):
  `[0..1]` 0xFFFF, `[2..5]` "BNDI", `[6..8]` originator id, `[9]` boot id, `[10]` identity version
  (bumped per identity write), `[11]` total<<4|index, `[12]` hops, `[13..]` ≤13-byte chunk of the
  pipe-delimited identity (96 B → ≤8 fragments). One fragment airs per ~1.2 s as a 250 ms train
  (lowest priority: relays and the own life beacon always win the slot). ACTIVE neighbours relay
  fragments exactly like life packets (same TTL/backoff; dedup key = 0xF000|ver<<4|idx folded into
  the seq field). Dedup entries now expire after **30 s**, which is what lets the (stable-keyed)
  fragments re-relay periodically so a phone arriving mid-rescue still gets them. **Soteria
  reassembles the fragments** and shows the wearer's identity even for relay-only bands — the GATT
  read stays authoritative when a direct connection exists. The Soteria Inject ignores "BNDI" packets
  by magic mismatch. **Privacy:** fragments broadcast only in SOS (same policy as the GATT read),
  but any BLE listener in range can read them while the SOS runs — an accepted rescue-over-privacy
  tradeoff; document it in the thesis.
- **M7 done — mesh neighbour reporting.** Every ACTIVE band tracks which bands it hears **directly** (hop-0 life
  packets only; 8-entry table, RSSI EMA α=1/4, 10 s staleness) and broadcasts the table as **"BNDN"
  adverts** every ~3 s: `[0..1]` 0xFFFF, `[2..5]` "BNDN", `[6..8]` reporter id, `[9]` boot id,
  `[10]` seq (bumps per emission → every report is dedup-fresh), `[11]` hops, `[12]` count (1–3),
  `[13..]` 4-byte entries (neighbour id + RSSI as −dBm). >3 fresh neighbours rotate round-robin
  across emissions. Relayed like everything else (dedup marker nibble 0xE, same TTL). Lowest
  airtime priority (relays > own beacon > identity frags > neighbour table). **Soteria** collects
  the reports plus its own direct receptions into a published `meshEdges` graph (rebuilt at 1 Hz,
  15 s edge staleness). **Historical UI note:** v2.5–v3.5 rendered this graph in `MeshMapView` and
  toggled it from the toolbar; v4.6 removed that file/UI entirely. The graph remains live because
  the people report and rough mesh-assisted survey placement still consume it. The retired map
  used the following behavior: it switched between the band list and map on the same screen.
  Canvas force-directed layout, phone pinned
  bottom-center, pinch-zoom (0.5–4×) + pan + double-tap reset; a **signal-distance radial
  constraint** (post-integration hard projection, v2.8 — replaced the old quantized hop-ring
  annuli, see "Signal-strength = distance" below) places every band at its accumulated path
  distance from the phone — a soft pull force was NOT enough (short strong desk-range springs
  overpowered it), so the constraint stays a hard projection; no `via N` text
  on map labels (hop count lives in the detail card); edges are deduped to undirected (strongest
  direction wins), colored by the shared `SignalScale` (same red/orange/green as the list's signal
  column); tapping a node floats the **same `BandRow` as
  the list** (signal column, badges, identity, find-me bell — BandRow is intentionally not
  `private`) as a bottom card; tapping empty space dismisses it. **Visual treatment = "Range
  Rings"** (design handoff option 1a, implemented v2.5; the handoff folder itself is no longer in
  the tree): all
  tokens in the private `MapStyle` enum — sonar rings around You (70 pt spacing, systemBlue @10 %),
  52 pt nodes with 3 pt white border + same-color glow (`person.fill` peers / `iphone` You), 13 pt
  semibold labels, 3.5 pt round-cap links, white capsule badges at link midpoints showing the bars
  number only (no "/10"). Deliberate deviation from the mock: node fill keeps state semantics
  (blue You / red SOS / gray standby+ghost — a *ghost* is a band known only from BNDN neighbour
  reports, never heard itself) instead of all-red peers. The layout model uses
  **d3-force/Grape-style alpha cooling**: forces scale by a temperature that decays per frame
  (~3–4 s), then the sim freezes dead still; it reheats (α=0.5) on node-set/edge-set/bars/canvas
  changes — raw RSSI jitter deliberately does NOT reheat (it kept the map hot forever). Grape
  (github.com/SwiftGraphs/Grape) is the SPM library equivalent if the hand-rolled sim ever
  outgrows itself. **Signal-strength = distance (v2.8, supersedes v2.7's annulus mechanics):** ONE
  distance model — `MeshLayoutModel.linkDistance(rssi:)`, a clamped 60–300 pt power curve
  (t^1.4 over −40…−95 dBm, a perceptual stand-in for log-distance path loss) over the
  EMA-smoothed link RSSI — drives everything: (1) each band's radial distance from the phone is
  its **accumulated path distance** (the view computes `radialTargets` via O(n²) Dijkstra over
  the undirected edge graph; hop-count fallback `(hops+1)·150 pt` for path-less nodes; the model
  projects each node onto its range arc ±18 pt with the same 35 %/frame proportional pull +
  radial-velocity kill), (2) spring rest lengths use the same `linkDistance` (stiffness still
  scales with bars, 0.006–0.022), (3) **cluster blobs — REMOVED in v2.9**: v2.7–2.8 drew one blurred
  indigo union-find region per strong-link group (≥ 7 bars, "likely physically together"); it
  read as an unintended purple shimmer behind connected nodes, so it was cut — the colored links
  alone carry the grouping now, and strong pairs already contract via the springs. Reheat hashes 12-pt-quantized link/target
  distances instead of bars (EMA + buckets keep raw RSSI jitter from reheating; bars saturate at
  −80 dBm — too coarse for distance). **The quantized hop rings are gone**, and with them the old
  "via N always farther than ANY direct band" guarantee — replaced by the **path-monotone**
  guarantee: a relayed band's target = its relay's target + a positive link distance, so it can
  never render closer than the relay it's heard through (a weak direct band CAN now sit farther
  out than a strong via-1 pair — the honest ordering); Dijkstra also restores the triangle
  inequality (an obstructed direct band whose neighbours hear it loudly is placed by the strong
  two-leg path, not its own weak direct link). **Two hard-won map gotchas:**
  (1) `MeshLayoutModel` must be held as `@State`, never a plain `let` — the view struct re-inits on
  every scanner publish (~5 Hz) and a `let` rebuilds the physics from scratch each time (nodes
  re-seed + re-converge = the map visibly "jumps" ~5×/s, magnified by zoom); (2) the Canvas closure
  must READ `timeline.date` (passed into `step(at:)`, which also debounces to one physics step per
  frame) — ignoring the TimelineView context lets SwiftUI skip re-renders, so the physics only
  advances when BLE data happens to publish. Pan/zoom gestures are INCREMENTAL (each event applies
  only the delta since the previous event straight into `zoom`/`pan`; no committed-vs-in-flight
  split, nothing resets at gesture boundaries → nothing can jump), and the radial constraint is a
  proportional pull (35 %/frame toward the range arc), not a hard snap — snapping against the link
  springs buzzed boundary nodes at frame rate. **The map is
  topological, NOT to scale** — RSSI is not a distance through rubble; it answers "who is clustered
  with whom / who is deep", not "where exactly". Future work (not built): stamping phone GPS per
  sample while the rescuer walks the perimeter would anchor/orient the relative layout in reality.
  Pre-M7 code snapshot: `Backups/20260710-PreMeshMap/`.
  **Map readability rules (Soteria v3.5, 2026-07-13):** (1) **Clumps** — a 10/10-bars link
  (≥ −80 dBm) means "lying right next to each other": `linkDistance` collapses to a fixed 44 pt
  clump distance with a stiff spring (0.3) + damped pair repulsion (×0.25), so those discs visibly
  touch; weaker links spread over a rescaled 90–300 pt curve (−80…−95 dBm) — the step between
  regimes is deliberate (clumped-vs-apart should read as a binary). (2) **One line per node** —
  only each node's strongest link is drawn (plus clump links; fresh beats stale, then RSSI); the
  full everyone-hears-everyone graph still drives the physics and Dijkstra, it's just not all
  painted. Clump links skip the midpoint badge (it would hide under the touching discs).
  (3) **Stale ≠ gone** — `MeshEdge` now carries `lastSeen` and `rebuildMeshEdges` NEVER drops
  edges (scanner's `neighborReports`/`phoneDirectRssi` are exempt from the long-gone prune;
  `refresh()` is the only reset). A link quiet ≥ 15 s (`meshEdgeStaleAfter`, now internal — the
  map reads the same constant) draws grey/dashed with no badge; a node with no fresh evidence
  (own life packets or any incident link) greys out and blinks "…" in its bubble (clock-driven,
  same 1.2 s cycle as the list's BlinkingDots). If it has a clump link to a still-fresh partner
  it STAYS glued in place (the "there were more people right here" cue); otherwise, after 15 MORE
  seconds (`parkAfterStale`), it parks in a "Connection lost" corner row at the top-left —
  parked nodes are pinned outside the physics (no forces in or out, links not drawn, excluded
  from Dijkstra), and unparking (fresh packet) reheats the sim and springs them back. Tapping any
  stale node shows a live "Last seen … ago" timer in the detail card (BandRow.formatDuration).
- **M5 pending** — power: light sleep, tiered SOS (beacon vs engaged), burst HR (the whole point of
  the chip move). M6 scans even in STANDBY (low-duty wake sniff, ~8%) and full-duty in ACTIVE; the
  real standby-µA win needs light sleep so the CPU sleeps between sniffs. (Note the Adafruit core's
  FreeRTOS tickless idle already gates the CPU during `delay()` via `sd_app_evt_wait()`; the
  remaining M5 work is duty tuning + measurement, not a new sleep mechanism.)

### Mesh: SOS wake-flood + vitals relay (M6/M7) — both firmware targets + Soteria

The bracelet-to-bracelet mesh that (a) spreads the SOS outward to wake the whole building and
(b) relays everyone's vitals back to the phone with a hop count. Both the nRF52 firmware and the
ESP32-C3 test-fleet port emit/relay the 19-byte life packet plus BNDI/BNDN auxiliary packets.
Soteria consumes the mesh. Soteria Inject parses the 19-byte life form but keys bands by
CBPeripheral, so it explicitly **ignores relayed foreign payloads** (mesh `hops > 0`): an ACTIVE
band re-advertises neighbours' payloads under its own address, and ingesting those would spoof its
state/id-present (flip its Open/Injected category, or reveal the inject form on an SOS-locked band).
It only categorizes a band from its own hop-0 adverts.

- **Packet — mfr payload extended 12 → 19 bytes.** Bytes 0–11 unchanged (vitals); appended mesh
  header: `[12..14]` originator id (3 B, == name suffix `AABBCC`), `[15]` boot id (random per
  power-cycle, survives seq resets), `[16..17]` sequence (uint16 LE, bumped per fresh life
  packet), `[18]` hops (0 = originator, +1 per relay). The 19-byte mfr rides the **primary**
  advert; the service UUID + name move to the **scan response** (the UUID is Soteria's scan
  filter, so it must stay there).
- **Wake flood (SOS spreads itself):** the wake travels via the **state byte**, not a separate
  packet. STANDBY bands run a low-duty **wake sniff** (scan interval 2 s / window 160 ms, ~8% —
  long enough to catch a continuous ACTIVE neighbour each sniff). When a STANDBY band hears any
  packet with `state==ACTIVE`, it promotes itself to ACTIVE; its own ACTIVE beacon then wakes
  *its* neighbours' sniffs → the SOS ripples outward hop by hop (~2 s/hop). A woken band stays
  woken, so the flood can't loop or storm — no wake packet or dedup needed. Pre-mesh 12-byte
  firmware still carries the state byte and can wake a current sniffer, but without the mesh header
  its vitals cannot be relayed. Trigger is the phone's
  SOS (CMD_WAKE over GATT to direct bands) or the serial `w`. There is no broadcast mesh stand-down;
  Soteria Inject resets bands individually with its confirmed `RST` (`CMD_STANDBY`). A reset band
  persists a wake-flood inhibit while ACTIVE neighbours are still audible, then clears that inhibit
  after one quiet minute so a future rescue can wake it through the mesh again. In STANDBY it only sniffs (never relays), so
  the phone sees STANDBY bands only directly.
- **Vitals relay (ACTIVE only):** an awake band scans full-duty (100/50 ms, passive, −95 dBm RSSI
  floor) and floods every other
  **ACTIVE** band's life packet onward — drops its own (loop prevention), drops non-ACTIVE
  (STANDBY/INJECT) packets (only SOS vitals need relaying; keeps foreign STANDBY payloads from
  spawning phantom relay-only rows or spoofing the Soteria Inject), drops already-seen `(orig,boot,seq)`
  via a 32-entry dedup cache with 30 s entry expiry (dedup + loop prevention; the expiry is what
  lets stable-keyed identity fragments re-relay), drops at TTL (**8 hops** — the wake flood itself
  is unlimited since it travels via the state byte; 8 keeps the data return path from being the
  bottleneck), else re-advertises with `hops+1` after a 20–120 ms random backoff. Relays flow through an 8-entry
  queue with a 2 s staleness drop (a relay that can't get airtime within 2 s is superseded) and air
  as ~400 ms adv trains — own BNDI/BNDN emissions use shorter 250 ms trains. The victim's own seq bumps every 1 s, which sets
  the relayed-update rate. **Own-beacon fairness:** the band's own hop-0 life packet takes priority
  once per second over relays (backed by a 250 ms `OWN_HOLD_MS` airtime hold), so a band surrounded by several ACTIVE neighbours can't spend 100% of
  airtime relaying and starve its own advert (which is how the phone and neighbours see *it*).
  Per-received-packet serial logging is gated behind the `MESH_LOG` compile flag (default **off** —
  those blocking USB-CDC writes in the BLE task stall relaying in a dense fleet); build with
  `-D MESH_LOG=1` for per-RX logs. Low-rate TX/wake/state logs stay on.
- **TX power / range:** all states transmit at **+8 dBm** (the nRF52840 hardware max). STANDBY was
  raised from −12 → +8 dBm (`TX_DBM_STANDBY`) so bands stay discoverable through obstructions — a
  plain glass door killed the −12 dBm beacon (coated/Low-E glass attenuates 20–40 dB). Bonus: equal
  STANDBY/ACTIVE TX removes the −12→+8 wake-time current spike. Costs a few µA of standby radio
  energy (negligible until M5 light-sleep; dial back to 0 dBm to reclaim it). +8 dBm is the ceiling
  — for more range the levers are Coded PHY (LE Long Range) + more hops, not more dBm. Side effect:
  at +8 dBm the phone hears a victim directly over a large area, so the hop-count demo needs the
  `o` hidden-originator mode (or real distance/obstruction) to make a band appear *only* via relay.
- **Serial keys** (type into `pio device monitor`): `w` = wake into SOS/ACTIVE (same as the phone's
  SOS; the band then wake-floods its neighbours), `s` = standby, `b` = blink, `i` = inject, `?` =
  status, `o` = **hidden originator** test mode (emits only, **omits the service UUID** + no
  scan/relay, so Soteria can't see it directly — forces a clean multi-hop topology for the hop
  demo without relying on RF distance).
- **Soteria changes** (`BLEScanner.swift`, `ContentView.swift`): bands are now keyed by the
  **mesh originator id from the payload**, not the CBPeripheral — so a band reached only through a
  relay appears as its own row. A direct CBPeripheral is recorded **only** for hop-0 packets, so
  GATT ops (SOS/ping/identity) are available for directly-heard bands and hidden for relay-only
  ones. RSSI/hops use a best-path window (lowest hops in the last 5 s, mean RSSI on that route).
  Row shows a `via N` badge; relay-only emergency rows show "reached via N relay(s)" instead of an
  identity read. Legacy (<19 B) packets fall back to name-derived id + hop 0. A stored direct
  peripheral is **dropped after ~10 s without a hop-0 packet** (so `canConnect`, and thus the ping
  button + identity read, follow the *direct* link rather than staying stuck true once a band goes
  relay-only). The serial GATT queue has a **6 s per-op timeout** (iOS never times out a pending
  connect on its own, so without it a connect to a band that slipped out of range would wedge the
  queue and the SOS button). SOS "busy" counts only pending `CMD_WAKE` ops, so a find-me **ping no
  longer disables the SOS button**. Identity is **re-fetched on a 5 s throttle** while a band is in
  SOS with identity stored but unread (covers a band first seen via relay, and a read that failed —
  no more permanent "Loading…" spinner). INJECT uses the **fast-adv 5 s "lost" threshold** (not
  15 s). Per-advert publishes are **coalesced to ~5 fps** so the allow-duplicates packet rate can't
  freeze the UI.
- **Caveats:** relayed RSSI is distance to the nearest relay, not the victim. **Per-band commands**
  (ping; and the *initial* SOS) are still single-hop GATT — only the SOS *state* floods, not
  arbitrary commands; you can't ping a band you can't reach directly (identity DOES arrive over the
  mesh now via the M6b "BNDI" fragments; the GATT read remains the authoritative path when a direct
  connection exists). There is no one-shot "reset the whole mesh" command; use the Injector's
  confirmed per-band `RST`. Hop-count display still needs the victim to be
  out of the phone's *direct* range (hard at +8 dBm) — use the `o` hidden-originator mode or
  distance/obstruction to demo it. The STANDBY wake-sniff costs power (real low-power needs M5).

Bluefruit notes: short writes (≤MTU) hit the write-**authorize** callback (we send the reply); long
writes (>MTU) are buffered by Bluefruit and delivered to the regular write callback. We don't
republish the advert every tick (only on state/id-present change) — the SoftDevice keeps advertising
the last payload, so reachability is fine and liveness flows via the GATT counter notify.

## iOS apps

> **Reporting convention (user preference):** at the **end of every response**, state in **bold**
> whether the iOS app(s) need to be rebuilt/flashed to the phone. Firmware-only changes (e.g. the
> nRF52 port milestones) do **not** need an app reflash because the BLE contract is unchanged; only
> changes to a `.swift` file or the contract itself do. Always say so explicitly.

Both apps:

- Are SwiftUI, single-window, `@main` in `*App.swift`, UI in `ContentView.swift`, BLE wiring in
  `BLEScanner.swift`.
- Build/run from Xcode (⌘B / ⌘R). There is no command-line build *script*, but a CLI
  verification build works and needs no signing:
  `xcodebuild build -scheme <Soteria|Soteria Inject> -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO`
  (run from the folder containing the `.xcodeproj`; a lone `appintentsmetadataprocessor`
  "Metadata extraction skipped" warning is normal toolchain noise, not a problem).
- Need a **physical iPhone** to test — the simulator doesn't provide CoreBluetooth.
- Carry a `BuildInfo` enum at the top of `ContentView.swift` (`stage`, `version`, `date`). The main
  screen renders these in a footer bar so the running build is always self-identifying — `version`
  shows as `v1.0`, and `date` is the date+time stamp in the **bottom-right corner**
  (format `YYYY-MM-DD HH:MM`).
- **MANDATORY on every change to an app (any `.swift` edit in Soteria or Soteria Inject):** bump
  `BuildInfo.version`, AND refresh `BuildInfo.date` to the **actual current date+time fetched with
  the `date` command** — never a guess, never hand-typed. Do this in the same edit as the code
  change. (Concretely: run `date "+%Y-%m-%d %H:%M"` and paste the result into `BuildInfo.date`.)
  This applies per-app — only bump the app you actually changed.
- Use file-system-synchronized Xcode groups: add a `.swift` file, it's discovered automatically.
- Have their own git repo at the `Soteria/` or `SoteriaInject/SoteriaInject/` level (separate from the
  top-level project, which has no VCS).
- **App identities (post-Soteria rename):** the rescuer app is target/scheme **`Soteria`**, bundle id
  **`TP.Soteria`**, home-screen name **"Soteria"**; its widget extension is **`SoteriaWidgetsExtension`**,
  bundle id **`TP.Soteria.SoteriaWidgets`**. The setup app is target/scheme **`SoteriaInject`**, bundle id
  **`TP.Soteria.Inject`**, home-screen display name **"Soteria Inject"** (the target name has no space;
  the space lives only in `INFOPLIST_KEY_CFBundleDisplayName`). These are **new** bundle ids (was
  `TP.FindBand*` / `TP.InjectorApp`), so iOS installs them as fresh apps — re-grant Bluetooth /
  notifications and re-enable the Live Activity on first launch.

### Shared scanner model

The two scanners are deliberately near-identical so behaviour and tuning stay in sync:

- Same service UUID, same characteristics, same manufacturer-data parser (12-byte layout above).
- Same reachability thresholds: 30 s unreachable, 5 s "lost" for fast-adv states (ACTIVE/INJECT),
  15 s for STANDBY. "Lost" greys the row and animates "..." but keeps it visible.
- Same RSSI smoothing (5 s sliding-window mean) — raw RSSI is too jittery to drive sort order.
- Same serial-op queue: one BLE operation in flight at a time (connect → discover → op → disconnect
  → next). Plenty for the prototype's small fleet, keeps the state machine simple.
- Both pass `CBCentralManagerScanOptionAllowDuplicatesKey: true` so the manufacturer-data byte
  changes (state, BPM, etc.) keep arriving — without that, iOS only delivers one packet per
  peripheral.

### Soteria-specific (`03_iOSApp/Soteria/`)

- **Background scanning + lock-screen Live Activity (v3.0–v3.1).** The app keeps scanning while
  backgrounded/locked: `UIBackgroundModes = bluetooth-central` lives in a real
  `Soteria/Info.plist` — there is **no** `INFOPLIST_KEY_UIBackgroundModes` build setting (tried;
  silently dropped), so the file is merged into the generated plist via `INFOPLIST_FILE`, with a
  folder-sync membership exception so it isn't also copied as a bundle resource. The central is
  created with restore identifier `"SoteriaCentral"` + a (deliberately empty) `willRestoreState`
  so iOS can relaunch the app after a background termination and hand the scan back. iOS ignores
  allow-duplicates and coalesces advert delivery in the background, so `recomputeReachability`
  switches to `unreachableAfterBackground` (180 s) between didEnterBackground/willEnterForeground —
  without that every band flaps unreachable between background wakeups. While scanning, a **Live
  Activity** (lock-screen banner + Dynamic Island) shows the reachable-band count, SOS count, and
  the closest **directly-heard** band (first name or serial + `N/10` in SignalScale colors;
  relay-only bands never qualify as "closest" — their RSSI is to the nearest relay).
  Architecture: `BandLiveActivityController` (app target) is fed from the 1 Hz reachability loop —
  in the background that loop only runs when a BLE event wakes the app, which is exactly when
  there's news; updates are throttled (structural changes immediate, bars-only changes ≥10 s
  apart) to respect the ActivityKit update budget. **One-live-banner enforcement (v3.1 — the fix
  for the "widget stuck at 0 bands" symptom):** an Xcode ⌘R / crash / background relaunch kills
  the process but does **not** end its Live Activity — the old banner stays on the lock screen
  frozen at its last numbers while the new process updates (or fails to request) a different
  instance; worse, `Activity.activities` repopulates **asynchronously** after launch, so a
  launch-time-only adoption check runs too early, sees an empty list, and stacks a new activity.
  The controller therefore does housekeeping on EVERY tick: drop the held activity if it's no
  longer `.active` (OS-ended or user-swiped → a fresh one is requested on the next foreground
  tick, i.e. the banner deliberately comes back), adopt a still-`.active` orphan when holding
  none (with a forced content push), and END every other instance of the type — stacked strays
  otherwise sit frozen above the live banner and can exhaust the system's activity slots, making
  new requests fail silently. `stop()` (refresh / BT off) sweeps ALL instances, not just the held
  one. Requests are forbidden while backgrounded (`try?` fails silently; the next foreground tick
  retries). If no banner ever appears: Settings → Soteria → Live Activities. The UI lives in the
  **`SoteriaWidgetsExtension`** widget target (same `.xcodeproj`; hand-authored in
  `project.pbxproj` — product type `com.apple.product-type.app-extension`, bundle id
  `TP.Soteria.SoteriaWidgets`, embedded via an "Embed Foundation Extensions" copy phase, IDs
  prefixed `7A11AC`); `BandActivityAttributes.swift` compiles into BOTH
  targets via a `PBXFileSystemSynchronizedBuildFileExceptionSet` membership exception (ActivityKit
  matches app ↔ widget through that type, so its shape must stay identical) and
  duplicates the SignalScale color thresholds (the widget can't see ContentView.swift) — **keep
  the two in sync**. Both targets' Info.plists are excluded from folder-sync resources the same
  way — a synced folder otherwise "Multiple commands produce Info.plist"-fails the build.
- Single global SOS button (top-trailing toolbar): writes `CMD_WAKE` to every reachable band.
- Per-band: `bell.fill` button writes `CMD_BLINK` (find-me LED pulse). Visible only when the band
  is in SOS + reachable.
- Per-band expandable row: shows identity (name + birthday + age + gender) when the band is in
  ACTIVE and has identity stored. STANDBY rows show a "personal data locked" message; ACTIVE
  rows with no NVS identity show "no data injected — use the Soteria Inject". Collapsed SOS rows
  show the compact identity `A. Reich`; expanding shows the full name and band ID. Non-SOS rows
  never expose a name and show only the ID.
- Identity is fetched once per SOS session (on the false→true ACTIVE transition), then cached;
  goes back to nil when the band drops out of ACTIVE.
- Unreachable bands stay visible in a collapsed "Unreachable" section; their last-broadcast BPM
  is frozen in place (no live decay, no timer) so the operator can still see the last vital sign
  the band actually sent.
- Sort modes: ID, Signal, Pulse (current-pulse bands first, then by recency of last beat).
  Default is Pulse.
- **Row left column:** signal icon + `N/10` for a directly-heard band; for a relayed band it shows
  the mesh icon + `via N` instead (its RSSI is only the strength to the nearest relay, so depth is
  the more honest headline). The RSSI→`N/10`→color mapping lives in the shared `SignalScale` enum
  (ContentView.swift) — the list column and export report both read
  from it; change the scale there only.
- **Session export** (`SessionReport.swift`): the top-leading share button first asks for either
  **People report** or **Collected map data**. People report renders
  everything learned this session — priority-sorted summary table, per-band detail
  (identity/vitals/connection/first+last contact), deduped mesh topology, and a "how to read this"
  legend (RSSI≠distance, "no reading"≠"no pulse") — into a Markdown file
  (`Soteria-Report_<stamp>.md`). **NOT a `ShareLink`** (it was, until v2.4): ShareLink+Transferable
  gave zero feedback while iOS built the share sheet (extension enumeration, suggestion ranking —
  10-15 s frozen on first use per launch). Now the button writes the file immediately
  (`SessionReport.writeReportFile`, milliseconds) and presents a wrapped `UIActivityViewController`
  (`ActivityShareSheet`) via `.sheet(item:)` — the SwiftUI sheet slides up at once and the system
  share UI loads inside it; an `isExporting` toolbar spinner + a status bar above the build footer
  cover the pre-sheet gap. Collected map data writes the active survey's raw JSONL via
  `SurveyLog.writeFile()`; the old separate ladybug export button is gone. Supporting model bits:
  `DiscoveredBand.firstSeen` and `BLEScanner.sessionStart` (reset by `refresh()`).

### Sole map UI (Soteria v4.7, 2026-07-13)

- The map is unavailable until at least one discovered band reports ACTIVE/SOS. Before that the
  user remains in the list. The map/list switch is a floating 50 pt button at the bottom-right;
  map mode replaces its icon with the list destination in the exact same position.
- `MeshMapView.swift` and the old force-directed topology screen were removed. `SurveyMapView` is
  the only map and `SurveyEngine.start(scanner:)` runs automatically on first entry. Switching back
  to the list preserves the running evidence. Refresh clears it; loss/reset of the final SOS band
  returns to the list and freezes the survey so its report/data remain exportable.
- The visual language is inherited from the retired map: grouped background, blue sonar rings,
  glowing red person bubbles, and a blue `iphone` bubble for the rescuer. Person nodes use an
  18 pt base radius (smaller than the old 26 pt topology nodes). Bubble/icon/label/border sizes use
  a clamped `sqrt(zoom)` scale, so zooming out actually declutters instead of leaving fixed-size
  bubbles piled on top of each other. The walked path and loudest-point diamonds are not drawn.
- Localization is deliberately gated above the solver's minimum: a direct estimate needs at least
  12 spatial samples, no unresolved mirror ambiguity, and a 95% confidence radius ≤20 m. Passing
  this gate latches the band into `SurveyEngine.localizedIDs`; rough mesh trilateration, ambiguous
  fits, low-confidence fits, and insufficient samples stay off-map in the bottom **Not Localized**
  disclosure with a reason (`Mesh only`, point count, another angle, or low confidence).
- A localized person is never removed merely because its radio dies. The last position remains,
  its bubble turns grey, and a live compact last-seen timer (`s`/`m`/`h`/`d`) replaces the person
  icon inside the bubble. A confirmed movement first revokes the previous confidence latch, then
  re-promotes only if the recent-only estimate independently passes the localization gate; an AR
  frame break may also revoke coordinates.
- SOS map/list labels use the compact name (`Arthur Reich` → `A. Reich`). Tapping a map person or
  expanding a list row shows the shared `BandRow`, including full name and ID. Non-SOS is ID-only.
- v4.7 integrity fixes: restored/already-running CoreBluetooth scans now reconcile the published
  `isScanning` flag; backgrounding freezes survey sensors/results before AR can resume in a new
  coordinate frame; and a confirmed move revokes the old localization latch until its recent-only
  fix independently passes the confidence gate.

### Survey mode (Soteria v4.0, 2026-07-13) — sensor-fusion victim localization

The metric answer to "RSSI fluctuates too much": the rescuer's own MOVEMENT becomes the measuring
instrument. Pre-implementation snapshot: `Backups/20260713-PreSurveyMap/` (see its
`BACKUP-README.md` for what's authoritative vs. Proton-blocked). Firmware + BLE contract
untouched — survey listens to the same adverts.

- **Entry/exit (superseded by v4.6):** map entry auto-starts `SurveyEngine`; there is no manual
  Survey/End/Close control and no topology-map intermediary. The engine is owned by ContentView so
  list↔map toggles do not kill a running survey.
- **Pose sources (`SurveyEngine`):** ARKit world tracking (headless `ARSession`, no AR view,
  `worldAlignment = .gravity`, pose POLLED at 10 Hz off `currentFrame` — no frame-delegate
  gymnastics) is the primary; raw-accelerometer dead reckoning was rejected (double-integration
  drifts meters in seconds). Fallback on AR failure/camera denial: `CMPedometer` distance +
  fused compass heading (~1–2 % drift). CoreLocation is display/report-only: north arrow +
  GPS stamp of the survey origin — NEVER victim geometry. Foreground-only by design: ContentView
  ends/freezes a running survey when the scene enters `.background`, because a resumed ARSession
  can get a new arbitrary origin that would silently misalign recorded samples. `.inactive` is
  deliberately allowed for permission/system overlays. Frozen results and the raw log remain
  exportable; re-entering the map from the list starts a clean survey.
- **Sampling (v4.1 semantics):** `BLEScanner.directSampleHandler` taps RAW hop-0 RSSI per advert
  (relayed packets deliberately excluded — their RSSI measures the nearest relay). A sample is
  APPENDED only when the phone has moved ≥0.3 m; while stationary, readings are MERGED into the
  newest sample every 2 s as a capped running mean (cap 8) — one vantage = one sample's worth of
  evidence, however long the phone camps there. (v4.0 appended on a 2 s timer too; a phone lying
  in the next room piled up correlated through-wall samples that outvoted the walked geometry and
  made ellipses slowly inflate/drift. Fixed 2026-07-13.) Per-band buffers cap at 1200 with
  oldest-half decimation.
- **Solver (`BandLocator`, pure math, no UI/BLE imports):** per-band GRID POSTERIOR over (x, y) —
  for each cell the best-fit log-distance model `rssi = P0 − 10·n·log10(d)` has a CLOSED-FORM
  (P0, n) via ordinary regression, n clamped [1.5, 5] with a weak prior at 2.7. The key trick:
  P0 and n are per-band unknowns, so constant rubble attenuation lands in P0 and cancels —
  the band is localized by how RSSI *changes* along the walk, not by absolute level. Posterior
  mean = estimate; covariance = honest 1-σ uncertainty ellipse; a second mode ≥6 m away within
  likelihood ratio e^−1.2 flags the straight-trail MIRROR AMBIGUITY (UI says "walk an L").
  σ=6 dB with an effective-N cap of 30 (RSSI autocorrelation) keeps ellipses honest. Gates:
  ≥8 samples and ≥3 m trail diagonal. Solves run every 1.5 s on a detached utility task.
  Bands without a direct fix but with BNDN links to ≥2 confidently-located bands (σ<8 m) get a
  rough trilaterated position via a FIXED band-band curve (P0=−55, n=3) — drawn dashed, big σ.
- **Movement handling (v4.2, 2026-07-13 — v4.1's flag-and-drop CAUSED an accuracy regression,
  don't reintroduce it):** the solver assumes a STATIC band, so a victim who moves after a long
  history would drag the fit into a wrong old/new compromise. `solve()` fits the winning cell's
  actual (P0, n) (report fields reuse it) and flags `recentMismatch` when the newest ≤12 raw
  samples' mean residual vs the whole-history fit exceeds 7 dB (needs ≥18 samples total). The
  flag is only a SCREEN — the operator's body shadows the link 10–20 dB, so it fires on ordinary
  walks; v4.1 dropped history straight off 2 flags and field-tested WORSE than v4.0. v4.2
  CONFIRMS in position space before touching anything: on a 2-flag streak the engine solves the
  newest 30 samples (`confirmWindow`) alone; only if that recent-only fix lands
  > max(3 m, 1.5·(σ_full+σ_recent)) away is the move real — then the recent fix is ADOPTED
  directly (no ellipse gap) and history trimmed to the window. If the recent fix agrees, nothing
  changes (streak decays to 1). Only at streak ≥5 with NO recent-only fix possible does it fall
  back to drop-and-`relocating` (statusHint: "may have moved — walk its area"). Stationary phone
  can't trigger any of this (merged samples keep the window walk-dominated).
- **Field-log tuning (v4.3, 2026-07-13):** replaying the first real survey log
  (`Soteria-SurveyLog_2026-07-13_1325.jsonl`, 162 s / 63 m walk / 4 bands; offline Python replay
  reproduced the app's solves exactly) exposed an identifiability RIDGE: a steep-n/near fit and a
  flat-n/far fit explain the same walk almost equally well (for one band: n=4.7/P0=−60 → σ 0.9 m
  vs n=2.3/P0=−80 → σ 7 m, same residual sd 4.7 dB), and the solver sliding along it made
  ellipses balloon mid-survey while the POSITION stayed put (≤1.4 m drift). Fixes: (1)
  `nPriorWeight` 8 → 24 (collapses the ridge; on the log: converged position error −20 %, final
  σ −15 %, nothing worse — tested 8/16/24/40 + σ_rssi/Huber/effN variants, all others degraded
  σ or jitter); (2) engine-side DISPLAY smoothing of solver output (`smoothed(from:to:)`,
  α=0.35/solve ≈ 5 s time constant, π-periodic orientation blend; snaps ≥3 m jumps and
  mesh→direct transitions; raw solves still hit the debug log). Also confirmed by the log:
  0 false movement flags in 231 solves, stationary merging works, AR pose held 97 %.
  memory: `meta` (version/mode/ISO start), 10 Hz `pose` rows, EVERY hop-0 packet as `rssi` rows
  (band, dBm, phone x/y + sampler action append/merge/hold/no-pose), every solver verdict as
  `solve` rows (incl. viaMesh + recentMismatch), and `event` rows (moved-confirmed /
  mismatch-static / relocate / survey-end). The main share button's **Collected map data** choice
  writes `Soteria-SurveyLog_<stamp>.jsonl` and opens the share sheet; the status bar shows an
  elapsed-time capsule that equals the log's `t` column — film the screen and the video aligns
  with the log by that clock. Purpose: replay real walks against the solver offline and tune
  thresholds from evidence.
- **v4.4 (2026-07-13) — external-review synthesis, every change replay-validated on both field
  logs before shipping.** Three LLM code reviews were triaged; confirmed items fixed, plausible
  ones tested, several REJECTED with evidence (record: don't reintroduce):
  - *Fixed bugs:* (1) survey trilateration consumed NEVER-DELETED stale mesh edges — now filters
    `edge.lastSeen` ≤ 2× `meshEdgeStaleAfter`; (2) mid-survey AR→pedometer fallback applied
    compass-frame steps to the AR-frame trail (arbitrary rotation) — steps now rotate through the
    AR-era `northAngle` (kept, not reset, on fallback); (3) RSSI samples were paired with the
    freshest 10 Hz pose poll (~0.15 m error at walk speed) — now a fresh AR poll per packet + a
    64-entry timestamped pose ring interpolated at the packet stamp (per-packet `lat` ms logged).
  - *AR robustness:* sample intake pauses while ARKit reports `.limited(.relocalizing)`; a pose
    jump > 2 m at > 8 m/s = frame break → survey geometry (samples/estimates/trail/peaks) resets
    with an operator hint. Log rows gained `z` + `pitch` (pose) and `z` + `lat` (rssi) —
    RECORD-ONLY, for offline depth/body-shadow analysis; the solver stays 2-D.
  - *Solver honesty:* mirror-twin handling — when the posterior is GENUINELY bimodal (saddle
    test: midpoint ≥ 4 nats worse than both modes; a weak band's broad blob never qualifies,
    splitting one teleported estimates on replay), stats come from the DOMINANT lobe (by mass,
    not argmin — argmin flips) and the twin's center ships as `secondaryPosition` (faint dashed
    circle + "or here?" on the map); the engine adds lobe-continuity hysteresis in
    `smoothed(from:to:)` (stick with the displayed lobe). Coarse-to-fine refine pass (0.25 m
    cells ±4 m around a compact unimodal mode; coarse floor is 1 m cells): on the logs 759F06
    improved σ 1.06 → 0.80 m, convergence 0.65 → 0.46 m, jitter halved; nothing regressed.
    Proactive straight-trail hint (trail covariance eigen-ratio < 0.02 → "add a perpendicular
    leg") before ambiguity develops. `BandLocator` file is `nonisolated` (pure math off the
    main actor; kills the detached-task isolation warnings).
  - *95 % display:* ellipses + ±labels + report now show the 95 % region (2.448 σ,
    `BandLocationEstimate.k95`); a 1-σ ellipse covers only ~39 % of a 2-D Gaussian and was
    quietly optimistic.
  - *Tested and REJECTED on replay evidence* (both logs, self-consistency metrics): the
    "mathematically consistent" MAP n-prior (regularize n before scoring — re-admits the ridge
    cells, B88E6A convergence 1.6 → 2.4 m, jitter +17 %; the prior-at-OLS scoring is a deliberate
    harsher regularizer, see comment in `penaltySurface`); grid boundary-expansion (margin
    flip-flop breathed σ 2 ↔ 8 m, or chased flat-n tails to σ 16 m — the fixed 25 m margin
    doubles as an honest hearability prior); raised nMax 8–10, TX-power AD parsing (band doesn't
    advertise it; P0 fitting is the design), particle filter, per-channel RSSI (iOS doesn't
    expose the adv channel), percentile-RSSI filters, Huber/RANSAC (degraded in the v4.3 sweep).
  - *Replay harness preserved:* the numpy replay scripts + durable copies of all field logs
    live in `03_iOSApp/Soteria/AnalysisTools/` (README inside covers the log schema, the
    buffer-reconstruction rules, and how to run). **Standing rule: no `BandLocator` change
    ships without replay-validating it on ALL field logs first (four as of v4.5)** —
    paper-correct ideas regressed there twice, and the harness caught a lobe-teleport bug
    code review missed.
- **v4.5 (2026-07-13) — two free-field GROUND-TRUTH tests, analyzed on Windows, every change
  replay-validated on all four logs (`AnalysisTools/v45_validate.py` = new regression
  baseline).** The tests: log **1536** (345 s / 256 m, 4 bands, open field; band B88E6A
  physically carried ~16 m at t≈210 s and set down ~1.5 m from 444D7A) and log **1544**
  (239 s / 220 m, 4 bands laid in a straight line ~10–23 m apart, walked along the line).
  Ground-truth method: the **peak vantage** — the trail point where a band's 5 s-smoothed
  RSSI peaks ≈ closest approach; in 1544 the four peak vantages are collinear to 0.0–0.4 m,
  validating the method. Loud bands localize superbly (0.5–2.4 m error); the failures were:
  - *Diagnosed:* (1) 1544/759F06 landed **22.1 m off** (perpendicular to the band line)
    riding the (P0, n) ridge — fits reached the physically impossible P0 −21…−38 dBm zone
    (louder than free space at 1 m) which the n-prior alone can't forbid; flagged ambiguous
    in 83/89 solves but that never reached the operator. (2) The 1536 move was **never
    detected**: the signed-mean detector statistic cancels for LATERAL moves (residuals flip
    sign with phone position — mean-|resid| ran 9–17 dB for 100 s while the signed mean
    stayed under 7), and the unbounded fit ridge-absorbed the move between checks; the
    confirm gate `1.5·(σ_full+σ_recent)` was unreachable for the quiet band (σ_recent ≈ 15 m
    → 37 m jump required). Result: a confident-looking 13.7 m-wrong marker and silence.
  - *Shipped fixes:* (1) **P0 physical cap** — one-sided soft penalty `24·max(0, P0+45)²` in
    `penaltySurface` (healthy fits never exceed −51 dBm on any log; rubble only lowers P0, so
    the bound is safe). Replay: 1544/759F06 22.1 → 9.9 m, 1536 moved band 13.7 → 8.3 m,
    jitter roughly halved on bad cases, zero regressions across all 16 band-log cases.
    (2) **Detector redesign** — statistic switched to mean-|resid| (≥30 raw samples, still
    7 dB, `BandLocator.recentMinSamples`); engine-side **evidence-age gate 120 s**
    (`moveDetectMinAge` — young fits legitimately churn, replay showed hint floods without
    it); adopt gate now `max(3, 1.5·σ_full + 3)` (σ_recent dropped); NEW third outcome: a
    sustained agreeing streak (≥3, `signalShiftHintStreak`) raises a **"re-walk to verify"
    hint** (`signalShifted`, 30 s TTL, statusHint branch) instead of silence — after
    absorption, position-space cannot distinguish "moved" from "shadowed", so nothing
    auto-relocates on that path. Replay at real solve cadence: moved band hints at t=220 and
    t=233 (10–23 s after the move); false events across the 15 static band-cases: 4 isolated
    hints + one ADOPT (1536/759F06) whose trim actually *improved* its final error 2.4→1.5 m.
  - *Honesty note (thesis):* even perfect detection can't precisely relocate a quiet band —
    B88E6A's 21 post-move vantages at 20 dB below the nRF bands give σ≈15 m regardless.
    Detection buys honest uncertainty + an operator hint, not precision; quiet-band precision
    is a hardware problem. (B88E6A + 444D7A are the quiet pair, fitted P0 ≈ −70…−80 dBm,
    consistent with the 1347 ESP32-vs-nRF finding.)
  - *Tested and REJECTED, don't reintroduce without new evidence* (details + numbers in the
    `v45_validate.py` docstring): **always-on peak-anchor term** (spectacular end-of-log,
    disastrous causally — the mid-run "peak so far" is often not the true closest approach;
    1544/759F06 9.9→24.9 m); **peak-consistency lobe selection** (the failures are broad
    single lobes — saddle-test bimodal count ≈ 0 — nothing to select); **frozen 30–60 s
    detector reference** (floods hints during legitimate early convergence, false ADOPTs).
  - *Still-open ideas from the field data (UI-only, not yet built):* per-band
    persistent-ambiguity hint (759F06's 93 % ambiguous solves never became guidance — the
    global straight-trail eigen-ratio 0.062 never crossed the 0.02 hint threshold even though
    the walk was functionally 1-D relative to the band offsets); per-band evidence meter
    (1544/B88E6A: 208 packets → only 18 appended vantages, invisible to the operator; peak
    dBm would also cue "quiet band — get closer").
- **`SurveyMapView` (v4.7 current):** real meters, metric grid + scale bar + optional north arrow,
  sonar rings, `iphone` rescuer bubble, and confidence-gated person ellipses/bubbles. The survey
  trail, peak diamonds, mesh-only/ambiguous markers, and mirror twins are not painted; unresolved
  bands live in **Not Localized**. Tap → shared expanded BandRow + survey stats/warmer-colder.
  Auto-fit ignores the hidden trail and frames only the phone plus localized confidence regions
  until the user pans/zooms; viewfinder/double-tap resets. Uses incremental gestures and the
  non-observable `SurveyViewport` state holder.
- **Export:** `SessionReport`'s `SurveyReportData` includes only confidence-gated localized
  estimates in the people report: per-band x/y meters from survey origin, ±radius, method, and GPS
  origin when known. Raw evidence is the separate **Collected map data** share choice.
- **Info.plist** gained `NSCameraUsageDescription`, `NSMotionUsageDescription`,
  `NSLocationWhenInUseUsageDescription` (survey prompts on first use). `import Combine` is
  required explicitly in SurveyEngine — this SDK doesn't get `@Published` through SwiftUI alone.
- **Physics floor (be honest in the thesis):** RSSI through rebar/concrete caps this at a
  few-meter blob; iOS exposes no BLE phase/AoA, and the band has no UWB. The pipeline is
  coarse (mesh map) → fine (survey ellipse + warmer/colder) → pinpoint (find-me blink/buzzer).

### Soteria Inject-specific (`04_SoteriaInject/SoteriaInject/`, v1.8)

- No SOS button — the Soteria Inject is a setup tool, not a rescue tool.
- Per-band expandable row: form with First Name / Last Name / Birthday / Gender.
- Form **stays hidden until the band confirms INJECT state**; ACTIVE keeps it locked — only the
  "Start Injection" CTA shows beforehand. Avoids typing into fields attached to a device the app
  can't yet write to fast.
- Action buttons depend on state:
  - **STANDBY** → "Start Injection" only (writes `CMD_INJECT`, waits for adv state to flip).
  - **INJECT**  → "Cancel" (writes `CMD_STANDBY`) + "Inject" (writes identity). If `hasIdentity`,
    also a destructive "Clear injected data" row that writes an empty identity.
  - **ACTIVE**  → no identity form; locked label plus destructive **RST**. Tapping RST opens a
    second confirmation, then `resetSOS` sends `CMD_STANDBY`. Firmware clears the persistent SOS
    latch and temporarily inhibits the still-running wake flood as described above.
- Bands are categorized by state first, then the adv id-present byte:
  - **SOS** — reachable ACTIVE bands, always the top section regardless of identity status.
  - **Open** — reachable non-ACTIVE band, no identity. Always expanded below SOS.
  - **Injected** — reachable, identity already stored. Collapsed disclosure below.
  - Unreachable bands just disappear (no Unreachable tab — there's nothing the user can do to
    them; they come back automatically when in range again).
- Per-band ping (`bell.fill`) writes `CMD_BLINK`. Works in any state (firmware allows it
  everywhere) so the user can physically locate a band before deciding to inject.
- Display IDs strip the current `SOTE-` prefix (and the legacy `BAND-` prefix) so rows show the
  six-hex-digit serial consistently with Soteria.
- Restored/already-running CoreBluetooth scans reconcile the published `isScanning` flag instead
  of returning with stale UI state.
- Identity writes no longer show “Saved” from the GATT callback alone. Injector waits for the
  band's own advert to transition INJECT→STANDBY with the expected identity-present bit (set for
  inject/update, clear for wipe); if that durable confirmation does not arrive within 10 s it
  reports a retryable failure. This covers the nRF52's intentionally deferred flash transaction.
- Wire format for identity: `"<First> <Last>|<Age>|<Gender>|<YYYY-MM-DD>"`. The 4th field
  (birthday) is **optional on the read side** — the current Soteria Inject always writes it, but
  Soteria's parser falls back to the 3-field shape, so a band written by an older Soteria Inject
  build still displays correctly (just without the localized birth date line). The birthday is
  written by `IdentityDraft.payload()` as literal Gregorian Y/M/D components in the writer's
  **local calendar/timezone** via `String(format:)` — deliberately no `DateFormatter`, so a
  non-Gregorian device locale or a timezone edge can't shift the encoded date. Soteria parses it
  with UTC + en_US_POSIX and formats for display in the reader's locale. `payload()` is also the
  single source of draft validity: it strips `|` from the name fields and enforces the 96-byte
  `IDENTITY_MAX` UTF-8-aware (the form shows a too-long warning).

## Known gotcha: iOS GATT cache

iOS caches the GATT layout per peripheral and **does not** invalidate the cache on its own when the
firmware changes a characteristic's flags (e.g. read-only → read+write on the identity char). The
visible symptom is "Writing is not permitted" — or a write that succeeds in the Soteria Inject but
fails in Soteria, or vice versa — long after the firmware has been updated. The Soteria Inject
translates `CBATTError.writeNotPermitted` to a user-actionable instruction (Soteria does not —
its write path ignores the error entirely, so a cache-stale Soteria fails silently); the
underlying fix is always one of:

- toggle Bluetooth off/on in the iOS Settings/Control Center,
- or "Forget" the band in Settings → Bluetooth.

The firmware registers the standard Service-Changed indication (via `ble_svc_gatt_init()` in
`app_main`), which is the **GATT-level** mechanism iOS is supposed to honour. In practice iOS still
caches aggressively, so don't remove that init thinking it's redundant — it makes the cache flush
**more** likely on iOS's next connection, not less.

If you're debugging a "write not permitted" while the firmware code clearly permits the write:
toggle Bluetooth on the phone first, before assuming a real firmware bug.

## Hardware & power roadmap (decisions from 2026-06 — NOT yet built)

> **Current status:** the nRF52840 firmware is the primary target through M7; the ESP32-C3 is a
> feature-parity test-fleet port. This section preserves earlier design direction and includes both
> implemented decisions and remaining roadmap items. The source plus the status sections above win
> whenever an older planning statement conflicts.

> **Update 2026-07-11 — PCB rev A component selection is LOCKED, with deliberate overrides of some
> items below.** Full spec lives in `05_PCB/SoteriaBand/DESIGN.md`; that file wins on conflicts.
> Summary: round Ø 30 mm 4-layer board around the MDBT50Q-1MV2; **BQ25570 solar harvester on
> board** (system rail = its VSTOR, whose UVLO doubles as protection for the bare cell); battery =
> **tabbed LIR3048** (Ø 30 × 4.8 mm, ~300 mAh — supersedes the ~50 mAh sizing); **permanent USB-C
> with data** (supersedes "No USB-C on the final product" below — nRF native USB keeps the
> UF2/serial-DFU workflow; TC2030 pads stay for the one-time bootloader flash); **no LEDs — an SMD
> piezo buzzer** is the find-me/INJECT actuator (`CMD_BLINK` beeps instead of blinks; BLE contract
> unchanged); **MAX17048 fuel gauge** (skips the SAADC-divider prototype step); USB charging via
> **BQ21040 + NTC** (LIR cells must only charge at 0–45 °C); round ~2 V epoxy solar cell.

**Power target.** SOS/ACTIVE must last **≥96 h (4 days)** on battery *alone*. A victim under rubble
gets no light, so **solar contributes 0 mAh during an actual entombment** — solar only tops up in
open-air standby/storage. At 96 h the allowed *average* current is brutal: ~1 mA → 96 mAh,
~2 mA → 192 mAh, ~5 mA → 480 mAh. Continuous ACTIVE (~30 mA) lasts only hours, so **continuous
high-power SOS is impossible — duty-cycling is the whole game.** (The old power chart was built on
72 h, not 96 h — redo any sizing at 96 h.)

**Where the power actually goes in ACTIVE.** Not the HR sensor (~1–2 mA). The cost is the **CPU
staying awake at 160 MHz** because `hr_task` polls the FIFO at ~50 Hz, plus +9 dBm adv at 100 ms.
So the HR sensor's own draw is a red herring; the CPU never light-sleeping is the elephant.

**Plan to hit 96 h (priority order):**
1. **Tiered SOS** — split ACTIVE into a *beacon* sub-state (HR off, LED off, CPU light-sleeping,
   adv slowed to ~1 s; ~1–3 mA) that runs ~all the time, and an *engaged* sub-state (full power:
   HR on, LED, identity, fast adv) entered only when a rescuer actually connects (GATT). Engagement
   is rare → its duty barely dents the average. This is the structural win; everything else is
   tuning on top.
2. **Let the CPU light-sleep in ACTIVE** — drive HR off the MAX30102 **INT pin** (FIFO-almost-full)
   instead of 50 Hz polling, so the existing `esp_pm` light sleep kicks in.
3. **Burst HR** — sample ~5 s every 5 min, then shut the sensor down. Adds only **~0.5 mA** to the
   average *iff* the CPU sleeps between bursts (otherwise you stay ~22 mA — the sensor was never the
   problem). Mind the "beat age" byte: 5-min gaps must read as normal, not as the `0xFF` no-beat
   case. On GATT-connect, switch to continuous HR.
4. **Cheap burst trims** — drop RED (`MODE 0x02`, IR-only), lower sample rate to 25–50 Hz.
5. **LED on-demand, not steady** — brief flash or `CMD_BLINK` only.
6. **Adv interval / TX power per sub-state** — slow adv + lower TX in beacon, +9 dBm/fast only when
   engaged (TX power directly buys range — the device's whole point — so this is a real tradeoff).

**Board-level waste can dwarf all firmware work.** The ESP32-C3 **super mini** has an always-on
power LED (~1–5 mA) and an inefficient **AMS1117 LDO** (high quiescent) — together they can eat the
entire 4-day budget. **Measure the bare board first**; desolder the power LED; bypass/replace the
LDO. This sets the floor everything else builds on.

**MCU direction — implemented in the prototype: Nordic nRF52840.** The primary firmware now uses
Arduino Bluefruit and implements the application-level mesh through M7; the ESP32-C3 is retained
only as a test-fleet port. The nRF52 is the better coin-cell BLE direction, but the current figures
in this roadmap are **design targets, not measured product results** — M5 duty tuning and hardware
current measurements must establish the real standby/SOS budget. **The two iOS apps are unaffected
by the MCU choice** because they talk to the shared UUID/CMD/19-byte life-packet contract (with the
12-byte legacy fallback), not the vendor stack.

**Dev board for testing:** AYWHP "Pro Micro nRF52840" (a nice!nano-class clone, 2-pack ~€12). On
arrival verify: (a) UF2 bootloader for drag-drop flashing; (b) onboard LiPo charging + battery
voltage sense; (c) any always-on power LED to desolder; (d) P0.xx ↔ silkscreen pin map. Two units
let you prototype the **mesh relay**.

**Final product = custom PCB around a *pre-certified nRF52840 module*** (Raytac MDBT50Q-1MV2 /
Fanstel / Ebyte E73 / Holyiot), **never a bare QFN** — the module bundles the antenna/RF
matching/crystals and carries FCC/CE modular cert, so no RF design and no cert from scratch. Tooling:
KiCad → JLCPCB/PCBWA (LCSC parts). Critical layout rule: honour the module's antenna keep-out.
- **Power path:** run the nRF52840 **directly off the LiPo** via its internal DC/DC — **no big LDO**
  (the lesson from the C3 super mini). Solar via an energy-harvesting PMIC (**TI BQ25570/BQ25504**).
  **MAX30102 caveat:** needs two rails — ~1.8 V VDD (add a tiny low-Iq LDO) + a higher VLED+ rail
  (3.1–5 V, can come off the LiPo). The purple breakout boards hide this with an onboard regulator.

**Battery % (currently hardcoded `54` at adv offset 10).**
- *Prototype:* nRF52840 SAADC + a 2:1 resistor divider, **gated by a P-MOSFET** so it only draws
  during a reading; read infrequently and **during the idle beacon** (not a TX/HR burst) to avoid
  load sag; map voltage→% with a small LiPo-curve lookup, not a naive linear fit.
- *Final:* a **MAX17048** I²C fuel gauge (~3 µA) on the same bus as the MAX30102 — load- and
  age-compensated SoC, and it handles the solar charge/discharge case cleanly. Either way the change
  is local (update `mfr_data[10]`); the iOS apps already display it, no contract change.

**No USB-C on the final product — flash via SWD.** USB on the dev boards is only a UF2 convenience;
the real interface is SWD (SWDIO, SWCLK, GND, VREF, optional RESET). Expose it as a connector-less
**Tag-Connect (TC2030) / pogo-pad** cluster, touched once at assembly then sealed. Probes (cheapest
first): a **Raspberry Pi's GPIO + OpenOCD** (use the `linuxgpiod` driver; required on Pi 5 — the old
`bcm2835gpio` won't work there); a **€4 Pi Pico running picoprobe**; a **J-Link EDU Mini** (~€20,
licensed for thesis/educational use). Gotcha: new nRF52840s ship with **APPROTECT** enabled — if SWD
connect fails with "access port protected", run `nrf52_recover`/mass-erase first. For field updates
without opening the sealed case, use **BLE DFU/OTA (MCUboot)**: SWD-flash bootloader+app once at
assembly, then push updates wirelessly thereafter.

## Repo conventions

- The project lives under `24_Bachelor_Thesis/02_Coding`. Underscores, no spaces —
  PlatformIO/ESP-IDF refuse to build when project paths contain whitespace, so don't reintroduce
  one.
- The top-level directory is **not** a git repo. Each iOS app source root (`03_iOSApp/Soteria/`
  and `04_SoteriaInject/SoteriaInject/`) is its own independent git repo. The firmware has no VCS.
  **Both app repos are stale:** each holds a single pre-rename "Initial Commit" (FindBand /
  InjectorApp era); everything since the Soteria rename sits untracked in the working tree. Git
  history therefore tells you nothing about the current code — trust `BuildInfo` + this file for
  "what changed", and don't commit without being asked.
- Numbered prefixes (`01_`, `02_`, `03_`, `04_`) are organizational, not load-bearing — don't
  renumber casually.
- Both iOS apps' `BuildInfo.date` is a real `date`-command timestamp, not a guess.
- The on-board LED is **GPIO 8, active-low** — driven by LEDC PWM (channel 0, 8-bit duty). Duty 0
  = full on, 245 = visible dim, 255 = off.
- `Backups/` holds manual dated full-tree snapshots (`Backups/20260512-V1.0/...`). It duplicates
  `main.c`, both apps, and their `.swift` files, so it shows up in repo-wide searches — **ignore it
  and never edit it**. It's a frozen archive, not live code; treat hits there as noise.
