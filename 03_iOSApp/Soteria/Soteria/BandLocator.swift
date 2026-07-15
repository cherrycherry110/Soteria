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
    let rssi: CGFloat      // dBm (negative)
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

    /// Scale from 1-σ axes to the 95 % probability ellipse. In 2-D a 1-σ
    /// ellipse covers only ~39 % of the mass (not 68 % — that's the 1-D
    /// number), so quoting it as "the search area" was quietly optimistic.
    /// √(−2·ln 0.05) ≈ 2.448.
    static let k95: CGFloat = 2.448

    /// Radius to quote to the operator ("search within X m"): the 95 % radius.
    var confidenceRadius: CGFloat { max(Self.k95 * sigmaMajor, 1) }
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

        let meanR = samples.reduce(CGFloat(0)) { $0 + $1.rssi } / n
        let nEff = min(1, effectiveNCap / n)

        // Pass 1: per-cell penalty = scaled SSE of the best closed-form
        // (P0, n) fit at that cell.
        let (penalties, minPenalty, bestIdx) = penaltySurface(
            samples: samples, meanR: meanR, nEff: nEff,
            x0: x0, y0: y0, cell: cell, cols: cols, rows: rows)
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
                samples: samples, meanR: meanR, nEff: nEff,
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

        // The winning cell's actual (P0, n) fit — for the report fields and
        // for the change detection below.
        let (bestN, bestP0) = pathLossFit(samples: samples, meanR: meanR, at: fineBest)

        // Change detection: a static band's newest residuals stay small in
        // MAGNITUDE; a band that moved leaves the stale fit mispredicting
        // every new vantage — loud here, quiet there — so the mean |resid|
        // rises even when the signed mean cancels (see the tuning note on
        // recentBiasThreshold; the signed form missed a real 16 m move
        // completely). Evaluated on the RAW newest samples (the fit's
        // stride-thinning must not hide them).
        var recentMismatch = false
        let k = min(recentWindow, rawSamples.count / 3)
        if k >= 6, rawSamples.count >= recentMinSamples {
            var dev: CGFloat = 0
            for s in rawSamples.suffix(k) {
                let d = max(0.7, hypot(s.x - fineBest.x, s.y - fineBest.y))
                dev += abs(s.rssi - (bestP0 - bestN * 10 * log10(d)))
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
            secondaryPosition: secondary
        )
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
    private static func penaltySurface(samples: [LocatorSample], meanR: CGFloat,
                                       nEff: CGFloat, x0: CGFloat, y0: CGFloat,
                                       cell: CGFloat, cols: Int, rows: Int)
        -> (penalties: [CGFloat], minPenalty: CGFloat, bestIdx: Int) {
        let n = CGFloat(samples.count)
        var penalties = [CGFloat](repeating: 0, count: cols * rows)
        var minPenalty = CGFloat.greatestFiniteMagnitude
        var bestIdx = 0
        var logs = [CGFloat](repeating: 0, count: samples.count)
        for row in 0..<rows {
            let cy = y0 + CGFloat(row) * cell
            for col in 0..<cols {
                let cx = x0 + CGFloat(col) * cell
                // Regression of rssi on L = 10·log10(distance): slope −n,
                // intercept P0.
                var sumL: CGFloat = 0, sumLL: CGFloat = 0, sumLR: CGFloat = 0
                for (i, s) in samples.enumerated() {
                    // Floor the distance: inside ~0.7 m the far-field model
                    // breaks down and log10 would explode.
                    let d = max(0.7, hypot(s.x - cx, s.y - cy))
                    let L = 10 * log10(d)
                    logs[i] = L
                    sumL += L; sumLL += L * L; sumLR += L * s.rssi
                }
                let meanL = sumL / n
                let varL = sumLL / n - meanL * meanL
                // Degenerate geometry (all samples equidistant from this
                // cell): slope unobservable — fall back to the prior n.
                var fitN: CGFloat
                if varL > 0.01 {
                    let cov = sumLR / n - meanL * meanR
                    fitN = -(cov / varL)
                } else {
                    fitN = nPrior
                }
                fitN = min(nMax, max(nMin, fitN))
                let p0 = meanR + fitN * meanL
                var sse: CGFloat = 0
                for (i, s) in samples.enumerated() {
                    let e = s.rssi - (p0 - fitN * logs[i])
                    sse += e * e
                }
                sse += nPriorWeight * (fitN - nPrior) * (fitN - nPrior)
                // One-sided physical bound: a fit that claims the band is
                // LOUDER than free space at 1 m is explaining geometry with
                // impossible physics (the hot end of the P0/n ridge).
                let p0Excess = max(0, p0 - p0Cap)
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
        for row in 0..<rows {
            let cy = y0 + CGFloat(row) * cell
            for col in 0..<cols {
                let w = exp(-(penalties[row * cols + col] - minPenalty))
                if w < 1e-8 { continue }
                let cx = x0 + CGFloat(col) * cell
                guard included(cx, cy) else { continue }
                wSum += w; mx += w * cx; my += w * cy
            }
        }
        guard wSum > 0 else { return (0, 0, 0, 0, 0, 0) }
        mx /= wSum; my /= wSum
        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for row in 0..<rows {
            let cy = y0 + CGFloat(row) * cell
            for col in 0..<cols {
                let w = exp(-(penalties[row * cols + col] - minPenalty))
                if w < 1e-8 { continue }
                let cx = x0 + CGFloat(col) * cell
                guard included(cx, cy) else { continue }
                sxx += w * (cx - mx) * (cx - mx)
                syy += w * (cy - my) * (cy - my)
                sxy += w * (cx - mx) * (cy - my)
            }
        }
        return (mx, my, sxx / wSum, syy / wSum, sxy / wSum, wSum)
    }

    /// Closed-form (n, P0) fit with the band pinned at one position.
    private static func pathLossFit(samples: [LocatorSample], meanR: CGFloat,
                                    at p: CGPoint) -> (n: CGFloat, p0: CGFloat) {
        let n = CGFloat(samples.count)
        var sumL: CGFloat = 0, sumLL: CGFloat = 0, sumLR: CGFloat = 0
        for s in samples {
            let L = 10 * log10(max(0.7, hypot(s.x - p.x, s.y - p.y)))
            sumL += L; sumLL += L * L; sumLR += L * s.rssi
        }
        let meanL = sumL / n
        let varL = sumLL / n - meanL * meanL
        var bestN = nPrior
        if varL > 0.01 {
            bestN = min(nMax, max(nMin, -((sumLR / n - meanL * meanR) / varL)))
        }
        return (bestN, meanR + bestN * meanL)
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
