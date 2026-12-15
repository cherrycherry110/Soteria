//
//  InjectScanner.swift
//  Soteria — Inject mode
//
//  Scans for bands and pushes the wearer's identity into the band's GATT
//  identity characteristic. This is the former Soteria Inject app's scanner,
//  absorbed into Soteria as its Inject mode. It mirrors the discovery half of
//  the Find-side BLEScanner — same UUIDs, same manufacturer-adv parsing — but
//  trimmed to what an injector needs (no heart-rate, no SOS, no mesh keying:
//  bands are keyed by CBPeripheral and relayed foreign payloads are dropped).
//
//  It uses a SECOND CBCentralManager alongside the Find-side scanner.
//  That is deliberate: the two scanners have incompatible band models (mesh
//  originator-id keyed vs peripheral keyed) and battle-tested GATT queues —
//  merging them would risk both. iOS shares the underlying radio scan, but the
//  second parser/1 Hz maintenance loop still cost CPU: both are now gated to
//  Inject being visible or unfinished GATT/confirmation work.
//
//  The band has three states (broadcast in the adv state byte):
//    STANDBY (0x00) — radio asleep, ~3 s adv. Identity writes work but the
//                     connection takes seconds to establish.
//    INJECT  (0x02) — radio hot for setup. Fast adv, no HR sensor; buzzer beeps once in, twice out.
//                     The band auto-returns to STANDBY after a successful
//                     write, or after a 10 min idle timeout.
//    ACTIVE  (0x01) — full rescue mode (SOS). Identity writes are REFUSED
//                     (SOS lockout): the wearer's data must not change
//                     underneath a rescue. The UI hides the form here but
//                     offers the separately confirmed persistent-SOS reset.
//

import Foundation
import Combine
import CoreBluetooth

@MainActor
final class InjectScanner: NSObject, ObservableObject {
    static let bandServiceUUID  = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF0")
    static let commandCharUUID  = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF2")
    static let identityCharUUID = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF3")

    // Single-byte commands, mirrored in 01_Band_nRF52/src/main.cpp.
    private static let cmdWake:    UInt8 = 0x01
    private static let cmdBlink:   UInt8 = 0x02
    private static let cmdStandby: UInt8 = 0x03
    private static let cmdInject:  UInt8 = 0x04

    // Same thresholds as the Find-side scanner — keeps the two modes' UIs in
    // sync about what "reachable" / "lost" mean.
    private static let unreachableAfter: TimeInterval = 30
    private static let rssiWindow:       TimeInterval = 5
    private static let lostAfterActive:  TimeInterval = 5
    private static let lostAfterStandby: TimeInterval = 15
    // Cap on how long one queued GATT op may block the serial queue. iOS never
    // times out a pending connect on its own, so without this a connect to a
    // band that slipped out of range would wedge the queue forever — every
    // later op on any band queues behind it. 12 s (v1.5.1, was 6): a connect
    // can only begin on a RECEIVED advert, and Start Injection targets
    // STANDBY bands advertising every ~3 s — 6 s was barely two chances, and
    // healthy in-range bands timed out with "Band didn't respond" often
    // enough to be reported as a bug. (The Find scanner keeps 6 s: its ops
    // target fast-adv ACTIVE bands.)
    private static let opTimeout: TimeInterval = 12
    // How long to wait for a cancelled connection's didDisconnect before
    // force-advancing anyway (iOS doesn't guarantee the callback).
    private static let teardownGrace: TimeInterval = 1.5
    // nRF52 flash writes are deliberately deferred out of the BLE callback.
    // A successful GATT write therefore is not yet proof of persistence; wait
    // for the band's own advert to confirm STANDBY + the expected id bit.
    private static let identityConfirmationTimeout: TimeInterval = 10

    @Published private(set) var bands: [InjectBand] = []
    @Published private(set) var state: CBManagerState = .unknown
    @Published private(set) var isScanning = false
    @Published private(set) var injectionStatus: [UUID: InjectionStatus] = [:]

    private var central: CBCentralManager!
    private var bandsByID: [UUID: InjectBand] = [:]
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var rssiSamples: [UUID: [(Date, Int)]] = [:]

    // The merged app creates its one InjectScanner at launch (owned by
    // ContentView, alongside the Find scanner) but must not spend radio/CPU on
    // Inject work the operator cannot see. Activity is reconciled from three
    // facts: whether Inject is visible, whether the app is backgrounded, and
    // whether GATT/advert-confirmation work is unfinished. A mode flip never
    // tears down real work; once that work drains, the duplicate scan and 1 Hz
    // maintenance task stop automatically until Inject is shown again.
    private var activated = false
    private var modeActive = false
    private var inBackground = false

    // BLE ops (identity writes + single-byte commands) are serialized one at
    // a time: connect → discover → write → disconnect → next. The two op
    // kinds use different characteristics, which is why PendingOp carries the
    // target UUID and the bytes to write rather than the high-level intent.
    fileprivate struct PendingOp {
        let peripheral: CBPeripheral
        let characteristic: CBUUID
        let payload: Data
        let statusOnStart:    InjectionStatus?   // nil = don't touch status
        let statusOnSuccess:  InjectionStatus?
        // Transient-failure attempts left (v1.5.1). Status-tracked ops that
        // hit a timeout / failed connect / mid-op disconnect re-enqueue
        // themselves at the BACK of the queue instead of failing outright —
        // a bulk action (resetting a whole SOS fleet band by band) works
        // through every request until done, rather than permanently dropping
        // whichever bands hit a busy radio moment. See shouldRetry.
        var attemptsLeft: Int = 3
    }
    private var opQueue: [PendingOp] = []
    private var inflight: PendingOp?
    // True while the inflight op's connection is being torn down. The queue
    // does NOT advance until the disconnect is confirmed (or the grace timer
    // fires): advancing while the old connection is still alive lets its late
    // delegate callbacks execute against the NEXT op — which is how one
    // wearer's identity payload could land on another op's band.
    private var inflightFinishing = false
    private var opTimeoutTask: Task<Void, Never>?
    private var expectedIdentityAfterWrite: [UUID: Bool] = [:]
    private var identityConfirmationTasks: [UUID: Task<Void, Never>] = [:]
    // Coalesces per-advert publishes: at allow-duplicates scan rates ingest
    // fires tens of times/second, and republishing (sort + SwiftUI diff) on
    // each one saturates the main thread — visible as keystroke/DatePicker
    // stutter while typing into the inject form. Batch to ~5 fps instead.
    private var publishScheduled = false

    private var reachabilityTask: Task<Void, Never>?

    // CoreBluetooth delivers every delegate callback on this dedicated serial
    // queue instead of the main queue. At allow-duplicates scan rates a
    // mesh-active fleet showers the app with packets (relayed life packets,
    // "BNDI"/"BNDN" adverts) that this scanner parses and DROPS — with a .main
    // delegate queue every one of those drops was still a main-thread
    // dispatch, competing with typing into the inject form. Parsing/filtering
    // now runs off-main; only packets that survive hop to the MainActor.
    // (All delegate methods below are nonisolated and re-enter via
    // Task { @MainActor }, so no shared state is touched off-main.)
    private static let bleQueue = DispatchQueue(label: "Soteria.InjectBLE")

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: Self.bleQueue)
    }

    /// Enter/re-enter Inject mode. Starts the gated scan and maintenance loop
    /// (or arms them for centralManagerDidUpdateState if Bluetooth is off).
    func activate() {
        activated = true
        modeActive = true
        reconcileActivity()
    }

    /// Leaving Inject keeps any already-enqueued write or advert confirmation
    /// alive, but turns the duplicate scan/maintenance off as soon as idle.
    func deactivate() {
        modeActive = false
        reconcileActivity()
    }

    private var hasPendingWork: Bool {
        inflight != nil || !opQueue.isEmpty || !identityConfirmationTasks.isEmpty
    }

    private var shouldMonitor: Bool {
        activated && ((modeActive && !inBackground) || hasPendingWork)
    }

    private func reconcileActivity() {
        if shouldMonitor {
            startReachabilityLoop()
            startScanning()
        } else {
            stopScanning()
            reachabilityTask?.cancel()
            reachabilityTask = nil
        }
    }

    func startScanning() {
        guard shouldMonitor, central.state == .poweredOn else { return }
        if central.isScanning {
            isScanning = true
            return
        }
        central.scanForPeripherals(
            withServices: [Self.bandServiceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        isScanning = true
    }

    func stopScanning() {
        if central.isScanning { central.stopScan() }
        isScanning = false
    }

    /// Backgrounding. Keep the radio only while real GATT/advert confirmation
    /// work remains; reconcileActivity() stops it immediately when that work
    /// finishes, instead of waiting for another scene transition.
    func pauseForBackground() {
        inBackground = true
        reconcileActivity()
    }

    /// Foreground: resume only if Inject is visible or unfinished work exists.
    func resumeFromForeground() {
        inBackground = false
        reconcileActivity()
    }

    func refresh() {
        opTimeoutTask?.cancel()
        identityConfirmationTasks.values.forEach { $0.cancel() }
        identityConfirmationTasks.removeAll()
        expectedIdentityAfterWrite.removeAll()
        if let peripheral = inflight?.peripheral {
            peripheral.delegate = nil
            if peripheral.state != .disconnected {
                central.cancelPeripheralConnection(peripheral)
            }
        }
        inflight = nil
        inflightFinishing = false
        opQueue.removeAll()

        bandsByID.removeAll()
        peripheralsByID.removeAll()
        rssiSamples.removeAll()
        injectionStatus.removeAll()
        bands = []

        if central.isScanning { central.stopScan() }
        // Refresh is a visible Inject action; the activity gate restarts the
        // scan without changing the scene/background truth.
        reconcileActivity()
    }

    // MARK: - Public ops

    /// Tell a STANDBY band to enter INJECT — fast adv so the upcoming identity
    /// write can complete in well under a second. Status moves to .waking; the
    /// UI swaps that out for the real state once the adv state byte flips.
    func wakeForInject(band: InjectBand) {
        guard let peripheral = peripheralsByID[band.id] else {
            injectionStatus[band.id] = .failed(reason: "Band not in range")
            return
        }
        enqueue(PendingOp(
            peripheral: peripheral,
            characteristic: Self.commandCharUUID,
            payload: Data([Self.cmdInject]),
            statusOnStart:   .waking,
            statusOnSuccess: nil    // success is implicit when the adv state flips
        ))
    }

    /// Bail out of INJECT without writing anything — sends CMD_STANDBY.
    func cancelInject(band: InjectBand) {
        guard let peripheral = peripheralsByID[band.id] else { return }
        enqueue(PendingOp(
            peripheral: peripheral,
            characteristic: Self.commandCharUUID,
            payload: Data([Self.cmdStandby]),
            statusOnStart:   .cancelling,
            statusOnSuccess: nil
        ))
    }

    /// Confirmed rescue reset. CMD_STANDBY is also the firmware's durable SOS
    /// clear operation, so the next reboot remains in STBY instead of restoring
    /// ACTIVE. The UI asks for a second confirmation before calling this.
    func resetSOS(band: InjectBand) {
        guard band.state == .active,
              let peripheral = peripheralsByID[band.id] else { return }
        enqueue(PendingOp(
            peripheral: peripheral,
            characteristic: Self.commandCharUUID,
            payload: Data([Self.cmdStandby]),
            statusOnStart: .resettingSOS,
            statusOnSuccess: nil
        ))
    }

    /// Write the wearer's identity to the band's identity characteristic.
    /// The band saves to NVS and (if currently in INJECT) auto-returns to
    /// STANDBY — the UI catches that via the next adv packet.
    func inject(band: InjectBand, payload: Data) {
        guard let peripheral = peripheralsByID[band.id] else {
            injectionStatus[band.id] = .failed(reason: "Band not in range")
            return
        }
        enqueue(PendingOp(
            peripheral: peripheral,
            characteristic: Self.identityCharUUID,
            payload: payload,
            statusOnStart:   .sending,
            statusOnSuccess: .success(at: Date())
        ))
    }

    /// Wipe the band's stored identity — same channel as inject, just with
    /// an empty payload. The firmware treats a zero-length write as a clear
    /// and flips its adv id-present byte back to 0 so the band re-appears
    /// in the Open section.
    func clear(band: InjectBand) {
        guard let peripheral = peripheralsByID[band.id] else {
            injectionStatus[band.id] = .failed(reason: "Band not in range")
            return
        }
        enqueue(PendingOp(
            peripheral: peripheral,
            characteristic: Self.identityCharUUID,
            payload: Data(),
            statusOnStart:   .sending,
            statusOnSuccess: .success(at: Date())
        ))
    }

    /// Locate-this-band ping: writes CMD_BLINK to the command characteristic.
    /// The band starts ten seconds of short feedback-actuator bursts in any
    /// state, so the user can find a specific bracelet physically before
    /// deciding to inject.
    func ping(band: InjectBand) {
        guard let peripheral = peripheralsByID[band.id] else { return }
        enqueue(PendingOp(
            peripheral: peripheral,
            characteristic: Self.commandCharUUID,
            payload: Data([Self.cmdBlink]),
            statusOnStart:   nil,    // ping has its own status track
            statusOnSuccess: nil
        ))
    }

    func clearStatus(for id: UUID) {
        injectionStatus.removeValue(forKey: id)
    }

    // MARK: - Internals

    private func smoothedRssi(id: UUID, rawSample: Int, now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-Self.rssiWindow)
        var samples = (rssiSamples[id] ?? []).filter { $0.0 >= cutoff }
        // CoreBluetooth reports +127 when RSSI is unavailable; averaging it in
        // would drag the mean hugely positive and float the band to the top of
        // the signal sort. Drop the bogus sample; if it's all we have, record
        // a floor value so the band still carries a smoothed reading.
        if rawSample != 127 {
            samples.append((now, rawSample))
        } else if samples.isEmpty {
            samples.append((now, -100))
        }
        rssiSamples[id] = samples
        let sum = samples.reduce(0) { $0 + $1.1 }
        return sum / max(1, samples.count)
    }

    private func ingest(id: UUID,
                        name: String,
                        rssi: Int,
                        state: BandState,
                        hasIdentity: Bool,
                        battery: Int?,
                        batteryEstimated: Bool) {
        let now = Date()
        let previousState = bandsByID[id]?.state
        var band = bandsByID[id] ?? InjectBand(
            id: id, name: name, rssi: rssi,
            state: state,
            hasIdentity: hasIdentity,
            isReachable: true, isLost: false, lastSeen: now,
            battery: nil
        )
        band.name = name
        band.rssi = rssi
        band.state = state
        band.hasIdentity = hasIdentity
        band.isReachable = true
        band.isLost = false
        band.lastSeen = now
        // nil is meaningful: firmware publishes 0xFF after stale/failed gauge
        // reads, so replace any previous percentage instead of retaining it.
        band.battery = battery
        band.batteryEstimated = batteryEstimated

        bandsByID[id] = band

        // Clear .waking / .cancelling once the band's broadcast actually
        // reflects the new state. Done here (not in the write callback) so
        // the UI doesn't flicker green-then-grey-then-green if the adv hasn't
        // caught up yet.
        var activityNeedsReconcile = false
        if previousState != state {
            if previousState == .inject,
               state == .standby,
               case .sending = (injectionStatus[id] ?? .idle),
               expectedIdentityAfterWrite[id] == hasIdentity {
                identityConfirmationTasks[id]?.cancel()
                identityConfirmationTasks[id] = nil
                expectedIdentityAfterWrite[id] = nil
                injectionStatus[id] = .success(at: Date())
                activityNeedsReconcile = true
            }
            switch injectionStatus[id] {
            case .waking where state == .inject:      injectionStatus[id] = .idle
            // An SOS (Find mode's wake or serial `w`) can race the wake: the
            // band jumps to ACTIVE and the firmware IGNORES CMD_INJECT (SOS
            // lockout), so .inject will never arrive. Clear the transitional
            // status — the UI's ACTIVE lock label takes over from here.
            // Without this the row sticks on "Waking…" until a manual Refresh.
            case .waking where state == .active:      injectionStatus[id] = .idle
            case .cancelling where state == .standby: injectionStatus[id] = .idle
            case .cancelling where state == .active:  injectionStatus[id] = .idle
            case .resettingSOS where state == .standby: injectionStatus[id] = .idle
            default: break
            }
        }

        schedulePublish()
        if activityNeedsReconcile { reconcileActivity() }
    }

    // Per-advert publishes are coalesced to ~5 fps (see publishScheduled).
    // Reachability and op-status changes still publish immediately — they're
    // low-rate.
    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let self else { return }
            self.publishScheduled = false
            self.republishBands()
        }
    }

    private func republishBands() {
        let sorted = bandsByID.values.sorted { lhs, rhs in
            if lhs.isReachable != rhs.isReachable { return lhs.isReachable }
            if lhs.rssi != rhs.rssi { return lhs.rssi > rhs.rssi }
            // Deterministic tie-break: Dictionary.values order is unstable,
            // and equal-RSSI bands used to swap rows randomly between
            // publishes.
            return lhs.name < rhs.name
        }
        // The publish itself is what costs: every assignment re-diffs the
        // whole List and rebuilds the expanded inject form (TextFields,
        // DatePicker). Steady-state adv traffic — RSSI jitter within one bar,
        // lastSeen refreshes — changes nothing the UI would paint, so drop
        // those publishes entirely instead of just batching them.
        let unchanged = sorted.count == bands.count
            && zip(sorted, bands).allSatisfy { $0.isDisplayEquivalent(to: $1) }
        if !unchanged { bands = sorted }
    }

    private func startReachabilityLoop() {
        guard reachabilityTask == nil else { return }
        recomputeReachability()
        reachabilityTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.recomputeReachability()
            }
        }
    }

    private func recomputeReachability() {
        let now = Date()
        var changed = false
        for (id, band) in bandsByID {
            let elapsed = now.timeIntervalSince(band.lastSeen)
            let reachable = elapsed < Self.unreachableAfter
            // INJECT and ACTIVE both broadcast at the fast cadence, so they
            // share the shorter "lost" threshold.
            let fastAdvState = band.state == .active || band.state == .inject
            let lostThreshold = fastAdvState ? Self.lostAfterActive
                                             : Self.lostAfterStandby
            let lost = reachable && elapsed >= lostThreshold

            if band.isReachable != reachable || band.isLost != lost {
                var updated = band
                updated.isReachable = reachable
                updated.isLost = lost
                bandsByID[id] = updated
                changed = true
            }

            // Unreachable bands aren't shown in Inject mode, so once one has
            // been gone a while drop its records entirely — a long setup
            // session over a big fleet would otherwise grow these dictionaries
            // without bound. Everything rebuilds if the band comes back into
            // range.
            if !reachable && elapsed >= Self.unreachableAfter * 4 {
                bandsByID[id] = nil
                rssiSamples[id] = nil
                injectionStatus[id] = nil
                if inflight?.peripheral.identifier != id {
                    peripheralsByID[id] = nil
                }
                changed = true
            }
        }
        if changed { republishBands() }
    }

    fileprivate func enqueue(_ op: PendingOp) {
        if op.characteristic == Self.identityCharUUID {
            let id = op.peripheral.identifier
            identityConfirmationTasks[id]?.cancel()
            identityConfirmationTasks[id] = nil
            // Set this before connecting so an exceptionally fast
            // INJECT→STANDBY advert cannot beat didWriteValueFor back to the
            // MainActor and lose the durable confirmation transition.
            expectedIdentityAfterWrite[id] = !op.payload.isEmpty
        }
        if let start = op.statusOnStart {
            injectionStatus[op.peripheral.identifier] = start
        }
        opQueue.append(op)
        reconcileActivity()
        pumpQueue()
    }

    private func pumpQueue() {
        guard inflight == nil, !opQueue.isEmpty else { return }
        let next = opQueue.removeFirst()
        inflight = next
        inflightFinishing = false
        next.peripheral.delegate = self
        central.connect(next.peripheral, options: nil)
        armOpTimeout(for: next.peripheral.identifier, after: Self.opTimeout)
    }

    // iOS keeps a pending connect alive indefinitely and never fires
    // didFailToConnect for one that simply can't be reached, so we bound every
    // op ourselves: if the same op is still in flight after opTimeout, fail it
    // and tear the connection down; the queue advances once the disconnect is
    // confirmed (or after teardownGrace if the callback never comes).
    private func armOpTimeout(for peripheralID: UUID, after seconds: TimeInterval) {
        opTimeoutTask?.cancel()
        opTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  let stuck = self.inflight,
                  stuck.peripheral.identifier == peripheralID else { return }
            if self.inflightFinishing {
                // Teardown grace elapsed with no didDisconnect — force-advance.
                self.advanceQueue()
            } else {
                self.finishInflight(success: false,
                                    reason: "Band didn't respond — is it still in range?",
                                    retryable: true)
            }
        }
    }

    // Complete the current op: record its outcome, tear its connection down if
    // one is up, and only advance the queue once the peripheral is actually
    // disconnected. This guarantees at most ONE live connection/op at a time —
    // late callbacks from a torn-down connection can never be attributed to
    // the next op.
    fileprivate func finishInflight(success: Bool, reason: String? = nil,
                                    retryable: Bool = false) {
        guard let op = inflight else { return }
        let id = op.peripheral.identifier

        if !success, retryable, shouldRetry(op) {
            // Transient failure with attempts left and the band still in a
            // state the op applies to: silently re-enqueue at the BACK of the
            // queue (other bands get their turn first) and keep the
            // transitional status — the row's spinner keeps running instead
            // of surfacing a failure the operator would have to re-confirm
            // per band. Identity bookkeeping (expectedIdentityAfterWrite)
            // deliberately stays armed for the retry.
            var again = op
            again.attemptsLeft -= 1
            opQueue.append(again)
        } else if success, op.characteristic == Self.identityCharUUID {
            // Both firmware targets leave/return to STANDBY only after their
            // persistent identity transaction succeeds. The advertised
            // id-present bit distinguishes an inject/update from a clear.
            if case .success = (injectionStatus[id] ?? .idle) {
                // The confirming advert reached the MainActor first.
                expectedIdentityAfterWrite[id] = nil
            } else {
                let expected = expectedIdentityAfterWrite[id] ?? !op.payload.isEmpty
                expectedIdentityAfterWrite[id] = expected
                armIdentityConfirmation(for: id, expected: expected)
            }
        } else if success, let s = op.statusOnSuccess {
            injectionStatus[id] = s
        } else if !success, op.statusOnStart != nil {
            if op.characteristic == Self.identityCharUUID {
                identityConfirmationTasks[id]?.cancel()
                identityConfirmationTasks[id] = nil
                expectedIdentityAfterWrite[id] = nil
            }
            // Only ops on the injection status track report failures. A ping
            // (statusOnStart == nil) failing must NOT surface as a failed
            // injection on the band's row.
            injectionStatus[id] = .failed(reason: reason ?? "Write failed")
        }
        // success with no statusOnSuccess (e.g. wake/cancel commands) leaves
        // the status at .waking/.cancelling; it clears in ingest() once the
        // band's adv catches up.

        if op.peripheral.state == .connected || op.peripheral.state == .connecting {
            inflightFinishing = true
            central.cancelPeripheralConnection(op.peripheral)
            armOpTimeout(for: op.peripheral.identifier, after: Self.teardownGrace)
            return
        }
        advanceQueue()
    }

    /// A transient failure is worth retrying only while attempts remain, the
    /// band is still reachable, and its advertised state still matches what
    /// the op wants to change — a reset whose band already broadcasts STANDBY
    /// has nothing left to do (ingest() cleared its spinner on the state
    /// flip), and retrying it would only burn queue time. GATT-level errors
    /// (write not permitted, characteristic missing) are NOT retryable — they
    /// fail identically every attempt and their messages tell the user what
    /// to actually do. Pings (no status track) never retry: a blink arriving
    /// half a minute after the tap would be attributed to the wrong band.
    private func shouldRetry(_ op: PendingOp) -> Bool {
        guard op.attemptsLeft > 1,
              let band = bandsByID[op.peripheral.identifier],
              band.isReachable else { return false }
        switch op.statusOnStart {
        case .resettingSOS:         return band.state == .active
        case .waking:               return band.state == .standby || band.state == .unknown
        case .cancelling, .sending: return band.state == .inject
        default:                    return false
        }
    }

    private func armIdentityConfirmation(for id: UUID, expected: Bool) {
        identityConfirmationTasks[id]?.cancel()
        identityConfirmationTasks[id] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(
                    Self.identityConfirmationTimeout * 1_000_000_000))
            } catch {
                return
            }
            // A canceller cancels FIRST, then replaces/removes the dict
            // entry — so if we're cancelled (even between the sleep ending
            // and this body resuming), the entry is no longer ours to touch.
            guard let self, !Task.isCancelled else { return }
            // Otherwise this task still owns its entry and MUST release it
            // on every exit path, not just the failure report: a stale entry
            // wedges pauseForBackground()'s idle check for the rest of the
            // session (e.g. after a Cancel raced a deferred flash commit,
            // ingest maps .cancelling → .idle and the guards below bail).
            self.identityConfirmationTasks[id] = nil
            defer { self.reconcileActivity() }
            guard self.expectedIdentityAfterWrite[id] == expected else { return }
            self.expectedIdentityAfterWrite[id] = nil
            guard case .sending = (self.injectionStatus[id] ?? .idle) else { return }
            self.injectionStatus[id] = .failed(
                reason: "Band did not confirm saved data — retry injection")
        }
    }

    // Final, single point of queue advance: detach the delegate (so any
    // straggler callback from this peripheral is dropped by CoreBluetooth
    // instead of reaching us), clear the op, pump the next one.
    private func advanceQueue() {
        opTimeoutTask?.cancel()
        inflight?.peripheral.delegate = nil
        inflight = nil
        inflightFinishing = false
        pumpQueue()
        reconcileActivity()
    }
}

// MARK: - CBCentralManagerDelegate

extension InjectScanner: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.state = central.state
            if central.state == .poweredOn {
                self.reconcileActivity()
            } else {
                self.isScanning = false
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let id = peripheral.identifier
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advName ?? peripheral.name ?? "Unknown"
        let rawRssi = RSSI.intValue
        let mfrData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        // No parseable band payload (e.g. a scan-response-only delivery with
        // no manufacturer data) → skip the packet entirely. Fabricating a
        // default record here would flip an Injected band to Open — or an
        // SOS-locked ACTIVE band to injectable STANDBY — off one packet.
        guard let parsed = Self.parseAdvertisement(mfrData) else { return }
        // A mesh band in SOS re-advertises OTHER bands' payloads (hops > 0) under
        // its own BLE address for ~400 ms at a time. Since we key by peripheral,
        // ingesting those would attribute a neighbour's state/id-present to THIS
        // band — flipping its Open/Injected category and its SOS lock mid-setup.
        // Only its own hop-0 adverts describe it, so drop relayed foreign copies.
        if parsed.isRelayed { return }
        Task { @MainActor in
            self.peripheralsByID[id] = peripheral
            let smoothed = self.smoothedRssi(id: id, rawSample: rawRssi, now: Date())
            self.ingest(id: id,
                        name: name,
                        rssi: smoothed,
                        state: parsed.state,
                        hasIdentity: parsed.hasIdentity,
                        battery: parsed.battery,
                        batteryEstimated: parsed.batteryEstimated)
        }
    }

    private struct ParsedAdv {
        let state: BandState
        let battery: Int?
        let batteryEstimated: Bool
        let hasIdentity: Bool
        let isRelayed: Bool   // true = a relayed foreign payload (mesh hops > 0)
    }

    nonisolated private static func parseAdvertisement(_ data: Data?) -> ParsedAdv? {
        guard let data, data.count >= 9,
              data[0] == 0xFF, data[1] == 0xFF,
              data[2] == 0x42, data[3] == 0x41, data[4] == 0x4E, data[5] == 0x44
        else { return nil }
        // Mesh header (19-byte payload) carries a hop count at [18]; hops > 0
        // means this advert is a relay of some OTHER band, not this one.
        let isRelayed = data.count >= 19 && data[18] > 0
        let state: BandState = {
            switch data[6] {
            case 0x00: return .standby
            case 0x01: return .active
            case 0x02: return .inject
            default:   return .unknown
            }
        }()
        // Same offset-10 encoding as the Find scanner (kept deliberately
        // identical): 0...100 gauge percent, 128...228 SAADC estimate with the
        // gauge unavailable, 0xFF unknown, anything else malformed.
        let batteryEstimated: Bool = {
            guard data.count >= 11 else { return false }
            let raw = data[10]
            return raw >= 128 && raw <= 228
        }()
        let battery: Int? = {
            guard data.count >= 11 else { return nil }
            let raw = data[10]
            if raw <= 100 { return Int(raw) }                    // live gauge
            if raw >= 128 && raw <= 228 { return Int(raw) - 128 } // SAADC estimate
            return nil                                           // 0xFF + malformed
        }()
        // Pre-categorization firmware sends a 10/11-byte payload — treat the
        // missing byte as "no identity" so bands from an older build still
        // show up in the Open section instead of vanishing.
        let hasIdentity: Bool = data.count >= 12 && data[11] != 0
        return ParsedAdv(state: state, battery: battery,
                         batteryEstimated: batteryEstimated,
                         hasIdentity: hasIdentity, isRelayed: isRelayed)
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            // Only the inflight op's connection may proceed; anything else is
            // a stray (e.g. from an op we already abandoned) — drop it.
            guard self.inflight?.peripheral.identifier == peripheral.identifier,
                  !self.inflightFinishing else {
                central.cancelPeripheralConnection(peripheral)
                return
            }
            peripheral.delegate = self
            peripheral.discoverServices([Self.bandServiceUUID])
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            // Guard by peripheral: a late failure from an already-abandoned op
            // must not kill the CURRENT op. And no manual advance afterwards —
            // finishInflight advances the queue exactly once; the old second
            // advance here started two concurrent connects, which could land
            // one op's identity payload on the other op's band.
            guard self.inflight?.peripheral.identifier == peripheral.identifier else { return }
            if self.inflightFinishing {
                // Our own cancel of a pending connect answered this way (the
                // op's outcome is already recorded, like didDisconnect):
                // finishing it twice would queue a second retry copy.
                self.advanceQueue()
                return
            }
            self.finishInflight(success: false,
                                reason: error?.localizedDescription ?? "Connect failed",
                                retryable: true)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.inflight?.peripheral.identifier == peripheral.identifier else { return }
            if self.inflightFinishing {
                // The teardown we asked for — the op's outcome is already
                // recorded; just advance.
                self.advanceQueue()
            } else {
                // Unexpected mid-op drop (between connect and write): record
                // the failure so the row doesn't sit on "Injecting…" forever
                // with its buttons disabled.
                self.finishInflight(success: false,
                                    reason: error?.localizedDescription ?? "Band disconnected before the write completed",
                                    retryable: true)
            }
        }
    }
}

// MARK: - CBPeripheralDelegate

extension InjectScanner: CBPeripheralDelegate {
    // True when this callback belongs to the op we're currently executing.
    // Callbacks from any other peripheral — or from a connection being torn
    // down — are stale by definition and must not drive the queue.
    private func isCurrentOp(_ peripheral: CBPeripheral) -> Bool {
        inflight?.peripheral.identifier == peripheral.identifier && !inflightFinishing
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard self.isCurrentOp(peripheral) else { return }
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.bandServiceUUID }) else {
                self.finishInflight(success: false, reason: "Service not found")
                return
            }
            // nil forces a refresh of the characteristic list — stale GATT
            // caches from before the identity char gained WRITE would otherwise
            // hide the new permission from iOS.
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.isCurrentOp(peripheral) else { return }
            guard let op = self.inflight,
                  let chr = service.characteristics?.first(where: { $0.uuid == op.characteristic })
            else {
                self.finishInflight(success: false,
                                    reason: "Characteristic not found — toggle Bluetooth in Settings to refresh the GATT cache.")
                return
            }
            peripheral.writeValue(op.payload, for: chr, type: .withResponse)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.isCurrentOp(peripheral) else { return }
            if let error {
                let inSOS = self.bandsByID[peripheral.identifier]?.state == .active
                self.finishInflight(success: false,
                                    reason: Self.writeFailureReason(error, bandInSOS: inSOS))
            } else {
                self.finishInflight(success: true)
            }
        }
    }

    /// Translate the most common BLE write failures into something the user
    /// can act on, instead of the cryptic raw `localizedDescription`.
    nonisolated private static func writeFailureReason(_ error: Error,
                                                       bandInSOS: Bool = false) -> String {
        let nsError = error as NSError
        if nsError.domain == CBATTErrorDomain {
            // The firmware answers an identity write in ACTIVE with the SAME
            // "write not permitted" the stale-cache case produces (the SOS
            // lockout). A band that went into SOS while this op waited in
            // the queue must not send the operator to Settings to forget it.
            if bandInSOS, CBATTError.Code(rawValue: nsError.code) == .writeNotPermitted {
                return "The band entered SOS mode while this write was waiting — its personal data is locked until the SOS is reset."
            }
            switch CBATTError.Code(rawValue: nsError.code) {
            case .writeNotPermitted, .readNotPermitted:
                // iOS caches GATT layouts per-device. After a firmware change
                // that alters characteristic flags (e.g. read-only → read+write
                // on the identity char) the cache is stale until manually
                // cleared. There's no programmatic way to invalidate it.
                return "iOS has a stale Bluetooth cache for this band. Go to Settings → Bluetooth, tap the (i) next to the band and Forget it — or toggle Bluetooth off/on — and try again."
            case .insufficientAuthentication, .insufficientEncryption:
                return "Band requires pairing. Pair it from iOS Settings → Bluetooth and retry."
            default:
                break
            }
        }
        return error.localizedDescription
    }
}
