import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

@main
struct HRMHeartMeasurementFreshnessTests {
    static func main() {
        let start = Date(timeIntervalSince1970: 1_000)

        var state = HRMHeartMeasurementFreshness()
        var update = state.ingest(
            rawBPM: 72,
            measurementAge: 3,
            producerBoot: 7,
            producerSequence: 42,
            receivedAt: start,
            staleAfter: 10
        )
        require(update.displayBPM == 72, "initial recent BPM must be visible")
        require(update.lastBeatTime == Date(timeIntervalSince1970: 997),
                "initial age must anchor measurement time")

        update = state.ingest(
            rawBPM: 72,
            measurementAge: 4,
            producerBoot: 7,
            producerSequence: 43,
            receivedAt: start.addingTimeInterval(1),
            staleAfter: 10
        )
        require(update.lastBeatTime == Date(timeIntervalSince1970: 997),
                "advancing age must preserve the original measurement anchor")
        require(update.displayBPM == 72, "the measurement must remain visible before timeout")

        // Persist and restore before replaying the identical current packet.
        // This covers app relaunch as well as in-process duplicates.
        let encoded = try! JSONEncoder().encode(state)
        var restored = try! JSONDecoder().decode(
            HRMHeartMeasurementFreshness.self,
            from: encoded
        )
        update = restored.ingest(
            rawBPM: 72,
            measurementAge: 4,
            producerBoot: 7,
            producerSequence: 43,
            receivedAt: start.addingTimeInterval(12),
            staleAfter: 10
        )
        require(update.lastBeatTime == Date(timeIntervalSince1970: 997),
                "a delayed duplicate must not move the measurement anchor")
        require(update.displayBPM == 0,
                "a delayed duplicate must not republish stale BPM as fresh")

        update = restored.ingest(
            rawBPM: 71,
            measurementAge: 3,
            producerBoot: 7,
            producerSequence: 42,
            receivedAt: start.addingTimeInterval(13),
            staleAfter: 10
        )
        require(update.lastBeatTime == Date(timeIntervalSince1970: 997),
                "an older packet must not move the measurement anchor")
        require(update.receivedBPM == 72,
                "an older packet must not replace accepted vitals")

        update = restored.ingest(
            rawBPM: 73,
            measurementAge: 0,
            producerBoot: 7,
            producerSequence: 44,
            receivedAt: start.addingTimeInterval(60),
            staleAfter: 10
        )
        require(update.lastBeatTime == Date(timeIntervalSince1970: 1_060),
                "a newer generation with reset age must establish a new measurement")
        require(update.displayBPM == 73, "a new measurement must be visible")

        update = restored.ingest(
            rawBPM: 0,
            measurementAge: 1,
            producerBoot: 7,
            producerSequence: 45,
            receivedAt: start.addingTimeInterval(61),
            staleAfter: 10
        )
        require(update.displayBPM == 0,
                "wire BPM zero must immediately clear a prior valid reading")
        require(update.lastBeatTime == Date(timeIntervalSince1970: 1_060),
                "waiting must retain the historical measurement timestamp")

        var rollover = HRMHeartMeasurementFreshness()
        _ = rollover.ingest(
            rawBPM: 65,
            measurementAge: 9,
            producerBoot: 9,
            producerSequence: UInt16.max,
            receivedAt: start,
            staleAfter: 10
        )
        update = rollover.ingest(
            rawBPM: 66,
            measurementAge: 0,
            producerBoot: 9,
            producerSequence: 0,
            receivedAt: start.addingTimeInterval(60),
            staleAfter: 10
        )
        require(update.displayBPM == 66,
                "sequence rollover must accept the next producer generation")
        require(update.lastBeatTime == Date(timeIntervalSince1970: 1_060),
                "sequence rollover must allow a new measurement anchor")

        var reboot = HRMHeartMeasurementFreshness()
        _ = reboot.ingest(
            rawBPM: 60,
            measurementAge: 3,
            producerBoot: 1,
            producerSequence: 10,
            receivedAt: start,
            staleAfter: 10
        )
        _ = reboot.ingest(
            rawBPM: 61,
            measurementAge: 0,
            producerBoot: 2,
            producerSequence: 1,
            receivedAt: start.addingTimeInterval(60),
            staleAfter: 10
        )
        update = reboot.ingest(
            rawBPM: 60,
            measurementAge: 0,
            producerBoot: 1,
            producerSequence: 11,
            receivedAt: start.addingTimeInterval(61),
            staleAfter: 10
        )
        require(update.lastBeatTime == Date(timeIntervalSince1970: 1_060),
                "a delayed packet from a superseded boot must not move the anchor")

        update = reboot.ingest(
            rawBPM: 0,
            measurementAge: nil,
            producerBoot: 2,
            producerSequence: 2,
            receivedAt: start.addingTimeInterval(62),
            staleAfter: 10
        )
        require(update.lastBeatTime == nil, "unknown age must clear the measurement timestamp")
        require(update.displayBPM == 0, "unknown age must not display a BPM")

        print("HRM heart measurement freshness: PASS")
    }
}
