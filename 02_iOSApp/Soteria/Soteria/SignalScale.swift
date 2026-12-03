//
//  SignalScale.swift
//  Soteria
//
//  Split out of ContentView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import SwiftUI

/// Shared RSSI → UI mapping. The list's signal column, map warmer/colder
/// reading, and exported session report all read from here so
/// every surface tells the same "N/10" story for the same dBm value.
enum SignalScale {
    /// -80 dBm or stronger is full (10); one step per 2 dBm down to -100 = 0.
    /// Below that we generally lose the band before we'd ever paint a "0/10".
    static func bars(rssi: Int) -> Int {
        if rssi >= -80  { return 10 }
        if rssi <= -100 { return 0 }
        return (rssi + 100) / 2
    }

    static func color(bars: Int) -> Color {
        switch bars {
        case ...3: return .red
        case ...6: return .orange
        default:   return .green
        }
    }
}

extension PersonIdentity {
    /// Compact rescue-map/list label: "Arthur Reich" becomes "A. Reich".
    /// The expanded card always keeps the authoritative full name and ID.
    var abbreviatedName: String {
        let parts = name.split(whereSeparator: { $0.isWhitespace })
        guard let first = parts.first else { return name }
        guard parts.count > 1 else { return String(first) }
        let initial = first.prefix(1).uppercased()
        return "\(initial). \(parts.dropFirst().joined(separator: " "))"
    }
}
