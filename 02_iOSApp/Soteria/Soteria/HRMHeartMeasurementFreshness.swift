import Foundation

/// Stable producer cursor carried by current mesh BAND packets.
/// Sequence ordering uses the same half-range rule as the nRF52 firmware so
/// rollover from 65,535 to zero remains forward progress.
struct HRMHeartPacketGeneration: Codable, Equatable {
    let boot: UInt8
    let sequence: UInt16
}

struct HRMHeartMeasurementUpdate: Equatable {
    let receivedBPM: Int
    let displayBPM: Int
    let bpmUpdatedAt: Date?
    let lastBeatTime: Date?
}

/// Persists the producer generation and original measurement anchor for one
/// band. Receipt time alone is never allowed to make a repeated packet fresh.
struct HRMHeartMeasurementFreshness: Codable, Equatable {
    private(set) var lastBeatTime: Date?
    private var producerBoot: UInt8?
    private var producerSequence: UInt16?
    // 16 = boot-id + uint16 mesh generation; 8 = the frozen 12-byte
    // advertisement's one-byte liveness counter. Optional fields preserve
    // synthesized Codable compatibility with older persisted snapshots.
    private var producerSequenceBits: UInt8?
    private var measurementAgeAtReceipt: Int?
    private var receivedBPM: Int?
    private var lastProducerProgressAt: Date?

    private var candidateBoot: UInt8?
    private var candidateSequence: UInt16?
    private var candidateSequenceBits: UInt8?
    private var candidateLivenessCounter: UInt8?
    private var candidateProgressCount: UInt8?
    private var candidateStartedAt: Date?
    private var candidateLastProgressAt: Date?

    init(lastBeatTime: Date? = nil) {
        self.lastBeatTime = lastBeatTime
        producerBoot = nil
        producerSequence = nil
        producerSequenceBits = nil
        measurementAgeAtReceipt = nil
        receivedBPM = nil
        lastProducerProgressAt = nil
        candidateBoot = nil
        candidateSequence = nil
        candidateSequenceBits = nil
        candidateLivenessCounter = nil
        candidateProgressCount = nil
        candidateStartedAt = nil
        candidateLastProgressAt = nil
    }

    /// Migration-only fallback for snapshots written before the persisted
    /// freshness reducer existed. Transport receipt is necessary but never
    /// sufficient: only a timestamped, recent real reading may be displayed.
    static func legacyDisplayBPM(
        rawBPM: Int,
        lastSeen: Date,
        bpmUpdatedAt: Date?,
        at now: Date,
        staleAfter: TimeInterval
    ) -> Int {
        guard (1...253).contains(rawBPM),   // 254/255 are sensor states, not readings
              Self.isFresh(lastSeen, at: now, staleAfter: staleAfter),
              let bpmUpdatedAt,
              Self.isFresh(bpmUpdatedAt, at: now, staleAfter: staleAfter) else {
            return 0
        }
        return rawBPM
    }

    mutating func ingest(
        rawBPM: Int,
        measurementAge: Int?,
        producerBoot: UInt8?,
        producerSequence: UInt16?,
        livenessCounter: UInt8? = nil,
        receivedAt: Date,
        staleAfter: TimeInterval,
        displayStaleAfter: TimeInterval? = nil
    ) -> HRMHeartMeasurementUpdate {
        invalidateFutureTimestamps(at: receivedAt)
        let accepted = observe(
            measurementAge: measurementAge,
            producerBoot: producerBoot,
            producerSequence: producerSequence,
            livenessCounter: livenessCounter,
            receivedAt: receivedAt,
            staleAfter: staleAfter
        )
        if accepted {
            receivedBPM = rawBPM
        }
        return presentation(at: receivedAt, staleAfter: staleAfter,
                            displayStaleAfter: displayStaleAfter)
    }

    /// True when the packet belongs to the ACCEPTED producer stream, that
    /// stream progressed within `staleAfter` (the same liveness window the
    /// reducer trusts for ordering), and the packet sits strictly behind the
    /// accepted cursor (half-range rule): a replayed or relay-delayed copy.
    /// Callers use it to keep such a copy's state bytes from overwriting
    /// newer ones. A duplicate of the accepted packet, an unsequenced legacy
    /// packet, any other stream, and anything after a receive gap (where a
    /// half-range comparison is ambiguous and the reducer re-confirms the
    /// stream first) are never "older".
    func isStrictlyOlderThanAccepted(
        producerBoot: UInt8?,
        producerSequence: UInt16?,
        livenessCounter: UInt8? = nil,
        receivedAt: Date,
        staleAfter: TimeInterval
    ) -> Bool {
        guard let current = currentCursor,
              let progressAt = lastProducerProgressAt,
              Self.isFresh(progressAt, at: receivedAt, staleAfter: staleAfter) else { return false }
        let packet: PacketCursor
        if let producerBoot, let producerSequence {
            packet = PacketCursor(boot: producerBoot, sequence: producerSequence,
                                  bits: 16, livenessCounter: livenessCounter)
        } else if let livenessCounter {
            packet = PacketCursor(boot: nil, sequence: UInt16(livenessCounter),
                                  bits: 8, livenessCounter: nil)
        } else {
            return false
        }
        return packet.isStrictlyOlder(than: current)
    }

    /// Re-renders persisted heart state against the current wall clock without
    /// accepting a radio packet. Restore calls this before publishing a row so a
    /// stale BPM cannot flash during the first reachability-loop interval.
    /// `staleAfter` is the STREAM-liveness window (how recently the producer
    /// must have progressed for a packet to be trusted) — it is replay
    /// protection and must stay small. `displayStaleAfter` is how long a
    /// completed measurement stays worth SHOWING, which has to track the
    /// firmware's HR cadence instead: since M5 the band measures once per ten
    /// minutes, and with the two conflated the row rendered a bare "—" for
    /// 59/60 of every cycle even though the reading was perfectly good and its
    /// exact age was displayed right next to it. Defaults to `staleAfter` so
    /// existing callers and the host tests keep their original semantics.
    mutating func presentation(
        at receivedAt: Date,
        staleAfter: TimeInterval,
        displayStaleAfter: TimeInterval? = nil
    ) -> HRMHeartMeasurementUpdate {
        invalidateFutureTimestamps(at: receivedAt)
        let effectiveBPM = receivedBPM ?? 0
        let displayBPM: Int
        let updatedAt: Date?
        switch effectiveBPM {
        case 254, 255:
            // Sensor STATES, not readings: 255 malfunction, 254 low signal (the
            // sensor works but sees no skin, contract 2026-09-25). Each is live only
            // while the producer is demonstrably progressing. Static
            // duplicates and restored stale state must not keep a superseded
            // state visible forever.
            let producerIsFresh = lastProducerProgressAt.map {
                Self.isFresh($0, at: receivedAt, staleAfter: staleAfter)
            } ?? false
            displayBPM = producerIsFresh ? effectiveBPM : 0
            updatedAt = nil
        case 1...253:
            let measurementIsFresh = lastBeatTime.map {
                Self.isFresh($0, at: receivedAt,
                             staleAfter: displayStaleAfter ?? staleAfter)
            } ?? false
            displayBPM = measurementIsFresh ? effectiveBPM : 0
            updatedAt = lastBeatTime
        default:
            // Zero means waiting/no reading now. Clear a previously visible BPM
            // immediately while retaining the historical measurement timestamp
            // whenever the accepted packet still supplies one.
            displayBPM = 0
            updatedAt = lastBeatTime
        }

        return HRMHeartMeasurementUpdate(
            receivedBPM: effectiveBPM,
            displayBPM: displayBPM,
            bpmUpdatedAt: updatedAt,
            lastBeatTime: lastBeatTime
        )
    }

    /// Returns true only when the packet belongs to the accepted producer
    /// stream. A boot byte is a token, not an ordered epoch: stream changes and
    /// same-stream packets after a stale receive gap must prove liveness first.
    private mutating func observe(
        measurementAge: Int?,
        producerBoot newBoot: UInt8?,
        producerSequence newSequence: UInt16?,
        livenessCounter: UInt8?,
        receivedAt: Date,
        staleAfter: TimeInterval
    ) -> Bool {
        let packet: PacketCursor?
        if let newBoot, let newSequence {
            packet = PacketCursor(
                boot: newBoot,
                sequence: newSequence,
                bits: 16,
                livenessCounter: livenessCounter
            )
        } else if let livenessCounter {
            packet = PacketCursor(
                boot: nil,
                sequence: UInt16(livenessCounter),
                bits: 8,
                livenessCounter: nil
            )
        } else {
            packet = nil
        }

        guard let packet else {
            // Unsequenced 9–11-byte packets predate the frozen 12-byte format.
            // They may initialize an empty row, but must never downgrade a
            // persisted ordered stream and make delayed packets fresh again.
            guard currentCursor == nil else { return false }
            observeUnsequencedLegacy(measurementAge: measurementAge, receivedAt: receivedAt)
            lastProducerProgressAt = receivedAt
            clearCandidate()
            return true
        }

        guard let current = currentCursor else {
            accept(
                packet,
                measurementAge: measurementAge,
                receivedAt: receivedAt,
                streamIsNew: true
            )
            return true
        }

        let progressAge = lastProducerProgressAt.map {
            Self.nonnegativeElapsed(from: $0, to: receivedAt) ?? .infinity
        } ?? .infinity
        if packet.isSameStream(as: current), progressAge < staleAfter {
            // Duplicates and backwards half-range packets are ignored and cannot
            // refresh the producer clock or start a competing candidate.
            guard packet.isStrictlyNewer(than: current) else { return false }
            accept(
                packet,
                measurementAge: measurementAge,
                receivedAt: receivedAt,
                streamIsNew: false
            )
            return true
        }

        return confirmAmbiguousStream(
            packet,
            measurementAge: measurementAge,
            receivedAt: receivedAt,
            staleAfter: staleAfter
        )
    }

    /// Natural relay/OS replay is bounded to seconds. Requiring producer progress
    /// spanning the full display-staleness window prevents those packets from
    /// reviving old vitals. Deliberate long-duration radio replay is outside this
    /// non-cryptographic telemetry protocol's threat model. Intermediate delivery
    /// gaps are intentionally unbounded because iOS may coalesce background BLE.
    private mutating func confirmAmbiguousStream(
        _ packet: PacketCursor,
        measurementAge: Int?,
        receivedAt: Date,
        staleAfter: TimeInterval
    ) -> Bool {
        guard let candidate = candidateCursor,
              packet.isSameStream(as: candidate),
              let startedAt = candidateStartedAt,
              let previousProgressAt = candidateLastProgressAt else {
            startCandidate(packet, receivedAt: receivedAt)
            return false
        }

        let progressGap = receivedAt.timeIntervalSince(previousProgressAt)
        guard progressGap >= 0 else {
            // A wall-clock correction invalidates persisted quarantine timing.
            // Rebase at this packet and demand a new full confirmation window.
            startCandidate(packet, receivedAt: receivedAt)
            return false
        }
        let generationAdvanced = packet.isStrictlyNewer(than: candidate)
        let livenessAdvanced = packet.hasNewerLiveness(than: candidate)
        guard generationAdvanced || livenessAdvanced else {
            if candidate.livenessCounter == nil,
               let livenessCounter = packet.livenessCounter,
               packet.sequence == candidate.sequence {
                // A snapshot from before inactive liveness persistence needs a
                // baseline first; it still must observe another forward value.
                candidateLivenessCounter = livenessCounter
                return false
            }
            // A duplicate must not restart quarantine. A backwards half-range
            // jump can be a genuine stream that advanced beyond a persisted
            // 8/16-bit cursor during a long suspension; rebase and demand a new
            // full window instead of wedging forever.
            let livenessChanged = packet.sequence == candidate.sequence
                && packet.livenessCounter != nil
                && candidate.livenessCounter != nil
                && packet.livenessCounter != candidate.livenessCounter
            // …but a copy only a few packets BEHIND the candidate is what a
            // relay backlog delivers (hop-0 N+2, then relayed N+1): restarting
            // the window on each of those kept a band from ever re-confirming
            // after a gap. Treat those like duplicates; only a far jump rebases.
            if packet.isSlightlyBehind(candidate)
                || packet.hasSlightlyOlderLiveness(than: candidate) {
                return false
            }
            if packet.sequence != candidate.sequence || livenessChanged {
                startCandidate(packet, receivedAt: receivedAt)
            }
            return false
        }

        candidateSequence = packet.sequence
        candidateLivenessCounter = packet.livenessCounter
        candidateLastProgressAt = receivedAt
        let progressCount = min(Int(candidateProgressCount ?? 0) + 1, 255)
        candidateProgressCount = UInt8(progressCount)
        guard progressCount >= 2,
              Self.nonnegativeElapsed(from: startedAt, to: receivedAt)
                  .map({ $0 >= staleAfter }) == true else {
            return false
        }

        accept(
            packet,
            measurementAge: measurementAge,
            receivedAt: receivedAt,
            streamIsNew: true
        )
        return true
    }

    private mutating func accept(
        _ packet: PacketCursor,
        measurementAge: Int?,
        receivedAt: Date,
        streamIsNew: Bool
    ) {
        producerBoot = packet.boot
        producerSequence = packet.sequence
        producerSequenceBits = packet.bits
        lastProducerProgressAt = receivedAt
        clearCandidate()
        applyAcceptedAge(
            measurementAge,
            receivedAt: receivedAt,
            streamIsNew: streamIsNew
        )
    }

    private mutating func startCandidate(_ packet: PacketCursor, receivedAt: Date) {
        candidateBoot = packet.boot
        candidateSequence = packet.sequence
        candidateSequenceBits = packet.bits
        candidateLivenessCounter = packet.livenessCounter
        candidateProgressCount = 0
        candidateStartedAt = receivedAt
        candidateLastProgressAt = receivedAt
    }

    private mutating func clearCandidate() {
        candidateBoot = nil
        candidateSequence = nil
        candidateSequenceBits = nil
        candidateLivenessCounter = nil
        candidateProgressCount = nil
        candidateStartedAt = nil
        candidateLastProgressAt = nil
    }

    private var currentCursor: PacketCursor? {
        guard let producerSequence else { return nil }
        let bits = producerSequenceBits ?? (producerBoot == nil ? 8 : 16)
        return PacketCursor(
            boot: producerBoot,
            sequence: producerSequence,
            bits: bits,
            livenessCounter: nil
        )
    }

    private var candidateCursor: PacketCursor? {
        guard let candidateSequence else { return nil }
        let bits = candidateSequenceBits ?? (candidateBoot == nil ? 8 : 16)
        return PacketCursor(
            boot: candidateBoot,
            sequence: candidateSequence,
            bits: bits,
            livenessCounter: candidateLivenessCounter
        )
    }

    private mutating func observeUnsequencedLegacy(
        measurementAge: Int?,
        receivedAt: Date
    ) {
        guard let age = measurementAge else {
            lastBeatTime = nil
            measurementAgeAtReceipt = nil
            return
        }

        let candidate = receivedAt.addingTimeInterval(-TimeInterval(age))
        if let previousAge = measurementAgeAtReceipt, age < previousAge {
            lastBeatTime = candidate
        } else {
            preserveEarlierAnchor(candidate)
        }
        measurementAgeAtReceipt = age
    }

    private mutating func applyAcceptedAge(
        _ measurementAge: Int?,
        receivedAt: Date,
        streamIsNew: Bool
    ) {
        guard let age = measurementAge else {
            lastBeatTime = nil
            measurementAgeAtReceipt = nil
            return
        }

        let candidate = receivedAt.addingTimeInterval(-TimeInterval(age))
        if streamIsNew {
            lastBeatTime = candidate
        } else if let previousAge = measurementAgeAtReceipt, age < previousAge {
            // Age is monotonic for one completed measurement. A regression in a
            // newer producer generation is the firmware's new-measurement reset.
            lastBeatTime = candidate
        } else {
            preserveEarlierAnchor(candidate)
        }
        measurementAgeAtReceipt = age
    }

    private mutating func preserveEarlierAnchor(_ candidate: Date) {
        if let existing = lastBeatTime {
            lastBeatTime = min(existing, candidate)
        } else {
            lastBeatTime = candidate
        }
    }

    /// A wall-clock rollback makes future-dated persisted observations
    /// untrustworthy. Clear their presentation state permanently so it cannot
    /// revive when wall time later catches up; retain only the accepted cursor
    /// so new radio progress must still complete the normal quarantine.
    private mutating func invalidateFutureTimestamps(at now: Date) {
        if let lastProducerProgressAt,
           Self.nonnegativeElapsed(from: lastProducerProgressAt, to: now) == nil {
            receivedBPM = nil
            lastBeatTime = nil
            self.lastProducerProgressAt = nil
        } else if let lastBeatTime,
                  Self.nonnegativeElapsed(from: lastBeatTime, to: now) == nil {
            receivedBPM = nil
            self.lastBeatTime = nil
        }

        let candidateStartsInFuture = candidateStartedAt.map {
            Self.nonnegativeElapsed(from: $0, to: now) == nil
        } ?? false
        let candidateProgressesInFuture = candidateLastProgressAt.map {
            Self.nonnegativeElapsed(from: $0, to: now) == nil
        } ?? false
        if candidateStartsInFuture || candidateProgressesInFuture {
            clearCandidate()
        }
    }

    private static func nonnegativeElapsed(
        from earlier: Date,
        to later: Date
    ) -> TimeInterval? {
        let elapsed = later.timeIntervalSince(earlier)
        return elapsed >= 0 ? elapsed : nil
    }

    private static func isFresh(
        _ timestamp: Date,
        at now: Date,
        staleAfter: TimeInterval
    ) -> Bool {
        nonnegativeElapsed(from: timestamp, to: now)
            .map({ $0 < staleAfter }) == true
    }

    private struct PacketCursor {
        let boot: UInt8?
        let sequence: UInt16
        let bits: UInt8
        let livenessCounter: UInt8?

        func isSameStream(as other: PacketCursor) -> Bool {
            bits == other.bits && (bits == 8 || boot == other.boot)
        }

        func isStrictlyNewer(than other: PacketCursor) -> Bool {
            guard isSameStream(as: other) else { return false }
            if bits == 8 {
                let delta = UInt8(truncatingIfNeeded: sequence)
                    &- UInt8(truncatingIfNeeded: other.sequence)
                return delta != 0 && delta < 0x80
            }
            let delta = sequence &- other.sequence
            return delta != 0 && delta < 0x8000
        }

        /// Behind `other` by at least one but fewer than a relay backlog could
        /// explain (the firmware drops queued relays after 2 s; 1 Hz packets).
        static let backlogTolerance16: UInt16 = 64
        static let backlogTolerance8: UInt8 = 16

        func isStrictlyOlder(than other: PacketCursor) -> Bool {
            guard isSameStream(as: other) else { return false }
            if bits == 8 {
                let delta = UInt8(truncatingIfNeeded: other.sequence)
                    &- UInt8(truncatingIfNeeded: sequence)
                return delta != 0 && delta < 0x80
            }
            let delta = other.sequence &- sequence
            return delta != 0 && delta < 0x8000
        }

        func isSlightlyBehind(_ other: PacketCursor) -> Bool {
            guard isSameStream(as: other) else { return false }
            if bits == 8 {
                let delta = UInt8(truncatingIfNeeded: other.sequence)
                    &- UInt8(truncatingIfNeeded: sequence)
                return delta != 0 && delta < Self.backlogTolerance8
            }
            let delta = other.sequence &- sequence
            return delta != 0 && delta < Self.backlogTolerance16
        }

        func hasSlightlyOlderLiveness(than other: PacketCursor) -> Bool {
            guard bits == 16,
                  isSameStream(as: other),
                  sequence == other.sequence,
                  let livenessCounter,
                  let otherCounter = other.livenessCounter else { return false }
            let delta = otherCounter &- livenessCounter
            return delta != 0 && delta < Self.backlogTolerance8
        }

        func hasNewerLiveness(than other: PacketCursor) -> Bool {
            guard bits == 16,
                  isSameStream(as: other),
                  sequence == other.sequence,
                  let livenessCounter,
                  let otherCounter = other.livenessCounter else { return false }
            let delta = livenessCounter &- otherCounter
            return delta != 0 && delta < 0x80
        }
    }
}
