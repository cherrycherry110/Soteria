# Soteria Band — custom PCB rev A, design spec

Status: **component selection locked 2026-07-11** (with Tom). Next phase: KiCad 10 schematic
capture in this folder. This document is the single source of truth for rev A decisions —
CLAUDE.md's hardware roadmap has a pointer here and marks which of its 2026-06 items this
supersedes.

## What this board is

The first custom PCB for the band: a round Ø 30 mm, 4-layer board that replaces the nRF52840 dev
board + breadboard MAX30102, adds real battery management (solar harvesting + USB charging + fuel
gauge), and drops into a Ø ~34 mm "puck" enclosure stack. It runs the existing `01_Band_nRF52`
firmware with a small board-specific pin map — **the BLE contract is unchanged, both iOS apps work
as-is.**

## Locked decisions

| Decision | Choice | Rationale |
|---|---|---|
| Board | Round **Ø 30 mm**, 4-layer, ENIG | Matches the battery + solar cell diameter exactly; more usable area than the 30×16 rectangle whose 34 mm diagonal needed the same enclosure anyway. |
| MCU | **Raytac MDBT50Q-1MV2** module | Pre-certified (FCC/CE/etc.), chip antenna + crystals on board, no RF design. Same nRF52840 as the dev boards. |
| Solar | **BQ25570 on board** (rev A, not deferred) | Full thesis vision on one board. Round ~2 V epoxy solar cell (Ø 30–40 mm), wired from the enclosure top. |
| Battery | **LIR3048, tabbed** (Ø 30 × 4.8 mm, 3.6–3.7 V, 280–300 mAh) | 2.5× the LIR2450 in the same thickness; 96 h SOS covered even at a 3 mA average (~20× the target draw). Charge: 4.2 V, 0.2C ≈ 60 mA standard. ~300 cycles. Bare cell — **no built-in protection** (see power tree). |
| USB | **Permanent USB-C, with data** | Supersedes the roadmap's "no USB on final". nRF native USB keeps the exact dev workflow (UF2 bootloader, `pio` serial DFU, serial monitor) on the custom board forever. |
| USB charger | **BQ21040** (SOT-23-6) + 10 k NTC at the cell | Chosen over MCP73831 because it has a **TS input**: LIR chemistry must only charge at 0–45 °C and the MCP has no temp guard. Fixed 4.2 V; R_ISET ≈ 9 kΩ → ~60 mA (0.2C). MCP73831T-2ACI is the drop-in fallback if sourcing fails. |
| Fuel gauge | **MAX17048G+T10** | ~3 µA hibernate, I²C on the same bus as the MAX30102, replaces the hardcoded battery `54` at mfr offset 10. Handles solar charge/discharge SoC cleanly. |
| HR sensor | **MAX30102EFD+** (bare, not the purple breakout) | Existing firmware driver. VDD 1.8 V from a dedicated LDO; VLED from the system rail. |
| 1.8 V rail | **TPS7A02 (1.8 V, SOT-23-5 class)** | 25 nA Iq. Deliberately independent of the BQ25570's buck (which stays unpopulated) so the sensor survives any harvester bring-up drama. |
| Indicators | **No LEDs anywhere.** Find-me = **SMD piezo buzzer** | Tom's call: zero LEDs in the product. `CMD_BLINK` drives a beep pattern instead — audible find-me actually beats light through rubble. Charge status goes to a GPIO (BQ21040 has no STAT... see note below), not an LED. |
| First flash | **TC2030 pogo-pad footprint** (bottom side) | One-time bootloader flash via SWD at assembly; everything after is USB/BLE DFU. Zero component cost. |

> Note on charge status: BQ21040 exposes no STAT pin (MCP73831 does). Charging presence can be
> inferred in firmware from VBUS detection (the nRF sees USB power directly) plus the MAX17048's
> charge-rate sign. If a dedicated hardware charge signal turns out to matter, the MCP73831
> fallback provides STAT → GPIO.

## Power tree

```
USB-C VBUS (5 V) ──┬── BQ21040 (4.2 V, ~60 mA, NTC-guarded) ──► BAT+ (LIR3048)
                   └── nRF52840 VBUS pin (USB detect + native USB)

Solar (~2 V round cell) ──► BQ25570 boost (MPPT ~80 % VOC) ──► BAT+ (VBAT_OV = 4.2 V)

BAT+ (3.0–4.2 V) ◄─internal PFET─► VSTOR  ← THE system rail
                                    │  (BQ25570 UVLO ≈ 3.0 V disconnects the load —
                                    │   this is the bare cell's protection circuit)
                                    ├─► nRF52840 VDDH (internal DC/DC, REG0 → 3V3 logic)
                                    ├─► TPS7A02 ──► 1V8 ──► MAX30102 VDD
                                    ├─► MAX30102 VLED+  (spec 3.1–5 V; degrades gracefully
                                    │                    below ~3.1 V cell — accepted: vitals
                                    │                    fade before the beacon does)
                                    └─► piezo drive (N-FET from GPIO PWM)

MAX17048 VDD/CELL ──► BAT+ directly (it measures the cell; 3–4 µA, bypasses UVLO — at that
                      draw a full cell takes years to damage; accepted)
```

## Bill of materials (rev A)

| Ref | Part | Package | ~€ | Source |
|---|---|---|---|---|
| U1 | Raytac MDBT50Q-1MV2 | 15.5 × 10.5 × 2.0 mm module | 6 | DigiKey ([link](https://www.digikey.com/en/products/detail/raytac/MDBT50Q-1MV2/13677591)) |
| U2 | MAX30102EFD+ | OLGA-14, 5.6 × 3.3 mm | 5 | LCSC |
| U3 | BQ25570RGRR | QFN-20, 3.5 × 3.5 mm | 3.40 | LCSC C506250 ([link](https://www.lcsc.com/product-detail/battery-management_ti-bq25570rgrr_C506250.html)) |
| U4 | BQ21040DSQR (fallback: MCP73831T-2ACI/OT) | SOT-23-6 | 0.60 | LCSC |
| U5 | MAX17048G+T10 | TDFN-8, 2 × 2 mm | 2 | LCSC |
| U6 | TPS7A02 1.8 V | SOT-23-5 class | 0.40 | LCSC |
| U7 | USBLC6-2SC6 (USB ESD) | SOT-666 | 0.20 | LCSC |
| L1 | 22 µH, 3 × 3 mm shielded (BQ25570 boost; LPS3015 class) | 3 × 3 mm | 0.60 | LCSC |
| BZ1 | SMD piezo transducer ~4 kHz (PKLCS1212E4001-R1 class) + 2N7002 N-FET + 1 k bleed | 12.2 × 12.2 × 3 mm | 1 | LCSC |
| J1 | USB-C receptacle 16-pin USB 2.0 + 2× 5.1 kΩ CC | 8.9 × 7.3 mm | 0.20 | LCSC basic |
| J2 | TC2030 pogo-pad footprint (SWDIO/SWCLK/RESET/3V3/GND) | pads only | 0 | — |
| BT1 | LIR3048 with solder tabs, ~300 mAh | Ø 30 × 4.8 mm | 3 | EEMB / Akyga ST2AB ([spec](https://www.powerstream.com/p/LIR3048.pdf)) |
| SC1 | Round epoxy/PET solar cell, ~1.5–2 V, Ø 30–40 mm | off-board, 2 wire pads | 1–3 | AliExpress/Amazon/Hongjoy — sample 2–3 vendors and measure |
| RT1 | 10 k NTC (BQ21040 TS), placed at the cell tab | 0402 | 0.05 | LCSC |
| — | Passives: 0402 R/C set, 2× 100 µF bulk on VSTOR, BQ25570 programming resistors (MPPT, VBAT_OV = 4.2 V, VBAT_UV ≈ 3.0 V) | 0402/0805 | 1 | LCSC |

Parts cost ≈ **€25/board**. PCB + assembly: JLCPCB 4-layer ENIG, double-sided PCBA for the LCSC
parts; the module (DigiKey), battery, solar cell, and any non-LCSC part are hand-placed — the
module hand-reflows fine via its castellated edge pads (hot plate or hot air + paste).

## Signal / pin plan

Exact nRF port pins get assigned at schematic time (any GPIO works for all of these — the Raytac
module has no P0.12-style quirks; that was the AYWHP clone). Signals:

| Signal | Direction | Notes |
|---|---|---|
| SDA, SCL | I²C bus @ 400 kHz | Shared: MAX30102 + MAX17048. Pull-ups 4.7 k to nRF 3V3. MAX30102 I²C pins are 6 V-tolerant ✓; **verify MAX17048 V_IH at low cell voltage during schematic** (its I/O is cell-referenced). |
| HR_INT | in | MAX30102 INT (FIFO-almost-full) — wired NOW so the M5 burst-HR/light-sleep work never needs a respin. |
| BUZZ | out (PWM) | Gate of the piezo N-FET. Firmware's LED PWM code re-targets here: find-me blink → 4 kHz beep pattern, INJECT strobe → chirp. |
| USB D+/D−, VBUS | — | Straight to module USB pins through the ESD array. VBUS also = charge-present detect. |
| SWDIO, SWCLK, RESET | — | TC2030 pads, bottom side. |
| GAUGE_ALRT | in (optional) | MAX17048 alert; route to a GPIO if free, else NC. |
| 2× spare test pads | — | Grab-bag for bring-up. |

## Layout constraints (for the PCB phase)

1. **Module antenna keep-out**: module sits on a chord with its antenna end AT the board edge,
   keep-out area overhanging nothing — per Raytac's placement guide. This is the one rule that
   can't flex.
2. **MAX30102 on the bottom (skin) side**, roughly centered, with an enclosure optical window.
   Keep the piezo and NTC away from its immediate area (thermal + height).
3. **USB-C on a chord edge**, opposite or perpendicular to the antenna chord.
4. **TC2030 pads bottom side** (top is under the battery).
5. **BQ25570**: inductor and input caps tight to the IC, short high-current loops, per datasheet
   layout example. This is the only layout-sensitive circuit on the board.
6. Top-side max component height sets the battery standoff — USB-C (~3.2 mm) is the tallest; the
   enclosure gives the battery a shelf above it.
7. 4-layer: Sig / GND / PWR / Sig. ENIG (pogo pads + OLGA-14 + QFN want it anyway).

## Mechanical stack (puck, top to bottom)

```
round solar cell (1.8 mm, faces out)
LIR3048 battery  (4.8 mm)
— shelf / clearance over top-side parts (~3.5 mm) —
PCB              (1.0 mm, Ø 30)
MAX30102 + window (~2 mm incl. wall)
skin
```
≈ 13–14 mm tall, Ø ~34 mm outer. USB-C port through the side wall.

## Firmware changes needed (no BLE contract change — iOS apps untouched)

- `#ifdef BOARD_SOTERIA_A` pin-map block in `01_Band_nRF52/src/main.cpp`: `Wire.setPins()`,
  BUZZ pin, HR_INT pin, VBUS detect.
- LED code paths → buzzer PWM (same call sites, different actuator; `CMD_BLINK` semantics
  unchanged on the wire).
- MAX17048 read (tiny I²C driver, ~20 lines) → real `mfr_data[10]` battery %, replacing the
  hardcoded 54. Read it on the STANDBY 10 s tick — update the byte in place, don't restart adv
  (see the `notify_task` quirk in CLAUDE.md).
- Later (M5): burst HR driven by HR_INT — the hardware hook is already on this board.

## Open items / risks

- **Solar cell variance**: cheap round epoxy cells have loose specs. Sample 2–3, measure VOC/VMP
  under realistic light, THEN set the BQ25570 MPPT resistors. (MPPT config is resistor-programmed;
  leave them 0402 and expect to tune.)
- **Solar path has no temperature guard** (BQ25570 doesn't do NTC). Mitigation: harvest currents
  are tiny (≤ ~15 mA peak full sun) and VBAT_OV caps at 4.2 V; the risky fast path (USB) is
  NTC-guarded. Document as an accepted rev A limitation.
- **Buzzer loudness**: direct FET drive gives ~70 dB class. If find-me needs more, a parallel
  inductor (resonant boost) is a one-part upgrade — leave a footprint.
- **MAX17048 I²C logic levels** vs the 3V3 bus at low cell voltage — verify at schematic capture.
- **Module is not an LCSC part** — hand-reflow plan above, or JLCPCB global-parts sourcing.
- **LIR3048 cycle life ~300** — fine for a device that mostly floats on solar top-up; note in
  thesis.
- The band's "steady dim LED" in ACTIVE (ESP32-era table in CLAUDE.md) has no equivalent now —
  ACTIVE is silent unless pinged. Confirm that's the desired UX (a periodic chirp in SOS would
  cost ~nothing and could help searchers; firmware-only change if wanted later).
