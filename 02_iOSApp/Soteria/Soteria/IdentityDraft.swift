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
    var birthday:  Date   = IdentityDraft.defaultBirthday
    var gender:    Gender = .masculine
    var socialSecurityNumber: String = ""   // optional 5th wire field
    // The 6th wire field was the blood type; removed by decision D3
    // (2026-09-25). It is written as an always-empty placeholder — see payload().
    var predispositions: String = ""        // optional 7th wire field (Vorerkrankungen)
    var emergencyContact: String = ""       // optional 8th wire field (name + number)

    /// GDPR Art. 6(1)(a)/9(2)(a) consent, taken from the wearer at enrolment.
    /// Deliberately NOT a wire field: the band's identity slot is capped at
    /// 192 B by the BNDI fragment header and adding a field would be a
    /// lock-step contract change across firmware + both scanners for a value
    /// no rescuer reads. It gates the Inject button in the app instead, and
    /// is reset to `false` after every successful write so the NEXT wearer
    /// enrolled on the same band has to give consent again.
    var consentGiven: Bool = false

    /// Computed ONCE per process, not per init: the form binding hands out a
    /// fresh `IdentityDraft()` for every row without a draft, and a per-init
    /// `Date()` made two such drafts never compare equal — which defeated
    /// `InjectBandRow`'s Equatable shield for every never-opened row (every
    /// scanner publish and every keystroke re-rendered all of them, plus two
    /// calendar calls per row per comparison).
    static let defaultBirthday: Date =
        Calendar.current.date(byAdding: .year, value: -30, to: Date()) ?? Date()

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

    /// Firmware-side IDENTITY_MAX: writes longer than this are truncated by
    /// the band (possibly mid-field), so we refuse to send them at all.
    /// 192 since v1.14 (was 96) — the ceiling is the mesh's "BNDI" fragment
    /// header, whose 4-bit fragment-count field caps identity at 15 × 13 B.
    static let maxPayloadBytes = 192

    /// `|` is the wire delimiter — it must never appear inside a field, or
    /// every later field shifts and the Find-side parser fails on the age,
    /// leaving the rescuer staring at "Loading personal data…" forever.
    private static func sanitized(_ s: String) -> String {
        // Line breaks too: the multi-line text fields (predispositions,
        // emergency contact) insert them on Return, and a newline inside a
        // field reaches the wire and then the Markdown people report, where
        // it ends the list item early and lets "# …" render as a heading.
        s.replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pipe-delimited wire format:
    /// `"<First> <Last>|<Age>|<Gender>|<YYYY-MM-DD>|<SSN>||<Predispositions>|<Contact>"`.
    /// The birthday is the 4th field; fields 5, 7 and 8 (SSN, predispositions,
    /// emergency contact) are optional. Field 6 was the blood type and is
    /// RESERVED since decision D3 (2026-09-25): always empty, so predispositions
    /// and contact keep positions 7 and 8 for every deployed parser (an older
    /// app reads the empty slot as "blood type not recorded"), and the band
    /// firmware blanks it on write and migrates stored records. A blank field
    /// with a filled one AFTER it is written as an empty placeholder so every
    /// value keeps its wire position; trailing blanks are dropped entirely. The
    /// Find side reads each field when present and non-empty, and falls back to
    /// the shorter shapes for identities from older builds.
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
        // stray `|` can't shift the wire layout. Field 6 is the reserved,
        // always-empty former blood-type slot.
        var tail = [Self.sanitized(socialSecurityNumber),
                    "",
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
    //
    // Deliberately consent-blind: this is the ENCODING question ("do these
    // fields fit on the band?"), and InjectBandRow.draftTooLong subtracts it
    // from "names are filled in" to decide whether to show the too-long
    // warning. Folding consent in here would make an unchecked box read as
    // "this data is too long".
    var isValid: Bool { payload() != nil }

    /// The gate the Inject button actually uses: the draft must encode AND
    /// the wearer must have consented. Keep these two questions separate —
    /// see `isValid`.
    var isReadyToInject: Bool { consentGiven && isValid }
}
