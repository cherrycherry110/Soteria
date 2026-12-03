//
//  SessionReport.swift
//  Soteria
//
//  Session export: everything the app has learned in this search session —
//  every band found (directly or through the mesh), wearer identity, vitals,
//  and the link topology — rendered as one self-contained Markdown document
//  and handed to the standard iOS share sheet.
//
//  The report is written for the person RECEIVING it (incident command, the
//  next shift, another crew), not for someone looking at the app: semantics
//  that are obvious in the UI ("no reading" ≠ "no pulse", relayed RSSI is to
//  the nearest relay) are spelled out in the document itself, and bands are
//  ordered by rescue priority, not discovery order.
//
//  FORMAT: one compact card per person, every card the same four lines
//  (pulse / person / radio+battery / band bookkeeping) so the reader's eye
//  can sweep straight down the list and triage at a glance. The old
//  wide overview table wrapped illegibly on phones and duplicated the
//  detail sections — both were replaced by the cards.
//

import SwiftUI
import UIKit
import CoreLocation

/// Survey-mode results handed into the report (nil when no survey ran):
/// solver estimates plus the GPS stamp of the survey origin, if one was
/// obtained. Positions are meters in the survey frame — x right / y up on
/// the survey map, origin where the survey started.
struct SurveyReportData {
    let estimates: [BandLocationEstimate]
    let origin: CLLocation?
}

// MARK: - Share-sheet wrapper

// The export used to be a ShareLink with a lazy Transferable. That gave zero
// feedback: SwiftUI resolves the item AND iOS builds the entire share sheet
// (per-app extension enumeration, contact-suggestion ranking, thumbnailing —
// 10+ s on the first use per launch) BEFORE anything appears on screen, so
// the app looked frozen the whole time. Now the file is written up front
// (milliseconds — it's a few KB of string building) and the share UI is
// presented manually inside an ordinary SwiftUI sheet: the sheet slides up
// immediately and the system share content populates inside it while iOS
// does its slow enumeration. The toolbar spinner + status bar in
// ContentView cover the brief gap before the sheet is visible.

/// Identifiable wrapper so ContentView can drive presentation via .sheet(item:).
struct ExportedReport: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// UIActivityViewController wrapped for SwiftUI.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Markdown generator

enum SessionReport {

    /// Render the report and write it to a temp file, returning its URL.
    /// Fast enough (a few KB) to call synchronously from the button action.
    static func writeReportFile(bands: [DiscoveredBand], edges: [MeshEdge],
                                sessionStart: Date,
                                survey: SurveyReportData? = nil) throws -> URL {
        let now = Date()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HHmm"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Soteria-Report_\(stamp.string(from: now)).md")
        let md = markdown(bands: bands, edges: edges, sessionStart: sessionStart,
                          now: now, survey: survey)
        try Data(md.utf8).write(to: url, options: .atomic)
        return url
    }

    static func markdown(bands: [DiscoveredBand], edges: [MeshEdge],
                         sessionStart: Date, now: Date,
                         survey: SurveyReportData? = nil) -> String {
        // Rescue priority: SOS bands first, then still-reachable ones, then
        // by how directly they can be reached, then stable by id.
        let roster = bands.sorted { a, b in
            if a.isEmergency != b.isEmergency { return a.isEmergency }
            if a.isReachable != b.isReachable { return a.isReachable }
            if a.hops != b.hops { return a.hops < b.hops }
            return a.id < b.id
        }

        var md = "# Soteria — Search Session Report\n\n"
        md += headerSection(roster: roster, sessionStart: sessionStart, now: now)
        md += "\n---\n\n"
        md += peopleSection(roster: roster, now: now)
        if let survey { md += surveySection(survey: survey, bands: bands) }
        md += topologySection(edges: edges, bands: bands)
        md += legendSection()
        return md
    }

    // MARK: Sections

    private static func headerSection(roster: [DiscoveredBand],
                                      sessionStart: Date, now: Date) -> String {
        let sos = roster.filter(\.isEmergency).count
        let inContact = roster.filter(\.isReachable).count
        var md = "Generated \(full.string(from: now)) (\(TimeZone.current.identifier)) · "
        md += "session started \(time.string(from: sessionStart)), "
        md += "running \(duration(from: sessionStart, to: now)) · "
        md += "Soteria v\(BuildInfo.version) (\(BuildInfo.stage))\n\n"
        if roster.isEmpty {
            md += "**No bands were found this session.**\n"
        } else {
            md += "**\(roster.count) band\(roster.count == 1 ? "" : "s") found — "
            md += "\(sos) in SOS · \(inContact) in contact · \(roster.count - inContact) unreachable**\n"
        }
        return md
    }

    /// The heart of the report: one identically-shaped card per person, most
    /// urgent first. Headline says WHO and how urgent; the four lines below
    /// always answer the same four questions in the same order — are they
    /// alive (❤️), who are they (👤), how do we reach them (📶/🔋), and which
    /// band / when (⌚️).
    private static func peopleSection(roster: [DiscoveredBand], now: Date) -> String {
        var md = "## People found — most urgent first\n\n"
        for (i, band) in roster.enumerated() {
            // An estimated percentage is the SAADC voltage fallback with the
            // MAX17048 down — say so, a rescuer must not read it as a gauge.
            let battery = band.battery.map {
                band.batteryEstimated == true
                    ? "~\($0) % (estimated, gauge fault)"
                    : "\($0) %"
            } ?? "unknown"
            md += "### \(i + 1) · \(headline(band, now: now))\n\n"
            md += "- ❤️ \(pulseLine(band, now: now))\n"
            md += "- 👤 \(personLine(band, now: now))\n"
            md += "- 📶 \(connectionLine(band)) · 🔋 \(battery)\n"
            md += "- ⌚️ Band \(band.name) · first heard \(time.string(from: band.firstSeen))"
            md += " · last heard \(time.string(from: band.lastSeen))"
            md += " (\(duration(from: band.lastSeen, to: now)) ago)\n\n"
        }
        return md
    }

    /// `🔴 Max Mustermann — SOS, in contact`. Leads with the person's name
    /// when known (the band serial still appears on the ⌚️ line), falls back
    /// to the serial otherwise.
    /// Identity fields are free text typed by an operator (or, for legacy and
    /// foreign records, anything at all): neutralise Markdown before they
    /// land in a heading or a list item, and fold line breaks — a newline
    /// ends the item early and lets "# …" render as a heading.
    private static func plain(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "\n", "\r", "\r\n": out.append(" ")
            case "\\", "*", "_", "`", "#", "[", "]", "~", "|", "<", ">":
                out.append("\\"); out.append(ch)
            default: out.append(ch)
            }
        }
        return out
    }

    private static func headline(_ band: DiscoveredBand, now: Date) -> String {
        let who = band.identity.map { plain($0.name) } ?? band.name
        var s: String
        if band.isEmergency { s = "🔴 \(who) — SOS" }
        else if band.advState == 2 { s = "🟠 \(who) — being set up (inject mode)" }
        else { s = "⚪️ \(who) — standby" }
        if !band.isReachable {
            s += ", ❌ UNREACHABLE for \(duration(from: band.lastSeen, to: now))"
        } else if band.isLost {
            s += ", signal dropping in and out"
        } else {
            s += ", in contact"
        }
        return s
    }

    /// Survey-mode position estimates: the dig-here handoff. Coordinates are
    /// meters in the survey map's frame (x right / y up, origin = survey
    /// start); the GPS line ties that origin to the world when available.
    private static func surveySection(survey: SurveyReportData,
                                      bands: [DiscoveredBand]) -> String {
        guard !survey.estimates.isEmpty else { return "" }
        var md = "## Victim position estimates (site survey)\n\n"
        if let origin = survey.origin {
            md += String(format: "Survey origin ≈ %.6f, %.6f (GPS ±%.0f m). ",
                         origin.coordinate.latitude, origin.coordinate.longitude,
                         max(1, origin.horizontalAccuracy))
        }
        md += "Positions are meters from the survey origin (x right / y up on the survey map). "
        md += "Each ± radius is the 95 % search region — search the AREA, don't trust the point.\n\n"
        for e in survey.estimates.sorted(by: { $0.confidenceRadius < $1.confidenceRadius }) {
            md += String(format: "- %@ — x %+.1f m, y %+.1f m, ±%.0f m",
                         nodeName(e.id), e.position.x, e.position.y, e.confidenceRadius)
            if e.viaMesh {
                md += " (rough: placed via mesh neighbours, never heard directly)"
            } else {
                md += " (\(e.sampleCount) samples)"
            }
            if let levelZ = e.levelZ {
                // Multi-floor survey: the solver's floor hypothesis. Meters,
                // not "floors" — storey heights vary and the report must not
                // guess.
                md += String(format: " · level ≈ %+.1f m above the survey origin", levelZ)
            }
            if e.isAmbiguous {
                md += " ⚠️ ambiguous — a mirrored position fits the data too"
            }
            md += "\n"
        }
        return md + "\n"
    }

    private static func topologySection(edges: [MeshEdge],
                                        bands: [DiscoveredBand]) -> String {
        var md = "## Radio links between bands\n\n"
        guard !edges.isEmpty else {
            return md + "No mesh links were active at export time (bands only report their neighbours during an SOS).\n\n"
        }
        md += "Who hears whom, as learned over the whole session (links that later went quiet are still listed). Link quality is **not** a distance.\n\n"

        // Directed duplicates (A→B and B→A) collapse into one undirected
        // link, keeping the strongest measurement.
        var strongest: [String: (a: String, b: String, rssi: Int)] = [:]
        for e in edges {
            let a = min(e.from, e.to), b = max(e.from, e.to)
            let key = "\(a)|\(b)"
            if let seen = strongest[key], seen.rssi >= e.rssi { continue }
            strongest[key] = (a, b, e.rssi)
        }
        let links = strongest.values.sorted { l, r in
            let lPhone = l.a == BLEScanner.phoneNodeID || l.b == BLEScanner.phoneNodeID
            let rPhone = r.a == BLEScanner.phoneNodeID || r.b == BLEScanner.phoneNodeID
            if lPhone != rPhone { return lPhone }   // phone links first
            return (l.a + l.b) < (r.a + r.b)
        }
        for link in links {
            let bars = SignalScale.bars(rssi: link.rssi)
            md += "- \(nodeName(link.a)) ↔ \(nodeName(link.b)) — \(link.rssi) dBm (\(bars)/10)\n"
        }

        // Bands that only exist in someone's neighbour table so far.
        var mentioned = Set<String>()
        for l in strongest.values { mentioned.insert(l.a); mentioned.insert(l.b) }
        mentioned.remove(BLEScanner.phoneNodeID)
        let ghosts = mentioned.subtracting(Set(bands.map(\.id))).sorted()
        if !ghosts.isEmpty {
            md += "\n⚠️ Heard of by neighbours but no data received from them yet: "
            md += ghosts.map { "SOTE-\($0)" }.joined(separator: ", ") + ".\n"
        }
        return md + "\n"
    }

    private static func legendSection() -> String {
        """
        ---

        ## How to read this report

        - **Signal is not distance.** Rubble, walls and bodies attenuate radio unpredictably; signal says who is clustered with whom, not how many metres away anyone is.
        - **Neither "no skin contact" nor "no reading" under ❤️ means no pulse.** "No skin contact": the optical sensor saw no skin, so it could not measure at all (the band may not be on the wearer's skin). "No reading": there is no current measurement (not measured yet, or the last attempt found no beat); a weak pulse can still be missed.
        - **Relayed bands** ("via N relays") are outside the phone's direct radio range; their signal is measured to the nearest relaying band.
        - **Standby bands** measure no vitals and keep personal data sealed until a rescuer sends the SOS.
        - All timestamps are phone-local time.

        _Generated by Soteria v\(BuildInfo.version) (\(BuildInfo.stage)) — bachelor-thesis prototype, not a certified rescue or medical device._

        """
    }

    // MARK: Per-band lines

    private static func personLine(_ band: DiscoveredBand, now: Date) -> String {
        if let id = band.identity {
            var parts = [plain(id.name)]
            if let bday = id.birthday {
                let years = Calendar.current.dateComponents([.year], from: bday, to: now).year ?? id.age
                parts.append("\(years) years old")
                parts.append("born \(day.string(from: bday))")
            } else {
                parts.append("\(id.age) years old")
            }
            parts.append(plain(id.gender))
            if let ssn = id.ssn { parts.append("SSN \(plain(ssn))") }
            if let pre = id.predispositions { parts.append("pre-existing conditions: \(plain(pre))") }
            if let contact = id.emergencyContact { parts.append("emergency contact: \(plain(contact))") }
            return parts.joined(separator: " · ")
        }
        if band.hasIdentity {
            return band.isEmergency
                ? "identity is stored on the band but has not been retrieved yet"
                : "identity is stored on the band — it stays sealed until the band enters SOS mode"
        }
        return "no personal data injected on this band"
    }

    private static func pulseLine(_ band: DiscoveredBand, now: Date) -> String {
        if !band.isEmergency && band.bpm == 0 && band.lastReceivedBpm == 0 {
            return "not measured — the heart-rate sensor only runs in SOS mode"
        }
        let bpm = band.isReachable ? band.bpm : band.lastReceivedBpm
        var s: String
        // A lost band's line describes its last state, and says so.
        let atLastContact = band.isReachable ? "" : " (at last contact)"
        switch bpm {
        case bandBpmMalfunction:
            s = "⚠️ the band reports a heart-rate sensor malfunction" + atLastContact
        case bandBpmLowSignal:
            s = "no skin contact\(atLastContact) — the sensor saw no skin, so no heart rate could be measured (this does **not** mean no pulse)"
        case bandBpmReadingRange:
            s = "\(bpm) bpm" + (band.isReachable ? "" : " (last value before contact was lost)")
        default:
            s = "no reading\(atLastContact) — no current heart-rate measurement (this does **not** mean no pulse)"
        }
        if let beat = band.lastBeatTime {
            s += " · last HR measurement \(duration(from: beat, to: now)) ago (\(time.string(from: beat)))"
        }
        return s
    }

    private static func connectionLine(_ band: DiscoveredBand) -> String {
        let bars = SignalScale.bars(rssi: band.rssi)
        if !band.isReachable {
            let how = band.hops == 0 ? "directly" : "via \(band.hops) relay\(band.hops == 1 ? "" : "s")"
            return "none right now — was last reached \(how), signal \(band.rssi) dBm (\(bars)/10)"
        }
        if band.hops == 0 {
            return "direct radio contact · signal \(band.rssi) dBm (\(bars)/10)"
        }
        return "through the mesh via \(band.hops) relay\(band.hops == 1 ? "" : "s") · signal \(band.rssi) dBm (\(bars)/10), measured to the nearest relay"
    }

    // MARK: Formatting helpers

    private static func nodeName(_ id: String) -> String {
        id == BLEScanner.phoneNodeID ? "📱 This phone" : "SOTE-\(id)"
    }

    private static func duration(from: Date, to: Date) -> String {
        BandRow.formatDuration(Int(to.timeIntervalSince(from).rounded()))
    }

    // Fixed, unambiguous formats on purpose: the document travels to other
    // people/devices, so no locale-dependent rendering on the wire.
    private static let full: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        // The wire birthday is decoded at UTC midnight (see parseIdentity);
        // render it in UTC too or readers west of Greenwich see the previous day.
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()
}
