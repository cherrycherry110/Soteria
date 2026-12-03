//
//  ScreenLockButton.swift
//  Soteria
//
//  Added BETA 1.23 — Asana "Add screen lock to deactivate touch" (Code
//  Changes, SOTERIA project). A rescuer carrying the phone (pocket, bag,
//  climbing over rubble) can brush the SOS dome, a band row or the map
//  canvas by accident. This button now occupies the slot the map/list
//  switch used to sit in — bottom-right, same 50x50 glass circle; the
//  switch itself moved into the top-right toolbar next to Sort/Refresh/
//  Share (see ContentView.findBody).
//
//  Gesture mirrors the SOS dome's not-a-plain-tap philosophy (a pocket
//  press must not silently arm or disarm anything): TAP five times within
//  2 s of the FIRST tap, in BOTH directions — the same run locks and
//  unlocks (BETA 1.23.2, user request; 1.23 locked on a 2 s hold, and
//  1.23.1 made the unlock window a fixed 2 s budget that is NOT re-armed
//  per tap, since the earlier per-tap reset let a slow rhythm through).
//  An incomplete run — including a single stray tap — surfaces a
//  short-lived hint.
//
//  The hint is NOT drawn by this view. It is handed to ContentView through
//  `showHint`, which renders it at `SOSDomeButton.hintPosition(in:)` — the
//  exact spot (centered, 76 pt above the dome's crown) where the dome's own
//  "hold for 3 seconds" hint appears, so the two are indistinguishable in
//  placement (user request, BETA 1.23.1). The earlier overlay anchored to
//  this 50 pt button drifted: its top-trailing anchor put the capsule in a
//  different place from the dome's, and while locked the shield/zIndex
//  stack shifted it again. ContentView also owns the 2.5 s auto-dismiss,
//  because the touch shield and the locked toolbar controls show a hint
//  through the same presenter ("Screen lock activated. Press 5 times.").
//
//  This view only owns the button itself. What actually "deactivates
//  touch" is the invisible full-screen shield ContentView layers above the
//  band list / map / SOS dome while `isLocked` is true (see
//  `contentWithViewSwitch`); toolbar controls are separately disabled via
//  `.disabled(isScreenLocked)` since native toolbar chrome sits above any
//  SwiftUI content overlay and a shield placed in the content layer can't
//  reach it.
//
//  Deliberately NOT a `Button`/`.buttonStyle(.glass)`: that combination
//  fights a custom hold/multi-tap `.gesture`, the same reason the
//  Not-Localized panel's collapsed button uses a hand-built
//  `.glassEffect(.regular.interactive(), in: ...)` instead (see
//  SurveyMapView's `notLocalizedLayer` — "the morph needs the glass
//  surface to be our `glassEffect` shape"). Same trick here: a plain
//  `Image` in a `.glassEffect` circle, with the drag gesture and
//  accessibility button trait added by hand, exactly like `SOSDomeButton`.
//

import SwiftUI
import UIKit

struct ScreenLockButton: View {
    @Binding var isLocked: Bool
    /// ContentView's hint presenter (renders at the SOS dome's hint
    /// position and auto-dismisses after 2.5 s).
    let showHint: (String) -> Void

    // @GestureState, not a @State flipped in onEnded: a system cancel (the
    // lock shield claiming the touch, a home-indicator swipe) does not call
    // onEnded, so the old flag stayed true and every later tap was ignored.
    // Same reason SOSDomeButton uses @GestureState. The falling edge — lift
    // or cancel — is one tap.
    @GestureState private var pressing = false
    @State private var tapCount = 0
    @State private var tapWindowTask: Task<Void, Never>?

    private let requiredTaps = 5
    /// Budget for the whole unlock run, measured from the FIRST tap.
    private let tapWindow: Duration = .seconds(2)
    private let diameter: CGFloat = 50

    var body: some View {
        Image(systemName: isLocked ? "lock.fill" : "lock.open.fill")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(isLocked ? SoteriaDesign.normal : Color.primary)
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: Circle())
            // The glass circle is the control, not only the glyph. Without
            // this, a thumb on the rim misses and — while locked — falls
            // through to the shield.
            .contentShape(Circle())
            // Zero-distance drag, same reasoning as the SOS dome: only
            // LIFTING the finger ends a press, so a small wobble mid-tap
            // never cancels it, and a press of any length is one tap.
            // Counted on the GestureState falling edge, not onEnded: a
            // cancel does not deliver onEnded.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressing) { _, state, _ in state = true }
            )
            .onChange(of: pressing) { _, down in
                if !down { registerTap() }
            }
            .accessibilityLabel(isLocked ? "Screen locked" : "Lock screen")
            .accessibilityHint(isLocked
                ? "Tap five times within two seconds to unlock"
                : "Tap five times within two seconds to lock the screen")
            .accessibilityAddTraits(.isButton)
    }

    /// Every press-and-release counts as one tap, regardless of how long
    /// it was held down — "tap five times" is forgiving about exact timing
    /// per tap, only about the run finishing within the window. The window
    /// is a fixed 2 s budget that starts at the FIRST tap of a run and is
    /// deliberately NOT re-armed by later taps (BETA 1.23.1): five taps
    /// inside it toggle the lock immediately; if it expires short, the run
    /// is discarded with a hint and the next tap starts a fresh one.
    private func registerTap() {
        tapCount += 1
        if tapCount >= requiredTaps {
            tapWindowTask?.cancel()
            tapWindowTask = nil
            tapCount = 0
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.snappy(duration: 0.15)) { isLocked.toggle() }
            return
        }
        guard tapCount == 1 else { return }
        tapWindowTask = Task { @MainActor in
            try? await Task.sleep(for: tapWindow)
            guard !Task.isCancelled else { return }
            showHint(isLocked
                ? "Press 5 times within 2 seconds to unlock the screen"
                : "Press 5 times within 2 seconds to lock the screen")
            tapCount = 0
        }
    }
}
