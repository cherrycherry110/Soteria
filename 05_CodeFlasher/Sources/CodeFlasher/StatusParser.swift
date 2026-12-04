import Foundation

enum StatusParser {
    /// Keys printed by `print_status()`. Longest-match is unnecessary: a key
    /// counts only when it starts a token, so `failures=` does not hit
    /// `battery_failures=`.
    static let keys: [String] = [
        "build", "env", "state", "id", "addr_type", "boot", "seq", "identity",
        "hr", "bpm", "hr_mode", "hr_contact", "scanning", "wake_sniff",
        "hr_age_s", "sos_tier", "tx_dbm", "dcdc", "battery", "voltage",
        "raw_soc", "raw_soc_hex", "max17048", "battery_age_ms",
        "battery_failures", "failures", "battery_wire", "vddh", "vdd",
        "battlog_t", "battlog_period", "hr_i2c_failures", "hr_last",
        "hr_strikes", "hr_sample_failures", "i2c_timeouts", "feedback", "pin",
        "output", "test_tone", "led", "usb", "usb_chimes", "usb_marker_ms",
        "reset_reason"
    ]

    static func statusLine(in capture: String) -> String? {
        let normalized = capture
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.last { $0.contains("[status]") }
    }

    static func parse(capture: String) -> BandStatus? {
        guard let line = statusLine(in: capture) else { return nil }
        guard let marker = line.range(of: "[status]") else { return nil }
        let rest = line[marker.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }

        var status = BandStatus(rawLine: line)
        let nameToken = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first
        if let nameToken, !nameToken.contains("=") {
            status.name = String(nameToken)
        }

        let fields = fieldMap(String(rest))
        status.build = fields["build"]
        status.env = fields["env"]
        if let state = fields["state"] {
            status.hiddenOriginator = state.contains("HIDDEN ORIGINATOR")
            status.state = state
                .replacingOccurrences(of: "(HIDDEN ORIGINATOR)", with: "")
                .trimmingCharacters(in: .whitespaces)
        }
        status.meshID = fields["id"]
        status.addressType = fields["addr_type"]
        status.boot = intValue(fields["boot"])
        status.sequence = intValue(fields["seq"])
        if let identity = fields["identity"] {
            parseIdentity(identity, into: &status)
        }
        if let hr = fields["hr"] {
            status.heartOn = hr == "on"
        }
        status.bpm = intValue(fields["bpm"])
        status.heartMode = fields["hr_mode"]
        status.heartContact = fields["hr_contact"]
        status.scanning = intValue(fields["scanning"])
        status.wakeSniff = fields["wake_sniff"]
        if let age = fields["hr_age_s"], let value = UInt64(age.filter(\.isNumber)) {
            if value == UInt64(UInt32.max) {
                status.heartAgeNone = true
            } else {
                status.heartAgeSeconds = value
            }
        }
        status.sosTier = fields["sos_tier"]
        status.txDbm = intValue(fields["tx_dbm"])
        if let dcdc = fields["dcdc"] {
            let parts = dcdc.split(separator: "/")
            if parts.count == 2 {
                status.dcdcReg1 = intValue(String(parts[0]))
                status.dcdcReg0 = intValue(String(parts[1]))
            }
        }
        if let battery = fields["battery"] {
            parseBattery(battery, into: &status)
        }
        status.voltageText = fields["voltage"]
        status.max17048 = fields["max17048"]
        status.gaugeFailures = intValue(fields["battery_failures"]) ?? intValue(fields["failures"])
        status.vddhMillivolts = intValue(fields["vddh"])
        status.vddMillivolts = intValue(fields["vdd"])
        status.battlogMinutes = intValue(fields["battlog_t"])
        status.battlogPeriodMinutes = intValue(fields["battlog_period"])
        status.heartI2CFailures = intValue(fields["hr_i2c_failures"])
        status.heartLast = fields["hr_last"]
        status.heartStrikes = intValue(fields["hr_strikes"])
        status.heartSampleFailures = intValue(fields["hr_sample_failures"])
        status.i2cTimeouts = intValue(fields["i2c_timeouts"])
        status.feedback = fields["feedback"]
        status.feedbackPin = fields["pin"]
        if let output = fields["output"] {
            status.outputOn = output == "on"
        }
        status.testTone = fields["test_tone"]
        status.led = fields["led"]
        status.usb = fields["usb"]
        status.usbChimes = intValue(fields["usb_chimes"])
        if let reason = fields["reset_reason"] {
            status.resetReason = UInt32(reason.drop(while: { $0 == "0" || $0 == "x" }), radix: 16)
                ?? UInt32(reason, radix: 16)
        }
        guard status.state != nil || status.name.hasPrefix("SOTE-") else { return nil }
        return status
    }

    static func warningLines(in capture: String) -> [String] {
        capture
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains("WARNING:") }
    }

    private static let keyPatterns: [(key: String, chars: [Character])] = keys.map { ($0, Array($0 + "=")) }

    static func fieldMap(_ text: String) -> [String: String] {
        let chars = Array(text)
        var hits: [(Int, String)] = []
        for i in chars.indices {
            guard i == 0 || chars[i - 1] == " " || chars[i - 1] == "\t" else { continue }
            for pattern in keyPatterns where i + pattern.chars.count <= chars.count
                && chars[i..<(i + pattern.chars.count)].elementsEqual(pattern.chars) {
                hits.append((i, pattern.key))
                break
            }
        }
        var fields: [String: String] = [:]
        for index in hits.indices {
            let start = hits[index].0 + hits[index].1.count + 1
            let end = index + 1 < hits.count ? hits[index + 1].0 : chars.count
            guard start <= end else { continue }
            let value = String(chars[start..<end]).trimmingCharacters(in: .whitespaces)
            fields[hits[index].1] = value
        }
        return fields
    }

    private static func parseIdentity(_ raw: String, into status: inout BandStatus) {
        let pattern = #"^(present|empty)\(v(\d+)\)$"#
        guard let match = raw.range(of: pattern, options: .regularExpression) else {
            status.identity = raw
            return
        }
        let text = String(raw[match])
        if text.hasPrefix("present") {
            status.identity = "present"
        } else if text.hasPrefix("empty") {
            status.identity = "empty"
        }
        if let versionRange = text.range(of: #"\d+"#, options: .regularExpression) {
            status.identityVersion = Int(text[versionRange])
        }
    }

    private static func parseBattery(_ raw: String, into status: inout BandStatus) {
        if raw == "unknown" {
            status.batterySource = .unknown
            return
        }
        status.batteryPercent = intValue(raw)
        if raw.contains("saadc") {
            status.batterySource = .estimate
        } else if status.batteryPercent != nil {
            status.batterySource = .gauge
        } else {
            status.batterySource = .unknown
        }
    }

    static func intValue(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        var digits = ""
        var started = false
        for ch in raw {
            if ch == "-" && !started {
                digits.append(ch)
                started = true
                continue
            }
            if ch.isNumber {
                digits.append(ch)
                started = true
            } else if started {
                break
            }
        }
        return Int(digits)
    }
}

enum BattlogParser {
    static let dumpBegin = "---- dump begin"
    static let dumpEnd = "---- dump end ----"

    static func parse(_ capture: String) -> Battlog {
        var log = Battlog(raw: capture)
        let text = capture
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        log.sawBegin = text.contains(dumpBegin)
        log.complete = text.contains(dumpEnd)
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("B,") {
                log.markers.append(parseMarker(line))
            } else if let sample = parseSample(line) {
                log.samples.append(sample)
            }
        }
        return log
    }

    static func parseSample(_ line: String) -> BattSample? {
        let parts = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[0].first?.isNumber == true else { return nil }
        guard let minutes = Int(parts[0]),
              let vddh = Int(parts[1]),
              let vdd = Int(parts[2]),
              let percent = Int(parts[3]) else { return nil }
        let state = parts[4]
        guard state == "S" || state == "A" || state == "I" else { return nil }
        return BattSample(line: line, minutes: minutes, vddh: vddh, vdd: vdd, percent: percent, state: state)
    }

    static func parseMarker(_ line: String) -> BootMarker {
        let parts = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        return BootMarker(
            line: line,
            boot: parts.count > 1 ? Int(parts[1]) : nil,
            build: parts.count > 2 && parts[2].hasPrefix("B") == false ? parts[2] : (parts.count > 2 ? parts[2] : nil),
            periodMinutes: parts.count > 3 ? Int(parts[3]) : nil
        )
    }

    /// Every pre-flash sample and boot marker must still be in the later dump.
    /// New boot lines from the flash itself are expected and ignored.
    static func missing(before: Battlog, after: Battlog) -> [String] {
        let afterLines = Set(after.samples.map(\.line) + after.markers.map(\.line))
        let beforeLines = before.samples.map(\.line) + before.markers.map(\.line)
        return beforeLines.filter { !afterLines.contains($0) }
    }
}

enum Preservation {
    static func identity(before: StoredSnapshot, after: BandStatus) -> Proof {
        guard before.readBeforeFlash, let previous = before.identity else {
            return .unproven("The wearer record was not read before the flash, so this app cannot prove it is unchanged.")
        }
        guard let now = after.identity else {
            return .unproven("The new firmware did not report whether a wearer record is stored.")
        }
        if previous != now {
            return .failed("The wearer record changed from \(previous) to \(now).")
        }
        if let oldVersion = before.identityVersion, let newVersion = after.identityVersion, oldVersion != newVersion {
            return .passed("Still \(now). The version went from \(oldVersion) to \(newVersion). A boot can do that when it clears an old blood-type field. The record was not wiped.")
        }
        let version = after.identityVersion.map { " (v\($0))" } ?? ""
        return .passed("Still \(now)\(version).")
    }

    static func log(before: StoredSnapshot, after: Battlog?) -> Proof {
        if !before.readBeforeFlash {
            return .unproven("No pre-flash read, so the endurance log was not compared. The write itself stops before the log region.")
        }
        if !before.hadLogCommand {
            return .passed("This firmware had no endurance log.")
        }
        guard before.logComplete else {
            return .unproven("The pre-flash log read did not finish, so survival was not proven line by line.")
        }
        guard let after, after.complete else {
            return .unproven("The post-flash log read did not finish.")
        }
        let beforeLog = Battlog(
            samples: before.sampleLines.compactMap(BattlogParser.parseSample),
            markers: before.markerLines.map(BattlogParser.parseMarker),
            complete: true
        )
        let missing = BattlogParser.missing(before: beforeLog, after: after)
        if missing.isEmpty {
            return .passed("All \(before.sampleLines.count) earlier samples are still there, plus \(before.markerLines.count) boot markers.")
        }
        return .failed("\(missing.count) earlier log lines are missing. First missing: \(missing[0])")
    }
}
