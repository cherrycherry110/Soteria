import Darwin
import Foundation

struct CommandResult: Sendable {
    var status: Int32
    var data: Data
    var cancelled = false
    var timedOut = false

    var output: String { String(decoding: data, as: UTF8.self) }
}

/// Every child runs in its own process group, so a cancelled build takes its
/// compilers down with it, and quitting the app does not leave orphans.
enum ChildRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var groups: Set<pid_t> = []

    static func add(_ pid: pid_t) {
        lock.lock()
        groups.insert(pid)
        lock.unlock()
    }

    static func remove(_ pid: pid_t) {
        lock.lock()
        groups.remove(pid)
        lock.unlock()
    }

    static func terminateAll() {
        lock.lock()
        let all = groups
        lock.unlock()
        for group in all {
            killpg(group, SIGTERM)
        }
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let onOutput: ((String) -> Void)?

    init(onOutput: ((String) -> Void)?) {
        self.onOutput = onOutput
    }

    func append(_ bytes: UnsafeRawBufferPointer) {
        lock.lock()
        data.append(contentsOf: bytes)
        lock.unlock()
        onOutput?(String(decoding: bytes, as: UTF8.self))
    }

    var snapshot: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

enum ProcessRunner {
    /// Runs `arguments[0]` directly (no shell). Output is streamed to
    /// `onOutput` as it arrives. stderr goes to the same stream unless
    /// `discardStderr` is set. Python children are unbuffered so progress
    /// characters arrive live instead of in one block at exit.
    static func run(
        _ arguments: [String],
        environment: [String: String] = [:],
        timeout: TimeInterval,
        cancel: CancelToken? = nil,
        discardStderr: Bool = false,
        onOutput: ((String) -> Void)? = nil
    ) -> CommandResult {
        guard let executable = arguments.first else {
            return CommandResult(status: 127, data: Data("No command given.".utf8))
        }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else {
            return CommandResult(status: 127, data: Data("Could not create a pipe: \(String(cString: strerror(errno)))".utf8))
        }
        let readFD = fds[0]
        let writeFD = fds[1]

        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        if discardStderr {
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        } else {
            posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        }

        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // New process group, no inherited descriptors (the serial port must
        // never leak into a child), and an empty signal mask.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var emptyMask = sigset_t()
        posix_spawnattr_setsigmask(&attributes, &emptyMask)

        let env = childEnvironment(adding: environment)
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(writeFD)
        guard spawned == 0 else {
            close(readFD)
            return CommandResult(status: 127, data: Data("Could not start \(executable): \(String(cString: strerror(spawned)))".utf8))
        }
        ChildRegistry.add(pid)
        defer { ChildRegistry.remove(pid) }

        let buffer = OutputBuffer(onOutput: onOutput)
        let stopReading = CancelToken()
        let readerDone = DispatchSemaphore(value: 0)
        let reader = Thread {
            var chunk = [UInt8](repeating: 0, count: 16_384)
            while !stopReading.isCancelled {
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 200)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 { continue }
                let count = read(readFD, &chunk, chunk.count)
                if count > 0 {
                    chunk.withUnsafeBytes { raw in
                        buffer.append(UnsafeRawBufferPointer(rebasing: raw[0..<count]))
                    }
                } else if count == 0 {
                    break
                } else if errno != EINTR && errno != EAGAIN {
                    break
                }
            }
            readerDone.signal()
        }
        reader.name = "CodeFlasher output reader"
        reader.start()

        let deadline = Date().addingTimeInterval(timeout)
        var rawStatus: Int32 = 0
        var exited = false
        var cancelled = false
        var timedOut = false
        while true {
            let result = waitpid(pid, &rawStatus, WNOHANG)
            if result == pid { exited = true; break }
            if result < 0 && errno != EINTR { exited = true; break }
            if cancel?.isCancelled == true { cancelled = true; break }
            if Date() >= deadline { timedOut = true; break }
            usleep(40_000)
        }
        if !exited {
            killpg(pid, SIGTERM)
            let grace = Date().addingTimeInterval(3)
            while Date() < grace {
                if waitpid(pid, &rawStatus, WNOHANG) == pid { exited = true; break }
                usleep(40_000)
            }
            if !exited {
                killpg(pid, SIGKILL)
                _ = waitpid(pid, &rawStatus, 0)
            }
        }
        // A grandchild that outlives its parent can hold the pipe open.
        if readerDone.wait(timeout: .now() + 2) == .timedOut {
            stopReading.cancel()
            _ = readerDone.wait(timeout: .now() + 1)
        }
        close(readFD)

        var data = buffer.snapshot
        let code: Int32
        if cancelled {
            code = 130
        } else if timedOut {
            code = 124
            data.append(contentsOf: Data("\nTimed out after \(Int(timeout)) s.".utf8))
        } else if (rawStatus & 0x7F) == 0 {
            code = (rawStatus >> 8) & 0xFF
        } else {
            code = 128 + (rawStatus & 0x7F)
        }
        return CommandResult(status: code, data: data, cancelled: cancelled, timedOut: timedOut)
    }

    /// A Finder-launched app gets a bare PATH. PlatformIO's build script calls
    /// `git`, so give children the usual tool locations.
    static func childEnvironment(adding extra: [String: String]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let preferred = [
            ToolPaths.home(".platformio/penv/bin"),
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        env["PATH"] = (preferred + existing).filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        env["LC_ALL"] = env["LC_ALL"] ?? "en_US.UTF-8"
        extra.forEach { env[$0.key] = $0.value }
        return env
    }
}
