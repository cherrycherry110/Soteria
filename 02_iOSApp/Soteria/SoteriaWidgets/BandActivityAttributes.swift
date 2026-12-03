//
//  BandActivityAttributes.swift
//  Soteria + SoteriaWidgetsExtension
//
//  COMPILED INTO BOTH TARGETS (target-membership exception in the project):
//  ActivityKit matches the app's Activity.request against the widget
//  extension's ActivityConfiguration through this type, so app and widget
//  must agree on its exact shape.
//

import ActivityKit
import SwiftUI

/// The Live Activity for a running scan session. It has no fixed attributes —
/// everything it shows is live state.
nonisolated struct BandActivityAttributes: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable {
        var reachable: Int        // bands currently inside the unreachable threshold
        var sos: Int              // of those, how many are in SOS/ACTIVE
        var closestID: String?    // mesh id of the strongest DIRECTLY-heard band
        var closestName: String?  // wearer's compact name ("A. Kaiser") when known
        var closestBars: Int      // SignalScale bars (0–10) for that band
    }
}

extension BandActivityAttributes {
    /// Mirror of the app's `SignalScale.color(bars:)` — the widget extension
    /// can't see ContentView.swift, so the thresholds are duplicated here.
    /// Keep the two in sync.
    static func signalColor(bars: Int) -> Color {
        switch bars {
        case ...3: return .red
        case ...6: return .orange
        default:   return .green
        }
    }
}
