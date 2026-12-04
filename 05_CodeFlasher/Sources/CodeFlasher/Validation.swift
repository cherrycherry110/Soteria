import Foundation

enum PostFlashValidation {
    /// `status` and `checks` must both come from the read after the flash.
    /// Passing the pre-flash checks would let an old reading vouch for new
    /// firmware.
    static func items(
        usbSerial: String,
        returned: USBBoard?,
        status: BandStatus?,
        expectedStamp: String?,
        expectedEnv: String,
        imageEnd: Int?,
        before: StoredSnapshot,
        afterLog: Battlog?,
        checks: [Check],
        package: VerifiedPackage? = nil,
        restoredStandby: Bool = false
    ) -> [ValidationItem] {
        var items: [ValidationItem] = []
        if let package {
            items.append(ValidationItem(id: "package", title: "Package integrity", proof: .passed(String(
                format: "Application only. CRC16 0x%04X matched the image. SHA-256 %@….%@",
                package.crc16, package.shortHash, package.hexChecked ? " firmware.hex agreed byte for byte." : ""
            ))))
        }

        if let returned, returned.usbSerial == usbSerial, returned.mode == .application, returned.port != nil {
            items.append(ValidationItem(id: "back", title: "Same band came back", proof: .passed("\(returned.productName), USB serial \(usbSerial).")))
        } else if returned == nil {
            items.append(ValidationItem(id: "back", title: "Same band came back", proof: .failed("The application did not reappear with USB serial \(usbSerial).")))
        } else {
            items.append(ValidationItem(id: "back", title: "Same band came back", proof: .failed("The device that came back does not match. Mode \(returned?.mode.rawValue ?? "missing").")))
        }

        if let status {
            items.append(ValidationItem(id: "answers", title: "Serial status", proof: .passed(status.name.isEmpty ? "Status line received." : status.name)))
        } else {
            items.append(ValidationItem(id: "answers", title: "Serial status", proof: .failed("The band did not answer the status request.")))
        }

        if let status {
            if let expectedStamp, expectedStamp != "unknown" {
                if status.build == expectedStamp {
                    items.append(ValidationItem(id: "stamp", title: "Build stamp", proof: .passed(expectedStamp)))
                } else {
                    items.append(ValidationItem(id: "stamp", title: "Build stamp", proof: .failed("Expected \(expectedStamp), the band reports \(status.build ?? "nothing").")))
                }
            } else if let build = status.build {
                items.append(ValidationItem(id: "stamp", title: "Build stamp", proof: .unproven("The band reports \(build). The package had no commit stamp to compare with.")))
            } else {
                items.append(ValidationItem(id: "stamp", title: "Build stamp", proof: .failed("The band did not report a build stamp after the flash.")))
            }

            if status.env == expectedEnv {
                items.append(ValidationItem(id: "env", title: "Environment", proof: .passed(expectedEnv)))
            } else {
                items.append(ValidationItem(id: "env", title: "Environment", proof: .failed("Expected \(expectedEnv), the band reports \(status.env ?? "nothing").")))
            }

            if status.state == "STANDBY" {
                let text = restoredStandby
                    ? "It came back in SOS and was put in standby right away. The wearer record was not touched."
                    : "It did not boot back into SOS."
                items.append(ValidationItem(id: "standby", title: "Standby", proof: restoredStandby ? .unproven(text) : .passed(text)))
            } else {
                items.append(ValidationItem(id: "standby", title: "Standby", proof: .failed("State is \(status.state ?? "missing"). Unplug the band if this is SOS.")))
            }
        }

        if let imageEnd {
            if imageEnd <= USBIdentity.filesystemStart {
                items.append(ValidationItem(id: "layout", title: "Stored-data region", proof: .passed("The write ended at \(TextFormat.address(imageEnd)), before \(TextFormat.address(USBIdentity.filesystemStart)).")))
            } else {
                items.append(ValidationItem(id: "layout", title: "Stored-data region", proof: .failed("The image ends at \(TextFormat.address(imageEnd)), inside the stored-data region.")))
            }
        } else {
            items.append(ValidationItem(id: "layout", title: "Stored-data region", proof: .unproven("The image end address was not checked.")))
        }

        items.append(ValidationItem(id: "identity", title: "Wearer record", proof: Preservation.identity(before: before, after: status ?? BandStatus())))
        items.append(ValidationItem(id: "log", title: "Endurance log", proof: Preservation.log(before: before, after: afterLog)))

        if status != nil {
            let problems = checks.filter { $0.severity == .problem }
            if problems.isEmpty {
                items.append(ValidationItem(id: "health", title: "System check", proof: .passed("No problems in the status after the flash.")))
            } else {
                items.append(ValidationItem(id: "health", title: "System check", proof: .failed(problems.map(\.title).joined(separator: ", "))))
            }
        }

        if let match = status.flatMap({ FeedbackMatch.check(status: $0, env: expectedEnv) }) {
            switch match.severity {
            case .ok:
                items.append(ValidationItem(id: "kind", title: "Firmware kind", proof: .passed(match.detail)))
            case .problem:
                items.append(ValidationItem(id: "kind", title: "Firmware kind", proof: .failed(match.detail)))
            default:
                items.append(ValidationItem(id: "kind", title: "Firmware kind", proof: .unproven(match.detail)))
            }
        }
        return items
    }

    static func summary(_ items: [ValidationItem]) -> String {
        if items.contains(where: { $0.proof.failed }) {
            return "The flash did not check out."
        }
        if items.contains(where: { if case .unproven = $0.proof { return true }; return false }) {
            return "The new firmware is running. Some checks could not be proven."
        }
        return "The band is running the new firmware, and its stored data checked out."
    }
}
