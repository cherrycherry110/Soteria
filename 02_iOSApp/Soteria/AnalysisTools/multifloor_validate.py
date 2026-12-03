"""v1.3 (multi-floor level model) validation — the regression baseline for any
future BandLocator change, replayed against ALL FIVE field logs.

THE PROBLEM (user report, 2026-07-24): with bands spread over two storeys the
2-D solver broke down. RSSI at the same (x, y) differs by 10-17 dB depending on
which floor the PHONE is on (measured below), so an operator changing floors
mid-survey violates the "attenuation is constant, lands in P0 and cancels"
assumption. On the 2026-07-24_1601 log the level-blind fit's residuals blew
past the movement detector and falsely ADOPTED a ~9 m-off recent fix for
1DC29A (the app logged `moved-confirmed 9.0 m` at t=124.7 with no band having
moved), sigma ballooned to 10-16 m on two bands, and mismatch-static /
signal-shifted events flooded from t=124 onward.

WHAT SHIPPED in v1.3 (variant "B2" here; all replay-validated in this file):

1. LEVEL CLUSTERING - sample altitudes (LocatorSample.z, from ARKit) are
   dwell-clustered into discrete walk levels (0.5 m bins, claim +-0.8 m,
   min 6 samples/level, >=1.6 m separation). Stair-transition samples attach
   to the nearest level; their geometry stays honest (distance always uses
   the sample's own z).
2. PER-LEVEL INTERCEPTS - each level gets its own intercept (P0 + slab
   attenuation, exact OLS fixed effects / within transformation); the slope n
   stays pooled across levels. The slab loss cancels the same way constant
   rubble attenuation always has. P0 cap applies to the LOUDEST level (the
   band's own floor).
3. FLOOR HYPOTHESIS - one grid pass per hypothesised band level with the
   vertical offset |z_sample - z_level| inside the distance; minimum penalty
   wins and names the victim's floor (BandLocationEstimate.levelZ).
4. The movement detector's recent-window statistic predicts each raw sample
   with ITS level's intercept - floor changes no longer read as moves.

RESULTS on 2026-07-24_1601 (two bands per floor, phone lower -> upper at
t~=70; ground truth = own-floor peak vantage; "v4.5" = shipped 2-D solver):

  band    floor  v4.5 err/sig/jit      B2 err/sig/jit     slab (own-fit resid)
  1DC29A  lower  0.5 / 1.3 / 0.22     1.1 / 1.1 / 0.07        -13.8 dB
  7449FB  lower  5.3 / 10.7 / 0.60    2.8 / 2.6 / 0.19        -11.1 dB
  759F06  upper  1.3 / 16.4 / 1.39    2.9 / 5.3 / 0.35        -16.9 dB
  F9B86B  upper  1.0 / 2.2 / 0.56     1.7 / 1.5 / 0.39         -9.9 dB

  v4.5's two good-looking final errors sit on sigma 16.4/2.2 with jitter
  1.39/0.56 - the mean happened to wander past the truth; mid-log (t=140) it
  was 4.9/0.3 m off. B2 is uniformly stable, and sigma 10.7 -> 2.6 keeps
  7449FB inside the <=20 m 95% localization gate instead of delocalizing.
  Movement machinery (sim at real solve cadence): v4.5 false-ADOPTs 1DC29A
  (9.6 m) and 759F06 (8.1 m) + hint floods; B2 adopts NOTHING (a few
  marginal 7.1-8.5 dB re-walk HINTs remain on 759F06 - harmless tier, the
  position-space confirm firewall held). Floor hypothesis: correct for all
  four bands, stable over the last 10 solves.

  Detector threshold stays 7 dB: the REAL 1536 move runs 7.0-9.4 dB - any
  raise that killed the residual hints would also blind real moves.

VARIANT "B1" (per-level intercepts only, horizontal distance, no hypothesis)
was measured too: fully clean detector, but worse err on 3/4 bands than B2
and no floor output. B2 accepted.

SINGLE-LEVEL EQUIVALENCE: with one level the B2 arithmetic reduces exactly to
the v4.5 regression; part D verifies bit-identical solves on all four
2026-07-13 logs (worst deviation printed - must be 0.000000).

Run (needs numpy):  python multifloor_validate.py   (takes a few minutes)
On Windows, prepend PYTHONIOENCODING=utf-8.
"""
import json, math, collections, os
import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
LOGS = {
    '1325': os.path.join(_HERE, 'FieldLogs', 'Soteria-SurveyLog_2026-07-13_1325.jsonl'),
    '1347': os.path.join(_HERE, 'FieldLogs', 'Soteria-SurveyLog_2026-07-13_1347.jsonl'),
    '1536': os.path.join(_HERE, 'FieldLogs', 'Soteria-SurveyLog_2026-07-13_1536.jsonl'),
    '1544': os.path.join(_HERE, 'FieldLogs', 'Soteria-SurveyLog_2026-07-13_1544.jsonl'),
}
MULTIFLOOR = os.path.join(_HERE, 'FieldLogs', 'Soteria-SurveyLog_2026-07-24_1601.jsonl')
LOWER = {'1DC29A', '7449FB'}   # ground truth: bands laid on the lower floor
UPPER = {'759F06', 'F9B86B'}   # ... and on the upper floor

def load(p): return [json.loads(l) for l in open(p, encoding='utf-8')]

def buffer_at(rows, upto_t, drop_before=None):
    """Engine-buffer reconstruction (append/merge semantics, cap 8) incl. z."""
    samples = []; weight = 1.0
    for r in rows:
        if r['t'] > upto_t: break
        if drop_before is not None and r['t'] < drop_before: continue
        if r['act'] == 'append':
            samples.append([r['x'], r['y'], float(r['rssi']), r.get('z', 0.0), r['t']])
            weight = 1.0
        elif r['act'] == 'merge' and samples:
            w = min(8.0, weight)
            samples[-1][2] = (samples[-1][2]*w + r['rssi'])/(w+1)
            weight = w+1
    return samples

def cluster_levels(z, min_pop=6, sep=1.6):
    """Mirror of BandLocator.clusterLevels (greedy dwell clustering)."""
    z = np.asarray(z)
    centers = []
    unclaimed = np.ones(len(z), bool)
    while unclaimed.sum() >= min_pop:
        zz = z[unclaimed]
        bins = np.round(zz / 0.5).astype(int)
        vals, counts = np.unique(bins, return_counts=True)
        b = vals[np.argmax(counts)]
        near = unclaimed & (np.abs(z - b*0.5) <= 0.8)
        if near.sum() < min_pop: break
        c = z[near].mean()
        if all(abs(c - c0) >= sep for c0 in centers):
            centers.append(c)
        unclaimed &= ~near
    if not centers: centers = [float(np.median(z))]
    centers = sorted(centers)
    assign = np.argmin(np.abs(z[:, None] - np.array(centers)[None, :]), axis=1)
    return np.array(centers), assign

def solve(buf, variant='B2', margin=25.0):
    """Grid-solve replica. 'v45' = shipped 2-D; 'B1' = level intercepts only;
    'B2' = shipped v1.3 (intercepts + floor hypothesis)."""
    if buf is None or len(buf) < 8: return None
    raw = np.array([[s[0], s[1], s[2], s[3]] for s in buf])
    stride = max(1, len(raw)//160)
    s = raw[::stride]; N = len(s)
    if math.hypot(s[:,0].max()-s[:,0].min(), s[:,1].max()-s[:,1].min()) < 3: return None
    x0, x1 = s[:,0].min()-margin, s[:,0].max()+margin
    y0, y1 = s[:,1].min()-margin, s[:,1].max()+margin
    cell = max(1.0, max(x1-x0, y1-y0)/96)
    cols = int((x1-x0)/cell)+1; rows_ = int((y1-y0)/cell)+1
    cx = x0 + np.arange(cols)*cell; cy = y0 + np.arange(rows_)*cell
    gx, gy = np.meshgrid(cx, cy)
    dx = gx[...,None]-s[:,0]; dy = gy[...,None]-s[:,1]
    d2 = np.hypot(dx, dy)
    r = s[:,2]; z = s[:,3]
    nEff = min(1.0, 30.0/N)

    if variant == 'v45':
        centers = np.array([0.0]); assign = np.zeros(N, int)
        hyps = [None]
    else:
        centers, assign = cluster_levels(z)
        hyps = [None] if (variant == 'B1' or len(centers) == 1) else list(centers)

    best = None
    for hz in hyps:
        d = np.maximum(0.7, d2 if hz is None else np.sqrt(d2**2 + (z - hz)**2))
        L = 10*np.log10(d)
        if len(centers) == 1:
            meanR = r.mean(); meanL = L.mean(axis=2)
            varL = (L**2).mean(axis=2)-meanL**2
            cov = (L*r).mean(axis=2)-meanL*meanR
            fitN = np.clip(np.where(varL > 0.01, -cov/np.maximum(varL,1e-9), 2.7), 1.5, 5.0)
            p0 = meanR + fitN*meanL
            resid = r - (p0[...,None]-fitN[...,None]*L)
            sse = (resid**2).sum(axis=2) + 24*(fitN-2.7)**2
            sse = sse + 24*np.maximum(0.0, p0-(-45.0))**2
            p0levels = [p0]
        else:
            wcov = 0.0; wvar = 0.0; lstats = []
            for li in range(len(centers)):
                m = assign == li
                nl = m.sum(); Ll = L[..., m]; Rl = r[m]
                mLl = Ll.mean(axis=2); mRl = Rl.mean()
                lstats.append((m, nl, mLl, mRl))
                wcov = wcov + nl*((Ll*Rl).mean(axis=2) - mLl*mRl)
                wvar = wvar + nl*((Ll**2).mean(axis=2) - mLl**2)
            fitN = np.clip(np.where(wvar/N > 0.01, -wcov/np.maximum(wvar,1e-9), 2.7),
                           1.5, 5.0)
            sse = 24*(fitN-2.7)**2
            p0levels = []
            for (m, nl, mLl, mRl) in lstats:
                p0l = mRl + fitN*mLl
                p0levels.append(p0l)
                resid = r[m] - (p0l[...,None] - fitN[...,None]*L[..., m])
                sse = sse + (resid**2).sum(axis=2)
            p0max = np.stack(p0levels).max(axis=0)
            sse = sse + 24*np.maximum(0.0, p0max-(-45.0))**2
        pen = sse*nEff/(2*36.0)
        if best is None or pen.min() < best[0].min() - 1e-12:
            best = (pen, fitN, p0levels, hz, centers)

    pen, fitN, p0levels, hz, centers = best
    w = np.exp(-(pen-pen.min())); w[w<1e-8]=0; W=w.sum()
    mx=(w*gx).sum()/W; my=(w*gy).sum()/W
    sxx=(w*(gx-mx)**2).sum()/W; syy=(w*(gy-my)**2).sum()/W; sxy=(w*(gx-mx)*(gy-my)).sum()/W
    tr=sxx+syy; det=sxx*syy-sxy*sxy; disc=math.sqrt(max(0,tr*tr/4-det))
    bi = np.unravel_index(np.argmin(pen), pen.shape)
    return dict(x=mx, y=my, sig=max(0.8, math.sqrt(max(0,tr/2+disc))),
                n=float(fitN[bi]), p0s=[float(p[bi]) for p in p0levels],
                hyp=hz, centers=list(centers))

def predict(o, x, y, zz):
    """Model-predicted rssi at a raw-sample position, level-aware."""
    centers = o['centers']
    li = int(np.argmin([abs(zz - c) for c in centers])) if len(centers) > 1 else 0
    if o['hyp'] is not None:
        d = max(0.7, math.sqrt((x-o['x'])**2 + (y-o['y'])**2 + (zz-o['hyp'])**2))
    else:
        d = max(0.7, math.hypot(x-o['x'], y-o['y']))
    return o['p0s'][li] - 10*o['n']*math.log10(d)

def peak_vantage(recs, band, zmin=None, zmax=None, t0=0, t1=1e9, win=5.0):
    """Closest-approach pseudo-truth, optionally restricted to one floor."""
    pts = [(r['t'], r['x'], r['y'], float(r['rssi'])) for r in recs
           if r['type'] == 'rssi' and r['band'] == band
           and r['act'] in ('append', 'merge') and t0 <= r['t'] <= t1
           and (zmin is None or r.get('z', 0.0) >= zmin)
           and (zmax is None or r.get('z', 0.0) <= zmax)]
    if len(pts) < 10: return None
    tsl = np.array([p[0] for p in pts]); best = None
    for (t, x, y, _) in pts:
        m = np.abs(tsl - t) <= win/2
        v = np.mean([pts[j][3] for j in np.where(m)[0]])
        if best is None or v > best[0]: best = (v, x, y, t)
    return best

def detector_sim(recs, band, solve_times, variant, thresh=7.0, hint_streak=3,
                 mat_count=30, mat_age=120.0):
    """v4.5 engine movement machinery at real solve cadence, variant-aware."""
    rows = [r for r in recs if r['type'] == 'rssi' and r['band'] == band]
    if not rows: return []
    t_first = rows[0]['t']
    raws_t = [(r['t'], r['x'], r['y'], float(r['rssi']), r.get('z', 0.0))
              for r in rows if r['act'] in ('append','merge')]
    streak = 0; drop_before = None; events = []
    for t in solve_times:
        buf = buffer_at(rows, t, drop_before)
        o = solve(buf, variant=variant)
        if o is None: continue
        nraw = [rr for rr in raws_t if rr[0] <= t and (drop_before is None or rr[0] >= drop_before)]
        if len(nraw) < mat_count or (t - t_first) < mat_age: continue
        k = min(12, len(nraw)//3)
        if k < 6: continue
        stat = float(np.mean([abs(v - predict(o, x, y, zz))
                              for (_, x, y, v, zz) in nraw[-k:]]))
        if stat > thresh: streak += 1
        else: streak = 0; continue
        if streak >= 2:
            rec30 = buf[-30:]
            orec = solve(rec30, variant=variant) if len(rec30) >= 8 else None
            if orec is not None:
                dd = math.hypot(orec['x']-o['x'], orec['y']-o['y'])
                if dd > max(3.0, 1.5*o['sig'] + 3.0):
                    events.append(('ADOPT', t, dd)); drop_before = rec30[0][4]; streak = 0
                elif streak >= hint_streak:
                    events.append(('HINT', t, dd)); streak = 0
            elif streak >= 5:
                events.append(('RELOCATE', t, 0)); streak = 0
    return events

if __name__ == '__main__':
    recs = load(MULTIFLOOR)
    tmax = recs[-1]['t']
    solve_ts = collections.defaultdict(list)
    for r in recs:
        if r['type'] == 'solve' and not r.get('viaMesh'):
            solve_ts[r['band']].append(r['t'])

    print("=== A) two-floor log: causal replay, v4.5 vs B1 vs B2 ===")
    truths = {}
    for band in sorted(solve_ts):
        p = (peak_vantage(recs, band, zmax=1.5) if band in LOWER
             else peak_vantage(recs, band, zmin=1.5))
        if p: truths[band] = (p[1], p[2])
    for band in sorted(solve_ts):
        ts = solve_ts[band]
        times = ts[::3]
        if times and times[-1] != ts[-1]: times.append(ts[-1])
        rows_b = [r for r in recs if r['type'] == 'rssi' and r['band'] == band]
        truth = truths.get(band)
        floor = 'LOWER' if band in LOWER else 'UPPER'
        print(f"--- {band} ({floor} floor) ---")
        for variant in ['v45', 'B1', 'B2']:
            tr = []; hyp_last = None
            for t in times:
                o = solve(buffer_at(rows_b, t), variant=variant)
                if o:
                    tr.append((t, o['x'], o['y'], o['sig']))
                    if o['hyp'] is not None: hyp_last = o['hyp']
            if len(tr) < 5: continue
            fx, fy, fsig = tr[-1][1], tr[-1][2], tr[-1][3]
            err = math.hypot(fx-truth[0], fy-truth[1]) if truth else float('nan')
            late = [e for e in tr if e[0] > tmax*0.4]
            jit = np.mean([math.hypot(b[1]-a[1], b[2]-a[2])
                           for a, b in zip(late, late[1:])]) if len(late) > 1 else float('nan')
            hyptxt = f" | floor hyp z={hyp_last:5.2f}" if hyp_last is not None else ""
            print(f"  {variant:4s} ERR {err:5.1f} m | sig {fsig:5.2f} | jit {jit:5.2f}{hyptxt}")

    print("\n=== B) movement machinery (no band moved - every event is FALSE) ===")
    for band in sorted(solve_ts):
        for variant in ['v45', 'B2']:
            ev = detector_sim(recs, band, solve_ts[band], variant)
            txt = ", ".join(f"{e[0]}@t={e[1]:.0f}({e[2]:.1f}m)" for e in ev) if ev else "clean"
            print(f"  {band} {variant:4s}: {txt}")

    print("\n=== C) real move must still be caught (1536/B88E6A, moved ~210 s) ===")
    recs36 = load(LOGS['1536'])
    sts36 = [r['t'] for r in recs36 if r['type'] == 'solve'
             and r.get('band') == 'B88E6A' and not r.get('viaMesh')]
    ev = detector_sim(recs36, 'B88E6A', sts36, 'B2')
    print("  B2: " + (", ".join(f"{e[0]}@t={e[1]:.0f}" for e in ev) if ev else "MISSED - regression!"))

    print("\n=== D) single-level equivalence: B2 == v4.5 on all four 2026-07-13 logs ===")
    worst = 0.0
    for logname, path in LOGS.items():
        recs_o = load(path)
        sts = collections.defaultdict(list)
        for r in recs_o:
            if r['type'] == 'solve' and not r.get('viaMesh'):
                sts[r['band']].append(r['t'])
        for band, ts in sorted(sts.items()):
            rows_b = [r for r in recs_o if r['type'] == 'rssi' and r['band'] == band]
            for t in ts[::6]:
                buf = buffer_at(rows_b, t)
                a = solve(buf, variant='v45')
                b = solve(buf, variant='B2')
                if (a is None) != (b is None):
                    print(f"  {logname}/{band} t={t:.0f}: presence mismatch!"); continue
                if a is None: continue
                worst = max(worst, math.hypot(a['x']-b['x'], a['y']-b['y']),
                            abs(a['sig']-b['sig']))
    print(f"  worst |pos| or |sig| deviation: {worst:.6f} m (must be 0.000000)")
