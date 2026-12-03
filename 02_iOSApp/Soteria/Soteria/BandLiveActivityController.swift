//
//  BandLiveActivityController.swift
//  Soteria
//
//  Owns the lock-screen Live Activity mirroring the scan session (band count
//  + closest band). Driven by BLEScanner's 1 Hz reachability loop via
//  sync(bands:isScanning:) — in the background that loop only runs when a BLE
//  event wakes the app, which is exactly when there is something new to show.
//
//  The UI itself lives in the SoteriaWidgets extension (ActivityKit
//  requires it); the two meet through the shared BandActivityAttributes.
//

import ActivityKit
import Foundation

@MainActor
final class BandLiveActivityController {
    private var activity: Activity<BandActivityAttributes>?
    private var lastContent: BandActivityAttributes.ContentState?
    private var lastPushAt = Date.distantPast
    // Bars wobble ±1 at rest, and ActivityKit budgets local updates. Structural
    // changes (counts, a different closest band) go out immediately; a
    // bars-only change waits this long since the previous push.
    private static let barsOnlyInterval: TimeInterval = 10

    func sync(bands: [DiscoveredBand], isScanning: Bool) {
        guard isScanning else {
            stop()
            return
        }
        // Housekeeping, EVERY tick (not just at launch — ActivityKit
        // repopulates `.activities` asynchronously after a relaunch, so a
        // launch-time-only sweep can run before the list exists and miss
        // everything):
        // 1. Drop our handle if the OS ended it or the user swiped it away —
        //    updating a dead activity silently goes nowhere, which reads as
        //    "the widget is stuck at its first numbers".
        if let current = activity, current.activityState != .active {
            activity = nil
            lastContent = nil
        }
        // 2. Adopt a still-active orphan from a previous process if we hold
        //    none (an Xcode stop / crash / background relaunch strands the
        //    banner on the lock screen without ending it), and END every
        //    other instance — stacked strays from earlier runs otherwise sit
        //    frozen on the lock screen showing stale numbers above the live
        //    one, and can exhaust the system's activity slots so our own
        //    request fails.
        for orphan in Activity<BandActivityAttributes>.activities {
            if activity == nil, orphan.activityState == .active {
                activity = orphan
                lastContent = nil   // force a content push onto the adoptee
            } else if orphan.id != activity?.id {
                Task { await orphan.end(nil, dismissalPolicy: .immediate) }
            }
        }

        let content = Self.content(from: bands)
        guard content != lastContent else { return }
        let structural = content.reachable != lastContent?.reachable
            || content.sos != lastContent?.sos
            || content.closestID != lastContent?.closestID
        guard structural
            || Date().timeIntervalSince(lastPushAt) >= Self.barsOnlyInterval else { return }
        lastContent = content
        lastPushAt = Date()

        if let activity {
            let update = ActivityContent(state: content, staleDate: nil)
            Task { await activity.update(update) }
        } else {
            start(with: content)
        }
    }

    func stop() {
        lastContent = nil
        activity = nil
        // Sweep every instance of our type, not just the one we hold — a
        // banner stranded by a previous run must not outlive the session.
        for orphan in Activity<BandActivityAttributes>.activities {
            Task { await orphan.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// Synchronous teardown for applicationWillTerminate: the user swiped the
    /// app away, so the lock-screen banner must die WITH it. stop()'s fire-
    /// and-forget Tasks never get to run in a dying process — here the ending
    /// work runs on a detached task while the (already doomed) main thread
    /// blocks briefly until it lands. If iOS killed us from suspension instead
    /// (no callback fires), the next-launch orphan sweep in sync() cleans up.
    func terminate() {
        lastContent = nil
        activity = nil
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            for orphan in Activity<BandActivityAttributes>.activities {
                await orphan.end(nil, dismissalPolicy: .immediate)
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    private func start(with content: BandActivityAttributes.ContentState) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // Requesting throws while the app is backgrounded — stay silent and
        // let the next foreground tick start it.
        activity = try? Activity.request(
            attributes: BandActivityAttributes(),
            content: ActivityContent(state: content, staleDate: nil)
        )
        // sync() recorded this content as pushed before calling us. If the
        // request failed, forget it, or an unchanged content (zero bands, a
        // rock-steady signal) would never trigger the retry.
        if activity == nil { lastContent = nil }
    }

    private static func content(from bands: [DiscoveredBand])
        -> BandActivityAttributes.ContentState
    {
        let reachable = bands.filter(\.isReachable)
        // "Closest" claims proximity, so only DIRECTLY-heard bands qualify —
        // a relayed band's RSSI is the strength to its nearest relay, not to
        // the band itself.
        let closest = reachable.filter { $0.hops == 0 }.max { $0.rssi < $1.rssi }
        return .init(
            reachable: reachable.count,
            sos: reachable.filter(\.isEmergency).count,
            closestID: closest?.id,
            // Compact "A. Kaiser" form — the same abbreviation the list rows and
            // map labels use, so the lock screen reads as the same product.
            closestName: closest?.identity?.abbreviatedName,
            closestBars: closest.map { SignalScale.bars(rssi: $0.rssi) } ?? 0
        )
    }
}
