import Darwin
import XCTest
@testable import CodeFlasher

final class CoreTests: XCTestCase {
    // MARK: Status parsing

    func testParsesCurrentGaugeStatus() {
        let line = "[status] SOTE-7449FB build=5ad8f7d env=band_nrf52_active_buzzer state=STANDBY id=7449FB addr_type=random-static boot=157 seq=1 identity=empty(v1) hr=off bpm=0 hr_mode=inactive hr_contact=- scanning=1 wake_sniff=160/4000ms hr_age_s=4294967295 sos_tier=- tx_dbm=5 dcdc=0/0 battery=53% voltage=3.946V raw_soc=52.69% raw_soc_hex=0x34B2 max17048=0x0012 battery_age_ms=8068 battery_failures=0 vddh=4517mV vdd=3339mV battlog_t=10min battlog_period=10min hr_i2c_failures=0 hr_last=-@00:0/0/e0 hr_strikes=0 hr_sample_failures=0 i2c_timeouts=0 feedback=active-buzzer-dc pin=D1 output=off test_tone=idle led=held-low usb=present usb_chimes=0 usb_marker_ms=0 reset_reason=0x4"
        let status = StatusParser.parse(capture: line + "\r\n")
        XCTAssertEqual(status?.name, "SOTE-7449FB")
        XCTAssertEqual(status?.build, "5ad8f7d")
        XCTAssertEqual(status?.buildSHA, "5ad8f7d")
        XCTAssertEqual(status?.env, "band_nrf52_active_buzzer")
        XCTAssertEqual(status?.state, "STANDBY")
        XCTAssertEqual(status?.identity, "empty")
        XCTAssertEqual(status?.identityVersion, 1)
        XCTAssertEqual(status?.batteryPercent, 53)
        XCTAssertEqual(status?.batterySource, .gauge)
        XCTAssertEqual(status?.vddhMillivolts, 4517)
        XCTAssertEqual(status?.vddMillivolts, 3339)
        XCTAssertEqual(status?.heartAgeNone, true)
        XCTAssertEqual(status?.resetReason, 0x4)
        XCTAssertEqual(status?.feedback, "active-buzzer-dc")
        XCTAssertEqual(status?.led, "held-low")
        XCTAssertEqual(status?.gaugeFailures, 0)
        XCTAssertEqual(status?.battlogPeriodMinutes, 10)
        let checks = SystemCheck.evaluate(status: status!)
        XCTAssertFalse(checks.contains { $0.severity == .problem })
        XCTAssertEqual(checks.first { $0.id == "battery" }?.severity, .ok)
    }

    func testParsesMissingGaugeAndHiddenOriginator() {
        let line = "[status] SOTE-759F06 build=5ad8f7d-dirty env=band_nrf52_active_buzzer state=ACTIVE (HIDDEN ORIGINATOR) id=759F06 identity=present(v2) hr=off bpm=255 scanning=1 battery=unknown max17048=unavailable failures=7 vddh=4491mV vdd=3300mV hr_i2c_failures=2 i2c_timeouts=1 led=LIT feedback=active-buzzer-dc output=on test_tone=idle usb=present reset_reason=0x8"
        let status = StatusParser.parse(capture: "noise\n" + line)
        XCTAssertEqual(status?.buildDirty, true)
        XCTAssertEqual(status?.buildSHA, "5ad8f7d")
        XCTAssertEqual(status?.state, "ACTIVE")
        XCTAssertEqual(status?.hiddenOriginator, true)
        XCTAssertEqual(status?.identity, "present")
        XCTAssertEqual(status?.identityVersion, 2)
        XCTAssertEqual(status?.batterySource, .unknown)
        XCTAssertEqual(status?.gaugeFailures, 7)
        XCTAssertEqual(status?.heartI2CFailures, 2)
        let checks = SystemCheck.evaluate(status: status!)
        XCTAssertTrue(checks.contains { $0.id == "state" && $0.severity == .problem })
        XCTAssertTrue(checks.contains { $0.id == "heart" && $0.severity == .problem })
        XCTAssertTrue(checks.contains { $0.id == "i2c" && $0.severity == .problem })
        XCTAssertTrue(checks.contains { $0.id == "led" && $0.severity == .problem })
        XCTAssertEqual(checks.first { $0.id == "gauge" }?.severity, .note)
        XCTAssertEqual(checks.first { $0.id == "battery" }?.severity, .note)
    }

    func testParsesPreStampActiveLine() {
        let line = "[status] SOTE-F9B86B state=ACTIVE id=F9B86B boot=95 seq=11 identity=empty(v1) hr=off bpm=255 scanning=1"
        let status = StatusParser.parse(capture: line + "\n")
        XCTAssertNil(status?.build)
        XCTAssertEqual(status?.state, "ACTIVE")
        XCTAssertEqual(status?.bpm, 255)
        XCTAssertFalse(status!.reportsLog)
        let checks = SystemCheck.evaluate(status: status!)
        XCTAssertEqual(checks.first { $0.id == "heart" }?.severity, .problem)
        XCTAssertEqual(VersionCompare.relation(CompareFacts(bandSHA: nil, folderSHA: "5ad8f7d")), .bandHasNoStamp)
    }

    func testStatusSurvivesAStrayByte() {
        // The old reader decoded strictly; one invalid byte at boot made the
        // whole capture an empty string.
        var bytes = Data([0xFF, 0xFE])
        bytes.append(Data("[status] SOTE-1 state=STANDBY identity=empty(v1)\r\n".utf8))
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertEqual(StatusParser.parse(capture: text)?.state, "STANDBY")
        XCTAssertTrue(SerialCommand.status.isComplete(text))
        XCTAssertTrue(SerialCommand.status.isComplete("[status] SOTE-1 state=STANDBY\r\n"), "println ends in CRLF")
        XCTAssertTrue(SerialCommand.status.isComplete("[status] SOTE-1 state=STANDBY\n"))
        XCTAssertFalse(SerialCommand.status.isComplete("[status] SOTE-1 state=STAND"))
        XCTAssertTrue(SerialCommand.dump.isComplete("[battlog] ---- dump end ----\r\n"))
    }

    func testEstimateBatteryAndStandbyHeartAreNotFaults() {
        let line = "[status] SOTE-1 state=STANDBY identity=empty(v1) hr=off bpm=0 hr_mode=inactive battery=41%(saadc) battery_wire=0xA9 max17048=unavailable failures=3 vddh=3900mV vdd=3300mV scanning=1 led=held-low feedback=active-buzzer-dc output=off dcdc=0/0 usb=present"
        let status = StatusParser.parse(capture: line + "\n")
        XCTAssertEqual(status?.batteryPercent, 41)
        XCTAssertEqual(status?.batterySource, .estimate)
        XCTAssertEqual(status?.gaugeFailures, 3)
        let checks = SystemCheck.evaluate(status: status!)
        XCTAssertFalse(checks.contains { $0.severity == .problem })
        XCTAssertEqual(checks.first { $0.id == "heart" }?.severity, .ok)
        XCTAssertEqual(checks.first { $0.id == "vddh" }?.severity, .ok)
    }

    func testVersionRelations() {
        XCTAssertEqual(VersionCompare.relation(CompareFacts(bandSHA: "aaaaaaa", folderSHA: "aaaaaaa")), .same)
        XCTAssertEqual(VersionCompare.relation(CompareFacts(bandSHA: "aaaaaaa", folderSHA: "aaaaaaa", folderDirty: true)), .uncommittedChanges)
        XCTAssertEqual(VersionCompare.relation(CompareFacts(bandSHA: "aaaaaaa", bandDirty: true, folderSHA: "aaaaaaa")), .bandDirty)
        XCTAssertEqual(
            VersionCompare.relation(CompareFacts(bandSHA: "1111111", folderSHA: "2222222", bandIsAncestor: true, commitsAhead: 4)),
            .newer(commitsAhead: 4)
        )
        XCTAssertEqual(
            VersionCompare.relation(CompareFacts(bandSHA: "2222222", folderSHA: "1111111", folderIsAncestor: true, commitsBehind: 2)),
            .older(commitsBehind: 2)
        )
        XCTAssertEqual(
            VersionCompare.relation(CompareFacts(bandSHA: "1111111", folderSHA: "2222222", bandIsAncestor: false, folderIsAncestor: false)),
            .diverged
        )
        XCTAssertTrue(VersionCompare.isNewer(.bandHasNoStamp))
        XCTAssertTrue(VersionCompare.sentence(.newer(commitsAhead: 1)).contains("newer"))
    }

    // MARK: Commands the band must never receive

    func testSerialCommandSafety() {
        XCTAssertEqual(SerialCommand.allowedRawValues, ["?", "d", "s", "t"])
        XCTAssertTrue(SerialCommand.allowedRawValues.isDisjoint(with: SerialCommand.forbiddenRawValues))
        for forbidden in ["w", "o", "i", "b", "x"] {
            XCTAssertNil(SerialCommand(rawValue: forbidden), "\(forbidden) must not be sendable")
        }
        XCTAssertEqual(LinkSpeed.status, speed_t(B115200))
        XCTAssertEqual(LinkSpeed.bootloaderTouch, speed_t(B1200))
    }

    func testDFUCommandIsTheSafeOne() {
        let args = DFU.arguments(python: "/py", nrfutil: "/nrf", port: "/dev/cu.usbmodem101", zip: "/tmp/firmware.zip")
        XCTAssertTrue(DFU.isSafe(args))
        XCTAssertTrue(args.contains("--singlebank"))
        XCTAssertFalse(args.contains("--touch"))
        var touched = args
        touched.insert("--touch", at: 9)
        XCTAssertFalse(DFU.isSafe(touched))
        XCTAssertFalse(DFU.isSafe(args.filter { $0 != "--singlebank" }))
        var genpkg = args
        genpkg[3] = "genpkg"
        XCTAssertFalse(DFU.isSafe(genpkg))
        XCTAssertTrue(DFU.programmed("####\nActivating new firmware\nDevice programmed.\n", status: 0))
        XCTAssertFalse(DFU.programmed("Device programmed.", status: 1))
        XCTAssertFalse(DFU.programmed("Failed to upgrade target.", status: 0))
    }

    // MARK: Writes only ever go to this band's bootloader

    func testBootloaderPortRequiresSameSerialBootloaderAndIOKitPairing() {
        func board(_ serial: String, _ product: Int, _ mode: BoardMode, verified: Bool = true, port: String = "/dev/cu.usbmodem101") -> USBBoard {
            USBBoard(id: serial, usbSerial: serial, vendor: 0x239A, product: product,
                     productName: mode == .bootloader ? "nice!nano" : "Feather nRF52840 Express",
                     port: port, mode: mode, location: 1, portVerified: verified)
        }
        XCTAssertEqual(BootloaderPort.verified(serial: "AAAA", in: [board("AAAA", 0x00B3, .bootloader)]), "/dev/cu.usbmodem101")
        // The application must never receive DFU frames.
        XCTAssertNil(BootloaderPort.verified(serial: "AAAA", in: [board("AAAA", 0x8029, .application)]))
        // Another band in its bootloader is not this band.
        XCTAssertNil(BootloaderPort.verified(serial: "AAAA", in: [board("BBBB", 0x00B3, .bootloader)]))
        // A port paired by elimination is not trusted.
        XCTAssertNil(BootloaderPort.verified(serial: "AAAA", in: [board("AAAA", 0x00B3, .bootloader, verified: false)]))
        XCTAssertNil(BootloaderPort.verified(serial: "AAAA", in: [board("AAAA", 0x00B3, .bootloader, port: "/dev/cu.Bluetooth")]))
    }

    func testUSBCombinePairsSerialAndMarksGuessesUnverified() {
        let device = PortInfo(path: "", vendor: 0x239A, product: 0x8029, serial: "AAAA", productName: "Feather nRF52840 Express", location: 1)
        let port = PortInfo(path: "/dev/cu.usbmodem101", vendor: 0x239A, product: 0x8029, serial: "AAAA", productName: "Feather nRF52840 Express", location: 1)
        let boards = USBListing.combine(ports: [port], devices: [device])
        XCTAssertEqual(boards.count, 1)
        XCTAssertEqual(boards[0].port, "/dev/cu.usbmodem101")
        XCTAssertEqual(boards[0].mode, .application)
        XCTAssertTrue(boards[0].portVerified)

        let boot = PortInfo(path: "/dev/cu.usbmodem101", vendor: 0x239A, product: 0x00B3, serial: "AAAA", productName: "nice!nano", location: 1)
        let booted = USBListing.combine(ports: [boot], devices: [])
        XCTAssertEqual(booted.first?.mode, .bootloader)
        XCTAssertEqual(BootloaderPort.verified(serial: "AAAA", in: booted), "/dev/cu.usbmodem101")

        let other = PortInfo(path: "/dev/cu.usbmodem1101", vendor: 0x239A, product: 0x8029, serial: "BBBB", productName: "Feather nRF52840 Express", location: 2)
        let two = USBListing.combine(ports: [port, other], devices: [device])
        XCTAssertEqual(two.count, 2)
        XCTAssertEqual(two.first { $0.usbSerial == "BBBB" }?.port, "/dev/cu.usbmodem1101")

        // A port with no serial in its ancestry is paired by elimination.
        let anonymousPort = PortInfo(path: "/dev/cu.usbmodem201", vendor: nil, product: nil, serial: nil, productName: nil, location: nil)
        let guessed = USBListing.combine(ports: [anonymousPort], devices: [device])
        XCTAssertEqual(guessed.first?.port, "/dev/cu.usbmodem201")
        XCTAssertEqual(guessed.first?.portVerified, false)
    }

    // MARK: Package integrity

    func testChecksumsMatchKnownValues() {
        let check = Array("123456789".utf8)
        XCTAssertEqual(Checksum.crc16(check), 0x29B1)
        XCTAssertEqual(Checksum.crc32(check), 0xCBF4_3926)
    }

    func testRealFirmwarePackageIfPresent() throws {
        let dir = "/Users/cherry/Desktop/Agentic/Soteria/01_Band_nRF52/.pio/build/band_nrf52_active_buzzer/"
        guard FileManager.default.fileExists(atPath: dir + "firmware.zip"),
              FileManager.default.fileExists(atPath: dir + "firmware.hex") else { return }
        let envs = ["band_nrf52", "band_nrf52_piezo", "band_nrf52_piezo_1250_eval", "band_nrf52_active_buzzer", "band_nrf52_active_buzzer_wake20"]
        let package = try PackageVerifier.verify(zipPath: dir + "firmware.zip", hexPath: dir + "firmware.hex", environments: envs, expectedSHA: "5ad8f7d")
        XCTAssertEqual(package.stamp, "5ad8f7d")
        XCTAssertEqual(package.env, "band_nrf52_active_buzzer")
        XCTAssertEqual(package.exclusiveEnd, 0x4C8C8)
        XCTAssertEqual(package.crc16, 0xFC3B)
        XCTAssertEqual(package.deviceType, 0x0052)
        XCTAssertEqual(package.softDevices, [0x00B6])
        XCTAssertTrue(package.hexChecked)
        XCTAssertEqual(package.frames, 309)
        XCTAssertLessThanOrEqual(package.exclusiveEnd, USBIdentity.filesystemStart)
    }

    func testPackageVerifierAcceptsAGoodPackageAndRejectsTampering() throws {
        let good = SyntheticPackage()
        let ok = try PackageVerifier.verify(zipPath: try good.write(), hexPath: nil, environments: ["band_nrf52_active_buzzer"], expectedSHA: nil)
        XCTAssertEqual(ok.stamp, "abc1234")
        XCTAssertEqual(ok.env, "band_nrf52_active_buzzer")
        XCTAssertFalse(ok.hexChecked)

        var stored = SyntheticPackage()
        stored.compress = false
        XCTAssertNoThrow(try PackageVerifier.verify(zipPath: try stored.write(), hexPath: nil, environments: [], expectedSHA: nil))

        var wrongCRC = SyntheticPackage()
        wrongCRC.crcOverride = 0x1234
        assertRefused(wrongCRC, contains: "CRC")

        var bootloader = SyntheticPackage()
        bootloader.extraManifestKey = "bootloader"
        assertRefused(bootloader, contains: "bootloader")

        var softdevice = SyntheticPackage()
        softdevice.softDevice = 0x0101
        assertRefused(softdevice, contains: "SoftDevice")

        var device = SyntheticPackage()
        device.deviceType = 0x0041
        assertRefused(device, contains: "device type")

        var tooBig = SyntheticPackage()
        tooBig.size = USBIdentity.filesystemStart - USBIdentity.applicationStart + 4
        assertRefused(tooBig, contains: "stored-data region")

        var badStack = SyntheticPackage()
        badStack.stack = 0x0000_1000
        assertRefused(badStack, contains: "stack pointer")

        var badReset = SyntheticPackage()
        badReset.reset = 0x0000_1001
        assertRefused(badReset, contains: "reset handler")

        // firmware.hex from another build must stop the flash.
        let package = SyntheticPackage()
        let zip = try package.write()
        let hexURL = URL(fileURLWithPath: zip).deletingLastPathComponent().appendingPathComponent("firmware.hex")
        try package.hex(changingByteAt: 64).write(to: hexURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try PackageVerifier.verify(zipPath: zip, hexPath: hexURL.path, environments: [], expectedSHA: nil)) { error in
            XCTAssertTrue(describe(error).contains("different code"), describe(error))
        }
        try package.hex().write(to: hexURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(try PackageVerifier.verify(zipPath: zip, hexPath: hexURL.path, environments: [], expectedSHA: nil).hexChecked)
    }

    func testDamagedZipIsRefused() throws {
        let zip = try SyntheticPackage().write()
        var bytes = try Data(contentsOf: URL(fileURLWithPath: zip))
        // Flip a byte inside the first entry's data. The zip CRC-32 catches it.
        bytes[60] ^= 0xFF
        try bytes.write(to: URL(fileURLWithPath: zip))
        XCTAssertThrowsError(try PackageVerifier.verify(zipPath: zip, hexPath: nil, environments: [], expectedSHA: nil))
    }

    func testStagedCopyIsWhatGetsVerified() throws {
        let zip = try SyntheticPackage().write()
        let staged = try PackageVerifier.stageAndVerify(zipPath: zip, hexPath: nil, environments: [], expectedSHA: nil)
        XCTAssertNotEqual(staged.path, zip)
        XCTAssertTrue(staged.path.hasPrefix(ToolPaths.supportDirectory.path))
        let original = try Data(contentsOf: URL(fileURLWithPath: zip))
        XCTAssertEqual(Checksum.sha256(original), staged.sha256)
        let attributes = try FileManager.default.attributesOfItem(atPath: staged.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o444)
    }

    func testHexParsing() {
        let record = intel(address: 0x6000, type: 0x00, data: [0x00, 0x01, 0x02, 0x03])
        let segment = intel(address: 0x0000, type: 0x02, data: [0x20, 0x00])
        let parsed = ImageInspect.parseHex(segment + "\n" + record + "\n")
        XCTAssertFalse(parsed.corrupt)
        XCTAssertEqual(parsed.lowest, 0x26000)
        XCTAssertEqual(parsed.exclusiveEnd, 0x26004)
        XCTAssertTrue(ImageInspect.parseHex(":0400000001020304F1\n").corrupt)
        XCTAssertFalse(ImageInspect.overlapsFilesystem(exclusiveEnd: 0x4C8C8))
        XCTAssertTrue(ImageInspect.overlapsFilesystem(exclusiveEnd: 0xED001))
    }

    func testImageStampExtraction() {
        let strings = ["hello", "5ad8f7d", "band_nrf52_active_buzzer", "active-buzzer-dc"]
        let found = ImageInspect.stamp(in: strings, environments: ["band_nrf52_active_buzzer", "band_nrf52"], expectedSHA: nil)
        XCTAssertEqual(found.stamp, "5ad8f7d")
        XCTAssertEqual(found.env, "band_nrf52_active_buzzer")
        let ambiguous = ImageInspect.stamp(in: ["aaaaaaa", "bbbbbbb"], environments: [], expectedSHA: "bbbbbbb")
        XCTAssertEqual(ambiguous.stamp, "bbbbbbb")
        XCTAssertNil(ImageInspect.stamp(in: ["band_nrf52", "band_nrf52_piezo"], environments: ["band_nrf52", "band_nrf52_piezo"], expectedSHA: nil).env)
        let dirty = ImageInspect.cStrings(in: Data("xx\u{0}5ad8f7d-dirty\u{0}yy".utf8))
        XCTAssertTrue(dirty.contains("5ad8f7d-dirty"))
    }

    // MARK: Freshness

    func testSourceFreshnessUsesTheBuildRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf-fresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        let build = root.appendingPathComponent(".pio/build/env_a")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        let main = src.appendingPathComponent("main.cpp")
        let zip = build.appendingPathComponent("firmware.zip")
        try "int main() {}".write(to: main, atomically: true, encoding: .utf8)
        try "zip".write(to: zip, atomically: true, encoding: .utf8)
        let old = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: zip.path)
        let hash = Checksum.sha256(try Data(contentsOf: zip))
        XCTAssertTrue(SourceFreshness.isStale(zipPath: zip.path, sha256: hash, root: root.path, env: "env_a"))

        // SCons did not relink because the object code was identical. The
        // successful build is recorded, so the old zip date no longer counts.
        BuildRecord.save(root: root.path, env: "env_a")
        defer { UserDefaults.standard.removeObject(forKey: "build.\(root.path)|env_a") }
        XCTAssertFalse(SourceFreshness.isStale(zipPath: zip.path, sha256: hash, root: root.path, env: "env_a"))

        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: main.path)
        XCTAssertTrue(SourceFreshness.isStale(zipPath: zip.path, sha256: hash, root: root.path, env: "env_a"))
    }

    // MARK: Progress

    func testBuildProgressFollowsPlatformIO() {
        let tracker = BuildProgressTracker(expected: 3)
        var fractions: [Double] = []
        let lines = [
            "Processing band_nrf52_active_buzzer (platform: nordicnrf52)\n",
            "Scanning dependencies...\n",
            "[build_stamp] BAND_BUILD_ID=5ad8f7d BAND_BUILD_ENV=band_nrf52_active_buzzer\n",
            "Compiling .pio/build/x/src/main.cpp.o\n",
            "Compiling .pio/build/x/src/HRM-Wire-",
            "timeout.cpp.o\nArchiving .pio/build/x/libFramework.a\n",
            "Linking .pio/build/x/firmware.elf\n",
            "Building .pio/build/x/firmware.hex\n",
            "Building .pio/build/x/firmware.zip\n",
            "========================= [SUCCESS] Took 3.97 seconds =========================\n"
        ]
        var details: [String] = []
        for line in lines {
            if let update = tracker.consume(line) {
                fractions.append(update.fraction)
                details.append(update.detail)
            }
        }
        XCTAssertEqual(fractions, fractions.sorted(), "progress must never go backwards")
        XCTAssertEqual(fractions.last, 1.0)
        XCTAssertTrue(details.contains { $0.hasPrefix("Compiling main.cpp") }, "\(details)")
        XCTAssertTrue(details.contains("Linking firmware.elf"))
        // The second Compiling line arrived split across two chunks.
        XCTAssertEqual(tracker.steps, 3)
    }

    func testBuildProgressOnTheRealLogIfPresent() throws {
        let path = "/private/tmp/claude-501/-Users-cherry/ba0f814e-6fa8-4975-9885-486322580696/scratchpad/build-full.log"
        guard let log = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let tracker = BuildProgressTracker(expected: 185)
        var last = 0.0
        for chunk in log.split(separator: "\n", omittingEmptySubsequences: false) {
            if let update = tracker.consume(chunk + "\n") {
                XCTAssertGreaterThanOrEqual(update.fraction, last)
                last = update.fraction
            }
        }
        XCTAssertEqual(last, 1.0)
        XCTAssertEqual(tracker.steps, 183)
    }

    func testDFUProgressCountsFrames() {
        let tracker = DFUOutputTracker(frames: 10)
        XCTAssertEqual(tracker.consume("Upgrading target on /dev/cu.usbmodem101 with DFU package x. Flow control is disabled, Single bank, Touch disabled\n"), [.preparing])
        XCTAssertFalse(tracker.startedTransfer)
        XCTAssertEqual(tracker.consume("#####"), [.writing(0.5)])
        XCTAssertTrue(tracker.startedTransfer)
        XCTAssertEqual(tracker.consume("#####\nActivating new firmware\n"), [.writing(1.0), .activating])
        XCTAssertEqual(tracker.consume("Device programmed.\n"), [])
    }

    // MARK: Subprocesses

    func testProcessRunnerStreamsCancelsAndTimesOut() {
        let plain = ProcessRunner.run(["/bin/echo", "hello"], timeout: 10)
        XCTAssertEqual(plain.status, 0)
        XCTAssertEqual(plain.output, "hello\n")

        let failing = ProcessRunner.run(["/bin/sh", "-c", "echo oops >&2; exit 3"], timeout: 10)
        XCTAssertEqual(failing.status, 3)
        XCTAssertTrue(failing.output.contains("oops"))

        let quiet = ProcessRunner.run(["/bin/sh", "-c", "echo oops >&2; echo fine"], timeout: 10, discardStderr: true)
        XCTAssertEqual(quiet.output, "fine\n")

        let lock = NSLock()
        var chunks: [String] = []
        let streamed = ProcessRunner.run(["/bin/sh", "-c", "printf a; sleep 0.4; printf b"], timeout: 10) { chunk in
            lock.lock()
            chunks.append(chunk)
            lock.unlock()
        }
        XCTAssertEqual(streamed.output, "ab")
        XCTAssertEqual(chunks, ["a", "b"], "output must arrive while the child runs, not at exit")

        let token = CancelToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { token.cancel() }
        let started = Date()
        let cancelled = ProcessRunner.run(["/bin/sh", "-c", "sleep 30 & sleep 30; wait"], timeout: 60, cancel: token)
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(started), 6, "a cancelled build must stop promptly, children included")

        let timed = ProcessRunner.run(["/bin/sleep", "30"], timeout: 0.4)
        XCTAssertTrue(timed.timedOut)
        XCTAssertEqual(timed.status, 124)

        let missing = ProcessRunner.run(["/nonexistent/tool"], timeout: 2)
        XCTAssertEqual(missing.status, 127)
    }

    // MARK: Validation

    func testValidationAndPreservation() {
        var status = BandStatus()
        status.build = "5ad8f7d"
        status.env = "band_nrf52_active_buzzer"
        status.state = "STANDBY"
        status.identity = "present"
        status.feedback = "active-buzzer-dc"
        let board = USBBoard(id: "ABC", usbSerial: "ABC", vendor: 0x239A, product: 0x8029, productName: "Feather", port: "/dev/cu.usbmodem101", mode: .application, location: nil)
        let before = StoredSnapshot(identity: "present", identityVersion: 1, logComplete: false, hadLogCommand: false, readBeforeFlash: true)
        let items = PostFlashValidation.items(
            usbSerial: "ABC", returned: board, status: status, expectedStamp: "5ad8f7d",
            expectedEnv: "band_nrf52_active_buzzer", imageEnd: 0x4C8C8, before: before, afterLog: nil, checks: []
        )
        XCTAssertFalse(items.contains { $0.proof.failed })
        XCTAssertTrue(PostFlashValidation.summary(items).contains("checked out"))

        // No post-flash status: old checks must not vouch for the new firmware.
        let stale = [Check(id: "x", title: "Old", detail: "", severity: .ok)]
        let missing = PostFlashValidation.items(
            usbSerial: "ABC", returned: board, status: nil, expectedStamp: "5ad8f7d",
            expectedEnv: "band_nrf52_active_buzzer", imageEnd: 0x4C8C8, before: before, afterLog: nil, checks: stale
        )
        XCTAssertNil(missing.first { $0.id == "health" })
        XCTAssertTrue(PostFlashValidation.summary(missing).contains("did not check out"))

        // A build without git stamps "unknown". That proves nothing.
        status.build = "unknown"
        let unknown = PostFlashValidation.items(
            usbSerial: "ABC", returned: board, status: status, expectedStamp: "unknown",
            expectedEnv: "band_nrf52_active_buzzer", imageEnd: 0x4C8C8, before: before, afterLog: nil, checks: []
        )
        if case .unproven = unknown.first(where: { $0.id == "stamp" })?.proof {} else {
            XCTFail("an unknown stamp must not pass")
        }

        var identityBefore = StoredSnapshot(identity: "present", identityVersion: 1, readBeforeFlash: true)
        var later = BandStatus()
        later.identity = "present"
        later.identityVersion = 2
        XCTAssertFalse(Preservation.identity(before: identityBefore, after: later).failed)
        later.identity = "empty"
        XCTAssertTrue(Preservation.identity(before: identityBefore, after: later).failed)
        identityBefore.readBeforeFlash = false
        if case .unproven = Preservation.identity(before: identityBefore, after: later) {} else {
            XCTFail("no pre-flash read cannot prove anything")
        }
    }

    func testLogPreservation() {
        let before = Battlog(samples: [
            BattlogParser.parseSample("0,4521,3332,255,S")!,
            BattlogParser.parseSample("10,4500,3330,50,A")!
        ], markers: [BattlogParser.parseMarker("B,222,1b2127e,10")], complete: true)
        var after = before
        after.samples.append(BattlogParser.parseSample("0,4400,3300,255,S")!)
        after.markers.append(BattlogParser.parseMarker("B,157,5ad8f7d,10"))
        XCTAssertTrue(BattlogParser.missing(before: before, after: after).isEmpty)
        after.samples.removeFirst()
        XCTAssertEqual(BattlogParser.missing(before: before, after: after).count, 1)

        var snapshot = StoredSnapshot(identity: "present", identityVersion: 1, sampleLines: before.samples.map(\.line), markerLines: before.markers.map(\.line), logComplete: true, hadLogCommand: true, readBeforeFlash: true)
        XCTAssertTrue(Preservation.log(before: snapshot, after: after).failed)
        snapshot.hadLogCommand = false
        if case .passed = Preservation.log(before: snapshot, after: nil) {} else {
            XCTFail("a firmware with no log should pass")
        }
    }

    // MARK: Folder scan

    func testCodebaseRecognition() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf-scan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "board = adafruit_feather_nrf52840\n[env:band_nrf52_active_buzzer]\n[env:band_nrf52]\ndefault_envs = band_nrf52_active_buzzer\n".write(to: root.appendingPathComponent("platformio.ini"), atomically: true, encoding: .utf8)
        try "Serial.printf(\"[status] %s\");\ncase 'd': batt_log_dump();\n#define ID_FILE \"/identity\"\n".write(to: root.appendingPathComponent("src/main.cpp"), atomically: true, encoding: .utf8)
        let report = CodebaseScan.scan(path: root.deletingLastPathComponent().appendingPathComponent("missing-\(UUID().uuidString)").path)
        XCTAssertFalse(report.recognized)
        let found = CodebaseScan.scan(path: root.path)
        XCTAssertTrue(found.recognized)
        XCTAssertEqual(found.defaultEnv, "band_nrf52_active_buzzer")
        let fromFile = CodebaseScan.scan(path: root.appendingPathComponent("src/main.cpp").path)
        XCTAssertTrue(fromFile.recognized)
        XCTAssertTrue(fromFile.root.hasSuffix(root.lastPathComponent))
        XCTAssertTrue(found.hasLogDump)
        XCTAssertTrue(found.hasIdentityStore)
        XCTAssertTrue(SystemCheck.drivesDevelopmentLED("band_nrf52"))
        XCTAssertFalse(SystemCheck.drivesDevelopmentLED("band_nrf52_active_buzzer"))
        XCTAssertEqual(SystemCheck.expectedFeedback(env: "band_nrf52_active_buzzer_wake20"), "active-buzzer-dc")
    }

    func testRecognizesTheThesisTreeIfPresent() {
        let root = "/Users/cherry/Documents/Filen/04_Design/01_Study/03_Classes/24_Bachelor_Thesis/02_Coding/REPO"
        guard FileManager.default.fileExists(atPath: root + "/01_Band_nRF52/platformio.ini") else { return }
        let fromRepo = CodebaseScan.scan(path: root)
        XCTAssertTrue(fromRepo.recognized)
        XCTAssertTrue(fromRepo.root.hasSuffix("01_Band_nRF52"))
        XCTAssertTrue(fromRepo.environments.contains("band_nrf52_active_buzzer"))
        XCTAssertEqual(fromRepo.defaultEnv, "band_nrf52_active_buzzer")
        XCTAssertNotNil(fromRepo.git)
    }

    func testBuildStampParse() {
        XCTAssertEqual(FirmwareBuild.stamp(in: "[build_stamp] BAND_BUILD_ID=5ad8f7d BAND_BUILD_ENV=band_nrf52_active_buzzer"), "5ad8f7d")
        XCTAssertEqual(FirmwareBuild.stamp(in: "BAND_BUILD_ID=5ad8f7d-dirty"), "5ad8f7d-dirty")
        XCTAssertEqual(FirmwareBuild.stamp(in: "BAND_BUILD_ID=unknown"), "unknown")
        XCTAssertNil(FirmwareBuild.stamp(in: "nothing here"))
    }

    func testErrorsReadAsSentences() {
        XCTAssertEqual(describe(BandToolError.message("The band disconnected.")), "The band disconnected.")
        XCTAssertEqual(describe(PackageProblem("Bad CRC.")), "Bad CRC.")
        XCTAssertEqual(BandToolError.message("x").localizedDescription, "x")
    }

    /// Read-only check against a connected band: IOKit listing plus one `?`.
    /// Skipped unless CODEFLASHER_LIVE_READ=1.
    func testLiveReadOnly() throws {
        guard ProcessInfo.processInfo.environment["CODEFLASHER_LIVE_READ"] == "1" else { return }
        let boards = USBListing.current()
        print("LIVE boards:", boards.map { "\($0.serialKey) \($0.mode) \($0.port ?? "-") verified=\($0.portVerified)" })
        guard let board = boards.first(where: { $0.mode == .application && $0.port != nil }) else { return }
        XCTAssertTrue(board.portVerified)
        XCTAssertNil(BootloaderPort.verified(serial: board.serialKey, in: boards), "an application port must never qualify for DFU")
        let started = Date()
        let capture = try SerialLink.readStatus(port: board.port!)
        let elapsed = Date().timeIntervalSince(started)
        let status = StatusParser.parse(capture: capture)
        print("LIVE read in \(String(format: "%.2f", elapsed)) s:", status?.name ?? "-", status?.build ?? "-", status?.env ?? "-", status?.state ?? "-", status?.identity ?? "-")
        XCTAssertNotNil(status)
        XCTAssertLessThan(elapsed, 2.5, "a status read should end at the line ending, not at the timeout")
    }

    // MARK: Helpers

    private func assertRefused(_ package: SyntheticPackage, contains text: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            let zip = try package.write()
            XCTAssertThrowsError(try PackageVerifier.verify(zipPath: zip, hexPath: nil, environments: [], expectedSHA: nil), file: file, line: line) { error in
                XCTAssertTrue(describe(error).contains(text), "\(describe(error)) should mention \(text)", file: file, line: line)
            }
        } catch {
            XCTFail("could not build the test package: \(error)", file: file, line: line)
        }
    }

    private func intel(address: Int, type: UInt8, data: [UInt8]) -> String {
        var bytes = [UInt8(data.count), UInt8((address >> 8) & 0xFF), UInt8(address & 0xFF), type] + data
        let sum = bytes.reduce(0) { ($0 + Int($1)) & 0xFF }
        bytes.append(UInt8((0x100 - sum) & 0xFF))
        return ":" + bytes.map { String(format: "%02X", $0) }.joined()
    }
}

/// Builds nrfutil-style packages with /usr/bin/zip, so the verifier is tested
/// against a real zip writer, not against itself.
private struct SyntheticPackage {
    var size = 4096
    var stack: UInt32 = 0x2004_0000
    var reset: UInt32 = 0x0002_6101
    var deviceType: UInt16 = 0x0052
    var softDevice: UInt16 = 0x00B6
    var crcOverride: UInt16?
    var extraManifestKey: String?
    var compress = true

    var bin: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: size)
        for index in 8..<size { bytes[index] = UInt8(truncatingIfNeeded: index &* 31) }
        write32(&bytes, 0, stack)
        write32(&bytes, 4, reset)
        let tail = Array("\u{0}abc1234\u{0}band_nrf52_active_buzzer\u{0}".utf8)
        for (offset, byte) in tail.enumerated() where 64 + offset < size { bytes[64 + offset] = byte }
        return bytes
    }

    func write() throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-pkg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let image = bin
        let crc = crcOverride ?? Checksum.crc16(image)
        var dat: [UInt8] = []
        append16(&dat, deviceType)
        append16(&dat, 0xFFFF)
        dat += [0xFF, 0xFF, 0xFF, 0xFF]
        append16(&dat, 1)
        append16(&dat, softDevice)
        append16(&dat, crc)
        var manifest: [String: Any] = [
            "application": [
                "bin_file": "firmware.bin",
                "dat_file": "firmware.dat",
                "init_packet_data": ["firmware_crc16": Int(crc), "device_type": Int(deviceType), "softdevice_req": [Int(softDevice)]]
            ],
            "dfu_version": 0.5
        ]
        if let extraManifestKey {
            manifest[extraManifestKey] = ["bin_file": "bl.bin", "dat_file": "bl.dat"]
        }
        try Data(image).write(to: dir.appendingPathComponent("firmware.bin"))
        try Data(dat).write(to: dir.appendingPathComponent("firmware.dat"))
        try JSONSerialization.data(withJSONObject: ["manifest": manifest]).write(to: dir.appendingPathComponent("manifest.json"))
        let zip = dir.appendingPathComponent("firmware.zip").path
        let result = ProcessRunner.run(
            ["/usr/bin/zip", "-q", "-X", compress ? "-6" : "-0", "-j", zip,
             dir.appendingPathComponent("firmware.bin").path,
             dir.appendingPathComponent("manifest.json").path,
             dir.appendingPathComponent("firmware.dat").path],
            timeout: 20
        )
        guard result.status == 0 else { throw PackageProblem("zip failed: \(result.output)") }
        return zip
    }

    func hex(changingByteAt changed: Int? = nil) -> String {
        var image = bin
        if let changed { image[changed] ^= 0xFF }
        var lines = [record(0, 0x04, [0x00, 0x02])]
        var offset = 0
        while offset < image.count {
            let chunk = Array(image[offset..<min(offset + 16, image.count)])
            lines.append(record(0x6000 + offset, 0x00, chunk))
            offset += 16
        }
        lines.append(":00000001FF")
        return lines.joined(separator: "\n") + "\n"
    }

    private func record(_ address: Int, _ type: UInt8, _ data: [UInt8]) -> String {
        var bytes = [UInt8(data.count), UInt8((address >> 8) & 0xFF), UInt8(address & 0xFF), type] + data
        let sum = bytes.reduce(0) { ($0 + Int($1)) & 0xFF }
        bytes.append(UInt8((0x100 - sum) & 0xFF))
        return ":" + bytes.map { String(format: "%02X", $0) }.joined()
    }

    private func write32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    private func append16(_ bytes: inout [UInt8], _ value: UInt16) {
        bytes.append(UInt8(value & 0xFF))
        bytes.append(UInt8(value >> 8))
    }
}
