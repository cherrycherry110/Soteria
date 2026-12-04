import Foundation

enum SystemCheck {
    static func evaluate(status: BandStatus, warnings: [String] = []) -> [Check] {
        var checks: [Check] = []
        checks.append(stateCheck(status))
        checks.append(usbCheck(status))
        checks.append(regulatorCheck(status))
        checks.append(cellCheck(status))
        checks.append(batteryCheck(status))
        checks.append(gaugeCheck(status))
        checks.append(heartCheck(status))
        checks.append(heartBusCheck(status))
        checks.append(scanCheck(status))
        checks.append(ledCheck(status))
        checks.append(actuatorCheck(status))
        checks.append(dcdcCheck(status))
        checks.append(resetCheck(status))
        for (index, line) in warnings.enumerated() {
            checks.append(Check(
                id: "warning-\(index)",
                title: "Firmware warning",
                detail: line,
                severity: .warning
            ))
        }
        return checks
    }

    static func bpmText(_ bpm: Int?) -> String {
        guard let bpm else { return "not reported" }
        switch bpm {
        case 0: return "no reading"
        case 1...253: return "\(bpm) BPM"
        case 254: return "low signal, no skin contact"
        case 255: return "malfunction"
        default: return "unexpected value \(bpm)"
        }
    }

    static func heartAgeText(_ status: BandStatus) -> String {
        if status.heartAgeNone { return "none yet" }
        guard let age = status.heartAgeSeconds else { return "not reported" }
        if age < 60 { return "\(age) s ago" }
        if age < 3600 { return "\(age / 60) min ago" }
        return "\(age / 3600) h ago"
    }

    static func expectedFeedback(env: String) -> String? {
        if env == "band_nrf52" { return "development-led" }
        if env.contains("piezo") { return "passive-piezo-pwm" }
        if env.contains("active_buzzer") { return "active-buzzer-dc" }
        return nil
    }

    static func drivesDevelopmentLED(_ env: String) -> Bool {
        env == "band_nrf52"
    }

    private static func stateCheck(_ status: BandStatus) -> Check {
        switch status.state {
        case "STANDBY":
            return Check(id: "state", title: "State", detail: "Standby. Safe on this Mac's USB port.", severity: .ok)
        case "INJECT":
            return Check(id: "state", title: "State", detail: "Inject mode. Advertising fast. Put it in standby before a long read or a flash.", severity: .warning)
        case "ACTIVE":
            return Check(id: "state", title: "State", detail: "SOS is on. That radio load on a Mac USB port can freeze the machine. Put it in standby before doing anything else. Standby clears the SOS latch only.", severity: .problem)
        default:
            return Check(id: "state", title: "State", detail: "The band did not report a state.", severity: .warning)
        }
    }

    private static func usbCheck(_ status: BandStatus) -> Check {
        switch status.usb {
        case "present":
            return Check(id: "usb", title: "USB power", detail: "VBUS is present.", severity: .ok)
        case "settling":
            return Check(id: "usb", title: "USB power", detail: "VBUS is still settling. Read again in a second.", severity: .note)
        case "absent":
            return Check(id: "usb", title: "USB power", detail: "Serial answers, but the firmware says VBUS is absent.", severity: .warning)
        default:
            return Check(id: "usb", title: "USB power", detail: "This firmware does not report VBUS.", severity: .note)
        }
    }

    private static func regulatorCheck(_ status: BandStatus) -> Check {
        guard let vdd = status.vddMillivolts else {
            return Check(id: "vdd", title: "Regulator", detail: "VDD was not reported.", severity: .note)
        }
        if (3000...3600).contains(vdd) {
            return Check(id: "vdd", title: "Regulator", detail: "VDD is \(vdd) mV. The 3.3 V rail looks alive.", severity: .ok)
        }
        return Check(id: "vdd", title: "Regulator", detail: "VDD is \(vdd) mV, outside the usual 3.0–3.6 V window.", severity: .warning)
    }

    private static func cellCheck(_ status: BandStatus) -> Check {
        guard let vddh = status.vddhMillivolts else {
            return Check(id: "vddh", title: "Cell voltage", detail: "VDDH was not reported.", severity: .note)
        }
        if vddh >= 4400 {
            return Check(id: "vddh", title: "Cell voltage", detail: "VDDH is \(vddh) mV. USB or a charger is feeding the pin, so this is not the cell voltage.", severity: .note)
        }
        if (2700..<4400).contains(vddh) {
            return Check(id: "vddh", title: "Cell voltage", detail: "VDDH is \(vddh) mV, in the cell range.", severity: .ok)
        }
        return Check(id: "vddh", title: "Cell voltage", detail: "VDDH is \(vddh) mV, which is too low to be a connected cell.", severity: .warning)
    }

    private static func batteryCheck(_ status: BandStatus) -> Check {
        switch status.batterySource {
        case .gauge:
            let voltage = status.voltageText.map { " Gauge voltage \($0)." } ?? ""
            return Check(id: "battery", title: "Battery", detail: "\(status.batteryPercent ?? 0)% from the MAX17048 gauge.\(voltage)", severity: .ok)
        case .estimate:
            return Check(id: "battery", title: "Battery", detail: "\(status.batteryPercent ?? 0)% is an estimate from the chip's supply pin, not the fuel gauge.", severity: .note)
        case .unknown:
            if let vddh = status.vddhMillivolts, vddh >= 4400 {
                return Check(id: "battery", title: "Battery", detail: "Percent is unknown. That is expected while USB is powering the board.", severity: .note)
            }
            return Check(id: "battery", title: "Battery", detail: "Percent is unknown, and VDDH is not high enough to explain it as USB power.", severity: .warning)
        case .unreported:
            return Check(id: "battery", title: "Battery", detail: "This firmware does not report a battery percent.", severity: .note)
        }
    }

    private static func gaugeCheck(_ status: BandStatus) -> Check {
        guard let gauge = status.max17048 else {
            return Check(id: "gauge", title: "Fuel gauge", detail: "No gauge field in this status line.", severity: .note)
        }
        if gauge == "unavailable" {
            let failures = status.gaugeFailures ?? 0
            return Check(id: "gauge", title: "Fuel gauge", detail: "No MAX17048 on this board. Expected for these dev boards. Failed probes: \(failures).", severity: .note)
        }
        if gauge == "detected" && status.batterySource != .gauge {
            return Check(id: "gauge", title: "Fuel gauge", detail: "The chip answered once, but there is no fresh percent.", severity: .warning)
        }
        return Check(id: "gauge", title: "Fuel gauge", detail: "MAX17048 version \(gauge).", severity: .ok)
    }

    private static func heartCheck(_ status: BandStatus) -> Check {
        let idle = status.state == "STANDBY" || status.state == "INJECT" || status.state == nil
        if idle && status.heartOn == false && (status.bpm == 0 || status.bpm == nil) {
            return Check(id: "heart", title: "Heart sensor", detail: "Off. The sensor only runs during SOS, so this is normal in \(status.state?.lowercased() ?? "this state"). Last reading: \(bpmText(status.bpm)). Age: \(heartAgeText(status)).", severity: .ok)
        }
        if status.heartMode == "fault" || (status.state == "ACTIVE" && status.bpm == 255) {
            return Check(id: "heart", title: "Heart sensor", detail: "The sensor is reporting a malfunction. \(detailTail(status))", severity: .problem)
        }
        if status.bpm == 255 && status.heartMode == nil {
            return Check(id: "heart", title: "Heart sensor", detail: "BPM byte is 255 (malfunction). This firmware does not report enough sensor detail to say more.", severity: .warning)
        }
        if status.bpm == 254 {
            return Check(id: "heart", title: "Heart sensor", detail: "The sensor works and sees no skin. That is low signal, not a dead sensor.", severity: .note)
        }
        if status.state == "ACTIVE" && status.heartOn == true {
            return Check(id: "heart", title: "Heart sensor", detail: "Confirmed present. Mode \(status.heartMode ?? "unreported"). \(bpmText(status.bpm)).", severity: .ok)
        }
        if status.state == "ACTIVE" {
            return Check(id: "heart", title: "Heart sensor", detail: "SOS is on and the sensor is not confirmed. Mode \(status.heartMode ?? "unreported"). \(bpmText(status.bpm)).", severity: .warning)
        }
        return Check(id: "heart", title: "Heart sensor", detail: "\(bpmText(status.bpm)). Mode \(status.heartMode ?? "unreported").", severity: .note)
    }

    private static func detailTail(_ status: BandStatus) -> String {
        var parts: [String] = []
        if let last = status.heartLast { parts.append("last fault \(last)") }
        if let strikes = status.heartStrikes { parts.append("strikes \(strikes)") }
        return parts.joined(separator: ", ")
    }

    private static func heartBusCheck(_ status: BandStatus) -> Check {
        let timeouts = status.i2cTimeouts
        let failures = status.heartI2CFailures
        if timeouts == nil && failures == nil {
            return Check(id: "i2c", title: "Sensor bus", detail: "This firmware does not report I2C faults.", severity: .note)
        }
        let timeoutCount = timeouts ?? 0
        let failureCount = failures ?? 0
        if timeoutCount == 0 && failureCount == 0 {
            return Check(id: "i2c", title: "Sensor bus", detail: "No I2C timeouts or heart-sensor bus failures since boot.", severity: .ok)
        }
        return Check(id: "i2c", title: "Sensor bus", detail: "\(failureCount) heart-sensor bus failures, \(timeoutCount) I2C timeouts. The gauge and the heart sensor share this bus.", severity: .problem)
    }

    private static func scanCheck(_ status: BandStatus) -> Check {
        switch status.scanning {
        case 1:
            return Check(id: "scan", title: "Radio listen", detail: "Scanning. Wake sniff \(status.wakeSniff ?? "unreported").", severity: .ok)
        case 0:
            return Check(id: "scan", title: "Radio listen", detail: "Not scanning, so it will not hear a neighbour SOS.", severity: .warning)
        default:
            return Check(id: "scan", title: "Radio listen", detail: "Not reported.", severity: .note)
        }
    }

    private static func ledCheck(_ status: BandStatus) -> Check {
        guard let led = status.led else {
            return Check(id: "led", title: "Development LED", detail: "Not reported by this firmware.", severity: .note)
        }
        let audible = status.feedback != "development-led" && status.feedback != nil
        if led == "held-low" {
            return Check(id: "led", title: "Development LED", detail: "Held low. It is not drawing current.", severity: .ok)
        }
        if led == "LIT" && audible {
            return Check(id: "led", title: "Development LED", detail: "The LED is on. Audible builds must keep this pin low.", severity: .problem)
        }
        if led == "LIT" {
            return Check(id: "led", title: "Development LED", detail: "The LED is on. The protoboard rule is that it must never light.", severity: .problem)
        }
        if led == "input" {
            return Check(id: "led", title: "Development LED", detail: "The pin is an input, so it can float.", severity: .warning)
        }
        return Check(id: "led", title: "Development LED", detail: led, severity: .note)
    }

    private static func actuatorCheck(_ status: BandStatus) -> Check {
        guard status.outputOn != nil || status.feedback != nil else {
            return Check(id: "actuator", title: "Buzzer", detail: "Not reported.", severity: .note)
        }
        if status.testTone == "active" {
            return Check(id: "actuator", title: "Buzzer", detail: "A test pulse is running. \(status.feedback ?? "") on \(status.feedbackPin ?? "an unreported pin").", severity: .note)
        }
        if status.outputOn == true {
            return Check(id: "actuator", title: "Buzzer", detail: "The gate is on while no test pulse is running.", severity: .warning)
        }
        let mode = status.feedback ?? "unreported mode"
        let pin = status.feedbackPin ?? "unreported pin"
        return Check(id: "actuator", title: "Buzzer", detail: "\(mode), pin \(pin), output off.", severity: .ok)
    }

    private static func dcdcCheck(_ status: BandStatus) -> Check {
        guard let reg1 = status.dcdcReg1, let reg0 = status.dcdcReg0 else {
            return Check(id: "dcdc", title: "DC/DC", detail: "Not reported.", severity: .note)
        }
        if reg1 == 0 && reg0 == 0 {
            return Check(id: "dcdc", title: "DC/DC", detail: "Both regulators accepted DC/DC mode.", severity: .ok)
        }
        return Check(id: "dcdc", title: "DC/DC", detail: "Codes \(reg1)/\(reg0). DC/DC did not fully enable. A clone without the inductors does this.", severity: .warning)
    }

    private static func resetCheck(_ status: BandStatus) -> Check {
        guard let reason = status.resetReason else {
            return Check(id: "reset", title: "Last reset", detail: "Not reported.", severity: .note)
        }
        if reason == 0 {
            return Check(id: "reset", title: "Last reset", detail: "Power-on or brown-out.", severity: .note)
        }
        var names: [String] = []
        if reason & 0x1 != 0 { names.append("reset pin") }
        if reason & 0x2 != 0 { names.append("watchdog") }
        if reason & 0x4 != 0 { names.append("software reset") }
        if reason & 0x8 != 0 { names.append("lockup") }
        if reason & 0x10000 != 0 { names.append("GPIO wake") }
        let label = names.isEmpty ? "code 0x\(String(reason, radix: 16))" : names.joined(separator: ", ")
        let severity: CheckSeverity = (reason & 0xA) != 0 ? .warning : .note
        return Check(id: "reset", title: "Last reset", detail: "\(label) (0x\(String(reason, radix: 16))).", severity: severity)
    }
}

enum ResetReason {
    static func text(_ reason: UInt32) -> String {
        if reason == 0 { return "power-on or brown-out" }
        var names: [String] = []
        if reason & 0x1 != 0 { names.append("reset pin") }
        if reason & 0x2 != 0 { names.append("watchdog") }
        if reason & 0x4 != 0 { names.append("software reset") }
        if reason & 0x8 != 0 { names.append("lockup") }
        return names.isEmpty ? "0x\(String(reason, radix: 16))" : names.joined(separator: ", ")
    }
}
