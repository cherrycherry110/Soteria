import Foundation

/// Adafruit's vendor id. The nice!nano bootloader on these clones uses it too.
enum USBIdentity {
    static let adafruitVendor = 0x239A
    static let featherApplication = 0x8029
    static let niceNanoBootloader = 0x00B3
    static let adafruitBootloaders: Set<Int> = [0x00B3, 0x002A, 0x802A]

    /// Application region ends here. LittleFS (identity, SOS latch, endurance
    /// log) starts at this address on the nRF52840 Feather linker script.
    static let filesystemStart = 0xED000
    /// The bootloader writes the package's .bin starting here (after S140 6.1.1).
    static let applicationStart = 0x26000
    static let ramStart: UInt32 = 0x2000_0000
    static let ramEnd: UInt32 = 0x2004_0000
    /// Init-packet device type that Adafruit's nRF52 bootloader accepts.
    static let dfuDeviceType: UInt16 = 0x0052
    /// S140 6.1.1 is 0x00B6. 0xFFFE means "any SoftDevice".
    static let acceptedSoftDevices: Set<UInt16> = [0x00B6, 0xFFFE]
    /// adafruit-nrfutil sends the image in 512-byte frames and prints one `#` per frame.
    static let dfuFrameSize = 512

    static func isBootloaderProduct(_ product: Int) -> Bool {
        adafruitBootloaders.contains(product)
    }
}

enum BoardMode: String, Sendable, Equatable {
    case application
    case bootloader
    case unknown
}

struct USBBoard: Identifiable, Sendable, Equatable {
    var id: String
    var usbSerial: String?
    var vendor: Int
    var product: Int
    var productName: String
    var port: String?
    var mode: BoardMode
    var location: Int?
    /// True only when IOKit ties this port to this USB serial number. A port
    /// paired by elimination is shown but never written to.
    var portVerified: Bool = false

    var shortSerial: String {
        USBBoard.short(usbSerial)
    }

    var serialKey: String { usbSerial ?? id }

    static func short(_ serial: String?) -> String {
        guard let serial, serial.count > 8 else { return serial ?? "no serial" }
        return String(serial.prefix(4)) + "…" + String(serial.suffix(4))
    }
}

enum BatterySource: String, Sendable, Equatable {
    case gauge
    case estimate
    case unknown
    case unreported
}

struct BandStatus: Sendable, Equatable {
    var name: String = ""
    var build: String?
    var env: String?
    var state: String?
    var hiddenOriginator: Bool = false
    var meshID: String?
    var addressType: String?
    var boot: Int?
    var sequence: Int?
    var identity: String?
    var identityVersion: Int?
    var heartOn: Bool?
    var bpm: Int?
    var heartMode: String?
    var heartContact: String?
    var scanning: Int?
    var wakeSniff: String?
    var heartAgeSeconds: UInt64?
    var heartAgeNone: Bool = false
    var sosTier: String?
    var txDbm: Int?
    var dcdcReg1: Int?
    var dcdcReg0: Int?
    var batteryPercent: Int?
    var batterySource: BatterySource = .unreported
    var voltageText: String?
    var max17048: String?
    var gaugeFailures: Int?
    var vddhMillivolts: Int?
    var vddMillivolts: Int?
    var battlogMinutes: Int?
    var battlogPeriodMinutes: Int?
    var heartI2CFailures: Int?
    var heartStrikes: Int?
    var heartSampleFailures: Int?
    var i2cTimeouts: Int?
    var heartLast: String?
    var feedback: String?
    var feedbackPin: String?
    var outputOn: Bool?
    var testTone: String?
    var led: String?
    var usb: String?
    var usbChimes: Int?
    var resetReason: UInt32?
    var rawLine: String = ""

    var reportsBuild: Bool { build != nil }
    var reportsLog: Bool { battlogPeriodMinutes != nil || battlogMinutes != nil }

    var buildSHA: String? {
        guard let build else { return nil }
        let head = build.split(separator: "-").first.map(String.init) ?? build
        guard head.count >= 7, head.allSatisfy({ $0.isHexDigit }) else { return nil }
        return String(head.prefix(7)).lowercased()
    }

    var buildDirty: Bool { build?.contains("-dirty") == true }
}

struct BattSample: Sendable, Equatable {
    var line: String
    var minutes: Int
    var vddh: Int
    var vdd: Int
    var percent: Int
    var state: String
}

struct BootMarker: Sendable, Equatable {
    var line: String
    var boot: Int?
    var build: String?
    var periodMinutes: Int?
}

struct Battlog: Sendable, Equatable {
    var samples: [BattSample] = []
    var markers: [BootMarker] = []
    var raw: String = ""
    var complete: Bool = false
    var sawBegin: Bool = false
}

enum CheckSeverity: String, Sendable, Equatable {
    case ok
    case note
    case warning
    case problem
}

struct Check: Identifiable, Sendable, Equatable {
    var id: String
    var title: String
    var detail: String
    var severity: CheckSeverity
}

enum Proof: Sendable, Equatable {
    case passed(String)
    case unproven(String)
    case failed(String)

    var failed: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct ValidationItem: Identifiable, Sendable, Equatable {
    var id: String
    var title: String
    var proof: Proof
}

struct StoredSnapshot: Sendable, Equatable {
    var identity: String?
    var identityVersion: Int?
    var sampleLines: [String] = []
    var markerLines: [String] = []
    var logComplete: Bool = false
    var hadLogCommand: Bool = false
    var readBeforeFlash: Bool = false
}

enum VersionRelation: Sendable, Equatable {
    case same
    case newer(commitsAhead: Int?)
    case older(commitsBehind: Int?)
    case uncommittedChanges
    case bandDirty
    case diverged
    case bandHasNoStamp
    case unknown
}

struct CompareFacts: Sendable, Equatable {
    var bandSHA: String?
    var bandDirty: Bool = false
    var folderSHA: String?
    var folderDirty: Bool = false
    var bandIsAncestor: Bool?
    var folderIsAncestor: Bool?
    var commitsAhead: Int?
    var commitsBehind: Int?
}

struct GitInfo: Sendable, Equatable {
    var sha: String
    var dirty: Bool
    var date: Date?
    var subject: String
}

/// A firmware.zip that passed every integrity check. Only a package in this
/// form is ever handed to the bootloader.
struct VerifiedPackage: Sendable, Equatable {
    var path: String
    var sha256: String
    var binSize: Int
    var crc16: UInt16
    var deviceType: UInt16
    var softDevices: [UInt16]
    var initialStack: UInt32
    var resetHandler: UInt32
    var stamp: String?
    var env: String?
    var hexChecked: Bool
    var builtAt: Date?

    var exclusiveEnd: Int { USBIdentity.applicationStart + binSize }
    var frames: Int { (binSize + USBIdentity.dfuFrameSize - 1) / USBIdentity.dfuFrameSize }
    var shortHash: String { String(sha256.prefix(12)) }
}

/// What the app knows about the selected environment's build output.
struct ImageAssessment: Sendable, Equatable {
    var root: String
    var env: String
    var package: VerifiedPackage?
    /// The package exists but failed an integrity check.
    var problem: String?
    var missing = false
    var stale = false
    var stampMismatch = false
    var envMismatch = false

    var needsBuild: Bool { missing || stale || stampMismatch || envMismatch || problem != nil }

    var reason: String {
        if missing { return "No build yet for \(env)." }
        if let problem { return problem }
        if envMismatch { return "The existing package was built for \(package?.env ?? "another environment")." }
        if stale { return "The source changed after the last build." }
        if stampMismatch { return "The existing package is \(package?.stamp ?? "unstamped"), not this folder's commit." }
        return "Up to date."
    }
}

struct ActivityLine: Identifiable, Sendable, Equatable {
    enum Kind: Sendable { case info, success, warning, failure }
    var id = UUID()
    var date = Date()
    var text: String
    var kind: Kind
}

struct OperationOutcome: Identifiable, Sendable, Equatable {
    enum Kind: Sendable { case success, warning, failure, cancelled }
    var id = UUID()
    var kind: Kind
    var title: String
    var message: String
    var items: [ValidationItem] = []
    var backup: String?
    var date = Date()
}

struct ToolCheck: Sendable, Equatable {
    var python: String?
    var nrfutil: String?
    var pio: String?

    static func current() -> ToolCheck {
        ToolCheck(python: ToolPaths.python, nrfutil: ToolPaths.nrfutil, pio: ToolPaths.pio)
    }

    var missingForFlash: String? {
        var missing: [String] = []
        if python == nil { missing.append("PlatformIO's Python (~/.platformio/penv/bin/python)") }
        if nrfutil == nil { missing.append("adafruit-nrfutil (~/.platformio/packages/tool-adafruit-nrfutil)") }
        guard !missing.isEmpty else { return nil }
        return "The flasher is missing: \(missing.joined(separator: ", "))."
    }
}

struct CodebaseReport: Sendable, Equatable {
    var root: String
    var recognized: Bool
    var problems: [String]
    var notes: [String]
    var environments: [String]
    var defaultEnv: String?
    var hasStatusCommand: Bool
    var hasLogDump: Bool
    var hasBuildStamp: Bool
    var hasIdentityStore: Bool
    var git: GitInfo?
}

enum SerialCommand: String, CaseIterable, Sendable {
    case status = "?"
    case dump = "d"
    case standby = "s"
    case pulse = "t"

    static var allowedRawValues: Set<String> {
        Set(allCases.map(\.rawValue))
    }

    /// Never sent: SOS wake, hidden originator, inject, blink, and log erase.
    static let forbiddenRawValues: Set<String> = ["w", "o", "i", "b", "x"]

    func isComplete(_ buffer: String) -> Bool {
        switch self {
        case .status:
            // Scalars, not Characters: "\r\n" is one Character in Swift, so
            // `contains("\n")` misses the band's println and every read used
            // to sit out its whole timeout.
            guard let range = buffer.range(of: "[status]") else { return false }
            return buffer[range.upperBound...].unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
        case .standby:
            return buffer.contains("STANDBY")
        case .dump:
            return buffer.contains(BattlogParser.dumpEnd)
        case .pulse:
            return false
        }
    }
}

enum BandToolError: LocalizedError, CustomStringConvertible, Sendable {
    case message(String)

    var description: String {
        switch self {
        case .message(let text): return text
        }
    }

    var errorDescription: String? { description }
}

struct BuildCancelled: Error {}

/// A readable sentence for any error this app produces. `localizedDescription`
/// on a plain Swift error is "The operation couldn't be completed", which
/// hid the real reason in the old version.
func describe(_ error: Error) -> String {
    switch error {
    case let known as BandToolError: return known.description
    case let known as PackageProblem: return known.description
    case let known as DFUFailure: return known.description
    default: return error.localizedDescription
    }
}
