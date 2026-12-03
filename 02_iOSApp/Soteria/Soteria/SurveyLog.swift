//
//  SurveyLog.swift
//  Soteria
//
//  Raw survey recorder: everything the survey pipeline sees and decides,
//  as one JSONL line per record. Exists so a real-world walk can be
//  replayed OFFLINE against the solver — sampling policy and movement
//  thresholds get tuned from recorded evidence instead of guesses.
//
//  Record types (every line carries "t" = seconds since survey start). The
//  former on-map timer was removed in v4.8; this timestamp remains the
//  authoritative replay/video alignment clock:
//    meta   — app version, pose mode, absolute ISO-8601 start time
//    pose   — phone x/y (m), heading (rad), tracking quality (10 Hz)
//    rssi   — EVERY direct hop-0 packet: band, dBm, phone x/y, and what the
//             sampler did with it (append / merge / hold / no-pose)
//    solve  — each solver verdict: position, σ ellipse, flags, fitted P0/n
//    event  — decisions: moved-confirmed, relocate, survey-end, resume, …
//
//  Every line is written straight through to a SessionStore file, so the
//  recording survives an app kill and a relaunch APPENDS to the same log
//  (t0 comes back from the meta line — `t` stays wall-clock monotonic and
//  the closed time shows as a gap, which is the truth). Only reset() —
//  the Refresh / clear path — deletes it.
//

import Foundation
import CoreGraphics

@MainActor
final class SurveyLog {

    private var t0: Date?
    private var lineCount = 0
    private var handle: FileHandle?
    private static let poseCap = 150_000     // pose rows are the bulk; drop them first
    private static let hardCap = 250_000
    private static let fileName = "surveylog.jsonl"

    var hasData: Bool { lineCount > 0 }

    private func t() -> String {
        String(format: "%.3f", t0.map { Date().timeIntervalSince($0) } ?? 0)
    }

    func begin(mode: String) {
        t0 = Date()
        lineCount = 0
        openFile(truncate: true)
        let iso = ISO8601DateFormatter().string(from: Date())
        append("{\"t\":0.000,\"type\":\"meta\",\"app\":\"\(BuildInfo.version)\",\"mode\":\"\(mode)\",\"started\":\"\(iso)\"}")
    }

    /// Reattach to the log a previous run persisted. Restores t0 from the
    /// meta line's ISO stamp and appends from there. False = nothing usable
    /// on disk (caller starts fresh with begin() when the survey next runs).
    func restore() -> Bool {
        let url = SessionStore.url(Self.fileName)
        guard var data = try? Data(contentsOf: url), !data.isEmpty else { return false }
        // A kill mid-append can tear the last line (no trailing newline). Drop
        // the fragment before reattaching, otherwise the next append would
        // concatenate onto it and corrupt one JSONL row permanently.
        if data.last != UInt8(ascii: "\n") {
            guard let cut = data.lastIndex(of: UInt8(ascii: "\n")) else { return false }
            data = data.prefix(through: cut)
            try? data.write(to: url, options: .atomic)
        }
        // Parse only the meta line and count newline bytes. Splitting the
        // whole recording (up to ~27 MB at the cap) into Substrings ran on
        // the main thread inside SurveyEngine.init, under the launch intro.
        let newline = UInt8(ascii: "\n")
        guard let metaEnd = data.firstIndex(of: newline),
              let meta = String(data: data[data.startIndex..<metaEnd], encoding: .utf8),
              meta.contains("\"type\":\"meta\"") else { return false }
        if let range = meta.range(of: "\"started\":\""),
           let end = meta[range.upperBound...].firstIndex(of: "\"") {
            t0 = ISO8601DateFormatter().date(from: String(meta[range.upperBound..<end]))
        }
        guard t0 != nil else { return false }
        lineCount = data.reduce(into: 0) { if $1 == newline { $0 += 1 } }
        openFile(truncate: false)
        return true
    }

    /// Drop the recording AND its persisted file — the "start over" path.
    func reset() {
        try? handle?.close()
        handle = nil
        t0 = nil
        lineCount = 0
        SessionStore.remove(Self.fileName)
    }

    // z (phone height above the survey origin) and pitch ride along for
    // OFFLINE analysis only — depth effects and body shadowing can then be
    // quantified from real walks before any solver ever uses them.
    func pose(x: CGFloat, y: CGFloat, z: CGFloat = 0, heading: CGFloat?,
              pitch: CGFloat = 0, quality: String) {
        guard t0 != nil, lineCount < Self.poseCap else { return }
        let h = heading.map { String(format: "%.3f", Double($0)) } ?? "null"
        append("{\"t\":\(t()),\"type\":\"pose\",\"x\":\(fmt(x)),\"y\":\(fmt(y)),\"z\":\(fmt(z)),\"heading\":\(h),\"pitch\":\(fmt(pitch)),\"quality\":\"\(quality)\"}")
    }

    // latencyMs = packet arrival → ingest delay (pose pairing error is
    // bounded by it); −1 = unknown.
    func packet(band: String, rssi: Int, x: CGFloat, y: CGFloat, z: CGFloat = 0,
                action: String, latencyMs: Int = -1) {
        guard t0 != nil, lineCount < Self.hardCap else { return }
        append("{\"t\":\(t()),\"type\":\"rssi\",\"band\":\"\(band)\",\"rssi\":\(rssi),\"x\":\(fmt(x)),\"y\":\(fmt(y)),\"z\":\(fmt(z)),\"act\":\"\(action)\",\"lat\":\(latencyMs)}")
    }

    func solve(_ e: BandLocationEstimate) {
        guard t0 != nil, lineCount < Self.hardCap else { return }
        append("{\"t\":\(t()),\"type\":\"solve\",\"band\":\"\(e.id)\",\"x\":\(fmt(e.position.x)),\"y\":\(fmt(e.position.y)),\"sMaj\":\(fmt(e.sigmaMajor)),\"sMin\":\(fmt(e.sigmaMinor)),\"orient\":\(fmt(e.orientation)),\"n\":\(e.sampleCount),\"ambiguous\":\(e.isAmbiguous),\"viaMesh\":\(e.viaMesh),\"mismatch\":\(e.recentMismatch),\"p0\":\(fmt(e.fittedP0)),\"pathLoss\":\(fmt(e.fittedPathLoss))}")
    }

    func event(_ what: String, band: String? = nil, detail: String? = nil) {
        guard t0 != nil, lineCount < Self.hardCap else { return }
        var line = "{\"t\":\(t()),\"type\":\"event\",\"what\":\"\(what)\""
        if let band { line += ",\"band\":\"\(band)\"" }
        if let detail { line += ",\"detail\":\"\(sanitize(detail))\"" }
        line += "}"
        append(line)
    }

    /// Copy the whole log to a shareable temp file.
    func writeFile() -> URL? {
        guard lineCount > 0 else { return nil }
        try? handle?.synchronize()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HHmm"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Soteria-SurveyLog_\(stamp.string(from: Date())).jsonl")
        try? FileManager.default.removeItem(at: url)
        do {
            try FileManager.default.copyItem(at: SessionStore.url(Self.fileName), to: url)
            return url
        } catch {
            return nil
        }
    }

    private func openFile(truncate: Bool) {
        try? handle?.close()
        handle = nil
        let url = SessionStore.url(Self.fileName)
        if truncate || !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    private func append(_ line: String) {
        // Count only rows that actually reached the file — a failed open must
        // not advance hasData/caps and report a recording that was never
        // written. A nil handle retries the open so a transient failure
        // (protected data at a background relaunch) self-heals.
        if handle == nil { openFile(truncate: false) }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: Data((line + "\n").utf8))
            lineCount += 1
        } catch {
            try? handle.close()
            self.handle = nil
        }
    }

    private func fmt(_ v: CGFloat) -> String { String(format: "%.2f", Double(v)) }

    private func sanitize(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "/")
         .replacingOccurrences(of: "\"", with: "'")
    }
}
