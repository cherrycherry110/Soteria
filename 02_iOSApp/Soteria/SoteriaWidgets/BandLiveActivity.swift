//
//  BandLiveActivity.swift
//  SoteriaWidgetsExtension
//
//  Lock-screen banner + Dynamic Island for a running scan session: how many
//  bands are currently in reach, plus the closest directly-heard band with
//  its signal strength.
//
//  DESIGN: mirrors the app's list rows so the lock screen reads as the same
//  product — `dot.radiowaves.left.and.right` as the scanning/signal glyph,
//  "N/10" in a monospaced caption colored by the shared red/orange/green
//  signal
//  scale, blue as the app accent (turns red while any band is in
//  SOS — the count itself is deliberately not shown).
//

import ActivityKit
import WidgetKit
import SwiftUI

struct BandLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: BandActivityAttributes.self) { context in
            LockScreenView(state: context.state)
                .activitySystemActionForegroundColor(.blue)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.title3)
                            .foregroundStyle(.blue)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("\(context.state.reachable)")
                                .font(.title2.weight(.bold).monospacedDigit())
                            Text("in reach")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ClosestColumn(state: context.state)
                        .padding(.trailing, 4)
                }
            } compactLeading: {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(context.state.sos > 0 ? .red : .blue)
            } compactTrailing: {
                Text("\(context.state.reachable)")
                    .font(.body.weight(.bold).monospacedDigit())
                    .foregroundStyle(context.state.sos > 0 ? .red : .blue)
            } minimal: {
                Text("\(context.state.reachable)")
                    .font(.body.weight(.bold).monospacedDigit())
                    .foregroundStyle(context.state.sos > 0 ? .red : .blue)
            }
            .keylineTint(.blue)
        }
    }
}

// MARK: - Lock screen banner

private struct LockScreenView: View {
    let state: BandActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 14) {
            // Same glyph + width rhythm as the app row's signal column.
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title2)
                .foregroundStyle(.blue)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Soteria — scanning")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("\(state.reachable) band\(state.reachable == 1 ? "" : "s") in reach")
                    .font(.headline)
            }
            Spacer(minLength: 8)
            ClosestColumn(state: state)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

/// Trailing "closest band" block, shared by the banner and the expanded
/// island: wearer's first name (or serial) over the same "N/10" signal
/// reading the list rows use.
private struct ClosestColumn: View {
    let state: BandActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text("CLOSEST")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let id = state.closestID {
                Text(state.closestName ?? "SOTE-\(id)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.caption2)
                    Text("\(state.closestBars)/10")
                        .font(.caption.monospacedDigit())
                }
                .foregroundStyle(BandActivityAttributes.signalColor(bars: state.closestBars))
                .accessibilityLabel("Signal \(state.closestBars) of 10")
            } else {
                // Scanning but nothing directly in range yet.
                Text("—")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
