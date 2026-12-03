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
//  (First Name / Last Name / Birthday / Gender / Social No. /
//  Predispositions / Emergency Contact — no blood type since decision D3)
//  plus state-aware buttons:
//
//    STANDBY: form hidden behind a "Start Injection" wake action — STANDBY's
//             slow adv interval would make a direct write painfully slow.
//    INJECT:  form + Inject button enabled, Cancel button alongside.
//    ACTIVE:  SOS lockout — no identity form. A confirmed RESET action sends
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
                            SoteriaToolbarIconLabel {
                                Image(systemName: "arrow.clockwise")
                                    .foregroundStyle(.primary)
                            }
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
        } else {
            // Filter + sort each section ONCE per render (the empty check
            // and the list used to evaluate all three twice).
            let open = openBands
            let sos = sosBands
            let injected = injectedBands
            if sos.isEmpty && open.isEmpty && injected.isEmpty {
                // We only show reachable bands now (the unreachable section is
                // gone), so the empty state has to track *visible* bands rather
                // than scanner.bands — otherwise a list that's "full of nothing"
                // would render as a blank screen once every band drifts away.
                emptyView
            } else {
                bandsList(open: open, sos: sos, injected: injected)
            }
        }
    }

    private func bandsList(open: [InjectBand], sos: [InjectBand],
                           injected: [InjectBand]) -> some View {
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


#Preview {
    InjectModeView(scanner: InjectScanner(),
                   mode: .constant(.inject),
                   drafts: .constant([:]))
}
