# Conservative battery optimization pass

Date: 2026-07-30  
Status: code and automated builds complete; physical energy/radio/sensor validation still required before deployment.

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
2. **Contain MAX30102 fault power.** I²C configure/wake/FIFO failures now make a best-effort SHDN write. A failed shutdown gets only one deferred retry outside ACTIVE, avoiding an endless missing-sensor poll. Reset completion is explicitly verified before configuration continues. A boot-time sensor transaction was deliberately rejected because this framework's unbounded `Wire` wait could delay persistence and BLE startup; guaranteed reset containment needs a bounded bus driver or verified hardware power/reset control.
3. **Remove recurring production USB diagnostics from the control loop.** MAX30102 loop-path logs are compile-time disabled by default with `HR_LOG=0`. This prevents a connected but non-draining USB CDC host from filling its FIFO and stalling loop-level sensing/relay scheduling. Bench logging remains available with `-D HR_LOG=1`.

### iOS app

1. **Gate the second Inject scanner.** Its scan and 1 Hz reachability task now run only while Inject is visible or genuine GATT/advert-confirmation work remains. Leaving Inject never discards drafts, models, queued writes, retries, or confirmations; activity stops automatically once the work drains. Background completion also stops it immediately.
2. **Prioritize queued SOS work.** A wake burst is moved ahead of queued pings, and queued automatic identity reads are discarded so they can re-arm from later ACTIVE advertisements.
3. **Deduplicate automatic identity reads.** The same peripheral cannot accumulate repeated reads while an earlier read is in flight or queued.
4. **Preserve callback safety.** Independent review identified forced in-flight preemption as unsafe because CoreBluetooth callbacks have no operation-generation token. That preemption was removed. The current operation retains its existing six-second bound; queued wake operations still take priority afterward.
5. **Stop the no-op AR poller in pedometer mode.** The 10 Hz pose task now exists only while ARKit is the active pose source and is cancelled if AR fails over to pedometer localization. Pedometer, motion, heading/location, RSSI intake, solving, persistence, and survey continuity are unchanged.

Build metadata is now `BETA 1.14.3`.

## Deliberately unchanged

To avoid weakening rescue behavior, this pass does **not** change:

- +8 dBm transmit power
- STANDBY or ACTIVE scan interval/window
- advertising intervals or emergency advertising
- relay TTL, probability, queue, backoff, train duration, or own-beacon fairness
- MAX30102 red/IR mode, LED currents, 100 Hz sample rate, FIFO cadence, beat algorithm, or presence thresholds
- BLE duplicate-observation behavior used for RSSI/localization
- ARKit, motion, GPS, survey sampling, solver, persistence, or crash-recovery behavior
- GATT UUIDs, manufacturer payload, command bytes, or identity format
- DC/DC configuration (hardware topology/startup ordering remains unverified)
- boot-time MAX30102 probing or a claim of guaranteed SHDN on a hard-stuck I²C bus

## Automated verification

- Firmware: a clean PlatformIO `band_nrf52` build succeeds for `adafruit_feather_nrf52840` with the pinned Nordic platform and MAX3010x library (17,472 B RAM; 140,680 B flash). The two warnings are inside the pinned upstream SparkFun library.
- BLE contract: all 4 test groups / 10 vectors pass.
- iOS: private GitHub Actions macOS/Xcode simulator build workflow added; baseline and final changed-source builds succeed with Xcode 26.5. Final run: <https://github.com/cherrycherry110/Soteria/actions/runs/30553289297>. The only observed warnings are destination-selection noise and the repository-documented AppIntents metadata warning. The checked-in workflow is manual-only to bound private-repository macOS usage.
- Critical macro comparison against the checkpoint shows no radio, relay, advertising, sensing, or timing constant changes; only the new `HR_LOG` compile-time diagnostics gate was added.

## Required physical validation before deployment

1. Measure checkpoint and candidate firmware on the same board/battery using a Nordic PPK2 or equivalent: STANDBY, ACTIVE, INJECT strobe, find-me, sensor absent, worn/contact, and induced I²C fault.
2. Verify LED polarity, dim ACTIVE level, strobe/find-me visibility, and transition glitches on the actual AYWHP/target PCB.
3. Verify MAX30102 worn-device acquisition, unplug/replug recovery, fault shutdown, and no loss of samples after recovery. The optical result is not clinical proof of life.
4. On a physical iPhone, test Find↔Inject lifecycle, foreground/background, Bluetooth power cycling, every GATT stage/retry/confirmation, SOS while identity/ping work is queued, Live Activity, and survey continuity.
5. Re-run range, wake-flood, relay, interference, and localization scenarios even though their constants were intentionally untouched.
6. Run a full battery discharge test. No 96-hour runtime or current saving is claimed until measured on hardware.

## AI assistance disclosure

Hermes Agent (GPT-5.6 Sol) performed the source audit, proposed and implemented the isolated code changes, operated local Git/build/test tools, configured the private macOS CI build, and ran independent subagent reviews. The user remains the author and must critically verify the code, physical behavior, measurements, and any thesis claims before use or submission.
