import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

private func legacySnapshot(
    bpm: Int,
    bpmUpdatedAt: Date?,
    lastSeen: Date
) -> DiscoveredBand {
    let band = DiscoveredBand(
        id: "ABC123",
        name: "SOTE-ABC123",
        rssi: -60,
        hops: 0,
        advState: 1,
        isEmergency: false,
        bpm: bpm,
        bpmUpdatedAt: bpmUpdatedAt,
        lastBeatTime: bpmUpdatedAt,
        heartFreshness: nil,
        lastReceivedBpm: bpm,
        hasIdentity: false,
        identity: nil,
        canConnect: false,
        isReachable: true,
        isLost: false,
        lastSeen: lastSeen,
        battery: 80,
        firstSeen: lastSeen
    )
    let encoded = try! JSONEncoder().encode(band)
    var object = try! JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    object.removeValue(forKey: "heartFreshness")
    let legacyData = try! JSONSerialization.data(withJSONObject: object)
    return try! JSONDecoder().decode(DiscoveredBand.self, from: legacyData)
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

        var preQuarantineObject = try! JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        preQuarantineObject.removeValue(forKey: "producerSequenceBits")
        preQuarantineObject.removeValue(forKey: "lastProducerProgressAt")
        preQuarantineObject.removeValue(forKey: "candidateBoot")
        preQuarantineObject.removeValue(forKey: "candidateSequence")
        preQuarantineObject.removeValue(forKey: "candidateLivenessCounter")
        preQuarantineObject.removeValue(forKey: "candidateProgressCount")
        preQuarantineObject.removeValue(forKey: "candidateStartedAt")
        preQuarantineObject.removeValue(forKey: "candidateLastProgressAt")
        preQuarantineObject["retiredBoots"] = []
        let preQuarantineData = try! JSONSerialization.data(withJSONObject: preQuarantineObject)
        _ = try! JSONDecoder().decode(
            HRMHeartMeasurementFreshness.self,
            from: preQuarantineData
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
        require(update.displayBPM == 0,
                "the first packet after a stale receive gap must remain quarantined")
        _ = restored.ingest(
            rawBPM: 73,
            measurementAge: 5,
            producerBoot: 7,
            producerSequence: 49,
            receivedAt: start.addingTimeInterval(65),
            staleAfter: 10
        )
        update = restored.ingest(
            rawBPM: 73,
            measurementAge: 0,
            producerBoot: 7,
            producerSequence: 54,
            receivedAt: start.addingTimeInterval(70),
            staleAfter: 10
        )
        require(update.lastBeatTime == Date(timeIntervalSince1970: 1_070),
                "coherent progress after a gap must establish a new measurement")
        require(update.displayBPM == 73, "a confirmed new measurement must be visible")

        update = restored.ingest(
            rawBPM: 0,
            measurementAge: 0,
            producerBoot: 7,
            producerSequence: 54,
            receivedAt: start.addingTimeInterval(70.5),
            staleAfter: 10
        )
        require(update.displayBPM == 73,
                "a duplicate generation must not change vitals, including BPM zero")

        update = restored.ingest(
            rawBPM: 0,
            measurementAge: 1,
            producerBoot: 7,
            producerSequence: 55,
            receivedAt: start.addingTimeInterval(71),
            staleAfter: 10
        )
        require(update.displayBPM == 0,
                "wire BPM zero must immediately clear a prior valid reading")
        require(update.lastBeatTime == Date(timeIntervalSince1970: 1_070),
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
            receivedAt: start.addingTimeInterval(1),
            staleAfter: 10
        )
        require(update.displayBPM == 66,
                "sequence rollover must accept the next producer generation")
        require(update.lastBeatTime == Date(timeIntervalSince1970: 1_001),
                "sequence rollover must allow a new measurement anchor")

        // An unseen boot is not proof that a packet is newer. Quarantine an
        // ambiguous producer stream for a full stale window and require
        // coherent sequence progress before publishing its vitals.
        var streamSwitch = HRMHeartMeasurementFreshness()
        _ = streamSwitch.ingest(
            rawBPM: 60, measurementAge: 3, producerBoot: 1, producerSequence: 10,
            receivedAt: start, staleAfter: 10
        )
        update = streamSwitch.ingest(
            rawBPM: 88, measurementAge: 0, producerBoot: 99, producerSequence: 500,
            receivedAt: start.addingTimeInterval(1), staleAfter: 10
        )
        require(update.receivedBPM == 60,
                "an unseen boot must not replace accepted vitals immediately")
        update = streamSwitch.ingest(
            rawBPM: 88, measurementAge: 4, producerBoot: 99, producerSequence: 504,
            receivedAt: start.addingTimeInterval(5), staleAfter: 10
        )
        require(update.receivedBPM == 60,
                "short ambiguous stream progress must remain quarantined")
        update = streamSwitch.ingest(
            rawBPM: 88, measurementAge: 0, producerBoot: 99, producerSequence: 510,
            receivedAt: start.addingTimeInterval(11), staleAfter: 10
        )
        require(update.displayBPM == 88,
                "a coherently advancing stream must recover after quarantine")

        // A long receive gap makes even a same-boot half-range comparison
        // ambiguous. Persisting the candidate must preserve safe recovery.
        var gapRecovery = HRMHeartMeasurementFreshness()
        _ = gapRecovery.ingest(
            rawBPM: 64, measurementAge: 0, producerBoot: 7, producerSequence: 100,
            receivedAt: start, staleAfter: 10
        )
        update = gapRecovery.ingest(
            rawBPM: 79, measurementAge: 0, producerBoot: 7, producerSequence: 101,
            receivedAt: start.addingTimeInterval(20), staleAfter: 10
        )
        require(update.displayBPM == 0,
                "the first packet after a stale gap must not revive BPM")
        let encodedCandidate = try! JSONEncoder().encode(gapRecovery)
        var oldCandidateObject = try! JSONSerialization.jsonObject(with: encodedCandidate) as! [String: Any]
        oldCandidateObject.removeValue(forKey: "producerSequenceBits")
        oldCandidateObject.removeValue(forKey: "candidateSequenceBits")
        oldCandidateObject.removeValue(forKey: "candidateLivenessCounter")
        oldCandidateObject.removeValue(forKey: "candidateProgressCount")
        let oldCandidateData = try! JSONSerialization.data(withJSONObject: oldCandidateObject)
        gapRecovery = try! JSONDecoder().decode(
            HRMHeartMeasurementFreshness.self,
            from: oldCandidateData
        )
        _ = gapRecovery.ingest(
            rawBPM: 79, measurementAge: 5, producerBoot: 7, producerSequence: 106,
            receivedAt: start.addingTimeInterval(25), staleAfter: 10
        )
        update = gapRecovery.ingest(
            rawBPM: 79, measurementAge: 0, producerBoot: 7, producerSequence: 112,
            receivedAt: start.addingTimeInterval(31), staleAfter: 10
        )
        require(update.displayBPM == 79,
                "same-boot stream must recover after persisted quarantine")

        // A genuine inactive stream keeps proving liveness even though BPM zero
        // itself is static. The first post-gap packet remains quarantined; a
        // later producer generation spanning the stale window must be accepted.
        var inactiveRecovery = HRMHeartMeasurementFreshness()
        _ = inactiveRecovery.ingest(
            rawBPM: 255, measurementAge: nil, producerBoot: 4, producerSequence: 20,
            livenessCounter: 1,
            receivedAt: start, staleAfter: 10
        )
        update = inactiveRecovery.ingest(
            rawBPM: 0, measurementAge: nil, producerBoot: 4, producerSequence: 21,
            livenessCounter: 2,
            receivedAt: start.addingTimeInterval(20), staleAfter: 10
        )
        require(update.displayBPM == 0,
                "a stale malfunction must not remain visibly live during quarantine")
        require(update.receivedBPM == 255,
                "the first inactive packet after a gap must remain quarantined")
        update = inactiveRecovery.ingest(
            rawBPM: 0, measurementAge: nil, producerBoot: 4, producerSequence: 21,
            livenessCounter: 3,
            receivedAt: start.addingTimeInterval(31), staleAfter: 10
        )
        require(update.receivedBPM == 255,
                "one later liveness value must not confirm a solitary candidate")
        update = inactiveRecovery.ingest(
            rawBPM: 0, measurementAge: nil, producerBoot: 4, producerSequence: 21,
            livenessCounter: 4,
            receivedAt: start.addingTimeInterval(42), staleAfter: 10
        )
        require(update.receivedBPM == 0 && update.displayBPM == 0,
                "periodic inactive liveness must confirm the newer zero generation")

        var inactiveLivenessRebase = HRMHeartMeasurementFreshness()
        _ = inactiveLivenessRebase.ingest(
            rawBPM: 68, measurementAge: 0,
            producerBoot: 6, producerSequence: 30, livenessCounter: 1,
            receivedAt: start, staleAfter: 10
        )
        _ = inactiveLivenessRebase.ingest(
            rawBPM: 0, measurementAge: nil,
            producerBoot: 6, producerSequence: 31, livenessCounter: 2,
            receivedAt: start.addingTimeInterval(20), staleAfter: 10
        )
        update = inactiveLivenessRebase.ingest(
            rawBPM: 0, measurementAge: nil,
            producerBoot: 6, producerSequence: 31, livenessCounter: 200,
            receivedAt: start.addingTimeInterval(200), staleAfter: 10
        )
        require(update.receivedBPM == 68,
                "an ambiguous half-range liveness jump must rebase, not publish")
        update = inactiveLivenessRebase.ingest(
            rawBPM: 0, measurementAge: nil,
            producerBoot: 6, producerSequence: 31, livenessCounter: 201,
            receivedAt: start.addingTimeInterval(211), staleAfter: 10
        )
        require(update.receivedBPM == 68,
                "a rebased stream still needs two forward observations")
        update = inactiveLivenessRebase.ingest(
            rawBPM: 0, measurementAge: nil,
            producerBoot: 6, producerSequence: 31, livenessCounter: 202,
            receivedAt: start.addingTimeInterval(222), staleAfter: 10
        )
        require(update.receivedBPM == 0,
                "rebased inactive liveness must recover after a new full window")

        // Background delivery can be sparse. A forward candidate packet that
        // spans the whole stale window remains proof of a live producer even if
        // the phone did not receive an intermediate advertisement.
        var sparseRecovery = HRMHeartMeasurementFreshness()
        _ = sparseRecovery.ingest(
            rawBPM: 61, measurementAge: 0, producerBoot: 2, producerSequence: 10,
            receivedAt: start, staleAfter: 10
        )
        _ = sparseRecovery.ingest(
            rawBPM: 77, measurementAge: 0, producerBoot: 3, producerSequence: 100,
            receivedAt: start.addingTimeInterval(20), staleAfter: 10
        )
        update = sparseRecovery.ingest(
            rawBPM: 77, measurementAge: 0, producerBoot: 3, producerSequence: 101,
            receivedAt: start.addingTimeInterval(31), staleAfter: 10
        )
        require(update.displayBPM == 0,
                "one sparse progression must not confirm an old solitary candidate")
        update = sparseRecovery.ingest(
            rawBPM: 77, measurementAge: 0, producerBoot: 3, producerSequence: 102,
            receivedAt: start.addingTimeInterval(42), staleAfter: 10
        )
        require(update.displayBPM == 77,
                "sparse coherent candidate progress must recover after the full stale window")

        // Frozen 12-byte compatibility uses the legacy liveness counter as an
        // 8-bit serial number. A naturally delayed older packet must not turn a
        // stale measurement fresh, while rollover 255 -> 0 remains valid.
        var legacy = HRMHeartMeasurementFreshness()
        update = legacy.ingest(
            rawBPM: 70, measurementAge: 10,
            producerBoot: nil, producerSequence: nil, livenessCounter: 10,
            receivedAt: start, staleAfter: 10
        )
        require(update.displayBPM == 0, "legacy age at the stale boundary must be hidden")
        update = legacy.ingest(
            rawBPM: 70, measurementAge: 9,
            producerBoot: nil, producerSequence: nil, livenessCounter: 9,
            receivedAt: start.addingTimeInterval(1), staleAfter: 10
        )
        require(update.lastBeatTime == Date(timeIntervalSince1970: 990)
                    && update.displayBPM == 0,
                "an out-of-order legacy packet must not revive stale BPM")
        update = legacy.ingest(
            rawBPM: 71, measurementAge: 0,
            producerBoot: nil, producerSequence: nil, livenessCounter: 11,
            receivedAt: start.addingTimeInterval(2), staleAfter: 10
        )
        require(update.displayBPM == 71,
                "a genuinely newer legacy generation must remain compatible")

        var legacyRollover = HRMHeartMeasurementFreshness()
        _ = legacyRollover.ingest(
            rawBPM: 62, measurementAge: 1,
            producerBoot: nil, producerSequence: nil, livenessCounter: 255,
            receivedAt: start, staleAfter: 10
        )
        update = legacyRollover.ingest(
            rawBPM: 63, measurementAge: 0,
            producerBoot: nil, producerSequence: nil, livenessCounter: 0,
            receivedAt: start.addingTimeInterval(1), staleAfter: 10
        )
        require(update.displayBPM == 63,
                "legacy counter rollover must accept the next producer generation")

        var stalePresentation = HRMHeartMeasurementFreshness()
        _ = stalePresentation.ingest(
            rawBPM: 74, measurementAge: 0,
            producerBoot: 8, producerSequence: 1,
            receivedAt: start, staleAfter: 10
        )
        let restoredPresentation = stalePresentation.presentation(
            at: start.addingTimeInterval(20), staleAfter: 10
        )
        require(restoredPresentation.displayBPM == 0,
                "restored state must hide stale BPM before its first periodic UI tick")

        // Exercise the containing-model migration path, not only reducer Codable.
        // A pre-freshness snapshot can have recent transport receipt while its
        // measurement is stale (or its untimestamped malfunction is persisted).
        let restoreNow = start.addingTimeInterval(100)
        var legacyStale = legacySnapshot(
            bpm: 72,
            bpmUpdatedAt: start,
            lastSeen: restoreNow.addingTimeInterval(-1)
        )
        require(legacyStale.heartFreshness == nil,
                "pre-feature containing snapshot must decode without a reducer")
        legacyStale.normalizeHeartPresentationForRestore(
            at: restoreNow, staleAfter: 10
        )
        require(
            legacyStale.bpm == 0
                && legacyStale.bpmUpdatedAt == nil
                && legacyStale.lastReceivedBpm == 0,
            "recent transport receipt must not preserve stale legacy BPM in live or frozen views"
        )

        var legacyFault = legacySnapshot(
            bpm: bandBpmMalfunction,
            bpmUpdatedAt: nil,
            lastSeen: restoreNow.addingTimeInterval(-1)
        )
        legacyFault.normalizeHeartPresentationForRestore(
            at: restoreNow, staleAfter: 10
        )
        require(legacyFault.bpm == 0 && legacyFault.lastReceivedBpm == 0,
                "untimestamped legacy malfunction must be hidden from live and frozen views")

        var legacyFresh = legacySnapshot(
            bpm: 73,
            bpmUpdatedAt: restoreNow.addingTimeInterval(-2),
            lastSeen: restoreNow.addingTimeInterval(-1)
        )
        legacyFresh.normalizeHeartPresentationForRestore(
            at: restoreNow, staleAfter: 10
        )
        require(legacyFresh.bpm == 73 && legacyFresh.lastReceivedBpm == 73,
                "recent valid legacy BPM must remain available to live and frozen views")

        // A persisted wall-clock timestamp in the future can result from a clock
        // correction or a snapshot written while the clock was wrong. It must
        // fail closed rather than preserving a stale BPM or malfunction state.
        let future = restoreNow.addingTimeInterval(3_600)
        var futureBPM = HRMHeartMeasurementFreshness()
        _ = futureBPM.ingest(
            rawBPM: 93, measurementAge: 0,
            producerBoot: 8, producerSequence: 1,
            receivedAt: future, staleAfter: 10
        )
        var restoredFutureBPM = try! JSONDecoder().decode(
            HRMHeartMeasurementFreshness.self,
            from: JSONEncoder().encode(futureBPM)
        )
        require(
            restoredFutureBPM.presentation(at: restoreNow, staleAfter: 10).displayBPM == 0,
            "clock rollback must hide a persisted BPM timestamped in the future"
        )
        require(
            restoredFutureBPM.presentation(
                at: future.addingTimeInterval(1), staleAfter: 10
            ).displayBPM == 0,
            "a detected future timestamp must be invalidated, not revive when wall time catches up"
        )

        var futureFault = HRMHeartMeasurementFreshness()
        _ = futureFault.ingest(
            rawBPM: 255, measurementAge: nil,
            producerBoot: 8, producerSequence: 1,
            receivedAt: future, staleAfter: 10
        )
        var restoredFutureFault = try! JSONDecoder().decode(
            HRMHeartMeasurementFreshness.self,
            from: JSONEncoder().encode(futureFault)
        )
        require(
            restoredFutureFault.presentation(at: restoreNow, staleAfter: 10).displayBPM == 0,
            "clock rollback must hide a persisted malfunction timestamped in the future"
        )
        update = restoredFutureFault.ingest(
            rawBPM: 255, measurementAge: nil,
            producerBoot: 9, producerSequence: 1,
            receivedAt: restoreNow, staleAfter: 10
        )
        require(update.receivedBPM == 0 && update.displayBPM == 0,
                "rollback rebase must not leak an unaccepted malfunction to frozen views")
        update = restoredFutureFault.ingest(
            rawBPM: 255, measurementAge: nil,
            producerBoot: 9, producerSequence: 2,
            receivedAt: restoreNow.addingTimeInterval(5), staleAfter: 10
        )
        require(update.receivedBPM == 0 && update.displayBPM == 0,
                "pre-confirmation progress must not leak a malfunction to frozen views")
        update = restoredFutureFault.ingest(
            rawBPM: 255, measurementAge: nil,
            producerBoot: 9, producerSequence: 3,
            receivedAt: restoreNow.addingTimeInterval(10), staleAfter: 10
        )
        require(update.receivedBPM == 255 && update.displayBPM == 255,
                "a malfunction must become visible after full producer confirmation")

        // A future-dated ambiguous candidate must rebase on the first packet at
        // the corrected clock and then prove two forward observations across a
        // new full stale window; otherwise recovery wedges until wall time catches up.
        var rollbackRecovery = HRMHeartMeasurementFreshness()
        _ = rollbackRecovery.ingest(
            rawBPM: 70, measurementAge: 0,
            producerBoot: 1, producerSequence: 1,
            receivedAt: future, staleAfter: 10
        )
        _ = rollbackRecovery.ingest(
            rawBPM: 82, measurementAge: 0,
            producerBoot: 2, producerSequence: 1,
            receivedAt: future.addingTimeInterval(1), staleAfter: 10
        )
        rollbackRecovery = try! JSONDecoder().decode(
            HRMHeartMeasurementFreshness.self,
            from: JSONEncoder().encode(rollbackRecovery)
        )
        update = rollbackRecovery.ingest(
            rawBPM: 82, measurementAge: 0,
            producerBoot: 2, producerSequence: 2,
            receivedAt: restoreNow, staleAfter: 10
        )
        require(update.displayBPM == 0,
                "rollback rebase packet must remain quarantined")
        require(update.receivedBPM == 0,
                "rollback rebase packet must not leak unaccepted BPM to frozen views")
        update = rollbackRecovery.ingest(
            rawBPM: 82, measurementAge: 0,
            producerBoot: 2, producerSequence: 3,
            receivedAt: restoreNow.addingTimeInterval(5), staleAfter: 10
        )
        require(update.displayBPM == 0,
                "first post-rollback progress must remain quarantined")
        require(update.receivedBPM == 0,
                "pre-confirmation rollback progress must not leak raw BPM to frozen views")
        update = rollbackRecovery.ingest(
            rawBPM: 82, measurementAge: 0,
            producerBoot: 2, producerSequence: 4,
            receivedAt: restoreNow.addingTimeInterval(10), staleAfter: 10
        )
        require(update.displayBPM == 82 && update.receivedBPM == 82,
                "post-rollback stream must recover after a new full confirmation window")

        print("HRM heart measurement freshness: PASS")
    }
}
