//
//  ContentView.swift
//  Soteria
//
//  Created by T on 12.05.26.
//

import SwiftUI
import CoreBluetooth
// UIKit only for the SOS hold's feedback generators — see SOSHaptics.
import UIKit

// Bump these by hand any time the app source is edited. The mode-switcher
// bubble (AppModeSwitcher) reads from here so the running build is always
// self-identifying.
enum BuildInfo {
    // Version counter reset 2026-07-18: ALPHA 6.2.1 → BETA 1.0 (user call).
    static let stage   = "BETA"
    static let version = "1.14"
    static let date    = "2026-07-26 20:47"
}

/// The two surfaces of the merged app. Find = the rescuer surface (band
/// list, SOS, localization map); Inject = the former Soteria Inject setup
/// app, now a mode of this one. The top-left toolbar bubble is the switch:
/// both pages place `AppModeSwitcher` at `.topBarLeading`, so tapping
/// "Find"/"Inject" opens the same two-entry picker in place.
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

/// The mode switch, as an ordinary top-left toolbar bubble on both pages
/// (v6.0.4 — same glass treatment as the SOS/sort/refresh controls). It is
/// NOT the navigation title: on iOS 26 a large title no longer presents
/// `.toolbarTitleMenu` (no chevron, taps ignored — the affordance only
/// survives on INLINE titles), which shipped v6.0–6.0.2 with Inject mode
/// unreachable. Don't move the switch back onto the title.
struct AppModeSwitcher: View {
    @Binding var mode: AppMode

    var body: some View {
        Menu {
            AppModePicker(mode: $mode)
            // Build info lives INSIDE the unfolded menu (v1.1.1), not on the
            // collapsed bubble: a disabled title+subtitle row under the two
            // mode entries — "BETA v1.1.1" with the build date as the small
            // second line. Disabled = grey, non-tappable, never dismisses.
            Section {
                Button {} label: {
                    Text("\(BuildInfo.stage) v\(BuildInfo.version)")
                    Text(BuildInfo.date)
                }
                .disabled(true)
            }
        } label: {
            HStack(spacing: 5) {
                Text(mode.rawValue)
                    .fontWeight(.semibold)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
        }
        .menuOrder(.fixed)
        .tint(.primary)
        .accessibilityLabel("Mode: \(mode.rawValue). Switch mode")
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

/// The list sort control, shared by the Find and Inject toolbars (v1.4) so
/// the two pages' bubbles can never drift apart. `options` narrows the menu
/// where a mode lacks the data — Inject bands never carry a pulse (the HR
/// sensor only runs in ACTIVE), so the Inject page passes ID/Signal only.
struct BandSortMenu: View {
    @Binding var sortOption: BandSortOption
    var options: [BandSortOption] = BandSortOption.allCases

    var body: some View {
        Menu {
            Picker("Sort by", selection: $sortOption) {
                ForEach(options) { option in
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
    // SOS radiate phase (BETA 1.1): set when a completed 3 s hold on the SOS
    // dome actually commanded at least one band; drives the ring-cascade
    // background animation for 15 s, then auto-clears.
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
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(.primary)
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
                // Trails the dome by 250 ms so the two bottom controls arrive
                // as a sequence, not one block (v1.14 user request).
                .depthBottomEntrance(delay: 1.13)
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

    /// A completed 3 s hold on the SOS dome. Sends the wake burst and, when
    /// at least one band could be commanded, starts the 15 s ring-cascade
    /// radiate phase. Returns false when nothing was commandable
    /// (restored/mesh-only bands have no direct peripheral) so the dome can
    /// SAY so instead of pretending the SOS went out.
    private func activateSOS() -> Bool {
        let sent = scanner.wakeAll()
        guard sent > 0 else { return false }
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

/// Taptic Engine driver for the SOS hold countdown (v1.2.2).
///
/// The clicks used to come from `.sensoryFeedback(trigger: countdown)`, which
/// schedules the haptic through SwiftUI's own update pass and offers no way to
/// pre-warm the Taptic Engine. A cold engine costs tens of milliseconds on the
/// FIRST click of a hold — the ring band lit and the numeral changed while the
/// click was still arriving, which is exactly the "clicks and animation don't
/// sync up" the operator reported. A single retained generator, `prepare()`d
/// at touch-down and again right after every click, stays warm for the whole
/// 3 s hold, and firing it imperatively puts the click in the SAME statement
/// as the visual change instead of a later SwiftUI pass.
///
/// Main-thread only by construction: every call site is a gesture callback or
/// a `@MainActor` task inside `SOSDomeButton`.
@MainActor
final class SOSHaptics {
    static let shared = SOSHaptics()

    private let impact = UIImpactFeedbackGenerator(style: .heavy)
    private let notice = UINotificationFeedbackGenerator()

    private init() {}

    /// Spin the engine up ahead of the first click (dome appearing/arming and
    /// again at touch-down). A prepared engine idles back down after a few
    /// seconds, hence the re-prepare on every click below.
    func warmUp() {
        impact.prepare()
        notice.prepare()
    }

    /// One countdown click, at full intensity.
    func click() {
        impact.impactOccurred(intensity: 1.0)
        impact.prepare()      // keep it warm for the tick one second from now
    }

    func success() {
        notice.notificationOccurred(.success)
    }
}

/// The SOS dome (BETA 1.1, `design_handoff_sos_button` variant 4a "Solid
/// Dome"): a ⌀ 236 pt system-red circle centered at the backdrop's ring
/// origin (50 % width, 102 % height) — it fills the innermost target ring
/// exactly and rises ~100 pt above the bottom edge as a dome. The white
/// heavy "SOS" label sits 74 pt above the circle center.
///
/// Arming is HOLD-based, not tap-based (a rescue-scene pocket tap must not
/// wake a whole fleet): a quick tap only shows a "hold for 3 seconds" hint;
/// a sustained press counts 3-2-1 on the dome with a strong Taptic hit per
/// second while the backdrop's `SOSCountdownLadder` locks ring bands in
/// outward (BETA 1.2, via the `holdRungs` binding — bumped on the exact
/// countdown ticks so ring and click stay synchronous), and completing the 3 s
/// hold fires `onActivate` — ContentView sends the wake burst and starts
/// the 15 s `SOSRingCascade` radiate phase. Releasing early cancels and
/// shows the hint. `onActivate` returning false (nothing commandable)
/// surfaces the "no direct link" hint instead of pretending the SOS went
/// out.
struct SOSDomeButton: View {
    /// False greys the dome and ignores presses (no bands / BT down / a
    /// send already in flight).
    let enabled: Bool
    /// True while the 15 s radiate phase runs — the dome stays red but
    /// refuses a re-trigger.
    let radiating: Bool
    /// Lit ring-band count (0–3) for the backdrop's `SOSCountdownLadder`,
    /// bumped in the SAME statement as each countdown tick and click. Held in
    /// a reference type (see `SOSHoldState`) and taken as a plain `let`: the
    /// dome writes it and never reads it, so a tick repaints the ladder only.
    let hold: SOSHoldState
    let onActivate: () -> Bool

    @State private var countdown: Int?
    @State private var hint: String?
    @State private var holdTask: Task<Void, Never>?
    @State private var hintTask: Task<Void, Never>?
    // Suppresses the released-early hint on the release that FOLLOWS a
    // completed hold (the trigger fires while the finger is still down).
    @State private var didTrigger = false
    @State private var isPressing = false

    private let domeDiameter: CGFloat = 236

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            // Ring origin: 2 % of height below the bottom edge — the same
            // rule the backdrop's gradients use, so the dome always fills
            // the innermost ring band exactly.
            let centerY = geo.size.height * 1.02
            ZStack {
                if let hint {
                    Text(hint)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(SoteriaDesign.emergency)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frame(maxWidth: 300)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        // 76 pt above the dome's crown (v1.2.2, was 32): at
                        // 32 the capsule sat right on the hemisphere and read
                        // as part of the button.
                        .position(x: w / 2, y: centerY - domeDiameter / 2 - 76)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                Circle()
                    .fill(enabled || radiating
                          ? SoteriaDesign.emergency
                          : SoteriaDesign.unavailable.opacity(0.55))
                    .frame(width: domeDiameter, height: domeDiameter)
                    .shadow(color: (enabled || radiating)
                                ? SoteriaDesign.emergency.opacity(0.45)
                                : .clear,
                            radius: 15, x: 0, y: -6)
                    // Slight press feedback during an armed hold (spec's
                    // optional ~0.97 scale); keyed to the countdown, not
                    // raw touch, so a press on a disabled dome stays inert.
                    .scaleEffect(countdown != nil ? 0.97 : 1)
                    .position(x: w / 2, y: centerY)
                    // NOT onLongPressGesture: its maximumDistance cancels the
                    // hold the moment the finger drifts, and the dome sits in
                    // the home-indicator zone where a wobbly press reads as
                    // the app-switcher swipe. This zero-distance drag is a
                    // pure touch-down/touch-up press — only LIFTING the
                    // finger cancels; movement never does. The 3 s trigger
                    // comes from the countdown task itself.
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                guard !isPressing else { return }
                                isPressing = true
                                beginHold()
                            }
                            .onEnded { _ in
                                isPressing = false
                                endHold()
                            }
                    )
                    .accessibilityLabel("Send SOS")
                    .accessibilityHint("Hold for three seconds to wake every reachable band")
                    .accessibilityAddTraits(.isButton)
                Group {
                    if let countdown {
                        Text("\(countdown)")
                            .font(.system(size: 34, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText(countsDown: true))
                    } else {
                        // 28 pt (up from the handoff's 20 pt, user request
                        // BETA 1.2); tracking stays the spec's 0.06 em.
                        Text("SOS")
                            .font(.system(size: 28, weight: .heavy))
                            .tracking(1.7)
                    }
                }
                .foregroundStyle(.white)
                .position(x: w / 2, y: centerY - 74)
                .allowsHitTesting(false)
            }
        }
        // Warm the Taptic Engine as soon as the dome can actually be armed,
        // so even the touch-down click of a hold starts from a ready engine
        // (it is re-warmed at touch-down and after every tick as well).
        .onAppear { if enabled { SOSHaptics.shared.warmUp() } }
        .onChange(of: enabled) { _, on in
            if on { SOSHaptics.shared.warmUp() }
        }
        // The dome overlaps the home-indicator zone, and iOS happily reads a
        // slightly-moving SOS hold as the app-switcher swipe — yanking the
        // app upward and killing the countdown. While the dome is armed the
        // bottom edge gesture is DEFERRED: a hold belongs to the dome, and a
        // deliberate app-switch swipe still works, it just needs the
        // standard second, firmer swipe. Must be active BEFORE the touch
        // lands (the system arbitrates at touch-down), hence gated on
        // `enabled`, not on the press itself.
        .defersSystemGestures(on: enabled ? .bottom : [])
    }

    private func beginHold() {
        guard enabled, !radiating else { return }
        didTrigger = false
        // Top the engine up for the two ticks that follow; the touch-down
        // click itself goes out in tick(to:rungs:) below.
        SOSHaptics.shared.warmUp()
        tick(to: 3, rungs: 1)
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            // Deadlines off ONE start instant, not three chained one-second
            // sleeps: a sleep only guarantees a MINIMUM, so chaining them let
            // each tick land a little later than the last and the hold ran
            // measurably past 3 s.
            let start = ContinuousClock.now
            for n in [2, 1] {                  // "2" → 2 bands, "1" → 3 bands
                try? await Task.sleep(until: start + .seconds(3 - n),
                                      clock: .continuous)
                guard !Task.isCancelled else { return }
                tick(to: n, rungs: 4 - n)
            }
            try? await Task.sleep(until: start + .seconds(3), clock: .continuous)
            guard !Task.isCancelled else { return }
            trigger()
        }
    }

    /// One countdown step: click, numeral, ring band — in that order and in
    /// one MainActor statement (v1.2.2). The click leads deliberately: the
    /// Taptic Engine still has a small latency of its own, while the numeral
    /// and the ring band land on the next display refresh, so firing the
    /// haptic first is what puts all three in the same perceived instant.
    private func tick(to value: Int, rungs: Int) {
        SOSHaptics.shared.click()
        withAnimation(.snappy(duration: 0.15)) { countdown = value }
        hold.rungs = rungs
    }

    private func endHold() {
        holdTask?.cancel()
        holdTask = nil
        hold.rungs = 0
        let releasedEarly = countdown != nil && !didTrigger
        withAnimation(.snappy(duration: 0.15)) { countdown = nil }
        if releasedEarly {
            showHint("Hold the button for 3 seconds to send SOS")
        }
    }

    private func trigger() {
        didTrigger = true
        holdTask?.cancel()
        holdTask = nil
        SOSHaptics.shared.success()
        // Zero the ladder BEFORE activating: its fade-out and the cascade's
        // first wave then start in the same tick — the hand-off.
        hold.rungs = 0
        withAnimation(.snappy(duration: 0.15)) { countdown = nil }
        if !onActivate() {
            showHint("No direct link to any band yet — move closer and retry.")
        }
    }

    private func showHint(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) { hint = text }
        hintTask?.cancel()
        hintTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { hint = nil }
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
                                    .fontWeight(.bold)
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
                        // mode right now — not asleep. Same wording as the
                        // Inject page's badge (was "SETUP" before v1.6).
                        Text("INJECT")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(SoteriaDesign.normal)
                            .accessibilityLabel("Inject mode")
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
                // Medical fields 6–8 (v1.14) — each renders only when the
                // wearer's identity actually carries it.
                if let blood = identity.bloodType {
                    Label("Blood \(blood)", systemImage: "drop.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let predispositions = identity.predispositions {
                    Label(predispositions, systemImage: "cross.case.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let contact = identity.emergencyContact {
                    Label(contact, systemImage: "phone.fill")
                        .font(.caption)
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

    // v6.1 traffic-light thresholds (keep in sync with InjectBandRow):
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
}

// BlinkingDots lives in SoteriaDesign.swift — shared with the Inject rows.

#Preview {
    ContentView()
}
