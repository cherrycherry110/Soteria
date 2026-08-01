# TestVectors — shared golden packets for the BLE advertising contract

The BLE contract (magic `BAND` / `BNDI` / `BNDN`) is implemented four times: the nRF52840
firmware builders (`01_Band_nRF52/src/main.cpp`), the two iOS scanners (`BLEScanner` +
`InjectScanner`), and the Mac-side bleak sniffers (`01_Band_nRF52/tools/`). This folder is the
single shared truth those implementations are checked against, so packet-layout drift fails a
test instead of surfacing as a garbled fleet.

`HRM-test-heart-measurement-freshness.swift` compiles together with the app's
dependency-free freshness state machine on the macOS CI runner. It verifies
that duplicate and out-of-order BLE generations cannot revive stale BPM,
trusted-stream sequence rollover remains forward progress, ambiguous boot or
post-gap streams must demonstrate coherent progress for one full stale window,
with at least two forward observations after the candidate packet,
candidate state survives relaunch, old Codable snapshots still decode, a
genuine age reset is accepted, and wire BPM `0` clears a visible reading only
when its producer generation is newer. It also covers sparse background
candidate delivery, STANDBY/INJECT zero recovery, stale restore presentation,
pre-freshness snapshot migration across live and frozen/export channels,
permanent invalidation of future-dated heart state after wall-clock rollback,
suppression of unaccepted BPM and malfunction values during fail-closed recovery
through the full quarantine, and natural reordering plus rollover for the frozen 12-byte packet's
8-bit liveness counter.

- **`ble_contract_vectors.json`** — golden packets, one per interesting case (all three magics,
  legacy 12-byte, current 23-byte full measurement age including an hours-old relayed value,
  sentinel BPM/battery values, relayed hops, fragment first/last, BNDN
  1-entry/3-entry). `on_air_hex` is the full manufacturer payload **including** the 2-byte
  company id `0xFFFF` — the firmware/CoreBluetooth view. bleak's view = strip the first
  2 bytes.
- **`test_contract_vectors.py`** — host-side harness, zero third-party dependencies:

  ```bash
  python3 TestVectors/test_contract_vectors.py    # or: pytest TestVectors/
  ```

  It checks (1) a reference parser written straight from the CLAUDE.md offset tables against
  every vector, (2) structural invariants (lengths, budgets, nibble packing, TTL range), and
  (3) the sniffers' real `decode()`/`classify()` (imported from `01_Band_nRF52/tools/`) against
  output mirrors built from the expected fields. A fourth source guard ensures both Swift
  ingestion paths clear stale SOC on battery `0xFF` and reject malformed values above 100; related
  SwiftUI guards retain the unavailable-gauge warning, full `RESET` label, opaque map backdrop,
  and one shared vertical centerline for every icon-only trailing toolbar control. A
  fifth guard keeps battery-only advertising updates from reapplying firmware state and keeps
  the optional boot probe behind live BLE startup. A sixth pins the low-battery threshold,
  cadence, SOS suppression, and feedback-actuator arbitration. Further guards reject direct
  unbounded TWIM
  event waits, verify each wait helper retains its deadline, bind both real Wire paths to the
  fake-register-tested terminal finalizer and unconditional RESUME→STOP MMIO adapters, publish only
  validated RX counts, bound EasyDMA reads to usable ring-buffer capacity, enforce unconditional
  state-valid recovery ordering, and require shared MAX17048/MAX30102
  fault propagation and backoff. The feedback guards preserve the exact Find Me envelope, switched
  DC for the active buzzer, the 4 kHz passive-piezo baseline, and the reproducible 1.25 kHz
  evaluation-only build.
  A producer-integration guard also requires every firmware state transition to
  advance the life-packet generation before clearing BPM outside ACTIVE, and
  requires periodic inactive liveness-counter refreshes so a genuine newer,
  static BPM-zero generation can recover after an app relaunch or stale gap
  without defeating sequence-based relay deduplication.

- **`HRM-test-max17048.cpp`** — dependency-free host tests for the firmware's shared MAX17048
  decoding helpers:

  ```bash
  g++ -std=c++11 -pedantic -Wall -Wextra -Werror \
    -I01_Band_nRF52/src TestVectors/HRM-test-max17048.cpp \
    -o /tmp/HRM-test-max17048 && /tmp/HRM-test-max17048
  ```

- **`HRM-test-low-battery-warning.cpp`** — dependency-free scheduler tests for the immediate
  three-pulse burst, ten-minute repeat, `millis()` rollover, recovery/re-arm behavior, ordinary and
  multi-week SOS suppression/preemption, preserved cadence before a warning is due, and integration
  with the real Find Me window:

  ```bash
  g++ -std=c++11 -pedantic -Wall -Wextra -Werror \
    TestVectors/HRM-test-low-battery-warning.cpp \
    -o /tmp/HRM-test-low-battery-warning && /tmp/HRM-test-low-battery-warning
  ```

- **`HRM-test-find-me-window.cpp`** — dependency-free Find Me timing tests covering an immediate
  50 ms ON / 150 ms OFF burst cadence, exact ten-second expiration, command restart, lifetime and
  burst-phase rollover, request-generation wrap, and permanent retirement after more than `2^31`
  milliseconds:

  ```bash
  g++ -std=c++11 -pedantic -Wall -Wextra -Werror \
    TestVectors/HRM-test-find-me-window.cpp \
    -o /tmp/HRM-test-find-me-window && /tmp/HRM-test-find-me-window
  ```

- **`HRM-test-heart-sensor-health.cpp`** — dependency-free host tests for the MAX30102
  connected/waiting/malfunction state machine: probation, transient-failure debounce,
  bounded recovery, hard-fault confirmation, and stable reconnect behavior:

  ```bash
  g++ -std=c++11 -pedantic -Wall -Wextra -Werror \
    TestVectors/HRM-test-heart-sensor-health.cpp \
    -o /tmp/HRM-test-heart-sensor-health && /tmp/HRM-test-heart-sensor-health
  ```

- **`HRM-test-heart-measurement-schedule.cpp`** — immediate first window, 60 s start-to-start
  cadence, 10 s timeout, success/timeout/reset behavior, sparse updates, and `millis()` rollover:

  ```bash
  g++ -std=c++11 -pedantic -Wall -Wextra -Werror \
    TestVectors/HRM-test-heart-measurement-schedule.cpp \
    -o /tmp/HRM-test-heart-measurement-schedule && /tmp/HRM-test-heart-measurement-schedule
  ```

- **`HRM-test-heart-measurement-clock.cpp`** — explicit unknown, millisecond carry, new-reading
  reset, rollover/sparse advancement, legacy 254 s cap versus full hours-old age, and saturating
  rather than wrapping to a false-recent value:

  ```bash
  g++ -std=c++11 -pedantic -Wall -Wextra -Werror \
    TestVectors/HRM-test-heart-measurement-clock.cpp \
    -o /tmp/HRM-test-heart-measurement-clock && /tmp/HRM-test-heart-measurement-clock
  ```

- **`HRM-test-twim-timeout.cpp`** — dependency-free tests for finite nRF52 TWIM deadline
  arithmetic, rollover behavior, the long-uptime immediate sentinel, controller/secondary
  receive-length clamping, and a fake-register execution of the production terminal finalizer:
  early/late errors, suspended-state RESUME→STOP ordering, STOP timeout/recovery,
  sticky-error clearing, clean-after-error,
  and fail-closed invalidation of full-count errored RX DMA data:

  ```bash
  g++ -std=c++11 -pedantic -Wall -Wextra -Werror \
    TestVectors/HRM-test-twim-timeout.cpp \
    -o /tmp/HRM-test-twim-timeout && /tmp/HRM-test-twim-timeout
  ```

**Not yet covered by direct host execution:** the Swift parsers and the complete firmware
builders. A future XCTest target and PlatformIO-native test should load this same JSON rather
than growing their own fixtures. The source guard above is deliberately narrower than XCTest.

**Rule:** any wire-contract change updates these vectors in the same change as the nRF52
firmware and both app scanners (per the lock-step rule in CLAUDE.md). If a sniffer's *output
formatting* changes cosmetically, update the small `mirror_*` functions in the harness.
