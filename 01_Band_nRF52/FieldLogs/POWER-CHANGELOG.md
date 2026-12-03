# Power changelog — what changed, and what it did to battery life

**Purpose: this file is written for the thesis.** Every entry pairs a *change* with its
*measured effect*, so a chapter can say "I did X, and battery life went from Y to Z" with a
citation. `BENCH-TESTS.md` is the raw experimental record (setups, captures, per-run analysis);
this file is the causal ledger built on top of it.

## Standing rule — how to use this file

1. **Every power-relevant firmware or app change gets an entry here, in the same commit that
   makes the change.** Power-relevant = anything touching duty cycle, radio parameters, sensor
   cadence, regulator configuration, sleep behaviour, or the actuator.
2. An entry is created with **Measured: PENDING**. It is only filled in after a bench run that
   actually isolates it. Never back-fill a measured number from an estimate.
3. **Estimates and measurements are never written in the same column.** An estimate is a
   hypothesis; a measurement carries a build SHA, an environment, and a capture file.
4. When a run measures several changes at once — which is the normal case — say so explicitly
   and attribute the *bundle*, not the individual changes. The single most instructive mistake
   in this project so far was attributing an expected improvement to a change that could not
   possibly have produced it (CH-04 below).
5. Percent-per-hour figures are only comparable **within the same region of the LiPo discharge
   curve**. Always quote the start and end percentage alongside a %/h number.

## Status board

| ID | Change | Build | Expected | Measured |
|---|---|---|---|---|
| CH-01 | HR: continuous → 10 s window per 60 s | `d948ff6` / `03f39f2` | large | **≈2.7 → ≈1.45 %/h** (confounded, see entry) |
| CH-02 | Feedback actuator: dev-LED → piezo/buzzer (ACTIVE silent) | `d948ff6`+ | small–moderate | confounded with CH-01 |
| CH-03 | Battery telemetry + `/battlog` endurance log | `a52138a` | none (instrumentation) | n/a |
| CH-04 | STANDBY wake sniff ~8 % → ~4 % | `10e219f` | STANDBY only | **no effect on SOS** — see entry |
| CH-05 | ACTIVE loop poll 5 → 20 ms idle | `10e219f` | small | bundled in Test #2 |
| CH-06 | MAX30102 RED LED dark (IR-only) | `10e219f` | small | bundled in Test #2 |
| CH-07 | `/battlog` cadence 5 → 10 min | `2705aea` | none (instrumentation) | n/a |
| CH-08 | Battery byte carries gauge-vs-estimate provenance | `2705aea` | none (integrity) | n/a |
| CH-09 | **HR cadence 60 s → 600 s** | `2705aea` | −1.3…−1.8 mA | **bundle — Test #4: ≈6.5 → ≈1.1 mA** (catastrophe half only; daily-life half pending Test #3) |
| CH-10 | **ACTIVE mesh scan 50 % → 10 %/5 %** | `2705aea` | −2.0…−2.5 mA | **bundle — Test #4: ≈6.5 → ≈1.1 mA** (catastrophe half only; daily-life half pending Test #3) |
| CH-11 | **DC/DC enabled (REG0 + REG1)** | `2705aea` | −0.5…−1.5 mA | **bundle — Test #4: ≈6.5 → ≈1.1 mA** (catastrophe half only; daily-life half pending Test #3) |
| CH-12 | **Tiered SOS (ENGAGED → BEACON)** | `2705aea` | −0.3…−0.5 mA | **bundle — Test #4: ≈6.5 → ≈1.1 mA** (catastrophe half only; daily-life half pending Test #3) |
| CH-13 | Dead-gauge retry 5 s → 5 min | `2705aea` | negligible | **bundle — Test #4: ≈6.5 → ≈1.1 mA** (catastrophe half only; daily-life half pending Test #3) |
| CH-14 | `battlog_period=` reported on the healthy-gauge path too | `3dbe811` | none (integrity) | n/a |
| CH-15 | Build stamp: `build=` in `?`, build + period in `/battlog` boot markers | `8a8d4ff`, merged `b6e781f`; flashed 2026-09-25 | none (integrity) | n/a |
| CH-16 | **STANDBY TX power +8 → +5 dBm** (D1); ACTIVE/INJECT stay +8 | `cc36b5c`, merged `b6e781f`; flashed 2026-09-25 | ≈ −1.5…−2 µA, STANDBY only | PENDING — below the %/h method's resolution |
| CH-17 | HR window may run 10 → ≤15 s while confirming a sub-30 BPM pulse | `1b51094` + `0f96128`, merged `b6e781f`; flashed 2026-09-25 | ≈ 0 unworn / normal pulse; bradycardic wearer ≤ +0.8 % HR duty worst case | PENDING — only a worn, bradycardic run could show it |
| CH-18 | **Option, not default:** STANDBY wake sniff 160 ms / 4 s → 160 ms / 20 s (`band_nrf52_active_buzzer_wake20`) | `5729ef2` + `5a9083b`, merged `b6e781f`; env not flashed | ≈ −0.15 … −0.2 mA STANDBY; ACTIVE ≈ 0 | PENDING — only on that env |
| CH-19 | USB plug/unplug chime (actuator on USB edges only) + dev LED latched dark on audible builds | `1b2127e`; flashed 2026-09-30 10:04 | ≈ 0 on a battery-only run | bundled in Test #5 (Gen 3 daily life) and Test #6 (Gen 3 SOS: same 0.45 %/h as Gen 2) — not separable |

**Baseline to beat: Test #2 — ≈6.5 mA average in continuous SOS (2.60 %/h, 78 → 32 % over
17.75 h), build `0952024`. Target: ≥96 h on 250 mAh ⇒ ≤2.60 mA. Missed by ~2.5×.**

**Gen 2 result — Test #4 (pulled 2026-09-03), build `3dbe811`, env `band_nrf52_active_buzzer`,
`feedback=active-buzzer-dc`, `dcdc=0/0`: ≈1.1 mA average in continuous SOS — 0.455 %/h of
MAX17048 gauge SOC, 90 → 58 % over 70.3 h, unworn, dark. 5.7× below Test #2 in %/h (4.6× in
mV/h), inside the ≤2.6 mA budget with ~2.3× margin; ≥96 h met by projection (the run was
stopped at 58 %, not run to depletion). Attributed to the CH-09 … CH-13 BUNDLE. The daily-life
half of this build (Test #3) is still unmeasured, so the Gen 2 ledger is half complete.**
**Caveat added 2026-09-03 evening: the ≈1.1 mA was measured with the MAX17048 breakout's green
power LED lit on the cell rail — a hardware parasitic of ~1 mA class, unquantified — so the
firmware's share of the bundle result is LOWER by that LED's current. Re-attribute once the LED
is metered (BENCH-TESTS.md, Test #3 intervention note). Also noted 2026-09-04: Test #4's rate was
not constant — ≈0.18 %/h for its first 22 h, ≈0.47 %/h after (BENCH-TESTS.md, Test #4 results);
the ≈1.1 mA is the 70 h average.**

**Test #3 (daily life, same build) armed 2026-09-03:** STANDBY via serial at 10:33, gauge
answering at arming (`battery_failures=0 raw_soc=97.18%`), firmware source unchanged since
`3dbe811`, log erased at 10:40, unplugged 10:51 at **95 %** (phone, off USB) — running, in Berlin. Its dark-phase slope becomes
the Gen 2 STANDBY baseline (CH-04's 4 % wake sniff plus CH-11's DC/DC are the STANDBY-relevant
changes in this build) and fills the second column; until it is pulled the `bundle` cells above stay
catastrophe-only. **Intervention ≈21:50 the same day:** the phone read 83 % at 21:13 — 12 points
in 10.4 h, where the same build lost 8 in SOS over the same window — an external load, since the
STANDBY firmware path (reviewed line by line, ≈0.25 mA) is a strict subset of ACTIVE. Two hardware
parasitics found: the gauge breakout's power LED (also present in Test #4, see the caveat above)
and the harvester path (~1 mA, only when connected). **The solar harvesting circuit was
disconnected at ≈21:50 (run t ≈ 660 min — the board rebooted at the unplug, so `t` counts from
10:51) to isolate it**, gauge breakout left in line.
**Pulled 2026-09-04 08:42 — run ended by the USB connection at 08:41, 21.7 h on the cell, 95 →
77 % gauge SOC:** harvester connected **0.84 %/h · 7.2 mV/h** (t = 130 → 660, first 2 h of
relaxation excluded) → harvester disconnected **0.43 %/h · 3.5 mV/h ≈ 1.1 mA** (t = 660 → 1310).
The ≈0.4 %/h step is the predicted size of the harvester path and is not post-charge relaxation
(Test #4 over the same two windows: 0.21 → 0.17 %/h). **So the harvester path IS a ≈1 mA
parasitic, and the remaining ≈1.1 mA — with only the gauge breakout's LED left in line — is still
~4× the ≈0.25 mA the STANDBY firmware prices at.** No harvest was detectable in the daylight
segment (no exposure window recorded). Neither segment is a STANDBY figure: the Gen 2 daily-life
column stays EMPTY, the CH-04/CH-11 STANDBY `Measured:` lines stay unmeasured, and a re-armed run
with both parasitics removed replaces this one. Details: BENCH-TESTS.md, Test #3 results.

**Gen 3 catastrophe result — Test #6 (pulled 2026-10-12), build `1b2127e`, env
`band_nrf52_active_buzzer`, `feedback=active-buzzer-dc`, `dcdc=0/0`: the ≥96 h target is MET BY
MEASUREMENT — 122.5 h of continuous SOS on the cell alone, dark, unworn, harvester connected, from
84 % to 8 % gauge SOC (stopped by the operator, not depleted), with 38 % left at the 96 h mark.**
In the 80 → 58 % window, the only one both SOS runs cover, it drained **0.448 %/h ≈ 1.1 mA,
the same as Test #4's 0.441 %/h** (1.02×; by VDDH, 10 % slower — equal within the method). The
ACTIVE firmware path is unchanged since `3dbe811` (CH-15 … CH-19 are ≈ 0 in an unworn SOS run),
so this pair of runs isolates a **hardware** delta: the gauge-breakout LED came out and the
harvester went in, and the two **net to ≈ 0**. Consequence for the Gen 2 caveat above: removing
the LED did NOT lower the SOS rate, so either the LED drew far less than the 0.9–1.9 mA estimate
or the harvester path replaced it; the series-current check would separate them. The whole-run
0.62 %/h is not converted to mA, because the gauge falls 2–3× faster below ≈ 40 % with no firmware
cause (generic ModelGauge curve on this cell, most likely). Details: BENCH-TESTS.md, Test #6
results. **With Test #5 (daily life, first pass) this completes the Gen 3 pair.**

---

## CH-01 — Heart rate: continuous → one bounded 10 s window per 60 s
*Build `d948ff6` (2026-08-01), measured on `03f39f2`.*

**What:** ACTIVE previously ran the MAX30102 continuously. Introduced
`HeartMeasurementSchedule`: one bounded window per minute, ending at the first valid BPM or
10 s, with SHDN asserted between windows. The wire contract was unchanged — the measurement-age
field lets the app say how old a reading is.

**Expected:** large. CPU wake time for FIFO polling dominates, not the sensor itself.

**Measured: ≈2.7 %/h → ≈1.45 %/h (Run A → Run B), i.e. ≈37 h → ≈69 h.**
**Do not quote this as a clean HR result.** Run A used the dev-LED build, which drives a steady
dim LED for the whole of ACTIVE; Run B's environment was not recorded and may have been a
silent buzzer build. The ~1.25 %/h improvement is therefore **HR cadence *plus possibly* the
LED disappearing** (CH-02), and the two cannot be separated after the fact. Both builds are
also *inferred* from commit timestamps rather than proven by a flash log. For the thesis: quote
it as a bundle, and use it as the motivation for the firmware-identification standing rule that
followed.

## CH-02 — Feedback actuator: dev-LED → piezo / active buzzer, silent in ACTIVE
*Build `d948ff6` onward.*

**What:** the ACTIVE state stopped driving a continuous dim LED on buzzer builds and emits
nothing at all. On the dev-LED build the steady dim indicator remains.

**Measured:** confounded with CH-01 (see above). Never measured in isolation. If the thesis
needs the LED's cost separately, it is a ~4 % PWM duty on P0.15 and can be bounded analytically
rather than claimed as measured.

## CH-03 — Battery telemetry + `/battlog` endurance log
*Build `a52138a` (2026-08-30).*

**What:** advertising byte 10 became a real reading (MAX17048 when live, SAADC VDDH estimate
otherwise) instead of a per-boot random placeholder, and the firmware began appending
`t_min,vddh_mV,vdd_mV,pct,state` to InternalFS every 5 min.

**Effect on power: none — this is the instrument, not a change to the thing being measured.**
It is listed because every later number depends on it, and because a 5-min LittleFS append is
itself a (negligible) load that should be acknowledged rather than hidden.

## CH-04 — STANDBY wake sniff ~8 % → ~4 %
*Build `10e219f` (merge, 2026-08-30).*

**What:** the STANDBY scan interval went 2 s → 4 s, window held at the 160 ms guaranteed-catch
bound. Ripple cost: ~2 s average / 4 s worst case per hop.

**Measured effect on SOS endurance: NONE, and this is the entry worth writing about.**
Before Test #2 the expectation recorded in the repo was that the merge build would beat Run B's
1.45 %/h. It did not — Test #2 measured 2.60 %/h. **The wake sniff is a STANDBY-only code path
and cannot influence an ACTIVE run at all**, so of the merge build's three power reductions only
CH-05 and CH-06 applied, and both are second-order beside the HR window. A STANDBY-mode
measurement of this change has still not been made.

**Thesis value:** a clean example of a prediction failing because the change and the experiment
addressed different states — and the reason results are now attributed per build *and per state*.

## CH-05 — ACTIVE loop poll 5 ms → 20 ms when idle
*Build `10e219f`.* Applies when no relay train, feedback command or HR window is open. The
Adafruit core's tickless idle sleeps the CPU inside `delay()` via `sd_app_evt_wait()`, so a
longer delay *is* deeper sleep. **Measured:** bundled into Test #2's 6.5 mA; not isolated.

## CH-06 — MAX30102 RED LED dark (IR-only detection)
*Build `10e219f`.* SpO2 framing retained (6 bytes/sample, FIFO unchanged) but RED current set to
zero, roughly halving LED burst current. **Measured:** bundled into Test #2; not isolated.

## CH-07 — `/battlog` cadence 5 → 10 min
*Uncommitted, 2026-08-31.* Instrumentation only. Doubles the log's span to ~204 h across both
files so a multi-day solar run fits. **`battlog_plot.py --period` must match the build** or the
stitched timeline is silently wrong.

## CH-08 — Battery byte carries gauge-vs-estimate provenance
*Uncommitted, 2026-08-31.* Byte 10 now encodes `0–100` = MAX17048 gauge, `128–228` = SAADC
voltage estimate with the gauge unavailable, `0xFF` = unknown.

**Effect on power: none. Effect on the validity of every future power number: significant.**
Test #2 ran 17.75 h against a gauge that had never answered once (`failures=132`) while the app
displayed an ordinary-looking percentage, because the SAADC fallback substituted silently. Every
percentage in that run is a voltage estimate, not a state-of-charge measurement — which is
exactly why its %/h figures must be quoted per discharge-curve region. This change makes that
condition visible on air and in the app.

---

# M5 round 2 — the response to Test #2 (2026-08-31)

**All five below ship in one build (`2705aea`, flashed as `3dbe811`) and were measured together
by Test #4 (armed 2026-08-31, pulled 2026-09-03).** **The result belongs to the BUNDLE** — one
run cannot separate five simultaneous changes, and isolating any single one would need its own
run with the others reverted, which the two-tests-per-build protocol does not provide.

Estimated total (written before the run): **6.5 mA → ~1.2–1.8 mA ≈ 6–8 days.**

**Measured (Test #4, catastrophe run): 6.5 mA → ≈1.1 mA — 0.455 %/h of gauge SOC, 90 → 58 %
over 70.3 h of continuous SOS, naive ≈220 h (≈9 days) from full.** The hypothesis held, landing
at the favourable end of its range. For the thesis this is the Gen 1 → Gen 2 catastrophe
comparison: 2.60 %/h → 0.455 %/h, with the caveat that Test #2's percent was a voltage-curve
estimate and Test #4's is gauge SOC — the gauge-independent figure is 14.55 → 3.13 mV/h (4.6×),
or 22.6 → 4.35 mV/h (5.2×) in the one region of the curve both runs cover (78 → 67 %).
**STANDBY effect of these changes: unmeasured until Test #3.**

## CH-09 — HR measurement cadence 60 s → 600 s
`HR_MEASUREMENT_PERIOD_MS`. Duty 16.7 % → 1.7 % on what was believed to be the second-largest
consumer. **Expected −1.3…−1.8 mA. Measured: as part of the BUNDLE only — Test #4 (catastrophe run, 2026-09-03) put the five changes together at ≈1.1 mA vs 6.5 mA; not isolable from this run. STANDBY half unmeasured until Test #3.**

**Cost:** a pulse reading can be up to 10 minutes stale.
**Required app change (part of the same result):** the Find row displayed the BPM number only
while the measurement was <10 s old, so this cadence would have shown a bare `—` for 59/60 of
every cycle. A separate `bpmDisplayStaleAfter` (660 s) now governs *how long a reading is worth
showing*, while the 10 s `bpmStaleAfter` remains the stream-liveness/replay window. For the
thesis this is a good example of a firmware power decision forcing a UI decision.

## CH-10 — ACTIVE mesh scan 50 % → 10 % (ENGAGED) / 5 % (BEACON)
`SCAN_ITVL_*` / `SCAN_WIN_*`: 100/50 ms → 2000/200 ms and 4000/200 ms. At ~6 mA of receiver
current this was the single largest line in the SOS budget. **Expected −2.0…−2.5 mA. Measured: as part of the BUNDLE only — Test #4 (catastrophe run, 2026-09-03) put the five changes together at ≈1.1 mA vs 6.5 mA; not isolable from this run. STANDBY half unmeasured until Test #3.**

**Why it is safe:** the 200 ms window still exceeds the 150 ms worst-case ACTIVE advertising
interval, so a neighbour's beacon is still *caught* every window — only relay latency grows
(~2 s/hop ENGAGED, ~4 s BEACON), the same cost the wake flood already accepts.

## CH-11 — DC/DC enabled on both regulators
`sd_power_dcdc_mode_set` (REG1, core) and `sd_power_dcdc0_mode_set` (REG0, high-voltage stage —
relevant because the cell feeds VDDH on nice!nano-class boards), called after `Bluefruit.begin()`
because the SoftDevice owns the register while running. An LDO burns (Vin−Vout)×I as heat; the
buck converters cut radio and CPU current by roughly 40 %.

**Expected −0.5…−1.5 mA, applying to every state at once. Measured: as part of the BUNDLE only — Test #4 (catastrophe run, 2026-09-03) put the five changes together at ≈1.1 mA vs 6.5 mA; not isolable from this run. STANDBY half unmeasured until Test #3.**
**Validity check before trusting any run on this build: serial `?` must report `dcdc=0/0`.**
DC/DC requires the module's external inductors; if a clone board does not populate them the
call fails, the board silently stays on the LDO path, and the run measures something other than
what is documented. Escape hatch: build `-D BAND_NO_DCDC`.

## CH-12 — Tiered SOS: ENGAGED → BEACON
SOS starts ENGAGED for 10 min (the wake flood and the rescuer's arrival are the urgent part) and
decays to BEACON; any GATT contact re-arms ENGAGED. BEACON slows the own life packet 1 s → 3 s,
advertising 100–150 ms → 400–500 ms, scan 10 % → 5 %, BNDI 1.2 s → 3 s, BNDN 3 s → 15 s.
**Expected −0.3…−0.5 mA beyond CH-10. Measured: as part of the BUNDLE only — Test #4 (catastrophe run, 2026-09-03) put the five changes together at ≈1.1 mA vs 6.5 mA; not isolable from this run. STANDBY half unmeasured until Test #3.**

**Note for the thesis:** this runs *opposite* to the direction sketched in POWER-ROADMAP.md,
which proposed sitting in a low beacon state and promoting on connect. Starting engaged and
decaying is the better model of a real rescue, and it means the expensive state is bounded by
wall-clock rather than by whether anyone happens to connect.

**Preserved invariant:** a STANDBY neighbour's 160 ms sniff every 4 s only *guarantees* catching
an advertiser faster than 160 ms, so BEACON's 400–500 ms would have degraded the wake flood to
probabilistic. A 4.5 s fast burst every 30 s — longer than one full sniff cycle (4000 + 160 ms)
— restores the guarantee. Late-arriving neighbours now wake within ~30 s instead of ~4 s, but
still deterministically.

## CH-13 — Dead-gauge retry backoff 5 s → 5 min
After 10 consecutive MAX17048 failures the retry interval stretches to 5 min (still
self-healing). Removes ~12 000 pointless I²C wake-ups per SOS run on a board where the gauge is
absent. **Expected: negligible but non-zero. Measured: as part of the BUNDLE only — Test #4 (catastrophe run, 2026-09-03) put the five changes together at ≈1.1 mA vs 6.5 mA; not isolable from this run. STANDBY half unmeasured until Test #3.**

---

## CH-14 — `battlog_period=` reported on the healthy-gauge status path too

**Commit `3dbe811` · 2026-08-31 · no power effect — measurement integrity**

`battlog_t=` and `battlog_period=` were printed only in the gauge-*unavailable* branch of serial
`?`. A board with a working MAX17048 — the normal case, and the condition of Test #4 — therefore
produced a capture containing no evidence of its own sample cadence.

That matters because `battlog_plot.py --period` silently stretches or squashes the stitched
timeline when it disagrees with the build, and both AGENT.md and `01_Band_nRF52/tools/README.md` instruct you
to read the real cadence off `?` precisely to avoid that. The guidance was unfollowable on a
healthy board.

Found while verifying Test #4's preconditions, and fixed before arming rather than after, so the
run's own capture carries its cadence. No BLE-contract change; serial status output only.

## CH-15 — Build stamp: `?` reports `build=`, `/battlog` boot markers carry build + period

**Commits `8a8d4ff` + audit `1e8eddb` · merged `b6e781f` · flashed 2026-09-25 on SOTE-7449FB (`band_nrf52_active_buzzer`) · no power effect —
measurement integrity**

`01_Band_nRF52/tools/build_stamp.py` (a `platformio.ini` extra_script) compiles the short git SHA
into the firmware as `BAND_BUILD_ID`, suffixed `-dirty` when `src/`, `platformio.ini` or the
script differ from that commit. Serial `?` prints `build=<sha>[-dirty]`, and each boot marker in
`/battlog` becomes `B,<boot_id>,<build>,<period_min>` instead of `B,<boot_id>`.
`battlog_plot.py` now spaces reboot segments by the period in each segment's own marker, so
`--period` only applies to legacy markers and cannot mis-stitch a stamped capture.

Standing rule #1 requires every power number to name its build: commit, env and actuator. Until
now that came from the flash log and a matching of `?` fields against source (Test #1 was
identified forensically after the fact). A stamped capture now carries it: each boot marker names
the commit and the cadence, and the `?` block that `battlog_pull.py` saves with every dump names
the env (`env=`, added in the 2026-09-25 audit, because one commit builds several envs, e.g. the
20 s wake-sniff option) and the actuator (`feedback=`). The marker alone does not name the env.
A `-dirty` stamp marks a run that git cannot reproduce.

**Expected effect on power: none (estimate).** The boot marker grows from ~6 to ~24 bytes once
per boot; no radio, sensor, duty-cycle, regulator or sleep change. Nothing to measure.

## CH-16 — STANDBY TX power +8 → +5 dBm (decision D1)

**Commit `cc36b5c` · merged `b6e781f` · flashed 2026-09-25 on SOTE-7449FB (`band_nrf52_active_buzzer`) · STANDBY only**

**Before, read from source at `3dbe811`:** `TX_DBM_STANDBY 8`, `TX_DBM_FAST 8`, so +8 dBm in
STANDBY, ACTIVE and INJECT alike (INJECT uses `TX_DBM_FAST`). No build up to `3dbe811` transmitted
at reduced power in STANDBY. A thesis sentence saying standby TX was "halved" describes this
change, and only as radiated power.

**What:** STANDBY advertises at +5 dBm, which is −3 dB, i.e. half the radiated power. ACTIVE (SOS)
and INJECT stay at +8 dBm. The power is now derived from `band_state` inside `start_adv_with()`, the
one function every advert start passes through: state transitions, the 10 s STANDBY liveness
restart, battery refreshes, ACTIVE's own/relay/BNDI/BNDN trains, Bluefruit's own restart after a
disconnect, and a reboot into a persisted SOS. A GATT link keeps the power of the advert it was
opened on, so every state change also moves a live link to the new state's power. Serial `?`
reports `tx_dbm=`. Both values are compile-time checked against the legal nRF52840 TXPOWER steps.

**Expected effect (estimate — not measured):** ≈ −1.5 … −2 µA average, in STANDBY only.
- Radio TX current, nRF52840 PS, DC/DC at 3 V: 14.1–14.8 mA at +8 dBm, 9.3–9.6 mA at +4 dBm. +5 dBm is
  not tabulated; interpolation gives ≈ 10.5–11 mA, so each unit of airtime costs about 25 % less.
  These are radio-peripheral figures (PS §6.20). The §5.2 system figures that the thesis energy
  budget uses add a roughly constant HFXO overhead (≈ 1.5 mA) at both settings, which cancels in
  the difference, so the estimate is the same under either convention.
- STANDBY airtime: ≈ 0.4 advert events/s (one per ~3.0 s, plus one extra from each 10 s liveness
  restart) × 3 channels × ≈ 0.35 ms (44-byte ADV_IND at 1 Mbps) plus ramp-up ≈ 0.44 ms of TX per
  second, ≈ 0.04 % duty. That gives ≈ 6.5 µA → ≈ 4.8 µA at the radio. The saving at the cell is
  slightly smaller after the DC/DC stages. Scan responses and GATT links add airtime only while a
  phone is scanning or connected.
- Against the ≈ 0.25 mA STANDBY firmware estimate from the 2026-09-03 Test #3 review (Battery
  Lifespan Tests in Notion; BENCH-TESTS.md once those notes are committed), this is < 1 %.
  **Halving the TX power does not halve STANDBY consumption.** TX is a thin slice of a budget that
  idle CPU, the wake sniff and parasitics dominate.
- **Resolvability:** 1.7 µA ≈ 0.04 mAh/day ≈ 0.016 % of 250 mAh per day, far below what the
  two-test %/h method resolves. Only a direct current trace (e.g. a PPK2 in series with the cell,
  comparing the advert pulses at the two settings) can measure it.

**Cost:** −3 dB of link budget for an idle band. Estimated range: ×0.71 in free space, ×≈0.8
indoors (path-loss exponent ≈ 3). That is how far a phone sees an idle band, and therefore how far
away a rescuer can **start** an SOS on it: the phone's SOS is a direct GATT `CMD_WAKE` to bands it
hears, every band is in STANDBY until then, and the connection inherits the advert's +5 dBm until
the band switches to ACTIVE (`tx_power_apply_links()` then moves it to +8). It also covers Find's
STBY list, Inject mode and the Inject connect. Once any band is ACTIVE, the wake flood rides its
+8 dBm adverts and STANDBY bands never relay, so band-to-band propagation is unaffected. The
audit (2026-09-25) added the rescue-start consequence; the trade is ≈ 1.5–2 µA against ≈ 20 %
less indoor reach for that first contact. Reverting is one constant (`TX_DBM_STANDBY 8`).

**Measured: PENDING.** Hardware checks: `?` shows `tx_dbm=5` in STANDBY and `tx_dbm=8` after `w`,
after `i`, and after a reboot with the SOS latch set (2026-09-25, after the flash: `tx_dbm=5` read back in
STANDBY; the `w`/`i`/latch checks need battery power, not the Mac's USB). A phone still discovers a STANDBY band
through the glass door that killed −12 dBm.

## CH-17 — HR plausibility floor 30 → 20 BPM; window may stretch to 15 s to confirm it

**Commits `1b51094` + audit `0f96128` · merged `b6e781f` · flashed 2026-09-25 on SOTE-7449FB (`band_nrf52_active_buzzer`) · ACTIVE only**

**What:** the inter-beat window widens from 300–2000 ms to 300–3000 ms (floor 30 → 20 BPM,
`HR_PEAK_MAX_INTERVAL_MS`), because deep hypothermia drops the heart below 30 BPM. The firmware
publishes from the FIRST accepted interval of a window, so an interval in the new 2000–3000 ms band
(also what one missed beat at 40–60 BPM produces) only publishes once the next interval is slow
too and agrees within 25 %. While such a candidate is pending, the window may run up to 5 s past
its 10 s (`HR_SLOW_CONFIRM_EXTENSION_MS`), so the confirming beat fits even when the first beat
after settling was missed. **Audit fix (2026-09-25, its own commit):** the grace is also granted
while the window's FIRST detected beat still awaits a ≥ 20 BPM partner (last beat ≤ 3000 ms + 40 ms
drain slack ago). With the first beat missed at 20 BPM the candidate could form just after the
10 s check, so the candidate-only rule had zero margin (no reading at 0.6–2.6 % of
first-beat phases, depending on detector lag); a 1 ms phase sweep with 0/60/120 ms detector lag now covers every case.

**Expected effect (estimate — not measured):** the only power lever is the window extension.
- Unworn band, no contact, or no pulse detected: no beat and no candidate, so the window still
  ends at 10 s. **No change.** This covers every bench run so far.
- A worn window whose ONLY detected beat falls in its last ~3 s (a slow pulse's first beat, or a
  late spurious one) now runs until that beat's partner is overdue: ≤ 3.04 s past the beat, never
  past 15 s. A lone beat earlier in the window extends nothing.
- Normal pulse (≥ 30 BPM): the window still ends at the first interval (~2–3 s). No change.
- Bradycardic wearer (< 30 BPM): previously every window ran the full 10 s and published nothing.
  Now a clean 20–30 BPM pulse confirms at ~5–10 s, so windows get *shorter*. Only a candidate
  still pending at 10 s stretches to ≤ 15 s. Worst case +5 s per 600 s = +0.8 % HR duty. CH-09's
  estimate prices HR duty at ≈ 0.09–0.12 mA per percent, so that is ≤ ≈ 0.1 mA, and only for that
  wearer.
- Net for the bench protocol (unworn, dark): 0.

**Measured: PENDING** — not isolable by the two-test protocol (unworn by design). What needs
hardware: PBA detecting 20–30 BPM at all (see AGENT.md, MAX30102 semantics: its ≈1 Hz DC-removal
high-pass takes ≈10 dB off a 20 BPM fundamental), best checked with a PPG simulator at 20/25/30/40
BPM, and `HR_LOG=1` showing `accepted=` pairs.

## CH-18 — OPTION: STANDBY wake sniff 160 ms every 4 s → every 20 s (separate env, not default)

**Commits `5729ef2` + audit `5a9083b` · merged `b6e781f` · this env is NOT flashed (the prototype runs the default env) · applies ONLY to
builds of `band_nrf52_active_buzzer_wake20`; every other env is unchanged**

**What:** `-D BAND_WAKE_SNIFF_20S` sets the STANDBY scan interval to 20 000 ms; the 160 ms window,
the guaranteed-catch bound against the 150 ms ENGAGED/INJECT advert interval, is unchanged. To keep
the wake-flood guarantee for late-arriving neighbours, the same flag stretches the BEACON-tier
burst: `SOS_BURST_MS` 4.5 → 20.5 s, which outlasts a 20 160 ms sniff cycle, and
`SOS_BURST_PERIOD_MS` 30 → 135 s, so BEACON still advertises fast ≈ 15 % of the time (15.0 → 15.2
%). The flag also lengthens a reset band's wake re-arm (`SOS_REARM_QUIET_MS`) from 60 to 180 s:
the re-arm must outlast the longest gap between two guaranteed hears of a BEACON neighbour (one
burst period plus one sniff cycle, 135 + 20.16 s here), or the neighbour's next burst undoes a
confirmed RESET. The 2026-09-25 audit found that gap; before the fix a reset band next to a BEACON
neighbour was re-woken within minutes on this env. `static_assert`s enforce burst > sniff cycle,
re-arm > burst period + sniff cycle, and interval ≤ the SoftDevice limit (40.96 s) in every
configuration. `?` reports `wake_sniff=160/20000ms`, so a capture names the variant, since
`build=` does not name the env.

**Expected effect (estimate — not measured):**
- STANDBY RX duty 4.0 % → 0.8 %. RX current: **6.26 mA** in the nRF52840 PS v1.1 §5.2 system
  figure (1 Mbps, DC/DC, HFXO running), which is the figure the thesis energy budget uses (Ch. 5 /
  Ch. 10); 4.6 mA is the radio peripheral alone (§6.20). The sniff therefore averages ≈ 250 µA →
  ≈ 50 µA, **≈ −0.2 mA** (≈ −0.15 mA with the radio-only figure), plus fewer CPU wake-ups. Against
  the ≈ 0.25 mA STANDBY *firmware* estimate from the 2026-09-03 Test #3 review (Battery Lifespan
  Tests in Notion; BENCH-TESTS.md once those notes are committed), that is the largest remaining
  STANDBY **firmware** lever. It is not the largest STANDBY load on the prototype: the measured
  ≈ 1.1 mA there is mostly hardware parasitics (gauge-breakout LED, harvester path). It is also at
  the edge of what the daily-life %/h method resolves (≈ 0.06–0.08 %/h of 250 mAh); a PPK2 trace
  resolves it directly.
- ACTIVE: the BEACON burst share barely moves (15.0 → 15.2 %). ≈ 0.
- **Cost, from geometry (estimate):** an ENGAGED/INJECT advertiser is caught on the first sniff
  after it starts, so per hop the flood takes about half an interval on average and one interval
  at worst. That is ≈ 2 s / ≈ 4.2 s today → **≈ 10 s / ≈ 20.2 s**, 5× slower. The hand-off's "≈ 10×"
  compares against the pre-M5 2 s interval. Over 8 hops: ≈ 16 s / ≈ 33 s → ≈ 80 s / ≈ 161 s. The
  flood itself is not TTL-limited, so deeper chains scale the same way. A STANDBY band arriving
  next to a BEACON-tier band is woken within ≤ ≈ 155 s instead of ≤ ≈ 34 s. After a confirmed
  RESET, a band ignores a new SOS until it has heard no ACTIVE neighbour for 180 s (60 s by
  default).

**Measured: PENDING** — needs its own daily-life run on this env. It is a different build, so it
gets its own test pair per the protocol.

## CH-19 — USB plug/unplug chime; development LED latched dark on audible builds

**Commit `1b2127e` (2026-09-30) · env `band_nrf52_active_buzzer` · flashed 2026-09-30 10:04 on
`SOTE-7449FB` (boot 82) · the build of the Gen 3 pair (Test #5 daily life, Test #6 catastrophe)**

**What:** (1) The actuator now also plays three 50 ms beeps on USB plug-in and two on unplug,
driven by the nRF52840's VBUSDETECT, which is read once per `loop()` pass (one SoftDevice call, no
timer, no extra wake-up). The loop polls at 5 ms only while a chime plays (≤ 310 ms), and a
LittleFS `/usb` marker is written once per edge. (2) Every audible build latches the board LED
pin (P0.15) LOW as the first act of `setup()`. It never lit on these builds before either, because
nothing ever drove it, so this is a guarantee, not a saving. `?` reads the pin back as
`led=held-low`.

**Expected effect (estimate):** ≈ 0 on any battery-only run. The chime fires only at USB edges:
once at the unplug that starts a run, one 180 ms burst. The per-pass VBUS read is microseconds
against a 50 ms STANDBY loop poll. The LED latch changes no current.

**Measured:** bundled into Test #5 with everything else that differs from `3dbe811` (CH-15 …
CH-17, the D30 → D1 buzzer pin move in `0d47ebd`). Of those, only CH-16 (STANDBY TX +8 → +5 dBm,
≈ −2 µA) touches the STANDBY budget, and it sits below the %/h method's resolution. So Test #5's
dark slope is, to within that resolution, the Gen 2 STANDBY firmware plus whatever hardware stays
in line (see BENCH-TESTS.md, Test #5 — the harvester-path leak is still unlocated).
**Test #6 (SOS, pulled 2026-10-12):** bundled the same way. In ACTIVE only CH-17 differs from
`3dbe811`, and it is ≈ 0 unworn. The run measured 0.448 %/h in 80 → 58 %, against Gen 2's
0.441 %/h, so the bundle shows no SOS cost, as expected. The chime fired once at the run's
unplug and the LED latch changes no current.


## CH-20 — Audit fixes: BEACON burst flag, idle STANDBY poll 50 → 100 ms, low-battery cadence kept across recovery

**Commit: PENDING (branch `claude/nice-euler-nze622`, audit 2026-10-19) · env
`band_nrf52_active_buzzer` · not yet flashed**

**What:** (1) The BEACON-tier wake-flood burst is tracked by an explicit flag instead of a
0-valued deadline. The old signed compare read that sentinel as "burst running" once `millis()`
passed 2^31 — **24.85 days of uptime, which a daily-life STANDBY band reaches without ever
rebooting** — so a band entering BEACON after that advertised at the FAST interval (100 ms, not
400 ms) for the next 24.85 days and never scheduled a burst. No bench run could see it: every run
starts from a fresh flash. (2) The idle STANDBY loop poll relaxes from 50 ms to 100 ms. 50 ms was
kept so the low-battery warning's 100 ms phases resolved from the idle poll; the burst now counts
as `feedback_busy` (5 ms poll while it plays, ≤ 500 ms every 10 min), so nothing else needs the
20 wake-ups/s. The wake-sniff promotion (`req_wake` → ACTIVE) and the USB 150 ms debounce each gain
at most one poll of latency (≤ 100 ms per hop on the flood's ~2 s avg / 4 s worst case). (3) The
low-battery warning keeps its 10-min cadence anchor across a recovery above 12 %, so a SOC
flickering 12 ↔ 13 % (the gauge rounds half-up and is polled every 60 s) no longer plays the
three-beep burst every minute; a re-entry after a longer recovery still warns at once.

**Expected effect (estimate):** (1) only matters past 24.85 days of uptime, then restores BEACON's
intended advertising duty (100 → 400 ms adverts ≈ −4× TX events, the CH-12 saving that was being
lost). (2) STANDBY: half the idle CPU wake-ups, ≈ 2–4 µA (each pass is ~100 µs of CPU at a few mA);
below the %/h method's resolution, worth having because the daily-life budget is a sum of such
terms. (3) ≈ 0 except on a flickering cell near empty, where it removes up to nine extra bursts
per 10 min (≈ 30 mA × 150 ms each on the active buzzer).

**Measured:** PENDING — bundle for the next daily-life run (2) and the next catastrophe run (1,
only if the run passes 24.85 days, which none will: treat (1) as verified by `?` showing `BEACON`
without `(burst)` outside the 4.5 s / 30 s bursts).

## What the next SOS run must record

So this file can be completed rather than guessed at:

- Commit SHA, branch, PlatformIO `-e` environment, and the `feedback=` actuator from `?`
- `dcdc=` from the first `?` — **`0/0` or the run does not measure CH-11**
- `sos_tier=` observed transitioning ENGAGED → BEACON at ~10 min (confirms CH-12 armed)
- `max17048=` / `battery_failures=` — whether percentages are gauge or SAADC estimate (CH-08)
- Start and end battery %, and the elapsed hours, so %/h is quoted with its curve region
- Whether the band was worn (a real pulse changes HR window duration, hence CH-09's real cost)

### Recorded for Test #4 (pulled 2026-09-03 08:11)

| Item | Reading |
|---|---|
| Build | `3dbe811`, `main`, `band_nrf52_active_buzzer`, `feedback=active-buzzer-dc pin=D30 output=off` |
| `dcdc=` | `0/0` at arming **and** at the pull — the run measured CH-11 |
| `sos_tier=` | **not observed during the run.** The board rebooted when USB was plugged in, so the pull-time `ENGAGED` belongs to a 10-min-old boot; the ENGAGED → BEACON transition is unverified for the run (CH-12 armed by code, not confirmed by observation) |
| `max17048=` | **alive for the run** — the pre-run USB rows log 83/86 % where the SAADC path returns 255, and the run's `pct` is monotonic and 8–11 points off the SAADC curve; **dead on the pull-time boot** (`unavailable failures=11`). Percentages are gauge SOC (CH-08 provenance), the first run for which that is true |
| Start / end / elapsed | 90 % → 58 % over 70.3 h (t = 10 … 4230 min), 4122 → 3902 mV; stopped by the operator, not depleted |
| Worn | no, per the armed plan (the plug-in reboot erased the run's HR counters, so this is by protocol, not proven from the capture as in Test #2) |
| Light | dark, per plan; not instrumented |

### Recorded for Test #6 (pulled 2026-10-12 11:10)

| Item | Reading |
|---|---|
| Build | `1b2127e`, `main`, `band_nrf52_active_buzzer`, `feedback=active-buzzer-dc pin=D1 output=off`, `led=held-low` |
| `dcdc=` | `0/0` at the pull (same boot 82 as the arming and Test #5, no reboot) |
| `sos_tier=` | `ENGAGED` at the pull, re-armed by the phone's GATT contact while the band was being handled at the end. The ENGAGED → BEACON transition was not observed during the run, so CH-12 is again armed by code, not confirmed by observation |
| `max17048=` | `0x0012`, `battery_failures=0`, no 255 row: gauge SOC for the whole run |
| Start / end / elapsed | 84 % → 8 % (7.96 % at 11:09:28) over **122.5 h** by the Mac's clock (07.10. 08:38:07 → 12.10. 11:09:39); 38 % at 96 h; stopped by the operator, not depleted |
| Worn | no, per the plan. The pull's `bpm=64 hr_age_s=109` is end-of-run handling (≈ 11:08), not the run |
| Light | dark, per plan; not instrumented. Harvester connected |
| Time base | the log's 10-min clock ran 59 min slow (0.81 %) over the run; durations use the Mac's clock |

**A build's ledger entry is only complete when BOTH of its tests are in.** Per the bench
protocol (BENCH-TESTS.md), each firmware gets exactly two runs — daily life (STANDBY + solar,
~1.7–2 h/day sun) and catastrophe (SOS, dark) — and no third run exists to settle a question the
pair leaves open. So when filling in a `Measured:` line here:

- Say **which of the two runs** produced the number. A change that affects both states (CH-11
  DC/DC) has a value from each; a change that only touches ACTIVE (CH-09, CH-10, CH-12) is
  measured by the catastrophe run alone and is **unmeasured in STANDBY** — write that, don't
  leave it implied.
- If only one of the pair has run, mark the entry **partially measured** and name the missing
  half. Do not let a single run read as a complete characterisation of the build.
- Results are compared **generation to generation** (Gen 1 = pre-optimisation baseline,
  Gen 2 = M5 round 2). Gen 1's two runs came from two builds in the same pre-M5 lineage
  (`a52138a`, `0952024`); grouping them as the baseline generation is the intended framing, but
  **never write that they shared a build** — see BENCH-TESTS.md for why the misattribution would
  also understate the baseline.
