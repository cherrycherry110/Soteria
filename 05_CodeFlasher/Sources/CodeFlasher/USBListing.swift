import Foundation
import IOKit
import IOKit.serial

struct PortInfo: Sendable, Equatable {
    var path: String
    var vendor: Int?
    var product: Int?
    var serial: String?
    var productName: String?
    var location: Int?
}

enum USBListing {
    static func current() -> [USBBoard] {
        combine(ports: serialPorts(), devices: usbDevices())
    }

    static func combine(ports: [PortInfo], devices: [PortInfo]) -> [USBBoard] {
        var bySerial: [String: USBBoard] = [:]
        var anonymous: [USBBoard] = []

        /// `verified`: the port's own IOKit ancestry carried this serial.
        func absorb(_ info: PortInfo, port: String?, verified: Bool = true) {
            let mode = mode(product: info.product, name: info.productName)
            let compatible = isCompatible(info, mode: mode)
            guard compatible else { return }
            let serial = info.serial?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (serial?.isEmpty == false ? serial! : nil) ?? port.map { "port:\($0)" } ?? "loc:\(info.location ?? 0)"
            let hasSerial = serial?.isEmpty == false
            if var existing = bySerial[id], hasSerial {
                if existing.productName.isEmpty { existing.productName = info.productName ?? "" }
                if port != nil {
                    existing.port = port
                    existing.portVerified = verified
                    existing.mode = mode
                    existing.product = info.product ?? existing.product
                    existing.vendor = info.vendor ?? existing.vendor
                    if let name = info.productName, !name.isEmpty { existing.productName = name }
                } else if existing.mode == .unknown {
                    existing.mode = mode
                }
                bySerial[id] = existing
                return
            }
            let board = USBBoard(
                id: id,
                usbSerial: hasSerial ? serial : nil,
                vendor: info.vendor ?? 0,
                product: info.product ?? 0,
                productName: info.productName ?? "nRF52840",
                port: port,
                mode: mode,
                location: info.location,
                portVerified: port != nil && hasSerial && verified
            )
            if serial?.isEmpty == false {
                bySerial[id] = board
            } else {
                anonymous.append(board)
            }
        }

        for device in devices {
            absorb(device, port: nil)
        }
        for port in ports where port.path.contains("usbmodem") {
            absorb(port, port: port.path)
        }

        if bySerial.isEmpty && anonymous.isEmpty {
            let modemPorts = ports.filter { $0.path.contains("usbmodem") }
            let compatibleDevices = devices.filter { isCompatible($0, mode: mode(product: $0.product, name: $0.productName)) }
            if modemPorts.count == 1, compatibleDevices.count == 1 {
                var device = compatibleDevices[0]
                device.path = modemPorts[0].path
                absorb(device, port: modemPorts[0].path, verified: false)
            }
        } else {
            let usedPorts = Set(bySerial.values.compactMap(\.port) + anonymous.compactMap(\.port))
            let sparePorts = ports.filter { $0.path.contains("usbmodem") && !usedPorts.contains($0.path) }
            let needIDs = (bySerial.values.filter { $0.port == nil } + anonymous.filter { $0.port == nil }).map(\.id)
            if sparePorts.count == 1, needIDs.count == 1 {
                let id = needIDs[0]
                if var board = bySerial[id] {
                    board.port = sparePorts[0].path
                    board.portVerified = false
                    bySerial[id] = board
                } else if let index = anonymous.firstIndex(where: { $0.id == id }) {
                    anonymous[index].port = sparePorts[0].path
                    anonymous[index].portVerified = false
                }
            }
        }

        return (Array(bySerial.values) + anonymous).sorted { $0.id < $1.id }
    }

    static func mode(product: Int?, name: String?) -> BoardMode {
        switch product {
        case USBIdentity.featherApplication:
            return .application
        case USBIdentity.niceNanoBootloader, 0x002A, 0x802A:
            return .bootloader
        default:
            let lowered = (name ?? "").lowercased()
            if lowered.contains("nice") { return .bootloader }
            if lowered.contains("feather") && lowered.contains("nrf") { return .application }
            return .unknown
        }
    }

    static func isCompatible(_ info: PortInfo, mode: BoardMode) -> Bool {
        if mode != .unknown { return true }
        if info.vendor == USBIdentity.adafruitVendor,
           let product = info.product,
           product == USBIdentity.featherApplication || USBIdentity.adafruitBootloaders.contains(product) {
            return true
        }
        return false
    }

    static func serialPorts() -> [PortInfo] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var ports: [PortInfo] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let path = registryString(service, kIOCalloutDeviceKey) ?? ""
            let walked = walk(service)
            if path.contains("/dev/cu.") {
                ports.append(PortInfo(
                    path: path,
                    vendor: walked.vendor,
                    product: walked.product,
                    serial: walked.serial,
                    productName: walked.name,
                    location: walked.location
                ))
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return ports
    }

    static func usbDevices() -> [PortInfo] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var devices: [PortInfo] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let walked = walk(service)
            devices.append(PortInfo(
                path: "",
                vendor: walked.vendor,
                product: walked.product,
                serial: walked.serial,
                productName: walked.name,
                location: walked.location
            ))
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return devices
    }

    private struct Walked {
        var vendor: Int?
        var product: Int?
        var serial: String?
        var name: String?
        var location: Int?
    }

    private static func walk(_ start: io_registry_entry_t) -> Walked {
        var result = Walked(
            vendor: registryInt(start, "idVendor"),
            product: registryInt(start, "idProduct"),
            serial: registryString(start, "USB Serial Number"),
            name: registryString(start, "USB Product Name"),
            location: registryInt(start, "locationID")
        )
        var current = start
        var parents: [io_registry_entry_t] = []
        defer { parents.forEach { IOObjectRelease($0) } }
        for _ in 0..<16 {
            if result.vendor == nil { result.vendor = registryInt(current, "idVendor") }
            if result.product == nil { result.product = registryInt(current, "idProduct") }
            if result.serial == nil { result.serial = registryString(current, "USB Serial Number") }
            if result.name == nil { result.name = registryString(current, "USB Product Name") }
            if result.location == nil { result.location = registryInt(current, "locationID") }
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) != KERN_SUCCESS { break }
            parents.append(parent)
            current = parent
        }
        return result
    }

    private static func registryString(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else { return nil }
        return unmanaged.takeRetainedValue() as? String
    }

    private static func registryInt(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else { return nil }
        return (unmanaged.takeRetainedValue() as? NSNumber)?.intValue
    }
}

enum BootloaderPort {
    /// The serial port of the board with this USB serial number, but only
    /// while that board enumerates as the bootloader and IOKit itself ties
    /// the port to the serial. Anything else returns nil, and nothing is
    /// written.
    static func verified(serial: String, in boards: [USBBoard]) -> String? {
        let matches = boards.filter { $0.usbSerial == serial }
        guard matches.count == 1, let board = matches.first,
              board.mode == .bootloader,
              board.vendor == USBIdentity.adafruitVendor || board.productName.lowercased().contains("nice"),
              USBIdentity.isBootloaderProduct(board.product) || board.productName.lowercased().contains("nice"),
              board.portVerified,
              let port = board.port, port.hasPrefix("/dev/cu.usbmodem") else { return nil }
        return port
    }
}
