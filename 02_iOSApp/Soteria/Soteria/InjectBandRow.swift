//
//  InjectBandRow.swift
//  Soteria
//
//  Split out of InjectView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import SwiftUI

// MARK: - Band row

// Equatable so SwiftUI diffs rows by value instead of falling back to
// reflection: the closure properties defeat the automatic comparison, which
// made EVERY row re-evaluate its body on EVERY scanner publish and on every
// keystroke into any row's form. The callbacks are excluded from == on
// purpose — they only capture band ids and live scanner/state references, so
// a retained older closure behaves identically.
struct InjectBandRow: View, Equatable {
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

                consentCheckbox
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

            // Same courtesy as the too-long warning: say WHY Inject is greyed
            // out. Only once the form is otherwise complete, so it doesn't
            // nag at someone who simply hasn't typed a name yet.
            if showFormFields, !draft.consentGiven, draft.isValid {
                Text("Tick “Consent given” to enable injection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let detail = statusDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(statusDetailColor)
            }
        }
    }

    private static let consentExplanation =
        "The wearer consents to this personal data being stored on the band and broadcast to rescuers during an emergency."

    /// GDPR consent gate (BETA 1.18). Enrolling a wearer writes their name,
    /// birthday, SSN and pre-existing conditions — Art. 9 special category
    /// data (the blood type was dropped by decision D3) — onto a device that
    /// broadcasts it over BLE during a
    /// rescue, so the operator has to confirm the wearer agreed to that
    /// BEFORE the Inject button unlocks (`canInject`). The flag lives in the
    /// draft, not on the wire, and resets after every successful write, so
    /// the next person enrolled on the same band has to consent again.
    ///
    /// Not a `Toggle`: iOS has no checkbox toggle style (`.checkboxStyle` is
    /// macOS-only) and a switch reads like a preference. This is a plain
    /// tappable row with an SF Symbol checkbox, so it reads like the consent
    /// tick it is. `.buttonStyle(.plain)` keeps the label text from picking
    /// up the accent colour, and the whole row is the hit target.
    @ViewBuilder
    private var consentCheckbox: some View {
        Button {
            draft.consentGiven.toggle()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: draft.consentGiven ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(draft.consentGiven ? SoteriaDesign.normal : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Consent given")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                    Text(Self.consentExplanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The explanation is part of the label, not dropped: a consent tick
        // whose VoiceOver reading omits what is being consented to is not a
        // consent tick. `.isSelected` is what announces ticked/unticked.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Consent given. \(Self.consentExplanation)")
        .accessibilityAddTraits(draft.consentGiven ? .isSelected : [])
        .accessibilityHint("Required before the wearer's data can be written to the band.")
        .padding(.top, 4)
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
                    // Also inert while a write is in flight: a Cancel there
                    // overwrote the row's status to .cancelling, so the
                    // band's INJECT→STANDBY confirmation of the (successful)
                    // write never published .success and the consent tick
                    // survived into the next enrolment.
                    .disabled(isCancelling || isSending)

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
                    .disabled(isSending || isCancelling)
                }
            }

        case .active:
            // SOS lockout. The wearer's identity must not change while a
            // rescue is in progress — both the firmware (id_access_cb returns
            // WRITE_NOT_PERMITTED in ACTIVE) and this UI enforce that. No
            // identity form. RESET is the one allowed action and requires the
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
                        Text("RESET")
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

    // isReadyToInject, not isValid: an encodable draft is still not writable
    // until the wearer has ticked consent (see consentCheckbox).
    private var canInject: Bool {
        guard band.isReachable, draft.isReadyToInject else { return false }
        // Not while a Cancel is pending either: the band still advertises
        // INJECT for a second or two after the tap, and an Inject queued
        // behind the CMD_STANDBY executed in STANDBY — stored, but with no
        // INJECT→STANDBY transition left to confirm it, so the row reported
        // "did not confirm" (or, on an already-injected band, "Saved" before
        // the write had run).
        if isSending || isCancelling { return false }
        return true
    }

    private var isSending: Bool {
        if case .sending = injectionStatus { return true }
        return false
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
                if band.batteryEstimated {
                    // Gauge silent: this percent is the firmware's coarse SAADC
                    // voltage estimate, not a state of charge. Same warning
                    // glyph the heart-rate column uses for a failed sensor —
                    // the number stays because it is still real information.
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(batteryUnavailableColor)
                        .accessibilityLabel("Battery gauge fault, percentage estimated from voltage")
                }
            }
        } else {
            HStack(spacing: 2) {
                Image(systemName: "battery.0percent")
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(batteryUnavailableColor)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Battery gauge unavailable")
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

    private var batteryUnavailableColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return SoteriaDesign.emergency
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
