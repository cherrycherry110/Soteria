//
//  BandModels.swift
//  Soteria
//
//  Split out of BLEScanner.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import Foundation
import CoreBluetooth

struct PersonIdentity: Equatable, Codable {
    let name: String
    let age: Int            // snapshot taken at injection time; if `birthday`
                            // is present the UI recomputes a fresher age from it
    let gender: String
    let birthday: Date?     // optional 4th wire field (YYYY-MM-DD), nil for
                            // identities written by pre-birthday Soteria Inject builds
    let ssn: String?        // optional 5th wire field (social-security number),
                            // nil when the band was injected without one
    // Fields 7–8 (v1.14). Optional on the wire — nil when the field is absent
    // OR empty (a blank placeholder holding a later field's position).
    // Optionals decode as nil from pre-v1.14 session snapshots (bands.json).
    // Field 6 (blood type) was removed by decision D3 (2026-09-25): no
    // property, so it is neither parsed nor persisted. A bands.json written by
    // an older build still decodes — synthesized Codable ignores its extra
    // "bloodType" key, and the next save drops it.
    let predispositions: String?   // pre-existing conditions (Vorerkrankungen)
    let emergencyContact: String?  // free text: contact name + phone number
}

struct DiscoveredBand: Identifiable, Codable {
    // `id` is the MESH ORIGINATOR ID — the 3-byte band id carried INSIDE the
    // advert payload (== the "SOTE-AABBCC" name suffix), NOT the CoreBluetooth
    // peripheral UUID. This is what lets a band reached only through a relay
    // appear as its own row: the relay broadcasts the victim's id in the
    // payload while transmitting under its own BLE address.
    let id: String
    var name: String            // "SOTE-" + id
    var rssi: Int               // smoothed over the last few seconds; for a relayed
                                // band this is the signal to the NEAREST relay, not
                                // to the band itself.
    var hops: Int               // 0 = heard directly, N = reached via N relay(s)
    var advState: Int           // raw adv state byte: 0 STANDBY / 1 ACTIVE / 2 INJECT.
                                // Both ACTIVE and INJECT are fast-adv states and use
                                // the short "lost" threshold.
    var isEmergency: Bool
    var bpm: Int                // 1..253 = reading, 0 = waiting / stale, 254 = low signal
                                // (no skin contact), 255 = sensor malfunction
    var bpmUpdatedAt: Date?     // when bpm was last refreshed with a real (1..253) reading
    var lastBeatTime: Date?     // compatibility field name: wall-clock estimate of the last
                                // completed HR measurement, derived from transmitted age
    // Producer-generation cursor + original anchor. Persisting this prevents a
    // delayed relay duplicate after app relaunch from reviving a stale BPM.
    var heartFreshness: HRMHeartMeasurementFreshness? = nil
    var lastReceivedBpm: Int    // most recent raw wire value even when display freshness hides it
                                // (0 / 1..253 / 254 / 255), frozen in place when the
                                // band goes unreachable.
    var hasIdentity: Bool       // mirrored from the adv id-present byte
    var identity: PersonIdentity?  // fetched once per SOS session; cleared on STBY
    var canConnect: Bool        // we hold a direct CBPeripheral for this band (heard
                                // at hop 0), so GATT ops (SOS/ping/identity) are
                                // possible. A relay-only band can't be connected to
                                // — those actions are hidden until it's reached directly.
    var isReachable: Bool       // still inside the unreachable threshold
    var isLost: Bool            // reachable but no packets recently — UI blinks "..."
    var lastSeen: Date
    var battery: Int?           // 0..100 most recent reading, nil if unknown
    // True when that percentage is the firmware's SAADC voltage estimate
    // because the MAX17048 gauge is not responding (adv byte 10 >= 128).
    // Optional, not a defaulted Bool: SessionStore decodes bands.json with
    // synthesized Codable, which THROWS on a missing non-optional key and
    // would silently drop a restored session saved by an older build.
    var batteryEstimated: Bool? = nil
    let firstSeen: Date         // first packet this session — for the export report
}

extension DiscoveredBand {
    /// Normalizes both current and pre-freshness snapshots before BLEScanner
    /// inserts the row into its first published array after relaunch.
    mutating func normalizeHeartPresentationForRestore(
        at now: Date,
        staleAfter: TimeInterval,
        displayStaleAfter: TimeInterval? = nil
    ) {
        if var freshness = heartFreshness {
            let heart = freshness.presentation(at: now, staleAfter: staleAfter,
                                               displayStaleAfter: displayStaleAfter)
            heartFreshness = freshness
            lastReceivedBpm = heart.receivedBPM
            lastBeatTime = heart.lastBeatTime
            bpm = heart.displayBPM
            bpmUpdatedAt = heart.bpmUpdatedAt
            return
        }

        bpm = HRMHeartMeasurementFreshness.legacyDisplayBPM(
            rawBPM: bpm,
            lastSeen: lastSeen,
            bpmUpdatedAt: bpmUpdatedAt,
            at: now,
            staleAfter: staleAfter
        )
        // Pre-reducer snapshots have no separately trusted raw-heart channel.
        // Keep frozen-row/export presentation aligned with the validated live
        // value so stale BPM or an untimestamped fault cannot bypass migration.
        lastReceivedBpm = bpm
        if bpm == 0 { bpmUpdatedAt = nil }
    }
}

let bandBpmMalfunction = 255
/// Contract 2026-09-25: the sensor works but sees no skin (IR reflectance below its
/// presence threshold), so no pulse can be judged either way. NOT "no pulse".
/// App builds before BETA 1.24 read this byte as "254 BPM".
let bandBpmLowSignal = 254
/// Wire BPM values that are an actual heart-rate reading. 254 left this range
/// when it became the low-signal code; real readings stop at 200 BPM.
let bandBpmReadingRange = 1...253

/// One directed radio link in the mesh map (firmware M7 "BNDN" reports plus
/// the phone's own direct receptions). `rssi` is in dBm (negative). The map
/// treats links as springs — RSSI is NOT a distance, so the resulting layout
/// is topological (who is near whom), never to scale.
struct MeshEdge: Identifiable, Equatable {
    let from: String    // reporter band id, or BLEScanner.phoneNodeID
    let to: String
    let rssi: Int
    let lastSeen: Date  // last fresh sample behind this link. Edges are never
                        // dropped (a lost person must stay on the map) — the
                        // map greys a link once this is older than
                        // BLEScanner.meshEdgeStaleAfter.
    var id: String { "\(from)>\(to)" }
}
