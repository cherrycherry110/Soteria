import Foundation

enum ToolPaths {
    static var python: String? {
        let path = home(".platformio/penv/bin/python")
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    static var pio: String? {
        let path = home(".platformio/penv/bin/pio")
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    static var nrfutil: String? {
        let path = home(".platformio/packages/tool-adafruit-nrfutil/adafruit-nrfutil.py")
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    static func home(_ relative: String) -> String {
        NSString(string: "~/" + relative).expandingTildeInPath
    }

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("CodeFlasher", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var backupDirectory: URL {
        let dir = supportDirectory.appendingPathComponent("backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// One line per flash attempt, kept next to the log backups.
enum FlashHistory {
    static var url: URL { ToolPaths.supportDirectory.appendingPathComponent("flash-history.log") }

    static func append(_ fields: [(String, String)]) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = ([stamp] + fields.map { "\($0.0)=\($0.1.replacingOccurrences(of: "\n", with: " "))" }).joined(separator: "  ") + "\n"
        let data = Data(line.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

enum TextFormat {
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM yyyy"
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func date(_ date: Date?) -> String {
        guard let date else { return "unknown date" }
        return dayFormatter.string(from: date)
    }

    static func time(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    static func address(_ value: Int) -> String {
        "0x" + String(value, radix: 16).uppercased()
    }

    static func homeAbbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    static func elapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
