# Soteria iOS — implementation notes (hard-won detail)

AGENT.md carries the app's architecture and the short "don't regress" rules. This file holds the
long form: the measurements, the failed attempts, and the design-handoff provenance behind those
rules. **Read the relevant section before editing the file it covers** — every rule here was paid
for by a user-visible bug.

Contents: launch intro · mode-flip animation · SOS dome, ladder and cascade · Live Activity ·
session persistence and resume anchor · map gestures, heading and satellite tiles ·
design-handoff provenance.

---

## Launch intro — "Radar sweep" (`LaunchIntro.swift`)

Introduced BETA 1.22 from design handoff `intro_radar_sweep` variant 1d.

**The choreography** (t = 0 is the intro's first frame). A 70° red cone anchored at the backdrop's
ring origin turns once, linearly, in 0.85 s. Behind it the four target-ring bands fade up
inner-to-outer (0.15 / 0.15 / 0.35 / 0.55 s, 0.35 s ease-out each), the dot grid fades in
(0.20 s, 0.5 s linear) and the SOS dome appears (0.55 s, 0.3 s ease-out). SOTERIA — 42 pt system
font, `SO` thin / `TER` black / `IA` thin — condenses out of 0.45 em tracking, holds, and is gone
by 1.0 s. At 0.95 s the whole mode surface fades in and drops the last 12 pt into place
(cubic-bezier(0.2, 0.7, 0.2, 1), 0.4 s). Settled at 1.35 s.

**When it plays** (a deliberately wider rule than the handoff's "once per cold launch", by user
request): every cold launch, and every reopen **10 s or more** after the app was closed. Closed
means `.background`. Control Center, the notification shade, the app switcher and system alerts
only make the scene `.inactive` — the app was never closed, so they never replay it. The away
clock is a `ContinuousClock.Instant`: it keeps counting while the process is suspended and cannot
be moved by an NTP correction or a timezone change, both of which a `Date` would follow.

**Load-bearing mechanics** — each one fixes something that was visibly wrong on the device:

1. **The surface fades as ONE unit, never per control.** The first build faded the toolbar items
   individually (the `depthEntrance` pattern). iOS 26 draws a toolbar's shared glass capsules even
   when the controls inside them are fully transparent, so the sweep played under two empty white
   pills. `.introUIEntrance` therefore wraps the whole `findBody` / `InjectModeView`, which takes
   the bar chrome with it — and matches the handoff's wording anyway ("the whole existing content
   layer"). It is also the hit-testing gate: an invisible control must not be tappable.
2. **The SOS dome is exempt from that drop** (`.introSteadyDome`, an exact counter-offset). The
   sweep uncovers the dome at 0.55 s, half a second before the surface lands; if the real dome then
   slid 12 pt across its own stand-in, the two would visibly separate.
3. **The dome in the scenery is the real `SOSDomeButton`,** hit-testing off, fed ContentView's
   `isSOSDomeArmed`. A hand-drawn copy would drift from the control, and would disagree about
   grey-vs-red the moment a band became reachable — the hand-off would flash.
4. **The scenery copy leaves only AFTER the surface has landed** (`handoffDelay == settled`). The
   copy is opaque and sits *below* the surfaces, so it never hides the entrance; but fading it while
   the real dome is still fading in would show the dome through two half-transparent layers at once
   and dip its opacity. Once the surface is up, the copy is identical to the live backdrop and dome
   beneath it, so the 0.25 s fade-out is invisible by construction.
5. **The rings are re-drawn, not re-used.** `SoteriaBackdrop` paints all four bands as ONE stepped
   radial gradient, which cannot be staged band by band; `IntroRings` mirrors its radii and alphas
   (**lock-step: four places now — backdrop, cascade, ladder, intro**). The dot grid and the
   window-anchoring, by contrast, ARE the real thing: `SoteriaDotGrid`, `SOSRingBandShape` and
   `WindowAnchoredPattern` lost their `private` for this and nothing else.
6. **The curtain goes up at `.inactive` on a qualifying reopen, not at `.active`.** The clock still
   starts at `.active`, so none of the sequence is spent behind the system's app-opening zoom; but
   the flat base is already covering the screen, so the previous session no longer flashes past
   first. Told apart from the way OUT by the away clock: on the way out it has not started yet.
7. **Backgrounding mid-intro finishes it** (`finish()` snaps everything to settled). A glance back
   two seconds later must show the working app, not a frozen sweep.
8. **`IntroSequence` lives in ContentView's plain `@State`,** the `SOSHoldState` rule: ContentView
   must not observe it, or each of the six keyframes would re-render the whole band list. Only the
   scenery layer and the entrance wrappers observe it, and each keyframe publishes exactly once —
   SwiftUI interpolates the fades, nothing is sampled per frame. Only the sweep and the wordmark
   run off a `TimelineView`, and they are leaves.
9. **Reduce Motion** replaces everything with the handoff's fallback: the finished card (rings,
   grid, dome, static wordmark) held 0.4 s, then one 0.3 s crossfade as the wordmark leaves and the
   surface arrives. No sweep, no stagger, no drop.

**Verified on the iOS 26.5 simulator** (BETA 1.22): a settled screenshot with the intro compiled in
is **byte-identical** (same MD5) to one from the same build with the intro removed — the
surface-wide `opacity(1)` wrapper does not disturb the Liquid Glass rendering. Cold launch, a 4 s
reopen (no replay), a 12 s reopen (replay), a background mid-intro, Reduce Motion and the Inject
variant were each recorded and stepped through frame by frame.

**Inject mode** gets the same sequence with its own scenery: no dome, the mode's own blue glow
faded in as one layer (the real `SoteriaBackdrop(mode: .inject)`, so there is no geometry to keep
in step), and the cone in `SoteriaDesign.normal` — red stays reserved for SOS.

## Mode-flip depth-push animation (`ModeTransition.swift`)

Introduced BETA 1.13 from design handoff `design_handoff_mode_transition_depth_push` variant 1d;
reworked in 1.13.2.

**The choreography.** The outgoing surface's CONTENT scales toward the camera (Find out
1.0 → 1.14; Inject out recedes 1.0 → 0.9), blurring and fading as one unit. The incoming content
lands from 0.9 after a ~300 ms delay; its toolbar bubbles, section headers and band bubbles then
stagger in top-to-bottom via `.depthEntrance(index:mode:)` (toolbar row = index 0, index capped
at 11). Find's SOS dome and map switch come last via `.depthBottomEntrance(delay:)` with a
+170 pt rise — map switch at 580 ms, dome at 880 ms. **The map switch's 300 ms lead is
Codebase improvement 8; don't reverse or re-sync them.**

On exit the dome and map switch simply ride the outgoing surface, and every within-mode
transition (`.opacity` dome, `.scale` map switch) is untouched.

**Backdrops do not ride the surfaces** (fixed 1.13.2 after a user report: scaled backdrops
revealed bare white window at the screen edges). They live in `modeBackdropBase`, the FIRST
root-ZStack layer, with no `.transition` — full-bleed and motionless through every flip. The
Inject glow crossfades over the always-opaque Find layer (0.55 s ease; the bottom layer stays at
opacity 1 so the mid-fade can never blend through to white). `SOSCountdownLadder` and
`SOSRingCascade` live in that same layer, with the backdrop whose rings they brighten.

**Load-bearing mechanics:**

1. **Flips must go through ContentView's `modeBinding`**, which stamps `modeFlipAt` BEFORE
   `appMode` in the same transaction. The `\.modeFlipDate` environment value is how `DepthEntrance`
   wrappers know a mount belongs to a flip; launch, scrolled-in and map↔list mounts see no fresh
   stamp (≤1.5 s window) and appear in place. Setting `$appMode` directly skips the whole
   choreography.
2. **`body`'s root is a ZStack** (not a Group) with Find at `zIndex(1)` — Find is the FRONT layer
   of the depth metaphor in both directions. Don't revert.
3. **Entrance/exit identity modifiers persist on the settled view**, so they must stay visually
   inert (`scaleEffect(1)` / `blur(0)`).
4. **Reduce Motion** replaces everything with a plain 300 ms crossfade (no stamp → no stagger, no
   landing).

**Three 1.13.x mechanics, each fixing a user-visible glitch:**

- **Root-level safe-area expansion.** `.ignoresSafeArea()` INSIDE the transitioning subtree
  under-resolves by the safe-area insets while both surfaces coexist — video-measured on device at
  ~34 pt short at the bottom, with white strips at both edges that snapped away when the
  transition finalized. The root ZStack in `body` therefore carries the ONE
  `.ignoresSafeArea(.container)`, outside any transition, so both surfaces are laid out at the
  full window at all times (the NavigationStacks re-derive bar and content safe areas from UIKit
  geometry; verified pixel-identical). It must be `.container`, NOT the no-arg default — the
  default also ignores the KEYBOARD region, which would kill the Inject form's keyboard
  avoidance. Don't move the expansion back inside the surfaces.
- **No geometry in the insertion transition.** SwiftUI finalizes a combined `AnyTransition` when
  its SHORTEST member animation completes: with fade 0.7 s + scale 0.85/0.90 s, the incoming
  surface snapped from scale ≈0.97 to 1.0 in a single frame about 0.85 s in (measured: 31 px
  toolbar jump). Insertions are now opacity-ONLY; the landing scale/blur runs in
  `depthSurfaceEntrance` — state-driven `withAnimation` on the same gate as `DepthEntrance` —
  which no finalization can cut short. The removal keeps its combined exit, but all of its
  animations END at the same instant.
- **Transparent navigation containers.** Both NavigationStacks carry
  `.containerBackground(Color.clear, for: .navigation)`; without it the container paints opaque
  `systemBackground` over the root backdrop layer.

`WindowAnchoredPattern` / `\.soteriaWindowSize` (v1.13.1, SoteriaDesign.swift) remain on the
backdrop and ring overlays as defense-in-depth — they preserve identity when layout is healthy and
still cover the survey map's own in-surface `SoteriaBackdrop()` during a flip-from-map. The map's
neutral (`mode == nil`) backdrop must paint an opaque `systemGroupedBackground` base before its
blue/purple tint gradient: the root Find backdrop intentionally stays mounted, so a translucent map
layer leaks its red dot grid and target rings through the canvas.

## Band battery availability

Both `BandRow` and `InjectBandRow` keep the battery affordance visible when advertisement offset 10
is unavailable (`0xFF` maps to `nil` in both scanners): an empty battery icon is paired with a red
warning triangle rather than hiding the battery UI. The pair has the VoiceOver label “Battery gauge
unavailable”. If the band itself is lost or unreachable, the pair becomes unavailable grey like all
other stale row telemetry.

### On-band almost-empty warning

A known MAX17048 reading in the same range as the app's empty battery symbol (`0...12%`) starts
three 100 ms feedback pulses immediately, then every ten minutes while the reading remains low.
`BAND_ACTIVE` suppresses and immediately stops the autonomous burst; an overdue warning starts after
SOS ends. Find Me remains higher priority, unknown/stale gauge data remains silent, and a recovered
reading rearms the next low transition. `HRM-LowBatteryWarning.h` owns the non-blocking, rollover-safe
scheduler so the timing can be executed on the host.

The development build uses the onboard LED as a safe feedback proxy. The separately compiled
`band_nrf52_piezo` environment (and future `BOARD_SOTERIA_A` path) drives the passive piezo at
4 kHz / 50% duty on BUZZ P0.13 (Arduino D25) through its transistor. The GPIO is the 3.3 V
logic-reference gate drive only; Rev-A load power flows from switched VSYS through the piezo and
N-FET to GND. Both PlatformIO paths compile; audible output still requires the piezo hardware and
was not claimed from a no-piezo development board.

---

## SOS dome, countdown ladder and ring cascade

`SOSDomeButton` (SOSDomeButton.swift), BETA 1.1, from design handoff `design_handoff_sos_button`
variant 4a "Solid Dome". It sends `CMD_WAKE` to every reachable band.

**Geometry.** A ⌀ 236 pt system-red circle centered at the backdrop's ring origin (50 % width,
**102 %** height — the same 2 %-below-bottom rule as the backdrop gradients, so it always fills
the innermost target ring exactly), with a red-glow shadow. The white heavy "SOS" label is
**28 pt** (the handoff's 20 pt was enlarged by user request in 1.2; tracking stays 0.06 em),
placed 74 pt above the circle center. Mounted in `contentWithViewSwitch` (`.ignoresSafeArea`,
zIndex 5) on every Find surface EXCEPT the survey map; the band list keeps 88 pt of bottom
padding so rows scroll clear of it. Grey and inert when nothing is commandable (Bluetooth down,
no bands, or a send in flight).

**The 3 s hold.** Implemented as a `DragGesture(minimumDistance: 0)` touch-down/up press, NOT
`onLongPressGesture` — v1.1.2: its `maximumDistance` cancelled the hold when the finger drifted.
Only LIFTING the finger cancels now, and the 3 s trigger fires from the countdown task.

While the dome is `enabled`, `.defersSystemGestures(on: .bottom)` is active: the dome sits in the
home-indicator zone and a wobbly hold otherwise read as the app-switcher swipe, yanking the app up
mid-countdown. App-switching still works via the standard second, firmer swipe. The deferral must
be armed BEFORE touch-down (the system arbitrates then) — which is why it is gated on `enabled`,
not on the press.

A quick tap or early release shows only a transient glass hint ("Hold the button for 3 seconds to
send SOS"), positioned **76 pt above the dome's crown** (v1.2.2 — at the original 32 pt it sat on
the hemisphere and read as part of the button).

While held, the dome counts 3-2-1 with a **heavy** Taptic impact per tick and a slight **0.97**
press scale.

**The countdown ladder** (BETA 1.2, from `design_handoff_sos_countdown` variant 5b).
`SOSCountdownLadder` lives in SoteriaDesign.swift, mounted in `modeBackdropBase` between backdrop
and cascade. It locks the three OUTER backdrop ring bands in brighter (red @ 0.22, × 1.5 in dark
mode), one per countdown tick — 0.12 s switch-on fade, bands STAY lit, and all fade together over
0.25 s on early release. It is discrete opacity steps with no motion, which the handoff accepts
under Reduce Motion, so no variant is needed.

**Timing (v1.2.1, superseding the handoff's 0.4/1.4/2.4 s): bands light ON the countdown ticks**,
because the user wants the ring flash and the Taptic click exactly synchronous. The ladder is
therefore STATELESS — no timer of its own. `SOSDomeButton.tick(to:rungs:)` fires the click, sets
the numeral, and bumps the rung count in ONE MainActor statement (click first: the engine has its
own residual latency, while numeral and ring land on the next display refresh). **Don't give the
ladder its own timeline again.**

**Three v1.2.2 sync fixes, all load-bearing** — a user reported clicks still lagging the rings
after 1.2.1:

- Clicks come from `SOSHaptics` (SOSDomeButton.swift), a shared retained
  `UIImpactFeedbackGenerator` that is `prepare()`d when the dome arms, at touch-down, and after
  every click — NOT `.sensoryFeedback`, which schedules through SwiftUI's update pass and cannot
  pre-warm the Taptic Engine. A cold first click was the whole bug.
- The rung count lives in `SOSHoldState: ObservableObject` (SoteriaDesign.swift), held by
  ContentView in plain `@State` (which does NOT subscribe) and observed ONLY by the ladder. As a
  ContentView `@State Int` + `@Binding`, every tick re-rendered the entire Find surface and band
  list inside the click's frame.
- The countdown task sleeps to **deadlines computed off one start instant**
  (`Task.sleep(until:clock:)`), not three chained 1 s sleeps, which drifted late.

**Completion and radiate.** A completed hold enqueues the real `CMD_WAKE` burst for every directly
commandable band, zeroes the rungs, and sets `sosRadiateStart` in the same tick, so the ladder's
fade-out IS the hand-off into the cascade. Completion fires a `.success` notification haptic. The
wake and cascade both begin immediately; the 300 ms Codebase timing applies to the Find-mode map
control entering before the SOS dome, not to emergency radio signalling.

If ≥1 band was commandable when the hold completed, a 15 s **radiate phase** starts:
`SOSRingCascade` (SoteriaDesign.swift)
flashes the four backdrop ring bands red @ 0.24 (× 1.5 dark) in sequence, innermost first, on a
10 s loop with 0.9 s per-band stagger (peak at 7 %, gone by 20 %, ease-out). The 15 s cutoff lands
exactly after the second wave's flashes fade, so the unmount is invisible. Reduce Motion swaps the
cascade for a static red @ 0.12 brighten.

Zero bands commanded → a "no direct link" hint and NO radiate: mesh-only and restored bands have
no direct peripheral, so radiating would lie.

Refresh also ends a running radiate. The old toolbar SOS pill, its anchored-popover confirm bubble
and its "sending" toolbar label were REMOVED in 1.1 — don't resurrect them.

---

## Live Activity invariants

`BandLiveActivityController` does housekeeping on EVERY tick:

- drop the held activity if it is no longer `.active`;
- adopt a still-`.active` orphan;
- END every other instance — stacked strays freeze on the lock screen and exhaust activity slots.
  `Activity.activities` repopulates asynchronously after launch, so a launch-time-only check is
  too early.

`stop()` sweeps ALL instances. Requests are forbidden while backgrounded (the next foreground tick
retries). If no banner ever appears, check Settings → Soteria → Live Activities.

The UI lives in the **`SoteriaWidgetsExtension`** target, hand-authored in `project.pbxproj`:
product type `com.apple.product-type.app-extension`, embedded via an "Embed Foundation
Extensions" copy phase, object IDs prefixed `7A11AC`. `BandActivityAttributes.swift` compiles into
BOTH targets via a `PBXFileSystemSynchronizedBuildFileExceptionSet` exception — its shape must
stay identical — and duplicates the SignalScale colour thresholds, so **keep the two in sync**.
Both targets' Info.plists are excluded from folder-sync resources, else the build fails with
"Multiple commands produce Info.plist".

Content: reachable count, SOS count, and the closest **directly-heard** band (relay-only never
qualifies). The closest band's name uses the same compact `A. Kaiser` abbreviation
(`PersonIdentity.abbreviatedName`) as list rows and map labels — not the bare first name. Fed from
the 1 Hz reachability loop, throttled: structural changes immediate, bars-only ≥10 s.

Force-quit (swipe-up): `willTerminate` saves and synchronously ENDS the Live Activity
(`terminate()`, a semaphore over a detached end-sweep) so the banner dies with the app. Kills from
suspension get no callback — the next-launch orphan sweep covers those.

---

## Session persistence and the resume anchor

Introduced v5.2: the whole search session survives app restarts. `SessionStore.swift` is a tiny
atomic-JSON helper writing to Application Support/Session/.

**What persists.** BLEScanner → `bands.json` (band list, cached identities, BNDN/phone-RSSI mesh
material; restored with `canConnect=false` and reachability recomputed for NOW). SurveyEngine →
`survey.json` (samples, estimates, `localizedIDs` latch, trail, `northAngle`, peak markers, GPS
origin). SurveyLog writes straight through to `surveylog.jsonl` — a relaunch APPENDS, and `t0`
comes back from the meta line so `t` stays wall-clock monotonic.

**Save triggers.** didEnterBackground; willTerminate (synchronous — `MainActor.assumeIsolated`, no
Task hop in a dying process); and a ~15 s periodic autosave. Since v5.3 the survey's encode+write
runs on a serial utility queue, and lifecycle saves block on the SAME queue so writes stay
ordered.

**Only the toolbar Refresh wipes the stored session** (scanner `refresh()` and `survey.clear()`
each remove their own files). A `bands.json` that exists but cannot be READ — data protection
before first unlock on a background relaunch — is never deleted or overwritten; the restore
retries on each autosave until it succeeds, merge-only so live bands win.

**Resume anchor.** A restored survey wakes FROZEN (`.ended`). Entering the map, or foregrounding
while on it, resumes it: `start()` detects frozen evidence and RE-ANCHORS instead of wiping. The
new (arbitrary) AR frame is rotated so the compass matches the persisted `northAngle`, and pinned
to the last recorded phone position (`frameAnchor`); pose intake is gated via `awaitingAnchor`
until a <35°-accuracy fix pairs with a FRESH staged AR heading.

Since v1.7 the reopen-where-you-closed assumption is GPS-BOUNDED (`resumeAnchorTarget`): while the
anchor is pending, the best FRESH fix (hAcc ≤ 30 m, age < 30 s — CoreLocation replays cached
fixes) is staged, and the anchor holds for one for up to 10 s, inside the watchdog, so GPS-dark
sites just anchor the old way. If the GPS-derived position (compensated origin stamp +
`northAngle`) disagrees with the restored position by more than max(12 m, 2·σ_combined), the
anchor re-pins THERE — `resume-gps-adopt` / `resume-gps-keep` events. Altitude keeps the
same-floor assumption (GPS vertical is useless); residual error stays absorbed by the
movement-confirm machinery; the pedometer fallback keeps the old assumption.

Since v5.3 the gate cannot hang: a 20 s watchdog anchors from the best degraded bearing seen, and
with no rotational reference at all (nil `northAngle`, no compass hardware, or watchdog expiry
with nothing staged) the geometry RESTARTS (`resume-reset` event). Frames are never joined at an
arbitrary rotation.

---

## Map gestures, orientation and heading (`SurveyMapView`, `SurveyMapMotion`)

**Gestures** live on a UIKit `MapGestureSurface` (v5.4): pan (1–2 fingers), pinch, and — since
v1.9 — two-finger rotation, all recognizing SIMULTANEOUSLY. This is Maps dynamics: two fingers
zoom and scroll at once, and lifting one finger keeps panning jump-free because UIPan compensates
for touch-count changes. Pinch zoom anchors under the fingers; tap selects; double-tap resets.
SwiftUI's exclusive Drag+Magnification pair could do none of this (Drag pins to the FIRST touch) —
**don't regress to it.** Gestures stay incremental (deltas only — nothing accumulates at gesture
boundaries); viewport state is the non-observable `SurveyViewport`.

**Manual mode** (v1.9 twist, v1.11 pinch too): a two-finger twist OR a pinch drops orientation
into a third `OrientationMode.free` via `enterManualMode()`. Rotation freezes where it points —
`SurveyMapMotion.setRotation` zeroes the spring's chase velocity, because a springing target would
lag the fingers AND break the twist's centroid anchor, which reuses the pinch-anchor pan
compensation. Twisting out of heading-up is the designed "stop following me". Plain PANNING locks
the viewport but does NOT change orientation mode.

**Side-control slots** (v1.11): the top slot swaps IN PLACE — compass arrow normally, replaced by
the viewport-reset button whenever `viewportTakenOver` (any zoom, pan or lock). The satellite
toggle stays second; there is no third stacked button. The compass only toggles north-up ↔
heading-up; manual mode is entered by gesture and left ONLY via reset (→ north-up; a heading-up
reached by mere panning survives the reset).

**The metric grid is drawn on the EAST/NORTH axes, not the survey frame's x/y** (v1.2.2). ARKit's
world rotation is arbitrary, so the grid used to sit at whatever angle the session happened to
start at — visibly skewed in north-up mode, where up IS north. `drawGrid` rotates survey metres
through `survey.northAngle` into grid metres (x = easting, y = northing), walks the lines there,
and rotates the endpoints back for `screenPoint`. Lines therefore run dead vertical/horizontal on
screen in north-up and stay true bearings under the rotated map in heading-up, still passing
through the survey origin. `northAngle == nil` (no compass fix yet) falls back to `.pi / 2`, which
makes the transform the identity — the old survey-axis grid.

**Everything rotates together.** Map points, inverse hit-testing, the grid, the uncertainty
ellipses and the north arrow all share the same rotation — any new map layer must use it too, or it
visibly desyncs from the rest during heading-up rotation.

`SurveyEngine` uses Core Location's internal compass as the north authority (and directly for the
pedometer fallback), and circularly filters the AR-frame north calibration against it.

**Heading — two prior designs FAILED here; don't resurrect either:**

1. Camera-forward-only AR heading (≤ v5.2) froze when the phone tilted flat over the map, because
   the projection degenerates. v5.3 therefore switched rotation to the fused compass.
2. But CLHeading itself RUBBER-BANDS indoors near steel: a static turn pivots it (gyro) and then
   it crawls back toward the barely-changed distorted magnetic bearing, so the map snapped back on
   every in-place rotation. No app-side filtering can fix a sensor that reverts.

v5.3.2 instead made the AR heading valid in every pose: camera-forward is blended into the device
LONG axis as the camera pitches down (52–72° crossfade), and the axis sign is latched once from
agreement with camera-forward at moderate tilt rather than trusted from ARKit's documented
camera-space convention. Heading-up rotation and the phone pointer follow the ARKit heading
`phoneHeading`; the compass-derived `phoneHeadingCompass` (= `northAngle − compassBearing`) only
fills in until AR reports, and drives the pedometer fallback.

North calibration ingests a compass sample ONLY while the AR heading is fresh (≤0.5 s) and
tracking is normal (v5.3.1) AND the bearing is moving < ~20°/s (v5.3.2 — mid-turn phi/compass time
skew is same-signed and dragged north into a wobble). Compass errors therefore only touch the
north arrow and north-up, slowly; heading-up is gyro-true and self-consistent with the trail.

**Motion smoothing.** `SurveyMapMotion` interpolates position, heading, map rotation and auto-fit
on a 60 Hz animation timeline — critically-damped SPRINGS since v5.3, because velocity carries
across the stepped pose publishes while the old exponential lag pulsed. It also display-blends
victim bubbles and ellipses per band; ≥3 m jumps and first placements still snap (honesty snaps
live in `SurveyEngine.smoothed`). All of it is display-only and must never alter solver samples or
exported poses.

The faded walk-trail breadcrumb was REMOVED in v1.9 by user request. `SurveyEngine.trail` still
records and persists it — exports and the straight-trail hints depend on that data — but nothing
draws it.

**Auto-fit sizes to the bounding CIRCLE** around the fit center, never a rotation-swept bounding
box: the box's abs(cos)+abs(sin) sweep re-zoomed the map 4× per turn while rotating in heading-up
(the grid visibly "flew"). Rotation must never change zoom — only fresh evidence or the pinch
gesture (which locks the viewport) may.

**Two SwiftUI gotchas inherited from the retired mesh map, applying to any live map:** (1) hold a
physics/layout model as `@State`, never a plain `let` — the view struct re-inits on every scanner
publish (~5 Hz) and a `let` rebuilds the model each time, making the map visibly jump ~5×/s;
(2) a TimelineView Canvas closure must READ `timeline.date` (pass it into the step function,
debounced to one physics step per frame), otherwise SwiftUI skips re-renders and animation only
advances when BLE data happens to publish.

---

## Satellite tile underlay (`SatelliteTileStore.swift`)

v1.8, multi-source and progressive since v1.10. A glass toggle under the compass button (globe
symbol, blue while active) draws imagery tiles beneath the grid. Tiles are **web-fetched at
display time** — bounded URLCache `SatelliteTiles` plus a ~100-tile decoded LRU keyed per
(source, tile), ≤6 in flight, 20 s transient backoff per tile plus a per-source breaker (six
consecutive transient failures rest that source for 60 s — offline, every visible tile used to
cycle through the slots with 15 s timeouts for as long as the toggle was on), off-main
force-decode. **Nothing is bundled**, so the app stays small. **The store is held by
`SurveyMapView` as a `@StateObject`** (it is an `ObservableObject` with nothing published): a
`let` made a fresh store per view-struct init, and `@State` kept the first store but still
EVALUATED `SatelliteTileStore()` — a URLSession plus an on-disk URLCache — on every re-init, i.e.
10–15 times a second while the map was up (audit 2026-10-19). Only `@StateObject` defers the
initial value to the first body.

**Geo-referencing** = GPS origin stamp + `northAngle` through the SAME survey→east/north rotation
as the grid, using the same 111 132 m/° constant as `SurveyEngine.surveyPosition(of:)` — keep those
in lock-step. The button only appears when both exist. Each tile lands via an affine from three
geo-referenced corners; z is chosen for one tile pixel per DEVICE pixel (×3 on modern iPhones),
stepped down above 60 tiles/frame.

**Sources** (v1.10, all probed live 2026-07-26). `SatelliteTileSource.sources(latitude:longitude:)`
returns preference-ordered endpoints for the origin: regional OPEN-DATA orthophotos first —
Bavaria DOP20 and NRW DOP via WMS-GetMap-as-XYZ emulation (`WebMercator.bbox3857`), swisstopo
SWISSIMAGE, basemap.at, PDOK NL, each with a coverage box and a probed `maxZ` of 20–21 — then Esri
World Imagery (global, maxZ 22, regional ceiling varies: z19 Munich/Paris/Milan, z20 Berlin, z21
Vienna/Zurich/Cologne/Amsterdam).

**Progressive refinement:** every level from min(z, 19) up to the computed z draws in order, each
tile from the first source that serves it, so the finest available imagery wins per screen area
whatever each service's local ceiling is.

**"No data" arrives three ways:** 404 (basemap.at); 400 (swisstopo above max LOD — all 4xx are
permanent); and normal HTTP-200 JPEGs, namely Esri's grey "Map data not yet available" placeholder
AND the blank WHITE tile a WMS renders off-coverage. The last two are caught by the `isPlaceholder`
CONTENT check: <6 KB AND ≥98 % near-uniform light-achromatic pixels, validated against
city/ocean/desert/glacier tiles — deliberately not a byte hash. Missing keys are session-permanent
and never re-fetched; a false positive (snow, cloud) only drops that tile to the next source or a
coarser level, which is the safe direction.

Attribution renders the joined credits of all eligible sources, bottom-center while active. A
`systemBackground` wash (0.28 light / 0.15 dark) keeps label contrast. The METRIC GRID does not
draw while imagery shows (v1.11, user request — clutter over photos; the scale bar keeps carrying
the metric). Display-only: never touches solver samples, poses or exports. `satelliteOn` is
view-local and resets on map exit, like `orientationMode`.

---

## Design-handoff provenance

UI work that came from a design handoff, for traceability:

| Element | Handoff | Variant | Shipped |
|---|---|---|---|
| SOS dome button | `design_handoff_sos_button` | 4a "Solid Dome" | BETA 1.1 |
| SOS hold countdown ladder | `design_handoff_sos_countdown` | 5b | BETA 1.2 |
| Mode backdrops | `design_handoff_mode_backgrounds` | — (geometry + alphas verbatim from its README) | v6.2 |
| Mode-flip depth push | `design_handoff_mode_transition_depth_push` | 1d | BETA 1.13 |
| Launch intro "radar sweep" | `design_handoff_intro_radar_sweep` | 1d | BETA 1.22 |

Deviations from the handoffs, all by user request: the dome's "SOS" label enlarged 20 → 28 pt
(1.2); the countdown ladder's timing moved from 0.4/1.4/2.4 s to firing ON the countdown ticks
(1.2.1); the early-release hint raised 32 → 76 pt above the dome crown (1.2.2); the launch intro
replays on every reopen ≥10 s after the app was closed, not only on a cold launch (1.22).

Two intro details the handoff left open, decided in 1.22: it says the wordmark's vertical CENTRE
sits at 46.5 % of screen height *and* that its top edge is 392 pt on an 844 pt frame, which are
~25 pt apart — the demo HTML's top edge won. And the innermost ring band (0–118 pt) is missing from
the demo, because there the dome covers it; the real dome is translucent grey while disarmed, so
the intro fades that band in with the second one.
