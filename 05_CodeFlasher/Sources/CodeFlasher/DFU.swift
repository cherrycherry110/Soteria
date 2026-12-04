import Foundation

enum DFU {
    /// The invocation that programmed these boards. No `--touch`: the app has
    /// already reset the band and confirmed the bootloader by USB identity.
    /// No erase flag. Single bank, so nothing is staged in a second slot.
    static func arguments(python: String, nrfutil: String, port: String, zip: String) -> [String] {
        [python, nrfutil, "dfu", "serial", "-p", port, "-b", "115200", "--singlebank", "-pkg", zip]
    }

    static func isSafe(_ args: [String]) -> Bool {
        guard args.count == 11, args[2] == "dfu", args[3] == "serial", args.contains("--singlebank") else { return false }
        let banned = ["--touch", "-t", "erase", "chip", "upload", "-x", "genpkg", "--bootloader", "--softdevice"]
        return !args.contains { token in banned.contains { token == $0 || token.hasPrefix("--erase") } }
    }

    static func programmed(_ output: String, status: Int32) -> Bool {
        status == 0 && output.contains("Device programmed.")
    }

    static func portMissing(_ output: String) -> Bool {
        output.contains("could not open port") || output.contains("No such file") || output.contains("Serial port could not be opened")
    }
}

enum FirmwareBuild {
    static func stamp(in output: String) -> String? {
        guard let range = output.range(of: #"BAND_BUILD_ID=([0-9a-f]{7}(-dirty)?|unknown)"#, options: .regularExpression) else {
            return nil
        }
        return output[range].split(separator: "=").last.map(String.init)
    }

    static func failedTail(_ output: String) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let interesting = lines.filter { line in
            line.contains("error:") || line.contains("Error") || line.contains("FAILED") || line.contains("[build_stamp]")
        }
        if !interesting.isEmpty { return interesting.suffix(12).joined(separator: "\n") }
        return lines.suffix(20).joined(separator: "\n")
    }
}

/// Turns PlatformIO's output into a fraction and a sentence.
final class BuildProgressTracker: @unchecked Sendable {
    struct Update: Equatable { var fraction: Double; var detail: String }

    private let lock = NSLock()
    private var partial = ""
    private var compiled = 0
    private var expected: Int
    private var fraction = 0.02
    private var detail = "Starting PlatformIO…"
    private var lastSent: Update?

    init(expected: Int) {
        self.expected = max(1, expected)
    }

    /// Typical step counts: 183 compile and archive steps for a clean build,
    /// one or two after a source edit.
    static func estimate(root: String, env: String) -> Int {
        let buildDir = URL(fileURLWithPath: root).appendingPathComponent(".pio/build/\(env)")
        let elf = buildDir.appendingPathComponent("firmware.elf")
        if !FileManager.default.fileExists(atPath: elf.path) {
            let saved = UserDefaults.standard.integer(forKey: "cleanBuildSteps")
            return saved > 20 ? saved : 185
        }
        let src = URL(fileURLWithPath: root).appendingPathComponent("src")
        let sources = (try? FileManager.default.contentsOfDirectory(atPath: src.path))?
            .filter { $0.hasSuffix(".cpp") || $0.hasSuffix(".c") || $0.hasSuffix(".S") }.count ?? 1
        return max(1, sources)
    }

    var steps: Int {
        lock.lock()
        defer { lock.unlock() }
        return compiled
    }

    func consume(_ chunk: String) -> Update? {
        lock.lock()
        defer { lock.unlock() }
        partial += chunk
        var lines = partial.components(separatedBy: CharacterSet.newlines)
        partial = lines.removeLast()
        for line in lines where !line.isEmpty {
            handle(line)
        }
        let update = Update(fraction: fraction, detail: detail)
        if let lastSent, lastSent.detail == update.detail, abs(lastSent.fraction - update.fraction) < 0.01 {
            return nil
        }
        lastSent = update
        return update
    }

    private func handle(_ line: String) {
        if line.hasPrefix("Processing ") {
            set(0.03, "Starting PlatformIO…")
        } else if line.hasPrefix("Library Manager: Installing") {
            set(0.04, "Installing a library…")
        } else if line.hasPrefix("Scanning dependencies") || line.hasPrefix("LDF:") {
            set(0.06, "Resolving libraries…")
        } else if line.hasPrefix("[build_stamp]") {
            let stamp = FirmwareBuild.stamp(in: line) ?? "unknown"
            set(0.08, "Build stamp \(stamp)")
        } else if line.hasPrefix("Compiling ") || line.hasPrefix("Archiving ") {
            compiled += 1
            if compiled > expected { expected = compiled + max(2, compiled / 10) }
            let name = line.split(separator: "/").last.map(String.init) ?? ""
            let file = name.replacingOccurrences(of: ".o", with: "").replacingOccurrences(of: ".a", with: "")
            let verb = line.hasPrefix("Compiling") ? "Compiling" : "Archiving"
            set(0.1 + 0.7 * Double(compiled) / Double(expected), "\(verb) \(file)  (\(compiled) of ~\(expected))")
        } else if line.hasPrefix("Linking ") {
            set(0.84, "Linking firmware.elf")
        } else if line.hasPrefix("Checking size") {
            set(0.88, "Checking the image size")
        } else if line.hasPrefix("Building ") && line.hasSuffix("firmware.hex") {
            set(0.91, "Writing firmware.hex")
        } else if line.hasPrefix("Building ") && line.hasSuffix("firmware.zip") {
            set(0.95, "Packaging firmware.zip")
        } else if line.hasPrefix("Zip created") {
            set(0.98, "Package created")
        } else if line.contains("[SUCCESS]") {
            set(1.0, "Build finished")
        }
    }

    private func set(_ value: Double, _ text: String) {
        fraction = max(fraction, min(1, value))
        detail = text
    }
}

enum DFUEvent: Sendable, Equatable {
    case resetting
    case waitingForBootloader
    case bootloaderReady(port: String)
    case preparing
    case writing(Double)
    case activating
    case retrying(String)
}

struct DFUFailure: Error, Sendable, CustomStringConvertible {
    /// False when the bootloader never received an image start, so the old
    /// application is still intact.
    var reachedBootloader: Bool
    var message: String
    var output: String = ""
    var description: String { message }
}

/// Counts nrfutil's `#` marks (one per 512-byte frame) into a fraction.
final class DFUOutputTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let frames: Int
    private var hashes = 0
    private var announcedPrepare = false
    private var announcedActivate = false
    private var lastPercent = -1

    init(frames: Int) {
        self.frames = max(1, frames)
    }

    var startedTransfer: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hashes > 0
    }

    func consume(_ chunk: String) -> [DFUEvent] {
        lock.lock()
        defer { lock.unlock() }
        var events: [DFUEvent] = []
        if !announcedPrepare && chunk.contains("Upgrading target") {
            announcedPrepare = true
            events.append(.preparing)
        }
        let count = chunk.filter { $0 == "#" }.count
        if count > 0 {
            hashes += count
            let fraction = min(1, Double(hashes) / Double(frames))
            let percent = Int(fraction * 100)
            if percent != lastPercent {
                lastPercent = percent
                events.append(.writing(fraction))
            }
        }
        if !announcedActivate && chunk.contains("Activating new firmware") {
            announcedActivate = true
            events.append(.activating)
        }
        return events
    }
}

enum DFUSession {
    /// Reset into the bootloader (if needed) and write the verified package.
    /// Before every nrfutil run the port is confirmed through IOKit to belong
    /// to this band's USB serial *and* to the bootloader's product id. DFU
    /// frames must never reach the application: its serial handler would read
    /// image bytes as commands, and `x` erases the endurance log.
    static func program(
        serial: String,
        startMode: BoardMode,
        startPort: String,
        zip: String,
        frames: Int,
        python: String,
        nrfutil: String,
        event: @escaping @Sendable (DFUEvent) -> Void
    ) -> Result<Void, DFUFailure> {
        guard DFU.isSafe(DFU.arguments(python: python, nrfutil: nrfutil, port: startPort, zip: zip)) else {
            return .failure(DFUFailure(reachedBootloader: false, message: "The write command failed the safety check. Nothing was written."))
        }
        if startMode == .application {
            event(.resetting)
            do {
                try SerialLink.touchBootloader(port: startPort)
            } catch {
                return .failure(DFUFailure(reachedBootloader: false, message: "Could not restart the band into the bootloader. \(error) Nothing was written."))
            }
            guard waitUntilGone(startPort, timeout: 5) else {
                return .failure(DFUFailure(reachedBootloader: false, message: "The band did not restart after the reset request. Nothing was written."))
            }
            event(.waitingForBootloader)
            guard bootloaderPort(serial: serial, timeout: 20) != nil else {
                return .failure(DFUFailure(reachedBootloader: false, message: "The bootloader did not appear with this band's USB serial. Nothing was written. If the band now shows as Bootloader in the list, press Flash again."))
            }
        }

        var lastOutput = ""
        var transferStarted = false
        var attempts = 0
        while attempts < 3 {
            attempts += 1
            guard let port = bootloaderPort(serial: serial, timeout: attempts == 1 ? 8 : 4) else {
                let left = USBListing.current().first { $0.usbSerial == serial }
                let message: String
                if left?.mode == .application {
                    message = transferStarted
                        ? "The band left the bootloader before the write finished."
                        : "The band went back to its old firmware before the write started. Nothing was written."
                } else {
                    message = "The band's bootloader is no longer connected."
                }
                return .failure(DFUFailure(reachedBootloader: transferStarted, message: message, output: lastOutput))
            }
            event(.bootloaderReady(port: port))
            let args = DFU.arguments(python: python, nrfutil: nrfutil, port: port, zip: zip)
            guard DFU.isSafe(args) else {
                return .failure(DFUFailure(reachedBootloader: transferStarted, message: "The write command failed the safety check."))
            }
            let tracker = DFUOutputTracker(frames: frames)
            let result = ProcessRunner.run(args, timeout: 240) { chunk in
                for item in tracker.consume(chunk) { event(item) }
            }
            lastOutput = result.output
            if DFU.programmed(result.output, status: result.status) {
                return .success(())
            }
            let noContact = DFU.portMissing(result.output) && !tracker.startedTransfer
            if !noContact { transferStarted = true }
            if attempts < 3 {
                event(.retrying(noContact ? "The bootloader port was not ready. Trying again…" : "The write did not finish. Writing again…"))
                Thread.sleep(forTimeInterval: noContact ? 0.6 : 1.5)
            }
        }
        let tail = lastOutput.split(separator: "\n").suffix(8).joined(separator: "\n")
        return .failure(DFUFailure(reachedBootloader: transferStarted, message: "The bootloader did not accept the image.", output: tail))
    }

    static func bootloaderPort(serial: String, timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let port = BootloaderPort.verified(serial: serial, in: USBListing.current()),
               FileManager.default.fileExists(atPath: port) {
                return port
            }
            Thread.sleep(forTimeInterval: 0.15)
        } while Date() < deadline
        return nil
    }

    private static func waitUntilGone(_ port: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !FileManager.default.fileExists(atPath: port) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return !FileManager.default.fileExists(atPath: port)
    }
}
