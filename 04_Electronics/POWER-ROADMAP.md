# Hardware & power roadmap — design direction from 2026-06 (NOT yet built)

Preserved design direction. **`04_Electronics/SoteriaBand/DESIGN.md` and the current source/status
sections in AGENT.md win on any conflict** — rev A locked several deliberate overrides of what
is written below (see "Superseded by rev A" at the end).

Roadmap figures are **design targets, not measured results** — M5 duty tuning and hardware current
measurements must establish the real standby/SOS budget. Implement them for the nRF52 using the
Adafruit core's tickless idle via `sd_app_evt_wait()` and validate on the AYWHP development board
and rev A PCB.

## Power target

SOS/ACTIVE must last **≥96 h (4 days) on battery alone** — a victim under rubble gets no light, so
**solar contributes 0 mAh during an entombment**. At 96 h the allowed *average* current is brutal:
~1 mA → 96 mAh, ~2 mA → 192 mAh, ~5 mA → 480 mAh. Continuous ACTIVE (~30 mA) lasts only hours —
**duty-cycling is the whole game.** (An older power chart assumed 72 h; redo any sizing at 96 h.)

The ACTIVE cost is not just the HR sensor (~1–2 mA), but keeping the CPU awake for 50 Hz FIFO
polling plus +8 dBm advertising at 100 ms.

## Plan to hit 96 h (priority order)

> **Status 2026-08-30 (M5 code-side duty tuning; the two firmware lines merged):** item 3 is done
> as a **bounded one-minute HR window** (≤10 s per 60 s — this superseded the earlier 15 s-per-2-min
> burst model, see item 3 below), the RED-drop half of item 4 (IR-only detection; the 100 Hz rate
> was kept — field-verified beat quality), and item 5 (the feedback actuator off the never-released
> PWM peripheral; on buzzer builds ACTIVE emits nothing at all) are done; the STANDBY wake-sniff
> duty went 8 % → 4 %. Item 2 is moot on the nRF52 (the Adafruit core's tickless idle already
> sleeps the CPU in `delay()`; the loop poll was relaxed to 20 ms in idle ACTIVE instead). Still
> open: a true 1 s-adv beacon sub-state (needs lock-step app threshold changes), the INT-pin
> option, item 6's per-sub-state adv/TX, and ALL measurement.
>
> **Battery-% path:** the prototype battery byte landed differently than sketched below — no gated
> external divider needed. The **MAX17048 gauge is the preferred source**, with a **SAADC
> VDDHDIV5** LiPo-curve fallback after three consecutive gauge failures (the dev board is
> nice!nano-class, battery on VDDH). Samples land every 5 min in an InternalFS endurance log
> (`/battlog`, serial `d`/`x`) for the long battery / battery+solar tests.
>
> **2026-08-30, FIRST MEASURED BENCH DATA** — battery + solar harvesting test #1 captured and
> analyzed in `01_Band_nRF52/FieldLogs/BENCH-TESTS.md` (raw dump + CSV + chart alongside).
> **Firmware `a52138a`, env `band_nrf52_active_buzzer`** — a PRE-optimization build: it ran the
> 8 % wake sniff, the 5 ms ACTIVE poll and RED-on, i.e. none of the three reductions that landed
> in the `10e219f` merge. Every power number in this repo now carries its build; the
> build-comparison table lives in BENCH-TESTS.md.
> Headlines: solar harvest EXCEEDED the STANDBY draw under light (net +2.3 %/h over 4.3 h);
> the following 20.1 h decline ran −0.85 %/h → naively ~4.9 days STANDBY per charge (partial
> discharge, voltage-curve %, residual-solar unknown — a first data point, not an endurance
> result). ACTIVE/SOS endurance vs the 96 h target is still unmeasured, and no current
> measurements exist yet — the measurement item above stays open.

1. **Tiered SOS — IMPLEMENTED IN SOURCE 2026-08-31, measurement pending.** Shipped shape differs
   from this sketch in two ways worth knowing. (a) The tiers run the other way round: SOS *starts*
   ENGAGED for 10 min (the wake flood and the rescuer's arrival are the urgent part) and decays to
   BEACON, with any GATT contact re-arming ENGAGED — rather than sitting in BEACON and promoting on
   connect. (b) BEACON keeps HR (at the 10-min cadence) and keeps advertising at 400–500 ms, not
   ~1 s, because a STANDBY neighbour's 4 s wake sniff can only *guarantee* catching an advertiser
   faster than its 160 ms window; a 4.5 s fast burst every 30 s carries that guarantee. See
   AGENT.md's mesh section for the full tier table.
2. **CPU light-sleep in ACTIVE** — drive HR off the MAX30102 **INT pin** (FIFO-almost-full)
   instead of 50 Hz polling, allowing the nRF52 to return to tickless idle between interrupts.
3. **Duty-cycled HR — implemented in source, measurement pending.** Codebase item 7 superseded the
   older five-minute target; the 2026-08-31 M5 round then took the cadence to **600 s** after bench
   test #2 measured 6.5 mA. ACTIVE opens an immediate bounded window and then one every 600 s,
   stopping after the first valid BPM or 10 s and asserting MAX30102 SHDN between windows. The
   legacy age byte caps at 254 s, while packet bytes 19–22 continuously carry full uint32 seconds
   since the last completed measurement. This is a source/build result, not a measured current
   saving; GATT-triggered continuous HR remains unimplemented.
4. **Cheap burst trims** — drop RED (`MODE 0x02`, IR-only), lower the sample rate to 25–50 Hz.
5. **LED on-demand, not steady.** (Rev A has no LEDs at all — the piezo replaces them.)
6. **Adv interval / TX power per sub-state** — TX power directly buys range, a real tradeoff.

## Board-level waste can dwarf firmware savings

Measure the complete board's quiescent current before optimizing small firmware costs. Rev A runs
the nRF52840 directly from the cell through its internal DC/DC and deliberately avoids always-on
LEDs and a high-quiescent-current system LDO.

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

The AYWHP prototype firmware now reads a **MAX17048** I²C fuel gauge at `0x36` on the
MAX30102 bus (`P0.17` SDA / `P0.20` SCL). It samples once per minute, validates the cell
voltage and SOC, and publishes the rounded 0–100 percentage at advertising offset 10.
On-demand `?` status also exposes two-decimal/raw-register SOC, cached-sample age, and failed-poll
count so bench captures cannot silently present an old sample as current.
Missing, stale, or implausible readings publish `0xFF` (unknown). The optional probe starts only
after BLE is live. A vendored `TwoWire` implementation gives MAX17048 and MAX30102 calls finite
5 ms TWIM-event deadlines; a potentially suspended controller is RESUMEd before bounded STOP,
then timeout recovery disables/reinitializes TWIM and tries
a bounded nine-clock bus clear. Pre-START line-low detection gets one such attempt per continuous
fault episode. A hard electrical short can still take both shared-bus sensors
offline, so before-START and mid-transfer fault injection remain required. The firmware deliberately
does not RESET or QuickStart the gauge during boot.

**Prototype USB-C plateau diagnosis (2026-07-31):** no firmware or iOS path caps the value at
96%. The gauge first stopped acknowledging at `0x36` while the MAX30102's shared I²C path remained
healthy, identifying a gauge branch/power connection problem rather than a controller-wide bus
fault. After the prototype connections were reseated, raw SOC moved from `73.56%` to `99.24%` in
one minute while cell voltage stayed effectively unchanged (`4.178 V` to `4.177 V`). That jump is a
gauge connection/reset/model-estimate discontinuity, not physical charging. With USB-C still
connected, eight subsequent one-minute samples held `4.178–4.183 V`; raw SOC settled from
`99.39%` to `99.24%`; the honest rounded advertisement remained `99%`, and the Soteria app
showed the same `99%`. This disproves a fixed 96% end-to-end reported-value ceiling and identifies the
observed plateau as a transient MAX17048 estimate/connection state. This development prototype
exposes no usable charger-state signal or indicator, so the run does not independently identify its
exact taper/termination state. Do not clamp the UI to 100%, change RCOMP, or invoke QuickStart to
hide it. Secure the prototype gauge/power connection; Rev A's routed `/CHG` status adds the
firmware-visible charger-state cross-check that this development board lacks. (`state=STANDBY` in
serial status is the band's operating state, not charger state.)

Rev A uses the same MAX17048 path directly; the earlier gated SAADC-divider prototype plan is
superseded.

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

See `04_Electronics/SoteriaBand/DESIGN.md` for the authoritative spec. Rev A deliberately overrides:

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
