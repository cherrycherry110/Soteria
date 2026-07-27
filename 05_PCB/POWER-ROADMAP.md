# Hardware & power roadmap — design direction from 2026-06 (NOT yet built)

Preserved design direction. **`05_PCB/SoteriaBand/DESIGN.md` and the current source/status
sections in CLAUDE.md win on any conflict** — rev A locked several deliberate overrides of what
is written below (see "Superseded by rev A" at the end).

Roadmap figures are **design targets, not measured results** — M5 duty tuning and hardware current
measurements must establish the real standby/SOS budget. Several steps are still written in
pre-freeze ESP32-C3 terms (`esp_pm`, 160 MHz / +9 dBm figures, the super mini's LED and LDO);
translate them to the nRF52 (Adafruit-core tickless idle via `sd_app_evt_wait()`, the AYWHP dev
board / rev A PCB) before acting on them.

## Power target

SOS/ACTIVE must last **≥96 h (4 days) on battery alone** — a victim under rubble gets no light, so
**solar contributes 0 mAh during an entombment**. At 96 h the allowed *average* current is brutal:
~1 mA → 96 mAh, ~2 mA → 192 mAh, ~5 mA → 480 mAh. Continuous ACTIVE (~30 mA) lasts only hours —
**duty-cycling is the whole game.** (An older power chart assumed 72 h; redo any sizing at 96 h.)

The ACTIVE cost is not the HR sensor (~1–2 mA) but the **CPU awake at 160 MHz** (50 Hz FIFO
polling) plus +9 dBm advertising at 100 ms.

## Plan to hit 96 h (priority order)

1. **Tiered SOS** — a *beacon* sub-state (HR/LED off, CPU light-sleeping, adv ~1 s; ~1–3 mA)
   running ~all the time, plus an *engaged* sub-state (full power) entered only when a rescuer
   actually connects over GATT. Engagement is rare, so it barely dents the average. The
   structural win.
2. **CPU light-sleep in ACTIVE** — drive HR off the MAX30102 **INT pin** (FIFO-almost-full)
   instead of 50 Hz polling, so light sleep (`esp_pm` on the old target) can kick in.
3. **Burst HR** — ~5 s every 5 min; adds ~0.5 mA *iff* the CPU sleeps between bursts (otherwise
   you stay at ~22 mA). Mind the beat-age byte: 5-minute gaps must read as normal, not as the
   `0xFF` no-beat case. On GATT connect, switch to continuous HR.
4. **Cheap burst trims** — drop RED (`MODE 0x02`, IR-only), lower the sample rate to 25–50 Hz.
5. **LED on-demand, not steady.** (Rev A has no LEDs at all — the piezo replaces them.)
6. **Adv interval / TX power per sub-state** — TX power directly buys range, a real tradeoff.

## Board-level waste can dwarf all firmware work

The ESP32-C3 super mini's always-on power LED (~1–5 mA) and inefficient AMS1117 LDO can eat the
entire 4-day budget. **Measure the bare board first**; desolder the power LED; bypass or replace
the LDO. This lesson is why rev A runs the nRF52840 directly off the cell via its internal DC/DC
with no big LDO.

## Final product form

**Custom PCB around a pre-certified nRF52840 module** (Raytac MDBT50Q-1MV2 / Fanstel / Ebyte E73 /
Holyiot), **never a bare QFN** — the module bundles antenna, RF matching and crystals, and carries
FCC/CE modular certification. KiCad → JLCPCB/PCBWA with LCSC parts; honour the module's antenna
keep-out.

**Power path:** nRF52840 directly off the LiPo via its internal DC/DC — no big LDO; solar via an
energy-harvesting PMIC (TI BQ25570 / BQ25504).

**MAX30102 caveat:** it needs two rails — ~1.8 V VDD (tiny low-Iq LDO) plus a higher VLED+ rail
(3.1–5 V, can come off the LiPo). The purple breakout boards hide this behind an onboard
regulator.

## Battery percentage

Currently a per-boot random 20–100 placeholder at adv offset 10.

- **Prototype path:** nRF52840 SAADC + 2:1 divider **gated by a P-MOSFET**; read infrequently
  **during the idle beacon** (never during a TX or HR burst) to avoid load sag; map voltage → %
  via a LiPo-curve lookup, not linearly.
- **Final:** **MAX17048** I²C fuel gauge (~3 µA) on the MAX30102's bus. (Rev A takes this path
  directly and skips the SAADC-divider step.)

Either way the change is local to `mfr_data[10]` — no BLE contract change.

## Flashing the final board

**SWD** via a connector-less **Tag-Connect (TC2030) / pogo-pad** cluster, touched once at assembly
then sealed. Probes: Pi GPIO + OpenOCD (`linuxgpiod`, required on Pi 5), Pi Pico picoprobe, or
J-Link EDU Mini.

Gotcha: new nRF52840s ship with **APPROTECT** enabled — if the SWD connect fails with "access port
protected", run `nrf52_recover` / mass-erase first.

Field updates without opening the case: BLE DFU/OTA (MCUboot) — SWD-flash bootloader + app once,
then push wirelessly.

## Superseded by PCB rev A (locked 2026-07-11, schematic captured 2026-07-14)

See `05_PCB/SoteriaBand/DESIGN.md` for the authoritative spec. Rev A deliberately overrides:

- **BQ25570 solar harvester is ON the rev A board** (not deferred).
- **Battery = tabbed LIR3048** (Ø 30 × 4.8 mm, ~300 mAh) — supersedes the ~50 mAh sizing.
- **Permanent USB-C with data** — supersedes "no USB-C on the final product"; nRF native USB keeps
  the UF2 / serial-DFU workflow. TC2030 pads stay for the one-time bootloader flash.
- **No LEDs at all — an SMD piezo buzzer** is the find-me / INJECT actuator (`CMD_BLINK` beeps
  instead of blinking; BLE contract unchanged).
- **MAX17048 fuel gauge** — skips the SAADC-divider prototype step.
- **USB charging via BQ21040DBVR + NTC** (LIR cells must only charge at 0–45 °C).
- Round ~2 V epoxy solar cell, Ø 30–40 mm, wired from the enclosure top.
- System rail is **VSYS**, gated off VSTOR by a VBAT_OK load switch — not VSTOR directly (the
  BQ25570's own VBAT_UV is fixed 1.95 V and isolates only the battery, not the load).
