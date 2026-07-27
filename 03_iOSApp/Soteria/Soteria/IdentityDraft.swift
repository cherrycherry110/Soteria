//
//  IdentityDraft.swift
//  Soteria
//
//  Split out of InjectView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import Foundation

struct IdentityDraft: Equatable {
    var firstName: String = ""
    var lastName:  String = ""
    var birthday:  Date   = Calendar.current.date(byAdding: .year, value: -30, to: Date()) ?? Date()
    var gender:    Gender = .masculine
    var socialSecurityNumber: String = ""   // optional 5th wire field
    var bloodType: BloodType = .unknown     // optional 6th wire field
    var predispositions: String = ""        // optional 7th wire field (Vorerkrankungen)
    var emergencyContact: String = ""       // optional 8th wire field (name + number)

    enum Gender: String, CaseIterable, Identifiable {
        case masculine
        case feminine
        case other

        var id: String { rawValue }
        var displayLabel: String {
            switch self {
            case .masculine: return "Masculine"
            case .feminine:  return "Feminine"
            case .other:     return "Other"
            }
        }
    }

    /// ABO/Rh on the wire exactly as printed on a donor card ("A+" … "O-",
    /// ASCII hyphen). `.unknown` encodes as an empty field, which the Find
    /// side reads as "not recorded" — same convention as a blank SSN.
    enum BloodType: String, CaseIterable, Identifiable {
        case unknown = ""
        case aPos = "A+", aNeg = "A-"
        case bPos = "B+", bNeg = "B-"
        case abPos = "AB+", abNeg = "AB-"
        case oPos = "O+", oNeg = "O-"

        var id: String { rawValue }
        var displayLabel: String { self == .unknown ? "Unknown" : rawValue }
    }

    /// Firmware-side IDENTITY_MAX: writes longer than this are truncated by
    /// the band (possibly mid-field), so we refuse to send them at all.
    /// 192 since v1.14 (was 96) — the ceiling is the mesh's "BNDI" fragment
    /// header, whose 4-bit fragment-count field caps identity at 15 × 13 B.
    static let maxPayloadBytes = 192

    /// `|` is the wire delimiter — it must never appear inside a field, or
    /// every later field shifts and the Find-side parser fails on the age,
    /// leaving the rescuer staring at "Loading personal data…" forever.
    private static func sanitized(_ s: String) -> String {
        s.replacingOccurrences(of: "|", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pipe-delimited wire format:
    /// `"<First> <Last>|<Age>|<Gender>|<YYYY-MM-DD>|<SSN>|<Blood>|<Predispositions>|<Contact>"`.
    /// The birthday is the 4th field; fields 5–8 (SSN, blood type,
    /// predispositions, emergency contact) are optional. A blank field with a
    /// filled one AFTER it is written as an empty placeholder so every value
    /// keeps its wire position; trailing blanks are dropped entirely. The Find
    /// side reads each field when present and non-empty, and falls back to the
    /// shorter shapes for identities from older builds.
    ///
    /// The wire date must be locale/timezone-independent: always Gregorian
    /// (a phone set to e.g. the Buddhist calendar must not bake year 2569
    /// into the band) and always the calendar day the user actually picked
    /// (formatting the picker's local-time Date in UTC shifts it ±1 day at
    /// many offsets). So we take the local Gregorian Y-M-D components and
    /// write those digits directly. The Find-side parser decodes at UTC
    /// midnight and also displays in UTC, so the day round-trips exactly.
    /// Cached Gregorian calendar: Calendar creation goes through ICU and is
    /// measurably expensive, and payload() runs on every keystroke via
    /// isValid. Timezone is captured once at first use — a device timezone
    /// change mid-form-fill is not a case worth paying per-keystroke for.
    private static let gregorian: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }()

    func payload(now: Date = Date()) -> Data? {
        let trimmedFirst = Self.sanitized(firstName)
        let trimmedLast  = Self.sanitized(lastName)
        guard !trimmedFirst.isEmpty, !trimmedLast.isEmpty else { return nil }

        let fullName = "\(trimmedFirst) \(trimmedLast)"
        let gregorian = Self.gregorian
        let age = gregorian.dateComponents([.year], from: birthday, to: now).year ?? 0
        let comps = gregorian.dateComponents([.year, .month, .day], from: birthday)
        let isoBirthday = String(format: "%04d-%02d-%02d",
                                 comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
        var str = "\(fullName)|\(max(0, age))|\(gender.rawValue)|\(isoBirthday)"
        // Optional tail (fields 5–8). Each only costs wire bytes when the
        // operator filled something at or after its position: blanks before a
        // filled field become empty placeholders (position is meaning),
        // trailing blanks vanish. Free text is sanitized like the names so a
        // stray `|` can't shift the wire layout.
        var tail = [Self.sanitized(socialSecurityNumber),
                    bloodType.rawValue,
                    Self.sanitized(predispositions),
                    Self.sanitized(emergencyContact)]
        while let last = tail.last, last.isEmpty { tail.removeLast() }
        if !tail.isEmpty { str += "|" + tail.joined(separator: "|") }
        guard let data = str.data(using: .utf8),
              data.count <= Self.maxPayloadBytes else { return nil }
        return data
    }

    // payload() is the single source of truth for validity: non-empty names
    // AND the encoded result fits the band's 192-byte identity slot (names
    // with diacritics/emoji inflate in UTF-8).
    var isValid: Bool { payload() != nil }
}
