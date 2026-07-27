# Survey localization — solver internals (`BandLocator`, `SurveyEngine`)

CLAUDE.md carries the survey's architecture, its gates, and the standing rules that guard changes.
This file holds the algorithm internals and the field-log evidence behind the tuning constants.
**Read this before editing `BandLocator` or `SurveyEngine.solve()`.**

Per-log field-test analysis lives separately in `AnalysisTools/README.md` and the `v4x_validate.py`
docstrings; the v4.0→v4.5 tuning history is not retold anywhere in CLAUDE.md.

---

## Grid posterior solver

Per-band GRID POSTERIOR over (x, y). Each cell's best-fit log-distance model
`rssi = P0 − 10·n·log10(d)` has a CLOSED-FORM (P0, n) via ordinary regression, with n clamped to
[1.5, 5] under a weak prior at 2.7 (`nPriorWeight` 24).

**The key trick:** P0 and n are per-band unknowns, so constant rubble attenuation lands in P0 and
cancels. The band is localized by how RSSI *changes* along the walk, not by absolute level.

- Posterior mean = the estimate; covariance = the honest uncertainty ellipse.
- A second mode ≥6 m away within likelihood ratio e^−1.2 flags the straight-trail MIRROR AMBIGUITY
  (UI: "walk an L").
- σ = 6 dB; effective-N cap 30, because RSSI samples are autocorrelated.
- **P0 physical cap:** a one-sided soft penalty `24·max(0, P0+45)²` in `penaltySurface` forbids
  louder-than-free-space fits.
- **Coarse-to-fine refine:** 0.25 m cells ±4 m around a compact unimodal mode, coarse floor 1 m.
  The fixed 25 m grid margin doubles as a hearability prior.
- **Bimodal posteriors** (saddle test: the midpoint is ≥ 4 nats worse than both modes) take their
  stats from the DOMINANT lobe by mass, so argmin can flip. The twin ships as `secondaryPosition`
  — the "or here?" dashed circle — with lobe-continuity hysteresis in `smoothed(from:to:)`.
- **Display** uses the 95 % region (2.448 σ, `BandLocationEstimate.k95`); display smoothing is
  α = 0.35 per solve ≈ 5 s, with a π-periodic orientation blend, snapping on ≥3 m jumps and on
  mesh→direct transitions.
- **Mesh trilateration:** bands with no direct fix but BNDN links to ≥2 confident bands (σ < 8 m)
  get a rough position from a FIXED curve (P0 = −55, n = 3) — drawn dashed with a big σ. Stale mesh
  edges are filtered (`edge.lastSeen` ≤ 2× `meshEdgeStaleAfter`).

Solves run every 1.5 s on a detached utility task. The solver is pure math — no UI or BLE imports,
`nonisolated`.

## Multi-floor level model (v1.3)

**Why it exists.** The P0 trick only cancels attenuation that is CONSTANT over the walk. An
operator changing floors flips the slab attenuation mid-survey — measured **10–17 dB/storey** on
the 2026-07-24 two-floor field log — and the old 2-D fit misread that as "the band moved": a false
`moved-confirmed 9.0 m` ADOPT at t=124.7, with σ ballooning to 10–16 m.

**How it works.** `solve()` dwell-clusters sample altitudes into walk LEVELS via `clusterLevels`:
0.5 m bins, ±0.8 m claim, ≥6 samples per level, ≥1.6 m separation. Stair-transition samples attach
to the nearest level but keep their own z for geometry.

Each level gets its own intercept (exact OLS fixed effects, slope pooled) — the slab loss cancels
the same way P0 always has. The P0 cap applies to the LOUDEST level, which is the band's own floor.

The solver then scores one grid pass per **band-floor hypothesis**, putting the vertical offset to
the hypothesised level inside the distance. Minimum penalty wins and ships as
`BandLocationEstimate.levelZ` — correct for all four bands on the field log.

The movement detector predicts each recent raw sample with ITS level's intercept, so floor changes
no longer read as moves.

**Regression invariant:** one level ≡ the historical 2-D solver, **bit-identical**.
`AnalysisTools/multifloor_validate.py` part D must print `0.000000`; that script is the current
regression baseline.

**Why the detector threshold stays 7 dB:** the real 1536 move runs 7.0–9.4 dB. Any raise big enough
to kill the residual marginal re-walk HINTs on the two-floor log (759F06, 7.1–8.5 dB — harmless
tier, zero false ADOPTs) would also blind real moves.

## Movement handling

The solver assumes a STATIC band, so movement is handled as an explicit escalation:

1. **Screen.** `solve()` flags `recentMismatch` on a mean-|residual| statistic (≥30 raw samples,
   `BandLocator.recentMinSamples`; 7 dB threshold — a *signed* mean would cancel for lateral
   moves), gated by an evidence age of 120 s (`moveDetectMinAge`). This is only a screen: the
   operator's own body shadows the link by 10–20 dB.
2. **Confirm in position space.** On a 2-flag streak the engine solves the newest 30 samples
   (`confirmWindow`) alone. Only a fix farther than max(3 m, 1.5·σ_full + 3 m) from the current
   estimate is a real move — that one is ADOPTED and history trimmed.
3. **Hint.** A sustained agreeing streak (≥3, `signalShiftHintStreak`) raises a "re-walk to verify"
   hint (`signalShifted`, 30 s TTL). Nothing auto-relocates at this tier.
4. **Last resort.** Only at streak ≥5 with NO recent-only fix does it fall back to drop-and-
   `relocating`.

A stationary phone cannot trigger any of this.

**Don't reintroduce v4.1's flag-and-drop** — it field-tested WORSE than v4.0.

A proactive straight-trail hint (trail covariance eigen-ratio < 0.02 → "add a perpendicular leg")
fires before ambiguity develops.

## Sampling detail

RAW hop-0 RSSI per advert via `BLEScanner.directSampleHandler`; relayed packets are excluded
because their RSSI measures the nearest relay, not the victim.

- **APPEND** only after ≥0.3 m of movement.
- **While stationary, MERGE** into the newest sample every 2 s as a capped running mean (cap 8) —
  one vantage = one sample's worth of evidence. Uncapped stationary appends made ellipses inflate
  and drift.
- Fresh AR poll per packet, interpolated against a 64-entry timestamped pose ring.
- Buffers cap at 1200 with oldest-half decimation.
- Since v1.3 every sample carries the phone **altitude** (`LocatorSample.z`, from ARKit) for the
  multi-floor model — `phoneAltitude` is no longer log-only. Altitude persists with the session and stays continuous across the resume
  re-anchor (`frameAnchor.zOffset`). Pre-v1.3 snapshots restore as z 0 (flat), matching how they
  were recorded.

## Tested and REJECTED — don't reintroduce without new evidence

Numbers behind each are in the AnalysisTools README and the validate-script docstrings.

MAP n-prior scoring · grid boundary-expansion · raised nMax 8–10 · TX-power AD parsing · particle
filter · per-channel RSSI (iOS doesn't expose the advertising channel) · percentile-RSSI filters ·
Huber/RANSAC · always-on peak-anchor term · peak-consistency lobe selection · a frozen 30–60 s
detector reference.

## Physics floor (be honest in the thesis)

RSSI through rebar and concrete caps this at a few-meter blob. iOS exposes no BLE phase or AoA, and
the band has no UWB, so quiet-band precision is a hardware problem, not a solver problem.

The honest pipeline: coarse (mesh) → fine (survey ellipse + warmer/colder) → pinpoint (find-me
blink/buzzer).
