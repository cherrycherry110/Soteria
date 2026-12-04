import AppKit
import Foundation
import Observation

/// What the confirmation sheet was opened for. The flash uses exactly this
/// band, folder, and environment, even if the window changes underneath.
struct FlashRequest: Identifiable, Equatable {
    let id = UUID()
    let serial: String
    let env: String
    let root: String
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    // MARK: Devices
    var boards: [USBBoard] = []
    var selectedID: String?
    var bandNames: [String: String] = [:]
    var bandStates: [String: String] = [:]

    // MARK: The selected band
    var status: BandStatus?
    var checks: [Check] = []
    var log: Battlog?
    var readError: String?
    var updatedAt: Date?

    // MARK: Firmware folder
    var codebasePath: String?
    var report: CodebaseReport?
    var scanning = false
    var selectedEnv = "band_nrf52_active_buzzer"
    var allowLEDBuild = false
    var assessment: ImageAssessment?
    var assessing = false
    var relation: VersionRelation = .unknown
    var comparing = false
    var tools = ToolCheck.current()

    // MARK: Operation
    let progress = OperationProgress()
    var outcome: OperationOutcome?
    var activity: [ActivityLine] = []
    var flashRequest: FlashRequest?

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var knownModes: [String: BoardMode] = [:]
    @ObservationIgnored private var assessGeneration = 0
    @ObservationIgnored private var relationGeneration = 0
    @ObservationIgnored private var relationKey = ""
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var lastFolderRefresh = Date.distantPast
    @ObservationIgnored private var folderRefreshInFlight = false

    private enum Keys {
        static let codebase = "codebasePath"
        static let env = "envName"
    }

    init() {
        if let saved = UserDefaults.standard.string(forKey: Keys.codebase),
           FileManager.default.fileExists(atPath: saved) {
            codebasePath = saved
            scanFolder(saved)
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshDevices()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.appBecameActive() }
        }
    }

    var busy: Bool { progress.isRunning }

    var selected: USBBoard? {
        boards.first { $0.id == selectedID }
    }

    func displayName(_ board: USBBoard) -> String {
        if let name = bandNames[board.serialKey], !name.isEmpty { return name }
        return board.mode == .bootloader ? "Bootloader" : board.productName
    }

    // MARK: - Devices

    func refreshDevices() async {
        let found = await Background.run { USBListing.current() }
        if found != boards { boards = found }
        var cameUp: Set<String> = []
        var modes: [String: BoardMode] = [:]
        for board in found {
            modes[board.id] = board.mode
            if board.mode == .application && knownModes[board.id] != .application {
                cameUp.insert(board.id)
            }
        }
        knownModes = modes
        guard !busy else { return }
        if selectedID == nil || !found.contains(where: { $0.id == selectedID }) {
            let next = found.first?.id
            if next != selectedID { setSelection(next) }
        }
        guard let id = selectedID, cameUp.contains(id), selected?.port != nil else { return }
        await readSelected(quiet: true)
    }

    func select(_ id: String) {
        guard !busy, id != selectedID else { return }
        setSelection(id)
        if let board = selected, board.mode == .application, board.port != nil {
            Task { await readSelected(quiet: true) }
        }
    }

    private func setSelection(_ id: String?) {
        selectedID = id
        status = nil
        checks = []
        log = nil
        readError = nil
        updatedAt = nil
        relation = .unknown
        relationKey = ""
    }

    // MARK: - Serial actions

    func readSelected(quiet: Bool = false) async {
        guard !busy, let board = selected else { return }
        guard board.mode == .application, let port = board.port else {
            readError = board.mode == .bootloader
                ? "This band is in the bootloader. Status, battery, and stored data come back when the application runs."
                : "This band has no serial port yet."
            return
        }
        let serial = board.serialKey
        progress.begin(title: "Reading \(displayName(board))", steps: [("read", "Read status", 1)], quiet: quiet)
        progress.start("read", detail: "Asking the band for its status…")
        defer { progress.end() }
        do {
            let capture = try await Background.attempt { try SerialLink.readStatus(port: port) }
            if applyStatus(capture: capture, serial: serial) {
                if !quiet, let status {
                    note("Read \(status.name): \(status.build ?? "no stamp"), \(status.state ?? "no state").")
                }
            } else {
                let message = capture.isEmpty
                    ? "The band did not answer. Unplug it, plug it back in, and read again."
                    : "The band answered, but not with a status line."
                readError = message
                note(message, .warning)
            }
        } catch {
            readError = describe(error)
            note(describe(error), .failure)
        }
    }

    func standbySelected() async {
        guard !busy, let board = selected, board.mode == .application, let port = board.port else { return }
        let serial = board.serialKey
        progress.begin(title: "Standby", steps: [("standby", "Put the band in standby", 1)])
        progress.start("standby", detail: "Asking for standby…")
        defer { progress.end() }
        do {
            let reply = try await Background.attempt { try SerialLink.ensureStandby(port: port) }
            applyStatus(capture: reply.capture, serial: serial)
            if reply.changed {
                note("Standby confirmed. It was \(reply.previousState ?? "in another state"). Only the SOS latch was cleared. The wearer record was not touched.", .success)
            } else {
                note("Already in standby. Nothing was sent.")
            }
        } catch {
            readError = describe(error)
            note(describe(error), .failure)
        }
    }

    func pulseSelected() async {
        guard !busy, let board = selected, board.mode == .application, let port = board.port else { return }
        let serial = board.serialKey
        progress.begin(title: "Test buzzer", steps: [("pulse", "200 ms buzzer pulse", 1)])
        progress.start("pulse", detail: "Checking standby, then pulsing…")
        defer { progress.end() }
        do {
            let reply = try await Background.attempt { try SerialLink.whenStandby(port: port, .pulse, timeout: 0.5) }
            applyStatus(capture: reply.statusCapture, serial: serial)
            if reply.reply == nil {
                note("The band is \(reply.state ?? "in an unknown state"), not in standby. No pulse was sent.", .warning)
            } else {
                note("Sent a 200 ms test pulse. Listen for the buzzer.", .success)
            }
        } catch {
            note(describe(error), .failure)
        }
    }

    func loadLog() async {
        guard !busy, let board = selected, board.mode == .application, let port = board.port else { return }
        let serial = board.serialKey
        let label = displayName(board)
        progress.begin(title: "Endurance log", steps: [("log", "Read the endurance log", 1)])
        progress.start("log", detail: "Checking standby, then reading…")
        defer { progress.end() }
        do {
            let reply = try await Background.attempt {
                try SerialLink.whenStandby(port: port, .dump, timeout: 90, requires: { $0.reportsLog })
            }
            applyStatus(capture: reply.statusCapture, serial: serial)
            guard let dumped = reply.reply else {
                if reply.state != "STANDBY" {
                    note("The band is \(reply.state ?? "in an unknown state"), not in standby. The log was not read. A long read during SOS is the freeze case.", .warning)
                } else {
                    note("This firmware has no endurance log.")
                    log = Battlog()
                }
                return
            }
            let parsed = BattlogParser.parse(dumped)
            log = parsed
            let path = saveBackup(name: label, serial: serial, text: dumped, suffix: "log")
            if parsed.complete {
                note("Log: \(parsed.samples.count) samples, \(parsed.markers.count) boot markers. Saved to \(TextFormat.homeAbbreviated(path ?? "")).", .success)
            } else {
                note("The log read did not finish. Do not treat it as complete.", .warning)
            }
        } catch {
            note(describe(error), .failure)
        }
    }

    @discardableResult
    private func applyStatus(capture: String, serial: String) -> Bool {
        guard let parsed = StatusParser.parse(capture: capture) else { return false }
        status = parsed
        checks = SystemCheck.evaluate(status: parsed, warnings: StatusParser.warningLines(in: capture))
        readError = nil
        updatedAt = Date()
        if !parsed.name.isEmpty { bandNames[serial] = parsed.name }
        if let state = parsed.state { bandStates[serial] = state }
        recomputeRelation()
        return true
    }

    // MARK: - Firmware folder

    func chooseFolder() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        // Files must be selectable. A directory-only panel grays every file
        // out, and clicking a folder opens it instead of selecting it.
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true
        panel.prompt = "Select"
        panel.message = "Select the firmware folder, or any file inside it."
        panel.directoryURL = folderPanelStart()
        let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.canBecomeMain && $0.isVisible }
        if let window {
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                MainActor.assumeIsolated { self?.setFolder(url.path) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            setFolder(url.path)
        }
    }

    private func folderPanelStart() -> URL {
        let fm = FileManager.default
        if let codebasePath {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: codebasePath, isDirectory: &isDir) {
                let url = URL(fileURLWithPath: codebasePath)
                return isDir.boolValue ? url : url.deletingLastPathComponent()
            }
        }
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Desktop/Agentic/Soteria"),
            home.appendingPathComponent("Documents/Filen/04_Design/01_Study/03_Classes/24_Bachelor_Thesis/02_Coding/REPO"),
            home.appendingPathComponent("Desktop"),
            home
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) } ?? home
    }

    func setFolder(_ path: String) {
        guard !busy else { return }
        codebasePath = path
        UserDefaults.standard.set(path, forKey: Keys.codebase)
        report = nil
        assessment = nil
        relation = .unknown
        relationKey = ""
        outcome = nil
        scanFolder(path)
    }

    /// Git on a cloud-synced tree can take half a minute, so the scan runs in
    /// the background and the window keeps listing boards meanwhile.
    private func scanFolder(_ path: String) {
        scanning = true
        Task {
            let scanned = await Background.run { CodebaseScan.scan(path: path) }
            guard codebasePath == path else { return }
            scanning = false
            applyScan(scanned)
        }
    }

    private func applyScan(_ scanned: CodebaseReport) {
        report = scanned
        let saved = UserDefaults.standard.string(forKey: Keys.env) ?? selectedEnv
        selectedEnv = CodebaseScan.preferredEnv(saved: saved, report: scanned) ?? selectedEnv
        allowLEDBuild = false
        lastFolderRefresh = Date()
        reassess()
        recomputeRelation()
        if scanned.recognized {
            note("Firmware folder: \(TextFormat.homeAbbreviated(scanned.root))")
        } else {
            note(scanned.problems.joined(separator: " "), .warning)
        }
    }

    func chooseEnv(_ env: String) {
        guard !busy, env != selectedEnv else { return }
        selectedEnv = env
        UserDefaults.standard.set(env, forKey: Keys.env)
        allowLEDBuild = false
        reassess()
    }

    private func appBecameActive() {
        tools = ToolCheck.current()
        guard !busy, Date().timeIntervalSince(lastFolderRefresh) > 5 else { return }
        refreshFolderState()
    }

    /// Re-read git and the build folder in the background. Called when the
    /// window comes forward (you may have edited or built elsewhere) and when
    /// the flash sheet opens. Git on Filen can take half a minute, so only
    /// one refresh runs at a time.
    func refreshFolderState() {
        guard let report, report.recognized, !folderRefreshInFlight else { return }
        lastFolderRefresh = Date()
        folderRefreshInFlight = true
        let root = report.root
        assessing = true
        Task {
            let git = await Background.run { GitInspect.info(firmwareRoot: root) }
            folderRefreshInFlight = false
            lastFolderRefresh = Date()
            updateGit(git, root: root)
            reassess()
        }
    }

    private func updateGit(_ git: GitInfo?, root: String) {
        guard var current = report, current.root == root, current.git != git else { return }
        current.git = git
        report = current
        recomputeRelation()
    }

    func reassess() {
        guard let report, report.recognized else {
            assessment = nil
            assessing = false
            return
        }
        assessGeneration += 1
        let generation = assessGeneration
        let root = report.root
        let env = selectedEnv
        let envs = report.environments
        let predicted = predictedStamp
        assessing = true
        Task {
            let result = await Background.run {
                ImageAssessor.assess(root: root, env: env, environments: envs, predictedStamp: predicted)
            }
            guard generation == assessGeneration else { return }
            assessment = result
            assessing = false
        }
    }

    var predictedStamp: String? {
        guard let git = report?.git else { return nil }
        return git.dirty ? git.sha + "-dirty" : git.sha
    }

    private func recomputeRelation() {
        guard let report, let status else {
            relation = .unknown
            comparing = false
            relationKey = ""
            return
        }
        let key = "\(report.root)|\(report.git?.sha ?? "")|\(report.git?.dirty ?? false)|\(status.build ?? "")"
        guard key != relationKey else { return }
        relationKey = key
        relationGeneration += 1
        let generation = relationGeneration
        let build = status.build
        let git = report.git
        let root = report.root
        comparing = true
        Task {
            let facts = await Background.run { GitInspect.facts(bandBuild: build, folder: git, root: root) }
            guard generation == relationGeneration else { return }
            relation = VersionCompare.relation(facts)
            comparing = false
        }
    }

    var relationSentence: String {
        guard report != nil else { return "Choose a firmware folder to compare." }
        guard status != nil else {
            return selected?.mode == .bootloader
                ? "The band is in the bootloader, so its firmware version cannot be read."
                : "Read the band to compare versions."
        }
        if comparing { return "Comparing…" }
        return VersionCompare.sentence(relation)
    }

    // MARK: - Flash

    var flashBlockedReason: String? {
        guard let board = selected else { return "Connect a band." }
        guard board.port != nil else { return "This band has no serial port yet." }
        guard board.portVerified else {
            return "macOS has not tied this serial port to the band's USB serial number. Unplug the band and plug it back in."
        }
        guard let report else { return scanning ? "Reading the folder…" : "Choose a firmware folder." }
        guard report.recognized else { return "This folder is not band firmware." }
        if SystemCheck.drivesDevelopmentLED(selectedEnv) && !allowLEDBuild {
            return "This environment drives the development LED. Confirm that above before flashing it."
        }
        if let missing = tools.missingForFlash { return missing }
        if assessment?.needsBuild != false, tools.pio == nil {
            return "This folder needs a build, and PlatformIO is not installed."
        }
        return nil
    }

    /// Opens the review sheet at once. The sheet is advisory; the flash itself
    /// re-reads git and re-verifies the package before anything is written.
    func requestFlash() {
        guard !busy, flashBlockedReason == nil, let board = selected, let report else { return }
        outcome = nil
        flashRequest = FlashRequest(serial: board.serialKey, env: selectedEnv, root: report.root)
        if Date().timeIntervalSince(lastFolderRefresh) > 10 {
            refreshFolderState()
        }
    }

    func confirmFlash(_ request: FlashRequest) {
        flashRequest = nil
        Task { await runFlash(request) }
    }

    func cancelOperation() {
        progress.requestCancel()
    }

    private func runFlash(_ request: FlashRequest) async {
        guard !busy else {
            note("Another operation is running. The flash did not start.", .warning)
            return
        }
        guard let report, report.recognized, report.root == request.root, request.env == selectedEnv else {
            outcome = OperationOutcome(kind: .failure, title: "Nothing was written", message: "The folder or environment changed before the flash started.")
            return
        }
        if SystemCheck.drivesDevelopmentLED(request.env) && !allowLEDBuild { return }
        guard let python = tools.python, let nrfutil = tools.nrfutil else {
            outcome = OperationOutcome(kind: .failure, title: "Nothing was written", message: tools.missingForFlash ?? "The flasher is missing.")
            return
        }

        let serial = request.serial
        let env = request.env
        let root = request.root
        let envs = report.environments
        let label = bandNames[serial] ?? USBBoard.short(serial)
        let bandBuildBefore = status?.build

        progress.begin(title: "Flashing \(label)", steps: [
            ("prepare", "Check the firmware folder", 2),
            ("build", "Build \(env)", 25),
            ("verify", "Verify the firmware package", 3),
            ("read", "Read the band and confirm standby", 4),
            ("backup", "Back up the endurance log", 5),
            ("reset", "Restart into the bootloader", 7),
            ("write", "Write the new firmware", 38),
            ("restart", "Wait for the new firmware to start", 8),
            ("validate", "Check the band and its stored data", 8)
        ], cancellable: true)
        outcome = nil
        ProcessInfo.processInfo.disableSuddenTermination()
        ProcessInfo.processInfo.disableAutomaticTermination("Flashing a band")
        defer {
            ProcessInfo.processInfo.enableSuddenTermination()
            ProcessInfo.processInfo.enableAutomaticTermination("Flashing a band")
            progress.end()
        }
        let token = progress.token
        note("Flashing \(label) with \(env) from \(TextFormat.homeAbbreviated(root)).")

        // 1. Fresh look at the folder. The cached state may be minutes old.
        progress.start("prepare", detail: "Reading git and the build folder…")
        let git = await Background.run { GitInspect.info(firmwareRoot: root) }
        updateGit(git, root: root)
        let predicted = git.map { $0.dirty ? $0.sha + "-dirty" : $0.sha }
        var assessed = await Background.run {
            ImageAssessor.assess(root: root, env: env, environments: envs, predictedStamp: predicted)
        }
        assessment = assessed
        progress.finish("prepare", detail: assessed.needsBuild ? assessed.reason : "The built package matches this folder.")
        if token.isCancelled { return finishCancelled() }

        // 2. Build when the package is missing, stale, or for another commit.
        var builtStamp: String?
        if assessed.needsBuild {
            guard let pio = tools.pio else {
                return finishFailure("build", "PlatformIO is not installed, so the package cannot be built.", title: "Nothing was written")
            }
            progress.start("build", detail: "Starting PlatformIO…")
            do {
                builtStamp = try await build(env: env, root: root, pio: pio, token: token)
            } catch is BuildCancelled {
                return finishCancelled()
            } catch {
                return finishFailure("build", describe(error), title: "The build failed. Nothing was written.")
            }
            let afterBuild = builtStamp ?? predicted
            assessed = await Background.run {
                ImageAssessor.assess(root: root, env: env, environments: envs, predictedStamp: afterBuild)
            }
            assessment = assessed
            progress.finish("build", detail: "Built \(builtStamp ?? "without a commit stamp").")
        } else {
            progress.skip("build", detail: "Not needed. The package already matches this folder.")
        }
        if token.isCancelled { return finishCancelled() }

        // 3. Integrity. The staged, read-only copy is what gets written.
        progress.start("verify", detail: "Checking the package…")
        if let problem = assessed.problem {
            return finishFailure("verify", problem, title: "The package failed its integrity check. Nothing was written.")
        }
        let paths = ImageAssessor.paths(root: root, env: env)
        let expectedSHA = (builtStamp ?? predicted).map { String($0.prefix(7)) }
        let package: VerifiedPackage
        do {
            package = try await Background.attempt {
                try PackageVerifier.stageAndVerify(zipPath: paths.zip, hexPath: paths.hex, environments: envs, expectedSHA: expectedSHA)
            }
        } catch {
            return finishFailure("verify", describe(error), title: "The package failed its integrity check. Nothing was written.")
        }
        if let built = package.env, built != env {
            return finishFailure("verify", "The package was built for \(built), not \(env).", title: "Nothing was written")
        }
        if package.env == nil && report.hasBuildStamp {
            return finishFailure("verify", "The package does not name its environment, so it cannot be matched to \(env). Rebuild it.", title: "Nothing was written")
        }
        if let builtStamp, builtStamp != "unknown", package.stamp != builtStamp {
            return finishFailure("verify", "The build printed \(builtStamp), but the package carries \(package.stamp ?? "no stamp").", title: "Nothing was written")
        }
        let expectedStamp = builtStamp ?? package.stamp
        progress.finish("verify", detail: String(format: "Application only · CRC16 0x%04X · ends at %@", package.crc16, TextFormat.address(package.exclusiveEnd)))
        if token.isCancelled { return finishCancelled() }

        // 4. Find the same band by USB serial and read it.
        let live = await Background.run { USBListing.current() }
        if live != boards { boards = live }
        guard let board = live.first(where: { $0.serialKey == serial }), let port = board.port else {
            return finishFailure("read", "The band is no longer connected.", title: "Nothing was written")
        }
        guard board.portVerified else {
            return finishFailure("read", "macOS has not tied the serial port to this band's USB serial.", title: "Nothing was written")
        }

        var snapshot = StoredSnapshot()
        var backupPath: String?
        if board.mode == .application {
            progress.start("read", detail: "Reading the band…")
            do {
                let reply = try await Background.attempt { try SerialLink.ensureStandby(port: port) }
                guard let parsed = StatusParser.parse(capture: reply.capture), parsed.state == "STANDBY" else {
                    return finishFailure("read", "The band did not confirm standby.", title: "Nothing was written")
                }
                applyStatus(capture: reply.capture, serial: serial)
                if reply.changed {
                    note("\(label) was \(reply.previousState ?? "in another state"). It is now in standby, so it cannot come back in SOS on this USB port. Only the SOS latch was cleared.", .warning)
                }
                snapshot.readBeforeFlash = true
                snapshot.identity = parsed.identity
                snapshot.identityVersion = parsed.identityVersion
                snapshot.hadLogCommand = parsed.reportsLog
                progress.finish("read", detail: "\(parsed.build ?? "no stamp") · standby · wearer record \(parsed.identity ?? "not reported")")
            } catch {
                return finishFailure("read", describe(error), title: "Nothing was written")
            }
            if token.isCancelled { return finishCancelled() }

            if snapshot.hadLogCommand {
                progress.start("backup", detail: "Reading the endurance log…")
                do {
                    let gated = try await Background.attempt {
                        try SerialLink.whenStandby(port: port, .dump, timeout: 90, requires: { $0.reportsLog })
                    }
                    guard let dumped = gated.reply else {
                        return finishFailure("backup", "The band left standby before the log backup (now \(gated.state ?? "unknown")).", title: "Nothing was written")
                    }
                    let parsedLog = BattlogParser.parse(dumped)
                    log = parsedLog
                    snapshot.logComplete = parsedLog.complete
                    snapshot.sampleLines = parsedLog.samples.map(\.line)
                    snapshot.markerLines = parsedLog.markers.map(\.line)
                    backupPath = saveBackup(name: label, serial: serial, text: dumped, suffix: "pre-flash")
                    progress.finish("backup", detail: parsedLog.complete
                        ? "\(parsedLog.samples.count) samples and \(parsedLog.markers.count) boot markers saved."
                        : "The read did not finish. The write still stops before the log region.")
                } catch {
                    return finishFailure("backup", describe(error), title: "Nothing was written")
                }
            } else {
                progress.skip("backup", detail: "This firmware has no endurance log.")
            }
        } else {
            progress.skip("read", detail: "The band is in the bootloader, so it cannot be read first.")
            progress.skip("backup", detail: "The bootloader cannot read the log.")
            note("The band is already in the bootloader, so the wearer record and log could not be read first. The write still stops before them.", .warning)
        }
        if token.isCancelled { return finishCancelled() }

        // 5. Point of no return. No cancel, no quit, until the band is back.
        progress.cancellable = false
        progress.critical = true
        if board.mode == .application {
            progress.start("reset", detail: "Confirming standby one last time…")
            do {
                let last = try await Background.attempt { try SerialLink.ensureStandby(port: port) }
                if last.changed { note("Something had woken the band. It is back in standby.", .warning) }
            } catch {
                progress.critical = false
                return finishFailure("reset", describe(error), title: "Nothing was written")
            }
            progress.update("reset", fraction: 0.2, detail: "Restarting into the bootloader…")
        } else {
            progress.skip("reset", detail: "Already in the bootloader.")
        }

        let startMode = board.mode
        let zip = package.path
        let frames = package.frames
        let progressRef = progress
        let result = await Background.run {
            DFUSession.program(
                serial: serial, startMode: startMode, startPort: port, zip: zip, frames: frames,
                python: python, nrfutil: nrfutil
            ) { event in
                MainHop.send { AppModel.apply(event, to: progressRef) }
            }
        }

        if case .failure(let failure) = result {
            let now = await Background.run { USBListing.current() }
            if now != boards { boards = now }
            progress.critical = false
            let waiting = now.contains { $0.usbSerial == serial && $0.mode == .bootloader }
            var message = failure.message
            if failure.reachedBootloader {
                message += waiting
                    ? " The band is waiting in the bootloader. Its stored data sits above the application area, which the bootloader does not touch. Press Flash again to finish. It writes without another reset."
                    : " Double-tap the band's reset button to open the bootloader, then press Flash again. The stored data sits above the application area and was not touched."
            } else if waiting {
                message += " The band is in the bootloader with its old firmware intact. Press Flash again to write without another reset."
            }
            if !failure.output.isEmpty { message += "\n\n" + failure.output }
            let title = failure.reachedBootloader ? "The write did not finish" : "Nothing was written"
            finishFailure("write", message, title: title)
            recordHistory(serial: serial, label: label, env: env, from: bandBuildBefore, to: expectedStamp, package: package, result: title)
            return
        }
        progress.finish("write", detail: "The bootloader accepted the image.")
        note("The bootloader accepted the image.")

        // 6. Wait for the same band to come back as the application.
        progress.start("restart", detail: "Waiting for \(label) to start the new firmware…")
        let returned = await waitForApplication(serial: serial, timeout: 30)
        progress.critical = false
        guard let returned, let appPort = returned.port else {
            progress.fail("restart", detail: "The band did not come back within 30 s.")
            let items = PostFlashValidation.items(
                usbSerial: serial, returned: nil, status: nil, expectedStamp: expectedStamp, expectedEnv: env,
                imageEnd: package.exclusiveEnd, before: snapshot, afterLog: nil, checks: [], package: package
            )
            outcome = OperationOutcome(kind: .failure, title: "The band did not come back", message: "The bootloader accepted the image, but the application did not reappear within 30 s. Unplug the band, plug it back in, and read it. If it still does not appear, the new firmware may not start: double-tap the band's reset button to open the bootloader, then flash a build you know works. The bootloader and the stored data are not touched by a write.", items: items, backup: backupPath)
            note("The band did not come back after the write.", .failure)
            recordHistory(serial: serial, label: label, env: env, from: bandBuildBefore, to: expectedStamp, package: package, result: "did not come back")
            return
        }
        progress.finish("restart", detail: "Back on \(appPort).")

        // 7. Validate with a fresh read. Nothing from before the flash vouches for it.
        progress.start("validate", detail: "Reading the new firmware's status…")
        try? await Task.sleep(for: .milliseconds(800))
        var parsed: BandStatus?
        var capture = ""
        for _ in 0..<4 {
            capture = (try? await Background.attempt { try SerialLink.readStatus(port: appPort) }) ?? ""
            parsed = StatusParser.parse(capture: capture)
            if parsed != nil { break }
            try? await Task.sleep(for: .milliseconds(700))
        }
        var restoredStandby = false
        if let current = parsed, current.state == "ACTIVE" || current.state == "INJECT" {
            progress.update("validate", fraction: 0.3, detail: "The band came back in \(current.state ?? "SOS"). Setting standby…")
            if let reply = try? await Background.attempt({ try SerialLink.ensureStandby(port: appPort) }),
               let confirmed = StatusParser.parse(capture: reply.capture) {
                parsed = confirmed
                capture = reply.capture
                restoredStandby = true
                note("The band came back in \(current.state ?? "SOS") and was put in standby.", .warning)
            }
        }
        var postChecks: [Check] = []
        if parsed != nil {
            applyStatus(capture: capture, serial: serial)
            postChecks = checks
        }
        var afterLog: Battlog?
        if snapshot.hadLogCommand && snapshot.logComplete && parsed?.state == "STANDBY" {
            progress.update("validate", fraction: 0.5, detail: "Comparing the endurance log with the backup…")
            if let gated = try? await Background.attempt({
                try SerialLink.whenStandby(port: appPort, .dump, timeout: 90, requires: { $0.reportsLog })
            }), let dumped = gated.reply {
                afterLog = BattlogParser.parse(dumped)
                log = afterLog
                _ = saveBackup(name: label, serial: serial, text: dumped, suffix: "post-flash")
            }
        }
        let items = PostFlashValidation.items(
            usbSerial: serial, returned: returned, status: parsed, expectedStamp: expectedStamp, expectedEnv: env,
            imageEnd: package.exclusiveEnd, before: snapshot, afterLog: afterLog, checks: postChecks,
            package: package, restoredStandby: restoredStandby
        )
        let summary = PostFlashValidation.summary(items)
        let failed = items.contains { $0.proof.failed }
        let unproven = items.contains { if case .unproven = $0.proof { return true }; return false }
        if failed {
            progress.fail("validate", detail: summary)
        } else {
            progress.finish("validate", detail: summary)
        }
        outcome = OperationOutcome(
            kind: failed ? .failure : (unproven ? .warning : .success),
            title: summary,
            message: "\(label) now runs \(parsed?.build ?? "an unconfirmed build") (\(parsed?.env ?? env)).",
            items: items,
            backup: backupPath
        )
        note(summary, failed ? .failure : .success)
        recordHistory(serial: serial, label: label, env: env, from: bandBuildBefore, to: parsed?.build, package: package, result: summary)
    }

    private static func apply(_ event: DFUEvent, to progress: OperationProgress) {
        switch event {
        case .resetting:
            progress.update("reset", fraction: 0.35, detail: "Restarting into the bootloader…")
        case .waitingForBootloader:
            progress.update("reset", fraction: 0.6, detail: "Waiting for the bootloader to appear…")
        case .bootloaderReady(let port):
            if progress.steps.first(where: { $0.id == "reset" })?.state == .running {
                progress.finish("reset", detail: "Bootloader on \(port), same USB serial.")
            }
            progress.start("write", detail: "Opening the bootloader…")
        case .preparing:
            progress.update("write", fraction: 0.03, detail: "The bootloader is preparing the application area…")
        case .writing(let value):
            progress.update("write", fraction: 0.06 + 0.9 * value, detail: "Writing \(Int(value * 100))%")
        case .activating:
            progress.update("write", fraction: 0.97, detail: "Activating the new firmware…")
        case .retrying(let text):
            progress.update("write", detail: text)
        }
    }

    private func finishFailure(_ step: String?, _ detail: String, title: String) {
        progress.fail(step, detail: detail)
        outcome = OperationOutcome(kind: .failure, title: title, message: detail)
        note("\(title). \(detail)", .failure)
    }

    private func finishCancelled() {
        progress.fail(nil, detail: "Cancelled.")
        outcome = OperationOutcome(kind: .cancelled, title: "Cancelled. Nothing was written.", message: "The band was not restarted, and its firmware is unchanged.")
        note("Cancelled before anything was written.", .warning)
    }

    private func waitForApplication(serial: String, timeout: TimeInterval) async -> USBBoard? {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            let found = await Background.run { USBListing.current() }
            if found != boards { boards = found }
            if let board = found.first(where: { $0.usbSerial == serial && $0.mode == .application && $0.port != nil }) {
                selectedID = board.id
                return board
            }
            progress.update("restart", fraction: min(0.9, Date().timeIntervalSince(start) / 8))
            try? await Task.sleep(for: .milliseconds(300))
        }
        return nil
    }

    // MARK: - Build only

    func buildSelected() async {
        guard !busy, let report, report.recognized else { return }
        guard let pio = tools.pio else {
            outcome = OperationOutcome(kind: .failure, title: "Cannot build", message: "PlatformIO is not installed at ~/.platformio/penv/bin/pio.")
            return
        }
        let env = selectedEnv
        let root = report.root
        let envs = report.environments
        progress.begin(title: "Building \(env)", steps: [
            ("build", "Build \(env)", 85),
            ("verify", "Verify the package", 15)
        ], cancellable: true)
        outcome = nil
        defer { progress.end() }
        let token = progress.token
        progress.start("build", detail: "Starting PlatformIO…")
        let stamp: String?
        do {
            stamp = try await build(env: env, root: root, pio: pio, token: token)
        } catch is BuildCancelled {
            progress.fail("build", detail: "Cancelled.")
            outcome = OperationOutcome(kind: .cancelled, title: "Build cancelled", message: "No band was touched.")
            return
        } catch {
            progress.fail("build", detail: describe(error))
            outcome = OperationOutcome(kind: .failure, title: "The build failed", message: describe(error))
            note("The build failed.", .failure)
            return
        }
        progress.finish("build", detail: "Stamp \(stamp ?? "none").")
        progress.start("verify", detail: "Checking the package…")
        let git = await Background.run { GitInspect.info(firmwareRoot: root) }
        updateGit(git, root: root)
        let predicted = stamp ?? predictedStamp
        let result = await Background.run {
            ImageAssessor.assess(root: root, env: env, environments: envs, predictedStamp: predicted)
        }
        if env == selectedEnv { assessment = result }
        if let problem = result.problem {
            progress.fail("verify", detail: problem)
            outcome = OperationOutcome(kind: .failure, title: "The build output failed its integrity check", message: problem)
            note(problem, .failure)
            return
        }
        let end = result.package.map { TextFormat.address($0.exclusiveEnd) } ?? "?"
        progress.finish("verify", detail: "Ends at \(end).")
        outcome = OperationOutcome(
            kind: .success,
            title: "Build finished",
            message: "\(env) \(stamp ?? "unstamped") built and verified. It ends at \(end), before the stored-data region. No band was touched."
        )
        note("Built \(env) \(stamp ?? "unstamped").", .success)
    }

    private func build(env: String, root: String, pio: String, token: CancelToken) async throws -> String? {
        let expected = await Background.run { BuildProgressTracker.estimate(root: root, env: env) }
        let clean = expected >= 20
        let tracker = BuildProgressTracker(expected: expected)
        let progressRef = progress
        let result = await Background.run {
            ProcessRunner.run(
                [pio, "run", "-d", root, "-e", env],
                environment: [
                    "CI": "1",
                    "PLATFORMIO_SETTING_ENABLE_TELEMETRY": "false",
                    "PLATFORMIO_DISABLE_PROGRESSBAR": "true"
                ],
                timeout: 20 * 60,
                cancel: token
            ) { chunk in
                if let update = tracker.consume(chunk) {
                    MainHop.send { progressRef.update("build", fraction: update.fraction, detail: update.detail) }
                }
            }
        }
        let logURL = ToolPaths.supportDirectory.appendingPathComponent("last-build.log")
        try? result.data.write(to: logURL)
        if result.cancelled { throw BuildCancelled() }
        guard result.status == 0 else {
            throw BandToolError.message("PlatformIO stopped with an error.\n\(FirmwareBuild.failedTail(result.output))\nFull log: \(logURL.path)")
        }
        if clean { UserDefaults.standard.set(tracker.steps, forKey: "cleanBuildSteps") }
        await Background.run { BuildRecord.save(root: root, env: env) }
        return FirmwareBuild.stamp(in: result.output)
    }

    // MARK: - Records

    private func saveBackup(name: String, serial: String, text: String, suffix: String) -> String? {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = ToolPaths.backupDirectory.appendingPathComponent("\(name)_\(serial)_\(stamp)_\(suffix).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url.path
        } catch {
            note("Could not save the log copy: \(error.localizedDescription)", .warning)
            return nil
        }
    }

    private func recordHistory(serial: String, label: String, env: String, from: String?, to: String?, package: VerifiedPackage?, result: String) {
        let fields: [(String, String)] = [
            ("band", label), ("usb", serial), ("env", env),
            ("from", from ?? "?"), ("to", to ?? "?"),
            ("sha256", package?.sha256 ?? "-"), ("result", result)
        ]
        DispatchQueue.global(qos: .utility).async { FlashHistory.append(fields) }
    }

    func note(_ text: String, _ kind: ActivityLine.Kind = .info) {
        activity.append(ActivityLine(text: text, kind: kind))
        if activity.count > 300 { activity.removeFirst(activity.count - 300) }
    }

    func revealSupportFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([ToolPaths.backupDirectory])
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: - Quit

    func terminationReply() -> NSApplication.TerminateReply {
        guard busy else { return .terminateNow }
        if progress.critical {
            let alert = NSAlert()
            alert.messageText = "A band is being flashed"
            alert.informativeText = "Quitting now could leave it in the bootloader without firmware. Wait until the progress bar finishes."
            alert.addButton(withTitle: "Keep Flashing")
            alert.runModal()
            return .terminateCancel
        }
        guard progress.cancellable else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop and quit?"
        alert.informativeText = "\(progress.title) is still running. Nothing has been written to a band yet."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Stop and Quit")
        if alert.runModal() == .alertSecondButtonReturn {
            progress.requestCancel()
            ChildRegistry.terminateAll()
            return .terminateNow
        }
        return .terminateCancel
    }
}
