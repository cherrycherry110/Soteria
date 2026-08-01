//
//  BandSortMenu.swift
//  Soteria
//
//  Split out of ContentView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import SwiftUI

enum BandSortOption: String, CaseIterable, Identifiable {
    case id     = "ID"
    case signal = "Signal"
    case pulse  = "Pulse"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .id:     return "number"
        case .signal: return "dot.radiowaves.left.and.right"
        case .pulse:  return "heart.fill"
        }
    }
}

/// The list sort control, shared by the Find and Inject toolbars (v1.4) so
/// the two pages' bubbles can never drift apart. `options` narrows the menu
/// where a mode lacks the data — Inject bands never carry a pulse (the HR
/// sensor only runs in ACTIVE), so the Inject page passes ID/Signal only.
struct BandSortMenu: View {
    @Binding var sortOption: BandSortOption
    var options: [BandSortOption] = BandSortOption.allCases

    var body: some View {
        Menu {
            Picker("Sort by", selection: $sortOption) {
                ForEach(options) { option in
                    Label(option.rawValue, systemImage: option.icon)
                        .foregroundStyle(.primary)
                        .tag(option)
                }
            }
        } label: {
            SoteriaToolbarIconLabel {
                Image(systemName: "arrow.up.arrow.down")
                    .foregroundStyle(.primary)
            }
        }
        .tint(.primary)
        .accessibilityLabel("Sort by \(sortOption.rawValue)")
    }
}
