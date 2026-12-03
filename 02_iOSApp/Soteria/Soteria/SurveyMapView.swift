//
//  SurveyMapView.swift
//  Soteria
//
//  The app's only map: an auto-starting metric localization view. A person is
//  promoted onto the map only after SurveyEngine has latched a confident,
//  direct fix. Everyone else stays in the bottom "Not Localized" glass sheet.
//  Located people remain at their last position after radio loss and turn
//  grey with a live last-seen timer inside their bubble.
//

import SwiftUI
import UIKit
// Explicit: drawSatellite reads originGPS.coordinate, and CLLocation's
// members don't arrive transitively through SurveyEngine on this SDK.
import CoreLocation

private enum SurveyMapStyle {
    // 14 pt (v1.5, was 18): smaller "You"/person bubbles by user request —
    // the map read as cluttered once several people were placed.
    static let nodeRadius: CGFloat = 14
    static let nodeBorder: CGFloat = 2
    static let glowOpacity: CGFloat = 0.30
    static let glowBlur: CGFloat = 8
    static let labelFont: CGFloat = 12
}

/// Non-observable viewport state shared between Canvas drawing and gestures.
/// TimelineView already redraws the map, so publishing this would be overhead.
private final class SurveyViewport {
    var fitCenter = CGPoint.zero
    var fitScale: CGFloat = 20
    var hasFit = false
    var locked = false
    var size = CGSize.zero
}

/// Presentation-only interpolation. SurveyEngine keeps authoritative raw
/// evidence; this model turns its 10 Hz pose publications into a fluid 60 Hz
/// map without changing any localization samples or exports.
private final class SurveyMapMotion {
    var phonePosition = CGPoint.zero
    var phoneHeading: CGFloat?
    var mapRotation: CGFloat = 0
    var lastFrame: Date?

    // Critically damped spring state. The old first-order exponential reset
    // its chase velocity at every stepped target update, so the dot and the
    // heading-up rotation moved in a subtle fast-then-decaying pulse between
    // publishes; carrying velocity across steps makes the glide C1-continuous
    // (the Maps feel). ω ≈ 2/τ of the old blends → same settle time.
    private var positionVelocity = CGVector(dx: 0, dy: 0)
    private var headingVelocity: CGFloat = 0
    private var rotationVelocity: CGFloat = 0
    private static let positionOmega: CGFloat = 12
    private static let angleOmega: CGFloat = 18

    // Per-band display smoothing toward the latest solve: bubbles/ellipses
    // used to hop in discrete ~1.5 s solver steps beside the 60 Hz phone
    // glide. Display-only; ≥3 m jumps pass through instantly — the honesty
    // snaps (relocation, mesh→direct) live in SurveyEngine.smoothed, this
    // only removes the staircase between solve publications.
    struct BandDisplay {
        var position: CGPoint
        var sigmaMajor: CGFloat
        var sigmaMinor: CGFloat
        var orientation: CGFloat
    }
    private var bands: [String: BandDisplay] = [:]

    func step(at date: Date, targetPosition: CGPoint, targetHeading: CGFloat?,
              targetRotation: CGFloat) -> TimeInterval {
        guard let previous = lastFrame else {
            phonePosition = targetPosition
            phoneHeading = targetHeading
            mapRotation = targetRotation
            lastFrame = date
            return 1.0 / 60.0
        }
        let dt = min(0.1, max(1.0 / 240.0, date.timeIntervalSince(previous)))
        lastFrame = date
        let dtF = CGFloat(dt)

        // A resume or frame break repositions the phone wholesale — snap
        // instead of gliding meters of fictional travel across the map.
        if hypot(targetPosition.x - phonePosition.x,
                 targetPosition.y - phonePosition.y) > 10 {
            phonePosition = targetPosition
            positionVelocity = CGVector(dx: 0, dy: 0)
        } else {
            (phonePosition.x, positionVelocity.dx) = Self.spring(
                from: phonePosition.x, velocity: positionVelocity.dx,
                to: targetPosition.x, omega: Self.positionOmega, dt: dtF)
            (phonePosition.y, positionVelocity.dy) = Self.spring(
                from: phonePosition.y, velocity: positionVelocity.dy,
                to: targetPosition.y, omega: Self.positionOmega, dt: dtF)
        }
        if let targetHeading {
            let current = phoneHeading ?? targetHeading
            let delta = atan2(sin(targetHeading - current),
                              cos(targetHeading - current))
            let (next, v) = Self.spring(from: current, velocity: headingVelocity,
                                        to: current + delta,
                                        omega: Self.angleOmega, dt: dtF)
            phoneHeading = next
            headingVelocity = v
        } else {
            phoneHeading = nil
            headingVelocity = 0
        }
        let rotationDelta = atan2(sin(targetRotation - mapRotation),
                                  cos(targetRotation - mapRotation))
        let (nextRotation, rotationV) = Self.spring(
            from: mapRotation, velocity: rotationVelocity,
            to: mapRotation + rotationDelta,
            omega: Self.angleOmega, dt: dtF)
        mapRotation = nextRotation
        rotationVelocity = rotationV
        return dt
    }

    /// Direct-manipulation rotation (two-finger twist): jump the displayed
    /// rotation to the fingers and kill the spring's chase velocity —
    /// residual velocity from a heading-up glide would keep dragging the map
    /// for a beat after the gesture takes over.
    func setRotation(_ angle: CGFloat) {
        mapRotation = angle
        rotationVelocity = 0
    }

    func display(for estimate: BandLocationEstimate, dt: TimeInterval) -> BandDisplay {
        let target = BandDisplay(position: estimate.position,
                                 sigmaMajor: estimate.sigmaMajor,
                                 sigmaMinor: estimate.sigmaMinor,
                                 orientation: estimate.orientation)
        guard var current = bands[estimate.id] else {
            bands[estimate.id] = target
            return target
        }
        if hypot(target.position.x - current.position.x,
                 target.position.y - current.position.y) >= 3 {
            bands[estimate.id] = target
            return target
        }
        let blend = CGFloat(1 - exp(-dt / 0.35))
        current.position.x += (target.position.x - current.position.x) * blend
        current.position.y += (target.position.y - current.position.y) * blend
        current.sigmaMajor += (target.sigmaMajor - current.sigmaMajor) * blend
        current.sigmaMinor += (target.sigmaMinor - current.sigmaMinor) * blend
        // Ellipse orientation is π-periodic: blend on the doubled angle.
        let delta = atan2(sin(2 * (target.orientation - current.orientation)),
                          cos(2 * (target.orientation - current.orientation))) / 2
        current.orientation += delta * blend
        bands[estimate.id] = current
        return current
    }

    /// Where a band is currently DRAWN (it can trail its estimate mid-blend);
    /// hit-testing must match the pixels, not the raw target.
    func displayedPosition(of id: String, fallback: CGPoint) -> CGPoint {
        bands[id]?.position ?? fallback
    }

    func prune(keeping ids: Set<String>) {
        guard bands.keys.contains(where: { !ids.contains($0) }) else { return }
        bands = bands.filter { ids.contains($0.key) }
    }

    /// One closed-form step of a critically damped spring
    /// (x″ = −ω²(x − target) − 2ωx′): position AND velocity stay continuous
    /// across target changes, which is exactly what the exponential lacked.
    private static func spring(from x: CGFloat, velocity v: CGFloat,
                               to target: CGFloat, omega: CGFloat,
                               dt: CGFloat) -> (CGFloat, CGFloat) {
        let dx = x - target
        let b = v + omega * dx
        let e = exp(-omega * dt)
        let next = target + (dx + b * dt) * e
        let nextV = (b - omega * (dx + b * dt)) * e
        return (next, nextV)
    }
}

/// The map's single UIKit gesture surface — a transparent view owning pan
/// (1–2 fingers), pinch, tap-select and double-tap-reset TOGETHER. SwiftUI's
/// exclusive Drag/Magnification gestures cannot reproduce map-app dynamics:
/// pinch and pan must recognize SIMULTANEOUSLY (two fingers zoom and scroll
/// at once), SwiftUI's Drag is pinned to the FIRST touch (a symmetric pinch
/// would drag the map sideways with it), and only UIPanGestureRecognizer
/// compensates its translation when the touch count changes, so lifting one
/// finger mid-pinch hands off to one-finger panning without a jump. Deltas
/// only: translation/scale are consumed and reset on every callback, so
/// nothing accumulates at gesture boundaries (the project rule).
private struct MapGestureSurface: UIViewRepresentable {
    var onPan: (CGSize) -> Void             // incremental screen-point delta
    var onPinch: (CGFloat, CGPoint) -> Void // incremental factor + local centroid
    var onRotate: (CGFloat, CGPoint) -> Void // incremental radians + local centroid
    var onTap: (CGPoint) -> Void
    var onDoubleTap: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.pan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 2
        pan.delegate = context.coordinator
        let pinch = UIPinchGestureRecognizer(target: context.coordinator,
                                             action: #selector(Coordinator.pinch(_:)))
        pinch.delegate = context.coordinator
        let rotate = UIRotationGestureRecognizer(target: context.coordinator,
                                                 action: #selector(Coordinator.rotate(_:)))
        rotate.delegate = context.coordinator
        let doubleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.tap(_:)))
        // Same select-vs-reset arbitration the SwiftUI tap pair had: a lone
        // tap waits until a double-tap can no longer happen.
        tap.require(toFail: doubleTap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        view.addGestureRecognizer(rotate)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self   // keep the closures current
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MapGestureSurface
        init(_ parent: MapGestureSurface) { self.parent = parent }

        // Pan + pinch running together IS the Maps feel. Letting the taps be
        // nominally simultaneous too is harmless — any real finger movement
        // fails them on its own.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        @objc func pan(_ recognizer: UIPanGestureRecognizer) {
            guard recognizer.state == .changed, let view = recognizer.view else { return }
            let t = recognizer.translation(in: view)
            parent.onPan(CGSize(width: t.x, height: t.y))
            recognizer.setTranslation(.zero, in: view)
        }

        @objc func pinch(_ recognizer: UIPinchGestureRecognizer) {
            guard recognizer.state == .changed, let view = recognizer.view else { return }
            parent.onPinch(recognizer.scale, recognizer.location(in: view))
            recognizer.scale = 1
        }

        @objc func rotate(_ recognizer: UIRotationGestureRecognizer) {
            guard recognizer.state == .changed, let view = recognizer.view else { return }
            parent.onRotate(recognizer.rotation, recognizer.location(in: view))
            recognizer.rotation = 0
        }

        @objc func tap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view else { return }
            parent.onTap(recognizer.location(in: view))
        }

        @objc func doubleTap(_ recognizer: UITapGestureRecognizer) {
            parent.onDoubleTap()
        }
    }
}

struct SurveyMapView: View {
    @ObservedObject var scanner: BLEScanner
    @ObservedObject var survey: SurveyEngine
    /// Owned by ContentView: while the inflated Not Localized panel is open
    /// it covers the bottom-right corner, and the floating list/map switch
    /// (drawn ABOVE this view in ContentView's ZStack) must hide with it.
    @Binding var showNotLocalized: Bool

    @State private var viewport = SurveyViewport()
    @State private var motion = SurveyMapMotion()
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var cameraFlash = false
    // @StateObject, not `let` and not `@State` (the project's map gotcha
    // #1): the view struct re-inits on every scanner/pose publish. A `let`
    // made a fresh store each time (every visible tile re-fetched); `@State`
    // kept the first store but still EVALUATED `SatelliteTileStore()` — a
    // URLSession plus an on-disk URLCache — on every re-init, 10–15 times a
    // second while the map was up. Only @StateObject defers the initial
    // value to the first body.
    @StateObject private var tileStore = SatelliteTileStore()
    @State private var satelliteOn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedID: String?
    @State private var cardExpanded = true
    @State private var notLocalizedExpanded: Set<String> = []
    @Namespace private var notLocalizedMorph
    /// `.free` (v1.9) = the user twisted the map with two fingers: rotation
    /// is theirs (like pan/zoom after a drag), until the compass button or a
    /// viewport reset re-engages north-up. Entering it from heading-up is the
    /// requested behavior — a manual twist means "stop following me".
    private enum OrientationMode: Equatable { case northUp, headingUp, free }
    @State private var orientationMode: OrientationMode = .northUp
    @State private var manualRotation: CGFloat = 0

    private var bandsByID: [String: DiscoveredBand] {
        Dictionary(uniqueKeysWithValues: scanner.bands.map { ($0.id, $0) })
    }

    /// Only SOS people with a latched, reliable direct fix belong on the map.
    private var visibleEstimates: [BandLocationEstimate] {
        visibleEstimates(bandsByID: bandsByID)
    }

    /// The parameterized form lets the 60 Hz Canvas evaluate `bandsByID` ONCE
    /// per frame — as computed properties, every nested access rebuilt the
    /// whole dictionary (~18 rebuilds/frame at six bands).
    private func visibleEstimates(
        bandsByID: [String: DiscoveredBand]
    ) -> [BandLocationEstimate] {
        survey.localizedEstimates.values
            .filter { bandsByID[$0.id]?.isEmergency == true }
            .sorted { $0.id < $1.id }
    }

    /// SOS bands that are still gathering evidence, are ambiguous, or are
    /// known only through mesh relays remain explicitly listed off-map.
    private var notLocalizedBands: [DiscoveredBand] {
        scanner.bands
            .filter { $0.isEmergency && survey.localizedEstimates[$0.id] == nil }
            .sorted { mapLabel(for: $0) < mapLabel(for: $1) }
    }

    var body: some View {
        // The canvas + backdrop bleed edge-to-edge (v1.5): the metric grid
        // used to stop at the safe-area top/bottom while the glass controls
        // floated over bare backdrop. The canvas now ignores the safe area
        // (it draws behind the toolbar bubbles and the home-indicator zone);
        // the control overlays live on a clear safe-area-sized sibling so
        // their positions are unchanged. The scale bar keeps its old height
        // via the bottom inset passed through to drawScaleBar.
        GeometryReader { geo in
            ZStack {
                mapCanvas(bottomInset: geo.safeAreaInsets.bottom)
                    .background { SoteriaBackdrop() }
                    .ignoresSafeArea()
                Color.clear
                    .overlay(alignment: .top) { statusBar }
                    .overlay(alignment: .topTrailing) { sideControls }
                    .overlay(alignment: .bottom) { selectionCard }
                    .overlay { notLocalizedLayer }
            }
        }
            .onAppear {
                // Starts a fresh survey on first entry — or RESUMES a frozen
                // one (restored from disk after a relaunch, or ended by a
                // background trip): start() keeps existing evidence and
                // re-anchors the new pose frame to it.
                if survey.phase != .running { survey.start(scanner: scanner) }
            }
            .onDisappear {
                // The map can exit underneath the panel (last SOS band lost or
                // reset) — the floating list/map switch must come back.
                showNotLocalized = false
            }
    }

    // MARK: - Transform

    /// Screen-space symbol scale. Positions/ellipses already use the full map
    /// zoom; this gentler square-root curve keeps controls readable while
    /// still shrinking bubbles, labels, borders and icons when zoomed out.
    private var visualScale: CGFloat {
        min(1.65, max(0.45, sqrt(zoom)))
    }

    private func screenPoint(_ p: CGPoint) -> CGPoint {
        let s = viewport.fitScale * zoom
        let c = CGPoint(x: viewport.size.width / 2 + pan.width,
                        y: viewport.size.height / 2 + pan.height)
        let dx = p.x - viewport.fitCenter.x
        let dy = p.y - viewport.fitCenter.y
        let cosR = cos(motion.mapRotation)
        let sinR = sin(motion.mapRotation)
        let rx = dx * cosR - dy * sinR
        let ry = dx * sinR + dy * cosR
        return CGPoint(x: c.x + rx * s, y: c.y - ry * s)
    }

    private func mapPoint(_ screen: CGPoint) -> CGPoint {
        let s = viewport.fitScale * zoom
        let c = CGPoint(x: viewport.size.width / 2 + pan.width,
                        y: viewport.size.height / 2 + pan.height)
        let rx = (screen.x - c.x) / s
        let ry = -(screen.y - c.y) / s
        let cosR = cos(motion.mapRotation)
        let sinR = sin(motion.mapRotation)
        return CGPoint(x: viewport.fitCenter.x + rx * cosR + ry * sinR,
                       y: viewport.fitCenter.y - rx * sinR + ry * cosR)
    }

    private func updateFit(size: CGSize, frameInterval: TimeInterval,
                           visible: [BandLocationEstimate], phoneShown: Bool) {
        viewport.size = size
        guard !viewport.locked else { return }
        // An untrusted pose is excluded from the fit as well as from drawing
        // (v1.12) — a jumping position would drag the camera around even with
        // the bubble hidden. Frame the estimates alone; with nothing else to
        // frame, keep the current viewport.
        var minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat
        if phoneShown {
            minX = motion.phonePosition.x - 2; maxX = motion.phonePosition.x + 2
            minY = motion.phonePosition.y - 2; maxY = motion.phonePosition.y + 2
        } else if let seed = visible.first?.position {
            minX = seed.x; maxX = seed.x
            minY = seed.y; maxY = seed.y
        } else {
            return
        }
        func include(_ p: CGPoint, margin: CGFloat = 0) {
            minX = min(minX, p.x - margin); maxX = max(maxX, p.x + margin)
            minY = min(minY, p.y - margin); maxY = max(maxY, p.y + margin)
        }
        for estimate in visible {
            include(estimate.position,
                    margin: estimate.sigmaMajor * BandLocationEstimate.k95)
        }
        let pad: CGFloat = 3
        let boundsCenter = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        // Heading-up behaves like a navigation map: rotate around the phone,
        // not around a distant victim/bounds midpoint. The scale still fits
        // all current evidence where practical.
        let targetCenter = orientationMode == .headingUp && phoneShown
            ? motion.phonePosition : boundsCenter
        // Fit the bounding CIRCLE around the center, not the rotation-swept
        // bounding box: the box's abs(cos)+abs(sin) sweep re-zoomed the map
        // four times per full turn while the operator rotated in heading-up
        // mode — the grid pumped between spacings and looked like it was
        // flying. A circle is rotation-invariant, so rotating the phone never
        // changes zoom; only fresh evidence does (and a pinch locks the
        // viewport outright). Slightly conservative for eccentric layouts,
        // but under heading-up any orientation can occur anyway, so the
        // circle is exactly what keeps every victim on-screen at all times.
        let radius = max(
            hypot(maxX - targetCenter.x, maxY - targetCenter.y),
            hypot(maxX - targetCenter.x, minY - targetCenter.y),
            hypot(minX - targetCenter.x, maxY - targetCenter.y),
            hypot(minX - targetCenter.x, minY - targetCenter.y)
        ) + pad
        let targetScale = min(150, max(3, min(size.width,
                                              size.height - 150) / (radius * 2)))
        guard viewport.hasFit else {
            viewport.fitCenter = targetCenter
            viewport.fitScale = targetScale
            viewport.hasFit = true
            return
        }
        // Auto-fit used to snap on every 10 Hz pose publish, moving the whole
        // map in little steps while walking. Ease the camera independently of
        // the evidence and keep gestures immediate once the user takes over.
        let blend = CGFloat(1 - exp(-frameInterval / 0.28))
        viewport.fitCenter.x += (targetCenter.x - viewport.fitCenter.x) * blend
        viewport.fitCenter.y += (targetCenter.y - viewport.fitCenter.y) * blend
        viewport.fitScale += (targetScale - viewport.fitScale) * blend
    }

    // MARK: - Canvas and gestures

    private var targetMapRotation: CGFloat {
        switch orientationMode {
        case .northUp:
            guard let north = survey.northAngle else { return 0 }
            return .pi / 2 - north
        case .headingUp:
            // ARKit is the FAST rotation source — gyro-true for a static
            // in-place turn even with the phone flat or the camera covered.
            // The fused compass is NOT: indoors near steel its magnetic
            // anchor barely turns, so CLHeading pivots with the gyro and then
            // crawls back toward the wrong magnetic bearing — the map
            // rubber-banded on every static turn. The compass now only
            // fills in until AR produces a heading (and drives the
            // pedometer fallback, where it writes phoneHeading itself).
            guard let heading = survey.phoneHeading ?? survey.phoneHeadingCompass
            else { return 0 }
            return .pi / 2 - heading
        case .free:
            return manualRotation
        }
    }

    private func mapCanvas(bottomInset: CGFloat) -> some View {
        GeometryReader { _ in
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                Canvas { context, size in
                    let now = timeline.date
                    let byID = bandsByID
                    let visible = visibleEstimates(bandsByID: byID)
                    // Solo mode (v1.5): with a person selected, only that
                    // person draws (and the auto-fit frames just the pair).
                    let drawn = soloEstimates(from: visible)
                    let dt = motion.step(at: now,
                                         targetPosition: survey.phonePosition,
                                         targetHeading: survey.phoneHeading ?? survey.phoneHeadingCompass,
                                         targetRotation: targetMapRotation)
                    // Prune against ALL visible ids, not the solo subset —
                    // hidden bands keep their display-blend state, so leaving
                    // solo doesn't snap them from stale positions.
                    motion.prune(keeping: Set(visible.map(\.id)))
                    updateFit(size: size, frameInterval: dt, visible: drawn,
                              phoneShown: survey.posePrecise)
                    drawSatellite(context: context, size: size,
                                  bottomInset: bottomInset)
                    // The metric grid is the abstract-canvas reference; over
                    // imagery it reads as clutter (v1.11, user request) —
                    // the scale bar keeps carrying the metric.
                    if !(satelliteOn && satelliteAvailable) {
                        drawGrid(context: context, size: size)
                    }
                    drawEstimates(context: context, now: now, dt: dt,
                                  visible: drawn, bandsByID: byID)
                    // The "You" marker only draws while the pose source is
                    // trusted (v1.12) — after an indoor relaunch the pose can
                    // jump wildly until the resume anchor resolves and ARKit
                    // tracks normally; a marker there would be a guess.
                    if survey.posePrecise {
                        drawPhone(context: context)
                    }
                    drawScaleBar(context: context, size: size,
                                 bottomInset: bottomInset)
                }
            }
            .contentShape(Rectangle())
            // Map-app gesture dynamics live on a UIKit surface (see
            // MapGestureSurface): pinch and pan run SIMULTANEOUSLY — two
            // fingers zoom and scroll at once, and lifting one finger hands
            // off to a plain one-finger pan without a jump. SwiftUI's
            // exclusive Drag + Magnification pair could not do either.
            .overlay {
                MapGestureSurface(
                    onPan: { delta in
                        viewport.locked = true
                        pan.width += delta.width
                        pan.height += delta.height
                    },
                    onPinch: { scale, center in
                        viewport.locked = true
                        // Pinch = manual mode too (v1.11, user request):
                        // zooming out of heading-up freezes the rotation
                        // where it is instead of keeping the map turning
                        // underneath the gesture.
                        enterManualMode()
                        let target = min(max(zoom * scale, 0.2), 8)
                        let factor = target / zoom
                        zoom = target
                        // Anchor the zoom under the fingers, not the screen
                        // midpoint: the centroid's offset from the
                        // untranslated center scales by `factor`, the
                        // remainder becomes pan.
                        let cx = viewport.size.width / 2
                        let cy = viewport.size.height / 2
                        pan.width = (center.x - cx) * (1 - factor) + pan.width * factor
                        pan.height = (center.y - cy) * (1 - factor) + pan.height * factor
                    },
                    onRotate: { delta, center in
                        // A two-finger twist hands rotation to the user
                        // (v1.9): in heading-up especially, twisting means
                        // "stop following me" — the map drops to manual mode
                        // where pan, zoom and rotation are all the user's.
                        viewport.locked = true
                        enterManualMode()
                        // UIRotation's positive = fingers turning clockwise
                        // on screen; +mapRotation renders counter-clockwise
                        // (the survey→screen transform flips y), so invert.
                        let dR = -delta
                        // Rotate about the finger centroid, not the screen
                        // center: the induced screen-space rotation of the
                        // centroid's offset from the view center is undone
                        // through pan, so the point under the fingers stays
                        // put (same idea as the pinch anchor).
                        let c = CGPoint(x: viewport.size.width / 2 + pan.width,
                                        y: viewport.size.height / 2 + pan.height)
                        let u = center.x - c.x
                        let v = center.y - c.y
                        pan.width += u - (u * cos(dR) + v * sin(dR))
                        pan.height += v - (-u * sin(dR) + v * cos(dR))
                        // Track the fingers exactly — springing the displayed
                        // rotation toward the target would lag the gesture
                        // AND break the centroid compensation above.
                        motion.setRotation(motion.mapRotation + dR)
                        manualRotation = motion.mapRotation
                    },
                    onTap: { location in
                        let hit = hitTest(location)
                        if hit != selectedID { cardExpanded = true }
                        if hit != nil { showNotLocalized = false }
                        withAnimation(.easeInOut(duration: 0.15)) { selectedID = hit }
                    },
                    onDoubleTap: { resetViewport() }
                )
            }
        }
    }

    private func resetViewport() {
        withAnimation(.easeInOut(duration: 0.25)) {
            zoom = 1
            pan = .zero
        }
        // A manual twist/zoom is part of the viewport being "taken over" —
        // reset returns rotation to north-up along with zoom/pan (heading-up
        // reached by plain panning is a deliberate mode choice and survives).
        if orientationMode == .free { orientationMode = .northUp }
        viewport.locked = false
        viewport.hasFit = false
    }

    /// Pinch or twist → the third orientation state (v1.11): rotation is
    /// frozen where it currently POINTS (not where a heading-up spring was
    /// still gliding to — `setRotation` also zeroes the chase velocity) and
    /// stays the user's until the viewport reset re-engages north-up.
    private func enterManualMode() {
        guard orientationMode != .free else { return }
        motion.setRotation(motion.mapRotation)
        manualRotation = motion.mapRotation
        orientationMode = .free
    }

    /// Any live gesture state: the side controls swap the compass for the
    /// viewport-reset button while this is true.
    private var viewportTakenOver: Bool {
        zoom != 1 || pan != .zero || viewport.locked
    }

    /// Solo mode (v1.5): while a person is selected, everyone else hides
    /// until the selection is cleared (tap empty map). Falls back to the
    /// full set if the soloed person drops off the map (delocalized/reset) —
    /// an empty map with people still placed would read as data loss.
    private func soloEstimates(
        from visible: [BandLocationEstimate]
    ) -> [BandLocationEstimate] {
        guard let sel = selectedID,
              visible.contains(where: { $0.id == sel }) else { return visible }
        return visible.filter { $0.id == sel }
    }

    private func hitTest(_ screen: CGPoint) -> String? {
        let tolerance = max(SurveyMapStyle.nodeRadius * visualScale, 34)
        var best: (id: String, distance: CGFloat)?
        // Only DRAWN people are tappable: in solo mode a tap where a hidden
        // band sits must deselect (leave solo), not silently switch targets.
        for estimate in soloEstimates(from: visibleEstimates) {
            // Hit-test the DRAWN position (display blend), not the raw target.
            let p = screenPoint(motion.displayedPosition(of: estimate.id,
                                                         fallback: estimate.position))
            let d = hypot(p.x - screen.x, p.y - screen.y)
            if d < tolerance && d < (best?.distance ?? .infinity) {
                best = (estimate.id, d)
            }
        }
        return best?.id
    }

    // MARK: - Drawing

    /// Whether the satellite underlay can be geo-referenced at all: it needs
    /// the GPS origin stamp (survey 0,0 → lat/lon) AND the compass-calibrated
    /// northAngle (survey axes → east/north). Without either there is no
    /// defensible way to place imagery, so the toggle stays hidden.
    private var satelliteAvailable: Bool {
        survey.originGPS != nil && survey.northAngle != nil
    }

    /// Web-fetched satellite underlay (v1.8, Esri World Imagery). Tiles are
    /// geo-referenced through the SAME survey→east/north rotation the metric
    /// grid uses plus the GPS origin stamp, so imagery, grid and bearings
    /// always agree. Each tile maps tile-pixel space onto the screen with an
    /// affine transform built from three geo-referenced corners — rotation,
    /// zoom, the y-flip and the local Mercator stretch all fall out of the
    /// corner positions, and treating a tile as affine is exact to well under
    /// a pixel at site scale. Display-only: nothing here touches solver
    /// samples, poses, or exports.
    private func drawSatellite(context: GraphicsContext, size: CGSize,
                               bottomInset: CGFloat) {
        guard satelliteOn, let origin = survey.originGPS,
              let north = survey.northAngle else { return }
        let s = viewport.fitScale * zoom
        guard s > 0.5 else { return }
        let lat0 = origin.coordinate.latitude
        let lon0 = origin.coordinate.longitude
        let latCos = cos(lat0 * .pi / 180)
        guard latCos > 0.01 else { return }
        let cosN = cos(north), sinN = sin(north)
        // Same local flat-earth constant as SurveyEngine.surveyPosition(of:) —
        // the imagery must land exactly where the engine puts GPS fixes.
        let metersPerDegree = 111_132.0

        func surveyPoint(latitude: Double, longitude: Double) -> CGPoint {
            let n = (latitude - lat0) * metersPerDegree
            let e = (longitude - lon0) * metersPerDegree * latCos
            return CGPoint(x: e * sinN + n * cosN, y: n * sinN - e * cosN)
        }
        func geo(of p: CGPoint) -> (latitude: Double, longitude: Double) {
            let e = Double(p.x * sinN - p.y * cosN)
            let n = Double(p.x * cosN + p.y * sinN)
            return (lat0 + n / metersPerDegree,
                    lon0 + e / (metersPerDegree * latCos))
        }

        // Preference-ordered imagery sources for this site (v1.10): regional
        // open-data orthophotos whose coverage box contains the origin, then
        // Esri world-wide. The per-tile loop below walks them in order.
        let sources = SatelliteTileSource.sources(latitude: lat0, longitude: lon0)

        // Zoom level: one tile pixel per DEVICE pixel (full Retina scale),
        // ceiling at the finest LOD any eligible source serves. If the
        // viewport (rotation over-covers via the bounding box) would need
        // too many tiles, step down — coarser beats a fetch storm.
        let quality = Double(min(displayScale, 3))
        let maxSourceZ = sources.map(\.maxZ).max() ?? 19
        var z = min(maxSourceZ, max(2, Int(ceil(
            log2(WebMercator.equatorResolution * latCos * Double(s) * quality)))))
        let cornersGeo = [CGPoint.zero, CGPoint(x: size.width, y: 0),
                          CGPoint(x: 0, y: size.height),
                          CGPoint(x: size.width, y: size.height)]
            .map { geo(of: mapPoint($0)) }

        func tileRange(z: Int) -> (x0: Int, x1: Int, y0: Int, y1: Int) {
            let t = cornersGeo.map {
                WebMercator.tileXY(latitude: $0.latitude,
                                   longitude: $0.longitude, z: z)
            }
            let maxIndex = (1 << z) - 1
            func clamp(_ v: Double) -> Int {
                max(0, min(maxIndex, Int(v.rounded(.down))))
            }
            return (clamp(t.map(\.x).min() ?? 0), clamp(t.map(\.x).max() ?? 0),
                    clamp(t.map(\.y).min() ?? 0), clamp(t.map(\.y).max() ?? 0))
        }
        var range = tileRange(z: z)
        while (range.x1 - range.x0 + 1) * (range.y1 - range.y0 + 1) > 60, z > 2 {
            z -= 1
            range = tileRange(z: z)
        }

        func drawTiles(level: Int, range: (x0: Int, x1: Int, y0: Int, y1: Int)) {
            for ty in range.y0...range.y1 {
                for tx in range.x0...range.x1 {
                    let key = SatelliteTileKey(z: level, x: tx, y: ty)
                    // First source that has this tile draws it. A source
                    // marked permanently missing falls through to the next;
                    // a fetch still in flight stops the walk — asking the
                    // next source too would double the traffic for tiles
                    // the preferred one is about to deliver.
                    var tile: CGImage?
                    for source in sources where level <= source.maxZ {
                        if let image = tileStore.image(for: key, from: source) {
                            tile = image
                            break
                        }
                        if !tileStore.isMissing(key, from: source) { break }
                    }
                    guard let tile else { continue }
                    let nw = WebMercator.coordinate(x: Double(tx), y: Double(ty), z: level)
                    let ne = WebMercator.coordinate(x: Double(tx + 1), y: Double(ty), z: level)
                    let sw = WebMercator.coordinate(x: Double(tx), y: Double(ty + 1), z: level)
                    let p00 = screenPoint(surveyPoint(latitude: nw.latitude,
                                                      longitude: nw.longitude))
                    let p10 = screenPoint(surveyPoint(latitude: ne.latitude,
                                                      longitude: ne.longitude))
                    let p01 = screenPoint(surveyPoint(latitude: sw.latitude,
                                                      longitude: sw.longitude))
                    let transform = CGAffineTransform(
                        a: (p10.x - p00.x) / 256, b: (p10.y - p00.y) / 256,
                        c: (p01.x - p00.x) / 256, d: (p01.y - p00.y) / 256,
                        tx: p00.x, ty: p00.y)
                    context.drawLayer { layer in
                        layer.concatenate(transform)
                        // Half-pixel bleed hides antialiased tile seams.
                        layer.draw(Image(decorative: tile, scale: 1),
                                   in: CGRect(x: -0.5, y: -0.5,
                                              width: 257, height: 257))
                    }
                }
            }
        }
        // Progressive refinement (v1.10 — the adaptive-resolution core):
        // coarse levels draw first, every finer level that has tiles draws
        // over them, so each screen area ends at the FINEST imagery any
        // source actually serves there. Esri's regional ceiling varies (z19
        // Munich, z21 Vienna/Zurich/Cologne — probed live) and the old
        // single-level + z19-underlay pair skipped every level between 19
        // and the computed z, wasting available detail. Coarse ranges are a
        // handful of tiles, so the extra passes cost little.
        let base = max(2, min(19, z))
        var level = base
        while level <= z {
            drawTiles(level: level,
                      range: level == z ? range : tileRange(z: level))
            level += 1
        }

        // Tone the imagery toward the mode's background so the existing
        // overlays keep their contrast: light mode needs a stronger wash
        // (black labels on mid-dark imagery), dark mode's white labels
        // already read on near-full-strength imagery.
        context.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .color(Color(.systemBackground)
                        .opacity(colorScheme == .dark ? 0.15 : 0.28)))

        // Every eligible source gets its required credit while imagery shows.
        var credits: [String] = []
        for source in sources where !credits.contains(source.attribution) {
            credits.append(source.attribution)
        }
        let credit = Text("Imagery: " + credits.joined(separator: " · "))
            .font(.system(size: 8))
            .foregroundStyle(Color(.secondaryLabel))
        context.draw(context.resolve(credit),
                     at: CGPoint(x: size.width / 2,
                                 y: size.height - 6 - bottomInset / 2),
                     anchor: .bottom)
    }

    /// The metric grid is drawn on the EAST/NORTH axes, not on the survey
    /// frame's own x/y (v1.2.2). ARKit hands us an arbitrary world rotation,
    /// so grid lines used to sit at whatever angle the session happened to
    /// start at — visibly skewed even in north-up mode, where the whole point
    /// is that up IS north. Rotating the grid into the compass frame makes
    /// the lines run exactly north–south / east–west: dead vertical and
    /// horizontal on screen in north-up, and still true bearings under the
    /// rotated map in heading-up. Grid lines keep passing through the survey
    /// origin (the rotation is about it), and with no compass fix yet
    /// (`northAngle == nil`) `.pi / 2` makes the transform the identity — the
    /// old survey-axis grid, unchanged.
    private func drawGrid(context: GraphicsContext, size: CGSize) {
        let s = viewport.fitScale * zoom
        guard s > 0.5 else { return }
        let candidates: [CGFloat] = [1, 2, 5, 10, 20, 50, 100]
        guard let spacing = candidates.first(where: { $0 * s >= 40 }) else { return }
        // northAngle is the map-frame direction of true north in math
        // convention, so n̂ = (cos, sin) and ê = n̂ turned 90° clockwise.
        let north = survey.northAngle ?? .pi / 2
        let cosN = cos(north), sinN = sin(north)
        /// Survey metres → grid metres (x = easting, y = northing).
        func toGrid(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * sinN - p.y * cosN,
                    y: p.x * cosN + p.y * sinN)
        }
        /// Grid metres → survey metres (the inverse rotation).
        func toSurvey(_ g: CGPoint) -> CGPoint {
            CGPoint(x: g.x * sinN + g.y * cosN,
                    y: g.y * sinN - g.x * cosN)
        }
        // The visible region is convex, so the grid-space bounding box of its
        // four corners covers it whatever the rotation.
        let corners = [
            toGrid(mapPoint(.zero)),
            toGrid(mapPoint(CGPoint(x: size.width, y: 0))),
            toGrid(mapPoint(CGPoint(x: 0, y: size.height))),
            toGrid(mapPoint(CGPoint(x: size.width, y: size.height)))
        ]
        let minX = corners.map(\.x).min() ?? 0
        let maxX = corners.map(\.x).max() ?? 0
        let minY = corners.map(\.y).min() ?? 0
        let maxY = corners.map(\.y).max() ?? 0
        let color = Color(.systemGray4).opacity(0.5)
        let lineWidth = max(0.35, 0.5 * visualScale)
        // One path per direction instead of one stroke per line. Parallel
        // lines never overlap, so a batched stroke paints the same pixels;
        // keeping the two directions separate preserves the double
        // compositing at crossings that the per-line strokes produced.
        var verticals = Path()
        var x = (minX / spacing).rounded(.down) * spacing
        while x <= maxX {
            verticals.move(to: screenPoint(toSurvey(CGPoint(x: x, y: minY))))
            verticals.addLine(to: screenPoint(toSurvey(CGPoint(x: x, y: maxY))))
            x += spacing
        }
        context.stroke(verticals, with: .color(color), lineWidth: lineWidth)
        var horizontals = Path()
        var y = (minY / spacing).rounded(.down) * spacing
        while y <= maxY {
            horizontals.move(to: screenPoint(toSurvey(CGPoint(x: minX, y: y))))
            horizontals.addLine(to: screenPoint(toSurvey(CGPoint(x: maxX, y: y))))
            y += spacing
        }
        context.stroke(horizontals, with: .color(color), lineWidth: lineWidth)
    }

    private func drawEstimates(context: GraphicsContext, now: Date,
                               dt: TimeInterval,
                               visible: [BandLocationEstimate],
                               bandsByID: [String: DiscoveredBand]) {
        let mapScale = viewport.fitScale * zoom
        let symbolScale = visualScale
        for estimate in visible {
            guard let band = bandsByID[estimate.id] else { continue }
            // Per-frame display blend toward the latest solve (display-only;
            // big jumps snap through) — raw values stepped every ~1.5 s next
            // to the 60 Hz phone glide.
            let display = motion.display(for: estimate, dt: dt)
            let center = screenPoint(display.position)
            let disconnected = band.isLost || !band.isReachable
            let color = disconnected ? SoteriaDesign.unavailable : SoteriaDesign.emergency

            let k = BandLocationEstimate.k95
            let nodeRadius = SurveyMapStyle.nodeRadius * symbolScale
            let rx = max(display.sigmaMajor * k * mapScale, nodeRadius)
            let ry = max(display.sigmaMinor * k * mapScale, nodeRadius)
            context.drawLayer { layer in
                layer.translateBy(x: center.x, y: center.y)
                layer.rotate(by: .radians(-(display.orientation + motion.mapRotation)))
                // Faint on purpose (v1.5, was 0.13 fill / 0.65 stroke): the
                // ellipse is context, not a target — at the old alphas a few
                // overlapping ±10 m ellipses painted the map solid red.
                let rect = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
                layer.fill(Path(ellipseIn: rect), with: .color(color.opacity(0.06)))
                layer.stroke(Path(ellipseIn: rect),
                             with: .color(color.opacity(0.32)),
                             lineWidth: max(0.7, 1.3 * symbolScale))
            }

            let disc = Path(ellipseIn: CGRect(x: center.x - nodeRadius,
                                              y: center.y - nodeRadius,
                                              width: nodeRadius * 2,
                                              height: nodeRadius * 2))
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: color.opacity(SurveyMapStyle.glowOpacity),
                                        radius: SurveyMapStyle.glowBlur * symbolScale,
                                        y: 2 * symbolScale))
                layer.fill(disc, with: .color(color))
            }
            context.stroke(disc, with: .color(.white),
                           lineWidth: SurveyMapStyle.nodeBorder * symbolScale)

            if estimate.id == selectedID {
                let ring = nodeRadius + 4 * symbolScale
                context.stroke(Path(ellipseIn: CGRect(x: center.x - ring,
                                                       y: center.y - ring,
                                                       width: ring * 2,
                                                       height: ring * 2)),
                               with: .color(.primary),
                               lineWidth: max(1, 2 * symbolScale))
            }

            if disconnected {
                let elapsed = max(0, Int(now.timeIntervalSince(band.lastSeen)))
                let timer = Text(compactDuration(elapsed))
                    .font(.system(size: max(7, 9 * symbolScale),
                                  weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                context.draw(context.resolve(timer), at: center)
            } else {
                let icon = Text(Image(systemName: "person.fill"))
                    .font(.system(size: 12 * symbolScale, weight: .semibold))
                    .foregroundStyle(.white)
                context.draw(context.resolve(icon), at: center)
            }

            let title = Text(mapLabel(for: band))
                .font(.system(size: max(7, SurveyMapStyle.labelFont * symbolScale),
                              weight: .semibold))
                .foregroundStyle(disconnected ? Color(.secondaryLabel) : Color(.label))
            context.draw(context.resolve(title),
                         at: CGPoint(x: center.x,
                                     y: center.y + nodeRadius + 4 * symbolScale),
                         anchor: .top)

            if symbolScale >= 0.65 {
                // Detail lines under the bubble, stacked + color-coded (v1.5,
                // was one small secondary-grey line): the ± search radius in
                // the primary label colour, and — multi-floor surveys only
                // (v1.3) — the floor offset on its OWN line in blue
                // (operational emphasis per the palette) when the solver's
                // floor hypothesis differs from the storey the operator is
                // standing on right now. The map is a floor plan; without the
                // tag "2 m away" silently reads as "on THIS floor".
                let radiusLine = Text("±\(Int(estimate.confidenceRadius.rounded())) m")
                    .font(.system(size: 10 * symbolScale, weight: .semibold,
                                  design: .monospaced))
                    .foregroundStyle(disconnected ? Color(.secondaryLabel)
                                                  : Color(.label))
                context.draw(context.resolve(radiusLine),
                             at: CGPoint(x: center.x,
                                         y: center.y + nodeRadius + 19 * symbolScale),
                             anchor: .top)
                if let levelZ = estimate.levelZ {
                    let dz = levelZ - survey.phoneAltitude
                    if abs(dz) > 1.5 {
                        let floorLine = Text(String(format: "%@ %.0f m",
                                                    dz > 0 ? "▲" : "▼", abs(dz)))
                            .font(.system(size: 10 * symbolScale, weight: .semibold,
                                          design: .monospaced))
                            .foregroundStyle(disconnected ? Color(.secondaryLabel)
                                                          : SoteriaDesign.normal)
                        context.draw(context.resolve(floorLine),
                                     at: CGPoint(x: center.x,
                                                 y: center.y + nodeRadius + 32 * symbolScale),
                                     anchor: .top)
                    }
                }
            }
        }
    }

    private func drawPhone(context: GraphicsContext) {
        let p = screenPoint(motion.phonePosition)
        let scale = visualScale
        if let heading = motion.phoneHeading {
            let a = -(heading + motion.mapRotation)
            var wedge = Path()
            wedge.move(to: p)
            wedge.addArc(center: p, radius: 26 * scale,
                         startAngle: .radians(a - 0.45),
                         endAngle: .radians(a + 0.45), clockwise: false)
            wedge.closeSubpath()
            context.fill(wedge, with: .color(SoteriaDesign.normal.opacity(0.22)))
        }

        let radius = SurveyMapStyle.nodeRadius * scale
        let disc = Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius,
                                          width: radius * 2, height: radius * 2))
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: SoteriaDesign.normal.opacity(0.3),
                                    radius: 8 * scale, y: 2 * scale))
            layer.fill(disc, with: .color(SoteriaDesign.normal))
        }
        context.stroke(disc, with: .color(.white),
                       lineWidth: SurveyMapStyle.nodeBorder * scale)
        let icon = Text(Image(systemName: "iphone"))
            .font(.system(size: 12 * scale, weight: .medium))
            .foregroundStyle(.white)
        context.draw(context.resolve(icon), at: p)
        let label = Text("You")
            .font(.system(size: max(7, SurveyMapStyle.labelFont * scale),
                          weight: .semibold))
            .foregroundStyle(Color(.label))
        context.draw(context.resolve(label),
                     at: CGPoint(x: p.x, y: p.y + radius + 4 * scale),
                     anchor: .top)
    }

    private func drawScaleBar(context: GraphicsContext, size: CGSize,
                              bottomInset: CGFloat) {
        let s = viewport.fitScale * zoom
        let candidates: [CGFloat] = [1, 2, 5, 10, 20, 50, 100]
        guard let len = candidates.last(where: { $0 * s <= 140 }) ?? candidates.first,
              len * s >= 20 else { return }
        let w = len * s
        let x0: CGFloat = 16
        // The canvas is full-bleed since v1.5; subtracting the bottom safe
        // inset keeps the bar exactly where it sat above the Not Localized
        // button when the canvas ended at the safe area.
        let y0 = size.height - 78 - bottomInset
        var path = Path()
        path.move(to: CGPoint(x: x0, y: y0))
        path.addLine(to: CGPoint(x: x0 + w, y: y0))
        path.move(to: CGPoint(x: x0, y: y0 - 5 * visualScale))
        path.addLine(to: CGPoint(x: x0, y: y0 + 5 * visualScale))
        path.move(to: CGPoint(x: x0 + w, y: y0 - 5 * visualScale))
        path.addLine(to: CGPoint(x: x0 + w, y: y0 + 5 * visualScale))
        context.stroke(path, with: .color(Color(.label).opacity(0.6)),
                       lineWidth: max(0.8, 1.4 * visualScale))
        let label = Text("\(Int(len)) m")
            .font(.system(size: max(7, 10 * visualScale),
                          weight: .medium, design: .monospaced))
            .foregroundStyle(Color(.secondaryLabel))
        context.draw(context.resolve(label),
                     at: CGPoint(x: x0 + w / 2, y: y0 - 8 * visualScale),
                     anchor: .bottom)
    }

    // MARK: - Overlays

    private var statusBar: some View {
        // Pose-quality capsule (the operator-hint text bubble was removed in
        // v5.4.1): normally the pose-quality label; while the camera is
        // covered it BECOMES the warning — flashing red, same glass, and it
        // reverts the instant ARKit gets usable frames again. Since v1.9 a
        // small GPS-quality pill sits under it (same glass treatment).
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                poseCapsule
                if survey.phase == .running { gpsCapsule }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    @ViewBuilder
    private var poseCapsule: some View {
        Group {
            if survey.phase == .running, survey.cameraObscured {
                Label("Camera covered", systemImage: "camera.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(
                        .regular.tint(SoteriaDesign.emergency
                            .opacity(reduceMotion ? 0.85 : (cameraFlash ? 0.95 : 0.5))),
                        in: Capsule())
                    .onAppear {
                        guard !reduceMotion else { return }
                        cameraFlash = false
                        withAnimation(.easeInOut(duration: 0.55)
                            .repeatForever(autoreverses: true)) {
                            cameraFlash = true
                        }
                    }
                    .onDisappear { cameraFlash = false }
            } else {
                Label(survey.phase == .running ? survey.poseQuality.label : "Results frozen",
                      systemImage: survey.phase == .running
                        ? survey.poseQuality.symbol : "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: Capsule())
            }
        }
    }

    /// GPS-quality pill (v1.9): the traffic light is the fix's horizontal
    /// accuracy — the honest "how good is GPS right now", matching the fix
    /// gating used elsewhere (resume seeding caps at 30 m). Display-only,
    /// like every other GPS use outside the resume anchor. The periodic
    /// timeline exists for staleness: when fixes STOP arriving nothing
    /// publishes, so without it the pill would freeze on the last verdict.
    private var gpsCapsule: some View {
        TimelineView(.periodic(from: .now, by: 2)) { timeline in
            let status = gpsStatus(at: timeline.date)
            Label {
                Text(status.text)
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "location.fill")
                    .foregroundStyle(status.color)
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: Capsule())
        }
    }

    private func gpsStatus(at now: Date) -> (color: Color, text: String) {
        guard let fix = survey.latestGPS,
              now.timeIntervalSince(fix.timestamp) < 15 else {
            return (SoteriaDesign.emergency, "No GPS")
        }
        let acc = fix.horizontalAccuracy
        let text = "GPS ±\(Int(acc.rounded())) m"
        if acc <= 15 { return (.green, text) }
        if acc <= 40 { return (.yellow, text) }
        return (SoteriaDesign.emergency, text)
    }

    @ViewBuilder
    private var sideControls: some View {
        VStack(spacing: 10) {
            // ONE top slot (v1.11, user request): while the user has taken
            // the viewport over with fingers, the compass arrow is REPLACED
            // in place by the viewport-reset button (no third stacked
            // button); reset hands the slot back. The compass itself only
            // ever toggles north-up ↔ heading-up — manual mode is entered by
            // gesture, left by reset.
            if viewportTakenOver {
                Button { resetViewport() } label: {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 42, height: 42)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(.primary)
                .accessibilityLabel("Reset map view")
            } else if survey.northAngle != nil {
                Button {
                    withAnimation(.smooth(duration: 0.3)) {
                        orientationMode = orientationMode == .northUp
                            ? .headingUp : .northUp
                    }
                } label: {
                    Image(systemName: "location.north.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SoteriaDesign.emergency)
                        .rotationEffect(.radians(Double(northArrowRotation)))
                        .frame(width: 42, height: 42)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(orientationMode == .northUp
                    ? "North up. Switch to heading up"
                    : "Heading up. Switch to north up")
                .accessibilityValue(orientationMode == .northUp
                    ? "North up" : "Heading up")
            }
            // Satellite underlay toggle (v1.8), under the top slot. Appears
            // only once the imagery can actually be geo-referenced (GPS
            // origin + north calibration); blue while active per the palette
            // (operational emphasis).
            if satelliteAvailable {
                Button { satelliteOn.toggle() } label: {
                    Image(systemName: satelliteOn
                        ? "globe.americas.fill" : "globe.americas")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(satelliteOn ? SoteriaDesign.normal
                                                     : Color.primary)
                        .frame(width: 42, height: 42)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(satelliteOn
                    ? "Hide satellite imagery" : "Show satellite imagery")
            }
        }
        .padding(.trailing, 12)
        .padding(.top, 72)
    }

    private var northArrowRotation: CGFloat {
        guard let north = survey.northAngle else { return 0 }
        return .pi / 2 - (north + motion.mapRotation)
    }

    /// The Not Localized button and its inflated list are ONE glass bubble in
    /// two sizes: a `GlassEffectContainer` with a shared `glassEffectID`
    /// morphs the capsule button into a panel filling ~2/3 of the map and
    /// back — no popover, no sheet. Both states keep the same 12 pt bottom
    /// edge; the inflated panel spans the full width, covering the spot where
    /// ContentView's floating list/map switch sits (which hides itself via
    /// the shared `showNotLocalized` binding while the panel is open).
    private var notLocalizedLayer: some View {
        // GeometryReader spans the whole map so the panel can size itself;
        // its transparent area doesn't intercept touches — map gestures keep
        // working while only the collapsed button is showing.
        GeometryReader { geo in
            // Filter + sort once per body, not once per use below.
            let notLocalized = notLocalizedBands
            ZStack(alignment: .bottomLeading) {
                if showNotLocalized {
                    // Faint scrim: signals modality, and tapping the map
                    // outside the panel closes it (the popover it replaces
                    // dismissed on outside taps too).
                    Color.black.opacity(0.12)
                        .ignoresSafeArea()
                        .onTapGesture { setNotLocalized(false) }
                        .transition(.opacity)
                }
                GlassEffectContainer {
                    if showNotLocalized {
                        notLocalizedPanel
                            .frame(width: geo.size.width - 24,
                                   height: geo.size.height * 2 / 3)
                            .clipShape(RoundedRectangle(cornerRadius: 28,
                                                        style: .continuous))
                            .glassEffect(.regular,
                                         in: RoundedRectangle(cornerRadius: 28,
                                                              style: .continuous))
                            .glassEffectID("notLocalized", in: notLocalizedMorph)
                    } else if !notLocalized.isEmpty {
                        Button { setNotLocalized(true) } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "location.slash.fill")
                                Text("Not Localized")
                                    .fontWeight(.semibold)
                                Text("\(notLocalized.count)")
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            .padding(.horizontal, 14)
                            .frame(height: 42)
                            .contentShape(Capsule())
                        }
                        // .plain, not .glass: the glass surface must be OUR
                        // glassEffect so the morph has a shape to animate.
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .glassEffectID("notLocalized", in: notLocalizedMorph)
                    }
                }
                .padding(.leading, 12)
                .padding(.bottom, 12)
            }
            .frame(width: geo.size.width, height: geo.size.height,
                   alignment: .bottomLeading)
            .onChange(of: notLocalized.isEmpty) { _, empty in
                // Everyone localized (or dropped out of SOS) while the panel
                // was open — deflate back instead of hovering empty.
                if empty { setNotLocalized(false) }
            }
        }
    }

    private var notLocalizedPanel: some View {
        let notLocalized = notLocalizedBands
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "location.slash.fill")
                Text("Not Localized")
                    .fontWeight(.semibold)
                Text("\(notLocalized.count)")
                    .foregroundStyle(.secondary)
                Spacer()
                Button { setNotLocalized(false) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 8)
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(notLocalized) { band in
                        VStack(alignment: .leading, spacing: 8) {
                            BandRow(
                                band: band,
                                isExpanded: notLocalizedExpanded.contains(band.id),
                                onTap: { toggleNotLocalized(band.id) },
                                onSearch: { scanner.blink(band: band) }
                            )
                            Label(notLocalizedReason(for: band), systemImage: "scope")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 56)
                        }
                        .soteriaBandBubble()
                    }
                }
                .padding(SoteriaDesign.pagePadding)
            }
        }
    }

    private func setNotLocalized(_ open: Bool) {
        withAnimation(.smooth(duration: 0.35)) {
            showNotLocalized = open
        }
    }

    private func toggleNotLocalized(_ id: String) {
        withAnimation(.smooth(duration: 0.22)) {
            if notLocalizedExpanded.contains(id) {
                notLocalizedExpanded.remove(id)
            } else {
                notLocalizedExpanded.insert(id)
            }
        }
    }

    private func notLocalizedReason(for band: DiscoveredBand) -> String {
        if band.isLost || !band.isReachable { return "Connection lost" }
        if band.hops > 0 || !band.canConnect { return "Mesh only" }
        guard let estimate = survey.estimates[band.id] else { return "Collecting data" }
        if estimate.viaMesh { return "Mesh estimate" }
        if estimate.sampleCount < 12 { return "\(estimate.sampleCount) points" }
        if estimate.isAmbiguous { return "Needs another angle" }
        return "Low confidence"
    }

    @ViewBuilder
    private var selectionCard: some View {
        if let id = selectedID,
           let estimate = survey.localizedEstimates[id],
           let band = bandsByID[id] {
            VStack(alignment: .leading, spacing: 6) {
                BandRow(
                    band: band,
                    isExpanded: cardExpanded,
                    onTap: { cardExpanded.toggle() },
                    onSearch: { scanner.blink(band: band) }
                )
                surveyStats(for: estimate)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .soteriaGlassCard()
            .padding(.horizontal, 12)
            .padding(.bottom, 72) // keep the bottom-right list switch reachable
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func surveyStats(for estimate: BandLocationEstimate) -> some View {
        HStack(spacing: 12) {
            Label("±\(Int(estimate.confidenceRadius.rounded())) m (95%)",
                  systemImage: "scope")
            Label("\(estimate.sampleCount) samples", systemImage: "waveform.path")
            if let trend = survey.rssiTrend(for: estimate.id) {
                let warmer = trend.deltaDb > 1.5
                let colder = trend.deltaDb < -1.5
                Label("\(trend.bars)/10 \(warmer ? "warmer" : colder ? "colder" : "steady")",
                      systemImage: warmer ? "arrow.up.right"
                        : colder ? "arrow.down.right" : "arrow.right")
                    .foregroundStyle(warmer ? SoteriaDesign.normal
                        : colder ? SoteriaDesign.unavailable : .secondary)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func mapLabel(for band: DiscoveredBand) -> String {
        if band.isEmergency, let identity = band.identity {
            return identity.abbreviatedName
        }
        return band.id
    }

    private func compactDuration(_ seconds: Int) -> String {
        switch max(0, seconds) {
        case 0..<60: return "\(seconds)s"
        case 60..<3_600: return "\(seconds / 60)m"
        case 3_600..<86_400: return "\(seconds / 3_600)h"
        default: return "\(seconds / 86_400)d"
        }
    }
}

#Preview {
    SurveyMapView(scanner: BLEScanner(), survey: SurveyEngine(),
                  showNotLocalized: .constant(false))
}
