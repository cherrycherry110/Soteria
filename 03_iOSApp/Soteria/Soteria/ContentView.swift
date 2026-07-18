//
//  ContentView.swift
//  Soteria
//
//  Created by T on 12.05.26.
//

import SwiftUI
import CoreBluetooth

// Bump these by hand any time the app source is edited. The footer at the
// bottom of the main screen reads from here so the running build is always
// self-identifying.
enum BuildInfo {
    static let stage   = "ALPHA"
    static let version = "6.0.2"
    static let date    = "2026-07-18 18:40"
}

/// The two surfaces of the merged app. Find = the rescuer surface (band
/// list, SOS, localization map); Inject = the former Soteria Inject setup
/// app, now a mode of this one. The top-left navigation title is the switch:
/// both pages attach `AppModePicker` as their toolbar title menu, so tapping
/// "Find" or "Inject" opens the same two-entry picker in place.
enum AppMode: String {
    case find   = "Find"
    case inject = "Inject"
}

/// Shared title-menu content for the mode switch — one definition so the two
/// pages can never drift apart.
struct AppModePicker: View {
    @Binding var mode: AppMode

    var body: some View {
        Picker("Mode", selection: $mode) {
            Label("Find", systemImage: "magnifyingglass").tag(AppMode.find)
            Label("Inject", systemImage: "syringe").tag(AppMode.inject)
        }
    }
}

enum BandSortOption: String, CaseIterable, Identifiable {
    case id     = "ID"
    case signal = "Signal"
    case pulse  = "Pulse"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .id:     return "number"
        case .signal: return "dot.radiowaves.left.and.right"
        case .pulse:  return "heart.fill"
        }
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var scanner = BLEScanner()
    // Survey mode (SurveyEngine.swift): phone-motion + RSSI localization.
    // Owned here so it survives list/map toggles while running.
    @StateObject private var survey = SurveyEngine()
    // Find ↔ Inject mode. The Inject-side scanner is a SECOND CBCentralManager
    // (see InjectScanner.swift for why the two scanners stay separate); it is
    // created here at launch but stays radio-silent until the operator first
    // switches into Inject mode (activate()). Owned here — not by
    // InjectModeView — so the Inject band list and its GATT queue survive
    // mode flips.
    @State private var appMode: AppMode = .find
    @StateObject private var injectScanner = InjectScanner()
    // Inject-form drafts, keyed by peripheral id. Owned here for the same
    // reason: a half-typed wearer form must survive a peek at the Find list.
    @State private var injectDrafts: [UUID: IdentityDraft] = [:]
    // Collapsed by default: unreachable rows are frozen history and must not
    // push live SOS rows off the operator's screen.
    @State private var showUnreachable = false
    // List ↔ map are two views of the SOS fleet, toggled at bottom-right.
    private enum ViewMode { case list, map }
    @State private var viewMode: ViewMode = .list
    @State private var expandedBands: Set<String> = []
    @State private var sortOption: BandSortOption = .pulse
    // SOS confirmation bubble (anchored popover off the toolbar button). It
    // stays presented through the send: confirm phase → red "Sending…" phase
    // → auto-dismiss when the wake queue drains.
    @State private var showSOSConfirm = false
    // Set when Send SOS found nothing commandable (restored/mesh-only bands
    // have no direct peripheral) — the bubble must SAY so, not dismiss as if
    // the SOS went out.
    @State private var sosNoTargets = false
    // Mirrors the map's inflated "Not Localized" glass panel: while it is
    // open it covers the bottom-right corner, so the floating list/map
    // switch (which is drawn ABOVE SurveyMapView in this ZStack) must hide.
    @State private var mapNotLocalizedOpen = false
    // Session export: true from the tap until the share sheet is on screen
    // (drives the toolbar spinner + the status bar above the footer).
    @State private var isExporting = false
    @State private var exportedReport: ExportedReport?
    @State private var exportStatusText = "Preparing export…"

    private var reachableBands: [DiscoveredBand] {
        sortedBands(scanner.bands.filter { $0.isReachable })
    }

    private var unreachableBands: [DiscoveredBand] {
        sortedBands(scanner.bands.filter { !$0.isReachable })
    }

    /// Apply the user's chosen sort. Pulse sort: bands actively reading a heart
    /// rate float to the top; the rest follow ordered by how recently they had
    /// a beat, so a freshly-lost pulse outranks one that vanished long ago.
    private func sortedBands(_ bands: [DiscoveredBand]) -> [DiscoveredBand] {
        bands.sorted { lhs, rhs in
            switch sortOption {
            case .id:
                return lhs.name < rhs.name
            case .signal:
                return lhs.rssi > rhs.rssi
            case .pulse:
                let lhsHasPulse = (1...254).contains(lhs.bpm)
                let rhsHasPulse = (1...254).contains(rhs.bpm)
                if lhsHasPulse != rhsHasPulse { return lhsHasPulse }
                if lhsHasPulse { return lhs.name < rhs.name }
                // Neither has a current pulse — more recent beat (later date) wins.
                let lhsTime = lhs.lastBeatTime ?? .distantPast
                let rhsTime = rhs.lastBeatTime ?? .distantPast
                if lhsTime != rhsTime { return lhsTime > rhsTime }
                return lhs.name < rhs.name
            }
        }
    }

    private var isSendingSOS: Bool { scanner.busyCount > 0 }
    private var hasSOSBand: Bool { scanner.bands.contains(where: \.isEmergency) }

    var body: some View {
        Group {
            switch appMode {
            case .find:
                findBody
            case .inject:
                InjectModeView(scanner: injectScanner,
                               mode: $appMode,
                               drafts: $injectDrafts)
            }
        }
        .onChange(of: appMode) { _, newMode in
            guard newMode == .inject else { return }
            // First entry starts the Inject-side scanner; afterwards a no-op.
            injectScanner.activate()
            // The survey deliberately keeps RUNNING through a mode flip —
            // same contract as switching from the map to the list within
            // Find mode. Ending it here would force the compass re-anchor
            // cycle (or worse, a resume-reset near steel) on every casual
            // Inject peek. The handlers below guard it while Inject shows.
        }
        // These two lifecycle guards live on the root Group, NOT inside
        // findBody: the survey now runs headless while Inject mode is
        // showing, so backgrounding or losing the last SOS band must still
        // freeze it from either mode. They fire in both modes only because
        // ContentView itself observes the Find scanner (@StateObject) — do
        // not move that observation into a child view without re-homing
        // these handlers.
        .onChange(of: hasSOSBand) { _, available in
            guard !available else { return }
            withAnimation { viewMode = .list }
            survey.end()
        }
        .onChange(of: scenePhase) { _, phase in
            // ARKit may resume with a different arbitrary world origin.
            // Freeze before leaving the foreground so samples from two
            // incompatible coordinate frames are never mixed. `.inactive`
            // also covers permission/system overlays; the coordinate frame
            // is still alive there. Coming BACK to the foreground with the
            // map selected resumes the frozen survey — start() keeps the
            // evidence and re-anchors the new AR frame to it via the
            // compass (headless if Inject mode is frontmost; the map picks
            // it up live on return to Find).
            if phase == .background {
                survey.end()
                injectScanner.pauseForBackground()
            } else if phase == .active {
                // Lift the Inject scan's background pause and re-arm it
                // (no-op if never activated or still scanning).
                injectScanner.resumeFromForeground()
                if viewMode == .map, hasSOSBand, survey.phase == .ended {
                    survey.start(scanner: scanner)
                }
            }
        }
    }

    /// Find mode — the original Soteria rescuer surface. Its large title
    /// doubles as the mode switch via the toolbar title menu.
    private var findBody: some View {
        NavigationStack {
            contentWithViewSwitch
                .navigationTitle("Find")
                .toolbarTitleMenu {
                    AppModePicker(mode: $appMode)
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        // One share entry point for the people report and the
                        // raw collected map data. Both write immediately, then
                        // present the wrapped system share sheet.
                        Menu {
                            Button {
                                beginPeopleReportExport()
                            } label: {
                                Label("People report", systemImage: "person.2.fill")
                                    .foregroundStyle(.primary)
                            }
                            .disabled(scanner.bands.isEmpty)

                            Button {
                                beginCollectedDataExport()
                            } label: {
                                Label("Collected map data", systemImage: "map.fill")
                                    .foregroundStyle(.primary)
                            }
                            .disabled(!survey.debugLog.hasData)
                        } label: {
                            if isExporting {
                                ProgressView()
                            } else {
                                Image(systemName: "square.and.arrow.up")
                                    .foregroundStyle(.primary)
                            }
                        }
                        .tint(.primary)
                        .disabled((scanner.bands.isEmpty && !survey.debugLog.hasData) || isExporting)
                        .accessibilityLabel("Share report or collected map data")
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        // The "sending" label sits in its own toolbar slot to
                        // the left of the SOS button while a wake is in flight.
                        // While the SOS bubble itself is up it already shows
                        // the red "Sending…" phase, so the label only appears
                        // if the operator dismissed the bubble early.
                        if isSendingSOS && !showSOSConfirm {
                            // The toolbar item's glass platter clips tight to
                            // the Text by default; the leading padding gives
                            // the word room to breathe instead of butting
                            // against the bubble's left edge.
                            Text("sending")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 8)
                        }
                        sosButton
                        if viewMode == .list {
                            sortMenu   // sorting only applies to the list
                        }
                        // Morphs open from the toolbar bubble like the share and
                        // SOS controls; the confirm lives inside it. Clearing
                        // UI-side state keyed on band IDs alongside the refresh
                        // keeps a re-discovered band from re-expanding or acting
                        // as if the user had already interacted with it.
                        Menu {
                            Section("Clear all bands and restart the scan?") {
                                Button(role: .destructive) {
                                    expandedBands.removeAll()
                                    viewMode = .list
                                    survey.clear()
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
                .sheet(item: $exportedReport,
                       onDismiss: { withAnimation { isExporting = false } }) { report in
                    ActivityShareSheet(url: report.url)
                        // Once the sheet is on screen, the sheet itself is the
                        // feedback — retire the "exporting" indicators.
                        .onAppear { withAnimation { isExporting = false } }
                        .presentationDetents([.medium, .large])
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        if isExporting { exportStatusBar }
                        SoteriaBuildFooter()
                    }
                }
                // (The survey's scenePhase/hasSOSBand lifecycle guards live
                // on the root Group in `body` — they must keep firing while
                // Inject mode is showing, which findBody-local modifiers
                // cannot do.)
        }
    }

    /// The bottom-right list/map switch only exists after an SOS band is
    /// known. Opening the map starts localization immediately; switching back
    /// to the list does not discard its evidence.
    private var contentWithViewSwitch: some View {
        ZStack(alignment: .bottomTrailing) {
            content
            if hasSOSBand && !mapNotLocalizedOpen {
                Button {
                    if viewMode == .list {
                        if survey.phase != .running { survey.start(scanner: scanner) }
                        withAnimation(.easeInOut(duration: 0.2)) { viewMode = .map }
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) { viewMode = .list }
                    }
                } label: {
                    Image(systemName: viewMode == .list ? "map.fill" : "list.bullet")
                        .font(.system(size: 19, weight: .semibold))
                        .frame(width: 50, height: 50)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(.primary)
                .accessibilityLabel(viewMode == .list ? "Show localization map" : "Show band list")
                .padding(.trailing, 16)
                .padding(.bottom, 12)
                .transition(.scale.combined(with: .opacity))
                .zIndex(10)
            }
        }
    }

    /// Kick off a people-report export. Writing the file is milliseconds; the wait
    /// the user perceives is iOS assembling the share sheet, which now happens
    /// inside a visible sheet instead of behind a frozen screen.
    private func beginPeopleReportExport() {
        exportStatusText = "Preparing people report…"
        withAnimation { isExporting = true }
        do {
            // Survey estimates ride along whenever a survey ran this session
            // (running or frozen) and actually placed someone.
            let localized = survey.localizedEstimates
            let surveyData: SurveyReportData? = localized.isEmpty
                ? nil
                : SurveyReportData(
                    estimates: localized.values.sorted { $0.id < $1.id },
                    origin: survey.originGPS)
            let url = try SessionReport.writeReportFile(bands: scanner.bands,
                                                        edges: scanner.meshEdges,
                                                        sessionStart: scanner.sessionStart,
                                                        survey: surveyData)
            exportedReport = ExportedReport(url: url)
        } catch {
            withAnimation { isExporting = false }
        }
    }

    private func beginCollectedDataExport() {
        exportStatusText = "Preparing collected map data…"
        withAnimation { isExporting = true }
        guard let url = survey.debugLog.writeFile() else {
            withAnimation { isExporting = false }
            return
        }
        exportedReport = ExportedReport(url: url)
    }

    private var exportStatusBar: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(exportStatusText)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: $sortOption) {
                ForEach(BandSortOption.allCases) { option in
                    Label(option.rawValue, systemImage: option.icon)
                        .foregroundStyle(.primary)
                        .tag(option)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .foregroundStyle(.primary)
        }
        .tint(.primary)
        .accessibilityLabel("Sort by \(sortOption.rawValue)")
    }

    private var sosButton: some View {
        // An anchored popover, not a Menu: a Menu dismisses the instant an
        // item is tapped, but this bubble must stay up through the send to
        // show the red "Sending…" phase, then retire itself.
        Button {
            sosNoTargets = false
            showSOSConfirm = true
        } label: {
            Image(systemName: "sos")
                .symbolEffect(.pulse, options: .repeating, isActive: isSendingSOS)
        }
        .tint(SoteriaDesign.emergency)
        .disabled(scanner.bands.isEmpty || scanner.state != .poweredOn || isSendingSOS)
        .accessibilityLabel(isSendingSOS ? "Sending SOS" : "Send SOS")
        // arrowEdge names the edge of the POPOVER the arrow sits on: the
        // button lives in the top toolbar, so the arrow goes on the popover's
        // top edge and the bubble grows downward.
        .popover(isPresented: $showSOSConfirm,
                 attachmentAnchor: .rect(.bounds),
                 arrowEdge: .top) {
            sosConfirmBubble
                .presentationCompactAdaptation(.popover)
        }
    }

    /// Two phases inside one bubble: a lone destructive "Send SOS" text (no
    /// icon), then — once the wake commands are in flight — the whole bubble
    /// turns red and reads "Sending…" until the GATT queue drains, at which
    /// point it dismisses itself.
    ///
    /// The popover chrome itself is made CLEAR and the bubble is drawn as a
    /// Liquid Glass capsule (`glassEffect`) — the default popover material
    /// read as a flat slab next to the glass toolbar. Fixed width so the
    /// confirm and Sending phases don't resize the bubble mid-send.
    private var sosConfirmBubble: some View {
        Group {
            if isSendingSOS {
                Text("Sending…")
                    .font(.headline)
                    .foregroundStyle(.white)
            } else if sosNoTargets {
                // Nothing was commandable — restored and mesh-only bands have
                // no direct peripheral. Dismissing silently here read exactly
                // like a successful send.
                Text("No direct link to any band yet — move closer and retry.")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            } else {
                Button(role: .destructive) {
                    let sent = scanner.wakeAll()
                    // busyCount updates synchronously in wakeAll; zero
                    // enqueued wakes means no band could be commanded — say
                    // so instead of dismissing as if the SOS went out.
                    if sent == 0 {
                        sosNoTargets = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            sosNoTargets = false
                            showSOSConfirm = false
                        }
                    } else if !isSendingSOS {
                        showSOSConfirm = false
                    }
                } label: {
                    Text("Send SOS")
                        .font(.headline)
                        .foregroundStyle(SoteriaDesign.emergency)
                        .frame(maxWidth: .infinity)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 250)
        .padding(.vertical, 16)
        .glassEffect(
            isSendingSOS ? .regular.tint(SoteriaDesign.emergency)
                         : .regular.interactive(),
            in: Capsule()
        )
        .padding(12)
        .presentationBackground(.clear)
        .onChange(of: isSendingSOS) { _, sending in
            // Wake queue drained → the SOS burst is done; retire the bubble.
            if !sending { showSOSConfirm = false }
        }
    }

    @ViewBuilder
    private var content: some View {
        if scanner.state != .poweredOn {
            statusView
        } else if viewMode == .map && hasSOSBand {
            // There is now one map only: the metric survey/localization map.
            // It starts automatically when the floating switch opens it.
            SurveyMapView(scanner: scanner, survey: survey,
                          showNotLocalized: $mapNotLocalizedOpen)
        } else if scanner.bands.isEmpty {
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
                    ForEach(reachableBands) { band in
                        bandRow(for: band).soteriaBandBubble()
                    }

                    if !unreachableBands.isEmpty {
                        Button {
                            withAnimation(.smooth(duration: 0.22)) {
                                showUnreachable.toggle()
                            }
                        } label: {
                            HStack {
                                Image(systemName: "wifi.slash")
                                Text("Unreachable")
                                Spacer()
                                Text("\(unreachableBands.count)")
                                    .foregroundStyle(.secondary)
                                Image(systemName: "chevron.down")
                                    .rotationEffect(.degrees(showUnreachable ? 180 : 0))
                            }
                            .foregroundStyle(SoteriaDesign.unavailable)
                            .padding(.horizontal, 14)
                            .frame(height: 46)
                        }
                        .buttonStyle(.glass)

                        if showUnreachable {
                            ForEach(unreachableBands) { band in
                                bandRow(for: band).soteriaBandBubble()
                            }
                        }
                    }
                }
                .padding(.horizontal, SoteriaDesign.pagePadding)
                .padding(.vertical, 12)
                .padding(.bottom, hasSOSBand ? 66 : 0)
            }
        }
    }

    private func bandRow(for band: DiscoveredBand) -> some View {
        BandRow(
            band: band,
            isExpanded: expandedBands.contains(band.id),
            onTap: { toggleExpand(band.id) },
            onSearch: { scanner.blink(band: band) }
        )
    }

    private func toggleExpand(_ id: String) {
        if expandedBands.contains(id) {
            expandedBands.remove(id)
        } else {
            expandedBands.insert(id)
        }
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
        case .poweredOff: return "Bluetooth is off"
        case .unauthorized: return "Bluetooth permission denied"
        case .unsupported: return "Bluetooth not supported"
        case .resetting: return "Bluetooth resetting…"
        case .unknown: return "Starting Bluetooth…"
        case .poweredOn: return "Ready"
        @unknown default: return "Unknown state"
        }
    }

    private var stateDescription: String {
        switch scanner.state {
        case .poweredOff: return "Turn Bluetooth on in Control Center to scan for bands."
        case .unauthorized: return "Enable Bluetooth access for Soteria in Settings."
        default: return ""
        }
    }
}

/// Shared RSSI → UI mapping. The list's signal column, map warmer/colder
/// reading, and exported session report all read from here so
/// every surface tells the same "N/10" story for the same dBm value.
enum SignalScale {
    /// -80 dBm or stronger is full (10); one step per 2 dBm down to -100 = 0.
    /// Below that we generally lose the band before we'd ever paint a "0/10".
    static func bars(rssi: Int) -> Int {
        if rssi >= -80  { return 10 }
        if rssi <= -100 { return 0 }
        return (rssi + 100) / 2
    }

    static func color(bars: Int) -> Color {
        switch bars {
        case ...3: return .red
        case ...6: return .orange
        default:   return .green
        }
    }
}

extension PersonIdentity {
    /// Compact rescue-map/list label: "Arthur Reich" becomes "A. Reich".
    /// The expanded card always keeps the authoritative full name and ID.
    var abbreviatedName: String {
        let parts = name.split(whereSeparator: { $0.isWhitespace })
        guard let first = parts.first else { return name }
        guard parts.count > 1 else { return String(first) }
        let initial = first.prefix(1).uppercased()
        return "\(initial). \(parts.dropFirst().joined(separator: " "))"
    }
}

// Not private: SurveyMapView reuses the exact same row as a floating detail
// card when a person is selected on the map, so both views stay in sync.
struct BandRow: View {
    let band: DiscoveredBand
    let isExpanded: Bool
    let onTap: () -> Void
    let onSearch: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            mainRow
            if isExpanded {
                Divider()
                identitySection
                    .padding(.leading, 44)
            }
        }
        .padding(.vertical, 4)
        .opacity(band.isReachable ? 1.0 : 0.5)
        .contentShape(Rectangle())
        // One transaction for the whole toggle: the row growing, the identity
        // section appearing, and the chevron turning all animate together.
        // The chevron used to carry its own .animation(value:) modifier —
        // which also animated its POSITION, so it slid to its new frame while
        // the rest of the row snapped instantly. That read as a glitch.
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { onTap() }
        }
    }

    private var mainRow: some View {
        HStack(spacing: 12) {
            // Left column: signal strength for a directly-heard band; hop
            // count for a relayed one. A relayed band's RSSI is only the
            // strength to the NEAREST relay, so mesh depth is the more honest
            // headline number there.
            VStack(spacing: 2) {
                if band.isReachable && band.hops > 0 {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.title2)
                        .foregroundStyle(band.isLost ? SoteriaDesign.unavailable : SoteriaDesign.mesh)
                    if band.isLost {
                        BlinkingDots()
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("via \(band.hops)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(SoteriaDesign.mesh)
                            .fixedSize()
                    }
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.title2)
                        .foregroundStyle(signalColor)
                    signalLabel
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(signalTextColor)
                        .fixedSize()
                }
            }
            .frame(width: 56)
            .accessibilityLabel(band.isReachable && band.hops > 0
                ? "Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s")"
                : "Signal \(signalBars) of 10")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Group {
                        if band.isEmergency, let identity = band.identity {
                            Text(identity.abbreviatedName)
                        } else {
                            HStack(spacing: 4) {
                                Text("ID")
                                    .foregroundStyle(.secondary)
                                    .fontWeight(isExpanded ? .bold : .regular)
                                Text(serialNumber)
                            }
                        }
                    }
                    .font(.headline)
                    .lineLimit(1)
                    if band.isEmergency {
                        Image(systemName: "sos")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(SoteriaDesign.emergency)
                            .accessibilityLabel("Emergency mode")
                    } else if band.advState == 2 {
                        // INJECT: the band is being configured in Inject
                        // mode right now — not asleep.
                        Text("SETUP")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(SoteriaDesign.normal)
                            .accessibilityLabel("Setup (inject) mode")
                    } else {
                        Text("STBY")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Standby mode")
                    }
                }
                bottomRow
            }

            Spacer()

            if band.isEmergency && band.isReachable && band.canConnect {
                Button(action: onSearch) {
                    Image(systemName: "bell.fill")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(SoteriaDesign.normal)
                .accessibilityLabel("Find \(band.name)")
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
        }
    }

    @ViewBuilder
    private var identitySection: some View {
        if !band.isEmergency {
            Label("Personal data is locked until the band is in SOS mode.",
                  systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if let identity = band.identity {
            // Identity known — from a direct GATT read OR reassembled from the
            // mesh's "BNDI" fragments (which is how a relay-only band's wearer
            // becomes identifiable at all). Checked before canConnect so the
            // relayed case actually shows the person.
            VStack(alignment: .leading, spacing: 4) {
                Label(identity.name, systemImage: "person.fill")
                    .font(.subheadline.weight(.medium))
                Text("\(Text("ID").bold()) \(serialNumber)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(Self.identityDetail(for: identity))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let ssn = identity.ssn {
                    Label("SSN \(ssn)", systemImage: "person.text.rectangle")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if !band.canConnect {
                    // hops == 0 with no peripheral is NOT a mesh relay: it is
                    // a stale/restored direct link (a session restore keeps
                    // hops but never a CBPeripheral) — "via 0 relays" claimed
                    // mesh provenance for a GATT-read identity.
                    Label(band.hops > 0
                            ? "Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s") — identity received over the mesh. Move into direct range to ping."
                            : "Direct link lost — showing cached data. Move into direct range to ping.",
                          systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } else if !band.hasIdentity {
            // The adv's id-present byte tells us NVS is empty before we'd
            // even try to read the GATT char, so we skip the read and show
            // an explicit "set this up first" line instead of an indefinite
            // spinner.
            Label("No identity injected for this band. Use Inject mode to set up the wearer's data.",
                  systemImage: "person.crop.circle.badge.questionmark")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if !band.canConnect {
            // No direct connection (relay-only, or the direct link went stale),
            // identity stored but not assembled yet. The band broadcasts it in
            // fragments over the mesh (~10 s/cycle + relay latency), so this is
            // a waiting state, not a dead end.
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(band.hops > 0
                        ? "Reached via \(band.hops) relay\(band.hops == 1 ? "" : "s") — receiving identity over the mesh…"
                        : "Direct link lost — waiting to hear the band again…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading personal data…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var beatAgeBadge: some View {
        if let beatTime = band.lastBeatTime {
            // TimelineView ticks once per second so the displayed duration stays
            // current even when the band's adv hasn't reached us recently.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = max(0, Int(context.date.timeIntervalSince(beatTime)))
                HStack(spacing: 2) {
                    Image(systemName: "clock")
                    Text(Self.formatDuration(elapsed))
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// `5s` for sub-minute, then `Xm Ys`, then `Xh Ym`, then `Xd Yh`.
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

    private var signalBars: Int { SignalScale.bars(rssi: band.rssi) }

    private var signalColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return SignalScale.color(bars: signalBars)
    }

    private var signalTextColor: Color {
        if !band.isReachable || band.isLost { return SoteriaDesign.unavailable }
        return .primary
    }

    // Strip the firmware-side "SOTE-" prefix so the headline shows just the
    // unique serial. The label "ID" is rendered separately in secondary colour
    // so the SN itself stands out as the band's actual identity.
    private var serialNumber: String {
        if band.name.hasPrefix("SOTE-") {
            return String(band.name.dropFirst("SOTE-".count))
        }
        return band.name
    }

    /// Compact one-liner under the wearer's name. With a birthday we show the
    /// localized birth date plus a *currently-correct* age recomputed from it
    /// (the stored `age` is a snapshot from injection time and can be stale by
    /// a year). Without a birthday we fall back to the injection-time age.
    private static let birthdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        // The wire birthday is decoded at UTC midnight (see parseIdentity).
        // Render it in UTC too, or every reader west of Greenwich sees the
        // previous calendar day ("Born Dec 31, 1993" for a 1994-01-01 wire date).
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    private static func identityDetail(for identity: PersonIdentity) -> String {
        if let bday = identity.birthday {
            let years = Calendar.current.dateComponents([.year], from: bday, to: Date()).year ?? identity.age
            return "Born \(birthdayFormatter.string(from: bday)) · \(years) years old · \(identity.gender)"
        }
        return "\(identity.age) years old · \(identity.gender)"
    }

    // Single-line preferred, but ViewThatFits drops the heart info to a second
    // row below when the timer/BPM/warning can't squeeze in alongside battery.
    // `.fixedSize` on each child keeps the timer numbers ("1m 5s", "1h 23m", …)
    // on one line — no mid-word truncation.
    private var bottomRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                batteryLabel
                    .fixedSize()
                if band.isEmergency {
                    heartInfo
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                batteryLabel
                    .fixedSize()
                if band.isEmergency {
                    heartInfo
                }
            }
        }
        .font(.caption.monospacedDigit())
    }

    @ViewBuilder
    private var heartInfo: some View {
        HStack(spacing: 3) {
            Image(systemName: "heart.fill")
                .foregroundStyle(SoteriaDesign.emergency.opacity(band.isReachable ? 1.0 : 0.5))
            // Unreachable rows freeze on whatever the band last actually
            // broadcast — no live timer, no "—" decay. The reachable view
            // keeps the existing dynamic behavior (decay after 10 s, beat-age
            // badge, etc.) so a still-present-but-quiet sensor still surfaces
            // its silence to the operator.
            if band.isReachable {
                liveHeart
            } else {
                frozenHeart
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var liveHeart: some View {
        switch band.bpm {
        case bandBpmMalfunction:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SoteriaDesign.emergency)
                    .accessibilityLabel("Sensor malfunction")
                beatAgeBadge
            }
        case 1...254:
            Text("\(band.bpm) BPM")
                .foregroundStyle(.primary)
        default:    // 0
            HStack(spacing: 4) {
                Text("—")
                    .foregroundStyle(.secondary)
                beatAgeBadge
            }
        }
    }

    @ViewBuilder
    private var frozenHeart: some View {
        switch band.lastReceivedBpm {
        case bandBpmMalfunction:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(SoteriaDesign.emergency)
                .accessibilityLabel("Sensor malfunction at last contact")
        case 1...254:
            Text("\(band.lastReceivedBpm) BPM")
                .foregroundStyle(.secondary)
        default:    // 0
            Text("—")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var signalLabel: some View {
        if !band.isReachable {
            // Fully unreachable → just the duration. Sits under a greyed-out
            // signal icon, which already implies "gone for a while", so the
            // "Last seen ... ago" prose isn't necessary and wouldn't fit in
            // the narrow column under the icon.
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

    // NOTE: the band is currently broadcasting a hardcoded 54% test value
    // while the ADC + voltage divider is not yet wired in. Once real readings
    // are flowing, no change is needed here — the firmware will simply put a
    // real percentage in the same byte.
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
}

// BlinkingDots lives in SoteriaDesign.swift — shared with the Inject rows.

#Preview {
    ContentView()
}
