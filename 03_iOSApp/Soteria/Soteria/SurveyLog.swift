//
//  SurveyLog.swift
//  Soteria
//
//  Raw survey recorder: everything the survey pipeline sees and decides,
//  as one JSONL line per record. Exists so a real-world walk can be
//  replayed OFFLINE against the solver — sampling policy and movement
//  thresholds get tuned from recorded evidence instead of guesses.
//
//  Record types (every line carries "t" = seconds since survey start, which
//  matches the elapsed-time capsule shown in the survey status bar — film
//  the screen and the video aligns with the log by that clock):
//    meta   — app version, pose mode, absolute ISO-8601 start time
//    pose   — phone x/y (m), heading (rad), tracking quality (10 Hz)
//    rssi   — EVERY direct hop-0 packet: band, dBm, phone x/y, and what the
//             sampler did with it (append / merge / hold / no-pose)
//    solve  — each solver verdict: position, σ ellipse, flags, fitted P0/n
//    event  — decisions: moved-confirmed, relocate, survey-end, …
//
//  Kept deliberately dumb: strings in memory, written on demand. A long
//  survey is a few MB; pose rows stop first if a cap is ever hit.
//

import Foundation
import CoreGraphics

@MainActor
final class SurveyLog {

    private var lines: [String] = []
    private var t0: Date?
    private static let poseCap = 150_000     // pose rows are the bulk; drop them first
    private static let hardCap = 250_000

    var hasData: Bool { !lines.isEmpty }

    private func t() -> String {
        String(format: "%.3f", t0.map { Date().timeIntervalSince($0) } ?? 0)
    }

    func begin(mode: String) {
        t0 = Date()
        lines = []
        lines.reserveCapacity(4096)
        let iso = ISO8601DateFormatter().string(from: Date())
        lines.append("{\"t\":0.000,\"type\":\"meta\",\"app\":\"\(BuildInfo.version)\",\"mode\":\"\(mode)\",\"started\":\"\(iso)\"}")
    }

    // z (phone height above the survey origin) and pitch ride along for
    // OFFLINE analysis only — depth effects and body shadowing can then be
    // quantified from real walks before any solver ever uses them.
    func pose(x: CGFloat, y: CGFloat, z: CGFloat = 0, heading: CGFloat?,
              pitch: CGFloat = 0, quality: String) {
        guard t0 != nil, lines.count < Self.poseCap else { return }
        let h = heading.map { String(format: "%.3f", Double($0)) } ?? "null"
        lines.append("{\"t\":\(t()),\"type\":\"pose\",\"x\":\(fmt(x)),\"y\":\(fmt(y)),\"z\":\(fmt(z)),\"heading\":\(h),\"pitch\":\(fmt(pitch)),\"quality\":\"\(quality)\"}")
    }

    // latencyMs = packet arrival → ingest delay (pose pairing error is
    // bounded by it); −1 = unknown.
    func packet(band: String, rssi: Int, x: CGFloat, y: CGFloat, z: CGFloat = 0,
                action: String, latencyMs: Int = -1) {
        guard t0 != nil, lines.count < Self.hardCap else { return }
        lines.append("{\"t\":\(t()),\"type\":\"rssi\",\"band\":\"\(band)\",\"rssi\":\(rssi),\"x\":\(fmt(x)),\"y\":\(fmt(y)),\"z\":\(fmt(z)),\"act\":\"\(action)\",\"lat\":\(latencyMs)}")
    }

    func solve(_ e: BandLocationEstimate) {
        guard t0 != nil, lines.count < Self.hardCap else { return }
        lines.append("{\"t\":\(t()),\"type\":\"solve\",\"band\":\"\(e.id)\",\"x\":\(fmt(e.position.x)),\"y\":\(fmt(e.position.y)),\"sMaj\":\(fmt(e.sigmaMajor)),\"sMin\":\(fmt(e.sigmaMinor)),\"orient\":\(fmt(e.orientation)),\"n\":\(e.sampleCount),\"ambiguous\":\(e.isAmbiguous),\"viaMesh\":\(e.viaMesh),\"mismatch\":\(e.recentMismatch),\"p0\":\(fmt(e.fittedP0)),\"pathLoss\":\(fmt(e.fittedPathLoss))}")
    }

    func event(_ what: String, band: String? = nil, detail: String? = nil) {
        guard t0 != nil, lines.count < Self.hardCap else { return }
        var line = "{\"t\":\(t()),\"type\":\"event\",\"what\":\"\(what)\""
        if let band { line += ",\"band\":\"\(band)\"" }
        if let detail { line += ",\"detail\":\"\(sanitize(detail))\"" }
        line += "}"
        lines.append(line)
    }

    /// Write the whole log to a shareable temp file.
    func writeFile() -> URL? {
        guard !lines.isEmpty else { return nil }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HHmm"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Soteria-SurveyLog_\(stamp.string(from: Date())).jsonl")
        let body = lines.joined(separator: "\n") + "\n"
        do {
            try Data(body.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func fmt(_ v: CGFloat) -> String { String(format: "%.2f", Double(v)) }

    private func sanitize(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "/")
         .replacingOccurrences(of: "\"", with: "'")
    }
}
