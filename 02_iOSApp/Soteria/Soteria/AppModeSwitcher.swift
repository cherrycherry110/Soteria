//
//  AppModeSwitcher.swift
//  Soteria
//
//  Split out of ContentView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import SwiftUI

/// The two surfaces of the merged app. Find = the rescuer surface (band
/// list, SOS, localization map); Inject = the former Soteria Inject setup
/// app, now a mode of this one. The top-left toolbar bubble is the switch:
/// both pages place `AppModeSwitcher` at `.topBarLeading`, so tapping
/// "Find"/"Inject" opens the same two-entry picker in place.
enum AppMode: String {
    case find   = "Find"
    case inject = "Inject"
}

/// Shared title-menu content for the mode switch — one definition so the two
/// pages can never drift apart.
struct AppModePicker: View {
    @Binding var mode: AppMode

    var body: some View {
        Picker("Mode", selection: $mode) {
            Label("Find", systemImage: "magnifyingglass").tag(AppMode.find)
            Label("Inject", systemImage: "syringe").tag(AppMode.inject)
        }
    }
}

/// The mode switch, as an ordinary top-left toolbar bubble on both pages
/// (v6.0.4 — same glass treatment as the SOS/sort/refresh controls). It is
/// NOT the navigation title: on iOS 26 a large title no longer presents
/// `.toolbarTitleMenu` (no chevron, taps ignored — the affordance only
/// survives on INLINE titles), which shipped v6.0–6.0.2 with Inject mode
/// unreachable. Don't move the switch back onto the title.
struct AppModeSwitcher: View {
    @Binding var mode: AppMode
    /// Screen lock (BETA 1.23.2): when set, the bubble keeps its exact look
    /// but becomes a plain button running this closure instead of opening
    /// the menu — Find mode passes its "Screen lock activated" hint. A
    /// `.disabled` Menu would swallow the tap silently; the user wants
    /// every locked control to answer with the prompt.
    var lockedAction: (() -> Void)? = nil

    private var bubble: some View {
        HStack(spacing: 5) {
            Text(mode.rawValue)
                .fontWeight(.semibold)
            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(.primary)
    }

    var body: some View {
        if let lockedAction {
            Button(action: lockedAction) { bubble }
                .tint(.primary)
                .accessibilityLabel("Mode: \(mode.rawValue). Screen locked")
        } else {
            menu
        }
    }

    private var menu: some View {
        Menu {
            AppModePicker(mode: $mode)
            // Build info lives INSIDE the unfolded menu (v1.1.1), not on the
            // collapsed bubble: a disabled title+subtitle row under the two
            // mode entries — "BETA v1.1.1" with the build date as the small
            // second line. Disabled = grey, non-tappable, never dismisses.
            Section {
                Button {} label: {
                    Text("\(BuildInfo.stage) v\(BuildInfo.version)")
                    Text(BuildInfo.date)
                }
                .disabled(true)
            }
        } label: {
            bubble
        }
        .menuOrder(.fixed)
        .tint(.primary)
        .accessibilityLabel("Mode: \(mode.rawValue). Switch mode")
    }
}
