# Schematic generation — COMPLETED 2026-07-14

`SoteriaBand.kicad_sch` (rev A, all symbols embedded) is generated and verified:
**ERC 0 errors / 0 warnings (--severity-all), netlist `--check` PASS** (69 symbols, 43 nets —
every net's pin membership machine-compared against the intended map in `gen_schematic.py`).
Also emitted: `SoteriaBand.kicad_sym` (browsable project part library), `sym-lib-table`,
`SoteriaBand.kicad_pro`. Regenerate any time:

```bash
cd 04_Electronics/SoteriaBand/tools && python3 gen_schematic.py
KC=/Applications/KiCad/KiCad.app/Contents/MacOS/kicad-cli
$KC sch erc --output /tmp/erc.rpt --severity-all ../SoteriaBand.kicad_sch
$KC sch export netlist --output /tmp/s.net ../SoteriaBand.kicad_sch
python3 gen_schematic.py --check /tmp/s.net
```

Edit flow: change `build()` (nets are explicit per pin), rerun. Verified pin tables for all
ICs are in the git history of this file (pre-completion revision) and baked into the symbols.

## DESIGN.md corrections found during capture — FOLDED BACK into DESIGN.md 2026-07-27

> Historical capture-time record. DESIGN.md now carries all seven and is again the single
> source of truth; on any conflict below, DESIGN.md wins.

1. BQ25570 VBAT_UV is fixed 1.95 V and isolates only the battery → added VBAT_OK-gated
   load switch Q2/Q3 (3.03 V off / 3.23 V on, soft-start R21/C21), new **VSYS** rail feeding
   nRF VDDH / TPS7A02 / VLED+ / piezo. This is the actual bare-cell protection.
2. "BQ21040DSQR" doesn't exist → **BQ21040DBVR** (SOT-23-6). It DOES have /CHG (open-drain,
   pin 3) → wired to P0.17 `CHG_STAT`, contra the "no STAT pin" note.
3. USBLC6-2**SC6** is SOT-23-6, not SOT-666 (that's the P6 variant).
4. MAX17048 I²C open item resolved: fixed V_IH 1.4 V, pins 6 V-tolerant → 3.3 V bus safe.
5. Module needs an external 32.768 kHz crystal (fitted: X1 + 2×12 pF on P0.00/P0.01);
   21 near-radio GPIOs are LF-only (no I²C/PWM) — avoided.
6. NTC must be 10 k **β=3370** (103AT-2 class) — BQ21040 thresholds assume it.
7. MAX30102 pins 5/6 are N.C. on the '02 (R_DRV/IR_DRV pinouts online are the MAX30101);
   N.C. pads soldered for mechanics but electrically floating.

## Firmware follow-ups (BOARD_SOTERIA_A) — unchanged BLE contract

SDA=P0.24 SCL=P0.22 HR_INT=P0.20 BUZZ=P0.13 GAUGE_ALRT=P0.16 CHG_STAT=P0.17 TP1=P0.06
TP2=P0.08. Buzzer PWM replaces LED paths; MAX17048 driver → mfr_data[10]; /CHG + VBUS =
charge status; UICR REGOUT0=3.3 V + REG0 DC/DC enable; verify Adafruit core LFCLK=crystal.
