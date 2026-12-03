//
//  LaunchIntro.swift
//  Soteria — launch intro "Radar sweep" (design handoff
//  `intro_radar_sweep`, option 1d)
//
//  A radar cone sweeps once around the Find backdrop's ring origin while the
//  target rings, the dot grid and the SOS dome fade in behind it, the SOTERIA
//  wordmark condenses out of wide tracking and dissolves, and the existing
//  mode surface finally rises into place. ~1.35 s end to end.
//
//  ANIMATION ONLY. Nothing here changes a pixel of the settled app: the
//  scenery is drawn on a copy of the backdrop layers that is removed once it
//  is identical to the live ones, and every entrance wrapper is visually
//  inert (`opacity(1)` / `offset(.zero)`) as soon as the intro is over —
//  the same invariant the depth-push mode transition lives by.
//
//  WHEN IT PLAYS (user rule, deliberately wider than the handoff's
//  "once per cold launch"): on every cold launch, and again whenever the app
//  is reopened after having been CLOSED — backgrounded — for 10 s or more.
//  Control Center, the notification shade and an incoming call only make the
//  scene `.inactive`; the app was never closed, so those never replay it.
//

import SwiftUI
// Explicit: this SDK does not vend @Published/ObservableObject through
// SwiftUI alone (same reason SoteriaDesign and SurveyEngine import it).
import Combine

// MARK: - Timeline

/// Every number the handoff specifies, in one place. t = 0 is the first
/// frame of the intro.
enum IntroTiming {
    // Radar sweep: one linear turn, cone 70° wide.
    static let sweep = 0.85
    static let sweepCone = 70.0
    static let sweepFadeIn = 0.06         // fraction of the turn
    static let sweepFadeOut = 0.80        // fraction of the turn

    // Ring bands, inner → outer, each a 0.35 s ease-out fade timed so the
    // band lights as the cone passes over it. The innermost band shares the
    // first delay: it sits under the SOS dome, which is translucent grey
    // while the dome is disabled, so it must be revealed too.
    static let bandDelays: [Double] = [0.15, 0.15, 0.35, 0.55]
    static let bandFade = 0.35

    static let gridDelay = 0.20
    static let gridFade = 0.50            // linear

    static let domeDelay = 0.55
    static let domeFade = 0.30            // ease-out

    static let uiDelay = 0.95
    static let uiFade = 0.40              // cubic-bezier(0.2, 0.7, 0.2, 1)
    static let uiRise: CGFloat = 12       // translateY −12 pt → 0

    /// The visible sequence is over at 1.35 s, when the surface has fully
    /// landed. Only THEN does the scenery copy fade out, and that fade is
    /// invisible by construction: the copy is identical to the live backdrop
    /// and dome it covers, and both are already at full opacity underneath
    /// it. Fading it any earlier would show the dome through a half-faded
    /// copy AND a half-faded real one at once — a visible dip. It is a fade
    /// rather than a cut only so any sub-pixel difference at the band edges
    /// resolves gradually.
    static let settled = 1.35
    static let handoffDelay = settled
    static let handoffFade = 0.25
    static let total = settled + handoffFade

    // Wordmark: 1.0 s, CSS "ease" on each segment.
    static let wordmark = 1.0
    static let wordmarkIn = 0.30          // opacity 0 → 1
    static let wordmarkOut = 0.70         // opacity 1 → 0 from here to 1.0
    static let wordmarkSize: CGFloat = 42
    static let wordmarkWide: CGFloat = 0.45 * wordmarkSize   // 0.45 em
    static let wordmarkTight: CGFloat = 0.06 * wordmarkSize  // 0.06 em
    /// Top edge of the wordmark's line box: 392 pt on the handoff's 844 pt
    /// frame, kept proportional so taller devices place it the same way.
    static let wordmarkTop = 392.0 / 844.0

    // Reduce Motion: a static wordmark card, then one crossfade.
    static let reducedHold = 0.40
    static let reducedFade = 0.30

    /// Reopening the app this long (or longer) after it was closed replays
    /// the intro. Shorter absences are a glance away, not a new launch.
    static let replayAfterAway: Duration = .seconds(10)
}

/// The Find backdrop's target-ring bands, as the intro redraws them.
///
/// LOCK-STEP: these radii and alphas are `SoteriaBackdrop.findBackdrop`'s,
/// and are also mirrored by `SOSRingCascade` and `SOSCountdownLadder` —
/// change the ring geometry in all four places or the overlays drift off
/// the rings they are supposed to light.
enum IntroRings {
    static let bands: [(inner: CGFloat, outer: CGFloat, alpha: Double)] = [
        (0,   118, 0.16),
        (118, 238, 0.11),
        (238, 358, 0.07),
        (358, 478, 0.035)
    ]
    static let outerRadius: CGFloat = 478
    /// Sweep cone alpha, and the dot grid's — both handoff values.
    static let sweepAlpha = 0.30
    static let gridAlpha = 0.38
}

// MARK: - Sequence state

/// Drives the intro and tells the surfaces when to appear.
///
/// A reference type in ContentView's plain `@State` (the `SOSHoldState`
/// pattern, v1.2.2): ContentView must NOT observe it, or each of the six
/// keyframes would re-evaluate the whole band list. Only the scenery layer
/// and the small entrance wrappers observe it, and each keyframe publishes
/// exactly once — the fades themselves are interpolated by SwiftUI from a
/// single `withAnimation`, never sampled per frame.
@MainActor
final class IntroSequence: ObservableObject {

    enum Stage: Equatable {
        /// Before the first frame has had a chance to start the intro. The
        /// scenery is already mounted (flat base only), so the launch image
        /// never flashes the finished UI or the un-revealed backdrop.
        case waiting
        /// Running, with the wall-clock instant the run began — the sweep
        /// and the wordmark use it as their timebase.
        case running(Date)
        case finished
    }

    @Published private(set) var stage: Stage = .waiting
    @Published private(set) var reduceMotion = false

    // Staged reveal values: 0 = hidden, 1 = fully revealed. Each is written
    // once per keyframe inside a `withAnimation`, so the views reading them
    // interpolate on their own.
    @Published private(set) var bands: [Double] = [0, 0, 0, 0]
    @Published private(set) var grid: Double = 0
    @Published private(set) var accent: Double = 0     // Inject's glow
    @Published private(set) var dome: Double = 0
    @Published private(set) var ui: Double = 0
    @Published private(set) var cover: Double = 1      // scenery hand-off
    /// Reduce Motion only: the static wordmark card's own fade-out. The
    /// animated path drives the wordmark from its timeline instead.
    @Published private(set) var wordmark: Double = 1
    /// True once the surface has fully landed and can take touches again.
    /// The scenery lingers a moment past this, invisibly.
    @Published private(set) var interactive = false

    /// Non-nil only while the sequence is actually playing.
    var startedAt: Date? {
        if case .running(let at) = stage { return at }
        return nil
    }

    /// True while any part of the intro is still on screen.
    var isPresenting: Bool { stage != .finished }

    private var driver: Task<Void, Never>?
    private var didLaunch = false
    private var pendingLaunch = false
    /// A qualifying reopen has been seen at `.inactive` and the curtain is
    /// already up; the sequence itself starts on `.active`.
    private var armed = false
    /// Monotonic instant the app was last backgrounded. `ContinuousClock`
    /// keeps counting while the process is suspended and, unlike `Date`,
    /// cannot be moved by an NTP correction or a timezone change.
    private var awaySince: ContinuousClock.Instant?

    init() {
        // Safety net: `waiting` hides the whole UI behind a flat cover, so a
        // launch that somehow never reaches `launched(phase:reduceMotion:)`
        // must not be able to strand the app on a blank screen.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.stage == .waiting else { return }
            self.finish()
        }
    }

    // MARK: Triggers

    /// Cold launch. Called once from ContentView's root `onAppear`; if the
    /// scene is not foreground yet (a launch straight into the background,
    /// e.g. CoreBluetooth state restoration) the intro waits for the first
    /// `.active` instead of playing to nobody.
    func launched(phase: ScenePhase, reduceMotion: Bool) {
        guard !didLaunch else { return }
        didLaunch = true
        if phase == .active {
            start(reduceMotion: reduceMotion)
        } else {
            pendingLaunch = true
        }
    }

    /// Scene-phase changes.
    ///
    /// `.background` starts the away clock and finishes any half-played
    /// intro — a glance back must show the settled UI, not a frozen sweep.
    ///
    /// `.active` replays the intro if the app was away long enough.
    ///
    /// `.inactive` means one of two things, told apart by whether the away
    /// clock is running. On the way OUT (clock not started yet) it is
    /// Control Center, the notification shade, the app switcher or a system
    /// alert — none of which close the app, so nothing happens. On the way
    /// BACK IN it is the system's app-opening animation, and if this reopen
    /// qualifies the curtain goes up right there: the flat base covers the
    /// old screen for the rest of the zoom, so the operator never sees the
    /// previous session flash past before the intro starts. The sequence
    /// itself still waits for `.active`, so none of it is spent behind the
    /// system animation.
    func scenePhaseChanged(to phase: ScenePhase, reduceMotion: Bool) {
        switch phase {
        case .active:
            if pendingLaunch {
                pendingLaunch = false
                armed = false
                awaySince = nil
                start(reduceMotion: reduceMotion)
                return
            }
            if armed || isAwayLongEnough {
                armed = false
                awaySince = nil
                start(reduceMotion: reduceMotion)
                return
            }
            awaySince = nil
        case .background:
            if isPresenting { finish() }
            armed = false
            // Keep the ORIGINAL moment the app was closed: a peek at the app
            // switcher that goes nowhere must not restart the away clock.
            if awaySince == nil { awaySince = ContinuousClock.now }
        case .inactive:
            if isAwayLongEnough { arm() }
        @unknown default:
            break
        }
    }

    private var isAwayLongEnough: Bool {
        guard let awaySince else { return false }
        return ContinuousClock.now - awaySince >= IntroTiming.replayAfterAway
    }

    /// Raise the curtain without starting the clock: the scenery's flat base
    /// covers the screen and the surfaces are hidden, exactly as at launch.
    private func arm() {
        guard stage == .finished else { return }
        driver?.cancel()
        driver = nil
        armed = true
        var snap = Transaction(animation: nil)
        snap.disablesAnimations = true
        withTransaction(snap) {
            bands = [0, 0, 0, 0]
            grid = 0
            accent = 0
            dome = 0
            ui = 0
            cover = 1
            wordmark = 1
            interactive = false
            stage = .waiting
        }
    }

    // MARK: Playback

    func start(reduceMotion: Bool) {
        driver?.cancel()
        self.reduceMotion = reduceMotion
        // One synchronous, un-animated transaction: the surfaces must be
        // hidden and the scenery mounted in the SAME frame, with no implicit
        // animation inherited from whatever caused this call.
        var snap = Transaction(animation: nil)
        snap.disablesAnimations = true
        withTransaction(snap) {
            // Reduce Motion shows the finished card straight away and only
            // crossfades from it — no sweep, no stagger.
            bands = reduceMotion ? [1, 1, 1, 1] : [0, 0, 0, 0]
            grid = reduceMotion ? 1 : 0
            accent = reduceMotion ? 1 : 0
            dome = reduceMotion ? 1 : 0
            ui = 0
            cover = 1
            wordmark = 1
            interactive = false
            stage = .running(Date())
        }
        driver = Task { await self.run(reduceMotion: reduceMotion) }
    }

    /// Snap to the settled state: everything revealed, scenery gone. Used at
    /// the end of a run and whenever the app leaves the foreground mid-intro.
    func finish() {
        driver?.cancel()
        driver = nil
        var snap = Transaction(animation: nil)
        snap.disablesAnimations = true
        withTransaction(snap) {
            bands = [1, 1, 1, 1]
            grid = 1
            accent = 1
            dome = 1
            ui = 1
            cover = 1
            wordmark = 1
            interactive = true
            stage = .finished
        }
    }

    private func run(reduceMotion: Bool) async {
        // Deadlines measured off ONE start instant, never chained sleeps: a
        // sleep only guarantees a minimum, so chaining lets every step land
        // a little later than the last (the SOS countdown paid for this).
        let start = ContinuousClock.now
        @Sendable func hold(_ seconds: Double) async -> Bool {
            try? await Task.sleep(until: start + .seconds(seconds),
                                  clock: .continuous)
            return !Task.isCancelled
        }

        if reduceMotion {
            // One crossfade: the wordmark leaves as the surface arrives. The
            // scenery underneath keeps covering the live backdrop until the
            // surface has fully landed — same reason as IntroTiming.settled.
            guard await hold(IntroTiming.reducedHold) else { return }
            withAnimation(.easeInOut(duration: IntroTiming.reducedFade)) {
                ui = 1
                wordmark = 0
            }
            let landed = IntroTiming.reducedHold + IntroTiming.reducedFade
            guard await hold(landed) else { return }
            interactive = true
            withAnimation(.easeInOut(duration: IntroTiming.handoffFade)) { cover = 0 }
            guard await hold(landed + IntroTiming.handoffFade) else { return }
            finish()
            return
        }

        // Ring bands 0+1 light together (see IntroTiming.bandDelays); the
        // Inject surface has one accent layer instead of four rings, so it
        // rides the same beat.
        guard await hold(IntroTiming.bandDelays[0]) else { return }
        withAnimation(.easeOut(duration: IntroTiming.bandFade)) {
            bands[0] = 1
            bands[1] = 1
            accent = 1
        }

        guard await hold(IntroTiming.gridDelay) else { return }
        withAnimation(.linear(duration: IntroTiming.gridFade)) { grid = 1 }

        guard await hold(IntroTiming.bandDelays[2]) else { return }
        withAnimation(.easeOut(duration: IntroTiming.bandFade)) { bands[2] = 1 }

        guard await hold(IntroTiming.bandDelays[3]) else { return }
        withAnimation(.easeOut(duration: IntroTiming.bandFade)) { bands[3] = 1 }
        withAnimation(.easeOut(duration: IntroTiming.domeFade)) { dome = 1 }

        guard await hold(IntroTiming.uiDelay) else { return }
        withAnimation(.timingCurve(0.2, 0.7, 0.2, 1,
                                   duration: IntroTiming.uiFade)) { ui = 1 }

        guard await hold(IntroTiming.handoffDelay) else { return }
        interactive = true
        withAnimation(.easeInOut(duration: IntroTiming.handoffFade)) { cover = 0 }

        guard await hold(IntroTiming.total) else { return }
        finish()
    }
}

// MARK: - Scenery

/// Everything the sweep uncovers: the backdrop, the SOS dome, the cone and
/// the wordmark.
///
/// Mounted directly ABOVE the live `modeBackdropBase` and BELOW the mode
/// surfaces. An opaque `systemGroupedBackground` base hides the live
/// backdrop — which is fully drawn from the first frame and cannot be staged
/// in place — and the accent layers are re-drawn over it with per-band
/// reveal. The dome is not re-drawn but literally re-used (`SOSDomeButton`
/// with hit-testing off), so the copy can never drift from the real control.
/// By the time the surface has landed this layer is identical to what it
/// covers, so removing it is invisible. Renders nothing once the intro is
/// over.
struct LaunchIntroScenery: View {
    @ObservedObject var intro: IntroSequence
    let mode: AppMode
    /// The real dome's state, so the copy is the same colour it will be —
    /// grey until bands are reachable, red once they are.
    var domeArmed: Bool = false
    var domeRadiating: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    /// Write-only sink for the copy's countdown; nothing observes it and the
    /// copy can never be pressed.
    @State private var domeHold = SOSHoldState()

    var body: some View {
        if intro.isPresenting {
            ZStack {
                Color(.systemGroupedBackground)
                    .ignoresSafeArea()
                accentLayers
                if mode == .find {
                    // The real control, re-used rather than re-drawn: same
                    // ⌀ 236 pt geometry at the same ring origin, same colour
                    // rules, same shadow and label. Inert — the surface's own
                    // dome is the one that ever takes a touch.
                    SOSDomeButton(enabled: domeArmed,
                                  radiating: domeRadiating,
                                  hold: domeHold,
                                  onActivate: { false })
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .opacity(intro.dome)
                }
                if let startedAt = intro.startedAt {
                    WindowAnchoredPattern {
                        ZStack {
                            if !intro.reduceMotion {
                                IntroRadarSweep(startedAt: startedAt,
                                                color: sweepColor)
                            }
                            IntroWordmark(startedAt: startedAt,
                                          isStatic: intro.reduceMotion,
                                          staticOpacity: intro.wordmark)
                        }
                    }
                }
            }
            .opacity(intro.cover)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var accentLayers: some View {
        switch mode {
        case .find:
            // Redrawn rather than reused: the live backdrop paints all four
            // bands as ONE stepped radial gradient, which cannot be staged
            // band by band. Same radii, same alphas, same dark-mode rule.
            WindowAnchoredPattern {
                ZStack {
                    ForEach(IntroRings.bands.indices, id: \.self) { i in
                        let band = IntroRings.bands[i]
                        SOSRingBandShape(inner: band.inner, outer: band.outer)
                            .fill(SoteriaDesign.emergency.opacity(alpha(band.alpha)),
                                  style: FillStyle(eoFill: true))
                            .opacity(intro.bands[i])
                    }
                    SoteriaDotGrid(color: SoteriaDesign.emergency
                        .opacity(alpha(IntroRings.gridAlpha)))
                        .opacity(intro.grid)
                }
            }
        case .inject:
            // Inject's backdrop is a single glow plus the same dot grid, so
            // the real thing can simply be faded in over the base — no copy,
            // no geometry to keep in step.
            SoteriaBackdrop(mode: .inject)
                .opacity(intro.accent)
        }
    }

    /// The palette rule, unchanged: red belongs to SOS, so the sweep is red
    /// on the rescue surface and blue on the setup surface.
    private var sweepColor: Color {
        let base = mode == .inject ? SoteriaDesign.normal : SoteriaDesign.emergency
        return base.opacity(alpha(IntroRings.sweepAlpha))
    }

    /// Dark backgrounds swallow tint — the same ×1.5 (capped) accent rule
    /// `SoteriaBackdrop` and the SOS ring overlays use.
    private func alpha(_ light: Double) -> Double {
        colorScheme == .dark ? min(1.0, light * 1.5) : light
    }
}

/// The radar cone: a 70° angular gradient anchored at the ring origin,
/// turning once, linearly, in 0.85 s. Opacity 0 → 1 over the first 6 % of
/// the turn, held to 80 %, gone at 100 %.
private struct IntroRadarSweep: View {
    let startedAt: Date
    let color: Color

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = timeline.date.timeIntervalSince(startedAt)
            let turn = min(max(elapsed / IntroTiming.sweep, 0), 1)
            GeometryReader { geo in
                if turn < 1 {
                    Circle()
                        .fill(AngularGradient(
                            stops: [
                                .init(color: color, location: 0),
                                .init(color: color.opacity(0),
                                      location: IntroTiming.sweepCone / 360),
                                .init(color: color.opacity(0), location: 1)
                            ],
                            center: .center,
                            // −90° puts the cone's leading edge at 12
                            // o'clock, turning clockwise, like the handoff's
                            // `conic-gradient(from 0deg, …)`.
                            startAngle: .degrees(-90),
                            endAngle: .degrees(270)))
                        .frame(width: IntroRings.outerRadius * 2,
                               height: IntroRings.outerRadius * 2)
                        .rotationEffect(.degrees(turn * 360))
                        // The shared ring origin: 50 % width, 102 % height.
                        .position(x: geo.size.width * 0.5,
                                  y: geo.size.height * 1.02)
                        .opacity(opacity(turn))
                }
            }
        }
    }

    private func opacity(_ turn: Double) -> Double {
        if turn < IntroTiming.sweepFadeIn { return turn / IntroTiming.sweepFadeIn }
        if turn < IntroTiming.sweepFadeOut { return 1 }
        return (1 - turn) / (1 - IntroTiming.sweepFadeOut)
    }
}

/// SOTERIA, 42 pt system font with a black middle (`SO` thin, `TER` black,
/// `IA` thin), condensing out of 0.45 em tracking as it fades in, holding,
/// then dissolving by 1.0 s.
private struct IntroWordmark: View {
    let startedAt: Date
    /// Reduce Motion shows the finished card and crossfades it away.
    let isStatic: Bool
    /// Its opacity in that case, animated by the sequence.
    let staticOpacity: Double

    var body: some View {
        GeometryReader { geo in
            if isStatic {
                mark(tracking: IntroTiming.wordmarkTight,
                     opacity: staticOpacity, in: geo.size)
            } else {
                TimelineView(.animation) { timeline in
                    let t = min(max(timeline.date.timeIntervalSince(startedAt), 0),
                                IntroTiming.wordmark)
                    mark(tracking: tracking(t), opacity: opacity(t), in: geo.size)
                }
            }
        }
    }

    private func mark(tracking: CGFloat, opacity: Double, in size: CGSize) -> some View {
        (Text("SO").font(.system(size: IntroTiming.wordmarkSize, weight: .thin))
         + Text("TER").font(.system(size: IntroTiming.wordmarkSize, weight: .black))
         + Text("IA").font(.system(size: IntroTiming.wordmarkSize, weight: .thin)))
            .tracking(tracking)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .padding(.top, size.height * IntroTiming.wordmarkTop)
            .frame(maxHeight: .infinity, alignment: .top)
            .opacity(opacity)
    }

    private func opacity(_ t: Double) -> Double {
        if t < IntroTiming.wordmarkIn {
            return UnitBezier.ease.value(t / IntroTiming.wordmarkIn)
        }
        if t < IntroTiming.wordmarkOut { return 1 }
        let span = IntroTiming.wordmark - IntroTiming.wordmarkOut
        return 1 - UnitBezier.ease.value((t - IntroTiming.wordmarkOut) / span)
    }

    private func tracking(_ t: Double) -> CGFloat {
        guard t < IntroTiming.wordmarkOut else { return IntroTiming.wordmarkTight }
        let p = UnitBezier.ease.value(t / IntroTiming.wordmarkOut)
        return IntroTiming.wordmarkWide
            + (IntroTiming.wordmarkTight - IntroTiming.wordmarkWide) * p
    }
}

/// CSS `cubic-bezier(x1, y1, x2, y2)`, solved for a progress fraction.
/// SwiftUI can build these curves as an `Animation` but offers no way to
/// SAMPLE one, and the wordmark's tracking and opacity are driven off a
/// timeline rather than by an animation — so the curve is evaluated here.
struct UnitBezier {
    let x1, y1, x2, y2: Double

    /// CSS `ease`.
    static let ease = UnitBezier(x1: 0.25, y1: 0.1, x2: 0.25, y2: 1)

    func value(_ x: Double) -> Double {
        guard x > 0 else { return 0 }
        guard x < 1 else { return 1 }
        var t = x
        for _ in 0..<8 {                     // Newton–Raphson on x(t) = x
            let dx = curve(t, x1, x2) - x
            if abs(dx) < 1e-6 { break }
            let slope = slope(t, x1, x2)
            if abs(slope) < 1e-6 { break }
            t -= dx / slope
        }
        return curve(t, y1, y2)
    }

    private func curve(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let m = 1 - t
        return 3 * m * m * t * a + 3 * m * t * t * b + t * t * t
    }

    private func slope(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let m = 1 - t
        return 3 * m * m * a + 6 * m * t * (b - a) + 3 * t * t * (1 - b)
    }
}

// MARK: - Surface entrances

/// Holds a mode surface out of sight until the intro's last beat, then
/// fades it in and drops it 12 pt into place. Settled it is `opacity(1)` +
/// `offset(.zero)` — visually inert, exactly like the depth-push wrappers it
/// sits next to.
///
/// It wraps the WHOLE surface rather than its individual controls on
/// purpose: an iOS 26 toolbar draws its shared glass capsules even when the
/// controls inside them are fully transparent, so a per-item fade leaves
/// empty pills floating over the sweep (observed on device in BETA 1.22).
/// Fading the surface as one unit takes the bar chrome with it — and it is
/// what the handoff asks for anyway ("the whole existing content layer").
///
/// It also gates hit-testing: an invisible control must not be tappable.
private struct IntroSurfaceEntrance: ViewModifier {
    @ObservedObject var intro: IntroSequence

    func body(content: Content) -> some View {
        content
            .opacity(intro.ui)
            .offset(y: (intro.ui - 1) * IntroTiming.uiRise)
            .allowsHitTesting(intro.interactive)
    }
}

/// Cancels that 12 pt drop for the SOS dome. The dome was already uncovered
/// by the sweep half a second earlier (as its stand-in in the scenery), so
/// it must be standing still when the surface lands over it — otherwise the
/// real dome slides across its own stand-in. Settled: `offset(.zero)`.
private struct IntroSteadyDome: ViewModifier {
    @ObservedObject var intro: IntroSequence

    func body(content: Content) -> some View {
        content.offset(y: (1 - intro.ui) * IntroTiming.uiRise)
    }
}

extension View {
    /// A whole mode surface — toolbar, content and bottom controls — landing
    /// on the intro's last beat (0.95 s).
    func introUIEntrance(_ intro: IntroSequence) -> some View {
        modifier(IntroSurfaceEntrance(intro: intro))
    }

    /// Find's SOS dome: exempt from the surface's entrance drop.
    func introSteadyDome(_ intro: IntroSequence) -> some View {
        modifier(IntroSteadyDome(intro: intro))
    }
}
