# Conservative battery optimization pass

Date: 2026-07-30; current-candidate update: 2026-08-01
Status: the preserved 2026-07-30 artifact was flashed and baseline-verified. The later branch
candidate is a separate, unflashed source/build candidate; physical fault injection and device
validation remain required before deployment.

## Recovery checkpoint

The exact tracked tree that existed before battery work is retained in the private GitHub repository under both:

- branch `checkpoint/pre-battery-optimization-20260730`
- annotated tag `pre-battery-optimization-20260730`

The optimization work is isolated on `perf/battery-safe-optimizations` and draft PR #1. `main` has not been changed or merged.

A non-destructive restore can be created with:

```bash
git fetch origin --tags
git switch -c recovery/pre-battery-optimization pre-battery-optimization-20260730
```

Local belt-and-suspenders records of the original index/worktree distinction are also retained at:

- `/home/cherry/.local/share/soteria-recovery/HRM-pre-battery-status-20260730T140022Z.txt`
- `/home/cherry/.local/share/soteria-recovery/HRM-pre-battery-staged-20260730T140022Z.patch`
- `/home/cherry/.local/share/soteria-recovery/HRM-pre-battery-unstaged-20260730T140022Z.patch`

## Implemented changes

### nRF52840 firmware

1. **Release idle LED PWM hardware.** The firmware now owns a hardware-PWM instance only for a genuinely dim intermediate level. At duty endpoints 0 and 255 it disconnects, stops, and releases PWM, then drives the LED digitally. STANDBY, INJECT strobe off-phases, and find-me off-phases no longer leave PWM enabled. ACTIVE's existing dim indication is unchanged.
2. **Contain MAX30102 fault power and bound the shared bus.** I²C configure/wake/FIFO failures now make a best-effort SHDN write. A failed shutdown gets only one deferred retry outside ACTIVE, avoiding an endless missing-sensor poll. Reset completion is explicitly verified before configuration continues. The pinned Adafruit nRF52 `TwoWire` implementation is now vendored with finite 5 ms TWIM-event deadlines; timeout recovery RESUMEs a potentially suspended controller before bounded STOP, disables/reinitializes TWIM, and performs a bounded nine-clock bus-clear attempt for both MAX30102 and MAX17048 calls. Pre-START line-low detection gets one bounded clear attempt per continuous fault episode, rather than permanently bypassing recovery or pulsing a hard short forever. Optional probing still remains behind persisted safety state and live BLE.
3. **Remove recurring production USB diagnostics from the control loop.** MAX30102 loop-path logs are compile-time disabled by default with `HR_LOG=0`. This prevents a connected but non-draining USB CDC host from filling its FIFO and stalling loop-level sensing/relay scheduling. Bench logging remains available with `-D HR_LOG=1`.
4. **Replace the battery placeholder with MAX17048 telemetry.** The firmware verifies VERSION at I²C address `0x36`, decodes VCELL and 8.8-fixed-point SOC without resetting or QuickStarting the gauge, validates one-cell-LiPo bounds, and advertises a rounded 0–100 percentage at the existing manufacturer-data offset 10. It starts the optional probe only after persisted SOS state and BLE are live, samples once per minute, uses the bounded shared-bus implementation above, and publishes `0xFF` after three failed/implausible reads. A serial status query reports percentage, voltage, and gauge version.

### iOS app

1. **Gate the second Inject scanner.** Its scan and 1 Hz reachability task now run only while Inject is visible or genuine GATT/advert-confirmation work remains. Leaving Inject never discards drafts, models, queued writes, retries, or confirmations; activity stops automatically once the work drains. Background completion also stops it immediately.
2. **Prioritize queued SOS work.** A wake burst is moved ahead of queued pings, and queued automatic identity reads are discarded so they can re-arm from later ACTIVE advertisements.
3. **Deduplicate automatic identity reads.** The same peripheral cannot accumulate repeated reads while an earlier read is in flight or queued.
4. **Preserve callback safety.** Independent review identified forced in-flight preemption as unsafe because CoreBluetooth callbacks have no operation-generation token. That preemption was removed. The current operation retains its existing six-second bound; queued wake operations still take priority afterward.
5. **Stop the no-op AR poller in pedometer mode.** The 10 Hz pose task now exists only while ARKit is the active pose source and is cancelled if AR fails over to pedometer localization. Pedometer, motion, heading/location, RSSI intake, solving, persistence, and survey continuity are unchanged.
6. **Clear stale and malformed battery telemetry.** Both app scanners now treat any non-percentage byte (`101...255`, including the firmware's `0xFF` sentinel) as unknown and replace any previous percentage with `nil`; the UI then shows the empty-battery warning affordance instead of stale or impossible SOC.

Build metadata for that pass was `BETA 1.14.5`.

## Later Codebase 7–10 changes (2026-08-01)

These are a new, unmeasured candidate rather than evidence about the preserved/flashed battery
baseline below. ACTIVE now duty-cycles MAX30102 in a bounded immediate/60-second schedule; the BLE
BAND packet is 23 bytes so uint32 measurement age continues beyond the legacy 254-second cap; and
the iOS clock remains live for unreachable rows. The Find-mode map control now enters 300 ms before
the SOS dome; emergency wake signalling remains immediate. None of those later source changes alters MAX17048 model configuration,
QuickStart/reset behavior, charge settings, `CMD_BLINK`, or the approved 50 ms ON / 150 ms OFF /
10,000 ms Find Me window. Firmware current reduction and acoustic/phone behavior remain physical
validation gates until measured on the current candidate.

The producer sequence now advances before every state-transition advertisement,
so ACTIVE BPM `N` → STANDBY/INJECT BPM `0` cannot reuse a generation the app must
reject as a duplicate. The one-byte boot field remains a random stream token,
not an ordered epoch. The app therefore persists both accepted and candidate
stream state: after a boot-token change or a stale receive gap, non-legacy
vitals remain quarantined until the producer supplies at least two forward
observations spanning the full 10-second display-staleness window. STANDBY and
INJECT refresh the existing liveness counter on their low-rate ticks even while
BPM remains zero, so a genuine newer inactive generation can complete
quarantine without turning each tick into a new relay generation. Frozen
12-byte packets use their 8-bit liveness counter with half-range rollover
ordering; stale presentation is also recomputed before restored rows are first published. This policy covers
the product's bounded natural relay/OS queueing model (`RELAY_STALE_MS` is 2
seconds); the BLE manufacturer-data protocol is unauthenticated and does not
claim protection against deliberate long-duration RF recording/replay.

Backward-compatible restore now treats snapshots that predate persisted heart-freshness state as
untrusted: a recent row-reception timestamp alone cannot retain BPM without a separately fresh BPM
update timestamp. Modern and legacy restored rows are normalized before publication, including the
raw last-contact value used by unreachable rows and session export. Heart
timestamps from the future after a wall-clock rollback fail closed and are invalidated so they
cannot revive when wall time later catches up; any persisted candidate with a future progress
timestamp is rebased to the first coherent
post-rollback observation and must complete the normal two-forward-observation, 10-second
quarantine before either live or last-contact vitals can reappear.

The current candidate self-identifies as `BETA 1.16.1`.

## Deliberately unchanged by the 2026-07-30 battery pass

To avoid weakening rescue behavior, this pass does **not** change:

- +8 dBm transmit power
- STANDBY or ACTIVE scan interval/window
- advertising intervals or emergency advertising
- relay TTL, probability, queue, backoff, train duration, or own-beacon fairness
- MAX30102 red/IR mode, LED currents, 100 Hz sample rate, FIFO cadence, beat algorithm, or presence thresholds
- BLE duplicate-observation behavior used for RSSI/localization
- ARKit, motion, GPS, survey sampling, solver, persistence, or crash-recovery behavior
- GATT UUIDs, manufacturer-payload layout/length, command bytes, or identity format (offset 10 now carries the real gauge value instead of the placeholder)
- DC/DC configuration (hardware topology/startup ordering remains unverified)
- boot-time MAX30102 probing, shared physical-bus topology, or a claim that software recovery can restore sensing through a hard electrical SDA/SCL short

## Automated verification

### Current Codebase 7–10 source candidate

- Host contracts: `pytest` reports 21/21 passing; the direct contract runner reports 17/17 groups and 10 vectors; all eight strict C++ helper suites pass.
- Firmware: all four supported environments build successfully — development LED, 4 kHz passive-piezo baseline, 1.25 kHz passive-piezo evaluation, and switched-DC active buzzer. These are build results, not installed acoustic or power measurements.
- iOS: the dependency-free Swift freshness replay/quarantine test and the full Xcode 26.5 simulator build passed on exact source commit `d1d12b7b1707db158f663af9961aa47293a14914` in GitHub Actions run <https://github.com/cherrycherry110/Soteria/actions/runs/30695300454>.
- Cross-layer packet guards cover 12-, 19-, and 23-byte compatibility, uncapped measurement age, persisted accepted/candidate producer state, bounded natural-replay quarantine with sustained progress, inactive liveness without relay-generation churn, legacy nil-freshness migration across live and last-contact presentation, wall-clock rollback fail-closed recovery without exposing quarantined BPM/255 through unreachable rows or export, stale duplicate/relaunch rejection, state-transition generation advance before wire-BPM-zero clearing, and the three-byte legacy-advertising budget margin.

### Preserved 2026-07-30 battery candidate

- MAX17048 decoding host tests cover VERSION acceptance, VCELL conversion (including 32-bit-overflow protection), 8.8 SOC rounding/clamping, and invalid one-cell-LiPo samples.
- TWIM safety and fake-register tests execute the same terminal-finalization policy used by both production Wire paths, including early/late errors, required RESUME→STOP ordering from SUSPENDED, bounded STOP recovery, sticky-error clearing, post-error clean transactions, and fail-closed rejection of errored RX DMA data.
- The 2026-07-30 battery pass did not alter its checkpoint's radio, relay, advertising, sensing, or emergency timing constants. The later Codebase 7–10 candidate intentionally adds the separately documented HR schedule, 23-byte age, UI entrance order, and feedback variants.

The exact **flashed hardware-test candidate** is `firmware.hex`, SHA-256
`91db068ced067ccc4b31b01d4d7d275a016acbb93d7437421483e3cb58dd0c0f`. Clean and isolated
builds reproduce that HEX exactly. The preserved hardware-test files are
`HRM-Soteria-91db068c.hex` and `HRM-Soteria-91db068c.zip`; the packaged application BIN matches
the ELF extraction at SHA-256 `00c04128e2647fa39109c94b094b3a50495f7ab590b289f6c8df8677cfca8738`.
PlatformIO's generated ZIP embeds packaging metadata, so verify the preserved ZIP's own hash
`e83c3b26a60cf7ce58ba09e6f159204e7ef1553a906cbf184dc05fa9e347118f` immediately before DFU.

## Independent review reconciliation

Independent review rejected the earlier candidate because the pinned framework still busy-waited indefinitely after START; the SDA/SCL-high preflight did not bound that path. Follow-up review also found oversized controller/secondary receives could violate the ring buffer's sentinel slot, recovery re-enabled TWIM before reconnecting its pins, line-low preflight bypassed recoverable bus-clear clocks, and a zero HR retry sentinel stopped meaning “immediate” after 24.85 days of uptime. A later terminal-event review found two additional release blockers: final-byte DNACK could latch after the original SUSPEND decision without forcing STOP, and requestFrom could publish RXD.AMOUNT after an error or OVERRUN. The current source combines early and live post-terminal error observations in one tested outcome, issues RESUME before bounded STOP for any error discovered after SUSPENDED, and publishes zero RX bytes on every terminal error. Both real Wire paths execute the same fake-register-tested terminal finalizer; narrow source checks bind it to the live TWIM wrapper, validated RX publication, and finite STOP/SUSPEND helpers. It also retains bounded receive lengths in both modes, pins-before-enable reinitialization, one-shot line-low recovery, bounded timeout recovery, and an explicit zero-deadline policy. The MAX17048 VCELL path also carries target-compiled high-voltage static assertions over its existing 64-bit intermediate. The final ELF resolves `TwoWire::requestFrom()` and `TwoWire::endTransmission()` from the project object rather than pulling the archive implementation. This remains a **provisional source fix** until before-START and mid-transfer SDA/SCL fault injection demonstrates uninterrupted BLE/control-loop behavior on the real nRF52840.

Subsequent heart-freshness reviews blocked ancestor candidates for unchanged-generation BPM-zero
clearing, incomplete candidate persistence/progress, stale legacy snapshots with nil freshness
state, negative wall-clock elapsed time preserving stale vitals or wedging candidate recovery, and
untrusted values bypassing quarantine through the unreachable-row/session-export path. Each
software finding now has a macOS-executed green regression scenario; no failed compile-only Actions
run is treated as behavioral RED evidence. This is source/Simulator evidence only; it does not
change the physical-validation gates below.

## Live MAX17048 validation of the earlier flashed candidate

- PlatformIO serial DFU programmed the connected `SOTE-7449FB` successfully through `/dev/ttyACM0`; after moving the optional probe behind live BLE startup and flashing the advert-refresh build, status passed at 82%, 4.132 V, VERSION `0x0012`. That physically verified **pre-timeout-review** `firmware.hex` SHA-256 is `261d6a459015365a0266285713971de9da884f8621395161f5d6c8fc07f70129` (`firmware.zip`: `96b4b6cebddd9c61079a6e4d5e81f268574d9d4cd88403160e3f55807f21a445`). It is not the current source artifact and must not be treated as the deployment candidate.
- The firmware received a valid response at `0x36`, identifying MAX17048 VERSION `0x0012`.
- Consecutive live samples initially reported 69% at 4.068 V and then 70% at 4.088 V while USB was attached. The first eight-sample command exited 2 because its regex expected `boot=` before `state=`, while the valid status line prints `state=` first; this was a harness false negative, not a board failure. A corrected later eight-sample, 105-second stability window held the same boot ID (no reset) and produced valid readings from 74%/4.105 V to 75%/4.108 V.
- A separate Linux Bluetooth scan captured the band's manufacturer payload `ffff42414e440000ff0b46007449fb9f000000`; the shared contract parser decoded origin `7449FB`, STANDBY, and battery 70%. This verifies sensor read → firmware byte 10 → over-air BLE encoding.
- A direct multimeter comparison has not been performed by the agent, so absolute VCELL accuracy remains a physical bench check rather than a claimed measurement.

## Exact post-review candidate baseline

- On 2026-07-31, serial DFU validated and programmed the preserved `HRM-Soteria-91db068c.zip` into board `SOTE-7449FB` (USB serial `4F1E7794B18143A0`). The exact ZIP SHA-256 was `e83c3b26a60cf7ce58ba09e6f159204e7ef1553a906cbf184dc05fa9e347118f`; its `firmware.bin` matched the reviewed ELF extraction at `00c04128e2647fa39109c94b094b3a50495f7ab590b289f6c8df8677cfca8738`.
- Post-flash status reported boot 155, MAX17048 VERSION `0x0012`, 99%, 4.178 V, and `i2c_timeouts=0`. A fresh BLE scan captured `42414e4401ffff1663007449fb9b170000`; manufacturer-data byte 10 decoded to the same 99%.
- A ten-second serial liveness baseline returned 20/20 status queries with a 509.2 ms maximum gap and no I²C timeout. This is a baseline only: no SDA/SCL fault had yet been injected.

## Required physical validation before deployment

1. With the exact post-review artifact now flashed, inject SDA/SCL faults both before START and during an active transaction while observing uninterrupted BLE advertising, SOS/wake handling, relays, persistence, and retry backoff. Confirm a hard short degrades both shared-bus sensors to unavailable without freezing the control loop.
2. Measure checkpoint and candidate firmware on the same board/battery using a Nordic PPK2 or equivalent: STANDBY, ACTIVE, INJECT strobe, find-me, sensor absent, worn/contact, and induced I²C fault.
3. Verify LED polarity, dim ACTIVE level, strobe/find-me visibility, and transition glitches on the actual AYWHP/target PCB.
4. Compare MAX17048 VCELL with a direct multimeter reading at the battery, then verify SOC behavior through charge/discharge and gauge disconnect/recovery without hot-plugging live wiring.
5. Verify MAX30102 worn-device acquisition, unplug/replug recovery, fault shutdown, and no loss of samples after recovery. The optical result is not clinical proof of life.
6. On a physical iPhone, confirm that Find and Inject display the captured percentage, then test Find↔Inject lifecycle, foreground/background, Bluetooth power cycling, every GATT stage/retry/confirmation, SOS while identity/ping work is queued, Live Activity, and survey continuity.
7. Re-run range, wake-flood, relay, interference, and localization scenarios even though their constants were intentionally untouched.
8. Run a full battery discharge test. No 96-hour runtime or current saving is claimed until measured on hardware.

## AI assistance disclosure

Hermes Agent (GPT-5.6 Sol) performed the source audit, proposed and implemented the isolated code changes, operated local Git/build/test tools, configured the private macOS CI build, and ran independent subagent reviews. The user remains the author and must critically verify the code, physical behavior, measurements, and any thesis claims before use or submission.
