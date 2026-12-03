# Bench power tests — measured data log

Running log of measured battery / solar-harvesting bench tests on the Soteria prototype.
Data files live alongside this file: raw serial capture (`.txt`, the firmware's `d` dump),
stitched CSV and chart (`.csv`/`.png`, produced by `../tools/battlog_plot.py`). Columns:
`t_min,vddh_mV,vdd_mV,pct,state` — `pct` is the broadcast battery byte (255 = unknown /
external power), `state` is S/A/I for STANDBY/ACTIVE/INJECT.

**Reading rules (apply to every test):**

- `pct` is a **voltage-curve estimate** off the SAADC VDDHDIV5 reading, not coulomb counting,
  **whenever the MAX17048 is not answering** (Tests #1 and #2, all rows). Under charge the
  terminal voltage is elevated (percentages read high); under load it sags (percentages read
  low). Treat it as a trend indicator, not state-of-charge truth.
  **When the gauge IS answering, `pct` is its state of charge** (Test #4, whole run). The log
  column itself does not carry the provenance — only the on-air byte does, since CH-08 — so
  each test below states which it got and how that was established.
- `t_min` restarts at 0 on every boot (`B,<boot_id>` marker). `battlog_plot.py` stitches
  segments assuming one sample period between them — **inter-segment gaps on the stitched
  chart are NOT real elapsed time** (off-power time between boots is unrecorded). Only
  within-segment time is real.
- Any lifetime extrapolation from a partial discharge is naive (LiPo discharge is non-linear,
  steepest near the top and bottom of the curve). Endurance claims need the discharge run
  deep before extrapolating.

---

> **Companion file: [`POWER-CHANGELOG.md`](POWER-CHANGELOG.md)** — this document is the raw
> experimental record (setups, captures, per-run analysis). The changelog is the causal ledger
> built on top of it: what was changed, why, and what it did to battery life, written for the
> thesis. A new bench result belongs in BOTH — the numbers here, the attribution there.

## Test protocol — TWO tests per firmware build

**Standing decision (2026-08-31, user).** Each firmware build gets exactly **two** bench tests,
no more. They are chosen to bracket the two situations the band actually has to survive:

| # | Test | Setup | Mimics |
|---|---|---|---|
| **1** | **Daily life** | **STANDBY**, solar panel connected, ~1.7–2 h/day in the sun, the remaining ~22 h dark | The band being worn and not needed — the overwhelming majority of its service life |
| **2** | **Catastrophe** | **SOS / ACTIVE**, dark, battery only, no harvest | An entombment, where the wearer gets no light and the ≥96 h target applies |

Consequences for how results are read and written up:

- **A build's power story is a PAIR of numbers**, not a sequence of runs — one daily-life
  result and one catastrophe result. Compare builds pair-to-pair. A build with only one of
  the two is incompletely characterised, and the missing half must be stated as missing.
- **Test 1 is its own control.** Each day is ~1.7–2 h lit and ~22 h dark on the same cell and
  build, so the dark-phase slope gives the STANDBY load and the lit-phase slope gives
  harvest − load. That is the only place a dark-STANDBY baseline comes from; there is no
  separate dark-only STANDBY run.
- **There is no third run to fall back on.** Anything a pair cannot answer — a from-full
  endurance figure, an isolated single-change attribution — has to be derived from these two
  or stated as unmeasured. Do not write up a number as if a third run will arrive to confirm it.

**Generations.** Tests are grouped into firmware **generations** — one iteration of the power
work, characterised by its daily-life and catastrophe results. This is the unit the thesis
compares:

| Generation | Daily life (STANDBY + solar) | Catastrophe (SOS, dark) |
|---|---|---|
| **Gen 1 — pre-optimisation baseline** | Test #1 — 0.85 %/h decline phase | Test #2 — **2.60 %/h, missed the ≥96 h target ~2.5×** |
| **Gen 2 — M5 round 2** (`3dbe811`) | Test #3 — **ENDED after 21.7 h, INVALID SETUP: 0.84 %/h with the harvester connected → 0.43 %/h ≈ 1.1 mA after it was disconnected mid-run (gauge SOC, least squares) — the harvester path confirmed as a ≈1 mA parasitic; the remaining 1.1 mA is still ~4× the firmware's STANDBY budget with the gauge-breakout LED in line.** Not a STANDBY figure — the daily-life column stays EMPTY until a re-armed run with both parasitics removed replaces this one | Test #4 — **0.455 %/h (gauge SOC), ≈1.1 mA, 90 → 58 % in 70.3 h — inside the ≤2.6 mA budget, ≥96 h met by projection** *(measured with the gauge breakout's power LED lit — the firmware's share is lower; see the Test #3 intervention note)* |
| **Gen 3 — final prototype** (`1b2127e`, soldered protoboard, gauge LED removed) | Test #5 — **ENDED 2026-10-07 07:44** (pulled 07:52), STANDBY + solar, 2 h/day outdoors: 98 → 74 % in 6.9 days, analysis pending | Test #6 — **ARMING 2026-10-07**: SOS, dark, unworn, harvester connected (panel dark), from full |

**Gen 2 stays catastrophe-only.** Its daily-life half (Test #3) was invalid, and the build has
since changed (CH-15 … CH-19), so no re-run on `3dbe811` follows. The "re-armed Test #3" planned
in its intervention note is superseded by the Gen 3 pair on the final hardware.

Gen 1 is the **baseline generation**: the band's power behaviour before the M5 round-2 work,
measured once in each of the two situations. That is a legitimate and complete framing for a
before/after comparison, and it is how the thesis should present it — Gen 1 versus Gen 2, two
numbers each.

> **Provenance, for this file and the appendix — not a headline.** Gen 1's two runs came from
> two builds in the same pre-M5 lineage: Test #1 on `a52138a`, Test #2 on `0952024`. **Do not
> write that they shared a firmware build.** Presenting them as one baseline generation is
> fine; asserting a common build is a false statement about experimental provenance that the
> repository's own history contradicts, and it is unnecessary — "baseline generation" carries
> the same narrative weight without the claim.
>
> It also matters technically, because the delta lands in each test's own domain: `a52138a` →
> `0952024` cut the wake sniff 8 % → 4 % (**STANDBY-only**, so it bears on Test #1) and made
> RED dark plus relaxed the loop poll 5 → 20 ms (**ACTIVE**, so it bears on Test #2). Test #1's
> STANDBY figure would therefore be credited to a build that would have done *better* —
> understating the baseline and shrinking the apparent Gen 1 → Gen 2 improvement. The honest
> version flatters the result more than the tidy one.
>
> Gen 2 is a single build (`3dbe811`) across both tests, so from here on generations really are
> build-uniform and this caveat does not recur.

---

## Firmware identification — STANDING RULE

**Every battery/power number recorded anywhere (this file, Notion, the thesis) must name the
firmware build that produced it.** Power results are only comparable against the build they
ran on: the same physical band can differ by a factor in average draw purely from HR cadence,
wake-sniff duty, LED/buzzer choice and loop poll. Numbers without a build attached cannot be
used to show improvement over time — which is the whole point of keeping this log.

Record for every test:

| Field | How to get it |
|---|---|
| **Commit** | short SHA of the firmware source actually flashed (`git rev-parse --short HEAD` at flash time) |
| **Branch** | branch name at flash time |
| **PlatformIO env** | the `-e` used for the upload — this selects the feedback actuator and is power-relevant |
| **Feedback actuator** | read back from the board's serial `?` (`feedback=` field) — authoritative over intent |
| **App version** | `BuildInfo.stage`/`version` if the phone drove the run |

> ⚠️ **The build must be committed before the run**, or the result is not reproducible from
> version control. Test #1 was captured from an uncommitted working tree and had to be
> identified forensically after the fact (by matching serial `?` fields against source) — the
> attribution below is now solid, but don't repeat that.

Up to `3dbe811` the board does **not** self-report a firmware version; `?` exposes only
behavioural fields (`feedback=`, `battlog_t=`, `battlog_period=`, `max17048=`, …). Attribution for
those builds therefore relies on the flash log plus those fields.

**Partially addressed 2026-08-31:** `?` now reports `battlog_period=` (the real
`BATT_LOG_PERIOD_MS`), so a capture's cadence can be read off the board instead of inferred.
This closes a genuine trap — `battlog_t=` is minutes *since boot*, not the period, and was
misread as cadence evidence for Test #1. The **git-SHA build stamp** in `?` and in the
`/battlog` boot marker followed as CH-15 (below).

**Build stamp — CH-15 (not on any flashed build before it):** `?` prints `build=<sha>[-dirty]`
and `env=<PlatformIO env>`, and each boot marker becomes `B,<boot_id>,<build>,<period_min>`, so a
dump from a stamped build names its commit and cadence itself, and the `?` block that
`battlog_pull.py` saves with it names the env and the actuator (`feedback=`). The marker alone
does not name the env. `battlog_plot.py` reads the period from the marker.
`-dirty` means `src/`/`platformio.ini` differed from the commit at build time — such a build
cannot be attributed and must not be used for a run. Boards still on `3dbe811` or older report
neither field.

### Build comparison — power-relevant configuration by build

The columns are the settings that actually move average current. Use this to read any result
in the table above it.

| Build | Date | HR in ACTIVE | ACTIVE mesh scan | STANDBY wake sniff | ACTIVE loop poll | MAX30102 RED LED | DC/DC | ACTIVE feedback | `/battlog` |
|---|---|---|---|---|---|---|---|---|---|
| `982fa9c` | 2026-07-30 | **continuous** | 100/50 ms (~50 %) | 2000 ms / 160 ms (~8 %) | 5 ms | on (`0x24`) | LDO | dev-LED steady dim (~4 % PWM) | none |
| `03f39f2` | 2026-08-01 | 10 s window / 60 s | 100/50 ms (~50 %) | 2000 ms / 160 ms (~8 %) | 5 ms | on (`0x24`) | LDO | env-dependent | none |
| `a52138a` | 2026-08-30 | 10 s window / 60 s | 100/50 ms (~50 %) | 2000 ms / 160 ms (~8 %) | 5 ms | on (`0x24`) | LDO | active buzzer (silent in ACTIVE) | 5 min |
| `10e219f` (merge) — **Test #2** | 2026-08-30 | 10 s window / 60 s | 100/50 ms (~50 %) | **4000 ms / 160 ms (~4 %)** | **20 ms idle** | **dark (`0x00`)** | LDO | env-dependent | 5 min |
| `3dbe811` — **M5 round 2, Test #4** | 2026-08-31 | **10 s window / 600 s** | **2000/200 ms (~10 %) ENGAGED, 4000/200 ms (~5 %) BEACON** | 4000 ms / 160 ms (~4 %) | 20 ms idle | dark (`0x00`) | **REG0+REG1 enabled** | env-dependent | **10 min** |

TX power is +8 dBm in every state on every build up to `3dbe811`, so it is not a variable in any test
above. CH-16 (D1) is the first build where it differs: STANDBY +5 dBm, ACTIVE/INJECT +8. Adv intervals
were identical (STANDBY 3000–3200 ms, fast 100–150 ms) **through the merge build**; the M5 round-2
build adds the BEACON tier, which takes ACTIVE advertising to 400–500 ms after 10 quiet minutes
(with a 4.5 s fast burst every 30 s to keep the wake flood guaranteed). **Any result from that
build is therefore not comparable to Test #2 on advertising either.**

> **The M5 round-2 build was first bench-measured by Test #4 (pulled 2026-09-03): ≈1.1 mA
> average in continuous SOS, 0.455 %/h of gauge SOC, 90 → 58 % over 70.3 h — against Test #2's
> ≈6.5 mA / 2.60 %/h on the merge build.** That is a 5.7× reduction in %/h (4.6× in mV/h, the
> gauge-independent comparison) and puts the build inside the ≤2.6 mA budget for the ≥96 h
> target with ~2.3× margin. The five changes (HR 60→600 s, ACTIVE scan 50 %→10/5 %, DC/DC on,
> tiered SOS, gauge-retry backoff) were measured **as a bundle** — the run cannot apportion the
> gain between them. `dcdc=0/0` was read back both at arming and at the pull, so the run did
> measure the DC/DC configuration; the ENGAGED → BEACON transition could *not* be verified from
> the capture (see Test #4). The daily-life half (Test #3) is still unmeasured on this build.

**The merge build was first bench-tested by Test #2 (2026-08-31).** It carries three power
reductions that no earlier result includes — the 4 % wake sniff, the relaxed idle-ACTIVE poll,
and the dark RED LED.

> ⚠️ **The "expect the next SOS run to beat 1.45 %/h" prediction recorded here was WRONG** —
> Test #2 measured 2.60 %/h endpoint (1.85–2.08 %/h in the comparable plateau). The reasoning
> error is instructive and worth keeping: **the 4 % wake sniff is a STANDBY-only path and cannot
> improve an ACTIVE run at all**, so only two of the three reductions applied, and both are
> second-order beside the HR window. A STANDBY run should still beat Test #1; that remains
> untested on this build.

### Currently flashed on the prototype (the build the next test will produce)

| Field | Value |
|---|---|
| **Commit** | `1b2127e` — USB plug/unplug chime + dev LED latched dark (CH-19), on top of `0d47ebd` (buzzer D30 → D1) and the `b6e781f` hand-off merge (CH-15 … CH-18) |
| **Branch** | `main` (local commit, not yet pushed) |
| **PlatformIO env** | `band_nrf52_active_buzzer` (now also `default_envs`) |
| **Feedback actuator** | `active-buzzer-dc` on D1 / P0.24 — read back from serial `?` |
| **Flashed** | 2026-09-30 10:04, board `SOTE-7449FB`, boot 82 |
| **Verified** | `?` right after the flash: `build=1b2127e` (no `-dirty`), `led=held-low`, `dcdc=0/0`, `tx_dbm=5`, `wake_sniff=160/4000ms`, `battlog_period=10min`, gauge live — full line under Test #5 |

This build is Gen 3: Test #5 (daily life) ran on it 30.09.–07.10., and Test #6 (catastrophe)
07.–12.10. **Both halves of Gen 3 are in.** Earlier builds on this board: `3dbe811` (Tests #3/#4) from 2026-08-31, `b6e781f`
from 2026-09-25, `0d47ebd` from 2026-09-28. The boot marker names the period, so
`battlog_plot.py` needs no `--period`.

**Confirmed: a serial-DFU app flash does NOT erase `/battlog`.** Verified immediately after the
`0952024` flash (2026-08-30) — all pre-flash boot markers and samples were still present (`B,42`…`B,234`, first sample
`0,4527,3328,255,S`). InternalFS lives outside the app region, so endurance data survives
firmware updates. You still can't pull it *during* a run, because USB feeds VDDH from VBUS and
recharges the cell.

> **Bench-testing on USB — the Mac-freeze trigger, now confirmed in practice.** The board was
> found in ACTIVE (`hr=on`, `scanning=1`) while bus-powered before this flash, which is the
> condition AGENT.md warns freezes macOS, and matches the crash during the previous flash
> attempt. The SOS latch persists across reboots, so a band left in SOS boots straight back into
> ACTIVE on the Mac's port. **Drop the board to STANDBY (serial `s`) before flashing or leaving
> it plugged into the Mac**, and confirm `state=STANDBY` in `?` afterwards. This flash was done
> that way and completed cleanly.

### Tests at a glance

| Test | Date | Mode | Result | Firmware | Env / actuator |
|---|---|---|---|---|---|
| Hand-logged A | 31.07.–01.08. | SOS, no light, constant HR | 2.7 %/h → ≈37 h | `982fa9c` *(inferred)* | `band_nrf52` / dev-LED |
| Hand-logged B | 01.08. | SOS, no light, HR 60 s | 1.45 %/h → ≈69 h | `03f39f2` *(inferred)* | unknown |
| **#1** | 29.–30.08. | STANDBY + solar | +2.3 %/h lit, −0.85 %/h dark | `a52138a` | `band_nrf52_active_buzzer` |
| **#2** | 30.–31.08. | SOS/ACTIVE, unworn, dark | **2.60 %/h → ≈38 h — misses ≥96 h by ~2.5×** | `0952024` (= `10e219f`) | `band_nrf52_active_buzzer` |
| #3 | 03.09.–04.09. | STANDBY + solar; harvester disconnected mid-run ≈21:50 | **INVALID SETUP — 95 → 77 % in 21.7 h: 0.84 %/h harvester connected → 0.43 %/h ≈ 1.1 mA disconnected (gauge SOC, lsq); harvester path ≈1 mA confirmed, gauge-breakout LED still in line; no harvest detectable** — not a STANDBY figure; superseded by Test #5 (Gen 3) | `3dbe811` | `band_nrf52_active_buzzer` |
| **#4** | 31.08.–03.09. | SOS/ACTIVE, unworn, dark | **0.455 %/h gauge SOC → ≈1.1 mA; 90 → 58 % in 70.3 h; naive ≈220 h from full — ≥96 h met by projection (not run to depletion)** *(includes the gauge breakout's power LED, unquantified — see Test #3 intervention)* | `3dbe811` | `band_nrf52_active_buzzer` |
| **#5** | 30.09.–07.10. | STANDBY + solar, 2 h/day outdoors — Gen 3 daily life | **98 → 74 % gauge SOC in 165.5 h (6.9 d) on battery: net −3.5 %/day with harvest included; four charging steps (01., 04., 05., 06.10.)** — first pass, the dark/lit split is pending | `1b2127e` | `band_nrf52_active_buzzer` |
| **#6** | 07.–12.10. | SOS/ACTIVE, unworn, dark, harvester connected — Gen 3 catastrophe | **122.5 h in continuous SOS, 84 → 8 % gauge SOC, stopped by the operator (not depleted); ≥ 96 h target MET BY MEASUREMENT, 38 % left at 96 h.** 0.45 %/h in the 80 → 58 % window ≈ 1.1 mA, the same as Test #4 | `1b2127e` | `band_nrf52_active_buzzer` |

---

## Test #6 — Gen 3 catastrophe: SOS/ACTIVE, dark, unworn, final prototype (COMPLETE — pulled 2026-10-12 11:10)

**Status: complete.** USB unplugged 2026-10-07 08:38:07 at 84 %, SOS from the phone within the
next 10 min; USB back in 2026-10-12 11:09:39 at 8 %; pulled 11:10. Results at the end of the
section.

> 🟢 **Headline: the ≥ 96 h SOS target is met by direct measurement.** The band ran **122.5 h in
> continuous SOS** on the cell alone, in the dark, from 84 % to 8 % gauge SOC, and was still
> running when the operator stopped it. **At the 96 h mark it had 38 % left.** Gen 2 (Test #4)
> only met the target by projection.

This is the **catastrophe half of Gen 3**, paired with Test #5 on the same build and hardware. It
tests the thesis's headline target: **≥ 96 h of SOS on battery alone, in the dark.** With the log
erased it can run ≈ 8 days, so **96 h can be measured directly rather than projected** (Test #4
stopped at 70 h and projected).

### Firmware

| Field | Value |
|---|---|
| **Commit** | `1b2127e`, branch `main` — unchanged since Test #5 |
| **Env** | `band_nrf52_active_buzzer` |
| **Feedback actuator** | `active-buzzer-dc` on D1 / P0.24, read back from `?` |
| **Board** | `SOTE-7449FB`, boot 82 (no reboot since the 2026-09-30 flash) |

**SOS-relevant firmware difference from Gen 2 (`3dbe811`): ≈ none.** The only ACTIVE-path change is
CH-17 (the HR window may run to 15 s while confirming a sub-30 BPM pulse). On an unworn band no beat
ever starts a candidate, so that costs ≈ 0. CH-16 is STANDBY-only, and CH-15 and CH-19 are ≈ 0.
**So any Test #4 → Test #6 change is hardware:** the gauge-breakout LED is gone (it was lit
through all of Test #4, an estimated 0.9–1.9 mA), and the harvester is now connected.

### Setup decisions (operator, 2026-10-07)

- **From full.** Charge until the gauge settles; "full" on this charger and gauge reads ≈ 95–98 %.
- **Harvester connected, panel fully dark.** This is the same hardware as Test #5, so the Gen 3
  pair is one configuration: the final prototype as worn under rubble. Any harvester-path leak
  counts against SOS life. The ≈ 1 mA leak from Test #3 was never located, but Test #5's dark
  slopes suggest it is much smaller now. Test #4 ran with no harvester, so state that difference
  with the comparison.
- **Log erased** (operator's explicit choice), so the run gets the full ≈ 204 h of log capacity.
  Test #5 was pulled first, and a pre-erase safety capture was taken at 08:07
  (`Soteria-Battlog_2026-10-07_0807_pre-erase.txt`: the full log plus two on-USB rows).
  `x` was sent once at **08:07:46**, and `d` then showed a single fresh row, `0,4518,3332,76,S`.
  The erase writes no boot marker, so this run's log has none unless the band reboots. The build
  comes from the `?` at arming and at the pull, and `battlog_period=10min` from the same lines.
  **Data is safe until ≈ 15.10. 20:50** (two 12 288 B files ≈ 1 228 rows ≈ 204 h after the
  erase). **Pull by 15.10. morning.**

### Protocol

- **Unworn**, so the full 10 s HR window opens every 600 s with no early exit. That is the worst
  case, as in Tests #2 and #4.
- **Dark:** band and panel in a closed box or drawer for the whole run.
- **SOS from the phone right after the unplug** (Find mode, hold the SOS dome 3 s). Confirm the
  band shows SOS in the app, **then close the app.** Any GATT contact re-arms the ENGAGED tier
  for another 10 min. The intended run is ENGAGED for 10 min, then BEACON.
- **No USB until the pull.** USB recharges the cell and ends the run. To end it, **reset the
  band to STANDBY from the phone first** (Inject mode, confirmed RESET), **then** plug USB in.
  ACTIVE while bus-powered is the macOS-freeze trigger, and the SOS latch survives reboots. The
  run ends at the last `A` row; the `S` rows after it are discarded. Plug in through the hub,
  never the Mac's own USB-C port (the battery back-drive blocks it).

### Arming checklist

1. ✅ Test #5 pulled (07:52) and the pre-erase safety capture saved (08:07).
2. ✅ `/battlog` erased 08:07:46 (operator's choice), fresh `t=0` row confirmed.
3. ✅ `?` 08:07: `build=1b2127e`, STANDBY, `led=held-low`, gauge live (75.69 %, 4.070 V, on USB),
   `battlog_period=10min`.
4. ❌ **Not charged to full.** USB came out after 30 min of charging, at **84 %** (the log's
   on-USB rows read 76 → 79 → 82 → 84 %). So the run starts at 84 %, not ≈ 95 %.
5. ✅ Last `?` before the unplug, 08:33:20 (Mac watcher): STANDBY, 83.35 %, 4.101 V.
6. ✅ **USB unplugged 2026-10-07 08:38:06.978** (Mac `usbpowerd`: device terminated). Run start.
7. ✅ **SOS** between the unplug and the next sample (≈ 08:48): every row from t=40 on is `A`.
   Whether the app was then closed was not reported.
8. ✅ Dark box, harvester connected (operator; not instrumented).
9. ⚠️ **Pulled 2026-10-12 11:10, but the band was NOT reset to STANDBY first.** USB went in at
   11:09:39 with the band still in SOS, and the pull's `?` read `state=ACTIVE` while bus-powered
   (the macOS-freeze condition; no freeze happened). After the dump was safely captured, serial `s`
   at 11:10:40 put it in STANDBY (`persisted SOS state = STANDBY`, confirmed by `?`).

### Results — pulled 2026-10-12 11:10

**Data (all in `01_Band_nRF52/FieldLogs/`):**

| File | What it is |
|---|---|
| `Soteria-Battlog_2026-10-12_1110.txt` | Raw capture from `battlog_pull.py`: the pull's `?` line plus the full `d` dump (733 rows since the 07.10. erase, no boot marker) |
| `Soteria-Battlog_2026-10-12_1110.csv` / `.png` | `battlog_plot.py` output (one unmarked segment, period 10 min from the status line) |
| `Soteria-Battlog_2026-10-12_1110_test6.csv` | The run with clock-corrected wall time: `timestamp_cest`, `h_in_sos_on_battery`, `on_usb=1` on the four rows before the unplug |
| `Soteria-Battlog_2026-10-12_1110_test6.png` | Chart: gauge SOC and VDDH against hours in SOS, the 96 h mark, Test #4 in grey for comparison |

**Serial `?` at the pull (2026-10-12 11:10, on USB, before the `s`):**

```text
[status] SOTE-7449FB build=1b2127e env=band_nrf52_active_buzzer state=ACTIVE id=7449FB addr_type=random-static boot=82 seq=30155 identity=empty(v1) hr=on bpm=64 hr_mode=resting hr_contact=- scanning=1 wake_sniff=160/4000ms hr_age_s=109 sos_tier=ENGAGED tx_dbm=8 dcdc=0/0 battery=8% voltage=3.678V raw_soc=7.96% raw_soc_hex=0x07F7 max17048=0x0012 battery_age_ms=45331 battery_failures=0 vddh=4531mV vdd=3336mV battlog_t=7330min battlog_period=10min hr_i2c_failures=0 hr_last=-@00:0/0/e0 hr_strikes=0 hr_sample_failures=0 i2c_timeouts=0 feedback=active-buzzer-dc pin=D1 output=off test_tone=idle led=held-low usb=present usb_chimes=6 usb_marker_ms=659 reset_reason=0x4
```

Firmware read back: `build=1b2127e` (no `-dirty`), `dcdc=0/0`, `tx_dbm=8` in ACTIVE,
`battlog_period=10min`, `boot=82`. **No reboot during the run**, so it is one unbroken segment.
The gauge answered throughout: `battery_failures=0`, and no row reads 255. Its last on-battery
sample was at 11:09:28, 11 s before the plug-in: **7.96 %, 3.678 V**.

**Capture structure.** 733 rows, t = 0 … 7320, no gaps:

| Rows | What they are |
|---|---|
| t = 0 … 30 (4 rows) | On USB after the erase, STANDBY, charging 76 → 84 %. **Discarded.** |
| **t = 40 … 7320 (729 rows)** | **The run: all `A`, all on the cell.** No SOC rise anywhere after the unplug, so no charge reached the cell during the run. VDD 3315–3385 mV (HV wiring check passes). |

**Time base.** The log's `t` counts 10-min ticks of the band's own clock from the erase (07.10.
08:07:46). **That clock ran 59 min slow over the run (0.81 %).** Measured after the pull by
polling `?` until `battlog_t` ticked 7330 → 7340: t=7330 was logged at ≈ 11:17:10, so t=7320 was
≈ 11:07:10, where a true clock gives 10:07:46. Test #5 (STANDBY, 165 h) showed no such lag (≤ 8
min), so it is ACTIVE-specific. The log cannot tell whether the lag is a uniform 0.81 % drift
or a stall of ≈ 1 h somewhere. The 09.10. episode, when the phone lost the band's data and a
plug-in gave no chime, is a candidate for a stall. **Durations below therefore come from the
Mac's clock** (unplug and plug-in), which is exact. Timestamps in `_test6.csv` and the chart's x
axis are corrected linearly between the erase and t=7320, so any single point is off by at most
≈ 1 h. Earlier ACTIVE runs (Tests #2 and #4) took their hours from `t`; if they had the same lag,
their durations are understated by ≈ 0.8 %, too small to change any conclusion.

**Headline numbers:**

| Measure | Value |
|---|---|
| Duration in SOS on the cell | **122.5 h (5.1 days)**, 07.10. 08:38:07 → 12.10. 11:09:39 (Mac clock) — **stopped by the operator, not by depletion** |
| Battery (**MAX17048 gauge SOC**) | **84 % → 8 %** (7.96 % at 11:09:28) |
| VDDH (1-h median) | 4077 → 3714 mV |
| **At 96 h** | **38 % left** (VDDH ≈ 3811 mV) — **≥ 96 h target met by measurement** |
| Drain, whole run | endpoint **0.62 %/h**, least-squares 0.58 %/h · 2.9 mV/h |
| **Drain, 80 → 58 % (region-matched to Test #4)** | **0.448 %/h in 49.1 h — Test #4: 0.441 %/h in 49.8 h** (1.02×) |
| Implied average current, 80 → 58 % | **≈ 1.1 mA** (0.448 %/h of 250 mAh), the same as Test #4 |
| From full | not measured. Starting higher can only add time, so **≥ 122.5 h from full** is a lower bound |

**SOC milestones (hours in SOS):** 80 % at 13.8 h · 70 % at 37.5 h · 60 % at 56.8 h · 50 % at
79.0 h · 40 % at 92.6 h · 30 % at 103.7 h · 20 % at 111.1 h · 10 % at 120.0 h.

**Per day** (24 h blocks from the unplug; the gauge logs integer SOC, so a single day is coarse):

| Day | Hours | SOC | %/h | mV/h (VDDH) |
|---|---|---|---|---|
| 0 | 0–24 | 84 → 78 | 0.20 | 1.2 |
| 1 | 24–48 | 78 → 64 | 0.62 | 5.1 |
| 2 | 48–72 | 63 → 55 | 0.36 | 1.8 |
| 3 | 72–96 | 54 → 38 | 0.70 | 2.5 |
| 4 | 96–120 | 38 → 10 | 1.23 | 3.9 |
| 5 | 120–122.5 | 10 → 8 | — | — |

**The %/h rate is not constant, but the firmware load is.** Nothing in ACTIVE changes after the
10-min ENGAGED → BEACON switch, and SOS suppresses the low-battery beeps below 12 %. Two regions
stand out:

- **84 → 80 % is slow in both SOS runs:** Test #6 0.29 %/h, Test #4 0.22 %/h, against ≈ 0.45 %/h
  below 80 %. It recurs in a second independent run at the same SOC, so it belongs to that region
  of the cell/gauge curve. It is not an event, which answers the open question in Test #4's
  results ("cause unknown, check 01.09. ≈ 09:30").
- **Below ≈ 40 % the gauge falls 2–3× faster** (1.23 %/h on day 4). VDDH steepens less (3.9 mV/h,
  against 5.1 on day 1). The likeliest cause is the MAX17048's generic ModelGauge curve
  misjudging this cell's knee, but only a coulomb count could settle it. **So the whole-run
  0.62 %/h is NOT converted to mA** (it would read ≈ 1.55 mA). The current is quoted from the
  80 → 58 % window, the only one both SOS runs cover.

**Gen 3 vs Gen 2 — the hardware delta nets to ≈ 0 in SOS.** The firmware's ACTIVE path is
unchanged since `3dbe811` (CH-17 ≈ 0 unworn). Between the two runs, the gauge-breakout LED came
out (estimated 0.9–1.9 mA in Test #4) and the harvester went in (≈ 1 mA path in Test #3). Yet the
80 → 58 % window drains at the same rate: 0.448 vs 0.441 %/h by SOC. By VDDH, 4060 → 3910 mV took
43.5 h against Test #4's 39.0 h, so Test #6 is 10 % *slower*. **Equal within the method's ≈ ±10 %.**
Either the LED drew far less than estimated, or the harvester path replaced it almost exactly.
The pair cannot separate the two; the two-minute series-current check (meter in series with the
cell, dark: everything connected, then harvester unplugged) would. **The Test #4 caveat that "the
firmware's share is lower by the LED's current" is not borne out:** removing the LED did not
lower the SOS rate.

**Against the earlier generations (catastrophe half):**

| Gen | Test | Build | Hardware | Result |
|---|---|---|---|---|
| 1 | #2 | `0952024` | breadboard, gauge dead (SAADC %) | 2.60 %/h, 78 → 32 % in 17.75 h; ≈ 38 h naive from full: **target missed ~2.5×** |
| 2 | #4 | `3dbe811` | gauge LED lit, no harvester | 0.455 %/h, 90 → 58 % in 70.3 h; **target met by projection** |
| 3 | **#6** | `1b2127e` | soldered protoboard, LED out, harvester in | **122.5 h measured, 84 → 8 %, 38 % left at 96 h; target met by measurement** |

**Anomalies:**

- **Last row, t=7320 (≈ 11:07, 2.5 min before the plug-in):** VDDH 3678 mV, 46 mV below the
  row before. The band was being handled. The pull's `?` shows `sos_tier=ENGAGED`, so the phone
  made GATT contact within the previous 10 min. It also shows `bpm=64 hr_age_s=109`: an HR window
  completed a **64 BPM** reading at ≈ 11:08:24 with skin contact, presumably the operator's hand.
  If so, that is the first plausible-rate BPM ever logged on this protoboard (the only earlier
  one, 30 BPM, was likely half-rate). Unverified: ask the operator what touched the sensor.
- **t=7250 (≈ 121 h):** a single-sample +60 mV VDDH spike with the gauge flat. A measurement
  artifact, like Test #5's 06.10. dip.
- **`usb_chimes=6` since boot 82:** the 30.09. unplug, the 07.10. plug-in and unplug, today's
  plug-in, and two more edges. They fit the 09.10. episode (Mac power events 12:39/12:43/12:44,
  nothing enumerated). The log shows no charge entering the cell then (t ≈ 3150, flat at 62 %,
  VDDH ± 10 mV). **The run was not disturbed, and the band logged `A` rows straight through
  09.10.** So the phone's lost data was not the band going silent, unless a stall (see Time
  base) falls inside that episode.

**Caveats to carry into the thesis:** started at 84 %, not full (lower bound for a full cell);
stopped at 8 %, not depleted; unworn per the plan (the worst case for HR duty), and no reboot
erased the counters, but `hr_age_s` at the pull reflects the end-of-run handling, not the run;
dark per plan, not instrumented; whether the app was closed after the SOS (ENGAGED re-arms) was
not reported, though a re-armed ENGAGED tier would only make the result conservative; the
percent comes from the gauge's generic model, not one fitted to this cell, so mA figures come only
from the mid window.

---

## Test #5 — Gen 3 daily life: STANDBY + solar, 2 h/day outdoors, final prototype (ENDED 2026-10-07, pulled 07:52)

**Status: ended and pulled.** USB went back in on 2026-10-07 between the last on-battery sample
(07:44) and the pull (07:52); see *Results* below. The run ran from 2026-09-30 10:10:48 CEST,
the USB unplug (armed 10:04). The time comes
from a watcher on the Mac that logged when the band's serial port disappeared. **Pull by
2026-10-07 ≈ 10:00.**
The band is in STANDBY with the firmware verified on `?`. `/battlog` was NOT erased (convention:
never `x` without an explicit instruction). It holds 1.6 KB of bench boots since 2026-09-25, and
the run's segment is the one under the `B,82,1b2127e,10` marker. Rows before the unplug are on
USB and are discarded at analysis. **Pull within 7 days of the unplug.** The first run samples
start dropping ≈ 7.7 days after it (1.6 KB pre-existing + ≈ 2.9 KB/day against the 12 288 B
rotation, which keeps only one old file).

This is the **daily-life half of Gen 3**, the final prototype generation. Test #6 (catastrophe:
SOS, dark, battery only) follows on the same build. It is the "re-armed Test #3" on the final
hardware. Because the build changed, it is a new pair rather than Gen 2's missing half.

### Firmware — committed and flashed (`1b2127e`, 2026-09-30 10:04)

| Field | Value |
|---|---|
| **Commit** | `1b2127e` (committed before the flash; `build=` shows no `-dirty`) |
| **Branch** | `main` |
| **PlatformIO env** | `band_nrf52_active_buzzer` |
| **Feedback actuator** | `active-buzzer-dc pin=D1` (P0.24), read back from `?` |
| **Board LED** | `led=held-low`: P0.15 latched LOW by every audible build since this commit (CH-19) |
| **Power config read back** | `dcdc=0/0`, `tx_dbm=5` (STANDBY, CH-16), `wake_sniff=160/4000ms`, `battlog_period=10min` |
| **Build check** | all five envs build; harness 28/28; all eleven C++ host tests PASS |

**What differs from Gen 2 (`3dbe811`) in STANDBY:** only CH-16, STANDBY TX +8 → +5 dBm
(≈ −2 µA, below the method's resolution). CH-15 is instrumentation, CH-17 is ACTIVE-only, CH-18
is a different env and CH-19 is ≈ 0 on battery. So the dark slope prices the
same STANDBY firmware Test #3 was meant to measure, on hardware with one parasitic fewer.

### Hardware — what changed since Test #3

- **Soldered protoboard** (2026-09-28): AYWHP Pro Micro nRF52840, active buzzer through a 2N7000
  gate on pad 024 / P0.24 (D1), MAX30102 + MAX17048 on the shared I²C bus (SDA pad 017, SCL
  pad 020). The MAX30102 stays in shutdown throughout STANDBY.
- **MAX17048 breakout power LED: disconnected 2026-09-29** — parasitic (1) from Test #3 is gone.
- ⚠️ **Harvester path: the ≈ 1 mA leak Test #3 isolated was never located.** The harvester's BAT
  output sits in parallel with the cell via the gauge breakout's second JST socket. If the leak is
  still there, the dark slope measures it too and the run is again not a firmware STANDBY figure.
  The decisive check takes two minutes: a meter in series with the cell, dark, STANDBY, first
  with everything connected, then with the harvester unplugged. Expect ≈ 0.25–0.3 mA with no
  parasitic. **Not done at arming.**
- **Battery → VBUS back-drive (found 2026-09-29):** with USB out, VBUS sits at a stiff ≈ 1.8 V
  (20 kΩ only pulls it to 1.6 V). The path is unknown, and it may also be a standing drain on the
  cell. It does not trip VBUSDETECT.
- The board's bright blue light is not the firmware LED. It behaves as the charger's
  VBUS-powered indicator (2026-09-29 observation) and is dark on battery.
- **Cell:** GEB 501630, marked 250 mAh. It started this run charger-full. The gauge reads ≈ 95–98 %
  there on its generic ModelGauge model (see the 2026-09-30 note: 4.17 V rested = ≈ 95 %). `?` at
  arming: 97.66 % at 4.171 V on USB.
- **Solar:** flat, stiff panel into the BQ25570 harvester.

### Protocol

- **STANDBY for the whole run.** No SOS, no Inject, no Find Me pings. Passive viewing in the app
  is fine; GATT actions are not.
- **2 h/day outdoors, the rest dark.** "Dark" means indoors away from windows (the protocol treats
  indoor light as zero, but a sunny windowsill is not zero). A drawer or box is cleanest.
- **Never plug USB in during the run.** It recharges the cell through VBUS and ends the run. The
  pull at the end is the only USB connection.
- Record per day: the exact outdoor window, placement (direct sun or shade), the panel's tilt and
  compass orientation, the sky, and if possible the temperature. Silicon loses ≈ 0.3–0.45 %/°C
  above 25 °C. Don't leave the cell on a dark surface in direct sun.
- **Irradiance:** measure, don't assume. Use DWD CDC 10-minute solar `GS_10` (J/cm² per 10 min,
  × 16.67 → mean W/m²) from Berlin-Dahlem (00403) or Tempelhof (00433), with Potsdam (03987) as
  the fallback, matched to each outdoor window. Report harvest as **mWh per kWh/m² incident**.
  Protocol Test B is ≈ 1.7 h/day at ≈ 80 W/m²; state which sky each day actually had.

### Analysis plan

Per day: the **dark-phase slope** is STANDBY load alone, the **lit-phase slope** is harvest − load,
and **harvest = lit + |dark|**. At 10-min cadence a 2 h window gives ≈ 12 samples. Quote %/h
(gauge SOC) with its start and end percentages, and mV/h (VDDH) as the gauge-independent check.
Day 1 caveat: the cell starts full, so the BQ25570's battery-overvoltage limit (set on the
breakout, value unknown) may clip the first day's harvest. Judge harvest on days 2+.

### Arming checklist

1. ✅ `/battlog` kept. Nothing in it needs saving first; the run is identified by its boot marker.
2. ✅ **STANDBY** (`state=STANDBY` on `?`).
3. ✅ **Committed and flashed** `1b2127e`, 2026-09-30 10:04, `-e band_nrf52_active_buzzer`.
4. ✅ **`?` verified** — full line below.
5. ☐ *(recommended, before going out)* Series current, dark, STANDBY: everything connected →
   harvester unplugged. This decides whether the dark slope is a firmware figure.
6. ✅ **USB unplugged 2026-09-30 10:10:48** (Mac watcher) — the run start. Two beeps expected
   (the USB-chime retest): ✅ **heard** (operator, confirmed 07.10.).
7. ☐ Read the starting battery % on the phone after unplugging.
8. ☐ Daily log (below), 2 h outdoors per day.
9. ✅ **Pulled 2026-10-07 07:52**, 6.9 days after the unplug, before any rotation loss. **Pull within 7 days:** `python3 01_Band_nRF52/tools/battlog_pull.py` (read-only), then
   `battlog_plot.py`. The pull's USB connection ends the run.

### Serial `?` at arming (2026-09-30 10:04, STANDBY, on USB, right after the flash)

```text
[status] SOTE-7449FB build=1b2127e env=band_nrf52_active_buzzer state=STANDBY id=7449FB addr_type=random-static boot=82 seq=1 identity=empty(v1) hr=off bpm=0 hr_mode=inactive hr_contact=- scanning=1 wake_sniff=160/4000ms hr_age_s=4294967295 sos_tier=- tx_dbm=5 dcdc=0/0 battery=98% voltage=4.171V raw_soc=97.66% raw_soc_hex=0x61A9 max17048=0x0012 battery_age_ms=6325 battery_failures=0 vddh=4263mV vdd=3334mV battlog_t=10min battlog_period=10min hr_i2c_failures=0 hr_last=-@00:0/0/e0 hr_strikes=0 hr_sample_failures=0 i2c_timeouts=0 feedback=active-buzzer-dc pin=D1 output=off test_tone=idle led=held-low usb=present usb_chimes=0 usb_marker_ms=0 reset_reason=0x4
```

`reset_reason=0x4` is the software reset at the end of the flash. USB was already present, so
the chime correctly stayed silent. `vddh=4263mV` is VBUS through the board's diode (via the hub),
not the cell.

### Daily log — FILL IN

| Day | Date | Outdoors (from–to) | Placement / tilt / orientation | Sky | Temp | Notes |
|---|---|---|---|---|---|---|
| 0 | 30.09. | | | ⛅ mixed — ≈50 % cloudy / 50 % sunny (operator, reported 13:50) | | USB unplugged 10:10:48 · phone %: ____ |
| 1 | 01.10. | | | | | |
| 2 | 02.10. | | | | | |
| 3 | 03.10. | | | | | |
| 4 | 04.10. | | | | | |
| 5 | 05.10. | | | | | |
| 6 | 06.10. | | | | | |
| 7 | 07.10. | | | | | last on-battery sample 07:44 · USB in, pulled 07:52 |

### Results — first pass (2026-10-07). The full analysis is pending.

**Data (all in `01_Band_nRF52/FieldLogs/`):**

| File | What it is |
|---|---|
| `Soteria-Battlog_2026-10-07_0752.txt` | Raw capture from `battlog_pull.py`: `?` status line plus the full `d` dump (both files, all 17 boot segments since 2026-09-25) |
| `Soteria-Battlog_2026-10-07_0752.csv` / `.png` | `battlog_plot.py` output: every segment stitched together, so pre-test bench boots are included |
| `Soteria-Battlog_2026-10-07_0752_test5.csv` | **The Test #5 segment only** (`B,82,1b2127e,10`), 995 rows with wall-clock `timestamp_cest`. `on_usb=1` marks the t=0 row, taken before the unplug |
| `Soteria-Battlog_2026-10-07_0752_test5.png` | Preview chart: gauge SOC and VDDH against wall-clock time, nights shaded |

**Time base.** Boot 82 = t 0 = **2026-09-30 10:04 CEST, ±1 min**. The arming `?` at 10:04:01
already read `battlog_t=10min`, the next sample due, so t=0 had just been written. The pull
agrees: the last sample, t=9940, falls at 07:44, and the `?` at 07:52 reads `battlog_t=9950min`.
The segment is complete: t = 0 … 9940 with no gaps (995 rows), all `S`, the gauge live
throughout (no 255 rows, `battery_failures=0`). There was **no reboot all week** (boot 82
throughout, no new marker), so the run is one segment. VDD held 3317–3375 mV.

**Serial `?` at the pull (2026-10-07 07:52, on USB):**

```text
[status] SOTE-7449FB build=1b2127e env=band_nrf52_active_buzzer state=STANDBY id=7449FB addr_type=random-static boot=82 seq=1 identity=empty(v1) hr=off bpm=0 hr_mode=inactive hr_contact=- scanning=1 wake_sniff=160/4000ms hr_age_s=4294967295 sos_tier=- tx_dbm=5 dcdc=0/0 battery=74% voltage=3.977V raw_soc=73.72% raw_soc_hex=0x49BA max17048=0x0012 battery_age_ms=23558 battery_failures=0 vddh=4515mV vdd=3337mV battlog_t=9950min battlog_period=10min hr_i2c_failures=0 hr_last=-@00:0/0/e0 hr_strikes=0 hr_sample_failures=0 i2c_timeouts=0 feedback=active-buzzer-dc pin=D1 output=off test_tone=idle led=held-low usb=present usb_chimes=2 usb_marker_ms=388 reset_reason=0x4
```

`usb_chimes=2`: the firmware detected and chimed both the unplug (30.09.) and the replug for the
pull (07.10.) without rebooting. The operator heard them (confirmed 07.10.): **the USB-chime retest passes on the soldered protoboard**, so the deferred `/usb` commit fixed the one-beep bug. `led=held-low`
after a week: the LED lock held.

**Headline, first pass:** on battery, t=10 → t=9940 (30.09. 10:14 → 07.10. 07:44, 165.5 h), the
gauge went **98 % → 74 %** and VDDH **4212 → 4002 mV**. That is **net −0.145 %/h ≈ −3.5 %/day,
with the solar harvest included**, from the same upper part of the curve as Test #3 (95 → 77 %).
A naive straight line from full would be ≈ 4 weeks at this exposure. That is a derived figure,
not a measured endurance.

**Visible harvest:** four clear SOC steps up, on **01.10. (86 → 91 %, 13:44–15:04), 04.10. (76 → 82 %,
15:14–16:24), 05.10. (78 → 82 %, 12:44–14:14) and 06.10. (76 → 80 %, 12:54–13:44)** (first and
last 1 % tick, CEST), plus a small one on Day 0 (96 → 97 % at 13:04; reported sky 50/50). **Days 2 and 3 (02.10., 03.10.) show no step:**
either no outdoor session or heavy cloud. Ask the operator before attributing it.

**Dark (night) slopes, first pass** (lsq, 20:00 → 07:00, 66 samples per night; gauge SOC is
logged as an integer, so per-night %/h is coarse):

| Night | %/h (gauge) | mV/h (VDDH) | SOC |
|---|---|---|---|
| 30.09.→01.10. | −0.51 | −4.1 | 93 → 88 (relaxation from full included) |
| 01.→02.10. | −0.34 | −2.8 | 89 → 85 |
| 02.→03.10. | −0.13 | −0.3 | 82 → 81 |
| 03.→04.10. | −0.13 | −1.3 | 80 → 79 |
| 04.→05.10. | −0.18 | −1.6 | 81 → 79 |
| 05.→06.10. | −0.25 | −0.5 | 81 → 78 |
| 06.→07.10. | −0.39 | −3.4 | 78 → 74 |

The spread is wide (0.13–0.39 %/h after the first night). That range sits below Test #3's
0.84 %/h with the harvester connected, so the ≈1 mA harvester-path leak does **not** obviously
show up here. Confirm this in the full analysis before claiming it.

**Anomalies to explain in the analysis:**
- **06.10. 02:04–02:54:** VDDH drops ≈ 70 mV for exactly six samples, then snaps back, while the
  gauge stays flat. It is a measurement artifact, not the cell.
- **Sudden VDDH drops of 40–70 mV** at ≈ 20:00 on 05.10. and ≈ 01:00 on 07.10., after days
  that held a raised voltage following a harvest step. Candidates: temperature (the band moved),
  or the harvester releasing a surface-charge plateau. Check against the operator's notes.

**Still to do:** get the outdoor windows and sky for Days 1–6 from the operator; fetch DWD
`GS_10` irradiance (Berlin-Dahlem 00403 / Tempelhof 00433) for 30.09.–07.10.; fit the lit and
dark slopes per day (harvest = lit + |dark|, in mWh per kWh/m²); write the Gen 3 daily-life
figure into POWER-CHANGELOG CH-19 and the Notion page. (Test #6, the SOS half, ran 07.–12.10.)

---

## Test #2 — SOS/ACTIVE endurance vs the >=96 h target (COMPLETE)

**Status: complete.** Armed 2026-08-30 ~14:05, pulled 2026-08-31 08:04. First direct test of the
thesis's headline power target, and the first bench test of the merged build.

> 🔴 **Headline: the ≥96 h SOS target is MISSED by roughly 2.5×.** 17.75 h of continuous ACTIVE
> took the cell from 78 % to 32 %, a naive **≈38–46 h** from full. The run also did **not** beat
> hand-logged Run B's 1.45 %/h, contradicting the expectation recorded above — see the analysis.

### Firmware

| Field | Value |
|---|---|
| **Commit** | `0952024` — firmware source byte-identical to the merge `10e219f` (intervening commits are docs only, verified with `git diff`) |
| **Branch** | `main` |
| **PlatformIO env** | `band_nrf52_active_buzzer` |
| **Feedback actuator** | `active-buzzer-dc` on D30 / P0.22 — read back from serial `?` |
| **Flashed** | 2026-08-30 13:57, board `SOTE-7449FB` |

**First run on the merged build.** Carries all three reductions absent from every earlier
result: 4 % STANDBY wake sniff, 20 ms idle-ACTIVE poll, dark RED LED. The comparison point is
hand-logged Run B (1.45 %/h → ≈69 h, build `03f39f2`), which is the same HR cadence but none of
the three.

### Setup

- **Cell:** GEB 501630, marked 250 mAh *(still unconfirmed against the listing)*
- **Board:** `SOTE-7449FB`, boot id **158** for the run segment
- **Worn or unworn:** **UNWORN** — proven by the capture, not just assumed: the pull-time status
  shows `hr_age_s=4294967295` (no completed measurement, ever) and `bpm=0` with
  `hr_i2c_failures=0` / `hr_strikes=0`, i.e. a healthy sensor that never detected a beat.
  So HR opened the **full 10 s window every 60 s for the entire 17.75 h with no early exit** —
  the intended worst case, and the conservative basis for a ≥96 h claim.
- **Wall-clock:** ~2026-08-30 14:05 → 2026-08-31 ~08:00 (17.75 h logged)
- **Starting battery %:** 78 % / 4025 mV at the first ACTIVE sample *(the t=0 sample reads
  86 % / 4035 mV in STANDBY and is boot-inflated — excluded, as in Test #1)*
- **Reason stopped:** pulled for analysis; the cell was **not** run to depletion (ended at 32 %)
- **Solar:** *(not recorded — assumed dark/indoor overnight. See the caveat below; this is the
  one setup field the capture cannot prove after the fact.)*

### Log capacity — not a constraint in the end

Erased before the run, giving a clean ~102 h window. The run lasted 17.75 h, so **no rotation
occurred and nothing was lost**: the capture holds all 214 on-cell samples plus one pre-arming
sample and the three USB samples from the pull boot.

### Results

**Files:** `Soteria-Battlog_2026-08-31_0804.txt` / `.csv` / `.png` (5-min cadence, default
`--period`). 218 lines: 214 on-cell samples in boot 158, plus one pre-arming and three USB
samples.

| Measure | Value |
|---|---|
| Duration on the cell | **17.75 h** continuous ACTIVE/SOS |
| Battery | **78 % → 32 %** (46 points) |
| VDDH | **4025 → 3768 mV** (−257 mV) |
| Drain, endpoint | **2.60 %/h** · 14.55 mV/h → naive **38.4 h** from full |
| Drain, least-squares | **2.18 %/h** · 11.94 mV/h → naive **45.9 h** from full |
| Implied average current | **≈6.5 mA** (46 % of 250 mAh over 17.67 h) |
| VDD (regulator) | 3315–3343 mV, flat — **HV wiring check passes** |

**The drain is not linear — quote the shape, not one number.** Per-quartile, the physical
mV/h rate traces the classic LiPo curve (steep top, flat plateau, steep knee):

| Quartile | t (min) | Battery | %/h | mV/h |
|---|---|---|---|---|
| Q1 | 10–270 | 78 → 67 % | 2.54 | **20.77** |
| Q2 | 275–535 | 67 → 59 % | 1.85 | 10.85 |
| Q3 | 540–800 | 59 → 50 % | 2.08 | **6.46** |
| Q4 | 805–1070 | 50 → 32 % | 4.08 | 16.98 |

### What this means

- **The ≥96 h SOS target is missed by roughly 2.5×.** To reach 96 h on a 250 mAh cell the band
  must average **≤2.6 mA**; this build draws **≈6.5 mA** in SOS. That is the headline engineering
  number, and it is a *negative* result worth stating plainly in the thesis.
- **The merge build did NOT beat Run B (1.45 %/h), contrary to the expectation recorded above.**
  That expectation is now falsified for ACTIVE and should be read carefully rather than deleted:
  - Of the three merge optimizations, **only two can affect ACTIVE at all.** The 4 % wake sniff
    is a **STANDBY-only** path — it cannot help an SOS run. That leaves the 20 ms idle poll and
    the dark RED LED, both second-order next to a 10 s HR window every minute.
  - **The comparison is confounded by where each run sat on the discharge curve.** Run B measured
    59 → 51 %, entirely inside the flat plateau where %/h reads *lowest*. Test #2's comparable
    plateau quartiles are Q2 **1.85 %/h** and Q3 **2.08 %/h** — still above Run B, but far closer
    than the 2.60 %/h endpoint figure suggests. **Comparing %/h across different parts of the
    LiPo curve is not valid**, and the earlier hand-logged numbers should carry this caveat too.
  - Remaining unresolved confounds: Run B's env was never recorded (dev-LED vs buzzer), Run B may
    have been **worn** (a valid BPM exits the HR window early, cutting HR duty — this run was
    provably unworn), and the same physical cell has now cycled for a month.
- **HR duty is the obvious next target, and it is where the remaining 2.5× has to come from.**
  The band spent 17.75 h opening a full 10 s optical window every minute and never once detected
  a beat. The staged plan already names it: HR_INT-driven sleep during acquisition, and tiered
  SOS sub-states (beacon vs engaged).
- **Caveat that cannot be closed retroactively:** the light condition was not recorded. If any
  ambient light reached the cell overnight the true drain is *worse* than measured, not better.
  Record it explicitly for Test #3.

---

## Test #3 — daily-life test for `3dbe811`: STANDBY + solar, 1.7 h/day (ENDED 2026-09-04 08:41 after 21.7 h — INVALID SETUP, two parasitics, solar circuit disconnected mid-run ≈21:50; pulled 08:42, results at the end of the section)

**Status: ENDED 2026-09-04 08:41 (USB connected for the pull) — 21.7 h on the cell, 95 → 77 % gauge SOC, pulled 08:42 as `Soteria-Battlog_2026-09-04_0842.*`. Two segments: 0.84 %/h with the harvester connected → 0.43 %/h ≈ 1.1 mA after it was disconnected — the harvester path IS a ≈1 mA parasitic, and the rest is still ~4× the firmware's STANDBY budget with the gauge-breakout LED in line. NEITHER segment is a STANDBY firmware figure; results at the end of this section.** Unplugged 2026-09-03 10:51 at 95 % (phone reading, off USB); armed 10:40.
Band dropped to STANDBY over serial `s` at 10:33 (persisted
SOS latch cleared, `state=STANDBY sos_tier=- hr=off`), firmware re-verified on the same `?`
(`dcdc=0/0`, `battlog_period=10min`, `feedback=active-buzzer-dc pin=D30 output=off`), and the
MAX17048 is answering again (`max17048=0x0012 battery_failures=0 raw_soc=97.18%` at 4.160 V on
USB — see the addendum under Test #4's gauge note). Log erased over serial `x` at 10:40, after the
Test #4 capture had been verified on disk with all 427 samples; `d` read back one fresh on-USB
row (`0,4516,3332,97,S`) that is discarded at analysis like every on-USB row. Unplugged at
10:51; the phone read **95 %** off USB (97 % on USB at arming — the 2-point drop is VBUS going
away, as expected). Log capacity runs out ~204 h after the unplug: **pull by 2026-09-11 evening**
or the earliest samples start dropping. Remaining by hand: the flat panel's tilt/orientation,
the daily exposure windows and sky log, DWD irradiance after the run. This is
the **missing daily-life half of Gen 2**: until it is pulled, Gen 2 is characterised by its
catastrophe result alone.

> ⚠️ **MID-RUN INTERVENTION 2026-09-03 ≈21:50 — the solar harvesting circuit (panel + harvester)
> was DISCONNECTED. The band continues in STANDBY on the cell, with the MAX17048 breakout still
> in line. Read the graph at the pull as TWO segments.** **Time base, corrected at the pull:** the board rebooted at the
> unplug (`B,249`, as in Test #4), so the run's `t` counts from **10:51**, not from the 10:40
> erase: **harvester connected t = 0 → ≈659 min** (10:51 → ≈21:50, ≈10.9 h, daylight; panel
> exposure not recorded); **harvester disconnected from t ≈ 660 min** (the 21:51 sample) onward
> (a dark night first). In the stitched CSV add 20 min: the run starts at t = 20, the disconnect
> is at ≈680. Compare the `vddh_mV` and `pct` slopes of the two
> segments; the exact disconnect minute is the operator's to confirm.
>
> **Why:** at 21:13 the phone read **83 %** — 12 points in 10.4 h from the 95 % start. Same-window
> comparison, first 10.4 h after coming off USB charge, same cell and board: Test #4 in SOS with
> no harvester lost **8 points** (90 → 82, log t = 30 → 654 min); Test #1 in STANDBY + harvester
> on `a52138a` lost **11** (93 → 82, t = 265 → 889, voltage curve). The firmware's STANDBY path
> was reviewed line by line the same evening: wake sniff 160 ms / 4 s, adverts every 3 s at
> +8 dBm, 50 ms loop poll, 10 s advertising restart for the liveness counter, 60 s gauge poll,
> 10-min SAADC sample + flash append, sensor in SHDN (the shutdown write on the 10:33
> transition succeeded: `hr_i2c_failures=0`), buzzer gate LOW, no PWM/GPIOTE, tickless idle via
> `sd_app_evt_wait()`. That prices at **≈0.25 mA ≈ 0.1 %/h** and is a strict subset of ACTIVE —
> nothing in it can exceed the same build's SOS draw. So the loss is external. Confirmed by the
> operator: band shows STBY on the phone, no gauge-estimate triangle, nothing else attached.
>
> **Two parasitic loads identified — both hardware, neither in any earlier record:**
>
> 1. **The MAX17048 breakout carries a green power LED on the cell rail.** Lit continuously in
>    every state: during Test #4, during this run, and during Tests #1/#2 if the breakout was
>    fitted then (its gauge never answered there). A typical breakout LED draws ~0.9 mA (2.2 kΩ)
>    to ~1.9 mA (1 kΩ) at 4 V — several times the entire STANDBY firmware budget and a large
>    share of Test #4's ≈1.1 mA. **Unquantified until metered**: read the resistor marking beside
>    the LED (`102` = 1 kΩ, `222` = 2.2 kΩ) or measure it, then cut it (solder jumper or lift
>    the resistor).
> 2. **The harvester path adds roughly another milliamp while connected** (≈0.4–0.5 %/h): this
>    run lost ~4 points more than Test #4 over the same window, where the firmware alone should
>    have lost 1–2 points *fewer*. Candidates: an indicator LED on the harvester board, a panel
>    with no blocking diode (~8 series cells forward-biased at 4 V leak on the order of a
>    milliamp in the dark), or the harvester's regulated output tied to the band's 3.3 V or VBUS
>    pin (VBUS above ~4.3 V makes the SoftDevice report USB and the core hold the USB peripheral
>    and 32 MHz crystal on). **This is the load the disconnect isolates: if the post-21:50 slope
>    flattens by ~0.4 %/h, the harvester path is the culprit; if it does not, it is exonerated
>    and the gauge LED (or something not yet found) is.** **Outcome at the pull (2026-09-04): it
>    flattened by ≈0.4 %/h (0.84 → 0.43 %/h, 7.2 → 3.5 mV/h) — the harvester path is confirmed; see
>    the results at the end of the section.**
>
> **Consequences for the records:** Test #4's ≈1.1 mA includes parasitic (1) — the firmware's
> SOS share is lower by the LED's current. Test #1's −0.85 %/h dark slope and this run's first
> segment include (2) on top. **Neither is a STANDBY figure yet.** The decisive measurement is
> still a multimeter in series with the cell, dark, STANDBY: everything connected → harvester
> path off → gauge LED off; expect ≈0.3 mA with both parasitics gone. A re-armed Test #3 with
> the parasitics removed REPLACES this run (invalid setup); it is not a third test under the
> two-tests-per-build rule.

This is **Test B** from the [Solar Exposure Test Protocol](https://app.notion.com/p/3cc76d37588a81dba3bbef7b03982b76):
the same daily energy as the direct-sun equivalence test, delivered at a realistic irradiance
instead of in a short bright block. The protocol calls this the honest one and the interesting
result for Ch. 11 — the question is not "can the cell collect energy" but **can the BQ25570
cold-start and hold MPPT at real-world light levels**, because a harvester that only works in
full sun fails in the field even though Test A passed.

**Band in STANDBY** for the whole run (this prices harvest against the standby budget, which is
the claim being tested).

### ⚠️ Read before running: "strong overcast" is NOT the protocol's Test B irradiance

The protocol specifies **~1.7 h/day at ~80 W/m² (~9,000–10,000 lx)** — that is *thin* overcast,
open shade, or a north-facing outdoor surface. **Strong/heavy overcast sits well below that**,
plausibly 20–50 W/m². Two consequences, both of which must be stated with the result:

1. **Energy equivalence is broken.** 1.7 h at ~30 W/m² delivers roughly a third of 1.7 h at
   80 W/m². This run therefore does **not** reproduce an average day — it is a
   *below-average-day* test, not the Test B the protocol defines. (The protocol derived its
   80 W/m² figure for Milan; **this run is in Berlin**, whose annual global irradiation is
   ~20 % lower, so even the "average day" reference is Milan's, not Berlin's.)
2. **It is a stricter cold-start test, which is the point.** If the BQ25570 starts and tracks
   under heavy overcast, the Test B claim follows a fortiori. If it does not, that is a real
   finding about the harvester's floor — but it must be reported as "failed at ~30 W/m²", not
   "failed Test B", or the thesis overstates the failure.

**So: measure the irradiance, do not assume it.** The run is in **Berlin**, so the protocol's
ARPA Lombardia (Milan) series does not apply: use the **DWD Climate Data Center 10-minute solar
observations** (`opendata.dwd.de/climate_environment/CDC/observations_germany/climate/10_minutes/solar/`,
column `GS_10` = global radiation in J/cm² per 10 min; × 16.67 → mean W/m²), station
**Berlin-Dahlem (00403)** or **Berlin-Tempelhof (00433)** — whichever carries `GS_10` for the
window, Potsdam (03987) as the fallback — for the exact test window, and report harvest as
**mWh per kWh/m² incident**. That normalises the result so it can be rescaled to any city or
month with PVGIS (and is what makes a Berlin run comparable to the Milan-derived protocol), and
it is the only way this run becomes comparable to a future thin-overcast run. Do not trust a
phone lux app.

### The run is its own dark-STANDBY control — the reason 10-min cadence was the right call

There is no dark-STANDBY baseline on the merge build (Test #1 was STANDBY + solar on the *old*
build; Test #2 is ACTIVE dark). Without one, a net rate cannot be split into harvest and load.

This run supplies its own: each day is ~1.7 h lit and **~22.3 h dark**, and the band stays in
STANDBY throughout. So, on the same build, same cell, same run:

- **dark-phase slope** = STANDBY load only → the missing merge-build baseline
- **lit-phase slope** = harvest − load
- **harvest** = lit slope + |dark slope|

At the **10-min cadence** a 1.7 h lit window yields **~10 samples** — enough to fit a slope. At
15 min it would have been ~7, which is thin for a noisy short window. The 10-min choice is
what makes the per-day decomposition work; do not raise it further for this test.

### Firmware — committed and flashed (`3dbe811`, 2026-08-31 09:12)

The log-cadence change is committed and on the board. Firmware source is unchanged since that
build (`git diff 3dbe811..HEAD -- 01_Band_nRF52/src 01_Band_nRF52/platformio.ini` is empty,
checked 2026-09-03 10:33), so no re-flash was needed to arm this run:

| Field | Value |
|---|---|
| **Change** | `BATT_LOG_PERIOD_MS` 5 min → **10 min**; serial `?` gains a real `battlog_period=` field |
| **Commit** | committed as part of `2705aea`; `battlog_period=` reached the healthy-gauge status path in `3dbe811`. **Note this is no longer a standalone build** — the flashed firmware now also carries all five M5 round-2 power changes, which change the STANDBY budget this test prices harvest against. Re-derive the dark-phase baseline from *this* run rather than reusing any pre-M5 figure. |
| **Branch** | `main` |
| **PlatformIO env** | `band_nrf52_active_buzzer` (unchanged — keeps the actuator comparable to Tests #1/#2) |
| **Build check** | `pio run -e band_nrf52_active_buzzer` SUCCESS; `TestVectors/test_contract_vectors.py` 17/17 |

No BLE-contract change: the log is InternalFS-only and `?` is a serial diagnostic. **The
power-relevant configuration is NOT the merge build's any more** (that was true when this section
was first drafted): the board carries the five M5 round-2 changes (CH-09 … CH-13). Test #3 pairs
with Test #4 as Gen 2 — same build, same cell, same gauge provenance. Its Gen 1 counterpart is
Test #1, which ran a different build (8 % wake sniff, RED LED lit) and logged SAADC-estimate
percentages, so compare Gen 1 → Gen 2 STANDBY via **mV/h in the dark phase**, not via %/h.

### Log capacity

At 10 min: ~614 lines × 10 min = **~102 h per file**, **~204 h (~8.5 days) across both** with one
rotation. A 7-day run is 168 h, leaving ~36 h of margin. The rotation will fall around day 4.25;
both files are retained, so nothing is lost — but **pull before ~204 h** or the earliest samples
start dropping.

### Arming checklist — ORDER IS LOAD-BEARING

1. ✅ **Test #4 is pulled** (2026-09-03 08:11, charted, filed, in Notion) — the log holds
   nothing else worth saving. A flash alone does *not* erase it — but step 5 does.
2. ✅ **STANDBY** — done 2026-09-03 10:33 via serial `s`. (The band was still in SOS when USB was
   connected for the Test #4 pull, i.e. the freeze condition was live for ~2.5 h without incident;
   next time drop it from the phone *before* plugging in, as step 2 says.)
3. ✅ **Flashed** — `3dbe811` since 2026-08-31 09:12; firmware source unchanged since, no re-flash.
4. ✅ **Confirmed on `?`** 2026-09-03 10:33: `state=STANDBY`, `battlog_period=10min`,
   `feedback=active-buzzer-dc pin=D30 output=off`, `dcdc=0/0` — full line below.
5. ✅ **Erased** 2026-09-03 10:40 via serial `x` (`[battlog] erased`); `d` then showed one fresh on-USB row,
   `0,4516,3332,97,S` — discard it at analysis, as in Tests #1/#2/#4. The gauge was still answering
   (`raw_soc=96.86% battery_failures=0`).
6. Record the **starting battery %** from the phone app *after* unplugging USB. Over USB,
   VDDH reads VBUS and `pct` is 255.
7. Unplug, fit the solar cell and start the daily exposure schedule. **The cell is a flat, stiff
   panel** — there is no as-worn curvature to reproduce (an earlier draft of this step assumed
   one; corrected 2026-09-03). Record its **tilt and orientation** instead, since a flat panel's
   harvest depends on them.
8. Log per day: wall-clock of each exposure window, sky condition, and — if available — a cell
   temperature. Silicon loses ~0.3–0.45 %/°C above 25 °C.

### Serial `?` at arming (2026-09-03 10:33, STANDBY, on USB)

```text
[status] SOTE-7449FB state=STANDBY id=7449FB boot=31 seq=3627 identity=empty(v1) hr=off bpm=0 hr_mode=inactive scanning=1 hr_age_s=4294967295 sos_tier=- dcdc=0/0 battery=97% voltage=4.160V raw_soc=97.18% raw_soc_hex=0x612F max17048=0x0012 battery_age_ms=11116 battery_failures=0 vddh=4494mV vdd=3334mV battlog_t=150min battlog_period=10min hr_i2c_failures=0 hr_last=-@00:0/0/e0 hr_strikes=0 hr_sample_failures=0 i2c_timeouts=0 feedback=active-buzzer-dc pin=D30 output=off test_tone=idle
```

`battery=97%` is the cell on VBUS, not the run's starting point — read the phone after unplugging.
`battlog_t=150min` is minutes since the plug-in boot (`boot=31`), not the cadence.

### Setup — FILL IN

- **Cell:** GEB 501630, marked 250 mAh *(confirm against the listing — the pack/listing mismatch
  is still undocumented)*
- **Solar panel:** flat, stiff *(model, area, tilt/orientation during exposure)*
- **Solar harvesting circuit (panel + harvester):** connected 10:51 → ≈21:50 on 03.09. ONLY;
  **disconnected ≈21:50** for the remainder of the run — see the intervention note above.
  *(harvester board model and where its output connects: fill in)*
- **In line with the cell for the whole run:** the MAX17048 breakout, whose **green power LED
  stays lit** — a parasitic load, unquantified (resistor marking / metered current: fill in)
- **Location:** Berlin
- **Exposure:** 1.7 h/day, strong overcast — *(record actual daily windows and sky state)*. **No
  window was recorded for 03.09., and the log shows no lit-phase upturn at all — the operator must
  state what the panel actually saw.**
- **Measured irradiance:** *(DWD CDC 10-min `GS_10`, Berlin-Dahlem 00403 / Tempelhof 00433, matched to the window)*
- **Wall-clock start / end:** armed 2026-09-03 10:40 (STANDBY, log erased, still on USB);
  **start = unplug 2026-09-03 10:51** / **end = USB connected 2026-09-04 08:41** (21.8 h wall clock; run t = 10 … 1310 min = 21.67 h on the cell); pulled 08:42
- **Starting battery %:** **95 %** on the phone at 10:51, off USB (gauge read 97 % / raw 97.18 %
  at 4.160 V on USB at arming; the 2-point drop is VBUS going away). Gauge SOC, not the SAADC
  estimate — same provenance as Test #4.

### Results — pulled 2026-09-04 08:42 (run ended by the USB connection at 08:41)

**Firmware, re-verified at the pull** (serial `?`, first line of the capture): `SOTE-7449FB
state=STANDBY ... boot=143 ... dcdc=0/0 battery=unknown max17048=unavailable failures=4
vddh=4501mV vdd=3332mV battlog_t=10min battlog_period=10min ... feedback=active-buzzer-dc pin=D30
output=off`. Same build as at arming; processed with `battlog_plot.py --period 10`. A second
read-only pull two minutes later was byte-identical in every log line (`failures=10` by then —
the gauge has not answered once since the plug-in boot, exactly as after Test #4's pull).

**Capture structure** — three segments, oldest first:

| Segment | Rows | What it is |
|---|---|---|
| before `B,249` | 2 | `0,4516,3332,97,S` / `10,4520,3346,96,S` — on USB after the 10:40 erase. **Discard.** |
| **`B,249`** | **132** | **The run.** The board rebooted at the unplug (as in Test #4), so **`t` counts from 10:51**, not from the erase — the intervention note's "t ≈ 670" was written before this was known; the disconnect is at **run t ≈ 659** (between the 21:41 and 21:51 samples). `0,4182,3340,98,S` is surface charge (discard); **131 STANDBY rows t = 10 … 1310 min = 21.67 h**, 10:51 → 08:41. |
| `B,143` | 1 | `0,4509,3339,255,S` — the plug-in boot on USB. Not data. |

In the stitched CSV the run starts at t = 20 and the disconnect sits at ≈680; every `t` below is
the run's own (boot-249) minute count. **Gauge provenance holds for the whole run:** `pct` is
monotonic non-increasing with no upward step, and sits 8–11 points below the firmware's SAADC
curve at every checkpoint (4184 mV → 95 logged vs 98 curve at t = 10 is the surface-charge
moment; 4100 → 82 vs 92; 4049 → 77 vs 88). The MAX17048 has **no current sense** — its SOC is a
voltage-model estimate — so short-window %/h are model-shaped; `mV/h` is quoted alongside
everywhere. VDD held 3317–3366 mV (HV wiring check passes). 250 mAh cell: **1 %/h ≈ 2.5 mA**.

**The two segments** (least squares first, endpoint in brackets; ± is the fit's standard error):

| Window | Run t (min) | Wall clock | h | Gauge SOC | %/h | mV/h | ≈ mA |
|---|---|---|---|---|---|---|---|
| **A — harvester connected**, daylight | 10 → 660 | 10:51 → 21:51 | 10.83 | 95 → 82 (13 pts) | **1.07 ± 0.04** (1.20) | 8.5 ± 0.4 (7.8) | 2.7 |
| A′ — same, first 2 h of relaxation excluded | 130 → 660 | 13:01 → 21:51 | 8.83 | 90 → 82 | **0.84 ± 0.03** (0.91) | 7.2 ± 0.5 (6.5) | 2.1 |
| A2 — second half only | 330 → 660 | 16:21 → 21:51 | 5.50 | 86 → 82 | 0.62 ± 0.03 (0.73) | 5.4 ± 0.9 (4.0) | 1.6 |
| **B — harvester disconnected**, dark | 660 → 1310 | 21:51 → 08:41 | 10.83 | 82 → 77 (5 pts) | **0.43 ± 0.01** (0.46) | 3.5 ± 0.3 (4.7) | **1.1** |
| B1 / B2 halves | 660 → 990 / 990 → 1310 | | 5.5 / 5.3 | 82 → 80 / 80 → 77 | 0.34 / 0.54 | 3.9 / 4.5 | 0.9 / 1.4 |
| whole run (two setups — not one figure) | 10 → 1310 | | 21.67 | 95 → 77 (18 pts) | 0.64 (0.83) | 4.9 (6.2) | 1.6 |

**Test #4 as the relaxation control.** The same cell, same build, also fresh off a USB charge,
over the *same* run-minute windows: A′ **0.21 ± 0.02 %/h · 1.2 mV/h** → B **0.17 ± 0.01 %/h ·
1.0 mV/h**. Post-charge relaxation therefore accounts for at most ≈0.05 %/h of an A′ → B
difference; Test #3's step is **0.84 → 0.43 %/h (Δ ≈ 0.4 %/h, 7.2 → 3.5 mV/h)**.

**What this answers:**

1. **Did disconnecting the harvesting circuit do anything? Yes — the slope flattened by ≈0.4 %/h
   ≈ 1 mA, the size the intervention note predicted for the harvester path.** It is not
   relaxation (control above) and not daylight ending (the lit hours are in the *steeper*
   segment). Parasitic (2) is confirmed: **the connected panel + harvester drew on the order of a
   milliamp from the cell.** Which element (harvester-board LED, a diode-less panel, the output
   tied to 3.3 V/VBUS) is still to be found on the bench.
2. **The remaining ≈1.1 mA (segment B) is still ~4× the ≈0.25 mA the STANDBY firmware prices
   at**, with only the MAX17048 breakout left in line — consistent with its power LED's estimated
   0.9–1.9 mA. Parasitic (1) is the next thing to remove or meter; until then **there is no Gen 2
   STANDBY figure**. Segment B is, however, the first dark-STANDBY slope on this build with the
   harvester out of the circuit, and it equals Test #4's 70 h SOS average (0.41–0.455 %/h) —
   which is what a shared ≈1 mA parasitic dominating both runs looks like.
3. **Harvest: none detectable.** Segment A spans 10:51 → 21:51 with sunset at ≈19:58, and shows
   no upturn at any point — `pct` never rises and VDDH never climbs beyond its ±15 mV jitter,
   where Test #1 (build `a52138a`) had gained +2.3 %/h while lit. Either the panel saw no useful
   light on 03.09. (no exposure window was recorded) or the harvester delivered nothing; the
   operator's exposure log decides which. Without it there is no per-day lit/dark decomposition
   and no mWh-per-kWh/m² figure — do not compute one from DWD irradiance for this run.
4. **Same-window comparison against SOS, revisited.** Yesterday's "12 vs 8 points in 10.4 h" was
   right in direction but compared against Test #4's *plateau*: Test #4's own rate was not
   constant — ≈0.18 %/h / 1.5 mV/h for its first 22 h (t = 120 → 1440), ≈0.47 %/h / 3.7 mV/h
   afterwards (recorded under Test #4 below). Over the first 21.7 h after a charge, STANDBY with
   both parasitics lost **18 points** where SOS with one lost **10**.

**Verdict for the protocol:** Test #3 is **ENDED and INVALID as a daily-life test** (setup, not
firmware): two external loads, one removed mid-run, no exposure record. It stays on file as the
run that isolated parasitic (2). **A re-armed Test #3 with both parasitics removed REPLACES it —
this is not a third test.** Before re-arming: meter the gauge-breakout LED (or read its resistor
marking) and cut it; find and fix the harvester-path leak; verify ≈0.3 mA in series with the cell,
dark, STANDBY, everything connected; log the panel's exposure windows and tilt this time. The log
still holds this run — erase (`x`) only as the deliberate arming step.

Also on this run: the board **rebooted at both USB transitions** again (`B,249` at the unplug,
`B,143` at the plug-in), and the gauge died on the plug-in boot for the third time in a row.

**Data:** `Soteria-Battlog_2026-09-04_0842.txt` (raw dump + status), `.csv` (stitched,
`--period 10`), `.png` (standard chart), `_segments.png` (two-segment analysis with the
Test #4 same-window overlay). Not yet mirrored to Notion.

---

## Test #4 — catastrophe test for `3dbe811`: SOS/ACTIVE, dark (COMPLETE — pulled 2026-09-03 08:11)

**Status: COMPLETE.** Ran ≈31.08. 09:30 → 03.09. 08:00 — **70.3 h of continuous ACTIVE on the
cell, ended by the operator at 58 %, not by depletion** — and pulled 2026-09-03 08:11 as
`Soteria-Battlog_2026-09-03_0811.*` (427 rows, 2 boot markers, processed with `--period 10`).
**Results are at the end of this section.** Headline: **0.455 %/h of gauge state of charge ≈
1.1 mA average — 5.7× below Test #2's 2.60 %/h, inside the ≤2.6 mA budget for the ≥96 h target
with ~2.3× margin.**

**The first bench measurement of the M5 round-2 build.** Every power figure attached to that
build elsewhere in this repo was an estimate until this run; the results below are the data.
It is a **deliberate repeat of Test #2's conditions** — SOS/ACTIVE, dark, battery only, no
solar — so the only intended variable is the firmware.

### Why it starts at ~80 % rather than from full

Test #2 ran **78 % -> 32 %**. This run starts at ~80 %, so its early phase covers the *same
region of the LiPo discharge curve*. That matters more than a full-depth run here: comparing
%/h across different parts of the curve is not valid, and it is precisely what confounded the
Test #1 vs Test #2 comparison. Starting at the same SOC makes the head-to-head rate honest.

If the M5 changes deliver anything close to their intent, 80 % -> empty should still exceed the
96 h target on its own, so the run can answer both questions.

**It cannot, however, directly produce a from-full endurance figure, and under the two-tests-per-
build protocol no third run will supply one.** So the headline number must be handled explicitly:

- **Report the measured thing first** — hours survived in SOS from the actual start SOC, e.g.
  "84 % -> empty in N h". That is data.
- **Extrapolate to full charge only as a clearly-labelled estimate**, and extrapolate from
  *energy*, not from a linear %/h: the LiPo curve is steepest near the top and bottom, so the
  missing top ~16 % does not contribute time in proportion to its percentage. Quote it as a
  bound ("≥ N h from full"), since the omitted region is the high-voltage one where the
  regulator is most efficient.
- **If N alone already exceeds 96 h, no extrapolation is needed** — the target is met on
  measured data from a partial charge, which is the stronger claim anyway.

### Firmware

| Field | Value |
|---|---|
| **Commit** | `3dbe811` (`3dbe81149641fd642ff5b0e0578d0aa751a9368b`) |
| **Branch** | `main` |
| **PlatformIO env** | `band_nrf52_active_buzzer` — unchanged from Tests #1/#2, so the actuator is not a new variable |
| **Feedback actuator** | `active-buzzer-dc` on D30 / P0.22, read back from serial `?` |
| **Flashed** | 2026-08-31 09:12, board `SOTE-7449FB`, boot id 31 |
| **Build check** | all four envs SUCCESS; `TestVectors/test_contract_vectors.py` 19/19 (11 vectors) |

Committed **before** flashing, per the standing rule. `3dbe811` is `2705aea` (M5 round 2 + the
battery gauge-provenance encoding) plus a serial-status fix; the only firmware delta between
them is which branch of `?` prints `battlog_period=`, which cannot affect power.

### Preconditions verified on the board, not assumed

Read back from serial `?` after the flash, with the band in STANDBY on USB:

| Check | Reading | Why it matters |
|---|---|---|
| **DC/DC** | `dcdc=0/0` | Both regulators accepted. Anything else and the board stays on the LDO path, and the run silently measures a different configuration than the one documented. **This is a precondition for the run measuring CH-11 at all.** |
| **Log cadence** | `battlog_period=10min` | The capture must be processed with `battlog_plot.py --period 10`. A wrong value silently mis-stitches the timeline. |
| **Fuel gauge** | `max17048=0x0012`, `battery_failures=0`, `raw_soc=82.21%` | **Test #2's percentages were all SAADC voltage estimates against a gauge that never answered.** This run has a live gauge, so its `pct` column is real state-of-charge. |
| **HV wiring** | `vddh=4492mV`, `vdd=3335mV` | VDDH above 4.4 V is USB/VBUS, as expected while plugged in; VDD holding ~3.3 V is the regulator sanity check. On battery VDDH must fall while VDD holds. |
| **Actuator** | `feedback=active-buzzer-dc pin=D30 output=off` | Silent in ACTIVE on this build — no LED or buzzer load contaminating the measurement. |

**Log erased 2026-08-31 09:13** (`x`), after Test #2's capture was pulled, plotted and committed
(218 rows, `Soteria-Battlog_2026-08-31_0804.*`). `t` restarts at 0. The `t=0` sample was written
while still on USB, so **discard the first row** — it carries VBUS voltage, not cell voltage.

### Conditions

- **Dark.** No solar input at any point; this prices the ACTIVE load alone.
- **SOS/ACTIVE for the whole run**, triggered from the phone after unplugging — never over USB,
  which is the documented macOS-freeze trigger and would also feed VDDH from VBUS.
- **Not worn.** No wrist contact, so the HR sensor finds no pulse. Record this: a measurement
  window that ends on the 10 s timeout rather than on a valid BPM is the *worst-case* HR cost,
  which makes this a conservative test.
- Battery only, no charger, USB disconnected for the entire run.

### What this run has to answer

1. **Average current.** Test #2 measured 2.60 %/h endpoint (1.85–2.08 %/h in the comparable
   plateau) ≈ 6.5 mA, missing the ≥96 h target by ~2.5×. The five M5 round-2 changes target
   exactly that. **Does the bundle reach ≤2.60 mA?**
2. **Attribution is to the BUNDLE, not the individual changes.** Five power changes ship in this
   build; one run cannot separate them. Record the result against CH-09…CH-13 as a group.
3. **Tier behaviour.** `sos_tier=` must show ENGAGED for the first 10 min and BEACON after, with
   the run spending essentially all of its life in BEACON. If it sits in ENGAGED, something is
   re-arming it and the measured rate is not the beacon-tier rate.

### On pulling the log

Pull **only after the run ends** — USB feeds VDDH from VBUS and recharges the cell, so a mid-run
dump pollutes the experiment. Put the band in STANDBY from the phone *before* plugging in.

```
python3 01_Band_nRF52/tools/battlog_pull.py            # read-only, never erases
python3 01_Band_nRF52/tools/battlog_plot.py <capture>.txt --period 10
```

**Done 2026-09-03 08:11** — with the deviation that the band was still in SOS when USB was
connected (the pull script flagged `state=ACTIVE` while bus-powered). The dump itself was
unaffected; drop the band to STANDBY before leaving it on the Mac.

### Results — pulled 2026-09-03 08:11

**Firmware, re-verified at the pull** (serial `?`, verbatim first line of the capture):
`SOTE-7449FB ... boot=31 ... sos_tier=ENGAGED dcdc=0/0 battery=unknown max17048=unavailable
failures=11 vddh=4509mV vdd=3329mV battlog_t=10min battlog_period=10min ... feedback=active-buzzer-dc
pin=D30 output=off`. `dcdc=0/0` and `battlog_period=10min` match the arming reading, so the
run measured the documented configuration and the capture was stitched at the right cadence.
`sos_tier=ENGAGED` and `max17048=unavailable` are properties of the *pull-time boot*, not of the
run — see the capture structure and the gauge paragraph below.

**Capture structure** — three segments, oldest first:

| Segment | Rows | What it is |
|---|---|---|
| before `B,28` | 2 | `0,4513,3335,83,S` / `10,4513,3332,86,S` — still on USB after the arming erase, STANDBY, charging (83 → 86 %). **Discard**, as planned. |
| **`B,28`** | **424** | **The run.** `0,4155,3338,96,S` on the cell moments after unplugging (surface charge; discard), then **423 ACTIVE rows t = 10 … 4230 min, one unbroken segment**. |
| `B,31` | 1 | `0,4509,3346,255,A` — the pull-time boot, on USB, 10 min before the dump. Not data. |

The board **rebooted at both USB transitions** (a new boot marker at unplug and again at
plug-in), so the run is bracketed by power cycles — but the run itself is one uninterrupted
70.5 h segment, so this does not touch the result. Worth understanding before Test #3, since a
board that browns out when USB is removed is not holding VDDH through the switchover. (Test #3
did the same: `B,249` at the unplug, `B,143` at the plug-in.)

| Measure | Value |
|---|---|
| Duration on the cell | **70.3 h** continuous ACTIVE/SOS (t = 10 … 4230 min), **ended by the operator, not by depletion** |
| Battery (**MAX17048 gauge SOC**) | **90 % → 58 %** (32 points) |
| VDDH | **4122 → 3902 mV** (−220 mV) |
| Drain, endpoint | **0.455 %/h** · 3.13 mV/h → naive **220 h (9.2 d)** from full |
| Drain, least-squares | **0.410 %/h** · 3.19 mV/h → naive **244 h** from full |
| Implied average current | **≈1.1 mA** (32 % of 250 mAh over 70.3 h) — budget for ≥96 h: ≤2.6 mA. **Caveat (found 2026-09-03 evening): includes the MAX17048 breakout's green power LED, lit on the cell rail for the whole run — a ~1 mA-class parasitic, unquantified; the firmware's share is lower by that current. See the Test #3 intervention note.** |
| At the 96 h mark (projection) | ≈46 % remaining at the endpoint rate, from a 90 % start |
| VDD (regulator) | 3326–3365 mV, flat — HV wiring check passes |
| vs Test #2 (`0952024`) | 2.60 → 0.455 %/h (**5.7×**), 14.55 → 3.13 mV/h (**4.6×**), ≈6.5 → ≈1.1 mA |

Per quartile (the gauge SOC is far less curve-shaped than Test #2's voltage estimate, so the
shape is mostly measurement noise plus the HR window's ±):

| Quartile | t (min) | Battery | %/h | mV/h |
|---|---|---|---|---|
| Q1 | 10–1050 | 90 → 81 % | 0.52 | 2.88 |
| Q2 | 1060–2100 | 81 → 75 % | 0.35 | 2.94 |
| Q3 | 2110–3150 | 75 → 64 % | 0.63 | 5.48 |
| Q4 | 3160–4230 | 64 → 58 % | 0.34 | 2.47 |

**The rate was NOT constant — found 2026-09-04 while using this run as Test #3's control.** For
its first 22 h (t = 120 → 1440, 84 → 80 %, 4105 → 4072 mV) the run drew **≈0.18 %/h ·
1.5 mV/h**; from t = 1440 to the end (80 → 58 %, 4072 → 3902 mV) **≈0.47 %/h · 3.7 mV/h**. The
quartile table hides it because Q1 also holds the 90 → 84 % surface-charge drop of the first two
hours. Both witnesses (gauge SOC and VDDH) agree, so it is not a gauge artefact. Cause unknown —
nothing in the firmware changes after the 10-min tier switch; check the operator's notes for
01.09. ≈09:30 (phone contact, the board being moved, light on the board). The whole-run ≈1.1 mA
stands as the 70 h average; same-window comparisons in Test #3 name the phase they use.
**Answered by Test #6 (2026-10-12):** the second SOS run is slow over the same 84 → 80 % stretch
(0.29 %/h) and ≈ 0.45 %/h below it, so the slow start belongs to that region of the cell/gauge
curve, not to an event.

**Like-for-like against Test #2 in the overlapping region of the discharge curve** (78 → 67 %,
the only stretch both runs cover — Test #2's Q1): Test #4 took **21.2 h at 0.52 %/h / 4.35 mV/h**
where Test #2 took **4.4 h at 2.49 %/h / 22.64 mV/h**. The mV/h ratio (**5.2×**) is the fairer of
the two, because the percent scales differ in kind (gauge SOC here, voltage curve there).

**The percentages are gauge state of charge, not the SAADC voltage curve — established, not
assumed.** Three independent pieces of evidence: (1) the two pre-run rows on USB log 83 % and
86 % at 4513 mV, which the SAADC path cannot produce (VDDH ≥ 4.4 V returns "unknown" = 255 by
construction — compare the `B,31` row, where the gauge is dead and the same USB voltage logs
255); (2) through all 423 run rows `pct` is monotonic non-increasing while VDDH jitters
±15 mV, and it sits 8–11 points *below* the firmware's SAADC curve for the logged voltage
(4055 mV → 78 % logged vs 89 % from the curve; 3902 mV → 58 % vs 66 %), whereas Test #2's
provably-SAADC rows track that curve; (3) the gauge was answering at arming
(`max17048=0x0012 failures=0 raw_soc=82.21%`). Consequences: Test #4's %/h is close to a real
charge rate and the implied-current figure is trustworthy to the gauge's accuracy (default
ModelGauge model, not a cell-specific one — absolute SOC may be off by a few %, the *rate*
much less so), and the 90 → 58 % window is a coulomb window, not a voltage window.

**The gauge died on the pull-time boot** (`max17048=unavailable failures=11` on `boot=31`, ten
minutes old — i.e. it has not answered once since the power cycle that USB caused). Taken with
Test #2 (dead for the whole run, `failures=132`) and the arming reading (alive), the MAX17048
is **unreliable across power cycles** on this breadboard — most plausibly a contact or
power-sequencing problem, not firmware. Chase it before arming Test #3; a run that starts on
the SAADC estimate is comparable to Test #1 (also SAADC) but not to this one.

**Addendum 2026-09-03 10:33 (Test #3 arming):** on the *same* boot (`boot=31`), ~2.5 h later and
with nothing touched, the gauge answers again — `max17048=0x0012 battery_failures=0
raw_soc=97.18%`. So it is **intermittent, not gone**: it came back on the firmware's own 5-min
dead-gauge retry (CH-13) without a power cycle. That weakens the loose-contact reading (no one
reseated anything) and points at start-up: both dead episodes began at a USB-related boot, and
this one cleared on its own. Still unexplained. Test #3 therefore starts on the gauge — same
provenance as Test #4. **At the pull, check `pct` for a mid-run gauge death:** it would show as an
upward step of ~8–11 points with no matching VDDH step, where the firmware silently switches to
the SAADC curve (the log column is plain 0–100 either way, so the step is the only tell).

**What this run had to answer:**

1. **Average current — yes.** ≈1.1 mA against the ≤2.6 mA budget; the M5 round-2 hypothesis was
   6.5 → ~1.2–1.8 mA and the measurement lands at (slightly better than) its low end.
2. **Attribution — to the bundle.** CH-09 … CH-13 together, recorded so in POWER-CHANGELOG.md.
   One run cannot apportion the gain between HR cadence, scan duty, DC/DC and the tier.
3. **Tier behaviour — NOT verifiable from this capture.** The pull-time `sos_tier=ENGAGED` is
   expected (boot 31 was 10 min old; entering a state resets to ENGAGED), and the reboot at
   plug-in wiped the run's own counters. The tier transition was not observed during the run,
   so the ≈1.1 mA figure is the *whole-run* average, whichever tier it sat in.

**The ≥96 h target, stated honestly.** The run was stopped at 70.3 h with 58 % left, so the
target is **met by projection, not by a measured depletion**: reaching 96 h needs ~12 more SOC
points at the measured rate against 58 available, so even a doubled drain in the low-SOC knee
clears it. A from-full figure is an extrapolation (≈220–244 h naive, 9–10 days); quote it as
such. Under the two-tests-per-build protocol no depletion run will follow — the pair for Gen 2
is this result plus Test #3.

**Caveats to carry into the thesis:** not run to depletion; unworn *per the armed plan* (the
reboot at plug-in erased `hr_age_s`/`hr_strikes` for the run, so unlike Test #2 the capture
cannot prove it — an unworn band opens the full 10 s HR window every 600 s, the worst case, so
the direction of any error is conservative); dark per plan, not instrumented; the cell has now
cycled for five weeks; Test #2 covered 78 → 32 % on a voltage curve and this run 90 → 58 % on
gauge SOC, so only the overlap comparison above is region-matched.

**Data:** `Soteria-Battlog_2026-09-03_0811.txt` (raw dump + status), `.csv` (stitched,
`--period 10`), `.png` (chart). Mirrored on the Notion page *Battery Lifespan Tests*.

---


## Earlier hand-logged runs (pre-`/battlog`) — firmware attributed retroactively

These two predate the firmware endurance log; the numbers are hand-read battery percentages
from the app, recorded on the Notion *Battery Lifespan Tests* page. Reproduced here so the
repo holds every power number with its build.

**Attribution method (both runs): INFERRED, not proven.** No flash log exists. Each run is
matched to the last firmware-touching commit before its start time, cross-checked against the
run's own described HR behaviour. Both cross-checks pass, so the attributions are sound, but
they are inference from commit timestamps — treat them as "this build or something very close
to it", not as certainty.

### Run A — SOS, no light, constant HR measurement

- 31.07. 22:00 — 99 % · 01.08. 08:00 — 75 % · 01.08. 14:00 — 56 %
- Implied drain **≈ 2.7 %/h → ≈ 37 h**
- **Firmware: `982fa9c`** ("firmware: preserve startup and pin reviewed toolchain",
  2026-07-30 16:35) — the last firmware commit before the run started.
- **Env: `band_nrf52` (dev-LED)** — this is certain, not inferred: the `band_nrf52_piezo` and
  `band_nrf52_active_buzzer` environments did not exist until `d948ff6` (2026-08-01 09:13), so
  no buzzer build was available to flash.
- Cross-check: `982fa9c` predates `HeartMeasurementSchedule` (introduced in `d948ff6`), so HR
  ran continuously in ACTIVE — matching the run's label.
- **Power caveat specific to this run:** on the dev-LED build ACTIVE drives a steady dim LED
  (`LED_DIM_LEVEL 10`, ~4 % PWM on P0.15, continuously for the whole 16 h). The 2.7 %/h
  therefore includes a constant LED load that buzzer builds do not have. Do not attribute the
  whole gap to Run B's HR change.

### Run B — SOS, no light, HR every 60 s

- 01.08. 14:00 — 59 % · 01.08. 19:30 — 51 %
- Implied drain **≈ 1.45 %/h → ≈ 69 h**
- **Firmware: `03f39f2`** ("fix: confirm inactive streams without relay churn",
  2026-08-01 11:06) — the last firmware-touching commit before the 14:00 start.
- **Env: unknown.** Buzzer/piezo environments existed by then (`d948ff6`, 09:13 that morning),
  but which one was flashed was not recorded. If it was `band_nrf52`, the steady dim ACTIVE LED
  is in this number too; if a buzzer build, ACTIVE was silent. **This is the main uncertainty
  in the A→B comparison** — the ~1.25 %/h improvement is HR cadence *plus possibly* the LED
  going away, and the two can't be separated after the fact.
- Cross-check: `03f39f2` contains `d948ff6`'s `HR_MEASUREMENT_PERIOD_MS 60000` /
  `HR_MEASUREMENT_WINDOW_MS 10000`, matching the run's label.
- Note the run started at 59 % where Run A ended at 56 % — a small recovery/reseat step
  between runs, not a continuation of the same discharge.

---

## Test #1 — first battery + solar harvesting bench test

- **Pulled:** 2026-08-30 13:06 (Mac, `/dev/cu.usbmodem2101`, serial `?` + `d`)
- **Files:** `Soteria-Battlog_2026-08-30_1306.txt` / `.csv` / `.png`
- **Tooling note:** the CSV/PNG were regenerated after the 2026-08-30 branch merge with
  `battlog_plot.py` at the correct `PERIOD_MIN = 5`; the first pass used the 10-min constant,
  which only stretched the *inter-segment* stitching (1.08 → 1.06 days total). All rates quoted
  below come from within-segment firmware timestamps and are unaffected.
- **Setup:** *(fill in — cell type/capacity, solar panel model + area, light source/placement,
  harvester wiring, wall-clock start/end of the run)*

### Firmware — IDENTIFIED

| Field | Value |
|---|---|
| **Commit** | `a52138a` "firmware: add SAADC battery fallback and 5-min endurance log" |
| **Branch at capture** | `perf-battery-log` (tracking `origin/perf/battery-safe-optimizations`) |
| **PlatformIO env** | `band_nrf52_active_buzzer` |
| **Feedback actuator** | `active-buzzer-dc` on D30 / P0.22 — **read back from the board**, so this one is certain |
| **App version** | not involved (serial capture only) |

The capture came from that branch's **uncommitted working tree**; those exact changes were
committed as `a52138a` on 2026-08-30 and merged to `main` as `10e219f`, so the result is now
reproducible from version control. The build was identified by matching the board's serial `?`
output field-for-field against the source:

| Flashed status field | Source |
|---|---|
| `feedback=active-buzzer-dc pin=D30 output=off` | `FEEDBACK_MODE "active-buzzer-dc"` under `BAND_ACTIVE_BUZZER_PIN=30` |
| `test_tone=idle` | `hrm::TestToneWindow` (serial `t` = 200 ms bench pulse) |
| `max17048=unavailable` | `HRM-max17048.h` gauge driver, SAADC VDDHDIV5 fallback after 3 failures |
| `battlog_t=5min` | **Not cadence evidence — corrected 2026-08-31.** `battlog_t` prints `batt_t_min`, the minutes *since boot* of the next log line. It read `5min` here because the board had been up ~5 min, which coincidentally equalled the 5-min period; the last boot segment in the same capture holds a single `t=0` sample, proving it is elapsed time. The 5-min cadence for this run is established by the sample spacing in the dump itself (`0,5,10,15…`), not by this field. Serial `?` gained a real `battlog_period=` field on 2026-08-31. |
| `hr_mode=`, `hr_strikes=`, `hr_i2c_failures=`, `i2c_timeouts=` | `HRM-heart-sensor-health.h`, `HRM-twim-timeout.h` |
| `hr_age_s=` | `HRM-HeartMeasurementClock.h` |

**What this build does NOT have** (all three landed only in the `10e219f` merge, from `main`):
the 4 % STANDBY wake sniff (this run used 8 %), the relaxed 20 ms idle-ACTIVE poll (this used
5 ms), and the dark RED LED (this ran RED at `0x24`). **Test #1 is therefore a
pre-optimization STANDBY baseline** — the merge build should measurably beat it.

The early 10-min-step log segments came from an older build predating `a52138a`'s 5-min
cadence; the 24.5 h run and the current boot are `a52138a`.

### Status snapshot at pull time (verbatim)

```
[status] SOTE-7449FB state=STANDBY id=7449FB boot=31 seq=1 identity=empty(v1) hr=off bpm=0
hr_mode=inactive scanning=1 hr_age_s=4294967295 battery=unknown vddh=4493mV vdd=3331mV
battlog_t=5min max17048=unavailable failures=12 hr_i2c_failures=0 hr_last=-@00:0/0/e0
hr_strikes=0 hr_sample_failures=0 i2c_timeouts=0 feedback=active-buzzer-dc pin=D30
output=off test_tone=idle
```

(`vddh=4493mV` = VBUS via Mac USB, hence `battery=unknown`; `failures=12` is the MAX17048
failed-poll counter — the gauge was not answering on this prototype, so the whole run used the
SAADC VDDHDIV5 fallback.)

### Segments (chronological, oldest first)

| # | Boot id | Samples | Cadence | State | VDDH (mV) | pct | Reading |
|---|---------|---------|---------|-------|-----------|-----|---------|
| 1 | 42  | 1                | —      | STANDBY  | 4527      | ext (255) | USB-powered setup boot |
| 2 | 144 | 4 (t=0–30 min)   | 10 min | S → ACTIVE | 3596 → 4055 | 8 → 89 | Cell read near-empty at boot (3596 mV — likely sag / freshly connected). Within 10 min it read 4091 mV under charge; the band was then in ACTIVE for 30 min, drifting 4091 → 4055 mV under SOS load |
| 3 | 96  | 1                | —      | ACTIVE   | 4530      | ext | Brief boot on external power (setup / replug) |
| 4 | 40  | 1                | —      | ACTIVE   | 4507      | ext | Brief boot on external power |
| 5 | 7   | 1                | —      | ACTIVE   | 4528      | ext | Brief boot on external power |
| 6 | 234 | 295 (t=0–1470 min) | 5 min | STANDBY | 4073 → 4018 | 90 → 77 | **The main 24.5 h battery + solar run** — see below |
| 7 | 31  | 1                | —      | STANDBY  | 4491      | ext | Today's pull over Mac USB (current boot) |

### The main run (boot 234, 24.5 h STANDBY on battery with solar)

Two clear phases (first sample t=0 dropped as boot-inflated):

| Phase | Window | Duration | VDDH | pct | Net rate |
|-------|--------|----------|------|-----|----------|
| **Solar charging** | t = 5–265 min | 4.3 h | 4061 → 4151 mV (+90) | 84 → 94 (+10) | **+20.8 mV/h, +2.3 %/h** (harvest minus STANDBY load) |
| **Decline** | t = 265–1470 min | 20.1 h | 4151 → 4018 mV (−133) | 94 → 77 (−17) | **−6.6 mV/h, −0.85 %/h** |

- Solar harvesting **demonstrably works**: the cell gained a net ~10 % / 90 mV over ~4.3 h
  while the band ran STANDBY — harvest exceeded the STANDBY draw during the lit phase.
- The decline phase's naive extrapolation is **~4.9 days** of STANDBY per full charge
  (100 % ÷ 0.85 %/h). Caveats: unknown residual solar input during the decline (time of day /
  indoor light not recorded), voltage-curve % is steep near the top of the LiPo curve, and
  the run only covered 94 → 77 %. Treat as a first data point, not an endurance result.
- VDD held ~3.33 V throughout (regulator stable on battery) — the wiring sanity check from
  AGENT.md passes: on battery, VDDH tracks the cell while VDD holds.
- ACTIVE-load data is thin (30 min in segment 2, partly under charge): the **SOS/ACTIVE
  endurance question — the ≥96 h target — is still unmeasured.** Next test: a deep ACTIVE
  discharge run, and a dark STANDBY control run (no solar) to separate harvest from load.
- Consistency check against the hand-logged SOS runs: 2.7 %/h (constant HR) and 1.45 %/h
  (HR 60 s) in SOS, versus 0.85 %/h in STANDBY here — STANDBY sitting below both is the
  expected ordering. But note all three ran the 8 % wake sniff and RED-on builds.
