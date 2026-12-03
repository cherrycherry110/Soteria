//
//  BLEScanner.swift
//  Soteria
//

import Foundation
import Combine
import CoreBluetooth
import UIKit

@MainActor
final class BLEScanner: NSObject, ObservableObject {
    static let bandServiceUUID  = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF0")
    static let commandCharUUID  = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF2")
    static let identityCharUUID = CBUUID(string: "12345678-1234-5678-1234-56789ABCDEF3")

    // Single-byte commands, mirrored in the firmware.
    private static let cmdWake:  UInt8 = 0x01
    private static let cmdBlink: UInt8 = 0x02

    private static let unreachableAfter: TimeInterval = 30
    // Background replacement for unreachableAfter. While the phone is locked/
    // backgrounded iOS ignores allow-duplicates and coalesces advert delivery
    // to sporadic bursts, so silence stops meaning "gone" — a band must stay
    // quiet this long before it's demoted. Foreground scanning re-proves
    // presence within a few seconds of unlock.
    private static let unreachableAfterBackground: TimeInterval = 180
    // Stream liveness: how recently the PRODUCER must have progressed for a
    // packet to be trusted. This is replay protection — keep it small.
    private static let bpmStaleAfter: TimeInterval = 10
    // How long a completed measurement stays worth SHOWING. Must exceed the
    // firmware's HR cadence (M5: one bounded window per 10 min) plus the window
    // itself, or a perfectly good reading renders as a bare "—" for almost the
    // whole cycle. The row always displays the exact age beside the number, so
    // an old reading is never passed off as current — and "68 BPM, 7m ago" is
    // far more use to a rescuer than "—, 7m ago".
    private static let bpmDisplayStaleAfter: TimeInterval = 660
    private static let rssiWindow: TimeInterval = 5
    private static let lostAfterActive:  TimeInterval = 5
    private static let lostAfterStandby: TimeInterval = 15
    // A stored direct peripheral is dropped after this long without a hop-0
    // (own-beacon) packet, even if relayed copies keep the band "reachable" —
    // so GATT ops aren't offered/attempted on a radio we can no longer hear.
    private static let directStaleAfter: TimeInterval = 10
    // Cap on how long one queued GATT op may block the serial queue. iOS never
    // times out central.connect() on its own, so without this a connect to a
    // band that slipped out of range would wedge the queue (and SOS) forever.
    private static let opTimeout: TimeInterval = 6
    // The SOS wake is the one Find op whose target is a STANDBY band
    // (adverts every 3 s at +5 dBm): 6 s is only ~two connect chances and
    // timed out healthy bands in Inject mode, which runs 12 s for exactly
    // this reason. Pings and identity reads target ACTIVE bands (100 ms
    // adverts) and keep the short bound.
    private static let wakeOpTimeout: TimeInterval = 12
    // Minimum spacing between identity-read attempts for one band, so a read
    // that failed (or a band first seen via relay) is retried without spamming.
    private static let identityRetryAfter: TimeInterval = 5

    @Published private(set) var bands: [DiscoveredBand] = []
    @Published private(set) var state: CBManagerState = .unknown
    @Published private(set) var isScanning = false
    @Published private(set) var busyCount = 0
    // Mesh-map link graph, rebuilt once per second in recomputeReachability.
    @Published private(set) var meshEdges: [MeshEdge] = []
    // Survey mode taps the raw hop-0 advert stream here: (mesh id, raw RSSI,
    // timestamp) for every packet heard DIRECTLY from a band. Relayed packets
    // never fire it — their RSSI measures the nearest relay, not the band,
    // and would poison the survey solver. Set by SurveyEngine.start/stop.
    var directSampleHandler: ((String, Int, Date) -> Void)?
    // When this search session began — stamps the export report. Reset by
    // refresh(), which is the app's "start over" gesture.
    private(set) var sessionStart = Date()

    /// Pseudo-node id representing the rescuer's phone in the mesh map.
    static let phoneNodeID = "PHONE"
    // A link (BNDN entry or phone reception) older than this counts as STALE:
    // the map greys it out instead of removing it, so a person who falls
    // silent stays visible. Reports arrive every ~3 s per band plus relay
    // latency, so 15 s of silence means genuinely gone, not just unlucky.
    // Internal (not private): survey mesh-assist uses the same freshness
    // constant so localization never trusts a link the scanner considers stale.
    static let meshEdgeStaleAfter: TimeInterval = 15

    private var central: CBCentralManager!

    // Everything band-side is keyed by the mesh originator id (a 6-hex string).
    private var bandsByMesh: [String: DiscoveredBand] = [:]
    // A CBPeripheral we can actually connect to for this band — populated ONLY
    // from packets heard directly (hops == 0), i.e. the band's own advert. A
    // relay's peripheral is never recorded under the victim's id.
    private var peripheralForMesh: [String: CBPeripheral] = [:]
    // Recent (time, hops, rssi) samples per band. The displayed path is the
    // lowest hop count seen in the window (best route), and the RSSI is the
    // mean over the samples that arrived via that best route.
    private var pathSamples: [String: [(date: Date, hops: Int, rssi: Int)]] = [:]
    // Last time we heard this band's OWN (hop-0) advert. Drives directStaleAfter:
    // relayed packets refresh lastSeen but NOT this, so we can tell "still in
    // direct range" from "only reachable via a relay now".
    private var lastDirectSeen: [String: Date] = [:]
    // Last identity-read attempt per band (throttles retries; see ingest).
    private var identityAttemptAt: [String: Date] = [:]

    // Identity-over-mesh (firmware M6b): a band in SOS broadcasts its stored
    // identity as "BNDI" fragment adverts, relayed hop by hop like life
    // packets. We reassemble them here so the rescuer can see WHO is buried
    // even for bands that are reachable only through relays (where the GATT
    // identity read is impossible). Keyed by mesh id; a (boot, version)
    // mismatch discards stale chunks from an older identity or power cycle.
    private struct IdentityFragBuffer {
        var boot: UInt8
        var version: UInt8
        var total: Int
        var chunks: [Int: Data]
        var updatedAt: Date
        // The last complete record that failed to parse. Fragments repeat
        // every ~1.2 s (3 s in BEACON); the same bytes parse the same way,
        // so don't decrypt/parse them again until a chunk changes.
        var unreadable: Data? = nil
    }
    private var identityFrags: [String: IdentityFragBuffer] = [:]

    // Mesh-map raw material (firmware M7): per-reporter neighbour samples from
    // "BNDN" adverts, and the phone's own direct-reception RSSI per band
    // (hop-0 packets only — a relayed packet says nothing about the phone's
    // own link to the originator).
    private var neighborReports: [String: [String: (rssi: Int, at: Date)]] = [:]
    private var phoneDirectRssi: [String: (rssi: Int, at: Date)] = [:]

    fileprivate enum OpKind {
        case writeCmd(UInt8)
        case readIdentity
    }
    fileprivate struct PendingOp {
        let peripheral: CBPeripheral
        let kind: OpKind
    }
    private var opQueue: [PendingOp] = []
    private var inflight: PendingOp?
    // True while the inflight op's connection is being torn down. The queue does
    // NOT advance until the disconnect is confirmed (or the grace timer fires):
    // advancing while the old connection is still alive lets its late delegate
    // callbacks execute against the NEXT op — a wrong-band command.
    private var inflightFinishing = false
    private var opTimeoutTask: Task<Void, Never>?
    // How long to wait for a cancelled connection's didDisconnect before
    // force-advancing anyway (iOS doesn't guarantee the callback).
    private static let teardownGrace: TimeInterval = 1.5
    // Coalesces per-advert publishes: at allow-duplicates scan rates ingest fires
    // tens of times/second, and republishing (sort + SwiftUI diff) on each one
    // saturates the main thread. We batch them to ~5 fps instead.
    private var publishScheduled = false
    // 1 Hz reachability ticks between periodic session saves (~15 s cadence).
    private var ticksSinceSave = 0

    // Identity reads come back keyed by the peripheral; map peripheral -> mesh id
    // so the result lands on the right band record.
    private var meshForPeripheral: [UUID: String] = [:]

    private var reachabilityTask: Task<Void, Never>?

    // Lock-screen Live Activity mirroring the session (band count + closest
    // band); fed from the reachability loop below.
    private let liveActivity = BandLiveActivityController()
    // True between didEnterBackground and willEnterForeground — switches the
    // reachability demotion to the long background window.
    private var inBackground = false
    // bands.json exists but could not be READ at launch (data protection
    // before first unlock during a background relaunch, transient I/O).
    // Cleared by the first successful restore; while set, saves must neither
    // delete nor overwrite the intact file.
    private var restoreFailed = false

    override init() {
        super.init()
        // A background state-restoration relaunch never fires
        // didEnterBackground — seed the flag from the real state so restored
        // bands aren't judged on the short foreground window.
        inBackground = UIApplication.shared.applicationState == .background
        // A previous run's session (bands, identities, mesh material) comes
        // back from disk before any radio work — reopening the app continues
        // the search where it stopped. Only the toolbar Refresh starts over.
        restoreSession()
        // The restore identifier (plus the bluetooth-central background mode)
        // lets iOS relaunch the app and hand the scan back after a background
        // termination — the "keep scanning even when locked" guarantee.
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "SoteriaCentral"]
        )
        startReachabilityLoop()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.inBackground = true
                self.saveSession()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.inBackground = false }
        }
        // Force-quit (swipe-up in the app switcher): persist the session and
        // take the lock-screen Live Activity down WITH the app. This runs
        // synchronously — a Task hop would never execute in a dying process.
        // (If iOS kills us from suspension no callback fires at all; the
        // session was already saved on backgrounding, and the next launch's
        // orphan sweep retires the stale banner.)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveSession()
                self.liveActivity.terminate()
            }
        }
    }

    func startScanning() {
        guard central.state == .poweredOn else { return }
        // CoreBluetooth can restore an already-running scan before our local
        // observable state is rebuilt. Mirror that state instead of returning
        // with isScanning incorrectly false.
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

    /// Returns how many bands actually got a wake enqueued. After a session
    /// restore, reachable-LOOKING bands can have no CBPeripheral yet (none
    /// survives a relaunch) — the UI must not pretend an SOS went out when
    /// nothing could be commanded.
    @discardableResult
    func wakeAll() -> Int {
        var wakeOps: [PendingOp] = []
        var seenPeripheralIDs = Set<UUID>()
        for (mesh, peripheral) in peripheralForMesh {
            guard bandsByMesh[mesh]?.isReachable == true else { continue }
            guard seenPeripheralIDs.insert(peripheral.identifier).inserted else { continue }
            wakeOps.append(PendingOp(peripheral: peripheral,
                                     kind: .writeCmd(Self.cmdWake)))
        }
        guard !wakeOps.isEmpty else { return 0 }

        enqueueEmergencyWakeBurst(wakeOps)
        return wakeOps.count
    }

    func blink(band: DiscoveredBand) {
        guard let peripheral = peripheralForMesh[band.id] else { return }
        enqueue(PendingOp(peripheral: peripheral, kind: .writeCmd(Self.cmdBlink)))
    }

    private func fetchIdentity(peripheral: CBPeripheral) {
        // The advert stream retries every five seconds. Without this gate a
        // slow six-second connection can enqueue the same read repeatedly,
        // wasting radio time and making later commands wait behind stale work.
        let id = peripheral.identifier
        if let inflight, isIdentityRead(inflight, for: id) { return }
        guard !opQueue.contains(where: { isIdentityRead($0, for: id) }) else { return }
        enqueue(PendingOp(peripheral: peripheral, kind: .readIdentity))
    }

    func refresh() {
        opTimeoutTask?.cancel()
        if let peripheral = inflight?.peripheral {
            peripheral.delegate = nil
            if peripheral.state != .disconnected {
                central.cancelPeripheralConnection(peripheral)
            }
        }
        inflight = nil
        inflightFinishing = false
        opQueue.removeAll()
        busyCount = 0

        bandsByMesh.removeAll()
        peripheralForMesh.removeAll()
        pathSamples.removeAll()
        meshForPeripheral.removeAll()
        lastDirectSeen.removeAll()
        identityAttemptAt.removeAll()
        identityFrags.removeAll()
        neighborReports.removeAll()
        phoneDirectRssi.removeAll()
        meshEdges = []
        bands = []
        sessionStart = Date()
        // Refresh is the app's ONE "start over" gesture — it also erases the
        // persisted session, so a relaunch after it starts genuinely fresh.
        SessionStore.remove(Self.sessionFile)

        if central.isScanning { central.stopScan() }
        startScanning()
    }

    /// Add a path sample and return the best route to display: the lowest hop
    /// count seen in the window, and the mean RSSI of the samples on that route.
    private func bestPath(mesh: String, hops: Int, rawRssi: Int, now: Date)
        -> (hops: Int, rssi: Int)
    {
        let cutoff = now.addingTimeInterval(-Self.rssiWindow)
        var samples = (pathSamples[mesh] ?? []).filter { $0.date >= cutoff }
        // CoreBluetooth reports +127 when RSSI is unavailable; averaging it in
        // would drag the mean hugely positive and float the band to the top of
        // the Signal sort. Drop the bogus sample (the packet still counts for
        // liveness via ingest); if it's all we have, record a floor value so
        // the band still carries a path record.
        if rawRssi != 127 {
            samples.append((now, hops, rawRssi))
        } else if samples.isEmpty {
            samples.append((now, hops, -100))
        }
        pathSamples[mesh] = samples

        let minHops = samples.map { $0.hops }.min() ?? hops
        let onBest = samples.filter { $0.hops == minHops }
        let meanRssi = onBest.reduce(0) { $0 + $1.rssi } / max(1, onBest.count)
        return (minHops, meanRssi)
    }

    // MARK: - Internals

    private func ingest(mesh: String,
                        hops: Int,
                        advState: Int,
                        rawRssi: Int,
                        isEmergency: Bool,
                        rawBpm: Int,
                        measurementAge: Int?,
                        producerBoot: UInt8?,
                        producerSequence: UInt16?,
                        livenessCounter: UInt8?,
                        battery: Int?,
                        batteryEstimated: Bool,
                        hasIdentity: Bool) {
        let now = Date()
        let path = bestPath(mesh: mesh, hops: hops, rawRssi: rawRssi, now: now)
        let wasEmergency = bandsByMesh[mesh]?.isEmergency ?? false

        var band = bandsByMesh[mesh] ?? DiscoveredBand(
            id: mesh, name: "SOTE-\(mesh)", rssi: path.rssi, hops: path.hops,
            advState: advState,
            isEmergency: isEmergency,
            bpm: 0, bpmUpdatedAt: nil, lastBeatTime: nil,
            lastReceivedBpm: 0,
            hasIdentity: hasIdentity,
            identity: nil,
            canConnect: false,
            isReachable: true, isLost: false, lastSeen: now,
            battery: nil,
            firstSeen: now
        )
        // A relayed copy can arrive up to 2 s after the band itself aired a
        // NEWER packet (the firmware's relay queue keeps entries for
        // RELAY_STALE_MS). Its state bytes describe the past: after a RESET it
        // used to flip the row back to SOS, reset the identity cache and
        // re-open the map for one packet. The link is still real, so the path
        // and liveness are taken from it — but not state, identity-present
        // or battery. The firmware advances the sequence on every state
        // change, so a genuine transition is never "older".
        let olderCopy = band.heartFreshness?.isStrictlyOlderThanAccepted(
            producerBoot: producerBoot, producerSequence: producerSequence,
            livenessCounter: livenessCounter,
            receivedAt: now, staleAfter: Self.bpmStaleAfter) ?? false
        band.name = "SOTE-\(mesh)"
        band.rssi = path.rssi
        band.hops = path.hops
        if !olderCopy {
            band.advState = advState
            band.isEmergency = isEmergency
            band.hasIdentity = hasIdentity
            // nil is meaningful: firmware publishes 0xFF after stale/failed gauge
            // reads, so replace any previous percentage instead of retaining it.
            band.battery = battery
            // Sticky only in the sense that it always tracks the newest advert:
            // a gauge that recovers clears the warning on the very next packet.
            band.batteryEstimated = batteryEstimated
        }
        let emergencyNow = band.isEmergency
        let identityStored = band.hasIdentity
        band.isReachable = true
        band.isLost = false
        band.lastSeen = now
        band.canConnect = peripheralForMesh[mesh] != nil

        var freshness = band.heartFreshness
            ?? HRMHeartMeasurementFreshness(lastBeatTime: band.lastBeatTime)
        let heart = freshness.ingest(
            rawBPM: rawBpm,
            measurementAge: measurementAge,
            producerBoot: producerBoot,
            producerSequence: producerSequence,
            livenessCounter: livenessCounter,
            receivedAt: now,
            staleAfter: Self.bpmStaleAfter,
            displayStaleAfter: Self.bpmDisplayStaleAfter
        )
        band.heartFreshness = freshness
        band.lastReceivedBpm = heart.receivedBPM
        band.lastBeatTime = heart.lastBeatTime
        band.bpm = heart.displayBPM
        band.bpmUpdatedAt = heart.bpmUpdatedAt

        // Identity is only readable over a direct GATT connection in ACTIVE.
        // Reset the cached identity (and the retry clock) on any emergency
        // transition so it's re-read for the fresh SOS session.
        if emergencyNow != wasEmergency {
            band.identity = nil
            identityAttemptAt[mesh] = nil
        }

        // Fetch it whenever we could: in SOS, identity stored, none yet, and a
        // direct peripheral available — retrying on a throttle. This covers both
        // a band first heard via relay (no peripheral at the emergency edge, so
        // the old edge-only fetch was skipped forever) and a read that failed
        // (band briefly left ACTIVE, transient error) — instead of the row
        // sticking on "Loading…" for the whole session.
        if emergencyNow, identityStored, band.identity == nil, busyCount == 0,
           let peripheral = peripheralForMesh[mesh] {
            let last = identityAttemptAt[mesh]
            if last == nil || now.timeIntervalSince(last!) >= Self.identityRetryAfter {
                identityAttemptAt[mesh] = now
                fetchIdentity(peripheral: peripheral)
            }
        }

        bandsByMesh[mesh] = band
        schedulePublish()
    }

    // Per-advert publishes are coalesced to ~5 fps: republishBands() sorts every
    // band and reassigns the @Published array (a full SwiftUI diff), which at
    // allow-duplicates scan rates would otherwise run tens of times per second
    // on the main thread and freeze the UI. Reachability/identity changes still
    // publish immediately (they're low-rate).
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
        bands = bandsByMesh.values.sorted { lhs, rhs in
            if lhs.isReachable != rhs.isReachable { return lhs.isReachable }
            // Closer hop count first (directly-heard bands above relayed ones),
            // then stronger signal.
            if lhs.hops != rhs.hops { return lhs.hops < rhs.hops }
            return lhs.rssi > rhs.rssi
        }
    }

    private func startReachabilityLoop() {
        reachabilityTask?.cancel()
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
        let unreachableWindow = inBackground
            ? Self.unreachableAfterBackground
            : Self.unreachableAfter
        for (mesh, band) in bandsByMesh {
            let elapsed = now.timeIntervalSince(band.lastSeen)
            let reachable = elapsed < unreachableWindow
            // ACTIVE and INJECT are both fast-adv states → short lost threshold.
            let lostThreshold = band.advState != 0
                ? Self.lostAfterActive
                : Self.lostAfterStandby
            let lost = reachable && elapsed >= lostThreshold

            // Drop a stored direct peripheral once we've stopped hearing the
            // band's OWN (hop-0) advert, even if relayed copies keep it
            // reachable. Otherwise canConnect stays true forever and GATT ops
            // target a radio we can't reach — stalling the op queue.
            // …but not while a queued or in-flight op still targets it: the
            // op's result is keyed through meshForPeripheral, and dropping
            // the mapping under a running identity read discarded the record.
            // The op timeout bounds how long the mapping can outlive the drop.
            if let lastDirect = lastDirectSeen[mesh],
               now.timeIntervalSince(lastDirect) >= Self.directStaleAfter,
               let stale = peripheralForMesh[mesh],
               !opTargets(stale.identifier) {
                meshForPeripheral[stale.identifier] = nil
                peripheralForMesh[mesh] = nil
                lastDirectSeen[mesh] = nil
            }
            let canConnect = peripheralForMesh[mesh] != nil

            var normalizedBand = band
            normalizedBand.normalizeHeartPresentationForRestore(
                at: now, staleAfter: Self.bpmStaleAfter,
                displayStaleAfter: Self.bpmDisplayStaleAfter
            )
            let newBpm = normalizedBand.bpm
            let heartStateChanged =
                normalizedBand.heartFreshness != band.heartFreshness
                || normalizedBand.lastReceivedBpm != band.lastReceivedBpm
                || normalizedBand.lastBeatTime != band.lastBeatTime
                || normalizedBand.bpmUpdatedAt != band.bpmUpdatedAt

            if band.isReachable != reachable || band.isLost != lost
                || band.bpm != newBpm || band.canConnect != canConnect
                || heartStateChanged {
                var updated = band
                updated.isReachable = reachable
                updated.isLost = lost
                updated.bpm = newBpm
                updated.bpmUpdatedAt = normalizedBand.bpmUpdatedAt
                updated.lastBeatTime = normalizedBand.lastBeatTime
                updated.lastReceivedBpm = normalizedBand.lastReceivedBpm
                updated.heartFreshness = normalizedBand.heartFreshness
                updated.canConnect = canConnect
                bandsByMesh[mesh] = updated
                changed = true
            }

            // Prune per-band auxiliary state for bands long gone (they rebuild
            // if the band returns) so a multi-hour session doesn't grow without
            // bound. The band row itself stays (frozen) in the Unreachable
            // list. neighborReports/phoneDirectRssi are deliberately NOT
            // pruned: they back the mesh map's greyed-out "was here" nodes,
            // which must survive for the whole session (fleet-sized, so memory
            // is trivial); refresh() clears them.
            if !reachable && elapsed >= Self.unreachableAfter * 4 {
                pathSamples[mesh] = nil
                identityAttemptAt[mesh] = nil
                identityFrags[mesh] = nil
            }
        }
        rebuildMeshEdges()
        if changed { republishBands() }
        // In the background this loop only runs when a BLE event wakes the
        // app — which is exactly when the lock screen has something new.
        liveActivity.sync(bands: bands, isScanning: isScanning)
        // Periodic session autosave: backgrounding/terminate also save, but a
        // crash (or a kill iOS delivers no callback for) must lose at most a
        // few seconds of session state.
        ticksSinceSave += 1
        if ticksSinceSave >= 15 {
            ticksSinceSave = 0
            saveSession()
        }
    }

    fileprivate func enqueue(_ op: PendingOp) {
        opQueue.append(op)
        recomputeBusyCount()
        pumpQueue()
    }

    private func isIdentityRead(_ op: PendingOp, for peripheralID: UUID? = nil) -> Bool {
        guard case .readIdentity = op.kind else { return false }
        return peripheralID == nil || op.peripheral.identifier == peripheralID
    }

    private func isWake(_ op: PendingOp) -> Bool {
        guard case .writeCmd(let command) = op.kind else { return false }
        return command == Self.cmdWake
    }

    private func opTargets(_ peripheralID: UUID) -> Bool {
        if inflight?.peripheral.identifier == peripheralID { return true }
        return opQueue.contains { $0.peripheral.identifier == peripheralID }
    }

    private func timeout(for op: PendingOp) -> TimeInterval {
        isWake(op) ? Self.wakeOpTimeout : Self.opTimeout
    }

    private func releaseIdentityRetry(for op: PendingOp) {
        guard isIdentityRead(op),
              let mesh = meshForPeripheral[op.peripheral.identifier] else { return }
        // The pre-empted read did not complete; let a later ACTIVE advert
        // re-arm it after the wake burst drains.
        identityAttemptAt[mesh] = nil
    }

    /// SOS is the only time-critical queued GATT work. Put every wake ahead of
    /// pings and discard auto-generated identity reads (they re-arm from
    /// advertisements). Deliberately do NOT force-preempt the current op:
    /// CoreBluetooth callbacks carry a peripheral but no operation generation,
    /// so a late callback after teardown grace could be mistaken for a new wake
    /// on the same band. The existing current-op timeout remains the safe bound.
    private func enqueueEmergencyWakeBurst(_ wakeOps: [PendingOp]) {
        let replacementIDs = Set(wakeOps.map { $0.peripheral.identifier })
        var existingWakes: [PendingOp] = []
        var deferredPings: [PendingOp] = []

        for queued in opQueue {
            if isIdentityRead(queued) {
                releaseIdentityRetry(for: queued)
            } else if isWake(queued) {
                if !replacementIDs.contains(queued.peripheral.identifier) {
                    existingWakes.append(queued)
                }
            } else {
                deferredPings.append(queued)
            }
        }
        opQueue = wakeOps + existingWakes + deferredPings

        recomputeBusyCount()
        pumpQueue()
    }

    private func pumpQueue() {
        guard inflight == nil, !opQueue.isEmpty else { return }
        let next = opQueue.removeFirst()
        inflight = next
        inflightFinishing = false
        next.peripheral.delegate = self
        central.connect(next.peripheral, options: nil)
        armOpTimeout(for: next.peripheral.identifier, after: timeout(for: next))
    }

    // iOS keeps a pending connect alive indefinitely and never fires
    // didFailToConnect for one that simply can't be reached, so we bound every
    // op ourselves: if the same op is still in flight after opTimeout, tear the
    // connection down; the queue advances once the disconnect is confirmed (or
    // after teardownGrace if the callback never comes).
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
                self.finishInflight()
            }
        }
    }

    // Complete the current op: tear its connection down first if one is up, and
    // only advance the queue once the peripheral is actually disconnected. This
    // guarantees at most ONE live connection/op at a time — late callbacks from
    // a torn-down connection can never be attributed to the next op.
    fileprivate func finishInflight() {
        guard let op = inflight else { return }
        // Anything but .disconnected still owes us a didDisconnect (the same
        // test refresh() uses). Advancing on a .disconnecting link let that
        // late callback match the NEXT op on the same band and end it.
        if op.peripheral.state != .disconnected {
            inflightFinishing = true
            central.cancelPeripheralConnection(op.peripheral)
            armOpTimeout(for: op.peripheral.identifier, after: Self.teardownGrace)
            return
        }
        advanceQueue()
    }

    // Final, single point of queue advance: detach the delegate (so any
    // straggler callback from this peripheral is dropped by CoreBluetooth
    // instead of reaching us), clear the op, pump the next one.
    private func advanceQueue() {
        opTimeoutTask?.cancel()
        inflight?.peripheral.delegate = nil
        inflight = nil
        inflightFinishing = false
        recomputeBusyCount()
        pumpQueue()
    }

    // Only pending SOS (CMD_WAKE) ops count as "sending SOS" — a find-me ping
    // (CMD_BLINK) must not disable the global SOS button.
    private func recomputeBusyCount() {
        var count = opQueue.reduce(0) { acc, op in
            if case .writeCmd(let c) = op.kind, c == Self.cmdWake { return acc + 1 }
            return acc
        }
        if case .writeCmd(let c)? = inflight?.kind, c == Self.cmdWake { count += 1 }
        busyCount = count
    }

    // MARK: - Session persistence

    // The band list, cached identities, and the mesh-map raw material survive
    // an app restart (saved on backgrounding + terminate + every ~15 s from
    // the reachability loop; tiny file). CBPeripherals cannot be persisted —
    // restored bands come back with canConnect=false and re-earn their direct
    // peripheral from the first live hop-0 advert.
    private static let sessionFile = "bands.json"

    private struct ScannerSnapshot: Codable {
        struct LinkSample: Codable {
            var rssi: Int
            var at: Date
        }
        var sessionStart: Date
        var bands: [DiscoveredBand]
        var neighborReports: [String: [String: LinkSample]]
        var phoneDirectRssi: [String: LinkSample]
    }

    private func saveSession() {
        // A session we failed to READ is still intact on disk. Retry the
        // restore (the file becomes readable once the phone unlocks) and
        // never delete or overwrite it until one succeeds — the old empty
        // guard here used to destroy hours of cached identities ~15 s after
        // any relaunch whose restore failed.
        if restoreFailed {
            restoreSession()
            if restoreFailed { return }
        }
        guard !bandsByMesh.isEmpty else {
            SessionStore.remove(Self.sessionFile)
            return
        }
        let snapshot = ScannerSnapshot(
            sessionStart: sessionStart,
            bands: Array(bandsByMesh.values),
            neighborReports: neighborReports.mapValues {
                $0.mapValues { ScannerSnapshot.LinkSample(rssi: $0.rssi, at: $0.at) }
            },
            phoneDirectRssi: phoneDirectRssi.mapValues {
                ScannerSnapshot.LinkSample(rssi: $0.rssi, at: $0.at)
            }
        )
        SessionStore.save(snapshot, to: Self.sessionFile)
    }

    private func restoreSession() {
        let snapshot: ScannerSnapshot
        switch SessionStore.loadResult(ScannerSnapshot.self, from: Self.sessionFile) {
        case .value(let loaded):
            snapshot = loaded
        case .unreadable:
            // Couldn't READ it (data protection before first unlock, transient
            // I/O). While the flag is set, saveSession retries instead of
            // clobbering.
            restoreFailed = true
            return
        case .undecodable:
            // Readable but not our shape (corruption, an incompatible build).
            // Retrying that for ever used to block every later save for the
            // whole run; set it aside and run as a fresh session instead.
            SessionStore.setAside(Self.sessionFile)
            restoreFailed = false
            return
        case .missing:
            restoreFailed = false
            return
        }
        restoreFailed = false
        sessionStart = snapshot.sessionStart
        let now = Date()
        for var band in snapshot.bands {
            // Merge-only: on a RETRY after a failed launch restore, bands
            // already heard live must never be clobbered by stale disk state.
            guard bandsByMesh[band.id] == nil else { continue }
            // No peripheral survives a relaunch, and the saved reachability
            // flags describe the moment of the save — recompute them for NOW
            // so a band saved "live" hours ago doesn't flash green at launch.
            band.canConnect = false
            let elapsed = now.timeIntervalSince(band.lastSeen)
            // Same window the 1 Hz loop applies — a background relaunch gets
            // the long background threshold, not the 30 s foreground one.
            band.isReachable = elapsed < (inBackground
                ? Self.unreachableAfterBackground : Self.unreachableAfter)
            band.isLost = band.isReachable && elapsed >= (band.advState != 0
                ? Self.lostAfterActive : Self.lostAfterStandby)
            band.normalizeHeartPresentationForRestore(
                at: now, staleAfter: Self.bpmStaleAfter,
                displayStaleAfter: Self.bpmDisplayStaleAfter
            )
            bandsByMesh[band.id] = band
        }
        for (reporter, links) in snapshot.neighborReports
        where neighborReports[reporter] == nil {
            neighborReports[reporter] = links.mapValues { ($0.rssi, $0.at) }
        }
        for (id, sample) in snapshot.phoneDirectRssi
        where phoneDirectRssi[id] == nil {
            phoneDirectRssi[id] = (sample.rssi, sample.at)
        }
        republishBands()
        rebuildMeshEdges()
    }

}

// MARK: - CBCentralManagerDelegate

extension BLEScanner: CBCentralManagerDelegate {
    nonisolated func centralManager(_ central: CBCentralManager,
                                    willRestoreState dict: [String: Any]) {
        // State restoration: iOS relaunched us in the background to deliver
        // BLE events after terminating the app. Nothing to rebuild by hand —
        // didUpdateState fires next and startScanning() re-arms the scan; the
        // session itself (bands/identities/mesh material) already came back
        // from SessionStore in init. The method must exist for restoration to
        // be enabled at all.
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.state = central.state
            if central.state == .poweredOn {
                self.startScanning()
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
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advName ?? peripheral.name
        let rawRssi = RSSI.intValue
        let mfrData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        // Fallback id for legacy packets with no readable name: derive it from
        // the peripheral's UUID so two nameless bands can't collide on a shared
        // literal key (which would merge them into one flip-flopping row).
        let fallbackID = String(peripheral.identifier.uuidString.suffix(6))
        // Identity fragment ("BNDI")? Feed reassembly and stop — fragments
        // carry no vitals/liveness, so they must not touch the band rows.
        if let frag = Self.parseIdentityFrag(mfrData) {
            Task { @MainActor in self.ingestIdentityFrag(frag) }
            return
        }
        // Neighbour report ("BNDN")? Feed the mesh-map graph and stop.
        if let report = Self.parseNeighborReport(mfrData) {
            Task { @MainActor in self.ingestNeighborReport(report) }
            return
        }
        guard let parsed = Self.parseAdvertisement(mfrData, advName: name, fallbackID: fallbackID) else { return }
        Task { @MainActor in
            // Only a hop-0 packet identifies the transmitting peripheral as the
            // band itself; relayed packets carry someone else's id, so we must
            // NOT register the relay's peripheral under the victim's id.
            if parsed.hops == 0 {
                self.peripheralForMesh[parsed.meshID] = peripheral
                self.meshForPeripheral[peripheral.identifier] = parsed.meshID
                self.lastDirectSeen[parsed.meshID] = Date()
                // Mesh map: the phone's own direct link to this band (EMA to
                // match the firmware's neighbour smoothing).
                if rawRssi != 127 {
                    let prev = self.phoneDirectRssi[parsed.meshID]?.rssi ?? rawRssi
                    self.phoneDirectRssi[parsed.meshID] = (prev + (rawRssi - prev) / 4, Date())
                    // Survey mode gets the RAW per-packet value — it does its
                    // own smoothing, and the solver wants unfiltered samples.
                    self.directSampleHandler?(parsed.meshID, rawRssi, Date())
                }
            }
            self.ingest(mesh: parsed.meshID,
                        hops: parsed.hops,
                        advState: parsed.advState,
                        rawRssi: rawRssi,
                        isEmergency: parsed.isEmergency,
                        rawBpm: parsed.bpm,
                        measurementAge: parsed.measurementAge,
                        producerBoot: parsed.producerBoot,
                        producerSequence: parsed.producerSequence,
                        livenessCounter: parsed.livenessCounter,
                        battery: parsed.battery,
                        batteryEstimated: parsed.batteryEstimated,
                        hasIdentity: parsed.hasIdentity)
        }
    }

    // Manufacturer payload. Bytes 0..11 are the legacy layout; 12..18 are the
    // mesh header added in firmware M6; 19..22 are the full measurement age:
    //   [0..1] 0xFFFF, [2..5] "BAND", [6] state, [7] BPM (0 waiting,
    //   1..253 reading, 254 low signal = no skin contact, 255 malfunction;
    //   passed through raw, HRMHeartMeasurementFreshness interprets it),
    //   [8] beat age, [9] counter, [10] battery %, [11] identity present,
    //   [12..14] originator id, [15] boot id, [16..17] seq, [18] hops,
    //   [19..22] uint32 little-endian seconds since the last completed HR
    //   measurement (UINT32_MAX = none yet). The one-byte age remains as a
    //   backward-compatible 254-second cap.
    // Pre-mesh firmware (≤12 bytes) has no mesh header — derive the id from
    // the advertised name and treat it as hop 0 (direct).
    private struct ParsedAdv {
        let meshID: String
        let hops: Int
        let advState: Int
        let isEmergency: Bool
        let bpm: Int
        let measurementAge: Int?
        let producerBoot: UInt8?
        let producerSequence: UInt16?
        let livenessCounter: UInt8?
        let battery: Int?
        let batteryEstimated: Bool
        let hasIdentity: Bool
    }

    nonisolated private static func parseAdvertisement(_ data: Data?, advName: String?, fallbackID: String) -> ParsedAdv? {
        guard let data, data.count >= 9,
              data[0] == 0xFF, data[1] == 0xFF,
              data[2] == 0x42, data[3] == 0x41, data[4] == 0x4E, data[5] == 0x44
        else { return nil }

        let ageByte = data[8]
        let measurementAge: Int? = {
            if data.count >= 23 {
                let raw = UInt32(data[19])
                    | (UInt32(data[20]) << 8)
                    | (UInt32(data[21]) << 16)
                    | (UInt32(data[22]) << 24)
                return raw == UInt32.max ? nil : Int(raw)
            }
            return ageByte == 0xFF ? nil : Int(ageByte)
        }()
        // Offset 10 says WHERE the percent came from as well as what it is:
        // 0...100 is a real MAX17048 state of charge, 128...228 means the gauge
        // is not answering and the firmware substituted its much cruder SAADC
        // voltage estimate (percent = raw - 128), 0xFF is unknown. Anything
        // else is malformed. Keeping `raw <= 100` as the gauge-trusted test
        // means a garbled byte can never be mistaken for a gauge reading.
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
        let hasIdentity: Bool = data.count >= 12 && data[11] != 0
        let producerBoot: UInt8? = data.count >= 18 ? data[15] : nil
        let producerSequence: UInt16? = data.count >= 18
            ? UInt16(data[16]) | (UInt16(data[17]) << 8)
            : nil
        let livenessCounter: UInt8? = data.count >= 12 ? data[9] : nil

        let meshID: String
        let hops: Int
        if data.count >= 19 {
            meshID = String(format: "%02X%02X%02X", data[12], data[13], data[14])
            hops = Int(data[18])
        } else {
            // Legacy packet (no mesh header): identify by the advertised name,
            // which is this band's own "SOTE-AABBCC". If the name is absent
            // from this delivery, fall back to a peripheral-derived id — never
            // a shared literal, which would merge distinct bands into one row.
            meshID = Self.meshIDFromName(advName) ?? fallbackID
            hops = 0
        }

        return ParsedAdv(
            meshID: meshID,
            hops: hops,
            advState: Int(data[6]),
            isEmergency: data[6] == 0x01,
            bpm: Int(data[7]),
            measurementAge: measurementAge,
            producerBoot: producerBoot,
            producerSequence: producerSequence,
            livenessCounter: livenessCounter,
            battery: battery,
            batteryEstimated: batteryEstimated,
            hasIdentity: hasIdentity
        )
    }

    // Identity fragment ("BNDI") mfr layout — firmware M6b:
    //   [0..1] 0xFFFF, [2..5] "BNDI", [6..8] originator id, [9] boot id,
    //   [10] identity version, [11] total<<4 | index, [12] hops, [13..] chunk.
    private struct ParsedIdentityFrag {
        let meshID: String
        let boot: UInt8
        let version: UInt8
        let total: Int
        let index: Int
        let chunk: Data
    }

    nonisolated private static func parseIdentityFrag(_ data: Data?) -> ParsedIdentityFrag? {
        guard let data, data.count >= 14,
              data[0] == 0xFF, data[1] == 0xFF,
              data[2] == 0x42, data[3] == 0x4E, data[4] == 0x44, data[5] == 0x49  // "BNDI"
        else { return nil }
        let total = Int(data[11] >> 4)
        let index = Int(data[11] & 0x0F)
        guard total > 0, index < total else { return nil }
        return ParsedIdentityFrag(
            meshID: String(format: "%02X%02X%02X", data[6], data[7], data[8]),
            boot: data[9],
            version: data[10],
            total: total,
            index: index,
            chunk: data.subdata(in: 13..<data.count)
        )
    }

    private func ingestIdentityFrag(_ frag: ParsedIdentityFrag) {
        var buffer = identityFrags[frag.meshID]
        // A different boot (power cycle) or version (re-inject) invalidates
        // everything collected so far — never splice chunks across versions.
        if buffer == nil || buffer!.boot != frag.boot
            || buffer!.version != frag.version || buffer!.total != frag.total {
            buffer = IdentityFragBuffer(boot: frag.boot, version: frag.version,
                                        total: frag.total, chunks: [:], updatedAt: Date())
        }
        buffer!.chunks[frag.index] = frag.chunk
        buffer!.updatedAt = Date()
        identityFrags[frag.meshID] = buffer

        guard buffer!.chunks.count == frag.total else { return }
        var assembled = Data()
        for i in 0..<frag.total {
            guard let chunk = buffer!.chunks[i] else { return }
            assembled.append(chunk)
        }
        // The GATT read (direct connection) stays authoritative: mesh identity
        // only fills the slot while it's empty — which is exactly the relay-only
        // case, plus a head start for direct bands before the read completes.
        // Fragments rebroadcast continuously, so a band whose row appears later
        // (or whose identity was reset on an SOS transition) heals on its own.
        // A record that failed to parse stays unparsable for the whole SOS
        // session (the band refuses identity writes in SOS), so don't re-parse
        // every repeat (audit 2026-10-19).
        guard var band = bandsByMesh[frag.meshID], band.identity == nil,
              assembled != buffer!.unreadable else { return }
        guard let identity = Self.parseIdentity(from: assembled) else {
            identityFrags[frag.meshID]?.unreadable = assembled
            return
        }
        band.identity = identity
        bandsByMesh[frag.meshID] = band
        republishBands()
    }

    // Neighbour report ("BNDN") mfr layout — firmware M7:
    //   [0..1] 0xFFFF, [2..5] "BNDN", [6..8] reporter id, [9] boot id,
    //   [10] seq, [11] hops, [12] count, [13..] entries of 4 B:
    //   neighbour id (3 B) + RSSI (1 B, stored as -dBm).
    private struct ParsedNeighborReport {
        let reporter: String
        let entries: [(id: String, rssi: Int)]
    }

    nonisolated private static func parseNeighborReport(_ data: Data?) -> ParsedNeighborReport? {
        guard let data, data.count >= 17,
              data[0] == 0xFF, data[1] == 0xFF,
              data[2] == 0x42, data[3] == 0x4E, data[4] == 0x44, data[5] == 0x4E  // "BNDN"
        else { return nil }
        let count = Int(data[12])
        guard count >= 1, data.count >= 13 + count * 4 else { return nil }
        var entries: [(id: String, rssi: Int)] = []
        for i in 0..<count {
            let off = 13 + i * 4
            entries.append((
                id: String(format: "%02X%02X%02X", data[off], data[off + 1], data[off + 2]),
                rssi: -Int(data[off + 3])
            ))
        }
        return ParsedNeighborReport(
            reporter: String(format: "%02X%02X%02X", data[6], data[7], data[8]),
            entries: entries
        )
    }

    private func ingestNeighborReport(_ report: ParsedNeighborReport) {
        var table = neighborReports[report.reporter] ?? [:]
        let now = Date()
        for entry in report.entries {
            table[entry.id] = (entry.rssi, now)
        }
        neighborReports[report.reporter] = table
        // No publish here: the edge list is rebuilt at 1 Hz in
        // recomputeReachability — plenty for a map that changes slowly.
    }

    /// Rebuild the published mesh-map edge list. Called at 1 Hz from the
    /// reachability loop. Stale samples are deliberately INCLUDED — every edge
    /// carries its lastSeen date and the map renders quiet links greyed-out
    /// instead of erasing them, so the operator keeps seeing that a person WAS
    /// there. The list only resets on refresh() (which clears the backing
    /// dictionaries), never by timeout.
    private func rebuildMeshEdges() {
        var edges: [MeshEdge] = []
        for (mesh, sample) in phoneDirectRssi {
            edges.append(MeshEdge(from: Self.phoneNodeID, to: mesh,
                                  rssi: sample.rssi, lastSeen: sample.at))
        }
        for (reporter, table) in neighborReports {
            for (target, sample) in table {
                edges.append(MeshEdge(from: reporter, to: target,
                                      rssi: sample.rssi, lastSeen: sample.at))
            }
        }
        edges.sort { $0.id < $1.id }   // stable order → cheap Equatable gate
        if edges != meshEdges { meshEdges = edges }
    }

    nonisolated private static func meshIDFromName(_ name: String?) -> String? {
        guard let name, name.hasPrefix("SOTE-") else { return nil }
        let suffix = String(name.dropFirst("SOTE-".count)).uppercased()
        return suffix.isEmpty ? nil : suffix
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            // Only the inflight op's connection may proceed; anything else is a
            // stray (e.g. from an op we already abandoned) — drop it.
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
            // must not kill the CURRENT op.
            guard self.inflight?.peripheral.identifier == peripheral.identifier else { return }
            self.advanceQueue()   // connect failed — nothing to tear down
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.inflight?.peripheral.identifier == peripheral.identifier else { return }
            // Either the teardown we asked for (finishing) or an unexpected
            // mid-op drop — both end the op here, and only here.
            self.advanceQueue()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEScanner: CBPeripheralDelegate {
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
                self.finishInflight()
                return
            }
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.isCurrentOp(peripheral), let kind = self.inflight?.kind else { return }
            switch kind {
            case .writeCmd(let cmd):
                guard let chr = service.characteristics?.first(where: { $0.uuid == Self.commandCharUUID }) else {
                    self.finishInflight()
                    return
                }
                peripheral.writeValue(Data([cmd]), for: chr, type: .withResponse)
            case .readIdentity:
                guard let chr = service.characteristics?.first(where: { $0.uuid == Self.identityCharUUID }) else {
                    self.finishInflight()
                    return
                }
                peripheral.readValue(for: chr)
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        Task { @MainActor in
            guard self.isCurrentOp(peripheral) else { return }
            self.finishInflight()
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let pid = peripheral.identifier
        let value = characteristic.value
        let uuid = characteristic.uuid
        Task { @MainActor in
            // Record a valid identity even if the op is stale — the data is
            // real and useful regardless of queue timing.
            if uuid == Self.identityCharUUID, error == nil,
               let identity = Self.parseIdentity(from: value),
               let mesh = self.meshForPeripheral[pid],
               var band = self.bandsByMesh[mesh] {
                band.identity = identity
                self.bandsByMesh[mesh] = band
                self.republishBands()
            }
            guard self.isCurrentOp(peripheral) else { return }
            self.finishInflight()
        }
    }

    nonisolated private static func parseIdentity(from data: Data?) -> PersonIdentity? {
        guard let data, let raw = String(data: data, encoding: .utf8) else { return nil }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3, let age = Int(parts[1]) else { return nil }

        let birthday: Date? = {
            guard parts.count >= 4 else { return nil }
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd"
            fmt.timeZone = TimeZone(secondsFromGMT: 0)
            fmt.locale = Locale(identifier: "en_US_POSIX")
            return fmt.date(from: String(parts[3]))
        }()

        // Optional fields 5, 7, 8 (SSN, predispositions, emergency contact).
        // Inject drops trailing blanks entirely and writes an empty
        // placeholder for a blank field that has a filled one after it — so
        // "no field at all" and "empty field" both read as "not recorded".
        // Field 6 (index 5) is the reserved former blood-type slot (decision
        // D3): never read, even when a band on older firmware still carries
        // one — current firmware blanks it on write and migrates at boot.
        func optionalField(_ index: Int) -> String? {
            guard parts.count > index else { return nil }
            let raw = String(parts[index]).trimmingCharacters(in: .whitespaces)
            return raw.isEmpty ? nil : raw
        }

        return PersonIdentity(
            name: String(parts[0]),
            age: age,
            gender: String(parts[2]),
            birthday: birthday,
            ssn: optionalField(4),
            predispositions: optionalField(6),
            emergencyContact: optionalField(7)
        )
    }
}
