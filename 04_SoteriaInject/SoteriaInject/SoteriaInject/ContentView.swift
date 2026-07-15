//
//  ContentView.swift
//  SoteriaInject
//
//  Setup-side companion to Soteria. Same look. Tapping a band expands it
//  into a form (First Name / Last Name / Birthday / Gender) plus state-aware
//  buttons:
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

import SwiftUI
import CoreBluetooth

// Bump these by hand any time the app source is edited. The footer at the
// bottom of the main screen reads from here so the running build is always
// self-identifying.
enum BuildInfo {
    static let stage   = "ALPHA"
    static let version = "2.1"
    static let date    = "2026-07-15 22:41"
}

struct IdentityDraft: Equatable {
    var firstName: String = ""
    var lastName:  String = ""
    var birthday:  Date   = Calendar.current.date(byAdding: .year, value: -30, to: Date()) ?? Date()
    var gender:    Gender = .masculine
    var socialSecurityNumber: String = ""   // optional 5th wire field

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
    static let maxPayloadBytes = 96

    /// `|` is the wire delimiter — it must never appear inside a field, or
    /// every later field shifts and Soteria's parser fails on the age,
    /// leaving the rescuer staring at "Loading personal data…" forever.
    private static func sanitized(_ s: String) -> String {
        s.replacingOccurrences(of: "|", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Pipe-delimited wire format:
    /// `"<First> <Last>|<Age>|<Gender>|<YYYY-MM-DD>|<SSN>"`.
    /// The birthday is the 4th field and the social-security number an optional
    /// 5th (omitted entirely when blank); Soteria reads each when present and
    /// falls back to the shorter shapes for identities from older builds.
    ///
    /// The wire date must be locale/timezone-independent: always Gregorian
    /// (a phone set to e.g. the Buddhist calendar must not bake year 2569
    /// into the band) and always the calendar day the user actually picked
    /// (formatting the picker's local-time Date in UTC shifts it ±1 day at
    /// many offsets). So we take the local Gregorian Y-M-D components and
    /// write those digits directly. Soteria decodes at UTC midnight and
    /// also displays in UTC, so the day round-trips exactly.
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
        // SSN is optional: only occupy the 5th wire field (and its byte budget)
        // when the operator actually entered one. Sanitized like the names so a
        // stray `|` can't shift the wire layout.
        let trimmedSSN = Self.sanitized(socialSecurityNumber)
        if !trimmedSSN.isEmpty { str += "|\(trimmedSSN)" }
        guard let data = str.data(using: .utf8),
              data.count <= Self.maxPayloadBytes else { return nil }
        return data
    }

    // payload() is the single source of truth for validity: non-empty names
    // AND the encoded result fits the band's 96-byte identity slot (names
    // with diacritics/emoji inflate in UTF-8).
    var isValid: Bool { payload() != nil }
}

struct ContentView: View {
    @StateObject private var scanner = BLEScanner()
    @State private var showInjected = false   // collapsed by default — these
                                              //   bands are "done"
    @State private var expandedBands: Set<UUID> = []
    @State private var drafts: [UUID: IdentityDraft] = [:]
    @State private var clearConfirmationBandID: UUID?
    @State private var resetConfirmationBandID: UUID?

    // Soteria Inject is a setup tool, not a tracker — a band that drifts out
    // of range mid-setup just disappears. Unlike Soteria, there's no value in
    // surfacing "last seen 4 m ago" for a band the user can't act on anyway.
    // Open: reachable, no identity in NVS — the bands the user came here to
    // configure. Always visible.
    private var sosBands: [DiscoveredBand] {
        scanner.bands.filter { $0.isReachable && $0.state == .active }
    }
    private var openBands: [DiscoveredBand] {
        scanner.bands.filter { $0.isReachable && $0.state != .active && !$0.hasIdentity }
    }
    // Injected: reachable, identity already stored. Pushed into a collapsed
    // section so a long list of done bands doesn't crowd the open ones.
    private var injectedBands: [DiscoveredBand] {
        scanner.bands.filter { $0.isReachable && $0.state != .active && $0.hasIdentity }
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Inject")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        // Morphs open from the toolbar bubble (same treatment as
                        // Soteria's share/SOS controls) instead of a modal alert.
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
                .safeAreaInset(edge: .bottom, spacing: 0) { buildFooter }
        }
    }

    private var buildFooter: some View {
        HStack(spacing: 8) {
            Text(BuildInfo.stage)
                .font(.caption2.weight(.bold))
                .foregroundStyle(SoteriaDesign.normal)
            Text("v\(BuildInfo.version)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
            Text(BuildInfo.date)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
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
        ZStack {
            SoteriaBackdrop()
            ScrollView {
                LazyVStack(spacing: 12) {
                    if !sosBands.isEmpty {
                        sectionHeader("SOS", icon: "sos", count: sosBands.count,
                                      color: SoteriaDesign.emergency)
                        ForEach(sosBands) { band in
                            bandRow(for: band).soteriaBandBubble()
                        }
                    }

                    if !openBands.isEmpty {
                        sectionHeader("Open", icon: "tray.fill", count: openBands.count,
                                      color: SoteriaDesign.normal)
                        ForEach(openBands) { band in
                            bandRow(for: band).soteriaBandBubble()
                        }
                    }

                    if !injectedBands.isEmpty {
                        Button {
                            withAnimation(.smooth(duration: 0.22)) { showInjected.toggle() }
                        } label: {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                Text("Injected")
                                Spacer()
                                Text("\(injectedBands.count)")
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.down")
                                    .rotationEffect(.degrees(showInjected ? 180 : 0))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .frame(height: 46)
                        }
                        .buttonStyle(.glass)

                        if showInjected {
                            ForEach(injectedBands) { band in
                                bandRow(for: band).soteriaBandBubble()
                            }
                        }
                    }
                }
                .padding(.horizontal, SoteriaDesign.pagePadding)
                .padding(.vertical, 12)
            }
        }
    }

    private func sectionHeader(_ title: String, icon: String, count: Int,
                               color: Color) -> some View {
        HStack {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(color)
            Spacer()
            Text("\(count)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
    }

    private func bandRow(for band: DiscoveredBand) -> some View {
        BandRow(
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

    private func inject(band: DiscoveredBand) {
        let draft = drafts[band.id] ?? IdentityDraft()
        guard let payload = draft.payload() else { return }
        scanner.inject(band: band, payload: payload)
    }

    private var statusView: some View {
        ZStack {
            SoteriaBackdrop()
            ContentUnavailableView(
                stateLabel,
                systemImage: "antenna.radiowaves.left.and.right.slash",
                description: Text(stateDescription)
            )
        }
    }

    private var emptyView: some View {
        ZStack {
            SoteriaBackdrop()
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
        case .unauthorized: return "Enable Bluetooth access for Soteria Inject in Settings."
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
private struct BandRow: View, Equatable {
    let band: DiscoveredBand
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

    static func == (lhs: BandRow, rhs: BandRow) -> Bool {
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
        // as Soteria's BandRow.
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { onTap() }
        }
    }

    // MARK: header (matches Soteria's layout, plus an INJECT badge)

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
                            .fontWeight(isExpanded ? .bold : .regular)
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
                Button(action: onPing) {
                    Image(systemName: "bell.fill")
                        .font(.subheadline)
                        .frame(width: 32, height: 32)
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
            Text("INJECT")
                .font(.caption.weight(.bold))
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
                }
            }

            actionButtons

            // Names are filled in but the UTF-8 payload exceeds the band's
            // 96-byte identity slot — say so instead of leaving the Inject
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
            // second confirmation owned by ContentView.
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
    // cause is the 96-byte payload cap.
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
            return "Waking the band — this takes up to 10 s while it's asleep."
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

    // MARK: signal / battery helpers (matches Soteria)

    // The bars mapping lives on DiscoveredBand so the scanner's
    // display-equivalence check and this row can never disagree.
    private var signalBars: Int { band.signalBars }

    private var signalColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        switch signalBars {
        case ...3: return .red
        case ...6: return .orange
        default:   return .green
        }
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

    private func batteryIconColor(for pct: Int) -> Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        if pct <= 20 { return .red }
        if pct > 80 { return .green }
        return .primary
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

private struct BlinkingDots: View {
    @State private var faded = false
    var body: some View {
        Text("...")
            .opacity(faded ? 0.25 : 1.0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                    faded = true
                }
            }
    }
}

#Preview {
    ContentView()
}
