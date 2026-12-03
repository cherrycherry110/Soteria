//
//  BandLocator.swift
//  Soteria
//
//  Range-only localization of one band from a MOVING phone (survey mode).
//
//  The core idea: RSSI is useless as an absolute distance (rubble attenuates
//  20–40 dB unpredictably), but a phone that WALKS gives many measurements of
//  the same band from many known positions — and the way RSSI *changes* along
//  the walk pins the band down even when its absolute level is biased. So the
//  solver never trusts "-70 dBm = 8 m"; it fits the log-distance path-loss
//  model  rssi = P0 − 10·n·log10(d)  with the offset P0 AND the exponent n as
//  per-band unknowns. Attenuation bias lands in P0 and largely cancels.
//
//  Multi-floor (v1.3): the P0 trick only cancels attenuation that is CONSTANT
//  over the walk — an operator changing floors makes the slab attenuation
//  (measured 10–17 dB per storey on the 2026-07-24 field log) flip mid-survey,
//  which the 2-D fit misread as "the band moved". So the walk's altitudes are
//  clustered into discrete levels, each level gets its own intercept (the slab
//  loss lands there and cancels the same way P0 does), the slope stays pooled,
//  and a small set of band-floor hypotheses puts the vertical offset into the
//  distance — the winner also names the victim's floor for the operator.
//
//  Method: a plain grid posterior instead of iterative least-squares. For
//  every candidate cell (x, y) the best-fit (P0, n) has a CLOSED FORM (the
//  model is linear in them once the position is fixed — ordinary regression
//  of rssi on log-distance), so each cell gets an exact residual. The
//  exponentiated residual surface is a pseudo-posterior over positions:
//  its weighted mean is the estimate (sub-cell resolution for free), its
//  covariance is an HONEST uncertainty ellipse, and its second mode exposes
//  the classic straight-trail mirror ambiguity that an iterative solver
//  would silently fall on one side of. Robustness over elegance: a grid
//  cannot diverge, needs no initialization, and is trivially debuggable.
//
//  Pure math, no UI/BLE dependencies — deliberately, so it stays testable
//  and could later run on recorded surveys.
//

import Foundation
import CoreGraphics

/// One RSSI observation taken at a known phone position (survey frame, meters).
/// (The whole file is `nonisolated`: pure value math, safely callable from the
/// engine's detached solver tasks without bouncing through the main actor.)
nonisolated struct LocatorSample: Codable {
    let x: CGFloat
    let y: CGFloat
    /// Phone altitude above the survey origin (AR frame, meters). Drives the
    /// multi-floor level model (v1.3); 0 on flat single-floor walks keeps
    /// every code path identical to the historical 2-D solver.
    let z: CGFloat
    let rssi: CGFloat      // dBm (negative)

    init(x: CGFloat, y: CGFloat, z: CGFloat, rssi: CGFloat) {
        self.x = x; self.y = y; self.z = z; self.rssi = rssi
    }

    /// Backward-compatible decode: persisted sessions from before v1.3 have
    /// no `z` — restore them as flat (z 0), which is exactly how the solver
    /// treated them when they were recorded.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = try c.decode(CGFloat.self, forKey: .x)
        y = try c.decode(CGFloat.self, forKey: .y)
        z = try c.decodeIfPresent(CGFloat.self, forKey: .z) ?? 0
        rssi = try c.decode(CGFloat.self, forKey: .rssi)
    }
}

/// Where the solver thinks one band is, and how sure it is.
nonisolated struct BandLocationEstimate: Identifiable, Equatable, Codable {
    let id: String              // mesh id ("A1B2C3")
    var position: CGPoint       // meters, survey frame
    var sigmaMajor: CGFloat     // 1-σ uncertainty ellipse, meters
    var sigmaMinor: CGFloat
    var orientation: CGFloat    // ellipse major axis, radians (math convention)
    var sampleCount: Int
    var isAmbiguous: Bool       // a mirror twin explains the data almost as well
    var viaMesh: Bool           // placed from located neighbours, not direct samples
    var fittedPathLoss: CGFloat // n — for the report/debugging
    var fittedP0: CGFloat       // dBm at 1 m — for the report/debugging
    // The newest samples systematically disagree with the whole-history fit —
    // the band probably moved (or its surroundings changed). The engine
    // reacts via its streak machinery: confirm in position space, then
    // adopt the recent-only fix, or raise a "re-walk to verify" hint when
    // the fix agrees with the (possibly move-absorbed) full fit.
    var recentMismatch: Bool = false
    /// Center of the runner-up (mirror) lobe when `isAmbiguous`. The map
    /// draws it as a faint twin so the operator sees BOTH candidate areas —
    /// a single marker would otherwise sit at the global posterior mean,
    /// which with two lobes lands BETWEEN them, exactly where the band isn't.
    var secondaryPosition: CGPoint? = nil
    /// Multi-floor surveys only (v1.3): the walk level (altitude above the
    /// survey origin, meters) the solver's floor hypothesis picked as the
    /// band's own — the least-attenuated level. nil on single-level surveys
    /// and mesh placements. On the 2026-07-24 two-floor log the hypothesis
    /// matched the known floor for all four bands.
    var levelZ: CGFloat? = nil

    /// Scale from 1-σ axes to the 95 % probability ellipse. In 2-D a 1-σ
    /// ellipse covers only ~39 % of the mass (not 68 % — that's the 1-D
    /// number), so quoting it as "the search area" was quietly optimistic.
    /// √(−2·ln 0.05) ≈ 2.448.
    static let k95: CGFloat = 2.448

    /// Radius to quote to the operator ("search within X m"): the 95 % radius.
    var confidenceRadius: CGFloat { max(Self.k95 * sigmaMajor, 1) }

    // Explicit keys so the hand-written decoder below and the synthesized
    // encoder agree. A new stored field MUST be optional or decoded with
    // decodeIfPresent here: a persisted survey.json predating it must still
    // decode, or the whole session is lost on relaunch.
    private enum CodingKeys: String, CodingKey {
        case id, position, sigmaMajor, sigmaMinor, orientation, sampleCount,
             isAmbiguous, viaMesh, fittedPathLoss, fittedP0, recentMismatch,
             secondaryPosition, levelZ
    }
}

// In an extension so the memberwise initializer the solver uses survives.
nonisolated extension BandLocationEstimate {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        position = try c.decode(CGPoint.self, forKey: .position)
        sigmaMajor = try c.decode(CGFloat.self, forKey: .sigmaMajor)
        sigmaMinor = try c.decode(CGFloat.self, forKey: .sigmaMinor)
        orientation = try c.decode(CGFloat.self, forKey: .orientation)
        sampleCount = try c.decode(Int.self, forKey: .sampleCount)
        isAmbiguous = try c.decode(Bool.self, forKey: .isAmbiguous)
        viaMesh = try c.decode(Bool.self, forKey: .viaMesh)
        fittedPathLoss = try c.decode(CGFloat.self, forKey: .fittedPathLoss)
        fittedP0 = try c.decode(CGFloat.self, forKey: .fittedP0)
        // Defaulted, not optional: synthesized Decodable would REQUIRE it.
        recentMismatch = try c.decodeIfPresent(Bool.self, forKey: .recentMismatch) ?? false
        secondaryPosition = try c.decodeIfPresent(CGPoint.self, forKey: .secondaryPosition)
        levelZ = try c.decodeIfPresent(CGFloat.self, forKey: .levelZ)
    }
}

nonisolated enum BandLocator {

    // MARK: Tuning

    /// RSSI measurement noise (per-sample σ). BLE adverts through air jitter
    /// ~4 dB; rubble and body shadowing add more. 6 dB keeps the posterior
    /// honest rather than optimistic.
    private static let rssiSigma: CGFloat = 6
    /// Consecutive RSSI samples are heavily autocorrelated (same geometry,
    /// same obstruction), so N raw samples carry far fewer than N independent
    /// bits. Capping the effective sample count keeps the posterior from
    /// collapsing to a fake pinpoint after a long stroll.
    private static let effectiveNCap: CGFloat = 30
    /// Physically plausible path-loss exponents: 1.5 (corridor waveguiding)
    /// … 5 (dense rubble). The prior pulls degenerate fits toward a typical
    /// cluttered-indoor 2.7. Weight raised 8 → 24 after replaying the
    /// 2026-07-13 field log: (P0, n, position) form an identifiability RIDGE
    /// — a steep-n/near fit and a flat-n/far fit explain the same walk almost
    /// equally well, and the solver sliding along that ridge was what made
    /// ellipses balloon mid-survey. The stronger prior collapses the ridge;
    /// on the recorded data it cut converged position error ~20 % and final
    /// σ ~15 % with no metric getting worse. (Still gentle in absolute
    /// terms: for 60 samples it contributes ~5 % of a typical SSE.)
    private static let nMin: CGFloat = 1.5
    private static let nMax: CGFloat = 5.0
    private static let nPrior: CGFloat = 2.7
    private static let nPriorWeight: CGFloat = 24     // dB² per unit n deviation
    /// Physical ceiling on P0 (dBm at 1 m). Free space at 1 m from a +8 dBm
    /// transmitter with ideal antennas is ~−32 dBm; real bands with chip
    /// antennas, ground placement and a phone receiver never fit better than
    /// ~−51 dBm on any field log. Rubble/attenuation only ever LOWERS P0, so
    /// a one-sided penalty above −45 removes half of the (P0, n) ridge that
    /// the n-prior alone could not: the hot-P0/steep-n fits (P0 −21…−38 dBm
    /// were observed!) that dragged estimates 10–22 m off on the 2026-07-13
    /// free-field logs. Soft (quadratic), so overwhelming data could still
    /// bend it. Replay-validated on all four field logs: worst-case error
    /// 22.1 → 9.9 m, jitter roughly halved, zero regressions — healthy fits
    /// (P0 ≤ −51) are untouched.
    private static let p0Cap: CGFloat = -45
    private static let p0CapWeight: CGFloat = 24      // dB² per dB above the cap
    /// Grid reach beyond the walked trail. At +8 dBm a band much farther than
    /// this from the whole trail is barely receivable anyway.
    private static let gridMargin: CGFloat = 25
    private static let maxCellsPerSide = 96
    /// Solver-side stride cap — the engine already thins spatially; this
    /// bounds worst-case cost per solve.
    private static let maxSolveSamples = 160

    /// Minimum data before a solve is attempted: without spatial diversity
    /// the problem is unconstrained (a stationary phone learns nothing about
    /// direction).
    static let minSamples = 8
    static let minTrailDiagonal: CGFloat = 3

    /// Change detection (the solver otherwise assumes a STATIC band forever):
    /// the newest `recentWindow` raw samples are checked against the
    /// whole-history fit; a mean |residual| beyond the threshold means the
    /// history no longer describes reality — the band moved, or something
    /// big changed between it and the phone.
    ///
    /// Mean ABSOLUTE residual, deliberately NOT the signed mean (v4.2–v4.4):
    /// the 2026-07-13 move test (a band carried 16 m sideways mid-survey)
    /// proved the signed mean cancels for LATERAL moves — samples read louder
    /// than the stale fit when the phone is near the band's new spot and
    /// quieter when far, so the signed mean stayed under threshold on every
    /// single solve while the mean-|resid| ran 9–17 dB for 100 s straight.
    /// The abs form is noisier at rest (E|N(0,6)| ≈ 4.8 dB), so 7 dB is only
    /// ~1.5× the noise floor — the position-space confirm step in the engine
    /// remains the false-positive firewall. Requires ≥ 30 raw samples: young
    /// buffers still converge rapidly and their fits legitimately disagree
    /// with the newest data (replay showed hint floods without this gate).
    static let recentWindow = 12
    static let recentMinSamples = 30
    private static let recentBiasThreshold: CGFloat = 7

    // MARK: Direct solve (grid posterior)

    static func solve(id: String, samples rawSamples: [LocatorSample]) -> BandLocationEstimate? {
        guard rawSamples.count >= minSamples else { return nil }
        let margin = gridMargin

        // Stride-thin to bound cost; spatial thinning upstream means this
        // drops near-duplicates, not information.
        let stride = max(1, rawSamples.count / maxSolveSamples)
        let samples = Swift.stride(from: 0, to: rawSamples.count, by: stride).map { rawSamples[$0] }
        let n = CGFloat(samples.count)

        var minX = samples[0].x, maxX = samples[0].x
        var minY = samples[0].y, maxY = samples[0].y
        for s in samples {
            minX = min(minX, s.x); maxX = max(maxX, s.x)
            minY = min(minY, s.y); maxY = max(maxY, s.y)
        }
        guard hypot(maxX - minX, maxY - minY) >= minTrailDiagonal else { return nil }

        let x0 = minX - margin, x1 = maxX + margin
        let y0 = minY - margin, y1 = maxY + margin
        let cell = max(1, max(x1 - x0, y1 - y0) / CGFloat(maxCellsPerSide))
        let cols = Int((x1 - x0) / cell) + 1
        let rows = Int((y1 - y0) / cell) + 1

        let nEff = min(1, effectiveNCap / n)

        // Multi-floor awareness (v1.3): cluster the walk's altitudes into
        // discrete LEVELS. One level (every log before 2026-07-24, and any
        // flat walk) reproduces the historical 2-D solver bit for bit. With
        // several levels the model gains (a) a free intercept per level —
        // the floor-slab attenuation (measured 10–17 dB on the two-floor
        // field log) lands there instead of corrupting the position, exactly
        // like the P0 trick cancels constant rubble attenuation — and (b) a
        // discrete band-floor HYPOTHESIS: distance uses the vertical offset
        // to the hypothesised floor, and the best-scoring hypothesis wins
        // (and names the victim's floor). Without this, a floor change
        // mid-survey read as "the band moved": the level-blind fit's
        // residuals blew past the movement detector and falsely ADOPTED a
        // 9 m-off recent fix on the 2026-07-24 log.
        let (centers, levels) = clusterLevels(samples.map(\.z))
        let hypotheses: [CGFloat?] = centers.count > 1 ? centers : [nil]

        // Pass 1: per-cell penalty = scaled SSE of the best closed-form
        // (P0 per level, pooled n) fit at that cell; best floor hypothesis
        // wins by minimum penalty.
        var penalties: [CGFloat] = []
        var minPenalty = CGFloat.greatestFiniteMagnitude
        var bestIdx = 0
        var hypZ: CGFloat?
        for hyp in hypotheses {
            let (p, mp, bi) = penaltySurface(
                samples: samples, levels: levels, levelCount: centers.count,
                hypZ: hyp, nEff: nEff,
                x0: x0, y0: y0, cell: cell, cols: cols, rows: rows)
            if mp < minPenalty {
                penalties = p; minPenalty = mp; bestIdx = bi; hypZ = hyp
            }
        }
        let bx = x0 + CGFloat(bestIdx % cols) * cell
        let by = y0 + CGFloat(bestIdx / cols) * cell

        // NOTE — no boundary expansion, deliberately. Re-solving with a
        // doubled margin whenever posterior mass touched the outer ring was
        // tried and replayed against both 2026-07-13 field logs: at a
        // moderate trigger it flip-flops margin between solves (σ breathed
        // 2 ↔ 8 m on the weak bands), and triggered always it chases flat-n
        // model-artifact tails out to σ 13–16 m. The fixed margin doubles as
        // an honest prior: a band you can hear at all is within ~25 m of the
        // trail at these TX powers.

        // Mirror-ambiguity check: best cell vs. best cell far away from it.
        // A straight-line trail cannot tell left from right; the two lobes of
        // the posterior show up as near-equal minima. Likelihood ratio > e⁻¹·²
        // (~0.3) at ≥ 6 m separation flags it, and the UI tells the operator
        // to walk a corner.
        var secondPenalty = CGFloat.greatestFiniteMagnitude
        var second: CGPoint?
        for row in 0..<rows {
            let cy = y0 + CGFloat(row) * cell
            for col in 0..<cols {
                let cx = x0 + CGFloat(col) * cell
                if hypot(cx - bx, cy - by) < 6 { continue }
                if penalties[row * cols + col] < secondPenalty {
                    secondPenalty = penalties[row * cols + col]
                    second = CGPoint(x: cx, y: cy)
                }
            }
        }
        let ambiguous = (secondPenalty - minPenalty) < 1.2

        // Saddle test: two REAL mirror lobes have a deep valley between
        // them; a weak band's single broad blob does not (its midpoint
        // scores as well as the "modes" — 6 m apart means nothing when σ
        // is 8 m). Splitting a blob down an arbitrary Voronoi line
        // teleported estimates on the field-log replays, so lobe statistics
        // only engage when the midpoint is decisively worse than both modes.
        var bimodal = false
        if ambiguous, let second {
            let midCol = Int(((bx + second.x) / 2 - x0) / cell + 0.5)
            let midRow = Int(((by + second.y) / 2 - y0) / cell + 0.5)
            if midRow >= 0, midRow < rows, midCol >= 0, midCol < cols {
                bimodal = penalties[midRow * cols + midCol] - minPenalty > 4
            }
        }

        // Pass 2: posterior statistics. With a true mirror twin the GLOBAL
        // mean lands BETWEEN the lobes — a spot the posterior itself rules
        // out — so the stats are then restricted to the DOMINANT lobe (cells
        // nearer the best mode than the runner-up), and the twin's own local
        // mean is reported separately for the map to draw.
        let far = bimodal ? second : nil
        var stats = lobeStats(penalties: penalties, minPenalty: minPenalty,
                              x0: x0, y0: y0, cell: cell, cols: cols, rows: rows,
                              near: CGPoint(x: bx, y: by), far: far)
        guard stats.weight > 0 else { return nil }
        var secondary: CGPoint?
        var massSwapped = false
        if bimodal, let second {
            let twin = lobeStats(penalties: penalties, minPenalty: minPenalty,
                                 x0: x0, y0: y0, cell: cell, cols: cols, rows: rows,
                                 near: second, far: CGPoint(x: bx, y: by))
            if twin.weight > stats.weight {
                // The argmin cell sits in the LIGHTER lobe (a deep narrow
                // minimum losing to a broad shallow one). Total posterior
                // mass decides which lobe is primary — argmin alone made the
                // choice flip solve-to-solve on the field logs, teleporting
                // the estimate between the mirrors.
                secondary = CGPoint(x: stats.mx, y: stats.my)
                stats = twin
                massSwapped = true
            } else if twin.weight > 0 {
                secondary = CGPoint(x: twin.mx, y: twin.my)
            }
        }

        // Coarse-to-fine: the coarse cells floor at 1 m — too blunt for the
        // end-game approach where the operator stands meters from the band.
        // When the posterior is compact and unimodal, re-score a 0.25 m grid
        // around the mode and take the statistics from that surface. (The
        // covariance trace bounds the major eigenvalue, so the compactness
        // check is conservative; the ±4 m window comfortably covers a lobe
        // whose σ passes it.)
        var fineBest = massSwapped ? CGPoint(x: stats.mx, y: stats.my)
                                   : CGPoint(x: bx, y: by)
        if !ambiguous, cell > 0.3, stats.sxx + stats.syy < 6.25 {
            let span: CGFloat = 4
            let fcell: CGFloat = 0.25
            let fx0 = stats.mx - span, fy0 = stats.my - span
            let fcols = Int(span * 2 / fcell) + 1
            let (fpen, fmin, fbestIdx) = penaltySurface(
                samples: samples, levels: levels, levelCount: centers.count,
                hypZ: hypZ, nEff: nEff,
                x0: fx0, y0: fy0, cell: fcell, cols: fcols, rows: fcols)
            let fine = lobeStats(penalties: fpen, minPenalty: fmin,
                                 x0: fx0, y0: fy0, cell: fcell, cols: fcols, rows: fcols,
                                 near: nil, far: nil)
            if fine.weight > 0 {
                stats = fine
                fineBest = CGPoint(x: fx0 + CGFloat(fbestIdx % fcols) * fcell,
                                   y: fy0 + CGFloat(fbestIdx / fcols) * fcell)
            }
        }

        // 2×2 covariance eigen-decomposition → ellipse axes/orientation.
        let tr = stats.sxx + stats.syy
        let det = stats.sxx * stats.syy - stats.sxy * stats.sxy
        let disc = sqrt(max(0, tr * tr / 4 - det))
        let l1 = max(0, tr / 2 + disc), l2 = max(0, tr / 2 - disc)
        let orientation = 0.5 * atan2(2 * stats.sxy, stats.sxx - stats.syy)

        // The winning cell's actual (P0 per level, n) fit — for the report
        // fields and for the change detection below. The reported P0 is the
        // LOUDEST level's intercept: the band's own floor, i.e. the physical
        // P0 without slab attenuation.
        let (bestN, p0Levels) = pathLossFit(samples: samples, levels: levels,
                                            levelCount: centers.count,
                                            hypZ: hypZ, at: fineBest)
        let bestP0 = p0Levels.max() ?? p0Levels[0]

        // Change detection: a static band's newest residuals stay small in
        // MAGNITUDE; a band that moved leaves the stale fit mispredicting
        // every new vantage — loud here, quiet there — so the mean |resid|
        // rises even when the signed mean cancels (see the tuning note on
        // recentBiasThreshold; the signed form missed a real 16 m move
        // completely). Evaluated on the RAW newest samples (the fit's
        // stride-thinning must not hide them), each predicted with ITS
        // level's intercept — without that, changing floors mid-survey read
        // as a fleet-wide move (the 2026-07-24 false-ADOPT failure).
        var recentMismatch = false
        let k = min(recentWindow, rawSamples.count / 3)
        if k >= 6, rawSamples.count >= recentMinSamples {
            var dev: CGFloat = 0
            for s in rawSamples.suffix(k) {
                let level = nearestLevel(z: s.z, centers: centers)
                let dz = hypZ.map { s.z - $0 } ?? 0
                let dh = hypot(s.x - fineBest.x, s.y - fineBest.y)
                let d = max(0.7, sqrt(dh * dh + dz * dz))
                dev += abs(s.rssi - (p0Levels[level] - bestN * 10 * log10(d)))
            }
            recentMismatch = dev / CGFloat(k) > recentBiasThreshold
        }

        return BandLocationEstimate(
            id: id,
            position: CGPoint(x: stats.mx, y: stats.my),
            sigmaMajor: max(0.8, sqrt(l1)),
            sigmaMinor: max(0.8, sqrt(l2)),
            orientation: orientation,
            sampleCount: rawSamples.count,
            isAmbiguous: ambiguous,
            viaMesh: false,
            fittedPathLoss: bestN,
            fittedP0: bestP0,
            recentMismatch: recentMismatch,
            secondaryPosition: secondary,
            levelZ: centers.count > 1 ? hypZ : nil
        )
    }

    // MARK: Walk-level clustering (multi-floor)

    /// Dwell-cluster the walk's altitudes into discrete LEVELS (floors).
    /// Greedy: repeatedly take the densest 0.5 m altitude bin among
    /// unclaimed samples, claim ±0.8 m around it, and accept its mean as a
    /// level center when it holds ≥ `minLevelPop` samples and sits
    /// ≥ `levelSeparation` from every accepted center (storeys are ≥ ~2.4 m
    /// apart; ARKit z noise is centimeters). Leftovers — stairway
    /// transitions, mostly — attach to the nearest center: their intercept
    /// borrows the nearest floor's (a few dB off for a handful of samples)
    /// while their GEOMETRY stays honest, because distance always uses the
    /// sample's own z. A flat walk yields one level by construction.
    static func clusterLevels(_ zs: [CGFloat]) -> (centers: [CGFloat], assign: [Int]) {
        let minLevelPop = 6
        let levelSeparation: CGFloat = 1.6
        var centers: [CGFloat] = []
        var unclaimed = [Bool](repeating: true, count: zs.count)
        var remaining = zs.count
        while remaining >= minLevelPop {
            // Densest 0.5 m bin among unclaimed samples (ties → lowest bin,
            // for determinism).
            var counts: [Int: Int] = [:]
            for (i, z) in zs.enumerated() where unclaimed[i] {
                counts[Int((z / 0.5).rounded()), default: 0] += 1
            }
            guard let best = counts.max(by: {
                $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key
            }) else { break }
            let binZ = CGFloat(best.key) * 0.5
            let near = zs.indices.filter { unclaimed[$0] && abs(zs[$0] - binZ) <= 0.8 }
            guard near.count >= minLevelPop else { break }
            let c = near.reduce(CGFloat(0)) { $0 + zs[$1] } / CGFloat(near.count)
            if centers.allSatisfy({ abs(c - $0) >= levelSeparation }) {
                centers.append(c)
            }
            for i in near { unclaimed[i] = false }
            remaining -= near.count
        }
        if centers.isEmpty {
            centers = [zs.sorted()[zs.count / 2]]
        }
        centers.sort()
        let assign = zs.map { nearestLevel(z: $0, centers: centers) }
        return (centers, assign)
    }

    private static func nearestLevel(z: CGFloat, centers: [CGFloat]) -> Int {
        var best = 0
        var bestD = CGFloat.greatestFiniteMagnitude
        for (i, c) in centers.enumerated() where abs(z - c) < bestD {
            bestD = abs(z - c); best = i
        }
        return best
    }

    /// Scaled penalty (−log-likelihood up to a constant) per grid cell: the
    /// closed-form (P0, n) fit at that cell, SSE plus the n-prior evaluated
    /// AT the unregularized optimum. NOTE: deliberately NOT the joint MAP
    /// optimum. The "mathematically consistent" version (regularize n first,
    /// then score the residuals at the blended n) was implemented and
    /// replayed against both 2026-07-13 field logs — it re-admits exactly
    /// the far/flat and near/steep ridge cells the prior exists to suppress,
    /// and measurably worsened position stability on weak bands (B88E6A
    /// convergence 1.6 → 2.4 m, jitter +17 %) with no gain anywhere. Scoring
    /// deviant-n cells at their own optimistic fit acts as a harsher,
    /// geometry-coupled regularizer. Empirical feature — keep it.
    /// Level-aware since v1.3: each walk level gets its own intercept
    /// (P0 + slab attenuation), the slope n is pooled across levels (exact
    /// OLS with level fixed effects — the within transformation), and with
    /// `hypZ` set the distance runs to the hypothesised band floor in 3-D.
    /// With ONE level the arithmetic reduces exactly to the historical 2-D
    /// regression (replay-verified bit-identical on all four 2026-07-13
    /// field logs). The P0 cap applies to the LOUDEST level's intercept —
    /// the band's own floor; attenuated floors sit legitimately lower.
    private static func penaltySurface(samples: [LocatorSample],
                                       levels: [Int], levelCount: Int,
                                       hypZ: CGFloat?,
                                       nEff: CGFloat, x0: CGFloat, y0: CGFloat,
                                       cell: CGFloat, cols: Int, rows: Int)
        -> (penalties: [CGFloat], minPenalty: CGFloat, bestIdx: Int) {
        let n = CGFloat(samples.count)
        var penalties = [CGFloat](repeating: 0, count: cols * rows)
        var minPenalty = CGFloat.greatestFiniteMagnitude
        var bestIdx = 0
        var logs = [CGFloat](repeating: 0, count: samples.count)
        // Cell-independent: per-level population and mean RSSI.
        var lvlN = [CGFloat](repeating: 0, count: levelCount)
        var lvlMeanR = [CGFloat](repeating: 0, count: levelCount)
        for (i, s) in samples.enumerated() {
            lvlN[levels[i]] += 1
            lvlMeanR[levels[i]] += s.rssi
        }
        for k in 0..<levelCount where lvlN[k] > 0 { lvlMeanR[k] /= lvlN[k] }
        // Per-cell accumulators, allocated once and reset per cell.
        var sumL = [CGFloat](repeating: 0, count: levelCount)
        var sumLL = [CGFloat](repeating: 0, count: levelCount)
        var sumLR = [CGFloat](repeating: 0, count: levelCount)
        var p0s = [CGFloat](repeating: 0, count: levelCount)
        for row in 0..<rows {
            let cy = y0 + CGFloat(row) * cell
            for col in 0..<cols {
                let cx = x0 + CGFloat(col) * cell
                // Regression of rssi on L = 10·log10(distance): slope −n
                // (pooled), intercept P0 per level.
                for k in 0..<levelCount { sumL[k] = 0; sumLL[k] = 0; sumLR[k] = 0 }
                for (i, s) in samples.enumerated() {
                    // Floor the distance: inside ~0.7 m the far-field model
                    // breaks down and log10 would explode. The sample's own
                    // altitude (not its level's) carries the geometry.
                    let dz = hypZ.map { s.z - $0 } ?? 0
                    let dh = hypot(s.x - cx, s.y - cy)
                    let d = max(0.7, sqrt(dh * dh + dz * dz))
                    let L = 10 * log10(d)
                    logs[i] = L
                    let k = levels[i]
                    sumL[k] += L; sumLL[k] += L * L; sumLR[k] += L * s.rssi
                }
                // Pooled within-level slope: level intercepts absorbed, so
                // only how RSSI changes WITHIN each level constrains n.
                var wCov: CGFloat = 0, wVar: CGFloat = 0
                for k in 0..<levelCount where lvlN[k] > 0 {
                    let meanLk = sumL[k] / lvlN[k]
                    wCov += sumLR[k] - meanLk * lvlMeanR[k] * lvlN[k]
                    wVar += sumLL[k] - meanLk * sumL[k]
                }
                // Degenerate geometry (all samples equidistant from this
                // cell): slope unobservable — fall back to the prior n.
                var fitN: CGFloat
                if wVar / n > 0.01 {
                    fitN = -(wCov / wVar)
                } else {
                    fitN = nPrior
                }
                fitN = min(nMax, max(nMin, fitN))
                var p0Max = -CGFloat.greatestFiniteMagnitude
                for k in 0..<levelCount where lvlN[k] > 0 {
                    p0s[k] = lvlMeanR[k] + fitN * sumL[k] / lvlN[k]
                    p0Max = max(p0Max, p0s[k])
                }
                var sse: CGFloat = 0
                for (i, s) in samples.enumerated() {
                    let e = s.rssi - (p0s[levels[i]] - fitN * logs[i])
                    sse += e * e
                }
                sse += nPriorWeight * (fitN - nPrior) * (fitN - nPrior)
                // One-sided physical bound: a fit that claims the band is
                // LOUDER than free space at 1 m is explaining geometry with
                // impossible physics (the hot end of the P0/n ridge).
                let p0Excess = max(0, p0Max - p0Cap)
                sse += p0CapWeight * p0Excess * p0Excess
                let penalty = sse * nEff / (2 * rssiSigma * rssiSigma)
                let idx = row * cols + col
                penalties[idx] = penalty
                if penalty < minPenalty { minPenalty = penalty; bestIdx = idx }
            }
        }
        return (penalties, minPenalty, bestIdx)
    }

    /// Weighted mean + covariance of the posterior surface. With `near`/`far`
    /// set, only cells closer to `near` than to `far` count — the Voronoi
    /// split that keeps two mirror lobes from polluting each other's stats.
    private static func lobeStats(penalties: [CGFloat], minPenalty: CGFloat,
                                  x0: CGFloat, y0: CGFloat, cell: CGFloat,
                                  cols: Int, rows: Int,
                                  near: CGPoint?, far: CGPoint?)
        -> (mx: CGFloat, my: CGFloat, sxx: CGFloat, syy: CGFloat, sxy: CGFloat, weight: CGFloat) {
        func included(_ cx: CGFloat, _ cy: CGFloat) -> Bool {
            guard let near, let far else { return true }
            return hypot(cx - near.x, cy - near.y) <= hypot(cx - far.x, cy - far.y)
        }
        var wSum: CGFloat = 0, mx: CGFloat = 0, my: CGFloat = 0
        // Pass-1 weights are kept for pass 2 (same inputs → same bits; the
        // exp and the Voronoi test used to run twice per cell). 0 marks a
        // cell below the floor or outside the lobe's half.
        var weights = [CGFloat](repeating: 0, count: rows * cols)
        for row in 0..<rows {
            let cy = y0 + CGFloat(row) * cell
            for col in 0..<cols {
                let w = exp(-(penalties[row * cols + col] - minPenalty))
                if w < 1e-8 { continue }
                let cx = x0 + CGFloat(col) * cell
                guard included(cx, cy) else { continue }
                weights[row * cols + col] = w
                wSum += w; mx += w * cx; my += w * cy
            }
        }
        guard wSum > 0 else { return (0, 0, 0, 0, 0, 0) }
        mx /= wSum; my /= wSum
        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for row in 0..<rows {
            let cy = y0 + CGFloat(row) * cell
            for col in 0..<cols {
                let w = weights[row * cols + col]
                if w == 0 { continue }
                let cx = x0 + CGFloat(col) * cell
                sxx += w * (cx - mx) * (cx - mx)
                syy += w * (cy - my) * (cy - my)
                sxy += w * (cx - mx) * (cy - my)
            }
        }
        return (mx, my, sxx / wSum, syy / wSum, sxy / wSum, wSum)
    }

    /// Closed-form (n, P0 per level) fit with the band pinned at one
    /// position — same level-aware regression as `penaltySurface`.
    private static func pathLossFit(samples: [LocatorSample],
                                    levels: [Int], levelCount: Int,
                                    hypZ: CGFloat?,
                                    at p: CGPoint) -> (n: CGFloat, p0Levels: [CGFloat]) {
        let n = CGFloat(samples.count)
        var lvlN = [CGFloat](repeating: 0, count: levelCount)
        var lvlMeanR = [CGFloat](repeating: 0, count: levelCount)
        var sumL = [CGFloat](repeating: 0, count: levelCount)
        var sumLL = [CGFloat](repeating: 0, count: levelCount)
        var sumLR = [CGFloat](repeating: 0, count: levelCount)
        for (i, s) in samples.enumerated() {
            let dz = hypZ.map { s.z - $0 } ?? 0
            let dh = hypot(s.x - p.x, s.y - p.y)
            let L = 10 * log10(max(0.7, sqrt(dh * dh + dz * dz)))
            let k = levels[i]
            lvlN[k] += 1; lvlMeanR[k] += s.rssi
            sumL[k] += L; sumLL[k] += L * L; sumLR[k] += L * s.rssi
        }
        for k in 0..<levelCount where lvlN[k] > 0 { lvlMeanR[k] /= lvlN[k] }
        var wCov: CGFloat = 0, wVar: CGFloat = 0
        for k in 0..<levelCount where lvlN[k] > 0 {
            let meanLk = sumL[k] / lvlN[k]
            wCov += sumLR[k] - meanLk * lvlMeanR[k] * lvlN[k]
            wVar += sumLL[k] - meanLk * sumL[k]
        }
        var bestN = nPrior
        if wVar / n > 0.01 {
            bestN = min(nMax, max(nMin, -(wCov / wVar)))
        }
        var p0s = [CGFloat](repeating: 0, count: levelCount)
        for k in 0..<levelCount where lvlN[k] > 0 {
            p0s[k] = lvlMeanR[k] + bestN * sumL[k] / lvlN[k]
        }
        return (bestN, p0s)
    }

    // MARK: Mesh-assisted placement

    /// Rough band-to-band RSSI → meters for BNDN links. Unlike the direct
    /// solve there is no walked diversity to fit P0/n from, so this uses a
    /// FIXED typical curve — the result is honest only with a large ellipse,
    /// which the caller gets.
    static func meshLinkDistance(rssi: Int) -> CGFloat {
        let p0: CGFloat = -55, n: CGFloat = 3.0
        let d = pow(10, (p0 - CGFloat(rssi)) / (10 * n))
        return min(30, max(0.5, d))
    }

    /// Place a band that has no usable direct samples from ≥2 confidently
    /// located neighbours (Gauss-Newton on range residuals). Returns nil when
    /// the geometry doesn't converge.
    static func trilaterate(id: String,
                            anchors: [(position: CGPoint, distance: CGFloat)]) -> BandLocationEstimate? {
        guard anchors.count >= 2 else { return nil }
        // Start at the anchor centroid pushed slightly off-center so two
        // coincident anchors can't produce a zero Jacobian.
        var px = anchors.reduce(CGFloat(0)) { $0 + $1.position.x } / CGFloat(anchors.count) + 0.1
        var py = anchors.reduce(CGFloat(0)) { $0 + $1.position.y } / CGFloat(anchors.count) + 0.1

        for _ in 0..<12 {
            var jtj00: CGFloat = 1e-3, jtj01: CGFloat = 0, jtj11: CGFloat = 1e-3
            var jtr0: CGFloat = 0, jtr1: CGFloat = 0
            for a in anchors {
                let dx = px - a.position.x, dy = py - a.position.y
                let d = max(0.2, hypot(dx, dy))
                let r = d - a.distance
                let ux = dx / d, uy = dy / d
                jtj00 += ux * ux; jtj01 += ux * uy; jtj11 += uy * uy
                jtr0 += ux * r;  jtr1 += uy * r
            }
            let det = jtj00 * jtj11 - jtj01 * jtj01
            guard abs(det) > 1e-9 else { return nil }
            let sx = (jtj11 * jtr0 - jtj01 * jtr1) / det
            let sy = (jtj00 * jtr1 - jtj01 * jtr0) / det
            px -= sx; py -= sy
            if hypot(sx, sy) < 0.05 { break }
        }

        var rms: CGFloat = 0
        for a in anchors {
            let r = hypot(px - a.position.x, py - a.position.y) - a.distance
            rms += r * r
        }
        rms = sqrt(rms / CGFloat(anchors.count))
        // Two anchors leave a mirror pair across the anchor baseline — flag it.
        let sigma = max(6, rms * 1.5)
        return BandLocationEstimate(
            id: id,
            position: CGPoint(x: px, y: py),
            sigmaMajor: sigma,
            sigmaMinor: sigma,
            orientation: 0,
            sampleCount: anchors.count,
            isAmbiguous: anchors.count < 3,
            viaMesh: true,
            fittedPathLoss: 3.0,
            fittedP0: -55
        )
    }
}
