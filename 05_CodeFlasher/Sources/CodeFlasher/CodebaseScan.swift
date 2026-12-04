import Foundation

enum CodebaseScan {
    /// The open panel may hand back the firmware folder, the repo that
    /// contains it, or a file inside it. Walk up from a file, and also
    /// accept a child named 01_Band_nRF52.
    static func locateRoot(selected path: String) -> String? {
        let fm = FileManager.default
        var start = URL(fileURLWithPath: path).standardizedFileURL
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: start.path, isDirectory: &isDir), !isDir.boolValue {
            start.deleteLastPathComponent()
        }
        var current = start
        for _ in 0..<8 {
            if looksLikeRoot(current.path) { return current.path }
            let nested = current.appendingPathComponent("01_Band_nRF52")
            if looksLikeRoot(nested.path) { return nested.path }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        if let children = try? fm.contentsOfDirectory(at: start, includingPropertiesForKeys: [.isDirectoryKey]) {
            for child in children where looksLikeRoot(child.path) {
                return child.path
            }
        }
        return nil
    }

    static func looksLikeRoot(_ path: String) -> Bool {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let ini = root.appendingPathComponent("platformio.ini")
        let main = root.appendingPathComponent("src/main.cpp")
        return FileManager.default.fileExists(atPath: ini.path)
            && FileManager.default.fileExists(atPath: main.path)
    }

    static func scan(path: String) -> CodebaseReport {
        guard let root = locateRoot(selected: path) else {
            return CodebaseReport(
                root: path,
                recognized: false,
                problems: ["No platformio.ini and src/main.cpp were found here, in a child folder, or in 01_Band_nRF52."],
                notes: [],
                environments: [],
                defaultEnv: nil,
                hasStatusCommand: false,
                hasLogDump: false,
                hasBuildStamp: false,
                hasIdentityStore: false,
                git: nil
            )
        }
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let iniText = (try? String(contentsOf: rootURL.appendingPathComponent("platformio.ini"), encoding: .utf8)) ?? ""
        let mainText = (try? String(contentsOf: rootURL.appendingPathComponent("src/main.cpp"), encoding: .utf8)) ?? ""
        var problems: [String] = []
        var notes: [String] = []

        let boardOK = iniText.contains("adafruit_feather_nrf52840") || iniText.contains("nrf52840")
        if !boardOK {
            problems.append("platformio.ini does not target an nRF52840 Feather.")
        }
        let hasStatus = mainText.contains("[status]") || mainText.contains("print_status")
        if !hasStatus {
            problems.append("src/main.cpp has no serial status command, so this does not look like the band firmware.")
        }
        let envs = environments(in: iniText)
        if envs.isEmpty {
            problems.append("No PlatformIO environments were found.")
        }
        let hasDump = mainText.contains("batt_log_dump") || mainText.contains("case 'd'")
        let hasStamp = FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("tools/build_stamp.py").path)
        let hasIdentity = mainText.contains("ID_FILE") || mainText.contains("/identity")
        if !hasDump {
            notes.append("This tree has no endurance-log dump, so stored samples cannot be read back.")
        }
        if !hasStamp {
            notes.append("No build_stamp.py, so a build will not print a commit id.")
        }
        if !hasIdentity {
            notes.append("No /identity store was found in src/main.cpp.")
        }
        let defaultEnv = defaultEnvironment(in: iniText, environments: envs)
        return CodebaseReport(
            root: root,
            recognized: problems.isEmpty,
            problems: problems,
            notes: notes,
            environments: envs,
            defaultEnv: defaultEnv,
            hasStatusCommand: hasStatus,
            hasLogDump: hasDump,
            hasBuildStamp: hasStamp,
            hasIdentityStore: hasIdentity,
            git: GitInspect.info(firmwareRoot: root)
        )
    }

    static func environments(in ini: String) -> [String] {
        var names: [String] = []
        for line in ini.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("[env:"), trimmed.hasSuffix("]") else { continue }
            let name = String(trimmed.dropFirst(5).dropLast())
            if !name.isEmpty { names.append(name) }
        }
        return names
    }

    static func defaultEnvironment(in ini: String, environments: [String]) -> String? {
        for line in ini.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("default_envs") else { continue }
            let value = trimmed.split(separator: "=", maxSplits: 1).last
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let first = value.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) }
            if let first, environments.contains(first) { return first }
        }
        if environments.contains("band_nrf52_active_buzzer") { return "band_nrf52_active_buzzer" }
        return environments.first { $0 != "band_nrf52" } ?? environments.first
    }

    static func preferredEnv(saved: String?, report: CodebaseReport) -> String? {
        if let saved, report.environments.contains(saved) { return saved }
        return report.defaultEnv
    }
}

enum GitInspect {
    static func info(firmwareRoot: String) -> GitInfo? {
        guard let sha = run(["rev-parse", "--short=7", "HEAD"], cwd: firmwareRoot),
              sha.count >= 7 else { return nil }
        let dirty = !(runStatus(firmwareRoot) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let stamp = run(["log", "-1", "--format=%ct", "HEAD"], cwd: firmwareRoot)
        let date = stamp.flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
        let subject = run(["log", "-1", "--format=%s", "HEAD"], cwd: firmwareRoot) ?? ""
        return GitInfo(sha: String(sha.prefix(7)).lowercased(), dirty: dirty, date: date, subject: subject)
    }

    static func facts(bandBuild: String?, folder: GitInfo?, root: String) -> CompareFacts {
        var facts = CompareFacts(folderSHA: folder?.sha, folderDirty: folder?.dirty ?? false)
        guard let bandBuild, !bandBuild.isEmpty, bandBuild != "unknown" else { return facts }
        let dirty = bandBuild.contains("-dirty")
        let sha = String(bandBuild.split(separator: "-")[0]).lowercased()
        guard sha.allSatisfy(\.isHexDigit), sha.count >= 7 else { return facts }
        facts.bandSHA = String(sha.prefix(7))
        facts.bandDirty = dirty
        guard folder != nil else { return facts }
        facts.bandIsAncestor = isAncestor(facts.bandSHA!, of: "HEAD", root: root)
        facts.folderIsAncestor = isAncestor("HEAD", of: facts.bandSHA!, root: root)
        if facts.bandIsAncestor == true, facts.bandSHA != folder?.sha {
            facts.commitsAhead = count("\(facts.bandSHA!)..HEAD", root: root)
        }
        if facts.folderIsAncestor == true, facts.bandSHA != folder?.sha {
            facts.commitsBehind = count("HEAD..\(facts.bandSHA!)", root: root)
        }
        return facts
    }

    static func date(of sha: String, root: String) -> Date? {
        guard let stamp = run(["log", "-1", "--format=%ct", sha], cwd: root) else { return nil }
        return TimeInterval(stamp).map(Date.init(timeIntervalSince1970:))
    }

    static func subject(of sha: String, root: String) -> String? {
        run(["log", "-1", "--format=%s", sha], cwd: root)
    }

    private static func isAncestor(_ ancestor: String, of descendant: String, root: String) -> Bool? {
        let result = ProcessRunner.run(["/usr/bin/git", "-C", root, "merge-base", "--is-ancestor", ancestor, descendant], timeout: 30, discardStderr: true)
        if result.status == 0 { return true }
        if result.status == 1 { return false }
        return nil
    }

    private static func count(_ range: String, root: String) -> Int? {
        guard let text = run(["rev-list", "--count", range], cwd: root) else { return nil }
        return Int(text)
    }

    private static func runStatus(_ root: String) -> String? {
        run([
            "status", "--porcelain", "--untracked-files=all", "--",
            "src", "include", "lib", "platformio.ini", "tools/build_stamp.py"
        ], cwd: root)
    }

    /// Git on a cloud-synced mount can stall; give up after 30 s instead of
    /// hanging the scan.
    private static func run(_ args: [String], cwd: String) -> String? {
        let result = ProcessRunner.run(["/usr/bin/git", "-C", cwd] + args, timeout: 30, discardStderr: true)
        guard result.status == 0 else { return nil }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
