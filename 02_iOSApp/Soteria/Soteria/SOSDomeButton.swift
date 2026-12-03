//
//  SOSDomeButton.swift
//  Soteria
//
//  Split out of ContentView.swift on 2026-07-27 — pure relocation,
//  no behaviour change.
//

import SwiftUI
// UIKit only for the SOS hold's feedback generators — see SOSHaptics.
import UIKit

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
    // @GestureState, not a plain @State flipped in onChanged/onEnded: SwiftUI
    // resets it when the gesture ends OR when the system CANCELS it (an
    // incoming-call banner, the second home-indicator swipe, a view unmount
    // under the finger). onEnded is not called for a cancel, so the old
    // flag stayed true and the countdown ran on with no finger on the dome —
    // a fleet-wide CMD_WAKE three seconds after a touch nobody was holding.
    @GestureState private var pressing = false
    @Environment(\.scenePhase) private var scenePhase

    private let domeDiameter: CGFloat = 236

    /// Where a hint capsule floats above the dome's crown, in the dome's own
    /// full-bleed frame (`size` is the `.ignoresSafeArea()` GeometryReader's
    /// size). 76 pt above the crown (v1.2.2, was 32): at 32 the capsule sat
    /// right on the hemisphere and read as part of the button. Static and
    /// shared so `ScreenLockButton`'s hints (BETA 1.23.1) land in EXACTLY
    /// the same spot as the dome's own — one hint position for the whole
    /// Find surface, whether or not the dome is currently mounted.
    static func hintPosition(in size: CGSize) -> CGPoint {
        let centerY = size.height * 1.02
        return CGPoint(x: size.width / 2, y: centerY - 236 / 2 - 76)
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            // Ring origin: 2 % of height below the bottom edge — the same
            // rule the backdrop's gradients use, so the dome always fills
            // the innermost ring band exactly.
            let centerY = geo.size.height * 1.02
            ZStack {
                if let hint {
                    SOSDomeHintCapsule(text: hint, tint: SoteriaDesign.emergency)
                        .position(SOSDomeButton.hintPosition(in: geo.size))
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
                            .updating($pressing) { _, state, _ in state = true }
                    )
                    .onChange(of: pressing) { _, down in
                        if down { beginHold() } else { endHold() }
                    }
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
        // Belt and braces for the same hazard: a countdown must never
        // outlive the dome being on screen and in the foreground.
        .onDisappear { abortHold() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { abortHold() }
        }
    }

    /// Cancel a running hold without the released-early hint.
    private func abortHold() {
        guard holdTask != nil || countdown != nil else { return }
        holdTask?.cancel()
        holdTask = nil
        hold.rungs = 0
        countdown = nil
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

/// The glass hint capsule the SOS dome floats above its crown ("Hold the
/// button for 3 seconds…"). Shared with `ScreenLockButton` so both hints
/// share one look and, via `SOSDomeButton.hintPosition(in:)`, one spot on
/// screen; only the tint differs (red = SOS, blue = the ordinary lock).
struct SOSDomeHintCapsule: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: 300)
            .glassEffect(.regular.interactive(), in: Capsule())
    }
}
