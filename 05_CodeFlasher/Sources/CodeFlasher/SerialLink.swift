import Darwin
import Foundation

enum LinkSpeed {
    static let status: speed_t = speed_t(B115200)
    static let bootloaderTouch: speed_t = speed_t(B1200)
}

/// Result of a session that first asks `?` and only then, if that same reply
/// says STANDBY, sends a second command.
struct GatedReply: Sendable {
    var statusCapture: String
    var state: String?
    var reply: String?
}

struct StandbyReply: Sendable {
    var capture: String
    var previousState: String?
    var changed: Bool
}

enum SerialLink {
    static func readStatus(port: String) throws -> String {
        let session = try SerialSession(port: port)
        return try session.request(.status, timeout: 6)
    }

    /// One session: `?`. If the band is already in standby nothing else is
    /// sent. Otherwise `s`, then `?` again to confirm.
    static func ensureStandby(port: String) throws -> StandbyReply {
        let session = try SerialSession(port: port)
        let first = try session.request(.status, timeout: 6)
        guard let parsed = StatusParser.parse(capture: first) else {
            throw BandToolError.message("The band did not answer the status request.")
        }
        if parsed.state == "STANDBY" {
            return StandbyReply(capture: first, previousState: parsed.state, changed: false)
        }
        _ = try session.request(.standby, timeout: 3)
        let confirm = try session.request(.status, timeout: 6)
        guard StatusParser.parse(capture: confirm)?.state == "STANDBY" else {
            throw BandToolError.message("The band did not confirm standby.")
        }
        return StandbyReply(capture: confirm, previousState: parsed.state, changed: true)
    }

    /// The log dump and the buzzer pulse are only sent when the band says it
    /// is in standby in this same session. A neighbour SOS can wake a band at
    /// any time, so a status from a minute ago is not enough.
    static func whenStandby(
        port: String,
        _ command: SerialCommand,
        timeout: TimeInterval,
        requires: (BandStatus) -> Bool = { _ in true }
    ) throws -> GatedReply {
        let session = try SerialSession(port: port)
        let status = try session.request(.status, timeout: 6)
        let parsed = StatusParser.parse(capture: status)
        let state = parsed?.state
        guard let parsed, state == "STANDBY", requires(parsed) else {
            return GatedReply(statusCapture: status, state: state, reply: nil)
        }
        let reply = try session.request(command, timeout: timeout)
        return GatedReply(statusCapture: status, state: state, reply: reply)
    }

    /// Adafruit's CDC stack enters the bootloader when the port is closed
    /// after being set to 1200 baud. Nothing is written to the port.
    static func touchBootloader(port: String) throws {
        let fd = try openPort(port, speed: LinkSpeed.bootloaderTouch)
        Thread.sleep(forTimeInterval: 0.25)
        close(fd)
    }

    static func openPort(_ path: String, speed: speed_t) throws -> Int32 {
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == EBUSY {
                throw BandToolError.message("Another program has \(path) open, probably a serial monitor. Close it and try again.")
            }
            if code == ENOENT || code == ENXIO {
                throw BandToolError.message("The band's serial port \(path) is gone. Was it unplugged?")
            }
            throw BandToolError.message("Could not open \(path): \(String(cString: strerror(code)))")
        }
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw BandToolError.message("Could not read serial settings for \(path): \(message)")
        }
        cfmakeraw(&options)
        cfsetispeed(&options, speed)
        cfsetospeed(&options, speed)
        options.c_cflag |= tcflag_t(CLOCAL | CREAD)
        options.c_cflag &= ~tcflag_t(CRTSCTS | PARENB | CSTOPB | CSIZE)
        options.c_cflag |= tcflag_t(CS8)
        guard tcsetattr(fd, TCSANOW, &options) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw BandToolError.message("Could not set the baud rate on \(path): \(message)")
        }
        _ = ioctl(fd, TIOCEXCL)
        return fd
    }
}

/// One open of the application CDC port at 115200. Only the four commands in
/// `SerialCommand` can be sent; `w`, `o`, `i`, `b`, and `x` are not
/// representable.
final class SerialSession {
    private let fd: Int32
    let port: String

    init(port: String, settle: TimeInterval = 0.6) throws {
        self.port = port
        fd = try SerialLink.openPort(port, speed: LinkSpeed.status)
        Thread.sleep(forTimeInterval: settle)
        _ = try? readUntil(timeout: 0.12) { _ in false }
    }

    deinit {
        close(fd)
    }

    func request(_ command: SerialCommand, timeout: TimeInterval) throws -> String {
        guard SerialCommand.allowedRawValues.contains(command.rawValue),
              !SerialCommand.forbiddenRawValues.contains(command.rawValue) else {
            throw BandToolError.message("Refusing to send \(command.rawValue).")
        }
        try write(Array(command.rawValue.utf8))
        return try readUntil(timeout: timeout) { command.isComplete($0) }
    }

    private func write(_ bytes: [UInt8]) throws {
        var sent = 0
        let deadline = Date().addingTimeInterval(2)
        while sent < bytes.count {
            let count = bytes.withUnsafeBufferPointer { buffer in
                Darwin.write(fd, buffer.baseAddress!.advanced(by: sent), bytes.count - sent)
            }
            if count > 0 {
                sent += count
                continue
            }
            if count < 0 && (errno == EAGAIN || errno == EINTR) {
                if Date() > deadline {
                    throw BandToolError.message("The band is not accepting serial input.")
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&pfd, 1, 50)
                continue
            }
            throw BandToolError.message("Serial write failed: \(String(cString: strerror(errno))). Was the band unplugged?")
        }
    }

    private func readUntil(timeout: TimeInterval, done: (String) -> Bool) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var finishedAt: Date?
        while true {
            let now = Date()
            if let finishedAt, now >= finishedAt { break }
            if finishedAt == nil && now >= deadline { break }
            let until = finishedAt ?? deadline
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(max(1, min(200, until.timeIntervalSinceNow * 1000)))
            let ready = poll(&pfd, 1, wait)
            if ready < 0 {
                if errno == EINTR { continue }
                throw unplugged
            }
            if ready == 0 { continue }
            let hangup = Int16(POLLHUP | POLLERR | POLLNVAL)
            if pfd.revents & hangup != 0 && pfd.revents & Int16(POLLIN) == 0 {
                throw unplugged
            }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                collected.append(contentsOf: buffer[0..<count])
                // Lossy decode: one stray byte at boot must not hide a whole reply.
                if finishedAt == nil && done(String(decoding: collected, as: UTF8.self)) {
                    finishedAt = Date().addingTimeInterval(0.2)
                }
            } else if count == 0 {
                throw unplugged
            } else if errno != EAGAIN && errno != EINTR {
                throw unplugged
            }
        }
        return String(decoding: collected, as: UTF8.self)
    }

    private var unplugged: BandToolError {
        .message("The band disconnected in the middle of a serial read.")
    }
}
