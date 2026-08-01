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
    private var retiredBoots: Set<UInt8>

    init(lastBeatTime: Date? = nil) {
        self.lastBeatTime = lastBeatTime
        producerBoot = nil
        producerSequence = nil
        measurementAgeAtReceipt = nil
        receivedBPM = nil
        retiredBoots = []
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
            receivedAt: receivedAt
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
    /// stream. Delayed duplicates and packets from retired boots cannot replace
    /// either vitals or the measurement anchor.
    private mutating func observe(
        measurementAge: Int?,
        producerBoot: UInt8?,
        producerSequence: UInt16?,
        receivedAt: Date
    ) -> Bool {
        guard let boot = producerBoot, let sequence = producerSequence else {
            observeLegacy(measurementAge: measurementAge, receivedAt: receivedAt)
            return true
        }

        guard let currentBoot = self.producerBoot,
              let currentSequence = self.producerSequence else {
            self.producerBoot = boot
            self.producerSequence = sequence
            applyAcceptedAge(measurementAge, receivedAt: receivedAt, streamIsNew: false)
            return true
        }

        if boot != currentBoot {
            guard !retiredBoots.contains(boot) else { return false }
            retiredBoots.insert(currentBoot)
            self.producerBoot = boot
            self.producerSequence = sequence
            applyAcceptedAge(measurementAge, receivedAt: receivedAt, streamIsNew: true)
            return true
        }

        let delta = sequence &- currentSequence
        guard delta != 0 else { return false }
        guard delta < 0x8000 else { return false }

        self.producerSequence = sequence
        applyAcceptedAge(measurementAge, receivedAt: receivedAt, streamIsNew: false)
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
