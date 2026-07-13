//
//  ContentView.swift
//  FindBand
//
//  Created by T on 12.05.26.
//

import SwiftUI
import CoreBluetooth

// Bump these by hand any time the app source is edited. The footer at the
// bottom of the main screen reads from here so the running build is always
// self-identifying.
enum BuildInfo {
    static let stage   = "ALPHA"
    static let version = "1.4"
    static let date    = "2026-07-10 09:32"
}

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

struct ContentView: View {
    @StateObject private var scanner = BLEScanner()
    // Collapsed by default: unreachable rows are frozen history and must not
    // push live SOS rows off the operator's screen.
    @State private var showUnreachable = false
    @State private var showSOSConfirmation = false
    @State private var showRefreshConfirmation = false
    @State private var expandedBands: Set<String> = []
    @State private var sortOption: BandSortOption = .pulse

    private var reachableBands: [DiscoveredBand] {
        sortedBands(scanner.bands.filter { $0.isReachable })
    }

    private var unreachableBands: [DiscoveredBand] {
        sortedBands(scanner.bands.filter { !$0.isReachable })
    }

    /// Apply the user's chosen sort. Pulse sort: bands actively reading a heart
    /// rate float to the top; the rest follow ordered by how recently they had
    /// a beat, so a freshly-lost pulse outranks one that vanished long ago.
    private func sortedBands(_ bands: [DiscoveredBand]) -> [DiscoveredBand] {
        bands.sorted { lhs, rhs in
            switch sortOption {
            case .id:
                return lhs.name < rhs.name
            case .signal:
                return lhs.rssi > rhs.rssi
            case .pulse:
                let lhsHasPulse = (1...254).contains(lhs.bpm)
                let rhsHasPulse = (1...254).contains(rhs.bpm)
                if lhsHasPulse != rhsHasPulse { return lhsHasPulse }
                if lhsHasPulse { return lhs.name < rhs.name }
                // Neither has a current pulse — more recent beat (later date) wins.
                let lhsTime = lhs.lastBeatTime ?? .distantPast
                let rhsTime = rhs.lastBeatTime ?? .distantPast
                if lhsTime != rhsTime { return lhsTime > rhsTime }
                return lhs.name < rhs.name
            }
        }
    }

    private var isSendingSOS: Bool { scanner.busyCount > 0 }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Find")
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        // The "sending" label sits in its own toolbar slot to
                        // the left of the SOS button while a wake is in flight.
                        // Putting it outside the button (instead of inside the
                        // label) makes the SOS icon's pulse animation read as
                        // the button's own state, while the text is more
                        // clearly a status report about what's currently
                        // happening.
                        if isSendingSOS {
                            // The toolbar item's glass platter clips tight to
                            // the Text by default; the leading padding gives
                            // the word room to breathe instead of butting
                            // against the bubble's left edge.
                            Text("sending")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 8)
                        }
                        sosButton
                        sortMenu
                        Button {
                            showRefreshConfirmation = true
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("Refresh list")
                    }
                }
                .alert("Send SOS signal?", isPresented: $showSOSConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Send", role: .destructive) {
                        scanner.wakeAll()
                    }
                } message: {
                    Text("This wakes every visible band into emergency mode.")
                }
                .alert("Refresh band list?", isPresented: $showRefreshConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Refresh", role: .destructive) {
                        // Clear UI-side state that's keyed on band IDs at the
                        // same time — otherwise a re-discovered band could
                        // re-expand or behave as if the user had previously
                        // interacted with it.
                        expandedBands.removeAll()
                        scanner.refresh()
                    }
                } message: {
                    Text("This clears every discovered band and restarts the scan.")
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { buildFooter }
        }
    }

    private var buildFooter: some View {
        HStack(spacing: 8) {
            Text(BuildInfo.stage)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.orange)
            Text("v\(BuildInfo.version)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
            Text(BuildInfo.date)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: $sortOption) {
                ForEach(BandSortOption.allCases) { option in
                    Label(option.rawValue, systemImage: option.icon)
                        .tag(option)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel("Sort by \(sortOption.rawValue)")
    }

    private var sosButton: some View {
        Button {
            showSOSConfirmation = true
        } label: {
            Image(systemName: "sos")
                .symbolEffect(.pulse, options: .repeating, isActive: isSendingSOS)
        }
        .tint(.red)
        .disabled(scanner.bands.isEmpty || scanner.state != .poweredOn || isSendingSOS)
        .accessibilityLabel(isSendingSOS ? "Sending SOS" : "Send SOS")
    }

    @ViewBuilder
    private var content: some View {
        if scanner.state != .poweredOn {
            statusView
        } else if scanner.bands.isEmpty {
            emptyView
        } else {
            bandsList
        }
    }

    private var bandsList: some View {
        List {
            ForEach(reachableBands) { band in
                bandRow(for: band)
            }

            if !unreachableBands.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $showUnreachable) {
                        ForEach(unreachableBands) { band in
                            bandRow(for: band)
                        }
                    } label: {
                        HStack {
                            Image(systemName: "wifi.slash")
                            Text("Unreachable")
                            Spacer()
                            Text("\(unreachableBands.count)")
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func bandRow(for band: DiscoveredBand) -> some View {
        BandRow(
            band: band,
            isExpanded: expandedBands.contains(band.id),
            onTap: { toggleExpand(band.id) },
            onSearch: { scanner.blink(band: band) }
        )
    }

    private func toggleExpand(_ id: String) {
        if expandedBands.contains(id) {
            expandedBands.remove(id)
        } else {
            expandedBands.insert(id)
        }
    }

    private var statusView: some View {
        ContentUnavailableView(
            stateLabel,
            systemImage: "antenna.radiowaves.left.and.right.slash",
            description: Text(stateDescription)
        )
    }

    private var emptyView: some View {
        ContentUnavailableView(
            "Searching for bands…",
            systemImage: "dot.radiowaves.left.and.right",
            description: Text("Make sure a band is powered on and nearby.")
        )
    }

    private var stateLabel: String {
        switch scanner.state {
        case .poweredOff: return "Bluetooth is off"
        case .unauthorized: return "Bluetooth permission denied"
        case .unsupported: return "Bluetooth not supported"
        case .resetting: return "Bluetooth resetting…"
        case .unknown: return "Starting Bluetooth…"
        case .poweredOn: return "Ready"
        @unknown default: return "Unknown state"
        }
    }

    private var stateDescription: String {
        switch scanner.state {
        case .poweredOff: return "Turn Bluetooth on in Control Center to scan for bands."
        case .unauthorized: return "Enable Bluetooth access for FindBand in Settings."
        default: return ""
        }
    }
}

private struct BandRow: View {
    let band: DiscoveredBand
    let isExpanded: Bool
    let onTap: () -> Void
    let onSearch: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            mainRow
            if isExpanded {
                Divider()
                identitySection
                    .padding(.leading, 44)
            }
        }
        .padding(.vertical, 4)
        .opacity(band.isReachable ? 1.0 : 0.5)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }

    private var mainRow: some View {
        HStack(spacing: 12) {
            VStack(spacing: 2) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.title2)
                    .foregroundStyle(signalColor)
                signalLabel
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .frame(width: 56)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text("ID")
                            .foregroundStyle(.secondary)
                        Text(serialNumber)
                    }
                    .font(.headline)
                    .lineLimit(1)
                    if band.isEmergency {
                        Image(systemName: "sos")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.red)
                            .accessibilityLabel("Emergency mode")
                    } else if band.advState == 2 {
                        // INJECT: the band is being configured by the
                        // InjectorApp right now — not asleep.
                        Text("SETUP")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Setup (inject) mode")
                    } else {
                        Text("STBY")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Standby mode")
                    }
                    if band.hops > 0 {
                        relayBadge
                    }
                }
                bottomRow
            }

            Spacer()

            if band.isEmergency && band.isReachable && band.canConnect {
                Button(action: onSearch) {
                    Image(systemName: "bell.fill")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Find \(band.name)")
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .animation(.easeInOut(duration: 0.2), value: isExpanded)
        }
    }

    @ViewBuilder
    private var relayBadge: some View {
        HStack(spacing: 2) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
            Text("via \(band.hops)")
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.blue)
        .accessibilityLabel("Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s")")
    }

    @ViewBuilder
    private var identitySection: some View {
        if !band.isEmergency {
            Label("Personal data is locked until the band is in SOS mode.",
                  systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if let identity = band.identity {
            // Identity known — from a direct GATT read OR reassembled from the
            // mesh's "BNDI" fragments (which is how a relay-only band's wearer
            // becomes identifiable at all). Checked before canConnect so the
            // relayed case actually shows the person.
            VStack(alignment: .leading, spacing: 4) {
                Label(identity.name, systemImage: "person.fill")
                    .font(.subheadline.weight(.medium))
                Text(Self.identityDetail(for: identity))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !band.canConnect {
                    Label("Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s") — identity received over the mesh. Move into direct range to ping.",
                          systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } else if !band.hasIdentity {
            // The adv's id-present byte tells us NVS is empty before we'd
            // even try to read the GATT char, so we skip the read and show
            // an explicit "set this up first" line instead of an indefinite
            // spinner.
            Label("No identity injected for this band. Use the InjectorApp to set up the wearer's data.",
                  systemImage: "person.crop.circle.badge.questionmark")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if !band.canConnect {
            // No direct connection (relay-only, or the direct link went stale),
            // identity stored but not assembled yet. The band broadcasts it in
            // fragments over the mesh (~10 s/cycle + relay latency), so this is
            // a waiting state, not a dead end.
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s") — receiving identity over the mesh…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading personal data…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var beatAgeBadge: some View {
        if let beatTime = band.lastBeatTime {
            // TimelineView ticks once per second so the displayed duration stays
            // current even when the band's adv hasn't reached us recently.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(beatTime)))
                HStack(spacing: 2) {
                    Image(systemName: "clock")
                    Text(Self.formatDuration(elapsed))
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// `5s` for sub-minute, then `Xm Ys`, then `Xh Ym`, then `Xd Yh`.
    static func formatDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        let minutes = s / 60
        let secs = s % 60
        if minutes < 60 { return "\(minutes)m \(secs)s" }
        let hours = minutes / 60
        let mins = minutes % 60
        if hours < 24 { return "\(hours)h \(mins)m" }
        let days = hours / 24
        let hrs = hours % 24
        return "\(days)d \(hrs)h"
    }

    /// Map RSSI to a 0–10 bar scale. -80 dBm or stronger is full (10);
    /// it drops one bar every 2 dBm down to -100 dBm = 0. Below that we
    /// generally lose the band before we'd ever paint a "0/10" anyway.
    private var signalBars: Int {
        if band.rssi >= -80  { return 10 }
        if band.rssi <= -100 { return 0 }
        return (band.rssi + 100) / 2
    }

    private var signalColor: Color {
        if !band.isReachable || band.isLost { return .gray }
        switch signalBars {
        case ...3: return .red
        case ...6: return .orange
        default:   return .green
        }
    }

    // Strip the firmware-side "BAND-" prefix so the headline shows just the
    // unique serial. The label "ID" is rendered separately in secondary colour
    // so the SN itself stands out as the band's actual identity.
    private var serialNumber: String {
        if band.name.hasPrefix("BAND-") {
            return String(band.name.dropFirst("BAND-".count))
        }
        return band.name
    }

    /// Compact one-liner under the wearer's name. With a birthday we show the
    /// localized birth date plus a *currently-correct* age recomputed from it
    /// (the stored `age` is a snapshot from injection time and can be stale by
    /// a year). Without a birthday we fall back to the injection-time age.
    private static let birthdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        // The wire birthday is decoded at UTC midnight (see parseIdentity).
        // Render it in UTC too, or every reader west of Greenwich sees the
        // previous calendar day ("Born Dec 31, 1993" for a 1994-01-01 wire date).
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    private static func identityDetail(for identity: PersonIdentity) -> String {
        if let bday = identity.birthday {
            let years = Calendar.current.dateComponents([.year], from: bday, to: Date()).year ?? identity.age
            return "Born \(birthdayFormatter.string(from: bday)) · \(years) years old · \(identity.gender)"
        }
        return "\(identity.age) years old · \(identity.gender)"
    }

    // Single-line preferred, but ViewThatFits drops the heart info to a second
    // row below when the timer/BPM/warning can't squeeze in alongside battery.
    // `.fixedSize` on each child keeps the timer numbers ("1m 5s", "1h 23m", …)
    // on one line — no mid-word truncation.
    private var bottomRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                batteryLabel
                    .fixedSize()
                if band.isEmergency {
                    heartInfo
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                batteryLabel
                    .fixedSize()
                if band.isEmergency {
                    heartInfo
                }
            }
        }
        .font(.caption.monospacedDigit())
    }

    @ViewBuilder
    private var heartInfo: some View {
        HStack(spacing: 3) {
            Image(systemName: "heart.fill")
                .foregroundStyle(.red.opacity(band.isReachable ? 1.0 : 0.5))
            // Unreachable rows freeze on whatever the band last actually
            // broadcast — no live timer, no "—" decay. The reachable view
            // keeps the existing dynamic behavior (decay after 10 s, beat-age
            // badge, etc.) so a still-present-but-quiet sensor still surfaces
            // its silence to the operator.
            if band.isReachable {
                liveHeart
            } else {
                frozenHeart
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var liveHeart: some View {
        switch band.bpm {
        case bandBpmMalfunction:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Sensor malfunction")
                beatAgeBadge
            }
        case 1...254:
            Text("\(band.bpm) BPM")
                .foregroundStyle(.primary)
        default:    // 0
            HStack(spacing: 4) {
                Text("—")
                    .foregroundStyle(.secondary)
                beatAgeBadge
            }
        }
    }

    @ViewBuilder
    private var frozenHeart: some View {
        switch band.lastReceivedBpm {
        case bandBpmMalfunction:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("Sensor malfunction at last contact")
        case 1...254:
            Text("\(band.lastReceivedBpm) BPM")
                .foregroundStyle(.secondary)
        default:    // 0
            Text("—")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var signalLabel: some View {
        if !band.isReachable {
            // Fully unreachable → just the duration. Sits under a greyed-out
            // signal icon, which already implies "gone for a while", so the
            // "Last seen ... ago" prose isn't necessary and wouldn't fit in
            // the narrow column under the icon.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(band.lastSeen)))
                Text(Self.formatDuration(elapsed))
            }
        } else if band.isLost {
            BlinkingDots()
        } else {
            Text("\(signalBars)/10")
        }
    }

    // NOTE: the band is currently broadcasting a hardcoded 54% test value
    // while the ADC + voltage divider is not yet wired in. Once real readings
    // are flowing, no change is needed here — the firmware will simply put a
    // real percentage in the same byte.
    @ViewBuilder
    private var batteryLabel: some View {
        if let pct = band.battery {
            HStack(spacing: 2) {
                Image(systemName: Self.batterySymbol(for: pct))
                Text("\(pct)%")
            }
            .foregroundStyle(batteryColor(for: pct))
        }
    }

    private static func batterySymbol(for pct: Int) -> String {
        switch pct {
        case ..<13:  return "battery.0percent"
        case ..<38:  return "battery.25percent"
        case ..<63:  return "battery.50percent"
        case ..<88:  return "battery.75percent"
        default:     return "battery.100percent"
        }
    }

    private func batteryColor(for pct: Int) -> Color {
        if !band.isReachable || band.isLost { return .gray }
        switch pct {
        case ..<20:  return .red
        case ..<50:  return .orange
        default:     return .green
        }
    }
}

private struct BlinkingDots: View {
    @State private var faded = false
    var body: some View {
        Text("...")
            .opacity(faded ? 0.25 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                    faded = true
                }
            }
    }
}

#Preview {
    ContentView()
}
