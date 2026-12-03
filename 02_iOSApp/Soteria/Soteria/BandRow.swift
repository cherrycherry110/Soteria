//
//  BandRow.swift
//  Soteria
//
//  Split out of ContentView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import SwiftUI
import CoreBluetooth

// Not private: SurveyMapView reuses the exact same row as a floating detail
// card when a person is selected on the map, so both views stay in sync.
struct BandRow: View {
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
        // One transaction for the whole toggle: the row growing, the identity
        // section appearing, and the chevron turning all animate together.
        // The chevron used to carry its own .animation(value:) modifier —
        // which also animated its POSITION, so it slid to its new frame while
        // the rest of the row snapped instantly. That read as a glitch.
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { onTap() }
        }
    }

    private var mainRow: some View {
        HStack(spacing: 12) {
            // Left column: signal strength for a directly-heard band; hop
            // count for a relayed one. A relayed band's RSSI is only the
            // strength to the NEAREST relay, so mesh depth is the more honest
            // headline number there.
            VStack(spacing: 2) {
                if band.isReachable && band.hops > 0 {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.title2)
                        .foregroundStyle(band.isLost ? SoteriaDesign.unavailable : SoteriaDesign.mesh)
                    if band.isLost {
                        BlinkingDots()
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("via \(band.hops)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(SoteriaDesign.mesh)
                            .fixedSize()
                    }
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.title2)
                        .foregroundStyle(signalColor)
                    signalLabel
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(signalTextColor)
                        .fixedSize()
                }
            }
            .frame(width: 56)
            .accessibilityLabel(band.isReachable && band.hops > 0
                ? "Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s")"
                : "Signal \(signalBars) of 10")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Group {
                        if band.isEmergency, let identity = band.identity {
                            Text(identity.abbreviatedName)
                        } else {
                            HStack(spacing: 4) {
                                Text("ID")
                                    .foregroundStyle(.secondary)
                                    .fontWeight(.bold)
                                Text(serialNumber)
                            }
                        }
                    }
                    .font(.headline)
                    .lineLimit(1)
                    if band.isEmergency {
                        Image(systemName: "sos")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(SoteriaDesign.emergency)
                            .accessibilityLabel("Emergency mode")
                    } else if band.advState == 2 {
                        // INJECT: the band is being configured in Inject
                        // mode right now — not asleep. Same wording as the
                        // Inject page's badge (was "SETUP" before v1.6).
                        Text("INJECT")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(SoteriaDesign.normal)
                            .accessibilityLabel("Inject mode")
                    } else {
                        Text("STBY")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Standby mode")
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
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(SoteriaDesign.normal)
                .accessibilityLabel("Find \(band.name)")
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
        }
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
                Text("\(Text("ID").bold()) \(serialNumber)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(Self.identityDetail(for: identity))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let ssn = identity.ssn {
                    Label("SSN \(ssn)", systemImage: "person.text.rectangle")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                // Medical fields 7–8 (v1.14) — each renders only when the
                // wearer's identity actually carries it. (Field 6, the blood
                // type, was removed by decision D3.)
                if let predispositions = identity.predispositions {
                    Label(predispositions, systemImage: "cross.case.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let contact = identity.emergencyContact {
                    Label(contact, systemImage: "phone.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !band.canConnect {
                    // hops == 0 with no peripheral is NOT a mesh relay: it is
                    // a stale/restored direct link (a session restore keeps
                    // hops but never a CBPeripheral) — "via 0 relays" claimed
                    // mesh provenance for a GATT-read identity.
                    Label(band.hops > 0
                            ? "Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s") — identity received over the mesh. Move into direct range to ping."
                            : "Direct link lost — showing cached data. Move into direct range to ping.",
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
            Label("No identity injected for this band. Use Inject mode to set up the wearer's data.",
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
                Text(band.hops > 0
                        ? "Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s") — receiving identity over the mesh…"
                        : "Direct link lost — waiting to hear the band again…")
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
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Last HR measurement \(Self.formatDuration(elapsed)) ago")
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

    private var signalBars: Int { SignalScale.bars(rssi: band.rssi) }

    private var signalColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return SignalScale.color(bars: signalBars)
    }

    private var signalTextColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return .primary
    }

    // Strip the firmware-side "SOTE-" prefix so the headline shows just the
    // unique serial. The label "ID" is rendered separately in secondary colour
    // so the SN itself stands out as the band's actual identity.
    private var serialNumber: String {
        if band.name.hasPrefix("SOTE-") {
            return String(band.name.dropFirst("SOTE-".count))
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
                .foregroundStyle(SoteriaDesign.emergency.opacity(band.isReachable ? 1.0 : 0.5))
            // The measurement-age clock never freezes: after radio contact is
            // lost, the locally anchored timer keeps advancing from the last
            // full age the band transmitted. Only BPM/reachability state is
            // frozen at last contact.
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
                    .foregroundStyle(SoteriaDesign.emergency)
                    .accessibilityLabel("Sensor malfunction")
                beatAgeBadge
            }
        case bandBpmLowSignal:
            // The sensor works but sees no skin: "cannot measure", which must
            // never read as "no pulse" — plain secondary text, no warning red.
            // Not "Low signal": in this row "signal" means radio strength.
            HStack(spacing: 4) {
                Text("No skin contact")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Heart rate not measurable, no skin contact")
                beatAgeBadge
            }
        case bandBpmReadingRange:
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
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SoteriaDesign.emergency)
                    .accessibilityLabel("Sensor malfunction at last contact")
                beatAgeBadge
            }
        case bandBpmLowSignal:
            HStack(spacing: 4) {
                Text("No skin contact")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Heart rate not measurable at last contact, no skin contact")
                beatAgeBadge
            }
        case bandBpmReadingRange:
            HStack(spacing: 4) {
                Text("\(band.lastReceivedBpm) BPM")
                    .foregroundStyle(.secondary)
                beatAgeBadge
            }
        default:    // 0
            HStack(spacing: 4) {
                Text("—")
                    .foregroundStyle(.secondary)
                beatAgeBadge
            }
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

    // Offset 10 carries the battery percentage AND its provenance. The scanner
    // maps the firmware's 0xFF unavailable sentinel to nil and flags the
    // 128...228 SAADC-estimate range as `batteryEstimated`. Three renderings:
    // gauge percent plain, estimated percent + warning triangle, and no
    // reading at all → battery outline + warning triangle.
    @ViewBuilder
    private var batteryLabel: some View {
        if let pct = band.battery {
            HStack(spacing: 2) {
                Image(systemName: Self.batterySymbol(for: pct))
                    .foregroundStyle(batteryIconColor(for: pct))
                Text("\(pct)%")
                    .foregroundStyle(batteryTextColor)
                if band.batteryEstimated == true {
                    // Gauge silent: this percent is the firmware's coarse SAADC
                    // voltage estimate, not a state of charge. Same warning
                    // glyph the heart-rate column uses for a failed sensor —
                    // the number stays because it is still real information.
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(batteryUnavailableColor)
                        .accessibilityLabel("Battery gauge fault, percentage estimated from voltage")
                }
            }
        } else {
            HStack(spacing: 2) {
                Image(systemName: "battery.0percent")
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(batteryUnavailableColor)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Battery gauge unavailable")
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

    // v6.1 traffic-light thresholds (keep in sync with InjectBandRow):
    // >50% green, 20–50% yellow, <20% red; grey when the band is lost.
    private func batteryIconColor(for pct: Int) -> Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        if pct > 50 { return .green }
        if pct >= 20 { return .yellow }
        return .red
    }

    private var batteryUnavailableColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return SoteriaDesign.emergency
    }

    private var batteryTextColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return .primary
    }
}

// BlinkingDots lives in SoteriaDesign.swift — shared with the Inject rows.

#Preview {
    ContentView()
}
