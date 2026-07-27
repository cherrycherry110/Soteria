# 01_Band — RETIRED ESP32-C3 test-fleet port, FROZEN 2026-07-24

**Never edit, build, or flash this port again.** It is kept as historical record, and because
already-flashed boards still interoperate with the fleet. All firmware work happens in
`01_Band_nRF52/`.

Behaviour that is still LIVE for the nRF52 + app — the state machine, BLE contract, SOS lockout,
adv-interval rationale, advertising ownership, MAX30102 BPM/beat-age semantics — is documented in
CLAUDE.md, not here. This file holds only what is ESP32-specific.

## Post-freeze divergence rule

Contract changes go into `01_Band_nRF52/` + the iOS app only; this port simply falls behind. After
the first post-freeze wire change, pull any still-flashed ESP32 boards from mixed-fleet mesh tests
— they would relay and parse the old layout as garbage.

## Toolchain

PlatformIO + **ESP-IDF** (not Arduino); BLE stack **NimBLE** (`CONFIG_BT_NIMBLE_ENABLED=y`,
Bluedroid disabled). Board `esp32-c3-devkitm-1`; one generic env `[env:band]`. Console over USB
Serial/JTAG (not UART0); enumerates on macOS as `/dev/cu.usbmodem*` (globbed in `platformio.ini`).
Identity derives at boot from `esp_read_mac(ESP_MAC_BT)` — name = `SOTE-` + last 3 hex MAC bytes
(e.g. `SOTE-A1B2C3`).

Whole firmware is `src/main.c`: NimBLE GAP/GATT; state machine (`mesh_task` is the sole
state/advertising owner — BLE callbacks only stage requests); LED (LEDC PWM, GPIO 8, active-low);
MAX30102; NVS identity + SOS latch; mesh radio.

## Build commands — historical, do not run

Run all `pio` commands from `01_Band/`. Use `~/.platformio/penv/bin/pio` if `pio` isn't on PATH.

```bash
pio run -e band                   # build
pio run -e band -t upload         # flash
pio device monitor -e band        # serial 115200 (or: pio run -e band -t monitor)
pio run -e band -t clean
pio run -e band -t menuconfig     # ESP-IDF menuconfig, writes back to sdkconfig.band
```

The `/dev/cu.usbmodem*` glob is ambiguous with two boards plugged in — plug in one at a time, or
override with `--upload-port /dev/cu.usbmodem<location_id>`.

## ESP32-specific storage, GATT and identity ceiling

- SOS latch: NVS `namespace="band", key="sos"`; wake-flood inhibit `sos_block` (same one-bit
  written-only-on-change discipline as the nRF52's LittleFS `/sos` + `/sos_block`).
- Identity: NVS `namespace="band", key="identity"`; on failure the GATT write returns an error and
  the old value is kept.
- Identity writes are refused in ACTIVE by `id_access_cb` (the nRF52 uses a write-authorize
  callback for the same SOS lockout).
- `IDENTITY_MAX` stays **96** here (the buffer is `IDENTITY_MAX + 1`, so payload + NUL both fit)
  while the nRF52 + app moved to 192 — this port **silently truncates longer writes, possibly
  mid-field**. That is the first post-freeze contract divergence: don't inject the new long
  identities into still-flashed ESP32 boards.
- Registers the Service-Changed indication (`ble_svc_gatt_init()` in `app_main`), which made the
  iOS GATT-cache flush *more* likely on the next connection. The nRF52 port does NOT register it
  (Bluefruit's `configServiceChanged(true)` is never called), so there the Bluetooth toggle /
  "Forget" workaround is the only flush.

## LED

GPIO 8, **active-low**, LEDC PWM channel 0, 8-bit duty: duty 0 = full on, 245 = visible dim,
255 = off. The nRF52 board's LED is the OPPOSITE polarity (P0.15, active-HIGH).

## MAX30102 wiring (ESP32-C3 super mini)

| Sensor pin | ESP32-C3 | Notes |
|------------|----------|-------|
| SDA        | GPIO 4   | I²C @ 400 kHz |
| SCL        | GPIO 3   |  |
| VIN        | 3V3      |  |
| GND        | GND      |  |

Sensor runs only in ACTIVE (`hr_task` shuts it down otherwise). The detection algorithm and the
BPM/beat-age byte semantics are shared with the nRF52 — see CLAUDE.md.

## Power management (light sleep) — experiment record

The release deliberately set `BAND_LIGHT_SLEEP=0`: a `=1` build stopped advertising once the USB
serial port closed during untethered verification (2026-07-13). `sdkconfig.defaults` still
compiles PM / tickless-idle / modem-sleep for a then-planned A/B build — moot since the freeze,
the port is never built again.

Deep sleep is incompatible with the BLE wake contract (controller off = unreachable) on any
target. nRF52 power work is separate and measurement-driven: **never present these ESP estimates
as measured nRF52 results.**
