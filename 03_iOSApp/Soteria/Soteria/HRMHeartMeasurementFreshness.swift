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
    private var measurementAgeAtReceipt: Int?
    private var receivedBPM: Int?
    // A serial-number comparison is trustworthy only while producer progress
    // remains recent. These optional fields preserve Codable compatibility
    // with snapshots written before stream quarantine existed.
    private var lastProducerProgressAt: Date?
    private var candidateBoot: UInt8?
    private var candidateSequence: UInt16?
    private var candidateStartedAt: Date?
    private var candidateLastProgressAt: Date?

    init(lastBeatTime: Date? = nil) {
        self.lastBeatTime = lastBeatTime
        producerBoot = nil
        producerSequence = nil
        measurementAgeAtReceipt = nil
        receivedBPM = nil
        lastProducerProgressAt = nil
        candidateBoot = nil
        candidateSequence = nil
        candidateStartedAt = nil
        candidateLastProgressAt = nil
    }

    mutating func ingest(
        rawBPM: Int,
        measurementAge: Int?,
        producerBoot: UInt8?,
        producerSequence: UInt16?,
        receivedAt: Date,
        staleAfter: TimeInterval
    ) -> HRMHeartMeasurementUpdate {
        let accepted = observe(
            measurementAge: measurementAge,
            producerBoot: producerBoot,
            producerSequence: producerSequence,
            receivedAt: receivedAt,
            staleAfter: staleAfter
        )
        if accepted || receivedBPM == nil {
            receivedBPM = rawBPM
        }

        let effectiveBPM = receivedBPM ?? rawBPM
        let displayBPM: Int
        let updatedAt: Date?
        switch effectiveBPM {
        case 255:
            displayBPM = 255
            updatedAt = nil
        case 1...254:
            let fresh = lastBeatTime.map {
                max(0, receivedAt.timeIntervalSince($0)) < staleAfter
            } ?? false
            displayBPM = fresh ? effectiveBPM : 0
            updatedAt = lastBeatTime
        default:
            // Zero means waiting/no reading now. Clear a previously visible BPM
            // immediately while retaining the historical measurement timestamp.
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
        producerBoot: UInt8?,
        producerSequence: UInt16?,
        receivedAt: Date,
        staleAfter: TimeInterval
    ) -> Bool {
        guard let boot = producerBoot, let sequence = producerSequence else {
            self.producerBoot = nil
            self.producerSequence = nil
            lastProducerProgressAt = nil
            clearCandidate()
            observeLegacy(measurementAge: measurementAge, receivedAt: receivedAt)
            return true
        }

        guard let currentBoot = self.producerBoot,
              let currentSequence = self.producerSequence else {
            self.producerBoot = boot
            self.producerSequence = sequence
            lastProducerProgressAt = receivedAt
            clearCandidate()
            applyAcceptedAge(measurementAge, receivedAt: receivedAt, streamIsNew: false)
            return true
        }

        let progressAge = lastProducerProgressAt.map {
            receivedAt.timeIntervalSince($0)
        }
        let currentStreamIsTrusted = boot == currentBoot
            && progressAge.map { $0 >= 0 && $0 < staleAfter } == true

        if currentStreamIsTrusted {
            let delta = sequence &- currentSequence
            guard delta != 0 else { return false }
            guard delta < 0x8000 else { return false }

            self.producerSequence = sequence
            lastProducerProgressAt = receivedAt
            clearCandidate()
            applyAcceptedAge(measurementAge, receivedAt: receivedAt, streamIsNew: false)
            return true
        }

        guard confirmAmbiguousStream(
            boot: boot,
            sequence: sequence,
            receivedAt: receivedAt,
            staleAfter: staleAfter
        ) else { return false }

        applyAcceptedAge(measurementAge, receivedAt: receivedAt, streamIsNew: true)
        return true
    }

    private mutating func clearCandidate() {
        candidateBoot = nil
        candidateSequence = nil
        candidateStartedAt = nil
        candidateLastProgressAt = nil
    }

    /// Natural relay/OS replay is bounded to seconds. Requiring coherent
    /// producer progress for the full display-staleness window prevents those
    /// packets from reviving old vitals. Deliberate long-duration radio replay
    /// is outside this non-cryptographic telemetry protocol's threat model.
    private mutating func confirmAmbiguousStream(
        boot: UInt8,
        sequence: UInt16,
        receivedAt: Date,
        staleAfter: TimeInterval
    ) -> Bool {
        guard candidateBoot == boot,
              let previousSequence = candidateSequence,
              let startedAt = candidateStartedAt,
              let previousProgressAt = candidateLastProgressAt else {
            candidateBoot = boot
            candidateSequence = sequence
            candidateStartedAt = receivedAt
            candidateLastProgressAt = receivedAt
            return false
        }

        let delta = sequence &- previousSequence
        guard delta != 0, delta < 0x8000 else { return false }

        let progressGap = receivedAt.timeIntervalSince(previousProgressAt)
        guard progressGap >= 0 else { return false }
        guard progressGap <= staleAfter else {
            candidateSequence = sequence
            candidateStartedAt = receivedAt
            candidateLastProgressAt = receivedAt
            return false
        }

        candidateSequence = sequence
        candidateLastProgressAt = receivedAt
        guard receivedAt.timeIntervalSince(startedAt) >= staleAfter else {
            return false
        }

        self.producerBoot = boot
        self.producerSequence = sequence
        lastProducerProgressAt = receivedAt
        clearCandidate()
        return true
    }

    private mutating func observeLegacy(measurementAge: Int?, receivedAt: Date) {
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
}
