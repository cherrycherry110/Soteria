//
//  ContentView.swift
//  Soteria
//
//  Created by T on 12.05.26.
//

import SwiftUI
import CoreBluetooth

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var scanner = BLEScanner()
    // Survey mode (SurveyEngine.swift): phone-motion + RSSI localization.
    // Owned here so it survives list/map toggles while running.
    @StateObject private var survey = SurveyEngine()
    // Find ↔ Inject mode. The Inject-side scanner is a SECOND CBCentralManager
    // (see InjectScanner.swift for why the models/queues stay separate); it is
    // created here at launch but stays radio/maintenance-silent until Inject is
    // shown. Its model and GATT queue survive mode flips, while idle scanning is
    // suspended whenever Find is frontmost.
    @State private var appMode: AppMode = .find
    // Depth-push mode transition (BETA 1.13, design handoff
    // `mode_transition_depth_push` 1d): when the flip happened. Stamped by
    // `modeBinding` BEFORE appMode changes so the incoming surface's
    // depthEntrance wrappers mount seeing a fresh flip; nil until the first
    // switch, so launch never plays the entrance.
    @State private var modeFlipAt: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var injectScanner = InjectScanner()
    // Inject-form drafts, keyed by peripheral id. Owned here for the same
    // reason: a half-typed wearer form must survive a peek at the Find list.
    @State private var injectDrafts: [UUID: IdentityDraft] = [:]
    // Collapsed by default: unreachable rows are frozen history and must not
    // push live SOS rows off the operator's screen.
    @State private var showUnreachable = false
    // The live list's state sections (v1.6): both start expanded — this page's
    // job is seeing the fleet; only Unreachable hides history by default.
    @State private var showSOSSection = true
    @State private var showStandbySection = true
    // List ↔ map are two views of the SOS fleet, toggled at bottom-right.
    private enum ViewMode { case list, map }
    @State private var viewMode: ViewMode = .list
    @State private var expandedBands: Set<String> = []
    @State private var sortOption: BandSortOption = .pulse
    // SOS radiate phase (BETA 1.1): a completed 3 s hold sends the wake burst
    // and starts the ring cascade immediately.
    @State private var sosRadiateStart: Date?
    @State private var sosRadiateTask: Task<Void, Never>?
    // SOS hold in progress (BETA 1.2): how many countdown "Band Ladder"
    // ring bands are lit (0–3). The dome bumps it in the same statement as
    // each countdown tick so ring flash and haptic stay exactly
    // synchronous; 0 = no hold (or released → the ladder fades). Owned
    // here — not by the dome — because the ladder lights the BACKDROP's
    // ring bands (SOSCountdownLadder in modeBackdropBase). Deliberately a
    // reference type in plain @State (v1.2.2): ContentView must NOT observe
    // it, or every tick would re-render the whole Find surface, band list
    // included, in the very frame the click fires — see SOSHoldState.
    @State private var sosHold = SOSHoldState()
    // Mirrors the map's inflated "Not Localized" glass panel: while it is
    // open it covers the bottom-right corner, so the floating list/map
    // switch (which is drawn ABOVE SurveyMapView in this ZStack) must hide.
    @State private var mapNotLocalizedOpen = false
    // Session export: true from the tap until the share sheet is on screen
    // (drives the toolbar spinner + the status bar above the footer).
    @State private var isExporting = false
    @State private var exportedReport: ExportedReport?
    @State private var exportStatusText = "Preparing export…"

    // Reachable bands grouped by state (v1.6, user request): SOS leads, then
    // everything else under STBY — a band in INJECT is deliberately listed as
    // STBY here (it's being configured, not in distress; the row badge still
    // says INJECT). Unreachable stays its own trailing section.
    private var sosBands: [DiscoveredBand] {
        sortedBands(scanner.bands.filter { $0.isReachable && $0.isEmergency })
    }

    private var standbyBands: [DiscoveredBand] {
        sortedBands(scanner.bands.filter { $0.isReachable && !$0.isEmergency })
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

    /// The mode switch, intercepted so a flip always runs as the depth-push
    /// transition: the flip moment is stamped first (same transaction — the
    /// incoming surface must mount already knowing it), then the change is
    /// animated so the surface transitions engage. Reduce Motion swaps the
    /// whole choreography for a plain 300 ms crossfade (no stamp → no
    /// stagger), per the handoff. A second flip mid-transition retargets
    /// through the same path.
    private var modeBinding: Binding<AppMode> {
        Binding(
            get: { appMode },
            set: { newMode in
                guard newMode != appMode else { return }
                if !reduceMotion { modeFlipAt = Date() }
                withAnimation(.easeInOut(duration: 0.3)) { appMode = newMode }
            })
    }

    var body: some View {
        // The root GeometryReader measures the FULL window (bounds + safe
        // areas) from OUTSIDE the mode transitions and feeds it to the
        // window-anchored pattern overlays via `soteriaWindowSize`.
        GeometryReader { geo in
        // ZStack (not Group) so both surfaces can overlap during the
        // depth-push crossover, with Find explicitly in FRONT: it pushes
        // past the camera on exit and lands over the receding Inject
        // surface on return — the handoff's depth model. The backdrop base
        // is declared FIRST (behind both surfaces) and carries no
        // .transition: it must stay full-screen and motionless through a
        // flip (v1.13.2 — see modeBackdropBase).
        //
        // The whole ZStack expands to the window HERE, outside any
        // transition: `.ignoresSafeArea()` INSIDE a transitioning subtree
        // under-resolves by the safe-area insets while both surfaces
        // coexist (video-measured on device in v1.13/v1.13.1: white strips
        // at both screen edges, healing in a snap when the transition
        // finalized). Pre-expanded at the root, the surfaces are laid out
        // at the full window at ALL times — there is no expansion left to
        // fail and no layout heal at transition end. The NavigationStacks
        // inside re-derive their bar/content safe areas from UIKit window
        // geometry, so their layout is unchanged (verified pixel-identical
        // against v1.13.1 outside transitions). `.container` only: the
        // KEYBOARD region must stay respected or the Inject form loses its
        // keyboard avoidance (the window-anchored backdrops don't care —
        // they pin to the true window frame either way).
        ZStack {
            modeBackdropBase
            switch appMode {
            case .find:
                findBody
                    .depthSurfaceEntrance(.find)
                    .zIndex(1)
                    .transition(reduceMotion ? .opacity : DepthPush.findSurface)
            case .inject:
                InjectModeView(scanner: injectScanner,
                               mode: modeBinding,
                               drafts: $injectDrafts)
                    .depthSurfaceEntrance(.inject)
                    .zIndex(0)
                    .transition(reduceMotion ? .opacity : DepthPush.injectSurface)
            }
        }
        .ignoresSafeArea(.container)
        .environment(\.modeFlipDate, modeFlipAt)
        .onChange(of: appMode) { _, newMode in
            if newMode == .inject {
                injectScanner.activate()
            } else {
                // Preserve queued writes/confirmations, but suspend the second
                // scanner and its maintenance loop as soon as that work drains.
                injectScanner.deactivate()
            }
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
        // Size + insets always sum to the window height, even while the
        // keyboard inflates the bottom inset — the injected value only
        // changes on a real window-size change (rotation, iPad resize).
        .environment(\.soteriaWindowSize,
                     CGSize(width: geo.size.width
                                + geo.safeAreaInsets.leading
                                + geo.safeAreaInsets.trailing,
                            height: geo.size.height
                                + geo.safeAreaInsets.top
                                + geo.safeAreaInsets.bottom))
        }
    }

    /// Find mode — the original Soteria rescuer surface. The top-left
    /// toolbar bubble is the mode switch (see AppModeSwitcher).
    private var findBody: some View {
        NavigationStack {
            contentWithViewSwitch
                // The navigation container must NOT paint its default opaque
                // background: the mode backdrop lives BEHIND this surface at
                // the root of `body` since v1.13.2 (so it can hold still
                // through mode flips) and has to show through.
                .containerBackground(Color.clear, for: .navigation)
                // No navigation title (v6.0.5): the top-left AppModeSwitcher
                // bubble already names the mode; a large title would repeat
                // it. Inline mode keeps the bar from reserving title space.
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    // The whole toolbar row is stagger index 0 of the
                    // depth-push entrance (every bubble rises together).
                    ToolbarItem(placement: .topBarLeading) {
                        AppModeSwitcher(mode: modeBinding)
                            .depthEntrance(0, mode: .find)
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        // (BETA 1.1: the SOS trigger is no longer up here — it
                        // is the bottom-center dome, see SOSDomeButton.)
                        if viewMode == .list {
                            // Sorting only applies to the list.
                            BandSortMenu(sortOption: $sortOption)
                                .depthEntrance(0, mode: .find)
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
                                    endSOSRadiate()
                                    survey.clear()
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
                        .depthEntrance(0, mode: .find)
                        // One share entry point for the people report and the
                        // raw collected map data. Both write immediately, then
                        // present the wrapped system share sheet. Rightmost by
                        // design (v6.0.4).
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
                            SoteriaToolbarIconLabel {
                                if isExporting {
                                    ProgressView()
                                } else {
                                    Image(systemName: "square.and.arrow.up")
                                        .foregroundStyle(.primary)
                                }
                            }
                        }
                        .tint(.primary)
                        .disabled((scanner.bands.isEmpty && !survey.debugLog.hasData) || isExporting)
                        .accessibilityLabel("Share report or collected map data")
                        .depthEntrance(0, mode: .find)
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
                    if isExporting { exportStatusBar }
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
            // The SOS dome (BETA 1.1) lives on every Find surface except the
            // survey map (which owns its own bottom-of-screen UI). It sits
            // above the list content per the handoff, below the map switch.
            if !(viewMode == .map && hasSOSBand) {
                SOSDomeButton(
                    enabled: scanner.state == .poweredOn && !scanner.bands.isEmpty
                        && !isSendingSOS && sosRadiateStart == nil,
                    radiating: sosRadiateStart != nil,
                    hold: sosHold,
                    onActivate: { activateSOS() }
                )
                .ignoresSafeArea()
                // Bottom controls enter LAST in the depth push (rising from
                // below, 880 ms after the flip); on exit and on every
                // within-Find change the existing behavior is untouched.
                .depthBottomEntrance()
                .zIndex(5)
                .transition(.opacity)
            }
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
                // Leads the dome by 300 ms so the map control flies in first
                // when switching to Find mode (Codebase improvement 8).
                .depthBottomEntrance(delay: 0.58)
                .transition(.scale.combined(with: .opacity))
                .zIndex(10)
            }
        }
    }

    /// Kick off a people-report export. The write + share-sheet construction
    /// used to run synchronously in the SAME runloop turn as the isExporting
    /// state change, so the toolbar's loading ring never reached the screen
    /// and the tap looked ignored (v1.9 fix). Deferring one beat lets the
    /// ring render and animate first; the sheet then presents over it.
    private func beginPeopleReportExport() {
        exportStatusText = "Preparing people report…"
        withAnimation { isExporting = true }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            do {
                // Survey estimates ride along whenever a survey ran this
                // session (running or frozen) and actually placed someone.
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
    }

    private func beginCollectedDataExport() {
        exportStatusText = "Preparing collected map data…"
        withAnimation { isExporting = true }
        // Same one-beat deferral as the people report: the log flush + copy
        // are MainActor-bound and blocked the ring from ever appearing.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let url = survey.debugLog.writeFile() else {
                withAnimation { isExporting = false }
                return
            }
            exportedReport = ExportedReport(url: url)
        }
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

    /// A completed 3 s hold on the SOS dome. Enqueue the real GATT wake and
    /// start the 15 s ring cascade immediately. Returns false before showing
    /// the cascade when no direct band is currently commandable.
    private func activateSOS() -> Bool {
        let commanded = scanner.wakeAll()
        guard commanded > 0 else { return false }

        sosRadiateStart = Date()
        sosRadiateTask?.cancel()
        sosRadiateTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled else { return }
            sosRadiateStart = nil
        }
        return true
    }

    private func endSOSRadiate() {
        sosRadiateTask?.cancel()
        sosRadiateTask = nil
        sosRadiateStart = nil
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

    /// The mode backdrops + Find's SOS overlays (the hold-countdown band
    /// ladder and the post-send ring cascade — each renders nothing while
    /// inactive; a completed hold zeroes `sosHoldRungs` and sets
    /// `sosRadiateStart` in the same tick, so the ladder's 0.25 s fade-out
    /// IS the hand-off into the cascade).
    ///
    /// Mounted ONCE at the root of `body`, BEHIND both mode surfaces and
    /// outside their transitions (v1.13.2): a backdrop that rides the
    /// depth-push scaled with its surface, revealing bare white window
    /// around its edges, and its `.ignoresSafeArea()` under-resolved inside
    /// the transitioning subtree — the user-reported white stripes. Out
    /// here it is full-screen and motionless from the first frame of every
    /// flip; only a crossfade swaps Find's rings for Inject's glow. The
    /// Find layer stays at full opacity underneath (both backdrops are
    /// opaque), so the mid-fade blend can never show through to white.
    private var modeBackdropBase: some View {
        ZStack {
            SoteriaBackdrop(mode: .find)
            SOSCountdownLadder(hold: sosHold)
            SOSRingCascade(startedAt: sosRadiateStart)
            SoteriaBackdrop(mode: .inject)
                .opacity(appMode == .inject ? 1 : 0)
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.3)
                                : DepthPush.ease(0.55),
                   value: appMode)
    }

    private var bandsList: some View {
        let sos = sosBands
        let stby = standbyBands
        let unreach = unreachableBands
        // Depth-push stagger indices: a running top-to-bottom count over
        // what is actually on screen (headers + rows), continuing from the
        // toolbar row's index 0.
        let sosHeaderIdx = 1
        let sosRowBase = sosHeaderIdx + (sos.isEmpty ? 0 : 1)
        let stbyHeaderIdx = sosRowBase + (showSOSSection ? sos.count : 0)
        let stbyRowBase = stbyHeaderIdx + (stby.isEmpty ? 0 : 1)
        let unreachHeaderIdx = stbyRowBase + (showStandbySection ? stby.count : 0)
        let unreachRowBase = unreachHeaderIdx + (unreach.isEmpty ? 0 : 1)
        // The mode backdrop lives at the root of `body` (modeBackdropBase),
        // behind this surface — the ScrollView draws over it.
        return ZStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if !sos.isEmpty {
                        // Text-only header, matching Inject mode's SOS
                        // section — no "sos" symbol (user request there).
                        SoteriaSectionHeader(title: "SOS",
                                             count: sos.count,
                                             color: SoteriaDesign.emergency,
                                             isExpanded: $showSOSSection)
                            .depthEntrance(sosHeaderIdx, mode: .find)
                        if showSOSSection {
                            ForEach(Array(sos.enumerated()),
                                    id: \.element.id) { offset, band in
                                bandRow(for: band).soteriaBandBubble()
                                    .depthEntrance(sosRowBase + offset, mode: .find)
                            }
                        }
                    }

                    if !stby.isEmpty {
                        // Blue per the palette (STBY is operational, not
                        // lost); also hosts INJECT-state bands — see the
                        // grouping comment on `standbyBands`.
                        SoteriaSectionHeader(title: "STBY",
                                             count: stby.count,
                                             color: SoteriaDesign.normal,
                                             isExpanded: $showStandbySection)
                            .depthEntrance(stbyHeaderIdx, mode: .find)
                        if showStandbySection {
                            ForEach(Array(stby.enumerated()),
                                    id: \.element.id) { offset, band in
                                bandRow(for: band).soteriaBandBubble()
                                    .depthEntrance(stbyRowBase + offset, mode: .find)
                            }
                        }
                    }

                    if !unreach.isEmpty {
                        // Plain-text collapsible header (v1.2.1) — same
                        // design as Inject's section headers; grey =
                        // unreachable per the semantic palette.
                        SoteriaSectionHeader(title: "Unreachable",
                                             icon: "wifi.slash",
                                             count: unreach.count,
                                             color: SoteriaDesign.unavailable,
                                             isExpanded: $showUnreachable)
                            .depthEntrance(unreachHeaderIdx, mode: .find)

                        if showUnreachable {
                            ForEach(Array(unreach.enumerated()),
                                    id: \.element.id) { offset, band in
                                bandRow(for: band).soteriaBandBubble()
                                    .depthEntrance(unreachRowBase + offset, mode: .find)
                            }
                        }
                    }
                }
                .padding(.horizontal, SoteriaDesign.pagePadding)
                .padding(.vertical, 12)
                // Clearance so the last row scrolls clear of the SOS dome
                // (top ~102 pt above the screen bottom) and the map switch.
                .padding(.bottom, 88)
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
