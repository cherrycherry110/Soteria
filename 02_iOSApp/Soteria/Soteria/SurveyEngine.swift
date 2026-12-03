//
//  SurveyEngine.swift
//  Soteria
//
//  Survey mode: turns the rescuer's own movement into a measuring instrument.
//  While the operator walks the site, the engine tracks the phone's position
//  in meters and records every band's direct (hop-0) RSSI against the
//  position it was heard from. BandLocator then fits each band's position
//  from how the signal CHANGED along the walk — the "moving anchor" trick
//  that makes fluctuating RSSI usable.
//
//  Pose sources, best-first:
//  - ARKit world tracking (camera + IMU, ~cm-dm accuracy indoors, no GPS
//    needed). Run headless — no AR view; the camera just watches the world.
//    Raw accelerometer dead-reckoning was rejected outright: double
//    integration drifts meters within seconds. ARKit is the fix iOS ships.
//  - Pedometer + compass dead reckoning as the fallback (camera denied,
//    darkness/dust, no ARKit support): ~1–2 % of walked distance drift.
//    Coarse, but the solver's uncertainty ellipses stay honest about it.
//  - CoreLocation on the side, NOT for finding people (3–5 m at best):
//    it only orients the map (north) and geo-stamps the survey origin for
//    the export report / handoff.
//
//  Foreground-only by design: ARKit pauses in the background, and a resumed
//  session gets a NEW arbitrary origin that would silently misalign with the
//  recorded samples. Ending a survey freezes the results; a new survey
//  starts a fresh frame.
//

import Foundation
import SwiftUI
import Combine
import ARKit
import CoreMotion
import CoreLocation
import UIKit

@MainActor
final class SurveyEngine: NSObject, ObservableObject {

    enum Phase { case idle, running, ended }
    enum PoseQuality {
        case arGood       // ARKit tracking normal
        case arLimited    // ARKit initializing / low light / fast motion
        case pedometer    // step + compass dead reckoning
        case none         // no usable motion source

        var label: String {
            switch self {
            case .arGood:    return "Precise tracking"
            case .arLimited: return "Limited tracking — move slowly"
            case .pedometer: return "Step tracking (coarse)"
            case .none:      return "No motion tracking"
            }
        }
        var symbol: String {
            switch self {
            case .arGood:    return "location.viewfinder"
            case .arLimited: return "exclamationmark.arrow.circlepath"
            case .pedometer: return "figure.walk"
            case .none:      return "location.slash"
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var poseQuality: PoseQuality = .none
    /// Whether the map may draw the operator ("You") marker (v1.12). After a
    /// relaunch indoors the resume re-anchor and ARKit's warm-up can leave the
    /// published pose wildly wrong for a while — the marker only shows once
    /// the pose source is genuinely trustworthy: AR tracking NORMAL for ≥1 s
    /// with any resume anchor resolved, or the pedometer fallback (coarse but
    /// stable). A short grace bridges momentary AR dips so a fast sweep can't
    /// flicker the marker; a frame break or a pending resume anchor drops it
    /// instantly. Display-only — sample intake keeps its own poseValid gate.
    @Published private(set) var posePrecise = false
    private var preciseGoodSince: Date?
    private var preciseBadSince: Date?
    private static let posePreciseDwell: TimeInterval = 1.0
    private static let posePreciseGrace: TimeInterval = 1.5
    // ARKit has reported "insufficient features" continuously for over a
    // second — in AR mode that almost always means the camera is physically
    // covered (palm, pocket, face-down on a table). Position tracking is
    // then IMU-only dead reckoning and degrades fast; the map shows a
    // flashing prompt to uncover the camera. BLE scanning is unaffected.
    @Published private(set) var cameraObscured = false
    private var cameraBlockedSince: Date?
    @Published private(set) var phonePosition = CGPoint.zero      // meters, survey frame
    /// Device azimuth in the survey frame (radians, math convention), from
    /// ARKit: camera-forward while the phone is raised, blended into the
    /// device's long axis once it pitches flat over the map (see pollARPose).
    /// Gyro-fast and magnetics-free, this is the heading-up rotation source —
    /// a fused-compass rotation rubber-bands indoors on every static turn
    /// (the gyro pivots CLHeading, then it crawls back toward the distorted
    /// magnetic bearing that barely moved).
    @Published private(set) var phoneHeading: CGFloat?
    // When ARKit last produced a TRUSTED heading (tracking fully normal). The
    // north calibration pairs the compass with `phoneHeading`; a stale or
    // limited-tracking value paired with a live compass measures north wrong
    // by however far the phone has turned since.
    private var phoneHeadingAt: Date?
    private static let arHeadingFreshFor: TimeInterval = 0.5
    // Whether the device long axis in ARKit camera space runs toward (+1) or
    // away from (−1) the top edge. Latched ONCE from agreement with the
    // camera-forward azimuth at moderate tilt (both projections share an
    // azimuth when roll ≈ 0) instead of trusting the documented convention;
    // 0 = not yet latched (assume the documented sign).
    private var topAxisSign: CGFloat = 0
    // Map-frame heading (math convention) derived from the fused compass
    // (north − bearing). Rotation fallback until ARKit produces a heading,
    // and the pedometer mode's primary; kept consistent in AR mode so any
    // handoff between the two sources is seamless.
    @Published private(set) var phoneHeadingCompass: CGFloat?
    @Published private(set) var trail: [CGPoint] = []             // thinned walk path
    @Published private(set) var estimates: [String: BandLocationEstimate] = [:]
    // A marker reaches the map only after a DIRECT solve has accumulated
    // enough independent positions and its 95% region is acceptably bounded.
    // Qualification is latched so a localized person does not disappear when
    // their band subsequently dies; movement/frame-break logic can still
    // remove the underlying estimate when its coordinates are no longer safe.
    @Published private(set) var localizedIDs: Set<String> = []
    // Bands heard directly during the survey that don't have a solve yet
    // (too few samples / not enough walked diversity).
    @Published private(set) var pendingBands: [String] = []
    // Bands whose fresh signal stopped matching their located fix — they
    // probably MOVED. Their stale fix is dropped and they re-acquire from
    // recent data; this set drives the operator hint meanwhile.
    @Published private(set) var relocating: Set<String> = []
    // Map-frame direction of true north (radians, math convention), once the
    // compass has spoken. Drawing-only — the solver never uses it.
    @Published private(set) var northAngle: CGFloat?
    // Best GPS fix for the survey ORIGIN (map 0,0) — export/report only.
    @Published private(set) var originGPS: CLLocation?
    // Latest RAW fix as delivered (v1.9) — feeds the map's GPS-quality pill
    // only. Never geometry: the origin/anchor paths above keep their own
    // gating and this is deliberately unfiltered so the pill is honest about
    // what the receiver is currently producing.
    @Published private(set) var latestGPS: CLLocation?
    /// Raw survey recorder (JSONL): every packet, pose, and solver verdict.
    /// Always on while a survey runs; exported as "Collected map data" from
    /// the main share button. Exists so a real walk can be replayed offline against the
    /// solver — thresholds tuned from evidence, not guesses.
    let debugLog = SurveyLog()

    /// Peak-signal position on the trail per band — the "it was loudest HERE"
    /// fallback cue for bands the solver can't place yet.
    private(set) var peakOnTrail: [String: CGPoint] = [:]

    // MARK: Internals

    private enum Mode { case ar, pedometer }
    private var mode: Mode = .ar

    private var arSession: ARSession?
    private let pedometer = CMPedometer()
    private let motionManager = CMMotionManager()
    private var locationManager: CLLocationManager?

    private weak var scanner: BLEScanner?
    private var poseTask: Task<Void, Never>?
    private var solveTask: Task<Void, Never>?
    private var solving = false
    // Bumped whenever the evidence is replaced (frame break, resume reset,
    // clear). solvePass awaits its detached solver on the main actor while
    // the pose task keeps running, so a reset can land mid-solve; results
    // from the old evidence must then be dropped, not written back.
    private var evidenceGeneration = 0
    // survey.json existed but could not be READ at launch (data protection
    // before first unlock on a background relaunch, transient I/O). While
    // set: never delete or overwrite it from the "no evidence" branch, and
    // retry the restore once the survey is next started with nothing live.
    private var restoreUnreadable = false

    private var poseValid = false
    private var lastPedometerDistance: Double = 0
    private var compassRadians: CGFloat?      // CW from north, for PDR stepping
    // Previous compass sample, for the turn-rate estimate that keeps
    // mid-rotation samples out of the north calibration.
    private var lastCompass: (value: CGFloat, at: Date)?
    // North is a fixed calibration of the AR world, not a live compass needle.
    // Core Location headings are noisy around steel/rebar, so blend that
    // calibration on the unit circle instead of assigning every sample.
    private var filteredNorthAngle: CGFloat?

    // Short pose history so each RSSI packet can be paired with the phone
    // position at its ARRIVAL time instead of the freshest 10 Hz poll — at
    // walking speed the poll gap alone misplaces a sample by up to ~0.15 m,
    // the same order as the sample spacing.
    private var poseHistory: [(t: TimeInterval, pos: CGPoint)] = []
    // AR height above the session origin. Feeds the solver's multi-floor
    // level model (via LocatorSample.z since v1.3) and the map's ▲/▼ floor
    // badge; read by the 60 Hz canvas like peakOnTrail, hence private(set)
    // rather than @Published.
    private(set) var phoneAltitude: CGFloat = 0
    private var phonePitch: CGFloat = 0       // camera look pitch, rad (log-only)
    private var frameBrokeAt: Date?           // last ARKit frame-jump reset

    // Resumed-survey frame re-anchoring. A frozen survey (backgrounded, or
    // restored after an app kill) keeps all its evidence in the OLD survey
    // frame — but a brand-new ARSession wakes in its own arbitrary frame.
    // Raw AR poses are therefore rotated/offset back into the old frame:
    // rotation comes from the compass (the old frame's north calibration is
    // persisted), translation from pinning the current spot to the last
    // recorded phone position — or, since v1.7, to a GPS-derived position
    // when a fresh fix says the operator demonstrably moved while the survey
    // was frozen (see resumeAnchorTarget). The residual position error is
    // whatever walking GPS could NOT rule out — bounded by the combined fix
    // accuracy instead of unbounded; the movement-confirm machinery corrects
    // band fixes if that ever matters. Until the anchor is known, pose
    // intake stays gated (samples log as "no-pose").
    // zOffset keeps ALTITUDE continuous across the re-anchor too (v1.3):
    // the new AR frame's y restarts near 0 wherever the operator resumes,
    // so without it a resumed multi-floor survey would see the same storey
    // at two different z's and split it into two solver levels. Same
    // "reopens roughly where they closed" assumption x/y already make.
    private var frameAnchor: (rotation: CGFloat, offset: CGPoint, zOffset: CGFloat)?
    private var awaitingAnchor = false
    private var pendingARPose: CGPoint?
    private var pendingARAltitude: CGFloat?
    private var pendingARHeading: CGFloat?
    // Staleness gate for the anchor derivation: the staged AR heading is only
    // refreshed while the camera is not pitched down, so an old one can
    // describe a different facing than the compass bearing it is paired with.
    private var pendingARHeadingAt: Date?
    // Re-anchor watchdog: near steel/rebar the compass can hold
    // headingAccuracy ≥ 35° indefinitely, and without a deadline the resumed
    // survey would gate pose intake forever while looking alive. At the
    // deadline the best degraded bearing seen anchors coarsely — or the
    // geometry restarts.
    private var anchorDeadline: Date?
    private var bestResumeCompass: CGFloat?
    private var bestResumeAccuracy: CLLocationDirection?
    private var bestResumeCompassAt: Date?
    private static let anchorTimeout: TimeInterval = 20
    // GPS-assisted re-anchor (v1.7). The compass re-anchor pins the resumed
    // frame to the LAST RECORDED position — pure "reopened where they
    // closed" faith, unbounded after a long absence. When the session
    // carries a geo origin stamp, a fresh fix bounds it: a displacement no
    // plausible combined fix error explains re-pins the anchor at the
    // GPS-derived spot. Gates are deliberately conservative — GPS is
    // 5–30 m while the restored position is EXACT whenever the operator did
    // reopen in place, so GPS only wins where keeping the assumption would
    // clearly be worse. GPS still never touches victim geometry, samples,
    // or the live pose.
    private var resumeGPSFix: CLLocation?
    private var gpsWaitDeadline: Date?
    private static let gpsSeedMaxAccuracy: CLLocationAccuracy = 30
    private static let gpsSeedMaxFixAge: TimeInterval = 30
    private static let gpsSeedMinDistance: CGFloat = 12
    private static let gpsSeedSigmaGain: CGFloat = 2
    // Must stay well inside anchorTimeout: at the watchdog the anchor MUST
    // form — a GPS hold that outlived it would turn "no GPS reception"
    // (deep indoors) into a needless geometry restart.
    private static let gpsWaitTimeout: TimeInterval = 10
    // ~1.5 s solve passes between periodic session saves (~15 s cadence).
    private var solvesSinceSave = 0

    // The trail is nearly one-dimensional — almost no cross-track signal
    // information, the geometry that breeds mirror ambiguity. Drives a
    // proactive "add a perpendicular leg" hint (recomputed per solve pass).
    @Published private(set) var trailIsStraight = false

    private var samples: [String: [LocatorSample]] = [:]
    private var lastSamplePos: [String: CGPoint] = [:]
    private var lastSampleAt: [String: Date] = [:]
    private var lastSampleWeight: [String: CGFloat] = [:]   // merge count of the newest sample
    private var mismatchStreak: [String: Int] = [:]         // consecutive solves flagging movement
    private var firstSampleAt: [String: Date] = [:]         // per-band evidence age (movement gate)
    private var dirty = Set<String>()

    /// Bands whose recent signal persistently disagrees with their estimate
    /// but whose recent-only fix AGREES with the full fit — the "moved and
    /// the fit already absorbed it" signature (or heavy shadowing). Nothing
    /// is relocated automatically; the operator gets a verify hint. Entries
    /// expire after `signalShiftedTTL`.
    @Published private(set) var signalShifted: Set<String> = []
    private var signalShiftedAt: [String: Date] = [:]

    // Smoothed live level per band for the peak marker + warmer/colder trend.
    private var rssiEMA: [String: CGFloat] = [:]
    private var peakEMA: [String: CGFloat] = [:]
    private var trendLog: [String: [(at: Date, ema: CGFloat)]] = [:]

    /// New direct samples are APPENDED only once the phone moved this far.
    /// While stationary, readings are instead MERGED into the newest sample
    /// (capped running mean, every maxSampleGap): one vantage point carries
    /// one sample's worth of position information no matter how long the
    /// phone camps on it. Time-based appends used to let a resting phone
    /// slowly outvote the walked geometry — ellipses drifted and inflated
    /// while the phone lay still in the next room.
    private static let minSampleSpacing: CGFloat = 0.3
    private static let maxSampleGap: TimeInterval = 2
    private static let stationaryMergeCap: CGFloat = 8
    /// Newest-samples window used to CONFIRM a suspected band move by
    /// solving it alone (~9 m of walk at the append spacing).
    private static let confirmWindow = 30
    /// Movement checks only engage once a band's evidence is this old: young
    /// fits legitimately converge fast, so their newest samples "disagree"
    /// constantly — on replay every band flooded false movement hints in its
    /// first two minutes without this gate. (Pairs with the ≥ 30-sample gate
    /// inside BandLocator.)
    private static let moveDetectMinAge: TimeInterval = 120
    /// Sustained-mismatch streak that turns into a "verify this band" hint
    /// when the recent-only fix AGREES with the full fit. Chosen on replay:
    /// the 2026-07-13 moved band hinted twice within 25 s of its move, while
    /// the 15 static band-cases produced 4 isolated hints total.
    private static let signalShiftHintStreak = 3
    private static let signalShiftedTTL: TimeInterval = 30
    /// Display smoothing for solver output (per ~1.5 s solve, ≈5 s time
    /// constant). The raw posterior bounces ±0.5 m and its σ breathes as the
    /// (P0, n) fit settles — motion that carries no information and erodes
    /// trust in the map. The RAW solves still go to the debug log; only what
    /// the operator sees is filtered. Snap (no blend) on big jumps — those
    /// are relocations, and lagging them would be worse than bouncing.
    private static let estimateSmoothing: CGFloat = 0.35
    private static let smoothingSnapDistance: CGFloat = 3
    private static let trailSpacing: CGFloat = 0.3
    private static let solveInterval: TimeInterval = 1.5
    private static let localizationMinSamples = 12
    private static let localizationMax95Radius: CGFloat = 20

    var localizedEstimates: [String: BandLocationEstimate] {
        estimates.filter { localizedIDs.contains($0.key) }
    }

    func isReliablyLocalized(_ estimate: BandLocationEstimate) -> Bool {
        !estimate.viaMesh
            && !estimate.isAmbiguous
            && estimate.sampleCount >= Self.localizationMinSamples
            && estimate.confidenceRadius <= Self.localizationMax95Radius
    }

    // MARK: Lifecycle

    override init() {
        super.init()
        // A previous run's survey (samples, estimates, trail, log) comes back
        // from disk as a FROZEN survey; entering the map resumes it. Only the
        // toolbar Refresh (survey.clear) starts over.
        restoreSession()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.saveSession(synchronous: true) }
        }
        // Force-quit: persist synchronously — a Task hop would never run in a
        // dying process.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSession(synchronous: true) }
        }
    }

    func start(scanner: BLEScanner) {
        guard phase != .running else { return }
        // A snapshot that was unreadable at launch is retried here, while
        // nothing is live yet — the file is usually readable by now (the
        // phone has been unlocked) and a successful restore turns this
        // start into the resume branch below.
        if restoreUnreadable, samples.isEmpty, estimates.isEmpty, trail.isEmpty {
            restoreSnapshot(logRestored: debugLog.hasData)
        }
        // Frozen evidence (a backgrounded survey, or one restored from disk
        // after a relaunch) is RESUMED, never wiped: sensors restart and new
        // poses are re-anchored into the old survey frame. Only clear() —
        // the Refresh path — discards evidence.
        let resuming = phase == .ended && hasEvidence
        if resuming {
            prepareResume()
            if !debugLog.hasData {
                // The geometry snapshot survived but the recording didn't —
                // begin a fresh log so the resumed survey still records.
                debugLog.begin(mode: ARWorldTrackingConfiguration.isSupported ? "ar" : "pedometer")
            }
            debugLog.event("resume")
        } else {
            resetData()
            debugLog.begin(mode: ARWorldTrackingConfiguration.isSupported ? "ar" : "pedometer")
        }
        self.scanner = scanner
        phase = .running

        // Hop-0 raw RSSI straight from the advert stream. Relayed packets are
        // deliberately absent from this hook: their RSSI measures the nearest
        // relay, not the victim, and would poison the solve.
        scanner.directSampleHandler = { [weak self] id, rssi, stamp in
            self?.ingest(bandID: id, rssi: rssi, at: stamp)
        }

        if ARWorldTrackingConfiguration.isSupported {
            startAR()
            poseTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 100_000_000)   // 10 Hz
                    guard let self, self.phase == .running else { continue }
                    self.pollARPose()
                }
            }
        } else {
            startPedometer()
        }
        startLocation()

        solveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.solveInterval * 1_000_000_000))
                guard let self, self.phase == .running else { continue }
                await self.solvePass()
            }
        }
    }

    /// Freeze the survey: sensors off, results stay on screen/exportable —
    /// and persisted, so even an app kill right now loses nothing.
    func end() {
        guard phase == .running else { return }
        debugLog.event("survey-end")
        phase = .ended
        stopSensors()
        saveSession()
    }

    /// Discard the survey entirely — evidence, recording, AND the persisted
    /// session. This is the Refresh path: the ONE gesture that starts over.
    func clear() {
        stopSensors()
        resetData()
        debugLog.reset()
        // Through the save queue: a pending detached autosave must not land
        // AFTER this remove and resurrect the cleared session.
        Self.saveQueue.sync { SessionStore.remove(Self.sessionFile) }
        phase = .idle
    }

    /// Sensor/derived state for continuing a frozen survey without touching
    /// its evidence. The next ARSession wakes in its own arbitrary frame, so
    /// pose intake stays gated behind the compass re-anchor (awaitingAnchor);
    /// the pedometer fallback needs no anchor — its compass headings are
    /// already absolute once rotated through the preserved northAngle.
    private func prepareResume() {
        poseValid = false
        poseHistory = []
        lastPedometerDistance = 0
        lastSampleAt = [:]           // old merge clocks mean nothing now
        lastSampleWeight = [:]
        mismatchStreak = [:]
        relocating = []
        signalShifted = []; signalShiftedAt = [:]
        rssiEMA = [:]; trendLog = [:]
        frameBrokeAt = nil
        frameAnchor = nil
        pendingARPose = nil
        pendingARAltitude = nil
        pendingARHeading = nil
        pendingARHeadingAt = nil
        // Only geometry needs an anchor — a log-only restore (recording
        // survived, snapshot didn't) starts a fresh frame instead of gating
        // pose intake on a reference that doesn't exist.
        awaitingAnchor = !samples.isEmpty || !estimates.isEmpty || !trail.isEmpty
        anchorDeadline = awaitingAnchor
            ? Date().addingTimeInterval(Self.anchorTimeout) : nil
        // The restored position is an assumption until the anchor confirms
        // it — hide the "You" marker rather than show a guess.
        if awaitingAnchor {
            posePrecise = false
            preciseGoodSince = nil
            preciseBadSince = nil
        }
        bestResumeCompass = nil
        bestResumeAccuracy = nil
        bestResumeCompassAt = nil
        resumeGPSFix = nil
        // A GPS comparison is only possible with a geo origin AND the north
        // calibration that rotates east/north into the survey frame.
        gpsWaitDeadline = awaitingAnchor && originGPS != nil && northAngle != nil
            ? Date().addingTimeInterval(Self.gpsWaitTimeout) : nil
        dirty = Set(samples.keys)
    }

    /// Rotate the NEW AR frame so the camera's compass bearing agrees with
    /// the OLD frame's persisted north calibration, and pin the current spot
    /// to the last recorded position. The staged AR heading must be FRESH —
    /// one staged before a pitched-down stretch describes a different facing
    /// than the bearing it is subtracted from, and would bake that turn into
    /// every post-resume pose.
    @discardableResult
    private func formResumeAnchor(compass: CGFloat, detail: String) -> Bool {
        guard let north = northAngle,
              let rawPos = pendingARPose,
              let rawHeading = pendingARHeading,
              let stagedAt = pendingARHeadingAt,
              Date().timeIntervalSince(stagedAt) < 1.5 else { return false }
        // Hold briefly for a usable GPS fix when the session can compare one
        // against its geo origin — the wait is bounded well inside the
        // anchor watchdog, so a GPS-dark site just anchors the old way once
        // the hold lapses.
        if resumeGPSFix == nil, let wait = gpsWaitDeadline, Date() < wait {
            return false
        }
        let target = resumeAnchorTarget()
        let rotation = north - compass - rawHeading
        frameAnchor = (
            rotation: rotation,
            offset: CGPoint(
                x: target.x - (rawPos.x * cos(rotation) - rawPos.y * sin(rotation)),
                y: target.y - (rawPos.x * sin(rotation) + rawPos.y * cos(rotation))),
            // phoneAltitude still holds the RESTORED value here — intake was
            // gated, so the fresh frame's raw y never overwrote it. A GPS
            // re-pin keeps this altitude continuity too: GPS vertical is far
            // too poor to improve on the reopen-same-floor assumption.
            zOffset: phoneAltitude - (pendingARAltitude ?? 0))
        // Continue refining the old calibration rather than starting a fresh
        // filter fight against it.
        filteredNorthAngle = northAngle
        awaitingAnchor = false
        anchorDeadline = nil
        bestResumeCompass = nil
        bestResumeAccuracy = nil
        bestResumeCompassAt = nil
        resumeGPSFix = nil
        gpsWaitDeadline = nil
        debugLog.event("resume-anchored",
                       detail: String(format: "%@ rot %.2f rad", detail, rotation))
        return true
    }

    /// Where the resumed frame's current spot gets pinned. Default: the last
    /// recorded position — EXACT whenever the operator reopened in place. A
    /// fresh GPS fix that disagrees by more than any plausible combined fix
    /// error means the operator demonstrably moved while the survey was
    /// frozen; then the GPS-derived position wins (its error is bounded by
    /// the fix accuracies — the old assumption's error is not).
    private func resumeAnchorTarget() -> CGPoint {
        guard let fix = resumeGPSFix,
              let origin = originGPS,
              origin.horizontalAccuracy > 0,
              origin.horizontalAccuracy <= Self.gpsSeedMaxAccuracy,
              let gpsPos = surveyPosition(of: fix) else { return phonePosition }
        let sigma = CGFloat((fix.horizontalAccuracy * fix.horizontalAccuracy
                             + origin.horizontalAccuracy * origin.horizontalAccuracy)
                                .squareRoot())
        let d = hypot(gpsPos.x - phonePosition.x, gpsPos.y - phonePosition.y)
        let gate = max(Self.gpsSeedMinDistance, Self.gpsSeedSigmaGain * sigma)
        let adopt = d > gate
        debugLog.event(adopt ? "resume-gps-adopt" : "resume-gps-keep",
                       detail: String(format: "d %.1f m, sigma %.1f m, gate %.1f m",
                                      d, sigma, gate))
        return adopt ? gpsPos : phonePosition
    }

    /// A resumed survey with NO usable rotational reference between the old
    /// and new AR frames (no persisted north, no compass hardware, or the
    /// anchor watchdog expired). Joining the frames at an arbitrary rotation
    /// would feed the solver silently misaligned evidence — a confident,
    /// WRONG fix. Honesty over continuity, same policy as a frame break:
    /// restart the geometry, keep vitals/identity state.
    private func resumeWithoutReference(reason: String) {
        debugLog.event("resume-reset", detail: reason)
        frameBreak(distance: 0)
        // The old north calibration described the OLD frame — let the first
        // accurate heading calibrate the new one from scratch.
        northAngle = nil
        filteredNorthAngle = nil
        frameAnchor = nil
        pendingARPose = nil
        pendingARAltitude = nil
        pendingARHeading = nil
        pendingARHeadingAt = nil
        awaitingAnchor = false
        anchorDeadline = nil
        bestResumeCompass = nil
        bestResumeAccuracy = nil
        bestResumeCompassAt = nil
        resumeGPSFix = nil
        gpsWaitDeadline = nil
    }

    private func stopSensors() {
        poseTask?.cancel(); poseTask = nil
        solveTask?.cancel(); solveTask = nil
        scanner?.directSampleHandler = nil
        arSession?.pause(); arSession = nil
        pedometer.stopUpdates()
        motionManager.stopDeviceMotionUpdates()
        locationManager?.stopUpdatingLocation()
        locationManager?.stopUpdatingHeading()
        locationManager = nil
    }

    private func resetData() {
        evidenceGeneration &+= 1
        poseQuality = .none
        posePrecise = false
        preciseGoodSince = nil
        preciseBadSince = nil
        cameraObscured = false
        cameraBlockedSince = nil
        phonePosition = .zero
        phoneHeading = nil
        phoneHeadingAt = nil
        phoneHeadingCompass = nil
        trail = []
        estimates = [:]
        localizedIDs = []
        pendingBands = []
        northAngle = nil
        originGPS = nil
        latestGPS = nil
        peakOnTrail = [:]
        relocating = []
        samples = [:]; lastSamplePos = [:]; lastSampleAt = [:]
        lastSampleWeight = [:]; mismatchStreak = [:]
        firstSampleAt = [:]; signalShifted = []; signalShiftedAt = [:]
        dirty = []
        rssiEMA = [:]; peakEMA = [:]; trendLog = [:]
        poseValid = false
        lastPedometerDistance = 0
        compassRadians = nil
        lastCompass = nil
        filteredNorthAngle = nil
        poseHistory = []
        phoneAltitude = 0
        phonePitch = 0
        frameBrokeAt = nil
        trailIsStraight = false
        frameAnchor = nil
        awaitingAnchor = false
        pendingARPose = nil
        pendingARAltitude = nil
        pendingARHeading = nil
    }

    // MARK: ARKit pose (primary)

    private func startAR() {
        mode = .ar
        let session = ARSession()
        session.delegate = self       // errors only; pose is polled
        let config = ARWorldTrackingConfiguration()
        // .gravity: y is up, the x-z plane is horizontal, origin/heading are
        // wherever the survey started — a self-consistent local frame is all
        // the solver needs. (.gravityAndHeading would tie the frame to the
        // compass, which is exactly the jittery sensor we DON'T want inside
        // the geometry; north stays a display-only overlay.)
        config.worldAlignment = .gravity
        config.isLightEstimationEnabled = false
        session.run(config)
        arSession = session
        poseQuality = .arLimited      // until tracking reports normal
        updatePosePrecision()
    }

    /// 10 Hz poll instead of the 60 Hz frame delegate: survey geometry
    /// doesn't need frame-rate poses, and polling keeps every touch of
    /// engine state on the main actor with no delegate-queue gymnastics.
    private func pollARPose(publish: Bool = true) {
        guard mode == .ar, let frame = arSession?.currentFrame else { return }
        switch frame.camera.trackingState {
        case .normal:
            // While a resumed survey waits for its frame anchor the pose is
            // not yet usable — keep the operator on the "limited" banner.
            setPoseQuality(awaitingAnchor ? .arLimited : .arGood)
            poseValid = !awaitingAnchor
            cameraBlockedSince = nil
            if cameraObscured { cameraObscured = false }
        case .limited(let reason):
            // Keep using the pose — ARKit still outputs its best estimate —
            // but tell the operator the confidence dropped. Exception:
            // RELOCALIZING poses are exactly the ones about to snap into a
            // different frame, so sample intake pauses until it resolves
            // (the pose keeps being read below so the frame-jump detector
            // sees the snap when it comes).
            setPoseQuality(.arLimited)
            poseValid = reason != .relocalizing && !awaitingAnchor
            // Sustained "insufficient features" = covered camera in practice.
            // The 1 s dwell keeps a sweep past a dark corner or blank wall
            // from flashing the prompt; recovery clears it immediately.
            if reason == .insufficientFeatures {
                if let since = cameraBlockedSince {
                    if !cameraObscured, Date().timeIntervalSince(since) > 1.0 {
                        cameraObscured = true
                    }
                } else {
                    cameraBlockedSince = Date()
                }
            } else {
                cameraBlockedSince = nil
                if cameraObscured { cameraObscured = false }
            }
        case .notAvailable:
            setPoseQuality(.arLimited)
            poseValid = false
            cameraBlockedSince = nil
            if cameraObscured { cameraObscured = false }
            updatePosePrecision()
            return
        }
        updatePosePrecision()
        let t = frame.camera.transform
        // Map frame: x = AR world x, y = −(AR world z) — the horizontal
        // plane of the gravity-aligned session, "forward at start" up.
        var pos = CGPoint(x: CGFloat(t.columns.3.x), y: CGFloat(-t.columns.3.z))
        // Altitude feeds the solver's multi-floor level model (v1.3) as well
        // as the log. While a resume anchor is pending, the restored value
        // must survive (formResumeAnchor derives zOffset from it), so the
        // fresh frame's raw y is only STAGED below; once anchored, zOffset
        // maps it back into the old survey frame's altitude.
        let rawAltitude = CGFloat(t.columns.3.y)
        if !awaitingAnchor {
            phoneAltitude = (frameAnchor?.zOffset ?? 0) + rawAltitude
        }
        // The camera looks along its −z axis; project onto the map plane.
        let fx = CGFloat(-t.columns.2.x)
        let fy = CGFloat(t.columns.2.z)
        phonePitch = asin(max(-1, min(1, CGFloat(-t.columns.2.y))))
        // Device azimuth from TWO complementary axes. Camera-forward alone is
        // degenerate exactly in the pose an operator reads the map in — flat,
        // camera at the ground — so the heading froze there and heading-up
        // had nothing truthful to rotate by. The device's LONG axis (top edge
        // in portrait) is horizontal precisely then; blend toward it as the
        // camera pitches down. With roll ≈ 0 both axes share an azimuth, so
        // the crossfade is seamless; the long axis' sign is latched once from
        // agreement with camera-forward at moderate tilt rather than trusted
        // from the documented camera-space convention.
        var ux = CGFloat(-t.columns.0.x)
        var uy = CGFloat(t.columns.0.z)
        let f2 = fx * fx + fy * fy
        let u2 = ux * ux + uy * uy
        if topAxisSign == 0, f2 > 0.2, u2 > 0.2 {
            let dot = fx * ux + fy * uy
            if abs(dot) > 0.3 * sqrt(f2 * u2) { topAxisSign = dot > 0 ? 1 : -1 }
        }
        if topAxisSign < 0 { ux = -ux; uy = -uy }
        // 0 below ~52° camera-down, 1 above ~72°: only a genuinely flat-ish
        // phone trusts the long axis, so a landscape grip (where the two
        // azimuths legitimately differ) can never skew the blend.
        let down = -phonePitch
        let w = max(0, min(1, (down - 0.9) / 0.35))
        var rawHeading: CGFloat?
        if w > 0, u2 > 0.001 {
            var bx = w * ux / sqrt(u2)
            var by = w * uy / sqrt(u2)
            if f2 > 0.001 {
                bx += (1 - w) * fx / sqrt(f2)
                by += (1 - w) * fy / sqrt(f2)
            }
            rawHeading = bx * bx + by * by > 0.01 ? atan2(by, bx) : nil
        } else {
            rawHeading = f2 > 0.05 ? atan2(fy, fx) : nil
        }

        if awaitingAnchor {
            // Resumed survey in a fresh AR frame: hold the published position
            // and heading at their restored values and only STAGE the raw
            // pose — the compass callback derives the frame anchor from it.
            pendingARPose = pos
            pendingARAltitude = rawAltitude
            if let rawHeading {
                pendingARHeading = rawHeading
                pendingARHeadingAt = Date()
            }
            // No compass hardware, or no persisted north to compare it to:
            // there is NO rotational reference between the frames. Anchoring
            // anyway would join old and new evidence at an arbitrary rotation
            // and hand the solver a confident, wrong fix — restart geometry
            // instead (honesty over continuity, like a frame break).
            if !CLLocationManager.headingAvailable() || northAngle == nil {
                resumeWithoutReference(
                    reason: northAngle == nil ? "no-old-north" : "no-compass")
                return
            }
            // Watchdog: the compass exists but no fix has cleared the
            // accuracy gate (steel/rebar). Anchor from the best degraded
            // bearing seen, or restart geometry — never stay gated forever.
            if let deadline = anchorDeadline, Date() >= deadline {
                let anchored = bestResumeCompass.map {
                    formResumeAnchor(compass: $0, detail: "coarse-compass")
                } ?? false
                if !anchored { resumeWithoutReference(reason: "anchor-timeout") }
            }
            return
        }
        if let anchor = frameAnchor {
            pos = CGPoint(
                x: anchor.offset.x + pos.x * cos(anchor.rotation) - pos.y * sin(anchor.rotation),
                y: anchor.offset.y + pos.x * sin(anchor.rotation) + pos.y * cos(anchor.rotation))
            if publish, let rawHeading {
                phoneHeading = rawHeading + anchor.rotation
                // Trust the heading for calibration only while tracking is
                // fully normal — a fast in-place turn (excessiveMotion) or a
                // relocalization can lag yaw while staying "fresh".
                if poseQuality == .arGood { phoneHeadingAt = Date() }
            }
        } else if publish, let rawHeading {
            phoneHeading = rawHeading
            if poseQuality == .arGood { phoneHeadingAt = Date() }
        }
        updatePosition(pos, publish: publish)
    }

    // MARK: Pedometer fallback

    private func startPedometer() {
        // There is no AR frame to poll in this mode. This also stops the
        // existing 10 Hz poller when an AR-session failure triggers fallback.
        poseTask?.cancel()
        poseTask = nil
        mode = .pedometer
        // No camera in this mode — a stale covered-camera prompt would be
        // telling the operator to fix a sensor that is no longer in use.
        cameraObscured = false
        cameraBlockedSince = nil
        // A resumed survey needs no AR frame anchor in this mode: pedometer
        // steps are rotated through the preserved northAngle and continue
        // from the restored phonePosition — absolute in the old frame by
        // construction (the same continuity the mid-survey AR→PDR fall-back
        // relies on).
        awaitingAnchor = false
        anchorDeadline = nil
        frameAnchor = nil
        resumeGPSFix = nil
        gpsWaitDeadline = nil
        guard CMPedometer.isDistanceAvailable() else {
            poseQuality = .none
            updatePosePrecision()
            return
        }
        poseQuality = .pedometer
        poseValid = true
        updatePosePrecision()

        // Frame continuity: the AR survey frame's axes are arbitrary
        // ("forward at start"), while compass headings are north-referenced.
        // If AR already ran and learned where north lies in ITS frame
        // (northAngle, kept live for the north arrow), pedometer steps are
        // rotated into that same frame — otherwise a mid-survey fallback
        // would march the trail off at an arbitrary angle to everything
        // already recorded. A pedometer-only survey defaults to +y = north.
        if northAngle == nil { northAngle = .pi / 2 }

        // Fused compass heading for the step direction. The magnetometer near
        // rebar is exactly why this is the FALLBACK, not the primary.
        if motionManager.isDeviceMotionAvailable {
            motionManager.deviceMotionUpdateInterval = 0.2
            motionManager.startDeviceMotionUpdates(using: .xMagneticNorthZVertical,
                                                   to: .main) { [weak self] motion, _ in
                guard let self, let motion else { return }
                // Yaw is CCW about up from magnetic north; compass-style
                // heading (CW from north) is its negation.
                let heading = CGFloat(-motion.attitude.yaw)
                self.compassRadians = heading
                // Walking at compass heading h = the map direction h CW from
                // wherever north points in the survey frame.
                self.phoneHeading = (self.northAngle ?? .pi / 2) - heading
                self.phonePitch = CGFloat(motion.attitude.pitch)
            }
        }

        pedometer.startUpdates(from: Date()) { [weak self] data, error in
            guard let data, error == nil else { return }
            let distance = data.distance?.doubleValue ?? 0
            Task { @MainActor [weak self] in
                guard let self, self.phase == .running, self.mode == .pedometer else { return }
                let step = CGFloat(distance - self.lastPedometerDistance)
                self.lastPedometerDistance = distance
                guard step > 0, let heading = self.compassRadians else { return }
                let theta = (self.northAngle ?? .pi / 2) - heading
                let next = CGPoint(x: self.phonePosition.x + step * cos(theta),
                                   y: self.phonePosition.y + step * sin(theta))
                self.updatePosition(next)
            }
        }
    }

    // MARK: Common pose plumbing

    private var poseQualityTag: String {
        switch poseQuality {
        case .arGood: return "ar"
        case .arLimited: return "ar-limited"
        case .pedometer: return "pdr"
        case .none: return "none"
        }
    }

    // @Published fires objectWillChange on every assignment, changed or not —
    // and pollARPose runs per received packet (ingest freshens the pose), not
    // just at 10 Hz. Publish only real transitions.
    private func setPoseQuality(_ quality: PoseQuality) {
        if poseQuality != quality { poseQuality = quality }
    }

    // Re-derives `posePrecise` from the current pose quality. Runs on every
    // AR poll (and on pose-source changes), publishes only on real flips.
    private func updatePosePrecision() {
        let now = Date()
        let precise: Bool
        switch poseQuality {
        case .arGood:
            preciseBadSince = nil
            let since = preciseGoodSince ?? now
            preciseGoodSince = since
            precise = posePrecise
                || now.timeIntervalSince(since) >= Self.posePreciseDwell
        case .arLimited:
            preciseGoodSince = nil
            if posePrecise {
                let since = preciseBadSince ?? now
                preciseBadSince = since
                precise = now.timeIntervalSince(since) < Self.posePreciseGrace
            } else {
                preciseBadSince = nil
                precise = false
            }
        case .pedometer:
            preciseGoodSince = nil
            preciseBadSince = nil
            precise = true
        case .none:
            preciseGoodSince = nil
            preciseBadSince = nil
            precise = false
        }
        if posePrecise != precise { posePrecise = precise }
    }

    private func updatePosition(_ pos: CGPoint, publish: Bool = true) {
        let now = Date().timeIntervalSinceReferenceDate
        // A physically impossible hop between consecutive poses is ARKit
        // RELOCALIZING into a different coordinate frame — everything
        // recorded before the snap no longer shares axes with what comes
        // after, and mixing the two would place bands with meters of silent
        // bias. Honesty over continuity: reset the band evidence.
        if let last = poseHistory.last, now - last.t < 0.5 {
            let d = hypot(pos.x - last.pos.x, pos.y - last.pos.y)
            if d > 2, d / CGFloat(now - last.t) > 8 {   // > 8 m/s: nobody walks that
                frameBreak(distance: d)
            }
        }
        poseHistory.append((now, pos))
        if poseHistory.count > 64 { poseHistory.removeFirst(poseHistory.count - 64) }
        // Per-packet freshening (publish=false) keeps the pose ring and log
        // current without spamming objectWillChange at packet rate — the
        // published position advances from the 10 Hz poll, which is also the
        // cadence the map's display interpolation expects.
        if publish, phonePosition != pos { phonePosition = pos }
        // Log the pose from the 10 Hz poll only. The per-packet freshening
        // (publish=false) used to add one pose row per received packet —
        // ≈ 50/s in a five-band ENGAGED SOS — which reached the recording's
        // hard cap in ≈ 38 min and silently ended it. The rssi row already
        // carries the x/y the sampler paired that packet with.
        if publish {
            debugLog.pose(x: pos.x, y: pos.y, z: phoneAltitude, heading: phoneHeading,
                          pitch: phonePitch, quality: poseQualityTag)
        }
        if let last = trail.last {
            if hypot(pos.x - last.x, pos.y - last.y) >= Self.trailSpacing {
                trail.append(pos)
                if trail.count > 3000 {
                    // Decimate the oldest half; shape survives, memory doesn't grow.
                    let head = stride(from: 0, to: 1500, by: 2).map { trail[$0] }
                    trail = head + trail[1500...]
                }
            }
        } else {
            trail.append(pos)
        }
    }

    /// ARKit relocalized into a different frame mid-survey. Old samples, the
    /// trail, and the peak markers all carry coordinates that no longer mean
    /// anything — clear them so the solver restarts from consistent evidence.
    /// (Identity/vitals state is untouched; only survey geometry resets.)
    private func frameBreak(distance: CGFloat) {
        debugLog.event("frame-jump", detail: String(format: "%.1f m", distance))
        evidenceGeneration &+= 1
        samples = [:]; lastSamplePos = [:]; lastSampleAt = [:]
        lastSampleWeight = [:]; mismatchStreak = [:]
        firstSampleAt = [:]; signalShifted = []; signalShiftedAt = [:]
        estimates = [:]; localizedIDs = []; relocating = []; pendingBands = []
        peakEMA = [:]; peakOnTrail = [:]
        dirty = []
        trail = []
        poseHistory = []
        frameBrokeAt = Date()
        // The pose just teleported — whatever trust the "You" marker had is
        // void until tracking proves itself again.
        posePrecise = false
        preciseGoodSince = nil
        preciseBadSince = nil
    }

    /// Phone position at a packet's ARRIVAL time, interpolated from the pose
    /// history (clamped to its ends). Pairing packets with the freshest poll
    /// instead (v4.0–v4.3) misplaced samples by up to the poll gap.
    private func position(at stamp: Date) -> CGPoint {
        guard let last = poseHistory.last else { return phonePosition }
        let t = stamp.timeIntervalSinceReferenceDate
        if t >= last.t { return last.pos }
        var previous = poseHistory[0]
        if t <= previous.t { return previous.pos }
        for entry in poseHistory {
            if entry.t >= t {
                let dt = entry.t - previous.t
                guard dt > 0 else { return entry.pos }
                let f = CGFloat((t - previous.t) / dt)
                return CGPoint(x: previous.pos.x + f * (entry.pos.x - previous.pos.x),
                               y: previous.pos.y + f * (entry.pos.y - previous.pos.y))
            }
            previous = entry
        }
        return last.pos
    }

    // MARK: Location (north + geo origin + resume seed — never victim geometry)

    // Site-scale equirectangular geo<->survey conversion (fine below ~1 km;
    // the one shared constant is within 0.2 % of the true per-degree scale).
    private static let metersPerDegree = 111_132.0

    /// Survey-frame position of a GPS fix, from the geo origin stamp and the
    /// persisted north calibration. Bearing B maps to survey angle
    /// (northAngle − B): north (B=0) lies at northAngle, east at
    /// northAngle − π/2 — the same convention as the map grid.
    private func surveyPosition(of fix: CLLocation) -> CGPoint? {
        guard let origin = originGPS, let north = northAngle else { return nil }
        let east = (fix.coordinate.longitude - origin.coordinate.longitude)
            * Self.metersPerDegree * cos(origin.coordinate.latitude * .pi / 180)
        let northM = (fix.coordinate.latitude - origin.coordinate.latitude)
            * Self.metersPerDegree
        return CGPoint(
            x: CGFloat(east) * sin(north) + CGFloat(northM) * cos(north),
            y: -CGFloat(east) * cos(north) + CGFloat(northM) * sin(north))
    }

    /// The GPS coordinate of the survey ORIGIN, derived from a fix taken at
    /// the phone's current survey position — the origin stamp must describe
    /// (0,0), not wherever the operator happened to be walking when the most
    /// accurate fix of the session arrived.
    private func originCoordinate(from fix: CLLocation, phoneAt pos: CGPoint,
                                  north: CGFloat) -> CLLocationCoordinate2D {
        let east = Double(pos.x * sin(north) - pos.y * cos(north))
        let northM = Double(pos.x * cos(north) + pos.y * sin(north))
        return CLLocationCoordinate2D(
            latitude: fix.coordinate.latitude - northM / Self.metersPerDegree,
            longitude: fix.coordinate.longitude
                - east / (Self.metersPerDegree
                          * cos(fix.coordinate.latitude * .pi / 180)))
    }

    private func startLocation() {
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.headingFilter = kCLHeadingFilterNone
        // The map's phone glyph represents the direction of the top edge of a
        // portrait-held iPhone, which is also Core Location's compass frame.
        manager.headingOrientation = .portrait
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            manager.startUpdatingHeading()
        }
        locationManager = manager
    }

    private func blendAngle(from current: CGFloat, to target: CGFloat,
                            amount: CGFloat) -> CGFloat {
        let delta = atan2(sin(target - current), cos(target - current))
        return atan2(sin(current + delta * amount), cos(current + delta * amount))
    }

    // MARK: Sample intake

    private func ingest(bandID: String, rssi: Int, at stamp: Date) {
        guard phase == .running, rssi != 127 else { return }
        // Freshen the pose before pairing: the 10 Hz poll can be ~100 ms
        // stale, and ARKit's currentFrame is free to read. publish=false —
        // re-publishing @Published pose state per packet re-evaluated every
        // observing view body at packet rate (40–70/s in a multi-band SOS)
        // for values the 60 Hz canvas reads directly anyway.
        if mode == .ar { pollARPose(publish: false) }
        let latencyMs = Int(Date().timeIntervalSince(stamp) * 1000)
        guard poseValid else {
            debugLog.packet(band: bandID, rssi: rssi,
                            x: phonePosition.x, y: phonePosition.y, z: phoneAltitude,
                            action: "no-pose", latencyMs: latencyMs)
            return
        }
        let now = Date()
        let pos = position(at: stamp)

        // Live smoothing for the peak marker and the warmer/colder trend —
        // updated on EVERY packet (unlike the solver buffer) so the trend
        // reacts within a second.
        let ema = (rssiEMA[bandID] ?? CGFloat(rssi)) * 0.75 + CGFloat(rssi) * 0.25
        rssiEMA[bandID] = ema
        if ema > (peakEMA[bandID] ?? -1000) {
            peakEMA[bandID] = ema
            peakOnTrail[bandID] = pos
        }
        // In place via the subscript's modify accessor — the read-modify-store
        // pattern copied the whole buffer on every packet (CoW churn).
        trendLog[bandID, default: []].append((now, ema))
        while let first = trendLog[bandID]?.first,
              now.timeIntervalSince(first.at) > 12 {
            trendLog[bandID]?.removeFirst()
        }

        // Solver buffer: spatially thinned. Moved → append a new sample;
        // stationary → merge into the newest one (see minSampleSpacing note).
        let movedEnough = lastSamplePos[bandID].map {
            hypot(pos.x - $0.x, pos.y - $0.y) >= Self.minSampleSpacing
        } ?? true
        let waitedEnough = lastSampleAt[bandID].map {
            now.timeIntervalSince($0) >= Self.maxSampleGap
        } ?? true

        if movedEnough {
            debugLog.packet(band: bandID, rssi: rssi, x: pos.x, y: pos.y, z: phoneAltitude,
                            action: "append", latencyMs: latencyMs)
            if firstSampleAt[bandID] == nil { firstSampleAt[bandID] = now }
            lastSamplePos[bandID] = pos
            lastSampleAt[bandID] = now
            lastSampleWeight[bandID] = 1
            // Mutated in place: `var buf = samples[id]` + append copied the
            // whole buffer (up to 1 200 samples) on every append and merge,
            // because the dictionary still held its own reference.
            // The altitude rides along since v1.3 — the solver's multi-floor
            // level model needs to know which storey each vantage was on.
            samples[bandID, default: []].append(
                LocatorSample(x: pos.x, y: pos.y, z: phoneAltitude, rssi: CGFloat(rssi)))
            if let buf = samples[bandID], buf.count > 1200 {
                // Halve the density of the oldest stretch — early-walk geometry
                // stays represented without unbounded growth.
                let head = stride(from: 0, to: 800, by: 2).map { buf[$0] }
                samples[bandID] = head + buf[800...]
            }
            dirty.insert(bandID)
        } else if waitedEnough, let last = samples[bandID]?.last {
            // Capped running mean: converges to the local average but stays
            // responsive if the signal genuinely changes (band moving).
            debugLog.packet(band: bandID, rssi: rssi, x: pos.x, y: pos.y, z: phoneAltitude,
                            action: "merge", latencyMs: latencyMs)
            lastSampleAt[bandID] = now
            let w = min(Self.stationaryMergeCap, lastSampleWeight[bandID] ?? 1)
            let lastIndex = samples[bandID]!.count - 1
            samples[bandID]![lastIndex] =
                LocatorSample(x: last.x, y: last.y, z: last.z,
                              rssi: (last.rssi * w + CGFloat(rssi)) / (w + 1))
            lastSampleWeight[bandID] = w + 1
            dirty.insert(bandID)
        } else {
            debugLog.packet(band: bandID, rssi: rssi, x: pos.x, y: pos.y, z: phoneAltitude,
                            action: "hold", latencyMs: latencyMs)
        }
    }

    /// Warmer/colder trend for one band: EMA now minus EMA ~5 s ago, in dB.
    /// Positive = walking toward it. Nil when the band is quiet.
    func rssiTrend(for bandID: String) -> (bars: Int, deltaDb: CGFloat)? {
        guard let log = trendLog[bandID], let last = log.last,
              Date().timeIntervalSince(last.at) < 4 else { return nil }
        let reference = log.first { last.at.timeIntervalSince($0.at) <= 5.5 } ?? log[0]
        return (SignalScale.bars(rssi: Int(last.ema)), last.ema - reference.ema)
    }

    // MARK: Solving

    private func solvePass() async {
        guard !solving else { return }
        solving = true
        defer { solving = false }
        let generation = evidenceGeneration

        // Snapshot value copies for the detached solver.
        let work = dirty.compactMap { id -> (String, [LocatorSample])? in
            guard let buf = samples[id], buf.count >= BandLocator.minSamples else { return nil }
            return (id, buf)
        }
        dirty.removeAll()

        if !work.isEmpty {
            let solved = await Task.detached(priority: .utility) {
                work.compactMap { BandLocator.solve(id: $0.0, samples: $0.1) }
            }.value
            // The evidence was replaced while the solver ran (frame break,
            // resume reset, clear): these fixes describe coordinates that no
            // longer exist. Writing them back would draw, latch and persist
            // old-frame positions on the new-frame map — the exact thing the
            // reset exists to prevent.
            guard generation == evidenceGeneration else { return }
            // Movement handling, two stages. The residual flag alone is only
            // a SCREEN: the operator's own body shadows the link by 10–20 dB,
            // so "recent samples disagree with the fit" happens on perfectly
            // ordinary walks. (v4.1 dropped history straight off the flag —
            // that fired on shadowing and made tracking WORSE, not better.)
            // A flagged band must now also fail a POSITION-space check: solve
            // the newest samples alone, and only if that recent-only fix
            // lands clearly outside the full fix did the band actually move.
            var suspects: [(id: String, full: BandLocationEstimate, recent: [LocatorSample])] = []
            for estimate in solved {
                debugLog.solve(estimate)
                estimates[estimate.id] = smoothed(from: estimates[estimate.id], to: estimate)
                if relocating.contains(estimate.id) { relocating.remove(estimate.id) }
                // Evidence-age gate: see moveDetectMinAge.
                let matured = firstSampleAt[estimate.id].map {
                    Date().timeIntervalSince($0) >= Self.moveDetectMinAge
                } ?? false
                if estimate.recentMismatch && matured {
                    let streak = (mismatchStreak[estimate.id] ?? 0) + 1
                    mismatchStreak[estimate.id] = streak
                    if streak >= 2, let buf = samples[estimate.id] {
                        suspects.append((estimate.id, estimate,
                                         Array(buf.suffix(Self.confirmWindow))))
                    }
                } else {
                    mismatchStreak[estimate.id] = 0
                }
            }

            if !suspects.isEmpty {
                let checks = suspects
                let recentFixes = await Task.detached(priority: .utility) {
                    checks.map { BandLocator.solve(id: $0.id, samples: $0.recent) }
                }.value
                guard generation == evidenceGeneration else { return }
                for (suspect, recentFix) in zip(suspects, recentFixes) {
                    if let r = recentFix {
                        let d = hypot(r.position.x - suspect.full.position.x,
                                      r.position.y - suspect.full.position.y)
                        // Gate on the FULL fix's σ only. The old form added
                        // σ_recent too — but a quiet band's recent window is
                        // exactly when σ_recent balloons (15 m on the 1536
                        // moved band → a 37 m jump required), so the noisier
                        // the band, the more unreachable relocation got.
                        if d > max(3, 1.5 * suspect.full.sigmaMajor + 3) {
                            // Confirmed move: adopt the recent-only fix (no
                            // ellipse gap for the operator) and drop the
                            // stale history so future solves agree with it.
                            // Revoke the old confidence latch first: the recent
                            // window may be too sparse/ambiguous to qualify,
                            // in which case the person belongs in Not Localized
                            // until fresh evidence passes the gate again.
                            localizedIDs.remove(suspect.id)
                            estimates[suspect.id] = r
                            if let buf = samples[suspect.id] {
                                samples[suspect.id] = Array(buf.suffix(Self.confirmWindow))
                            }
                            mismatchStreak[suspect.id] = 0
                            signalShifted.remove(suspect.id)
                            signalShiftedAt[suspect.id] = nil
                            // The loudest-here marker points at the old spot;
                            // let it re-learn from the live signal.
                            peakEMA[suspect.id] = nil
                            peakOnTrail[suspect.id] = nil
                            debugLog.event("moved-confirmed", band: suspect.id,
                                           detail: String(format: "%.1f m", d))
                        } else if (mismatchStreak[suspect.id] ?? 0) >= Self.signalShiftHintStreak {
                            // Sustained disagreement, but the recent-only fix
                            // lands where the full fit already is. This is
                            // the "moved and the flexible fit silently
                            // absorbed it" signature (the 1536 move test) —
                            // or heavy shadowing. Position-space can't tell
                            // them apart, so don't touch the data; tell the
                            // operator to re-walk and verify.
                            signalShifted.insert(suspect.id)
                            signalShiftedAt[suspect.id] = Date()
                            mismatchStreak[suspect.id] = 0
                            debugLog.event("signal-shifted", band: suspect.id,
                                           detail: String(format: "%.1f m", d))
                        } else {
                            // Recent data agrees and the streak is young —
                            // likely shadowing/fading. Keep the streak (a
                            // real shift keeps flagging and reaches the hint;
                            // a fade clears on the next quiet solve).
                            debugLog.event("mismatch-static", band: suspect.id,
                                           detail: String(format: "%.1f m", d))
                        }
                    } else if (mismatchStreak[suspect.id] ?? 0) >= 5 {
                        // Sustained mismatch AND the recent window can't
                        // produce a fix at all: the old position is stale and
                        // nothing better exists yet — drop it honestly and
                        // ask the operator to walk the area.
                        mismatchStreak[suspect.id] = 0
                        relocating.insert(suspect.id)
                        signalShifted.remove(suspect.id)
                        signalShiftedAt[suspect.id] = nil
                        estimates[suspect.id] = nil
                        if let buf = samples[suspect.id] {
                            samples[suspect.id] = Array(buf.suffix(BandLocator.recentWindow))
                        }
                        lastSampleWeight[suspect.id] = 1
                        peakEMA[suspect.id] = nil
                        peakOnTrail[suspect.id] = nil
                        dirty.insert(suspect.id)
                        debugLog.event("relocate", band: suspect.id)
                    }
                }
            }
        }

        // Verify-hints age out on their own — they describe a moment, not a
        // state, and the streak machinery re-raises them if it persists.
        if !signalShifted.isEmpty {
            let cutoff = Date().addingTimeInterval(-Self.signalShiftedTTL)
            for id in signalShifted where (signalShiftedAt[id] ?? .distantPast) < cutoff {
                signalShifted.remove(id)
                signalShiftedAt[id] = nil
            }
        }

        // Mesh-assisted placement: bands with no direct fix but with BNDN
        // links to ≥2 confidently located bands get a rough trilaterated
        // position (big honest ellipse, dashed on the map). A later direct
        // fix always replaces it.
        if let scanner {
            var neighbours: [String: [(anchor: String, position: CGPoint, distance: CGFloat)]] = [:]
            // The scanner deliberately never deletes mesh edges (stale links
            // stay on the topology map, greyed out) — but METRIC placement
            // must not keep trusting a link that stopped being heard: a
            // long-dead edge would keep placing/moving a band with its frozen
            // RSSI. Twice the map's staleness threshold tolerates brief
            // quiet spells without following ghosts.
            let edgeCutoff = Date().addingTimeInterval(-BLEScanner.meshEdgeStaleAfter * 2)
            for edge in scanner.meshEdges {
                guard edge.lastSeen > edgeCutoff else { continue }
                guard edge.from != BLEScanner.phoneNodeID, edge.to != BLEScanner.phoneNodeID
                else { continue }
                for (target, anchor) in [(edge.from, edge.to), (edge.to, edge.from)] {
                    guard estimates[target]?.viaMesh != false,
                          let a = estimates[anchor], !a.viaMesh, a.sigmaMajor < 8
                    else { continue }
                    neighbours[target, default: []].append(
                        (anchor, a.position, BandLocator.meshLinkDistance(rssi: edge.rssi)))
                }
            }
            for (id, links) in neighbours {
                // Mesh edges are DIRECTED (A>B and B>A are two edges), so a
                // neighbour that both reports and is reported used to yield
                // two anchors at the same position — enough to pass the ≥ 2
                // check on its own and to hide a two-anchor mirror pair from
                // isAmbiguous. One anchor per neighbour: the stronger link.
                var byAnchor: [String: (position: CGPoint, distance: CGFloat)] = [:]
                for link in links
                where byAnchor[link.anchor].map({ link.distance < $0.distance }) ?? true {
                    byAnchor[link.anchor] = (link.position, link.distance)
                }
                let anchors = byAnchor.keys.sorted().map { byAnchor[$0]! }
                guard anchors.count >= 2 else { continue }
                if let est = BandLocator.trilaterate(id: id, anchors: anchors) {
                    estimates[id] = est
                    debugLog.solve(est)
                }
            }
        }

        // Promote only high-confidence DIRECT fixes. Mesh trilateration and
        // weak/ambiguous early solves remain under "Not Localized". Once a
        // person qualifies, keep them placed through later radio silence;
        // only deleting the estimate (movement reset / frame break) revokes it.
        var promoted = localizedIDs
        for estimate in estimates.values where isReliablyLocalized(estimate) {
            promoted.insert(estimate.id)
        }
        promoted = Set(promoted.filter { estimates[$0] != nil })
        // Equality-guarded @Published writes (here, pendingBands and
        // trailIsStraight below): each unconditional assignment re-ran
        // ContentView's body and re-inited the map view struct every 1.5 s
        // even when nothing had changed.
        if promoted != localizedIDs { localizedIDs = promoted }

        // Bands heard directly this survey but not yet reliably localized.
        let pending = samples.keys
            .filter { !localizedIDs.contains($0) }
            .sorted()
        if pending != pendingBands { pendingBands = pending }

        // Straightness of the walked trail (eigen ratio of its position
        // covariance): a nearly 1-D walk carries almost no cross-track
        // information — the geometry that breeds mirror ambiguity. Feeds a
        // proactive "add a perpendicular leg" hint BEFORE ambiguity strikes.
        let straightNow: Bool = {
            guard trail.count >= 12 else { return false }
            let n = CGFloat(trail.count)
            var mx: CGFloat = 0, my: CGFloat = 0
            for p in trail { mx += p.x; my += p.y }
            mx /= n; my /= n
            var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
            for p in trail {
                sxx += (p.x - mx) * (p.x - mx)
                syy += (p.y - my) * (p.y - my)
                sxy += (p.x - mx) * (p.y - my)
            }
            sxx /= n; syy /= n; sxy /= n
            let tr = sxx + syy
            guard tr > 4 else { return false }   // < ~2 m spread: too early to nag
            let disc = sqrt(max(0, tr * tr / 4 - (sxx * syy - sxy * sxy)))
            let minor = max(0, tr / 2 - disc)
            return minor / max(tr / 2 + disc, 0.001) < 0.02   // σ ratio ≲ 1:7
        }()
        if straightNow != trailIsStraight { trailIsStraight = straightNow }

        // Periodic session autosave (~every 15 s of survey): backgrounding
        // and terminate also save, but a crash must lose at most seconds.
        solvesSinceSave += 1
        if solvesSinceSave >= 10 {
            solvesSinceSave = 0
            saveSession()
        }
    }

    // MARK: Session persistence

    // Referenced inside the save queue's Sendable closures — must not
    // inherit the class's MainActor isolation (Swift 6 error otherwise).
    private nonisolated static let sessionFile = "survey.json"

    // SurveySnapshot (the Codable mirror of a resumable survey) lives at
    // FILE scope after the class and is explicitly `nonisolated` — the save
    // queue below encodes/decodes it off the main actor by design, and the
    // project's default-MainActor isolation would otherwise hand its
    // synthesized Codable conformance to the main actor.

    /// Single definition of "there is a survey worth keeping" — start()'s
    /// resume check and the save guard must never disagree, or a survey that
    /// saves won't resume (or vice versa).
    private var hasEvidence: Bool {
        !samples.isEmpty || !estimates.isEmpty || debugLog.hasData
    }

    // Encoding a full mid-survey snapshot (up to 1200 samples × N bands plus
    // the trail) can exceed a 16 ms frame budget, so the periodic autosave
    // hands encode+write to a serial utility queue instead of stalling the
    // 60 Hz map. Lifecycle saves block on the SAME queue (ordered behind any
    // pending write, done before the process can die).
    private static let saveQueue = DispatchQueue(label: "soteria.survey.save",
                                                 qos: .utility)

    private func saveSession(synchronous: Bool = false) {
        guard phase != .idle, hasEvidence else {
            // A snapshot we could not read is still intact on disk — the
            // scanner's bands.json has the same guard; survey.json used to
            // be deleted here by the first background save after a failed
            // restore.
            if !restoreUnreadable {
                Self.saveQueue.sync { SessionStore.remove(Self.sessionFile) }
            }
            return
        }
        let snapshot = SurveySnapshot(
            phonePosition: phonePosition,
            phoneAltitude: phoneAltitude,
            northAngle: northAngle,
            originGPS: originGPS.map {
                SurveySnapshot.GPSFix(lat: $0.coordinate.latitude,
                                      lon: $0.coordinate.longitude,
                                      hAcc: $0.horizontalAccuracy,
                                      at: $0.timestamp)
            },
            trail: trail,
            samples: samples,
            estimates: estimates,
            localizedIDs: Array(localizedIDs),
            peakOnTrail: peakOnTrail,
            peakEMA: peakEMA,
            lastSamplePos: lastSamplePos,
            firstSampleAt: firstSampleAt
        )
        if synchronous {
            Self.saveQueue.sync { SessionStore.save(snapshot, to: Self.sessionFile) }
        } else {
            Self.saveQueue.async { SessionStore.save(snapshot, to: Self.sessionFile) }
        }
    }

    private func restoreSession() {
        // Reattach the JSONL recording FIRST — even when the geometry
        // snapshot is missing or unreadable (crash before the first autosave,
        // a Codable shape change), an intact recording must never be
        // truncated by the next start()'s begin().
        restoreSnapshot(logRestored: debugLog.restore())
    }

    /// The geometry half of restoreSession(); also the retry path from
    /// start() for a snapshot that was unreadable at launch (the recording
    /// is then already attached, so it is not restored again).
    private func restoreSnapshot(logRestored: Bool) {
        let s: SurveySnapshot
        switch SessionStore.loadResult(SurveySnapshot.self, from: Self.sessionFile) {
        case .value(let loaded):
            s = loaded
            restoreUnreadable = false
        case .unreadable:
            // Exists but can't be read yet: keep it (see saveSession) and
            // retry on the next start() with nothing live.
            restoreUnreadable = true
            if logRestored, phase == .idle { phase = .ended }
            return
        case .undecodable:
            // Readable but not our shape (corruption, an incompatible build):
            // set it aside rather than silently deleting it.
            SessionStore.setAside(Self.sessionFile)
            restoreUnreadable = false
            if logRestored, phase == .idle { phase = .ended }
            return
        case .missing:
            // Recording without geometry: wake FROZEN so start() takes the
            // resume branch and APPENDS to the log instead of truncating it
            // (prepareResume sees no spatial evidence and skips the anchor).
            restoreUnreadable = false
            if logRestored, phase == .idle { phase = .ended }
            return
        }
        phonePosition = s.phonePosition
        phoneAltitude = s.phoneAltitude ?? 0
        northAngle = s.northAngle
        filteredNorthAngle = s.northAngle
        originGPS = s.originGPS.map {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: $0.lat,
                                                          longitude: $0.lon),
                       altitude: 0,
                       horizontalAccuracy: $0.hAcc,
                       verticalAccuracy: -1,
                       timestamp: $0.at)
        }
        trail = s.trail
        samples = s.samples
        estimates = s.estimates
        localizedIDs = Set(s.localizedIDs)
        peakOnTrail = s.peakOnTrail
        peakEMA = s.peakEMA
        lastSamplePos = s.lastSamplePos
        firstSampleAt = s.firstSampleAt
        pendingBands = samples.keys.filter { !localizedIDs.contains($0) }.sorted()
        dirty = Set(samples.keys)
        // Restored surveys wake FROZEN — sensors stay off until the operator
        // next enters the map, whose start() call resumes (and re-anchors).
        phase = .ended
    }

    /// Blend a fresh direct solve into the displayed estimate. Mesh-placed or
    /// far-jumping fixes snap instead (relocation must not lag).
    private func smoothed(from old: BandLocationEstimate?,
                          to new: BandLocationEstimate) -> BandLocationEstimate {
        guard let old, !old.viaMesh else { return new }
        var new = new
        // Mirror-lobe continuity: with two near-equal lobes the solver's
        // dominant-lobe choice can still flip between solves (posterior mass
        // hovers around 50/50) — without hysteresis the marker would
        // teleport between the candidates. Stick with the lobe the operator
        // is already looking at; both stay drawn regardless, and a genuine
        // resolution (ambiguity clearing) ends the swapping by itself.
        if new.isAmbiguous, let twin = new.secondaryPosition {
            let dPrimary = hypot(new.position.x - old.position.x,
                                 new.position.y - old.position.y)
            let dTwin = hypot(twin.x - old.position.x, twin.y - old.position.y)
            if dTwin < dPrimary {
                new.secondaryPosition = new.position
                new.position = twin
            }
        }
        let dx = new.position.x - old.position.x
        let dy = new.position.y - old.position.y
        guard hypot(dx, dy) < Self.smoothingSnapDistance else { return new }
        let a = Self.estimateSmoothing
        var out = new
        out.position = CGPoint(x: old.position.x + a * dx, y: old.position.y + a * dy)
        out.sigmaMajor = old.sigmaMajor + a * (new.sigmaMajor - old.sigmaMajor)
        out.sigmaMinor = old.sigmaMinor + a * (new.sigmaMinor - old.sigmaMinor)
        // Ellipse orientation is π-periodic; step along the short way round.
        var dTheta = new.orientation - old.orientation
        while dTheta > .pi / 2 { dTheta -= .pi }
        while dTheta < -.pi / 2 { dTheta += .pi }
        out.orientation = old.orientation + a * dTheta
        return out
    }

    // MARK: Operator guidance

    /// One-line operator guidance. NOT RENDERED since v5.4.1 — the map's
    /// hint bubble was removed by request; the machinery feeding this
    /// (relocating, signalShifted, trailIsStraight, frameBrokeAt) stays
    /// live for the map visuals and logs, and this aggregation point is
    /// kept for whatever surface guidance moves to next.
    var statusHint: String? {
        if phase == .running && poseQuality == .none {
            return "No motion tracking available — allow camera or motion access in Settings."
        }
        if phase == .running, let broke = frameBrokeAt,
           Date().timeIntervalSince(broke) < 12 {
            return "Camera tracking jumped — band evidence was reset. Keep walking to re-locate."
        }
        if phase == .running && !relocating.isEmpty {
            return relocating.count == 1
                ? "A band's signal no longer matches its position — it may have moved. Walk its area to re-locate it."
                : "\(relocating.count) bands' signals no longer match their positions — they may have moved. Keep walking to re-locate them."
        }
        if phase == .running && !signalShifted.isEmpty {
            return signalShifted.count == 1
                ? "A band's recent signal doesn't match its estimate — it may have moved. Re-walk near it to verify."
                : "\(signalShifted.count) bands' recent signals don't match their estimates — re-walk near them to verify."
        }
        let ambiguous = estimates.values.filter { $0.isAmbiguous && !$0.viaMesh }
        if !ambiguous.isEmpty {
            return "Position ambiguous for \(ambiguous.count) band\(ambiguous.count == 1 ? "" : "s") — walk an L-shape or circle to resolve."
        }
        if phase == .running, trailIsStraight,
           !pendingBands.isEmpty
               || estimates.values.contains(where: { !$0.viaMesh && $0.sigmaMajor > 3 }) {
            return "Your path is nearly straight — add a perpendicular leg so positions can lock in."
        }
        if phase == .running && !pendingBands.isEmpty {
            return "Keep walking to locate \(pendingBands.count) more band\(pendingBands.count == 1 ? "" : "s")."
        }
        if phase == .running && estimates.isEmpty && samples.isEmpty {
            return "Walk the site — positions appear as bands are heard from different spots."
        }
        return nil
    }
}

// MARK: - ARSessionDelegate (errors/interruptions only — pose is polled)

extension SurveyEngine: ARSessionDelegate {
    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        // Camera denied, sensor unavailable, world tracking failed — fall
        // back to steps + compass rather than dying.
        Task { @MainActor [weak self] in
            guard let self, self.phase == .running, self.mode == .ar else { return }
            self.arSession?.pause()
            self.arSession = nil
            self.startPedometer()
        }
    }
}

// MARK: - CLLocationManagerDelegate (north + geo origin + resume seed)

extension SurveyEngine: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor [weak self] in
            guard let self, latest.horizontalAccuracy > 0 else { return }
            self.latestGPS = latest
            if self.awaitingAnchor {
                // Resumed survey: stage the best FRESH fix for the anchor's
                // GPS comparison. The age gate matters — Core Location
                // replays a cached fix on startUpdatingLocation, which can
                // describe wherever the phone last had reception, not here.
                guard self.mode == .ar,
                      latest.horizontalAccuracy <= Self.gpsSeedMaxAccuracy,
                      Date().timeIntervalSince(latest.timestamp)
                          < Self.gpsSeedMaxFixAge,
                      latest.horizontalAccuracy
                          < (self.resumeGPSFix?.horizontalAccuracy
                             ?? .greatestFiniteMagnitude)
                else { return }
                self.resumeGPSFix = latest
                // Both references may now exist — complete the anchor now
                // instead of waiting for the next accurate compass event.
                // …with a FRESH bearing only: the best-accuracy one may be
                // seconds old and describe a facing the operator has since
                // turned away from (the AR side refuses a stale staged
                // heading for the same reason). Otherwise the next accurate
                // heading event completes the anchor itself.
                if let compass = self.bestResumeCompass,
                   let acc = self.bestResumeAccuracy, acc < 35,
                   let at = self.bestResumeCompassAt,
                   Date().timeIntervalSince(at) < 1.5 {
                    self.formResumeAnchor(compass: compass, detail: "gps+compass")
                }
                return
            }
            // Keep the most ACCURATE origin stamp: the survey frame's (0,0)
            // approximate place on Earth, for the report and for the next
            // resume's GPS comparison. A fix taken mid-walk is shifted back
            // to the origin through the phone's survey position (needs the
            // north calibration); the shift's own error (~2 % AR drift)
            // inflates the stored accuracy so stamps stay comparable. With
            // no calibration yet, only near-origin fixes are honest —
            // inflated by the full offset instead.
            guard self.phase == .running else { return }
            let pos = self.phonePosition
            let offset = hypot(pos.x, pos.y)
            var coord = latest.coordinate
            var acc = latest.horizontalAccuracy
            if let north = self.northAngle, self.poseValid {
                coord = self.originCoordinate(from: latest, phoneAt: pos,
                                              north: north)
                acc += Double(offset) * 0.02
            } else if offset <= 10 {
                acc += Double(offset)
            } else {
                return
            }
            if acc < (self.originGPS?.horizontalAccuracy
                      ?? .greatestFiniteMagnitude) {
                self.originGPS = CLLocation(
                    coordinate: coord, altitude: 0, horizontalAccuracy: acc,
                    verticalAccuracy: -1, timestamp: latest.timestamp)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateHeading newHeading: CLHeading) {
        let degrees = newHeading.trueHeading >= 0 ? newHeading.trueHeading
                                                  : newHeading.magneticHeading
        let accuracy = newHeading.headingAccuracy
        guard accuracy >= 0 else { return }
        Task { @MainActor [weak self] in
            guard let self, self.phase == .running else { return }
            let compass = CGFloat(degrees * .pi / 180)
            // How fast the compass bearing is moving right now (rad/s). Kept
            // across every event — including ones the gates below reject — so
            // the estimate has no holes.
            let now = Date()
            let turnRate: CGFloat
            if let last = self.lastCompass {
                let dt = now.timeIntervalSince(last.at)
                let d = atan2(sin(compass - last.value), cos(compass - last.value))
                turnRate = dt > 0.02 ? abs(d) / CGFloat(dt) : .infinity
            } else {
                turnRate = 0
            }
            self.lastCompass = (compass, now)
            // While a resumed survey awaits its anchor, remember the most
            // accurate bearing seen regardless of the gate below — the
            // pollARPose watchdog anchors from it if no fix ever passes
            // (steel/rebar sites can hold accuracy ≥ 35° indefinitely).
            if self.awaitingAnchor, self.mode == .ar,
               accuracy < (self.bestResumeAccuracy ?? .infinity) {
                self.bestResumeAccuracy = accuracy
                self.bestResumeCompass = compass
                self.bestResumeCompassAt = now
            }
            guard accuracy < 35 else { return }

            // Core Location is the authoritative internal compass. In the
            // pedometer fallback it directly provides walking/phone heading.
            // AR mode keeps ARKit's low-latency relative heading for the live
            // pointer and uses the compass only to anchor that frame to north.
            self.compassRadians = compass
            if self.mode == .pedometer {
                let mapHeading = (self.northAngle ?? .pi / 2) - compass
                self.phoneHeading = mapHeading
                self.phoneHeadingCompass = mapHeading
                return
            }
            if self.awaitingAnchor {
                // Resume re-anchor: formResumeAnchor rotates the NEW AR frame
                // so this bearing agrees with the OLD frame's persisted north
                // and pins the current spot to the last recorded position. It
                // refuses a stale staged AR heading — the next accurate fix
                // (or the pollARPose watchdog) retries.
                self.formResumeAnchor(compass: compass, detail: "compass")
                return
            }
            // The compass says the device's heading lies `degrees` clockwise
            // from north; the same direction is `phi` in map math angles.
            // North on the map is therefore the heading rotated BACK by that
            // amount — i.e. phi plus the bearing (math angles run CCW).
            //
            // Calibrate ONLY against a FRESH trusted AR heading (v5.3.1) and
            // ONLY while the phone is not actively turning (v5.3.2). A stale
            // or limited-tracking phi paired with a live compass measures
            // north wrong by however far the phone turned since; and during
            // a turn, phi (10 Hz poll) and the compass event are skewed in
            // time, so their sum carries a same-signed transient that the
            // fast filter would drag north along with — visible as the whole
            // map wobbling against a static in-place rotation.
            if turnRate < 0.35,
               let phi = self.phoneHeading, let at = self.phoneHeadingAt,
               Date().timeIntervalSince(at) < Self.arHeadingFreshFor {
                let measuredNorth = phi + compass
                if let filtered = self.filteredNorthAngle {
                    // Accuracy-adaptive circular low-pass: clean samples settle
                    // quickly, marginal samples cannot whip the whole map around.
                    let quality = max(0, min(1, (35 - CGFloat(newHeading.headingAccuracy)) / 35))
                    self.filteredNorthAngle = self.blendAngle(
                        from: filtered,
                        to: measuredNorth,
                        amount: 0.04 + 0.14 * quality
                    )
                } else {
                    self.filteredNorthAngle = measuredNorth
                }
                self.northAngle = self.filteredNorthAngle
            }
            // Smooth map-frame device heading straight off the fused compass:
            // north in the survey frame minus the compass bearing. north is a
            // slowly-filtered calibration (near-constant while the operator only
            // turns), so this tracks the compass needle directly — smooth, and
            // free of the AR heading's pitch jitter. Drives the heading-up map.
            if let north = self.northAngle {
                self.phoneHeadingCompass = north - compass
            }
        }
    }
}

/// Codable mirror of everything a resumed survey needs. Deliberately NOT
/// persisted: poseHistory (a restored history would trip the frame-jump
/// detector against the new session's poses), per-band EMA/trend state
/// (rebuilds within seconds), and the streak/hint machinery (describes
/// moments, not state). Explicitly `nonisolated`: the save queue
/// encodes/decodes off the main actor, and under the project's
/// default-MainActor isolation (SWIFT_DEFAULT_ACTOR_ISOLATION) even a
/// file-scope type gets a MainActor-isolated synthesized Codable
/// conformance — file scope alone stopped being enough.
private nonisolated struct SurveySnapshot: Codable {
    nonisolated struct GPSFix: Codable {
        var lat: Double
        var lon: Double
        var hAcc: Double
        var at: Date
    }
    var phonePosition: CGPoint
    // Optional: pre-v1.3 snapshots have no altitude — restore as 0 (their
    // samples are all z 0 anyway, so the frames agree).
    var phoneAltitude: CGFloat?
    var northAngle: CGFloat?
    var originGPS: GPSFix?
    var trail: [CGPoint]
    var samples: [String: [LocatorSample]]
    var estimates: [String: BandLocationEstimate]
    var localizedIDs: [String]
    var peakOnTrail: [String: CGPoint]
    var peakEMA: [String: CGFloat]
    var lastSamplePos: [String: CGPoint]
    var firstSampleAt: [String: Date]
}
