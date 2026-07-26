//
//  InjectView.swift
//  Soteria — Inject mode
//
//  The former Soteria Inject app's main screen, absorbed into Soteria. The
//  top-left title is the mode switch: tapping "Inject" opens the same
//  Find/Inject picker that Find mode's title offers, so the operator flips
//  between the rescue surface and this setup surface in place.
//
//  Same look as the Find list. Tapping a band expands it into a form
//  (First Name / Last Name / Birthday / Gender / Social No. / Blood Type /
//  Predispositions / Emergency Contact) plus state-aware buttons:
//
//    STANDBY: form hidden behind a "Start Injection" wake action — STANDBY's
//             slow adv interval would make a direct write painfully slow.
//    INJECT:  form + Inject button enabled, Cancel button alongside.
//    ACTIVE:  SOS lockout — no identity form. A confirmed RST action sends
//             CMD_STANDBY and clears the band's durable SOS latch.
//
//  After a successful write while in INJECT the band auto-returns to STANDBY;
//  the UI flips back to the "Start Injection" CTA via the band's next adv.
//
//  State ownership: the InjectScanner and the drafts dictionary live in
//  ContentView (they must survive Find↔Inject mode flips — a half-typed
//  wearer form must not vanish because the operator peeked at the Find list).
//  Expansion/collapse state is cosmetic and intentionally stays local.
//

import SwiftUI
import CoreBluetooth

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

struct InjectModeView: View {
    @ObservedObject var scanner: InjectScanner
    @Binding var mode: AppMode
    @Binding var drafts: [UUID: IdentityDraft]
    // Section collapse (v1.4, user request): every class is collapsible with
    // the same plain-text header design as Find's Unreachable section. Only
    // Open — the bands the operator came here to configure — starts expanded;
    // SOS and Injected start collapsed.
    @State private var showSOS = false
    @State private var showOpen = true
    @State private var showInjected = false
    @State private var sortOption: BandSortOption = .signal
    @State private var expandedBands: Set<UUID> = []
    @State private var clearConfirmationBandID: UUID?
    @State private var resetConfirmationBandID: UUID?

    // Inject mode is a setup tool, not a tracker — a band that drifts out
    // of range mid-setup just disappears. Unlike the Find list, there's no
    // value in surfacing "last seen 4 m ago" for a band the user can't act on
    // anyway.
    // Open: reachable, no identity in NVS — the bands the user came here to
    // configure. Top of the list, expanded by default.
    private var sosBands: [InjectBand] {
        sortedBands(scanner.bands.filter { $0.isReachable && $0.state == .active })
    }
    private var openBands: [InjectBand] {
        sortedBands(scanner.bands.filter { $0.isReachable && $0.state != .active && !$0.hasIdentity })
    }
    // Injected: reachable, identity already stored. Collapsed by default so a
    // long list of done bands doesn't crowd the open ones.
    private var injectedBands: [InjectBand] {
        sortedBands(scanner.bands.filter { $0.isReachable && $0.state != .active && $0.hasIdentity })
    }

    /// The user's chosen sort, applied within each section. Same control as
    /// the Find page minus Pulse — an Inject band never carries a BPM (the
    /// HR sensor only runs in ACTIVE and this scanner doesn't parse it).
    /// Name tie-break so equal-RSSI bands can't swap rows between publishes.
    private func sortedBands(_ bands: [InjectBand]) -> [InjectBand] {
        bands.sorted { lhs, rhs in
            switch sortOption {
            case .id:
                return lhs.name < rhs.name
            case .signal, .pulse:   // .pulse is never offered on this page
                if lhs.rssi != rhs.rssi { return lhs.rssi > rhs.rssi }
                return lhs.name < rhs.name
            }
        }
    }

    var body: some View {
        NavigationStack {
            content
                // The mode backdrop lives BEHIND this surface at the root of
                // ContentView.body (v1.13.2) — the navigation container must
                // stay transparent so it shows through (matches Find mode).
                .containerBackground(Color.clear, for: .navigation)
                // No navigation title (v6.0.5): the top-left AppModeSwitcher
                // bubble already names the mode (matches Find mode).
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    // Top-left mode switch, same bubble as Find mode (see
                    // AppModeSwitcher for the iOS 26 title-menu gotcha).
                    // The toolbar row is stagger index 0 of the depth-push
                    // entrance (every bubble rises together).
                    ToolbarItem(placement: .topBarLeading) {
                        AppModeSwitcher(mode: $mode)
                            .depthEntrance(0, mode: .inject)
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        // Same sort bubble as the Find page (v1.4), minus the
                        // Pulse option — see sortedBands.
                        BandSortMenu(sortOption: $sortOption,
                                     options: [.id, .signal])
                            .depthEntrance(0, mode: .inject)
                        // Morphs open from the toolbar bubble (same treatment as
                        // the Find page's share/SOS controls) instead of a modal
                        // alert.
                        Menu {
                            Section("Clear all bands and restart the scan? Draft form data is kept.") {
                                Button(role: .destructive) {
                                    expandedBands.removeAll()
                                    scanner.refresh()
                                } label: {
                                    Label("Refresh list", systemImage: "arrow.clockwise")
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(.primary)
                        }
                        .menuOrder(.fixed)
                        .tint(.primary)
                        .accessibilityLabel("Refresh list")
                        .depthEntrance(0, mode: .inject)
                    }
                }
                .alert(
                    "Clear injected data?",
                    isPresented: Binding(
                        get: { clearConfirmationBandID != nil },
                        set: { if !$0 { clearConfirmationBandID = nil } }
                    ),
                    presenting: clearConfirmationBandID.flatMap { id in
                        scanner.bands.first(where: { $0.id == id })
                    }
                ) { band in
                    Button("Cancel", role: .cancel) {}
                    Button("Clear", role: .destructive) {
                        scanner.clear(band: band)
                    }
                } message: { band in
                    Text("This wipes the wearer's data on \(band.name). The band will return to the Open section.")
                }
                .alert(
                    "Reset SOS state?",
                    isPresented: Binding(
                        get: { resetConfirmationBandID != nil },
                        set: { if !$0 { resetConfirmationBandID = nil } }
                    ),
                    presenting: resetConfirmationBandID.flatMap { id in
                        scanner.bands.first(where: { $0.id == id })
                    }
                ) { band in
                    Button("Cancel", role: .cancel) {}
                    Button("Reset to STBY", role: .destructive) {
                        scanner.resetSOS(band: band)
                    }
                } message: { band in
                    Text("This is the second confirmation. \(band.name) will leave SOS mode and its saved SOS state will be cleared.")
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if scanner.state != .poweredOn {
            statusView
        } else if sosBands.isEmpty && openBands.isEmpty && injectedBands.isEmpty {
            // We only show reachable bands now (the unreachable section is
            // gone), so the empty state has to track *visible* bands rather
            // than scanner.bands — otherwise a list that's "full of nothing"
            // would render as a blank screen once every band drifts away.
            emptyView
        } else {
            bandsList
        }
    }

    private var bandsList: some View {
        let open = openBands
        let sos = sosBands
        let injected = injectedBands
        // Depth-push stagger indices: a running top-to-bottom count over
        // what is actually on screen (headers + rows), continuing from the
        // toolbar row's index 0.
        let openHeaderIdx = 1
        let openRowBase = openHeaderIdx + (open.isEmpty ? 0 : 1)
        let sosHeaderIdx = openRowBase + (showOpen ? open.count : 0)
        let sosRowBase = sosHeaderIdx + (sos.isEmpty ? 0 : 1)
        let injectedHeaderIdx = sosRowBase + (showSOS ? sos.count : 0)
        let injectedRowBase = injectedHeaderIdx + (injected.isEmpty ? 0 : 1)
        // The mode backdrop lives at the root of ContentView.body
        // (modeBackdropBase, v1.13.2), behind this surface.
        return ZStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    // Open leads (v1.4, user request): injecting is the job of
                    // this page, so the bands still to be configured sit on
                    // top and are the only section expanded by default.
                    if !open.isEmpty {
                        SoteriaSectionHeader(title: "Open", icon: "tray.fill",
                                             count: open.count,
                                             color: SoteriaDesign.normal,
                                             isExpanded: $showOpen)
                            .depthEntrance(openHeaderIdx, mode: .inject)
                        if showOpen {
                            ForEach(Array(open.enumerated()),
                                    id: \.element.id) { offset, band in
                                bandRow(for: band).soteriaBandBubble()
                                    .depthEntrance(openRowBase + offset, mode: .inject)
                            }
                        }
                    }

                    if !sos.isEmpty {
                        // Text-only header by request — no "sos" symbol.
                        SoteriaSectionHeader(title: "SOS", count: sos.count,
                                             color: SoteriaDesign.emergency,
                                             isExpanded: $showSOS)
                            .depthEntrance(sosHeaderIdx, mode: .inject)
                        if showSOS {
                            ForEach(Array(sos.enumerated()),
                                    id: \.element.id) { offset, band in
                                bandRow(for: band).soteriaBandBubble()
                                    .depthEntrance(sosRowBase + offset, mode: .inject)
                            }
                        }
                    }

                    if !injected.isEmpty {
                        // Blue = completed state per the palette.
                        SoteriaSectionHeader(title: "Injected",
                                             icon: "checkmark.circle.fill",
                                             count: injected.count,
                                             color: SoteriaDesign.normal,
                                             isExpanded: $showInjected)
                            .depthEntrance(injectedHeaderIdx, mode: .inject)

                        if showInjected {
                            ForEach(Array(injected.enumerated()),
                                    id: \.element.id) { offset, band in
                                bandRow(for: band).soteriaBandBubble()
                                    .depthEntrance(injectedRowBase + offset, mode: .inject)
                            }
                        }
                    }
                }
                .padding(.horizontal, SoteriaDesign.pagePadding)
                .padding(.vertical, 12)
            }
        }
    }

    private func bandRow(for band: InjectBand) -> some View {
        InjectBandRow(
            band: band,
            isExpanded: expandedBands.contains(band.id),
            draft: bindingForDraft(band.id),
            injectionStatus: scanner.injectionStatus[band.id] ?? .idle,
            onTap: { toggleExpand(band.id) },
            onPing:           { scanner.ping(band: band) },
            onStartInjection: { scanner.wakeForInject(band: band) },
            onCancel:         { scanner.cancelInject(band: band) },
            onInject:         { inject(band: band) },
            onClear:          { clearConfirmationBandID = band.id },
            onResetSOS:       { resetConfirmationBandID = band.id }
        )
    }

    private func bindingForDraft(_ id: UUID) -> Binding<IdentityDraft> {
        Binding(
            get: { self.drafts[id] ?? IdentityDraft() },
            set: { newValue in
                self.drafts[id] = newValue
                // Editing the form after a result clears that result, so the
                // user isn't told their *previous* inject succeeded while
                // staring at fresh, unsent input.
                switch self.scanner.injectionStatus[id] ?? .idle {
                case .success, .failed:
                    self.scanner.clearStatus(for: id)
                default:
                    break
                }
            }
        )
    }

    private func toggleExpand(_ id: UUID) {
        if expandedBands.contains(id) {
            expandedBands.remove(id)
        } else {
            expandedBands.insert(id)
            if drafts[id] == nil { drafts[id] = IdentityDraft() }
        }
    }

    private func inject(band: InjectBand) {
        let draft = drafts[band.id] ?? IdentityDraft()
        guard let payload = draft.payload() else { return }
        scanner.inject(band: band, payload: payload)
    }

    private var statusView: some View {
        ZStack {
            ContentUnavailableView(
                stateLabel,
                systemImage: "antenna.radiowaves.left.and.right.slash",
                description: Text(stateDescription)
            )
        }
    }

    private var emptyView: some View {
        ZStack {
            ContentUnavailableView(
                "Searching for bands…",
                systemImage: "dot.radiowaves.left.and.right",
                description: Text("Make sure a band is powered on and nearby.")
            )
        }
    }

    private var stateLabel: String {
        switch scanner.state {
        case .poweredOff:   return "Bluetooth is off"
        case .unauthorized: return "Bluetooth permission denied"
        case .unsupported:  return "Bluetooth not supported"
        case .resetting:    return "Bluetooth resetting…"
        case .unknown:      return "Starting Bluetooth…"
        case .poweredOn:    return "Ready"
        @unknown default:   return "Unknown state"
        }
    }

    private var stateDescription: String {
        switch scanner.state {
        case .poweredOff:   return "Turn Bluetooth on in Control Center to scan for bands."
        case .unauthorized: return "Enable Bluetooth access for Soteria in Settings."
        default:            return ""
        }
    }
}

// MARK: - Band row

// Equatable so SwiftUI diffs rows by value instead of falling back to
// reflection: the closure properties defeat the automatic comparison, which
// made EVERY row re-evaluate its body on EVERY scanner publish and on every
// keystroke into any row's form. The callbacks are excluded from == on
// purpose — they only capture band ids and live scanner/state references, so
// a retained older closure behaves identically.
private struct InjectBandRow: View, Equatable {
    let band: InjectBand
    let isExpanded: Bool
    @Binding var draft: IdentityDraft
    let injectionStatus: InjectionStatus
    let onTap: () -> Void
    let onPing: () -> Void
    let onStartInjection: () -> Void
    let onCancel: () -> Void
    let onInject: () -> Void
    let onClear: () -> Void
    let onResetSOS: () -> Void

    static func == (lhs: InjectBandRow, rhs: InjectBandRow) -> Bool {
        lhs.band.isDisplayEquivalent(to: rhs.band)
            && lhs.isExpanded == rhs.isExpanded
            && lhs.injectionStatus == rhs.injectionStatus
            && lhs.draft == rhs.draft
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            mainRow
            if isExpanded {
                Divider()
                injectForm
                    .padding(.leading, 4)
                    .padding(.top, 4)
            }
        }
        .padding(.vertical, 4)
        .opacity(band.isReachable ? 1.0 : 0.5)
        .contentShape(Rectangle())
        // One transaction for the whole toggle: the row growing, the form
        // appearing, and the chevron turning all animate together. The
        // chevron used to carry its own .animation(value:) modifier — which
        // also animated its POSITION, so it slid to its new frame while the
        // rest of the row snapped instantly (the "jumping pointer"). Same fix
        // as the Find page's BandRow.
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { onTap() }
        }
    }

    // MARK: header (matches the Find page's layout, plus an INJECT badge)

    private var mainRow: some View {
        HStack(spacing: 12) {
            VStack(spacing: 2) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.title2)
                    .foregroundStyle(signalColor)
                signalLabel
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(signalTextColor)
                    .fixedSize()
            }
            .frame(width: 56)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text("ID")
                            .foregroundStyle(.secondary)
                            .fontWeight(.bold)
                        Text(serialNumber)
                    }
                    .font(.headline)
                    .lineLimit(1)
                    stateBadge
                }
                bottomRow
            }

            Spacer()

            // Ping — locate-this-band. Works in any state (firmware allows
            // CMD_BLINK from STANDBY/INJECT/ACTIVE). Hidden on unreachable
            // bands since the write would just sit in the queue forever.
            if band.isReachable {
                // Same 36 pt glass circle as the Find page's bell (v1.4) —
                // the two rows sit side by side across a mode flip, so a
                // smaller bell here read as a different control.
                Button(action: onPing) {
                    Image(systemName: "bell.fill")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(SoteriaDesign.normal)
                .accessibilityLabel("Ping \(band.name)")
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
        }
    }

    @ViewBuilder
    private var stateBadge: some View {
        switch band.state {
        case .active:
            Image(systemName: "sos")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(SoteriaDesign.emergency)
                .accessibilityLabel("Emergency mode")
        case .inject:
            // Same size as the STBY badge — a smaller INJECT read as a
            // different kind of label, not a sibling state.
            Text("INJECT")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(SoteriaDesign.normal)
                .accessibilityLabel("Inject mode")
        case .standby, .unknown:
            Text("STBY")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.secondary)
                .accessibilityLabel("Standby mode")
        }
    }

    // MARK: form

    @ViewBuilder
    private var injectForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The form fields stay hidden until the band confirms it's actually
            // in INJECT (or already in ACTIVE/SOS). Showing the inputs while
            // the band is still asleep would invite the user to type into a
            // textbox attached to a device they can't actually write to yet.
            if showFormFields {
                VStack(alignment: .leading, spacing: 8) {
                    labeledField("First Name") {
                        TextField("e.g. Max", text: $draft.firstName)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            .textContentType(.givenName)
                    }
                    labeledField("Last Name") {
                        TextField("e.g. Mustermann", text: $draft.lastName)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            .textContentType(.familyName)
                    }
                    labeledField("Birthday") {
                        DatePicker("",
                                   selection: $draft.birthday,
                                   in: ...Date(),
                                   displayedComponents: .date)
                            .labelsHidden()
                            .datePickerStyle(.compact)
                    }
                    labeledField("Gender") {
                        Picker("", selection: $draft.gender) {
                            ForEach(IdentityDraft.Gender.allCases) { g in
                                Text(g.displayLabel).tag(g)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    labeledField("Social No.") {
                        TextField("e.g. 123-45-6789", text: $draft.socialSecurityNumber)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    labeledField("Blood Type") {
                        Picker("", selection: $draft.bloodType) {
                            ForEach(IdentityDraft.BloodType.allCases) { b in
                                Text(b.displayLabel).tag(b)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }
                    labeledField("Predispositions") {
                        // Vorerkrankungen — free text, comma-separated. Grows
                        // to a few lines; the 192-byte cap is the real limit.
                        TextField("e.g. diabetes, pacemaker",
                                  text: $draft.predispositions, axis: .vertical)
                            .lineLimit(1...3)
                            .autocorrectionDisabled()
                    }
                    labeledField("Emergency Contact") {
                        TextField("e.g. Anna Huber +49 170 1234567",
                                  text: $draft.emergencyContact, axis: .vertical)
                            .lineLimit(1...2)
                            .autocorrectionDisabled()
                    }
                }
            }

            actionButtons

            // Names are filled in but the UTF-8 payload exceeds the band's
            // 192-byte identity slot — say so instead of leaving the Inject
            // button mysteriously disabled.
            if showFormFields, draftTooLong {
                Text("This data is too long to fit on the band — shorten a field to inject.")
                    .font(.caption)
                    .foregroundStyle(SoteriaDesign.emergency)
            }

            if let detail = statusDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(statusDetailColor)
            }
        }
    }

    private var showFormFields: Bool {
        switch band.state {
        case .inject:            return true
        case .active:            return false   // SOS lockout — see actionButtons
        case .standby, .unknown: return false
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch band.state {
        case .standby, .unknown:
            // STBY: a single CTA to wake the band. Inject is intentionally
            // hidden — a direct write here would block ~10 s on adv discovery.
            Button(action: onStartInjection) {
                HStack {
                    startInjectionIcon
                    Text(startInjectionLabel)
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.glassProminent)
            .tint(SoteriaDesign.normal)
            .disabled(!canWake)

        case .inject:
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    Button(action: onCancel) {
                        Text("Cancel")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.glass)
                    .tint(.secondary)
                    .disabled(isCancelling)

                    Button(action: onInject) {
                        HStack {
                            injectIcon
                            Text(injectLabel)
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(injectTint)
                    .disabled(!canInject)
                }
                // Clear sits on its own row, destructive-tinted, so it's
                // visually distinct from "go back to standby" (Cancel) and
                // "update the data" (Inject). Only meaningful when there's
                // something to wipe.
                if band.hasIdentity {
                    Button(role: .destructive, action: onClear) {
                        HStack {
                            Image(systemName: "trash")
                            Text("Clear injected data")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.glass)
                    .tint(SoteriaDesign.emergency)
                    .disabled({
                        if case .sending = injectionStatus { return true }
                        return false
                    }())
                }
            }

        case .active:
            // SOS lockout. The wearer's identity must not change while a
            // rescue is in progress — both the firmware (id_access_cb returns
            // WRITE_NOT_PERMITTED in ACTIVE) and this UI enforce that. No
            // identity form. RST is the one allowed action and requires the
            // second confirmation owned by InjectModeView.
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(SoteriaDesign.emergency)
                    Text("Injection is locked while the band is in SOS mode.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Button(role: .destructive, action: onResetSOS) {
                    HStack {
                        if case .resettingSOS = injectionStatus {
                            ProgressView().controlSize(.small)
                        }
                        Text("RST")
                            .fontWeight(.bold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.glass)
                .tint(SoteriaDesign.emergency)
                .disabled({
                    if case .resettingSOS = injectionStatus { return true }
                    return !band.isReachable
                }())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private func labeledField<Content: View>(_ label: String,
                                              @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: button labels / state

    // Both names present, yet the draft won't encode — the only remaining
    // cause is the 192-byte payload cap.
    private var draftTooLong: Bool {
        !draft.firstName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.lastName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.isValid
    }

    private var canWake: Bool {
        guard band.isReachable else { return false }
        if case .waking = injectionStatus { return false }
        return true
    }

    private var canInject: Bool {
        guard band.isReachable, draft.isValid else { return false }
        if case .sending = injectionStatus { return false }
        return true
    }

    private var isCancelling: Bool {
        if case .cancelling = injectionStatus { return true }
        return false
    }

    private var startInjectionLabel: String {
        switch injectionStatus {
        case .waking:       return "Waking…"
        case .failed:       return "Retry start"
        default:            return "Start Injection"
        }
    }

    @ViewBuilder
    private var startInjectionIcon: some View {
        switch injectionStatus {
        case .waking:
            ProgressView()
                .controlSize(.small)
                .tint(.white)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
        default:
            Image(systemName: "bolt.fill")
        }
    }

    private var injectLabel: String {
        switch injectionStatus {
        case .sending:      return "Injecting…"
        case .success:      return "Injected"
        case .failed:       return "Retry inject"
        default:            return "Inject"
        }
    }

    @ViewBuilder
    private var injectIcon: some View {
        switch injectionStatus {
        case .sending:
            ProgressView()
                .controlSize(.small)
                .tint(.white)
        case .success:
            Image(systemName: "checkmark.circle.fill")
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
        default:
            Image(systemName: "syringe.fill")
        }
    }

    private var injectTint: Color {
        switch injectionStatus {
        case .failed:  return SoteriaDesign.emergency
        default:       return SoteriaDesign.normal
        }
    }

    // DateFormatter construction is expensive and statusDetail re-evaluates
    // on every render of an expanded row — build the formatter once.
    private static let savedAtFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .medium
        return f
    }()

    private var statusDetail: String? {
        switch injectionStatus {
        case .failed(let reason):
            return reason
        case .success(let at):
            return "Saved to band at \(Self.savedAtFormatter.string(from: at))"
        case .waking:
            // 12 s per attempt + automatic retries (v1.5.1) — be honest
            // about the worst case so the operator doesn't re-tap mid-retry.
            return "Waking the band — this can take up to a minute while it's asleep."
        case .cancelling:
            return "Returning band to standby…"
        case .resettingSOS:
            return "Clearing the saved SOS state and returning to standby…"
        default:
            return nil
        }
    }

    private var statusDetailColor: Color {
        switch injectionStatus {
        case .failed:  return SoteriaDesign.emergency
        case .success: return SoteriaDesign.normal
        default:       return .secondary
        }
    }

    // MARK: signal / battery helpers (matches the Find page)

    // The bars mapping lives on InjectBand so the scanner's
    // display-equivalence check and this row can never disagree.
    private var signalBars: Int { band.signalBars }

    private var signalColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return SignalScale.color(bars: signalBars)
    }

    private var signalTextColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return .primary
    }

    private var serialNumber: String {
        for prefix in ["SOTE-", "BAND-"] where band.name.hasPrefix(prefix) {
            return String(band.name.dropFirst(prefix.count))
        }
        return band.name
    }

    @ViewBuilder
    private var signalLabel: some View {
        if !band.isReachable {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(band.lastSeen)))
                Text(Self.formatDuration(elapsed))
            }
        } else if band.isLost {
            BlinkingDots()
        } else {
            Text("\(signalBars)/10")
        }
    }

    private var bottomRow: some View {
        HStack(spacing: 8) {
            batteryLabel
                .fixedSize()
        }
        .font(.caption.monospacedDigit())
    }

    @ViewBuilder
    private var batteryLabel: some View {
        if let pct = band.battery {
            HStack(spacing: 2) {
                Image(systemName: Self.batterySymbol(for: pct))
                    .foregroundStyle(batteryIconColor(for: pct))
                Text("\(pct)%")
                    .foregroundStyle(batteryTextColor)
            }
        }
    }

    private static func batterySymbol(for pct: Int) -> String {
        switch pct {
        case ..<13:  return "battery.0percent"
        case ..<38:  return "battery.25percent"
        case ..<63:  return "battery.50percent"
        case ..<88:  return "battery.75percent"
        default:     return "battery.100percent"
        }
    }

    // v6.1 traffic-light thresholds (keep in sync with the Find BandRow):
    // >50% green, 20–50% yellow, <20% red; grey when the band is lost.
    private func batteryIconColor(for pct: Int) -> Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        if pct > 50 { return .green }
        if pct >= 20 { return .yellow }
        return .red
    }

    private var batteryTextColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return .primary
    }

    static func formatDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        let minutes = s / 60
        let secs = s % 60
        if minutes < 60 { return "\(minutes)m \(secs)s" }
        let hours = minutes / 60
        let mins = minutes % 60
        if hours < 24 { return "\(hours)h \(mins)m" }
        let days = hours / 24
        let hrs = hours % 24
        return "\(days)d \(hrs)h"
    }
}

#Preview {
    InjectModeView(scanner: InjectScanner(),
                   mode: .constant(.inject),
                   drafts: .constant([:]))
}
