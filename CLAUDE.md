# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project vision

Bachelor-thesis project: a wearable bracelet that helps first responders locate people trapped in
collapsed buildings.

- **The Band** — `01_Band_nRF52/` is the **primary nRF52840 target**; `01_Band/` is a
  feature-parity **ESP32-C3 test-fleet port** (not the low-power product direction). Broadcasts a
  MAX30102 life signal over BLE; an SOS wake-floods through the mesh; ACTIVE bands relay vitals,
  identity fragments, and neighbour reports. **Both targets speak the identical BLE contract**
  (UUIDs, 19-byte life packet + 12-byte legacy fallback, CMD bytes, identity) — both iOS apps
  work with either board. Stated once here; holds everywhere below.
- **Soteria** (`03_iOSApp/Soteria/`): rescuer-side iOS app — band list, global SOS, find-me ping.
- **Soteria Inject** (`04_SoteriaInject/SoteriaInject/`): setup-side iOS app — writes
  name/birthday/gender over BLE, categorizes bands Open vs Injected, wipes, pings. Refuses to
  inject during SOS.
- **`02_SearchDevice/`**: empty placeholder for a dedicated handheld scanner. Not started.

**Always design with battery life as a first-class constraint** — the band must spend almost all
its life asleep. A solar cell is being considered as a supplement. Firmware: VSCode (PlatformIO);
both iOS apps: Xcode.

## Repository layout

This tree is **one git monorepo** (root `.git`), hosted on GitHub as private repo
**`cherrycherry110/Soteria`**. Working copies: `Desktop\Soteria` (Windows) and a Mac clone,
synced via GitHub push/pull. The former nested per-app repos were absorbed on 2026-07-13 — **git
history is authoritative from 2026-07-13 onward** (see Repo conventions).

```
01_Band/                    # ESP32-C3 test-fleet port (ESP-IDF + NimBLE); src/main.c (~1.6 k lines);
                            #  one env [env:band]; edit sdkconfig.defaults, NOT generated sdkconfig.band
01_Band_nRF52/              # nRF52840 primary firmware (Arduino/Bluefruit); src/main.cpp; one env
                            #  [env:band_nrf52]; tools/ = Mac-side bleak mesh sniffers (see README)
02_SearchDevice/            # empty
03_iOSApp/Soteria/          # rescuer app. Soteria/ target: SoteriaApp (@main), ContentView (UI +
                            #  BandRow + SignalScale + BuildInfo), BLEScanner, SurveyEngine,
                            #  BandLocator, SurveyMapView, SurveyLog, SessionReport,
                            #  BandLiveActivityController, Info.plist (UIBackgroundModes ONLY).
                            #  SoteriaWidgets/ = SECOND TARGET (Live Activity widget):
                            #  BandLiveActivity.swift, SoteriaWidgetsBundle.swift (@main
                            #  WidgetBundle), Info.plist (NSExtensionPointIdentifier ONLY).
                            #  AnalysisTools/ = offline solver replay harness + FieldLogs/
                            #  (canonical field-test .jsonl logs) — NOT app code; see its README
04_SoteriaInject/SoteriaInject/  # setup app: SoteriaInjectApp (@main), ContentView, BLEScanner
05_PCB/SoteriaBand/         # PCB rev A — DESIGN.md spec only (KiCad 10 capture not started)
Backups/                    # pre-GitHub dated snapshots — gitignored, NEVER in git history
CLAUDE.md / Rescue Bracelet Project Manifesto.pages / soteria-icon-1024-light.png
```

Both iOS apps use Xcode **filesystem-synchronized groups** — new `.swift` files are
auto-discovered, no `.xcodeproj` edit required.

## Band firmware (`01_Band/`)

**Toolchain:** PlatformIO + **ESP-IDF** (not Arduino); BLE stack **NimBLE**
(`CONFIG_BT_NIMBLE_ENABLED=y`, Bluedroid disabled). Board `esp32-c3-devkitm-1`. Console over USB
Serial/JTAG (not UART0); enumerates on macOS as `/dev/cu.usbmodem*` (globbed in `platformio.ini`).
One generic env; identity derives at boot from `esp_read_mac(ESP_MAC_BT)` — name = `SOTE-` + last
3 hex MAC bytes (e.g. `SOTE-A1B2C3`). Whole firmware is `src/main.c`: NimBLE GAP/GATT; state
machine (`mesh_task` is the sole state/advertising owner — BLE callbacks only stage requests);
LED (LEDC PWM, GPIO 8, active-low); MAX30102; NVS identity + SOS latch; mesh radio.

### State machine

Three states, all broadcast in the manufacturer-data state byte:

| State    | byte | Adv interval | TX power     | LED               | HR sensor | Identity write |
|----------|------|--------------|--------------|-------------------|-----------|----------------|
| STANDBY  | 0x00 | 3000–3200 ms | +9 ESP / +8 nRF | off            | shutdown  | accepted       |
| ACTIVE   | 0x01 | 100–150 ms   | +9 ESP / +8 nRF | steady dim     | running   | **refused** (SOS lockout) |
| INJECT   | 0x02 | 100–150 ms   | +9 ESP / +8 nRF | fast strobe    | shutdown  | accepted       |

Transitions come from `CMD_*` writes, the SOS wake flood, and the persisted latch. Autonomous:

- A band ACTIVE at power loss boots back into ACTIVE. SOS persists on each real ACTIVE↔STANDBY
  transition (`01_Band`: NVS `namespace="band", key="sos"`; `01_Band_nRF52`: LittleFS `/sos`) — a
  one-bit latch written only on change (flash wear). A confirmed reset also persists a wake-flood
  inhibit (`sos_block` / `/sos_block`) so ACTIVE neighbours can't instantly re-wake it; rearms
  after 60 s without hearing an ACTIVE neighbour. A failed transition write retries every 10 s
  only while RAM and persistent state differ.
- INJECT auto-returns to STANDBY on a successful identity write, or after `INJECT_TIMEOUT_MS`
  (5 min) with none (an abandoned band must not burn cell at the fast adv rate).

**SOS lockout (stated once — applies everywhere):** in ACTIVE the band refuses (a) identity
writes (`id_access_cb` returns `BLE_ATT_ERR_WRITE_NOT_PERMITTED`) and (b) `CMD_INJECT` — the
wearer's data must not change underneath a rescue. Soteria Inject mirrors this (form hidden, lock
label). A pending wake request also counts as locked; on nRF52 a deferred identity transaction is
discarded if SOS becomes ACTIVE after GATT authorization but before the LittleFS write runs.

### BLE contract

Shared between firmware and both iOS apps — change it in lock-step in all three places.

| Role     | UUID                                       | Flags          | Notes |
|----------|--------------------------------------------|----------------|-------|
| Service  | `12345678-1234-5678-1234-56789abcdef0`     | primary        | scan filter on the iOS side |
| Counter  | `…56789abcdef1`                            | read + notify  | string `"#N"`, mostly a liveness/test channel |
| Command  | `…56789abcdef2`                            | write          | single-byte CMD codes (see below) |
| Identity | `…56789abcdef3`                            | read + write   | pipe-delimited UTF-8 string; persisted in NVS |

Identity: **read** only in ACTIVE (else `BLE_ATT_ERR_READ_NOT_PERMITTED` — sealed until a rescuer
wakes the band); **write** accepted in STANDBY/INJECT, refused in ACTIVE; zero-length clears; max
`IDENTITY_MAX` (96 B; the ESP buffer is `IDENTITY_MAX + 1`, so payload + NUL terminator both
fit). Writes commit before runtime state changes (ESP32: NVS `namespace="band",
key="identity"`, GATT error + old value kept on failure; nRF52: verified temp-file replacement
`/identity.tmp` → `/identity`, interrupted renames recover on boot, a failed commit leaves INJECT
visible for retry) and, from INJECT, drop to STANDBY.

**Command bytes (single byte written to the command char):**

| Cmd          | Code | Effect |
|--------------|------|--------|
| `CMD_WAKE`   | 0x01 | → ACTIVE |
| `CMD_BLINK`  | 0x02 | 10 s LED find-me pulse; allowed in any state |
| `CMD_STANDBY`| 0x03 | → STANDBY and clear the persisted SOS latch (Soteria Inject's confirmed `RST`) |
| `CMD_INJECT` | 0x04 | → INJECT (ignored in ACTIVE — SOS lockout) |

**Advertising packet:** primary advert = flags + **19 bytes** manufacturer data; scan response =
name `SOTE-AABBCC` + 128-bit service UUID (exactly fills the 31-byte legacy budget; the UUID is
the apps' scan filter, so it must stay there). First 12 bytes:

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

Mesh header at 12–18: originator ID (3 B, == name suffix `AABBCC`), boot ID (1 B, random per
power-cycle), sequence (uint16 LE, bumped per fresh life packet, 1 Hz), hops (1 B; 0 =
originator). Both app parsers keep a name-derived hop-0 fallback for old 12-byte firmware.
CoreBluetooth delivers manufacturer data **including** the 2-byte company ID — app parsers use
the same offsets as this table. (The Mac-side bleak sniffers in `01_Band_nRF52/tools/` see the
payload *without* the company ID — bleak keys its manufacturer_data dict by it — so those
scripts' offsets are 2 less; their README wrongly attributes this to CoreBluetooth.) All "live"
bytes are read passively, no GATT connection needed.

> **Naming note (Soteria rebrand):** the advertised *name* is `SOTE-AABBCC` (was `BAND-`), but
> the manufacturer **magic stays `"BAND"`** (mesh sub-tags `"BNDI"`/`"BNDN"`) — internal on-wire
> signatures, never user-visible, deliberately unchanged to avoid a lock-step contract break for
> zero benefit. Don't "fix" the mismatch unless you change **both firmwares and both app parsers
> together**. The name must stay ≤ 11 chars (4-char prefix): the nRF52 packs name + UUID into the
> 31-byte scan response with zero headroom, and Bluefruit's `addName()` silently truncates.

### Why STANDBY's adv interval is 3 s (not 10 s)

iOS marks a band unreachable after 30 s without an advert; 10 s gave ~3 chances per window (one
missed packet flickered stationary bands), 3 s gives ~10 at low duty. All states use max TX for
obstruction tolerance. If you tune `unreachableAfter` in either scanner, keep this ratio.

### Advertising ownership (don't add competing publishers)

`mesh_task`/main loop owns state changes and advertising swaps; BLE callbacks only stage
requests. ACTIVE guarantees a fresh own life beacon once per second between relay/BNDI/BNDN
trains and never swaps relay payloads under a GATT session; STANDBY keeps the last payload
advertising while the CPU only wake-sniffs. Do not add a second task that stops/restarts
advertising — earlier races caused phantom unreachable bands.

### Power management (light sleep)

The ESP32 release deliberately sets `BAND_LIGHT_SLEEP=0`: a `=1` build stopped advertising once
the USB serial port closed during untethered verification (2026-07-13). `sdkconfig.defaults`
still compiles PM/tickless-idle/modem-sleep for a controlled A/B build — **do not ship it without
verifying advertising, scanning, GATT, and current draw untethered.** Deep sleep is incompatible
with the BLE wake contract (controller off = unreachable). nRF52 power work is separate and
measurement-driven; never present ESP estimates as measured nRF52 results.

### MAX30102 heart-rate sensor

Wired to the ESP32-C3 super mini:

| Sensor pin | ESP32-C3 | Notes |
|------------|----------|-------|
| SDA        | GPIO 4   | I²C @ 400 kHz |
| SCL        | GPIO 3   |              |
| VIN        | 3V3      |              |
| GND        | GND      |              |

Runs only in ACTIVE (`hr_task` shuts it down otherwise). On ACTIVE entry: PART_ID probe +
register-level configure (SpO2 100 Hz / 18-bit, RED + IR current); re-runs whenever `hr_present`
clears — **hot-pluggable** (replug → readings within ~1 s). Missing/failed sensor latches BPM to
`0xFF`. Reserved BPM byte values:
- `0x00` — waiting / no reading right now
- `0x01..0xFE` (1–254) — real reading
- `0xFF` — sensor malfunction (latched by firmware)

Pulse detection: EMA DC baseline (~640 ms), peak detection with half-peak hysteresis, intervals
300–2000 ms (30–200 BPM), median-of-5. The beat-age byte survives finger-off glitches; resets
only on `hr_wake()`/`hr_sleep()`.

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

The `/dev/cu.usbmodem*` glob is ambiguous with two boards plugged in — plug in one at a time, or
override with `--upload-port /dev/cu.usbmodem<location_id>`. Use `~/.platformio/penv/bin/pio` if
`pio` isn't on PATH.

### Tests

**No automated test suite anywhere in this project** — not firmware, not either iOS app
(PlatformIO stub READMEs only; no XCTest targets). Verify **on real hardware**: flash, drive from
the serial monitor (nRF52 keys `w`/`s`/`b`/`i`/`o`/`?`) or the phone, watch logs. Future firmware
unit tests would live in `01_Band/test/` (`pio test -e band`).

## nRF52840 firmware (`01_Band_nRF52/`) — PRIMARY; M5 POWER TUNING PENDING

Functionally complete through M7; measured low-power work remains. **Toolchain:** PlatformIO +
**`framework = arduino`** (Adafruit nRF52 / **Bluefruit**) — NOT ESP-IDF/NimBLE.

```bash
cd 01_Band_nRF52
~/.platformio/penv/bin/pio run -e band_nrf52              # build
~/.platformio/penv/bin/pio run -e band_nrf52 -t upload    # flash (serial DFU)
~/.platformio/penv/bin/pio device monitor -e band_nrf52   # serial @115200
```

**Dev board:** AYWHP "Pro Micro nRF52840" (nice!nano-class clone, Adafruit UF2 bootloader); built
as `board = adafruit_feather_nrf52840` (same BSP/bootloader/S140; only the pin map differs).
Upload: adafruit-nrfutil serial DFU — 1200 bps touch-reset; if it fails, double-tap RESET.
Enumerates as `/dev/cu.usbmodem*` (`nice!nano`, VID 239A).

**Board-specific gotchas (hard-won):**
- **Onboard blue LED = nRF P0.15 = Arduino pin 24** in the Feather map; `LED_BUILTIN` (D3 =
  P1.15) has **no** LED here. **Active-HIGH** (opposite the nice!nano reference); the red LED is
  a hardware charge indicator, not GPIO.
- **MAX30102 I²C: SDA = P0.17 (pad "017"), SCL = P0.20 (pad "020")** via
  `-D HR_SDA_PIN=29 -D HR_SCL_PIN=28` in `platformio.ini` (Feather default SDA P0.12 isn't broken
  out here, plus a pull-down/bootloader quirk on some clones). The flags take **Feather-map
  Arduino numbers, not P0.xx**; only mapped pins are addressable — pads
  P1.00/P1.04/P1.06/P1.11/P1.13 are absent from `g_ADigitalPinMap` and can never carry I²C.
  P0.17/P0.20/P0.22 (Arduino 29/28/30) are free; avoid P0.09/P0.10 (NFC) and P0.24/P0.25 (UART).
- **Mac-freeze precaution:** entering ACTIVE (fast adv + full-duty scan + HR) can glitch a
  marginal bus-powered USB port and **freeze macOS**. **Power the board from a charger/battery
  (not the Mac) when exercising modes; drive SOS/inject from the phone.** `TX_DBM_FAST` is a
  `#define` — drop it (e.g. to 0) when bench-testing on USB.

**Milestone status:**
- **M1/M2 done** — beacon; GATT + 3 chars + `CMD_*` + state machine + 5-min INJECT timeout.
- **M4 done** — identity via **`InternalFS` (LittleFS)**: `/identity` + verified `/identity.tmp`
  replacement, full per-state gating (`mfr[11]` mirrors storage). Authorize callbacks run with
  `useAdaCallback=false` (synchronous SD context); flash writes are deferred into `loop()` (temp
  file verified before rename; interrupted commits recover on boot).
- **M3 done** — MAX30102 ported (Arduino `Wire`, ~50 Hz FIFO-drain gate in `loop()`, no task);
  same contract as ESP32. Beat detection: **SparkFun MAX3010x PBA** (`heartRate.h` via
  `lib_deps`; our register driver stays; the MAX30105 class is unused) + our interval window and
  median-of-5. Samples fed as `ir >> 2` — the PBA DC estimator computes `(x << 15)` in 32-bit
  and overflows on raw 18-bit samples ≥ 2^16.
- **M6 done** — mesh relay; extended the mfr payload 12 → 19 bytes.
- **M6b done — identity over the mesh.** An ACTIVE band with stored identity also broadcasts
  **"BNDI" fragment adverts** (own magic; ≤13-byte identity chunks, 96 B → ≤8 fragments, version
  bumped per write): `[6..8]` originator id, `[9]` boot id, `[10]` identity version,
  `[11]` total<<4|index, `[12]` hops, `[13..]` chunk.
  One per ~1.2 s as a 250 ms train (lowest priority). Relayed like life
  packets (same TTL/backoff; dedup key 0xF000|ver<<4|idx folded into the seq field); dedup
  expiry **30 s** lets stable-keyed fragments re-relay for phones arriving mid-rescue. Soteria
  reassembles them (GATT read stays authoritative when direct); Inject ignores "BNDI" by magic.
  **Privacy:** broadcast only in SOS but readable by any BLE listener — accepted tradeoff;
  document in the thesis.
- **M7 done — mesh neighbour reporting.** Each ACTIVE band tracks bands heard **directly** (hop-0
  only; 8-entry table, RSSI EMA α=1/4, 10 s staleness) and broadcasts **"BNDN" adverts** every
  ~3 s: `[6..8]` reporter id, `[9]` boot id, `[10]` seq, `[11]` hops, `[12]` count (1–3),
  `[13..]` 4-byte entries (neighbour id + RSSI as −dBm). Seq bumps per emission → always
  dedup-fresh; >3 fresh neighbours rotate round-robin; dedup nibble 0xE, same TTL. Airtime priority: relays >
  own beacon > identity frags > neighbour table. Soteria folds reports + its own receptions into
  a published `meshEdges` graph (rebuilt 1 Hz, 15 s edge staleness); the old `MeshMapView`
  topology UI was **removed in v4.6**, but the graph stays live for the people report and
  mesh-assisted survey placement.
- **M5 pending** — light sleep, tiered SOS (beacon vs engaged), burst HR. M6 scans even in
  STANDBY (wake sniff ~8%); the standby-µA win needs duty tuning + measurement (the Adafruit
  core's tickless idle already gates the CPU during `delay()` via `sd_app_evt_wait()`).

### Mesh: SOS wake-flood + vitals relay (M6/M7) — both firmware targets + Soteria

Soteria consumes the mesh. Soteria Inject keys bands by CBPeripheral and **ignores relayed
foreign payloads** (`hops > 0`) — an ACTIVE band re-advertises neighbours' payloads under its own
address; ingesting them would spoof state/id-present (flip Open/Injected, or reveal the inject
form on an SOS-locked band). It categorizes only from a band's own hop-0 adverts.

- **Wake flood:** travels via the **state byte** — no separate packet. STANDBY bands run a
  low-duty **wake sniff** (scan interval 2 s / window 160 ms, ~8%); hearing any `state==ACTIVE`
  packet promotes them to ACTIVE, rippling the SOS outward ~2 s/hop. A woken band stays woken —
  no loops or storms. Pre-mesh 12-byte firmware still carries the state byte and can wake a
  current sniffer, but without the mesh header its vitals can't be relayed. Trigger: the phone's SOS (CMD_WAKE over GATT to direct bands) or serial
  `w`. No broadcast stand-down — the Inject app resets bands individually (confirmed `RST`; the
  reset band persists the wake-flood inhibit per the state-machine section). STANDBY bands only
  sniff (never relay), so phones see them only directly.
- **Vitals relay (ACTIVE only):** full-duty scan (100/50 ms, passive, −95 dBm RSSI floor); floods
  every other **ACTIVE** band's life packet — drops its own, drops non-ACTIVE packets (keeps
  foreign STANDBY payloads from spawning phantom rows or spoofing the Inject app), drops
  already-seen `(orig,boot,seq)` via a **32-entry dedup cache with 30 s expiry**, drops at TTL
  (**8 hops** — the wake flood is unlimited via the state byte), else re-advertises with `hops+1`
  after a **20–120 ms random backoff**. Relays flow through an 8-entry queue with a 2 s staleness
  drop, airing as ~400 ms adv trains (own BNDI/BNDN: 250 ms). **Own-beacon fairness:** the own
  hop-0 packet takes priority once per second (250 ms `OWN_HOLD_MS` hold) so a surrounded band
  can't starve its own advert. Per-RX serial logging is behind `MESH_LOG` (default **off** —
  blocking USB-CDC writes in the BLE task stall relaying in a dense fleet); build with
  `-D MESH_LOG=1` for per-RX logs; low-rate TX/wake/state logs stay on regardless.
- **TX power / range:** all states **+8 dBm** (nRF52840 max). STANDBY was raised −12 → +8 dBm
  (`TX_DBM_STANDBY`) after a plain glass door killed the −12 dBm beacon (coated glass attenuates
  20–40 dB); costs a few µA (0 dBm reclaims). More range = Coded PHY + more hops, not more dBm.
- **Serial keys** (type into `pio device monitor`): `w` = wake into SOS/ACTIVE (same as the
  phone's SOS; the band then wake-floods its neighbours), `s` = standby, `b` = blink, `i` =
  inject, `?` = status, `o` = **hidden originator** test mode (emits only, **omits the service
  UUID** + no scan/relay, so Soteria can't see it directly — forces a clean multi-hop topology
  for the hop demo without relying on RF distance).
- **Soteria mesh behaviour:** bands keyed by the **mesh originator id in the payload**, not
  CBPeripheral — a relay-only band gets its own row (`via N` badge). A direct CBPeripheral is
  recorded **only** for hop-0 packets (GATT ops hidden for relay-only bands) and **dropped after
  ~10 s without a hop-0 packet**. RSSI/hops use a best-path window (lowest hops in the last 5 s,
  mean RSSI on that route). Legacy (<19 B) packets → name-derived id + hop 0. Serial GATT queue:
  **6 s per-op timeout** (iOS never times out a pending connect — without it an out-of-range
  connect wedges the queue and the SOS button). SOS "busy" counts only pending `CMD_WAKE` ops (a
  ping doesn't disable SOS). Identity re-fetches on a **5 s throttle** while a band is in SOS
  with identity stored but unread. INJECT uses the fast-adv **5 s "lost"** threshold (not 15 s).
  Per-advert publishes coalesce to **~5 fps** so allow-duplicates can't freeze the UI.
- **Caveats:** relayed RSSI is distance to the nearest relay, not the victim. Per-band commands
  (ping; the *initial* SOS) are single-hop GATT — only the SOS *state* floods; you can't ping a
  band you can't reach directly (identity does arrive via BNDI).

Bluefruit notes: short writes (≤MTU) hit the write-**authorize** callback (we send the reply);
long writes are buffered into the regular write callback. The advert republishes only on
state/id-present change — the SoftDevice keeps advertising the last payload; liveness flows via
the GATT counter notify.

## iOS apps

> **Reporting convention (user preference):** at the **end of every response**, state in **bold**
> whether the iOS app(s) need to be rebuilt/flashed. Firmware-only changes don't (contract
> unchanged); `.swift` or contract changes do. Always say so explicitly.

Both apps:

- SwiftUI, single-window, `@main` in `*App.swift`, UI in `ContentView.swift`, BLE in
  `BLEScanner.swift`. CLI verification build (no signing):
  `xcodebuild build -scheme <Soteria|Soteria Inject> -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO`
  (run from the `.xcodeproj` folder; a lone `appintentsmetadataprocessor` warning is normal
  noise). Need a **physical iPhone** — the simulator has no CoreBluetooth.
- Carry a `BuildInfo` enum atop `ContentView.swift` (`stage`, `version`, `date`), rendered in a
  footer (`date` bottom-right as `YYYY-MM-DD HH:MM`). **MANDATORY on every `.swift` edit:** bump
  `BuildInfo.version` AND refresh `BuildInfo.date` to the **actual current date+time fetched with
  the `date` command** (`date "+%Y-%m-%d %H:%M"`) — never a guess, in the same edit, per-app.
- **App identities (post-rename):** rescuer app: target/scheme **`Soteria`**, bundle id
  **`TP.Soteria`**, name **"Soteria"**; widget extension **`SoteriaWidgetsExtension`**, bundle id
  **`TP.Soteria.SoteriaWidgets`**. Setup app: target/scheme **`SoteriaInject`**, bundle id
  **`TP.Soteria.Inject`**, display name **"Soteria Inject"** (target name has no space; the space
  lives only in `INFOPLIST_KEY_CFBundleDisplayName`). These are **new** bundle ids (was
  `TP.FindBand*` / `TP.InjectorApp`) — iOS installs fresh; re-grant Bluetooth/notifications and
  re-enable the Live Activity on first launch.

### Shared scanner model

Deliberately near-identical: same UUID/characteristics/parser; same reachability thresholds —
**30 s unreachable, 5 s "lost" for fast-adv states (ACTIVE/INJECT), 15 s for STANDBY** ("lost"
greys the row, keeps it visible); same RSSI smoothing (5 s sliding-window mean — raw RSSI is too
jittery for sort order); same serial-op queue (one BLE op in flight: connect → discover → op →
disconnect → next); both pass `CBCentralManagerScanOptionAllowDuplicatesKey: true` (without it
iOS delivers one packet per peripheral and byte changes stop arriving).

### Soteria-specific (`03_iOSApp/Soteria/`)

- **Background scanning:** `UIBackgroundModes = bluetooth-central` lives in a real
  `Soteria/Info.plist` — there is **no** `INFOPLIST_KEY_UIBackgroundModes` build setting (tried;
  silently dropped) — merged via `INFOPLIST_FILE`, with a folder-sync membership exception so it
  isn't also copied as a bundle resource. The central uses restore identifier `"SoteriaCentral"`
  + a deliberately empty `willRestoreState`. iOS coalesces adverts in the background, so
  reachability switches to `unreachableAfterBackground` (**180 s**) while backgrounded — else
  every band flaps unreachable between wakeups.
- **Live Activity** (lock-screen banner + Dynamic Island): reachable count, SOS count, closest
  **directly-heard** band (relay-only never qualifies). Fed from the 1 Hz reachability loop;
  throttled (structural immediate, bars-only ≥10 s). **Invariants (hard-won):**
  `BandLiveActivityController` does housekeeping on EVERY tick — drop the held activity if no
  longer `.active`, adopt a still-`.active` orphan, END every other instance (stacked strays
  freeze on the lock screen and exhaust activity slots; `Activity.activities` repopulates
  asynchronously after launch, so a launch-time-only check is too early); `stop()` sweeps ALL
  instances; requests are forbidden while backgrounded (next foreground tick retries). If no
  banner ever appears: Settings → Soteria → Live Activities. UI lives
  in the **`SoteriaWidgetsExtension`** target (hand-authored in `project.pbxproj`: product type
  `com.apple.product-type.app-extension`, embedded via an "Embed Foundation Extensions" copy
  phase, object IDs prefixed `7A11AC`).
  `BandActivityAttributes.swift` compiles into BOTH targets via a
  `PBXFileSystemSynchronizedBuildFileExceptionSet` exception (its shape must stay identical) and
  duplicates the SignalScale color thresholds — **keep the two in sync**. Both targets'
  Info.plists are excluded from folder-sync resources — else "Multiple commands produce
  Info.plist" build failure.
- Global SOS button: `CMD_WAKE` to every reachable band. Per-band `bell.fill` writes `CMD_BLINK`
  (only when in SOS + reachable). Rows show identity only when ACTIVE with identity stored;
  collapsed SOS rows show compact `A. Reich`; non-SOS rows never expose a name. Identity is
  fetched once per SOS session (on the false→true ACTIVE transition), cached, nil when the band
  drops out of ACTIVE. Sort modes: ID / Signal / Pulse; default Pulse. Unreachable
  bands stay in a collapsed section with last-broadcast BPM frozen. Left column: signal icon +
  `N/10` for direct bands, mesh icon + `via N` for relayed. The RSSI→`N/10`→color mapping lives
  in the shared `SignalScale` enum (ContentView.swift) — change it there only.
- **Session export** (`SessionReport.swift`): share button offers **People report** (priority
  table, per-band detail, deduped mesh topology, legend — RSSI≠distance, "no reading"≠"no pulse"
  — as `Soteria-Report_<stamp>.md`) or **Collected map data** (survey JSONL). **NOT a
  `ShareLink`** — ShareLink+Transferable froze 10–15 s; instead `SessionReport.writeReportFile`
  writes immediately and a wrapped `UIActivityViewController` (`ActivityShareSheet`) presents
  via `.sheet(item:)`, an `isExporting` spinner covering the gap. The entry point is a native
  `Menu` (not a confirmation dialog), so the toolbar share bubble expands/morphs like Sort.

### App design identity (Soteria v4.9 / Inject v2.0)

- `SoteriaDesign.swift` exists in each app target and is the visual contract: **red** is only
  SOS, destructive, or genuinely dangerous; **blue** is reserved for operational emphasis
  (including STBY/SETUP, primary injection workflow, and the locator bell); **purple** is mesh;
  **grey** is lost/unavailable. Ordinary toolbar/glass controls and menu symbols use the system
  primary colour rather than inheriting a global blue tint. The direct-signal scale is the
  intentional exception: 0-3 red, 4-6 orange, 7-10 green, grey when lost. Its `N/10` text is
  primary while live and grey only when lost. Keep the Live Activity's duplicated thresholds in
  sync (`BandActivityAttributes.signalColor`). The battery **icon** is red at <=20%, primary at
  21-80%, green above 80%, and grey when the band is lost; its percentage stays primary while
  live and greys only when lost.
- Both main lists are `ScrollView`/`LazyVStack` collections of the canonical
  `.soteriaBandBubble()` treatment. Do not regress them to plain table rows. App-specific row
  content still differs, but the outer padding, radius, and glass are shared.
- Prefer native SwiftUI controls and `.buttonStyle(.glass)` / `.glassProminent`. Custom cards use
  `.glassEffect`; `SoteriaGlassCard` explicitly substitutes an opaque system grouped surface when
  `accessibilityReduceTransparency` is set. Do not hard-code translucent backgrounds that bypass
  the user's accessibility setting.
- `SoteriaBackdrop` is the restrained blue/purple grouped-page background in both apps. System
  navigation/toolbars, alerts, menus, sheets, pickers, and date controls stay native so iOS owns
  their Liquid Glass behavior.

### Sole map UI (Soteria v4.9)

- Unavailable until at least one band reports ACTIVE/SOS; map/list switch is a floating 50 pt
  bottom-right button. `MeshMapView.swift` was removed in v4.6; `SurveyMapView` is the only map
  and `SurveyEngine.start(scanner:)` runs automatically on first entry. Switching to the list
  preserves running evidence; Refresh clears it; loss/reset of the final SOS band returns to the
  list and freezes the survey (report/data stay exportable). Visuals: blue sonar rings, red
  person bubbles, blue `iphone` rescuer bubble; sizes scale with clamped `sqrt(zoom)`. The former
  visible survey elapsed timer was removed; JSONL timestamps remain for analysis.
- Localization gate: **≥12 spatial samples, no unresolved mirror ambiguity, 95% confidence radius
  ≤20 m**; passing latches into `SurveyEngine.localizedIDs`. Mesh-only/ambiguous/low-confidence/
  under-sampled bands stay off-map behind a glass **Not Localized** button. It opens a native
  bottom sheet at `.fraction(0.4)` (and `.large`) with scrolling canonical band bubbles plus the
  localization reason; it is no longer an inline disclosure panel. Do not wrap the sheet's root
  `NavigationStack` in another `soteriaGlassCard`: the native sheet is already the outer glass
  surface, and a second wrapper creates a visibly nested bubble.
- A localized person is never removed because its radio dies: position stays, bubble greys, a
  compact last-seen timer replaces the icon. A confirmed movement revokes the latch and
  re-promotes only if the recent-only estimate independently re-passes the gate; an AR frame
  break may also revoke coordinates.
- SOS labels use compact names (`Arthur Reich` → `A. Reich`); tapping shows the shared `BandRow`;
  non-SOS is ID-only. Gestures are incremental (only deltas — nothing resets at gesture
  boundaries); viewport state is the non-observable `SurveyViewport`.
- The red compass control is a real button: it toggles **north-up** and **heading-up**. Map points,
  inverse hit-testing, grid, uncertainty ellipses, and the north arrow share the same rotation.
  `SurveyEngine` uses Core Location's internal compass as the north authority (and directly for
  pedometer fallback), circularly filters AR-frame north calibration, and retains ARKit's faster
  relative camera heading for the live pointer. `SurveyMapMotion` interpolates position, heading,
  map rotation, and auto-fit on a 60 Hz animation timeline; this is display-only and must never
  alter solver samples or exported poses.
- **Two hard-won SwiftUI gotchas (from the retired mesh map — apply to any live map):** (1) hold
  a physics/layout model as `@State`, never a plain `let` — the view struct re-inits on every
  scanner publish (~5 Hz) and a `let` rebuilds the model each time (the map visibly "jumps"
  ~5×/s); (2) a TimelineView Canvas closure must READ `timeline.date` (pass it into the step
  function, debounced to one physics step per frame) — otherwise SwiftUI skips re-renders and
  animation only advances when BLE data happens to publish.

### Survey mode (`SurveyEngine` + `BandLocator`) — sensor-fusion victim localization

The rescuer's own MOVEMENT is the measuring instrument; firmware + BLE contract untouched. (The
v4.0→v4.5 tuning history is not retold here — per-log field-test analysis lives in
`03_iOSApp/Soteria/AnalysisTools/README.md` and the `v4x_validate.py` docstrings.)

- **Pose:** ARKit world tracking (headless `ARSession`, `worldAlignment = .gravity`, POLLED at
  10 Hz off `currentFrame`); fallback `CMPedometer` + fused compass (~1–2 % drift); accelerometer
  dead reckoning rejected (drifts meters in seconds). A mid-survey AR→pedometer fallback rotates
  steps through the AR-era `northAngle` (kept, not reset). CoreLocation is display/report-only
  (north arrow + GPS origin stamp) — NEVER victim geometry. Foreground-only by design: the
  survey freezes on `.background` (a resumed ARSession can get a new arbitrary origin, silently
  misaligning samples); `.inactive` is allowed. Intake pauses during `.limited(.relocalizing)`;
  a pose jump > 2 m at > 8 m/s = frame break → geometry resets with an operator hint.
- **Sampling:** RAW hop-0 RSSI per advert (`BLEScanner.directSampleHandler`; relayed packets
  excluded — their RSSI measures the nearest relay). APPEND only after ≥0.3 m of movement; while
  stationary, MERGE into the newest sample every 2 s as a capped running mean (cap 8) — one
  vantage = one sample's evidence (uncapped stationary appends made ellipses inflate/drift).
  Fresh AR poll per packet + interpolation against a 64-entry timestamped pose ring. Buffers cap
  at 1200 with oldest-half decimation.
- **Solver (`BandLocator` — pure math, no UI/BLE imports, `nonisolated`):** per-band GRID
  POSTERIOR over (x, y) — each cell's best-fit log-distance model `rssi = P0 − 10·n·log10(d)` has
  a CLOSED-FORM (P0, n) via ordinary regression, n clamped [1.5, 5] with a weak prior at 2.7
  (`nPriorWeight` 24). Key trick: P0 and n are per-band unknowns, so constant rubble attenuation
  lands in P0 and cancels — the band is localized by how RSSI *changes* along the walk, not
  absolute level. Posterior mean = estimate; covariance = honest uncertainty ellipse; a second
  mode ≥6 m away within likelihood ratio e^−1.2 flags the straight-trail MIRROR AMBIGUITY (UI:
  "walk an L"). σ=6 dB, effective-N cap 30 (RSSI autocorrelation). Gates: **≥8 samples, ≥3 m
  trail diagonal**. Solves every 1.5 s on a detached utility task. **P0 physical cap** — a
  one-sided soft penalty `24·max(0, P0+45)²` in `penaltySurface` forbids louder-than-free-space
  fits. Coarse-to-fine refine: 0.25 m cells ±4 m around a compact unimodal mode (coarse floor
  1 m); the fixed 25 m grid margin doubles as a hearability prior. Genuinely bimodal posteriors
  (saddle test: midpoint ≥ 4 nats worse than both modes) take stats from the DOMINANT lobe by
  mass (argmin flips); the twin ships as `secondaryPosition` ("or here?" dashed circle), with
  lobe-continuity hysteresis in `smoothed(from:to:)`. Display uses the **95 % region** (2.448 σ,
  `BandLocationEstimate.k95`); display smoothing α=0.35/solve ≈ 5 s, π-periodic orientation
  blend, snaps ≥3 m jumps and mesh→direct transitions. Bands with no direct fix but BNDN links to
  ≥2 confident bands (σ<8 m) get a rough trilateration via a FIXED curve (P0=−55, n=3) — dashed,
  big σ; stale mesh edges filtered (`edge.lastSeen` ≤ 2× `meshEdgeStaleAfter`).
- **Movement handling:** the solver assumes a STATIC band. `solve()` flags `recentMismatch` on a
  mean-|residual| statistic (≥30 raw samples, `BandLocator.recentMinSamples`; 7 dB — a signed
  mean cancels for lateral moves), gated by an evidence age of 120 s (`moveDetectMinAge`). The
  flag is only a SCREEN (the operator's body shadows the link 10–20 dB). On a 2-flag streak the
  engine CONFIRMS in position space: it solves the newest 30 samples (`confirmWindow`) alone;
  only a fix > max(3 m, 1.5·σ_full + 3 m) away is a real move — then ADOPTED, history trimmed. A
  sustained agreeing streak (≥3, `signalShiftHintStreak`) raises a "re-walk to verify" hint
  (`signalShifted`, 30 s TTL) — nothing auto-relocates there. Only at streak ≥5 with NO
  recent-only fix does it fall back to drop-and-`relocating`. A stationary phone can't trigger
  any of this. **Don't reintroduce v4.1's flag-and-drop** — field-tested WORSE than v4.0. A
  proactive straight-trail hint (trail covariance eigen-ratio < 0.02 → "add a perpendicular
  leg") fires before ambiguity develops.
- **Raw survey log (`SurveyLog`, JSONL):** `meta`, 10 Hz `pose` rows (incl. `z`+`pitch`), EVERY
  hop-0 packet as `rssi` rows (band, dBm, phone x/y, sampler action, `z`+`lat` ms — record-only;
  the solver stays 2-D), `solve` rows (incl. viaMesh + recentMismatch), `event` rows.
  **Collected map data** writes `Soteria-SurveyLog_<stamp>.jsonl`; the status bar's elapsed
  capsule equals the log's `t` column (filming the screen aligns video with log).
- **Standing rule: no `BandLocator` change ships without replay-validating on ALL field logs**
  (four as of v4.5; `AnalysisTools/v45_validate.py` is the regression baseline) — paper-correct
  ideas regressed there twice; the harness caught a lobe-teleport bug review missed.
- **Tested and REJECTED — don't reintroduce without new evidence** (numbers in the AnalysisTools
  README and validate-script docstrings): MAP n-prior scoring, grid boundary-expansion, raised
  nMax 8–10, TX-power AD parsing, particle filter, per-channel RSSI (iOS doesn't expose the adv
  channel), percentile-RSSI filters, Huber/RANSAC; also always-on peak-anchor term,
  peak-consistency lobe selection, and a frozen 30–60 s detector reference.
- **Export:** `SurveyReportData` puts only confidence-gated localized estimates in the people
  report (x/y meters from survey origin, ±radius, method, GPS origin when known). **Info.plist**
  gained `NSCameraUsageDescription`, `NSMotionUsageDescription`,
  `NSLocationWhenInUseUsageDescription`; `import Combine` is required explicitly in SurveyEngine
  (this SDK doesn't get `@Published` through SwiftUI alone).
- **Physics floor (be honest in the thesis):** RSSI through rebar/concrete caps this at a
  few-meter blob; iOS exposes no BLE phase/AoA, the band has no UWB. Quiet-band precision is a
  hardware problem. Pipeline: coarse (mesh) → fine (survey ellipse + warmer/colder) → pinpoint
  (find-me blink/buzzer).

### Soteria Inject-specific (`04_SoteriaInject/SoteriaInject/`)

- No SOS button — a setup tool. Per-band expandable row: First/Last Name, Birthday, Gender form;
  the form **stays hidden until the band confirms INJECT state** (only "Start Injection" before).
- Buttons by state: **STANDBY** → "Start Injection" (`CMD_INJECT`). **INJECT** → "Cancel"
  (`CMD_STANDBY`) + "Inject" (writes identity); if `hasIdentity`, also destructive "Clear
  injected data" (empty write). **ACTIVE** → no form; locked label + destructive **RST** behind a
  second confirmation (`CMD_STANDBY`; clears the SOS latch, inhibits the wake flood).
- Categories: **SOS** (reachable ACTIVE, always top), **Open** (reachable non-ACTIVE, no
  identity, expanded), **Injected** (collapsed). Unreachable bands just disappear (they return in
  range). Ping (`bell.fill`, `CMD_BLINK`) works in any state. Display IDs strip `SOTE-` (and
  legacy `BAND-`) to the six-hex serial. Restored/already-running CoreBluetooth scans reconcile
  the published `isScanning` flag (same fix in Soteria).
- Inject uses the same glass bubble list, backdrop, native glass buttons, and semantic palette as
  Soteria. Reset/clear remain red; Start Injection, Inject, completed state, and STBY remain blue;
  ordinary controls remain primary, and the ping bell is explicitly blue. In both apps the `ID`
  label becomes bold when its band bubble is expanded.
- Identity writes don't show "Saved" from the GATT callback alone: the Injector waits for the
  band's own advert to transition INJECT→STANDBY with the expected identity-present bit (set for
  inject/update, clear for wipe); no durable confirmation within 10 s = retryable failure (covers
  the nRF52's intentionally deferred flash transaction).
- Wire format for identity: `"<First> <Last>|<Age>|<Gender>|<YYYY-MM-DD>"`. The 4th field
  (birthday) is **optional on the read side** — current Inject always writes it; Soteria's parser
  falls back to the 3-field shape. The birthday is written by `IdentityDraft.payload()` as
  literal Gregorian Y/M/D in the writer's **local calendar/timezone** via `String(format:)` —
  deliberately no `DateFormatter`, so a non-Gregorian locale or timezone edge can't shift the
  date; Soteria parses with UTC + en_US_POSIX and formats for the reader's locale. `payload()` is
  the single source of draft validity: strips `|` from names, enforces the 96-byte `IDENTITY_MAX`
  UTF-8-aware (form shows a too-long warning).

## Known gotcha: iOS GATT cache

iOS caches the GATT layout per peripheral and does **not** invalidate it when firmware changes a
characteristic's flags (e.g. read-only → read+write on the identity char). Symptom: "Writing is
not permitted" — or a write succeeding in one app and failing in the other — long after a
firmware update. Soteria Inject translates `CBATTError.writeNotPermitted` into a user-actionable
instruction (Soteria's write path ignores the error and fails silently). Fix: toggle Bluetooth
off/on, or "Forget" the band in Settings → Bluetooth. The firmware registers the Service-Changed
indication (`ble_svc_gatt_init()` in `app_main`) — iOS still caches aggressively, but **don't
remove that init thinking it's redundant**; it makes the flush *more* likely on the next
connection. Debugging a "write not permitted" the code clearly permits? Toggle Bluetooth first.

## Hardware & power roadmap (decisions from 2026-06 — NOT yet built)

> Preserved design direction; the source and status sections above win on conflicts. Roadmap
> figures are **design targets, not measured results** — M5 duty tuning and hardware current
> measurements must establish the real standby/SOS budget.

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

**Power target.** SOS/ACTIVE must last **≥96 h (4 days)** on battery *alone* — a victim under
rubble gets no light, so **solar contributes 0 mAh during an entombment**. At 96 h the allowed
*average* current is brutal: ~1 mA → 96 mAh, ~2 mA → 192 mAh, ~5 mA → 480 mAh. Continuous ACTIVE
(~30 mA) lasts only hours — **duty-cycling is the whole game.** (The old power chart assumed
72 h — redo any sizing at 96 h.) The ACTIVE cost is not the HR sensor (~1–2 mA) but the **CPU
awake at 160 MHz** (50 Hz FIFO polling) plus +9 dBm adv at 100 ms.

**Plan to hit 96 h (priority order):**
1. **Tiered SOS** — a *beacon* sub-state (HR/LED off, CPU light-sleeping, adv ~1 s; ~1–3 mA)
   running ~all the time + an *engaged* sub-state (full power) entered only when a rescuer
   actually connects (GATT). Engagement is rare → barely dents the average. The structural win.
2. **CPU light-sleep in ACTIVE** — drive HR off the MAX30102 **INT pin** (FIFO-almost-full)
   instead of 50 Hz polling, so `esp_pm` light sleep kicks in.
3. **Burst HR** — ~5 s every 5 min; adds ~0.5 mA *iff* the CPU sleeps between bursts (otherwise
   you stay ~22 mA). Mind the
   "beat age" byte: 5-min gaps must read as normal, not the `0xFF` no-beat case. On GATT-connect,
   switch to continuous HR.
4. **Cheap burst trims** — drop RED (`MODE 0x02`, IR-only), lower sample rate to 25–50 Hz.
5. **LED on-demand, not steady.**
6. **Adv interval / TX power per sub-state** — TX power directly buys range, a real tradeoff.

**Board-level waste can dwarf all firmware work:** the ESP32-C3 super mini's always-on power LED
(~1–5 mA) and inefficient AMS1117 LDO can eat the entire 4-day budget. **Measure the bare board
first**; desolder the power LED; bypass/replace the LDO.

**Final product = custom PCB around a *pre-certified nRF52840 module*** (Raytac MDBT50Q-1MV2 /
Fanstel / Ebyte E73 / Holyiot), **never a bare QFN** — the module bundles antenna/RF
matching/crystals and carries FCC/CE modular cert. KiCad → JLCPCB/PCBWA (LCSC parts); honour the
module's antenna keep-out. **Power path:** nRF52840 directly off the LiPo via its internal DC/DC
— no big LDO (the C3 super mini lesson); solar via an energy-harvesting PMIC (TI
BQ25570/BQ25504). **MAX30102 caveat:** needs two rails — ~1.8 V VDD (tiny low-Iq LDO) + a higher
VLED+ rail (3.1–5 V, can come off the LiPo); the purple breakouts hide this with an onboard
regulator.

**Battery % (currently hardcoded `54` at adv offset 10).** Prototype: nRF52840 SAADC + 2:1
divider **gated by a P-MOSFET**; read infrequently **during the idle beacon** (not a TX/HR burst)
to avoid load sag; map voltage→% via a LiPo-curve lookup, not linear. Final: **MAX17048** I²C
fuel gauge (~3 µA) on the MAX30102's bus. Either way the change is local (`mfr_data[10]`); no
contract change.

**Flashing the final board — SWD** via a connector-less **Tag-Connect (TC2030) / pogo-pad**
cluster, touched once at assembly then sealed. Probes: Pi GPIO + OpenOCD (`linuxgpiod`; required
on Pi 5), Pi Pico picoprobe, or J-Link EDU Mini. Gotcha: new nRF52840s ship with **APPROTECT**
enabled — if SWD connect fails with "access port protected", run `nrf52_recover`/mass-erase
first. Field updates without opening the case: BLE DFU/OTA (MCUboot) — SWD-flash bootloader+app
once, then push wirelessly.

## Repo conventions

- **Git:** one monorepo at the tree root; GitHub private repo **`cherrycherry110/Soteria`**. The
  former nested per-app repos were absorbed 2026-07-13; **history is authoritative from
  2026-07-13 onward** — anything earlier is not in git. Don't commit without being asked.
- **Working copies:** `Desktop\Soteria` (Windows) and a Mac clone, synced via GitHub push/pull.
  Keep the repo path free of whitespace — PlatformIO/ESP-IDF refuse to build when project paths
  contain spaces; don't reintroduce one.
- **`Backups/` is gitignored and NEVER in git history.** The pre-GitHub dated full-tree snapshots
  (e.g. `20260512-V1.0`, `20260710-PreMeshMap`, `20260713-PreSurveyMap`) are archived only in the
  old Dropbox tree — `C:\Users\tompr\Dropbox\02_Coding\Backups` on the Windows box. Pre-migration
  baselines (and the old `Search.png`/`Inject.png` icon sources) exist solely in that archive.
  It's a frozen archive — never edit it.
- Canonical field-test survey logs live in `03_iOSApp/Soteria/AnalysisTools/FieldLogs/` (the old
  top-level `Real World Data/` duplicates are removed from the repo).
- Numbered prefixes (`01_`–`05_`) are organizational, not load-bearing — don't renumber casually.
- Both apps' `BuildInfo.date` is a real `date`-command timestamp, not a guess.
- The ESP32 on-board LED is **GPIO 8, active-low** — LEDC PWM (channel 0, 8-bit duty): duty 0 =
  full on, 245 = visible dim, 255 = off.
