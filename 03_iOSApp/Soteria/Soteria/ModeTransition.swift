//
//  ModeTransition.swift
//  Soteria — Find ⇄ Inject "Depth Push" mode transition (BETA 1.13)
//
//  Motion-only implementation of `design_handoff_mode_transition_depth_push`
//  (concept 1d): the outgoing surface scales toward the camera, blurs and
//  dissolves; the incoming surface lands from behind (0.9 → 1.0, sharpening
//  into focus, ~300 ms after the flip); the incoming content then staggers
//  into place top-to-bottom (toolbar row = index 0, then each section header
//  and band bubble), with Find's bottom controls (SOS dome + map switch)
//  arriving last. Durations, delays and easing curves are the handoff's
//  final values — change them there first.
//
//  Nothing here alters any visuals: the surfaces, bubbles and dome keep
//  their existing styling; this file only choreographs their entrances and
//  exits on the `appMode` flip. Reduce Motion replaces the whole thing with
//  a plain 300 ms crossfade (handled at the call sites in ContentView).
//

import SwiftUI

// MARK: - Mode-flip timestamp (environment)

/// When the last Find⇄Inject flip happened. Stamped by ContentView's mode
/// binding BEFORE `appMode` changes (same transaction), so the incoming
/// surface's `DepthEntrance` wrappers can tell a mode-flip mount (stagger
/// in) from any other mount — first launch, a lazy row scrolling into view,
/// the dome returning on a map→list switch — which must all appear in
/// place, exactly as they do today. Nil until the first flip.
private struct ModeFlipDateKey: EnvironmentKey {
    static let defaultValue: Date? = nil
}

extension EnvironmentValues {
    var modeFlipDate: Date? {
        get { self[ModeFlipDateKey.self] }
        set { self[ModeFlipDateKey.self] = newValue }
    }
}

// MARK: - Surface transitions

enum DepthPush {
    /// How long after a flip a fresh mount still counts as part of the
    /// transition. Covers the longest stagger delay; anything mounted later
    /// (scrolled-in lazy rows) appears in place, per the handoff.
    static let staggerWindow: TimeInterval = 1.5

    /// Entry / settle — cubic-bezier(0.22, 1, 0.36, 1).
    static func settle(_ duration: Double) -> Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: duration)
    }
    /// Exit / accelerate — cubic-bezier(0.5, 0, 0.75, 0.4).
    static func accelerate(_ duration: Double) -> Animation {
        .timingCurve(0.5, 0, 0.75, 0.4, duration: duration)
    }
    /// CSS "ease" — cubic-bezier(0.25, 0.1, 0.25, 1).
    static func ease(_ duration: Double) -> Animation {
        .timingCurve(0.25, 0.1, 0.25, 1, duration: duration)
    }

    /// Find surface: exits by pushing PAST the camera (scale → 1.14);
    /// enters like every surface does (0.9 → 1.0 — the prototype confirmed
    /// re-tracing the zoom path backwards reads worse).
    ///
    /// The INSERTION is opacity-only (v1.13.2): SwiftUI finalizes a combined
    /// transition when its SHORTEST animation completes — with the fade at
    /// 0.7 s and the scale at 0.85/0.90 s, every flip ended with the incoming
    /// surface snapping from scale ≈0.97 to 1.0 in a single frame (measured
    /// on device: a 31 px toolbar jump ~0.85 s in). The entrance scale/blur
    /// now runs on view STATE (`depthSurfaceEntrance`), which no transition
    /// finalization can cut short; the residual opacity snap at finalize is
    /// ≈0.99 → 1.0, invisible.
    static let findSurface: AnyTransition = .asymmetric(
        insertion: entry(delay: 0.28, fadeDuration: 0.7),
        removal: exit(scale: 1.14, blur: 12, duration: 0.65))

    /// Inject surface: exits by receding BEHIND the camera (scale → 0.9).
    static let injectSurface: AnyTransition = .asymmetric(
        insertion: entry(delay: 0.30, fadeDuration: 0.7),
        removal: exit(scale: 0.9, blur: 10, duration: 0.6))

    /// Incoming surface: fades in, delayed so it arrives while the old
    /// surface is still dissolving. Scale + blur ride `depthSurfaceEntrance`
    /// on the surface itself, NOT this transition — see `findSurface`.
    private static func entry(delay: Double, fadeDuration: Double) -> AnyTransition {
        AnyTransition.opacity.animation(ease(fadeDuration).delay(delay))
    }

    /// Outgoing surface, as one unit (toolbar + content + bottom controls;
    /// the mode backdrop stays put at the root since v1.13.2): accelerating
    /// scale, blurring out, fade starting 60 ms in. All three animations END
    /// at the same instant (`duration`) so the removal can never be finalized
    /// with one of them mid-flight.
    private static func exit(scale: CGFloat, blur: CGFloat,
                             duration: Double) -> AnyTransition {
        AnyTransition.modifier(active: DepthScale(value: scale),
                               identity: DepthScale(value: 1))
            .animation(accelerate(duration))
            .combined(with: .modifier(active: DepthBlur(radius: blur),
                                      identity: DepthBlur(radius: 0))
                .animation(ease(duration)))
            .combined(with: AnyTransition.opacity
                .animation(ease(duration - 0.06).delay(0.06)))
    }
}

// MARK: - Surface entrance (state-driven scale + blur)

/// The incoming surface's landing — scale 0.9 → 1.0 on the settle curve,
/// sharpening from a 10 pt blur — driven by view state instead of the
/// insertion transition. A combined AnyTransition is finalized when its
/// shortest member animation ends, snapping the longer ones to identity
/// mid-flight (the v1.13.x "buttons jump into place" bug); a `withAnimation`
/// on mounted state always runs to completion. Mounts outside a fresh flip
/// (launch, Reduce Motion — which never stamps the flip date) are identity
/// from the first frame, and the settled modifier is visually inert
/// (`scaleEffect(1)`/`blur(0)`), per the depth-push invariants.
private struct DepthSurfaceEntrance: ViewModifier {
    let delay: Double
    let duration: Double
    @Environment(\.modeFlipDate) private var flipDate
    @State private var arrived = false

    private var entering: Bool {
        guard let flipDate else { return false }
        return Date().timeIntervalSince(flipDate) < DepthPush.staggerWindow
    }

    func body(content: Content) -> some View {
        let held = !arrived && entering
        return content
            .scaleEffect(held ? 0.9 : 1)
            .blur(radius: held ? 10 : 0)
            .onAppear {
                guard !arrived else { return }
                if entering {
                    withAnimation(DepthPush.settle(duration).delay(delay)) {
                        arrived = true
                    }
                } else {
                    arrived = true
                }
            }
    }
}

/// Scale from the screen center. Identity (scale 1) is a no-op transform,
/// so the settled surface renders exactly as before this transition existed.
private struct DepthScale: ViewModifier {
    var value: CGFloat
    func body(content: Content) -> some View {
        content.scaleEffect(value)
    }
}

/// Whole-surface blur. Identity radius 0 renders nothing — SwiftUI elides
/// an identity blur — so the settled glass surfaces are untouched.
private struct DepthBlur: ViewModifier {
    var radius: CGFloat
    func body(content: Content) -> some View {
        content.blur(radius: radius)
    }
}

// MARK: - Staggered content entrance

/// Rises an item of the INCOMING surface into place (translate-Y + fade)
/// when — and only when — it mounts as part of a mode flip. Any other mount
/// shows the item immediately with zero visual difference: `arrived` starts
/// false, but so does `entering`, so the first frame is already at full
/// opacity and the existing within-mode transitions (the dome's `.opacity`,
/// the map switch's scale) keep firing exactly as before.
private struct DepthEntrance: ViewModifier {
    let rise: CGFloat
    let delay: Double
    let duration: Double
    @Environment(\.modeFlipDate) private var flipDate
    @State private var arrived = false

    private var entering: Bool {
        guard let flipDate else { return false }
        return Date().timeIntervalSince(flipDate) < DepthPush.staggerWindow
    }

    func body(content: Content) -> some View {
        let hidden = !arrived && entering
        return content
            .opacity(hidden ? 0 : 1)
            .offset(y: hidden ? rise : 0)
            .onAppear {
                guard !arrived else { return }
                if entering {
                    withAnimation(DepthPush.settle(duration).delay(delay)) {
                        arrived = true
                    }
                } else {
                    arrived = true
                }
            }
    }
}

extension View {
    /// The incoming surface's whole-unit landing (scale + blur), timed like
    /// the old transition-driven entry: Find delay 0.28 / duration 0.85,
    /// Inject delay 0.30 / duration 0.90. Apply to the surface INSIDE its
    /// `.transition(...)` so the opacity fade and this landing compose.
    func depthSurfaceEntrance(_ mode: AppMode) -> some View {
        modifier(DepthSurfaceEntrance(
            delay: mode == .find ? 0.28 : 0.30,
            duration: mode == .find ? 0.85 : 0.90))
    }

    /// Per-item stagger for the incoming mode's content. Index 0 is the
    /// toolbar row; section headers and band bubbles count up from 1 in
    /// on-screen order. The index is capped so a long list can't push the
    /// tail past the transition (unrealized lazy rows appear in place
    /// anyway, per the handoff).
    func depthEntrance(_ index: Int, mode: AppMode) -> some View {
        let find = mode == .find
        let step = find ? 0.07 : 0.085
        return modifier(DepthEntrance(
            rise: find ? 14 : 16,
            delay: (find ? 0.56 : 0.62) + step * Double(min(index, 11)),
            duration: 0.55))
    }

    /// Find's bottom controls (SOS dome + map switch) enter last, rising
    /// from below the screen edge. On exit they ride the outgoing surface —
    /// this wrapper only ever animates entrances. The map switch passes a
    /// later delay (dome + 250 ms, v1.14 user request) so the two don't fly
    /// in as one block; the dome keeps the default 0.88 s.
    func depthBottomEntrance(delay: Double = 0.88) -> some View {
        modifier(DepthEntrance(rise: 170, delay: delay, duration: 0.7))
    }
}
