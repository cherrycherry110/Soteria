import Compression
import CryptoKit
import Foundation

struct HexImage: Equatable, Sendable {
    var lowest: Int
    var exclusiveEnd: Int
    var corrupt: Bool
}

enum ImageInspect {
    static func cStrings(in bytes: [UInt8]) -> [String] {
        var strings: [String] = []
        var current: [UInt8] = []
        for byte in bytes {
            if byte >= 32 && byte < 127 {
                current.append(byte)
            } else {
                if current.count >= 4 { strings.append(String(decoding: current, as: UTF8.self)) }
                current.removeAll(keepingCapacity: true)
            }
        }
        if current.count >= 4 { strings.append(String(decoding: current, as: UTF8.self)) }
        return strings
    }

    static func cStrings(in data: Data) -> [String] {
        cStrings(in: [UInt8](data))
    }

    /// Pull the build stamp and PlatformIO env out of the application image.
    /// A 7-character hex token is only trusted when it is the only one, or
    /// when it matches the folder's HEAD.
    static func stamp(in strings: [String], environments: [String], expectedSHA: String?) -> (stamp: String?, env: String?) {
        let shas = strings.filter { $0.range(of: #"^[0-9a-f]{7}(-dirty)?$"#, options: .regularExpression) != nil }
        let envs = Array(Set(strings.filter { environments.contains($0) }))
        let env = envs.count == 1 ? envs[0] : nil
        let unique = Array(Set(shas))
        if unique.count == 1 {
            return (unique[0], env)
        }
        if let expectedSHA {
            if unique.contains(expectedSHA) { return (expectedSHA, env) }
            if unique.contains(expectedSHA + "-dirty") { return (expectedSHA + "-dirty", env) }
        }
        return (nil, env)
    }

    static func parseHex(_ text: String) -> HexImage {
        let parsed = hexContents(text)
        return HexImage(lowest: parsed.lowest, exclusiveEnd: parsed.end, corrupt: parsed.corrupt)
    }

    /// Intel HEX data records as (address, bytes). Checksums are verified.
    static func hexContents(_ text: String) -> (lowest: Int, end: Int, corrupt: Bool, records: [(Int, [UInt8])]) {
        var base = 0
        var lowest: Int?
        var end = 0
        var corrupt = false
        var records: [(Int, [UInt8])] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(":") else { continue }
            guard let bytes = hexBytes(String(line.dropFirst())), bytes.count >= 5 else {
                corrupt = true
                continue
            }
            let count = Int(bytes[0])
            guard bytes.count == count + 5 else {
                corrupt = true
                continue
            }
            let sum = bytes.reduce(0) { ($0 + Int($1)) & 0xFF }
            guard sum == 0 else {
                corrupt = true
                continue
            }
            let offset = (Int(bytes[1]) << 8) | Int(bytes[2])
            let data = Array(bytes[4..<(4 + count)])
            switch bytes[3] {
            case 0x00:
                let address = base + offset
                lowest = min(lowest ?? address, address)
                end = max(end, address + count)
                records.append((address, data))
            case 0x02:
                guard data.count == 2 else { corrupt = true; continue }
                base = ((Int(data[0]) << 8) | Int(data[1])) << 4
            case 0x04:
                guard data.count == 2 else { corrupt = true; continue }
                base = ((Int(data[0]) << 8) | Int(data[1])) << 16
            default:
                break
            }
        }
        return (lowest ?? 0, end, corrupt, records)
    }

    static func overlapsFilesystem(exclusiveEnd: Int) -> Bool {
        exclusiveEnd > USBIdentity.filesystemStart
    }

    static func hexBytes(_ text: String) -> [UInt8]? {
        let chars = Array(text.utf8)
        guard !chars.isEmpty, chars.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let high = nibble(chars[index]), let low = nibble(chars[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }
}

enum Checksum {
    /// The CRC16 adafruit-nrfutil writes into the init packet, and the
    /// bootloader recomputes over the received image.
    static func crc16(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc = (crc >> 8) | (crc << 8)
            crc ^= UInt16(byte)
            crc ^= (crc & 0x00FF) >> 4
            crc ^= crc << 12
            crc ^= (crc & 0x00FF) << 5
        }
        return crc
    }

    private static let crc32Table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
        }
        return value
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct ZipEntry: Sendable, Equatable {
    var name: String
    var method: UInt16
    var flags: UInt16
    var crc32: UInt32
    var compressedSize: Int
    var size: Int
    var localOffset: Int
}

/// Minimal reader for the stored and deflated entries nrfutil writes. Every
/// extracted entry is checked against the CRC-32 in the archive.
enum ZipReader {
    static func entries(_ bytes: [UInt8]) throws -> [ZipEntry] {
        guard bytes.count >= 22 else { throw PackageProblem("The package is too short to be a zip file.") }
        var eocd: Int?
        var index = bytes.count - 22
        let floor = max(0, bytes.count - 22 - 65_535)
        while index >= floor {
            if u32(bytes, index) == 0x0605_4B50 { eocd = index; break }
            index -= 1
        }
        guard let eocd else { throw PackageProblem("The package is not a readable zip file.") }
        let total = Int(u16(bytes, eocd + 10))
        let directorySize = Int(u32(bytes, eocd + 12))
        let directoryOffset = Int(u32(bytes, eocd + 16))
        guard directoryOffset + directorySize <= bytes.count else {
            throw PackageProblem("The package's zip directory is cut off.")
        }
        var entries: [ZipEntry] = []
        var cursor = directoryOffset
        for _ in 0..<total {
            guard cursor + 46 <= bytes.count, u32(bytes, cursor) == 0x0201_4B50 else {
                throw PackageProblem("The package's zip directory is damaged.")
            }
            let nameLength = Int(u16(bytes, cursor + 28))
            let extraLength = Int(u16(bytes, cursor + 30))
            let commentLength = Int(u16(bytes, cursor + 32))
            guard cursor + 46 + nameLength <= bytes.count else {
                throw PackageProblem("The package's zip directory is damaged.")
            }
            entries.append(ZipEntry(
                name: String(decoding: bytes[(cursor + 46)..<(cursor + 46 + nameLength)], as: UTF8.self),
                method: u16(bytes, cursor + 10),
                flags: u16(bytes, cursor + 8),
                crc32: u32(bytes, cursor + 16),
                compressedSize: Int(u32(bytes, cursor + 20)),
                size: Int(u32(bytes, cursor + 24)),
                localOffset: Int(u32(bytes, cursor + 42))
            ))
            cursor += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    static func extract(_ entry: ZipEntry, from bytes: [UInt8]) throws -> [UInt8] {
        guard entry.flags & 0x1 == 0 else { throw PackageProblem("\(entry.name) is encrypted.") }
        let header = entry.localOffset
        guard header + 30 <= bytes.count, u32(bytes, header) == 0x0403_4B50 else {
            throw PackageProblem("\(entry.name) has a damaged zip header.")
        }
        let start = header + 30 + Int(u16(bytes, header + 26)) + Int(u16(bytes, header + 28))
        guard start + entry.compressedSize <= bytes.count else {
            throw PackageProblem("\(entry.name) is cut off.")
        }
        let compressed = Array(bytes[start..<(start + entry.compressedSize)])
        let output: [UInt8]
        switch entry.method {
        case 0:
            output = compressed
        case 8:
            output = try inflate(compressed, size: entry.size, name: entry.name)
        default:
            throw PackageProblem("\(entry.name) uses zip method \(entry.method), which this app does not read.")
        }
        guard output.count == entry.size, Checksum.crc32(output) == entry.crc32 else {
            throw PackageProblem("\(entry.name) failed its zip checksum. The package is damaged.")
        }
        return output
    }

    private static func inflate(_ input: [UInt8], size: Int, name: String) throws -> [UInt8] {
        if size == 0 { return [] }
        var output = [UInt8](repeating: 0, count: size)
        let written = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                compression_decode_buffer(destination.baseAddress!, size, source.baseAddress!, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw PackageProblem("\(name) could not be decompressed.") }
        return output
    }

    static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}

struct PackageProblem: Error, CustomStringConvertible, Sendable {
    var description: String
    init(_ description: String) { self.description = description }
}

struct InitPacket: Sendable, Equatable {
    var deviceType: UInt16
    var deviceRevision: UInt16
    var appVersion: UInt32
    var softDevices: [UInt16]
    var crc16: UInt16?
    var sha256: [UInt8]?

    /// Legacy (SDK 11) init packet as adafruit-nrfutil writes it: type, rev,
    /// app version, SoftDevice list, then CRC16 (dfu 0.5), or an extended id
    /// followed by CRC16 (0.6) or length + SHA-256 (0.7).
    static func parse(_ bytes: [UInt8]) throws -> InitPacket {
        guard bytes.count >= 12 else { throw PackageProblem("The init packet is too short.") }
        let count = Int(ZipReader.u16(bytes, 8))
        var cursor = 10
        guard count <= 16, cursor + count * 2 <= bytes.count else {
            throw PackageProblem("The init packet's SoftDevice list is malformed.")
        }
        var softDevices: [UInt16] = []
        for _ in 0..<count {
            softDevices.append(ZipReader.u16(bytes, cursor))
            cursor += 2
        }
        var packet = InitPacket(
            deviceType: ZipReader.u16(bytes, 0),
            deviceRevision: ZipReader.u16(bytes, 2),
            appVersion: ZipReader.u32(bytes, 4),
            softDevices: softDevices
        )
        let rest = bytes.count - cursor
        if rest == 2 {
            packet.crc16 = ZipReader.u16(bytes, cursor)
        } else if rest == 6, ZipReader.u32(bytes, cursor) == 0 {
            packet.crc16 = ZipReader.u16(bytes, cursor + 4)
        } else if rest == 40, ZipReader.u32(bytes, cursor) == 1 {
            packet.sha256 = Array(bytes[(cursor + 8)..<(cursor + 40)])
        } else {
            throw PackageProblem("The init packet uses a format this app does not verify, for example a signed package.")
        }
        return packet
    }
}

enum PackageVerifier {
    static let allowedManifestKeys: Set<String> = ["application", "dfu_version"]

    static func verify(zipPath: String, hexPath: String?, environments: [String], expectedSHA: String?) throws -> VerifiedPackage {
        let url = URL(fileURLWithPath: zipPath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PackageProblem("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let bytes = [UInt8](data)
        let entries = try ZipReader.entries(bytes)
        func entry(_ name: String) throws -> [UInt8] {
            guard let found = entries.first(where: { $0.name == name }) else {
                throw PackageProblem("The package has no \(name).")
            }
            return try ZipReader.extract(found, from: bytes)
        }

        let manifestBytes = try entry("manifest.json")
        guard let json = try? JSONSerialization.jsonObject(with: Data(manifestBytes)) as? [String: Any],
              let manifest = json["manifest"] as? [String: Any] else {
            throw PackageProblem("manifest.json is not readable.")
        }
        let extra = Set(manifest.keys).subtracting(allowedManifestKeys)
        guard extra.isEmpty else {
            throw PackageProblem("This package also carries \(extra.sorted().joined(separator: ", ")). It could replace the bootloader or SoftDevice, so it will not be flashed.")
        }
        guard let application = manifest["application"] as? [String: Any],
              let binName = application["bin_file"] as? String,
              let datName = application["dat_file"] as? String else {
            throw PackageProblem("manifest.json does not describe an application image.")
        }

        let bin = try entry(binName)
        let dat = try entry(datName)
        let packet = try InitPacket.parse(dat)

        guard packet.deviceType == USBIdentity.dfuDeviceType else {
            throw PackageProblem(String(format: "The init packet is for device type 0x%04X, not the Adafruit nRF52 bootloader (0x%04X).", packet.deviceType, USBIdentity.dfuDeviceType))
        }
        guard packet.softDevices.contains(where: { USBIdentity.acceptedSoftDevices.contains($0) }) else {
            let list = packet.softDevices.map { String(format: "0x%04X", $0) }.joined(separator: ", ")
            throw PackageProblem("The package requires SoftDevice \(list). These bands run S140 6.1.1 (0x00B6). The bootloader would reject it after clearing the old application.")
        }
        if let expected = packet.crc16 {
            let actual = Checksum.crc16(bin)
            guard actual == expected else {
                throw PackageProblem(String(format: "The image CRC is 0x%04X, but the init packet says 0x%04X. The package is damaged.", actual, expected))
            }
            if let manifestData = application["init_packet_data"] as? [String: Any],
               let manifestCRC = (manifestData["firmware_crc16"] as? NSNumber)?.intValue,
               manifestCRC != Int(expected) {
                throw PackageProblem("manifest.json and the init packet disagree on the image CRC.")
            }
        } else if let expected = packet.sha256 {
            guard Array(SHA256.hash(data: Data(bin))) == expected else {
                throw PackageProblem("The image hash does not match the init packet. The package is damaged.")
            }
        }

        guard bin.count >= 1024 else { throw PackageProblem("The image is only \(bin.count) bytes. That is not band firmware.") }
        let end = USBIdentity.applicationStart + bin.count
        guard end <= USBIdentity.filesystemStart else {
            throw PackageProblem("The image ends at \(TextFormat.address(end)). That reaches the stored-data region at \(TextFormat.address(USBIdentity.filesystemStart)), so it will not be flashed.")
        }

        // Cortex-M vector table: initial stack pointer in RAM, reset handler
        // inside this image with the Thumb bit set. A package linked for a
        // different start address fails here.
        let stack = ZipReader.u32(bin, 0)
        let reset = ZipReader.u32(bin, 4)
        guard stack > USBIdentity.ramStart, stack <= USBIdentity.ramEnd, stack & 0x3 == 0 else {
            throw PackageProblem(String(format: "The image's initial stack pointer 0x%08X is not in RAM. It is not an nRF52840 application.", stack))
        }
        let handler = Int(reset & ~1)
        guard reset & 1 == 1, handler >= USBIdentity.applicationStart, handler < end else {
            throw PackageProblem(String(format: "The image's reset handler 0x%08X is outside the image. It was linked for a different address.", reset))
        }

        var hexChecked = false
        if let hexPath, FileManager.default.fileExists(atPath: hexPath),
           let text = try? String(contentsOfFile: hexPath, encoding: .utf8) {
            let hex = ImageInspect.hexContents(text)
            guard !hex.corrupt else {
                throw PackageProblem("firmware.hex has bad checksums. Rebuild before flashing.")
            }
            guard hex.lowest == USBIdentity.applicationStart else {
                throw PackageProblem("firmware.hex starts at \(TextFormat.address(hex.lowest)), not \(TextFormat.address(USBIdentity.applicationStart)). It is linked for a different layout.")
            }
            guard hex.end == end else {
                throw PackageProblem("firmware.hex and firmware.zip are from different builds. Rebuild before flashing.")
            }
            for (address, chunk) in hex.records {
                let offset = address - USBIdentity.applicationStart
                guard offset >= 0, offset + chunk.count <= bin.count,
                      bin[offset..<(offset + chunk.count)].elementsEqual(chunk) else {
                    throw PackageProblem("firmware.hex and firmware.zip contain different code. Rebuild before flashing.")
                }
            }
            hexChecked = true
        }

        let strings = ImageInspect.cStrings(in: bin)
        let stamped = ImageInspect.stamp(in: strings, environments: environments, expectedSHA: expectedSHA)
        let built = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return VerifiedPackage(
            path: zipPath,
            sha256: Checksum.sha256(data),
            binSize: bin.count,
            crc16: packet.crc16 ?? Checksum.crc16(bin),
            deviceType: packet.deviceType,
            softDevices: packet.softDevices,
            initialStack: stack,
            resetHandler: reset,
            stamp: stamped.stamp,
            env: stamped.env,
            hexChecked: hexChecked,
            builtAt: built
        )
    }

    /// Copy the package into Application Support, make the copy read-only,
    /// and verify that copy. The bootloader gets exactly the bytes that were
    /// checked, even if a build in another window rewrites .pio afterwards.
    static func stageAndVerify(zipPath: String, hexPath: String?, environments: [String], expectedSHA: String?) throws -> VerifiedPackage {
        let source = try Data(contentsOf: URL(fileURLWithPath: zipPath))
        let hash = Checksum.sha256(source)
        let dir = ToolPaths.supportDirectory.appendingPathComponent("staged", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let staged = dir.appendingPathComponent("\(hash.prefix(16)).zip")
        let fm = FileManager.default
        if fm.fileExists(atPath: staged.path) {
            let existing = try Data(contentsOf: staged)
            if Checksum.sha256(existing) != hash {
                try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: staged.path)
                try fm.removeItem(at: staged)
            }
        }
        if !fm.fileExists(atPath: staged.path) {
            try source.write(to: staged, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: staged.path)
        }
        var package = try verify(zipPath: staged.path, hexPath: hexPath, environments: environments, expectedSHA: expectedSHA)
        guard package.sha256 == hash else {
            throw PackageProblem("The staged copy does not match the build output. Nothing was written.")
        }
        package.builtAt = (try? URL(fileURLWithPath: zipPath).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        pruneStaged(in: dir, keep: 12)
        return package
    }

    private static func pruneStaged(in dir: URL, keep: Int) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return a > b
        }
        for file in sorted.dropFirst(keep) {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            try? fm.removeItem(at: file)
        }
    }
}

enum ImageAssessor {
    static func paths(root: String, env: String) -> (zip: String, hex: String) {
        let dir = URL(fileURLWithPath: root).appendingPathComponent(".pio/build/\(env)")
        return (dir.appendingPathComponent("firmware.zip").path, dir.appendingPathComponent("firmware.hex").path)
    }

    static func assess(root: String, env: String, environments: [String], predictedStamp: String?) -> ImageAssessment {
        let (zip, hex) = paths(root: root, env: env)
        var result = ImageAssessment(root: root, env: env)
        guard FileManager.default.fileExists(atPath: zip) else {
            result.missing = true
            return result
        }
        let expectedSHA = predictedStamp.map { String($0.prefix(7)) }
        do {
            let package = try PackageVerifier.verify(zipPath: zip, hexPath: hex, environments: environments, expectedSHA: expectedSHA)
            result.package = package
            result.stale = SourceFreshness.isStale(zipPath: zip, sha256: package.sha256, root: root, env: env)
            if let predictedStamp, package.stamp != predictedStamp { result.stampMismatch = true }
            if let built = package.env, built != env { result.envMismatch = true }
        } catch {
            result.problem = String(describing: error)
        }
        return result
    }
}

enum SourceFreshness {
    /// Same inputs `build_stamp.py` treats as the firmware.
    static let relativeInputs = ["src", "include", "lib", "platformio.ini", "tools/build_stamp.py"]

    static func newestInput(root: String) -> Date? {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        var newest: Date?
        for relative in relativeInputs {
            let url = rootURL.appendingPathComponent(relative)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let date = isDir.boolValue ? newestDate(in: url) : modificationDate(url)
            if let date { newest = max(newest ?? date, date) }
        }
        return newest
    }

    /// A package is stale when a firmware input is newer than it. SCons does
    /// not relink when a change leaves the object code identical (a comment,
    /// for example), so the zip keeps its old date. A successful build is
    /// recorded, and that record clears the date check until an input changes.
    static func isStale(zipPath: String, sha256: String, root: String, env: String) -> Bool {
        guard let source = newestInput(root: root) else { return false }
        if let record = BuildRecord.load(root: root, env: env), record.zipSHA256 == sha256, source <= record.newestInput {
            return false
        }
        guard let built = modificationDate(URL(fileURLWithPath: zipPath)) else { return true }
        return source > built
    }

    static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private static func newestDate(in directory: URL) -> Date? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else { return nil }
        var newest: Date?
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true, let date = values?.contentModificationDate else { continue }
            newest = max(newest ?? date, date)
        }
        return newest
    }
}

struct BuildRecord: Codable, Equatable {
    var zipSHA256: String
    var newestInput: Date

    private static func key(root: String, env: String) -> String { "build.\(root)|\(env)" }

    static func load(root: String, env: String) -> BuildRecord? {
        guard let data = UserDefaults.standard.data(forKey: key(root: root, env: env)) else { return nil }
        return try? JSONDecoder().decode(BuildRecord.self, from: data)
    }

    /// Call right after `pio run` succeeds.
    static func save(root: String, env: String) {
        let zip = ImageAssessor.paths(root: root, env: env).zip
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: zip)),
              let newest = SourceFreshness.newestInput(root: root) else { return }
        let record = BuildRecord(zipSHA256: Checksum.sha256(data), newestInput: newest)
        if let encoded = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(encoded, forKey: key(root: root, env: env))
        }
    }
}
