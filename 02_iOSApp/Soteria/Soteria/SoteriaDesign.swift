import SwiftUI
// Explicit: this SDK does not vend @Published/ObservableObject through
// SwiftUI alone (same reason SurveyEngine imports it).
import Combine

/// Shared visual language for every rescuer-facing surface.
///
/// Semantic colours are intentionally small and strict:
/// red = SOS/danger/destructive, blue = operational emphasis, purple = mesh,
/// grey = unavailable/lost. Ordinary controls keep the system primary colour.
/// Liquid Glass is system-rendered so Reduce
/// Transparency and the other accessibility appearance preferences remain
/// authoritative.
enum SoteriaDesign {
    static let emergency = Color.red
    static let normal = Color.blue
    static let mesh = Color.purple
    static let unavailable = Color.gray
    static let cardRadius: CGFloat = 22
    static let pagePadding: CGFloat = 14
}

/// Stable layout metrics for icon-only toolbar controls. A common square keeps
/// every trailing control on one visual centerline; publishing both text
/// baselines at that center also prevents an SF Symbol or ProgressView from
/// changing the row's baseline when the share control enters its busy state.
struct SoteriaToolbarIconLabel<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .frame(width: 20, height: 20, alignment: .center)
            .alignmentGuide(.firstTextBaseline) { dimensions in
                dimensions[VerticalAlignment.center]
            }
            .alignmentGuide(.lastTextBaseline) { dimensions in
                dimensions[VerticalAlignment.center]
            }
    }
}

private struct SoteriaGlassCard: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency {
            content
                .background(Color(.secondarySystemGroupedBackground), in: shape)
                .overlay(shape.strokeBorder(.quaternary))
        } else {
            // Interactive regular glass (v6.2.1): plain .regular renders a
            // milkier, fully frosted platter, while `.buttonStyle(.glass)`
            // controls use the clearer interactive variant — the mismatch made
            // band bubbles look like a different material than the buttons
            // beside them. The rows are tappable, so interactive is also the
            // semantically right glass.
            content.glassEffect(.regular.interactive(), in: shape)
        }
    }
}

extension View {
    func soteriaGlassCard(radius: CGFloat = SoteriaDesign.cardRadius) -> some View {
        modifier(SoteriaGlassCard(radius: radius))
    }

    /// Canonical band-row bubble used by the list and map sheet.
    func soteriaBandBubble() -> some View {
        padding(14).soteriaGlassCard()
    }
}

// MARK: - Window-anchored pattern geometry (v1.13.1)

/// The full window size (bounds INCLUDING safe areas), injected by
/// ContentView's root GeometryReader. The backdrops and SOS ring overlays
/// anchor their pattern geometry to this instead of their own frame: while
/// a surface is inside a depth-push mode transition, the `.ignoresSafeArea()`
/// expansion inside the transitioning subtree fails at the bottom edge
/// (observed on device: the frame stays 34 pt short until the outgoing
/// surface unmounts), which used to shift every bottom-anchored ring/glow
/// up by that amount and snap it down when the transition ended. `.zero`
/// (not injected — previews) falls back to frame-derived geometry.
private struct SoteriaWindowSizeKey: EnvironmentKey {
    static let defaultValue: CGSize = .zero
}

extension EnvironmentValues {
    var soteriaWindowSize: CGSize {
        get { self[SoteriaWindowSizeKey.self] }
        set { self[SoteriaWindowSizeKey.self] = newValue }
    }
}

/// Lays the pattern out at the FULL window frame, wherever this view's own
/// frame happens to sit: the pattern is sized to `soteriaWindowSize` and
/// shifted so its top-left lands on the window's origin (SwiftUI's `.global`
/// space is window coordinates). When layout is healthy this is pixel-
/// identical to the old `.ignoresSafeArea()` expansion; when a transition
/// leaves the frame short (see `SoteriaWindowSizeKey`), the pattern keeps
/// its true position — overlay content is not clipped, so it still covers
/// the whole screen — instead of riding the broken frame.
/// (Internal, not private: the launch intro re-uses this so its scenery
/// copy is laid out at exactly the same window frame as the backdrop it
/// covers — see LaunchIntro.swift.)
struct WindowAnchoredPattern<Pattern: View>: View {
    @ViewBuilder var pattern: Pattern
    @Environment(\.soteriaWindowSize) private var window

    var body: some View {
        GeometryReader { geo in
            let global = geo.frame(in: .global)
            let anchored = window != .zero
            Color.clear
                .overlay(alignment: .topLeading) {
                    pattern
                        .frame(width: anchored ? window.width : geo.size.width,
                               height: anchored ? window.height : geo.size.height)
                        .offset(x: anchored ? -global.minX : 0,
                                y: anchored ? -global.minY : 0)
                }
        }
        // Still claim the expanded frame so the base fill reaches the edges
        // whenever layout is healthy; the anchoring above only matters in
        // the transition window where this expansion under-delivers.
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Page backdrop. Since v6.2 the Find and Inject surfaces use the
/// design-handoff mode backdrops (flat `systemGroupedBackground` base plus
/// static accent layers) so the operator instantly sees which mode is active:
///
/// - `.find`   — red bottom-anchored "target rings" (flat stepped fills, hard
///               edges) + a fine red dot grid fading in from the top-left.
/// - `.inject` — a soft blue glow rising from the bottom + the same dot grid
///               in blue.
/// - `nil`     — the original restrained blue/purple gradient, kept ONLY for
///               the survey map, which needs a quiet stage under its own
///               metric grid and markers.
///
/// Geometry and alphas are the handoff spec verbatim (ring bands 118 pt wide
/// to radius 478 on a 520 pt circle at 102 % height; glow ellipse 130 % × 42 %
/// at 106 % height fading out at 72 %; 1 pt dots on a 14 pt grid, 135° fade
/// from 8 % to 68 %). Accents are the system red/blue the app already uses.
/// In dark mode every accent alpha is multiplied by 1.5 (capped) — dark
/// backgrounds swallow tint. Purely static decoration: no animation, no
/// hit-testing.
struct SoteriaBackdrop: View {
    enum Mode { case find, inject }
    var mode: Mode? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Window-anchored (v1.13.1): the ring/glow geometry derives from the
        // window frame, not this view's own — see WindowAnchoredPattern for
        // the depth-push safe-area failure this absorbs.
        WindowAnchoredPattern {
            switch mode {
            case .find:   findBackdrop
            case .inject: injectBackdrop
            case nil:     legacyGradient
            }
        }
    }

    private func alpha(_ light: Double) -> Double {
        colorScheme == .dark ? min(1.0, light * 1.5) : light
    }

    private var findBackdrop: some View {
        let red = SoteriaDesign.emergency
        // Duplicated stops at each band boundary make the fills stepped
        // (hard edges) instead of a smooth radial blend.
        let stops: [Gradient.Stop] = [
            .init(color: red.opacity(alpha(0.16)),  location: 0),
            .init(color: red.opacity(alpha(0.16)),  location: 118 / 520),
            .init(color: red.opacity(alpha(0.11)),  location: 118 / 520),
            .init(color: red.opacity(alpha(0.11)),  location: 238 / 520),
            .init(color: red.opacity(alpha(0.07)),  location: 238 / 520),
            .init(color: red.opacity(alpha(0.07)),  location: 358 / 520),
            .init(color: red.opacity(alpha(0.035)), location: 358 / 520),
            .init(color: red.opacity(alpha(0.035)), location: 478 / 520),
            .init(color: red.opacity(0),            location: 478 / 520)
        ]
        return ZStack {
            Color(.systemGroupedBackground)
            RadialGradient(stops: stops,
                           center: UnitPoint(x: 0.5, y: 1.02),
                           startRadius: 0, endRadius: 520)
            SoteriaDotGrid(color: red.opacity(alpha(0.38)))
        }
    }

    private var injectBackdrop: some View {
        let blue = SoteriaDesign.normal
        return ZStack {
            Color(.systemGroupedBackground)
            // Ellipse glow: a circular gradient sized to the vertical radius,
            // stretched horizontally to the spec's 130 % width.
            GeometryReader { geo in
                let rx = 1.30 * geo.size.width
                let ry = 0.42 * geo.size.height
                Circle()
                    .fill(RadialGradient(
                        stops: [
                            .init(color: blue.opacity(alpha(0.24)), location: 0),
                            .init(color: blue.opacity(0),           location: 0.72)
                        ],
                        center: .center, startRadius: 0, endRadius: ry))
                    .frame(width: ry * 2, height: ry * 2)
                    .scaleEffect(x: rx / ry, y: 1)
                    .position(x: 0.5 * geo.size.width, y: 1.06 * geo.size.height)
            }
            SoteriaDotGrid(color: blue.opacity(alpha(0.38)))
        }
    }

    private var legacyGradient: some View {
        // Keep this layer opaque. The root Find backdrop deliberately remains
        // mounted during mode transitions; a translucent map gradient would let
        // its red dot grid and target rings show through the survey canvas.
        ZStack {
            Color(.systemGroupedBackground)
            LinearGradient(
                colors: [
                    Color.clear,
                    SoteriaDesign.normal.opacity(0.08),
                    SoteriaDesign.mesh.opacity(0.06),
                    Color.clear
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

/// The mode backdrops' fine dot pattern: 1 pt-radius dots on a 14 pt square
/// grid, masked so it is fully visible at the top-left and fades out ~68 % of
/// the way toward the bottom-right. Static; drawn once per size change.
/// (Internal, not private: the launch intro fades an identical instance in
/// over its own base — see LaunchIntro.swift.)
struct SoteriaDotGrid: View {
    let color: Color
    private let spacing: CGFloat = 14
    private let dotRadius: CGFloat = 1

    var body: some View {
        Canvas { context, size in
            var path = Path()
            var y: CGFloat = 0
            while y <= size.height + dotRadius {
                var x: CGFloat = 0
                while x <= size.width + dotRadius {
                    path.addEllipse(in: CGRect(x: x - dotRadius, y: y - dotRadius,
                                               width: dotRadius * 2, height: dotRadius * 2))
                    x += spacing
                }
                y += spacing
            }
            context.fill(path, with: .color(color))
        }
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0.08),
                    .init(color: .clear, location: 0.68)
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        )
    }
}

/// SOS ring cascade (BETA 1.1, from the `design_handoff_sos_button` spec):
/// while an SOS send is radiating, the Find backdrop's four stepped ring
/// bands flash brighter IN SEQUENCE from the center outward — a wave
/// propagating from the SOS dome. Overlay alphas red @ 0.24 (× 1.5 dark,
/// same rule as the backdrop); per-band keyframes over a 10 s loop
/// (peak at 7 %, gone by 20 %, ease-out), band *i* delayed i × 0.9 s.
/// The 15 s radiate window ends exactly after the second wave's flashes
/// have all faded, so the abrupt unmount is invisible.
///
/// Mounted directly above `SoteriaBackdrop(mode: .find)` in ContentView's
/// `modeBackdropBase` (same ring origin and radii — change them in
/// lock-step) and below all content. Renders nothing while `startedAt` is
/// nil. Reduce Motion: the cascade becomes a static gentle brighten of all
/// bands (red @ 0.12).
struct SOSRingCascade: View {
    /// Wall-clock moment the radiate phase began; nil = inactive.
    var startedAt: Date?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Backdrop band radii (pt from the ring origin at 50 % w / 102 % h).
    private static let bands: [(inner: CGFloat, outer: CGFloat)] =
        [(0, 118), (118, 238), (238, 358), (358, 478)]
    private static let period  = 10.0   // s per loop
    private static let stagger = 0.9    // s of per-band delay
    private static let rise    = 0.7    // 7 % of 10 s — flash peak
    private static let fall    = 2.0    // 20 % of 10 s — flash gone

    var body: some View {
        if let startedAt {
            if reduceMotion {
                ringOverlay(opacities: [1, 1, 1, 1], baseAlpha: alpha(0.12))
            } else {
                TimelineView(.animation) { timeline in
                    let t = timeline.date.timeIntervalSince(startedAt)
                    ringOverlay(
                        opacities: Self.bands.indices.map {
                            flash(t - Double($0) * Self.stagger)
                        },
                        baseAlpha: alpha(0.24))
                }
            }
        }
    }

    private func alpha(_ light: Double) -> Double {
        colorScheme == .dark ? min(1.0, light * 1.5) : light
    }

    /// Keyframed flash opacity for one band, given time since ITS cycle
    /// start (may be negative before the stagger delay has elapsed).
    private func flash(_ local: Double) -> Double {
        guard local >= 0 else { return 0 }
        let m = local.truncatingRemainder(dividingBy: Self.period)
        if m < Self.rise {
            let v = m / Self.rise
            return 1 - (1 - v) * (1 - v)            // ease-out up
        }
        if m < Self.fall {
            let v = (m - Self.rise) / (Self.fall - Self.rise)
            return (1 - v) * (1 - v)                // ease-out down
        }
        return 0
    }

    private func ringOverlay(opacities: [Double], baseAlpha: Double) -> some View {
        // Window-anchored like the backdrop it brightens (v1.13.1) — the two
        // must share one geometry source or the flash bands drift off the
        // rings whenever the frame resolves short (mode-flip transitions).
        WindowAnchoredPattern {
            ringCanvas(opacities: opacities, baseAlpha: baseAlpha)
        }
    }

    private func ringCanvas(opacities: [Double], baseAlpha: Double) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width * 0.5, y: size.height * 1.02)
            for (i, band) in Self.bands.enumerated() {
                let o = opacities[i]
                guard o > 0.001 else { continue }
                var path = Path()
                path.addEllipse(in: CGRect(x: center.x - band.outer,
                                           y: center.y - band.outer,
                                           width: band.outer * 2,
                                           height: band.outer * 2))
                if band.inner > 0 {
                    path.addEllipse(in: CGRect(x: center.x - band.inner,
                                               y: center.y - band.inner,
                                               width: band.inner * 2,
                                               height: band.inner * 2))
                }
                context.fill(path,
                             with: .color(SoteriaDesign.emergency.opacity(baseAlpha * o)),
                             style: FillStyle(eoFill: true))
            }
        }
    }
}

/// How many `SOSCountdownLadder` ring bands are lit during an SOS hold.
///
/// A reference type on purpose (v1.2.2). This was a ContentView `@State Int`
/// handed to the dome as a `@Binding`, so every countdown tick invalidated
/// ContentView itself — re-evaluating the mode switch, the whole Find surface
/// and the band list in the exact frame the Taptic click fired. On a live
/// fleet that work lands a frame or two after the click and reads as
/// desynchronized haptics. ContentView now holds this object in plain `@State`
/// (which does NOT subscribe to an ObservableObject), the dome takes it as a
/// write-only `let`, and only the ladder observes it: a tick repaints three
/// ring bands and nothing else.
final class SOSHoldState: ObservableObject {
    /// 0–3, innermost of the three outer bands first. Steps up 1→2→3 during
    /// a hold and drops straight to 0 on release or hand-off to the cascade.
    @Published var rungs = 0
}

/// SOS hold-countdown "Band Ladder" (BETA 1.2, from the
/// `design_handoff_sos_countdown` spec): while the operator HOLDS the SOS
/// dome, the backdrop's three OUTER ring bands (118–238 / 238–358 /
/// 358–478 pt from the ring origin) lock in brighter one per second —
/// red @ 0.22 (× 1.5 dark), a quick 0.12 s switch-on fade, then STAYING
/// on: a progress ladder climbing outward from the button. Releasing early
/// (or the completed-hold hand-off to `SOSRingCascade`) fades all lit
/// bands out together over 0.25 s. The innermost band (0–118 pt) is under
/// the dome itself and is not part of the ladder.
///
/// Timing (v1.2.1, supersedes the handoff's 0.4/1.4/2.4 s): the bands
/// light EXACTLY on the countdown ticks. This view is deliberately
/// STATELESS — no timer of its own. The dome bumps `hold.rungs` in the very
/// statement that fires the Taptic click and updates the countdown numeral,
/// so click, numeral, and ring flash share one MainActor tick and can never
/// drift (user report: the ladder's own 0.4 s-offset timeline read as
/// desynchronized haptics).
///
/// Mounted in ContentView's `modeBackdropBase` (the root backdrop layer,
/// v1.13.2) between the backdrop and the cascade — the
/// two overlays share the backdrop's ring geometry (change radii in
/// lock-step). Discrete opacity steps, no motion, so the animation is
/// Reduce Motion-acceptable as-is (per the handoff); the cancel fade stays.
struct SOSCountdownLadder: View {
    /// The rung count is delivered through an ObservableObject rather than
    /// a plain value so that ONLY this view is invalidated per tick — see
    /// `SOSHoldState`.
    @ObservedObject var hold: SOSHoldState

    @Environment(\.colorScheme) private var colorScheme

    // Outer three backdrop band radii (pt from the origin at 50 % w /
    // 102 % h).
    private static let bands: [(inner: CGFloat, outer: CGFloat)] =
        [(118, 238), (238, 358), (358, 478)]

    var body: some View {
        let rungs = hold.rungs
        // Window-anchored like the backdrop it brightens (v1.13.1) — same
        // lock-step geometry rule as SOSRingCascade.
        WindowAnchoredPattern {
            ZStack {
                ForEach(Self.bands.indices, id: \.self) { i in
                    SOSRingBandShape(inner: Self.bands[i].inner,
                                     outer: Self.bands[i].outer)
                        .fill(SoteriaDesign.emergency.opacity(alpha(0.22)),
                              style: FillStyle(eoFill: true))
                        .opacity(i < rungs ? 1 : 0)
                }
            }
            // 0.12 s switch-on when a band locks in, 0.25 s collective fade
            // when the hold ends (rungs → 0) — both from the handoff.
            .animation(rungs > 0 ? .easeOut(duration: 0.12)
                                 : .easeOut(duration: 0.25),
                       value: rungs)
        }
    }

    private func alpha(_ light: Double) -> Double {
        colorScheme == .dark ? min(1.0, light * 1.5) : light
    }
}

/// One backdrop ring band as an annulus (fill with `eoFill`) around the
/// shared ring origin at (50 % width, 102 % height).
/// (Internal, not private: the launch intro stages the same band shapes.)
struct SOSRingBandShape: Shape {
    let inner: CGFloat
    let outer: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.width * 0.5, y: rect.height * 1.02)
        var path = Path()
        path.addEllipse(in: CGRect(x: center.x - outer, y: center.y - outer,
                                   width: outer * 2, height: outer * 2))
        path.addEllipse(in: CGRect(x: center.x - inner, y: center.y - inner,
                                   width: inner * 2, height: inner * 2))
        return path
    }
}

/// The ONE list section header (v1.2.1) — plain text, no glass bubble —
/// used by every sectioned band list in both modes: Inject's SOS / Open /
/// Injected and Find's Unreachable. Title in the section's semantic colour
/// (red = SOS, blue = operational/completed, grey = unreachable), count in
/// secondary on the right — the design Inject's static headers already had.
/// Passing `isExpanded` makes the header itself the collapse control: the
/// whole row toggles on tap and a trailing chevron shows the state. This
/// REPLACED the former glass-bubble collapse buttons (Find "Unreachable",
/// Inject "Injected") by user request — don't reintroduce them.
struct SoteriaSectionHeader: View {
    let title: String
    var icon: String? = nil
    let count: Int
    let color: Color
    /// nil = static header; non-nil = tappable collapse toggle.
    var isExpanded: Binding<Bool>? = nil

    var body: some View {
        if let isExpanded {
            Button {
                withAnimation(.smooth(duration: 0.22)) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                content(expanded: isExpanded.wrappedValue)
            }
            .buttonStyle(.plain)
        } else {
            content(expanded: nil)
        }
    }

    private func content(expanded: Bool?) -> some View {
        HStack {
            if let icon {
                Label(title, systemImage: icon)
                    .font(.headline)
                    .foregroundStyle(color)
            } else {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(color)
            }
            Spacer()
            Text("\(count)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            if let expanded {
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 6)
        .contentShape(Rectangle())
    }
}

/// Blinking "…" under a row's signal icon while a band is reachable but has
/// gone quiet ("lost"). Shared by the Find and Inject band rows.
struct BlinkingDots: View {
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
