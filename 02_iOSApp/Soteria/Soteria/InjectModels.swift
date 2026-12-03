//
//  InjectModels.swift
//  Soteria
//
//  Split out of InjectScanner.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import Foundation
import CoreBluetooth

enum BandState {
    case standby
    case inject
    case active
    case unknown   // never observed in practice; tolerated for forward-compat
}

struct InjectBand: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int               // smoothed over a short window
    var state: BandState        // mirrored from the adv state byte
    var hasIdentity: Bool       // mirrored from the adv id-present byte —
                                // drives the Open vs Injected categorization
    var isReachable: Bool
    var isLost: Bool            // reachable but no recent packets — UI blinks "..."
    var lastSeen: Date
    var battery: Int?           // 0..100 or nil if the band reported "unknown"
    // Adv byte 10 >= 128: the percent is the firmware's SAADC voltage
    // estimate because the MAX17048 gauge is not responding.
    var batteryEstimated: Bool = false

    /// RSSI → 0–10 as shown in the row's signal column. Delegates to the
    /// shared SignalScale so every surface in the merged app tells the same
    /// "N/10" story for the same dBm value.
    var signalBars: Int { SignalScale.bars(rssi: rssi) }

    /// True when a row rendered from `other` would be pixel-identical to one
    /// rendered from `self`. Deliberately compares at DISPLAYED granularity:
    /// raw RSSI is compared as bars (sub-bar jitter repaints nothing) and
    /// `lastSeen` is ignored (only unreachable rows would show it, and Inject
    /// mode hides unreachable bands). Used to skip whole-list publishes —
    /// this is NOT a general-purpose equality.
    func isDisplayEquivalent(to other: InjectBand) -> Bool {
        id == other.id
            && name == other.name
            && state == other.state
            && hasIdentity == other.hasIdentity
            && isReachable == other.isReachable
            && isLost == other.isLost
            && battery == other.battery
            && batteryEstimated == other.batteryEstimated
            && signalBars == other.signalBars
    }
}

/// Per-band state of the most recent inject attempt. Drives spinners, badges,
/// and the inline status string under the Inject button.
enum InjectionStatus: Equatable {
    case idle
    case waking          // sent CMD_INJECT, waiting for the band's adv to flip
    case cancelling      // sent CMD_STANDBY
    case resettingSOS    // confirmed RESET; clears persistent ACTIVE on the band
    case sending         // sent identity write
    case success(at: Date)
    case failed(reason: String)
}
