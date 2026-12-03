"""v4.5 validation — the P0 physical cap + the redesigned movement detector,
replayed against ALL FOUR field logs. This is the regression baseline for any
future BandLocator/movement change (supersedes v44_validate.py as the config
of record; that script stays as the v4.3-vs-v4.4 historical comparison).

What shipped in v4.5 (all replay-validated here):

1. P0 CAP — one-sided soft penalty `24·max(0, P0+45)²` in the per-cell SSE.
   A fit claiming the band is louder than free space at 1 m is explaining
   geometry with impossible physics (the hot end of the (P0, n) ridge; fits
   of P0 −21…−38 dBm were observed on the 2026-07-13 free-field logs and
   dragged estimates 10–22 m off). Rubble only LOWERS P0, so the bound is
   physically safe. Results: 1544/759F06 error 22.1 → 9.9 m, 1536 moved band
   13.7 → 8.3 m, jitter roughly halved on the bad cases, zero regressions on
   any of the 16 band-log cases (healthy fits all have P0 ≤ −51).

2. MOVEMENT DETECTOR — statistic switched signed-mean → mean-ABSOLUTE
   residual (newest ≤12 raw vs whole-history fit, ≥30 samples, threshold
   7 dB). Ground truth (1536: a band carried ~16 m sideways at t≈210 s)
   proved the signed mean cancels for lateral moves: 0 flags on every solve,
   while mean-abs runs 9–17 dB for 100 s. Engine side: evidence-age gate
   (120 s) kills convergence-phase false flags; adopt gate no longer adds
   σ_recent (a quiet band's recent σ ≈ 15 m made relocation unattainable);
   sustained agreeing streak (≥3) now raises a "re-walk to verify" hint
   (signalShifted) instead of staying silent — position-space cannot
   distinguish "moved and absorbed" from "shadowed", so nothing relocates
   automatically on that path.

TESTED AND REJECTED on these same logs (do not reintroduce without new
evidence — each looked good end-of-log or on paper and regressed causally):
- Always-on peak-anchor term (pin fit to the strongest smoothed vantage):
  spectacular at end-of-log (759F06 → 0.1 m) but the causal mid-run "peak so
  far" is often not the true closest approach — 1544/759F06 err 9.9→24.9 m,
  overconfidence and jitter up everywhere. Root cause it targeted (the flat
  effN cap diluting near-peak evidence) is real; this cure isn't.
- Peak-consistency lobe selection: the 4-nat saddle test shows the failures
  are broad SINGLE lobes, not twin lobes (bimodal ≈ 0 across all logs) —
  there is nothing to select between.
- Frozen 30–60 s detector reference fit: floods hints during legitimate
  early convergence (every young fit changes fast) and caused false ADOPTs.

GROUND-TRUTH METHOD for the two new logs: the "peak vantage" — the trail
point where a band's 5 s-smoothed RSSI peaked ≈ the closest approach. In
log 1544 (four bands laid in a straight line) the four peak vantages are
collinear to 0.0–0.4 m, validating the method. 1536's moved band uses its
post-move (t>215 s) peak.

Run (needs numpy):  python v45_validate.py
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
# 1536: B88E6A was physically moved next to 444D7A at t≈210 s.
MOVED = ('1536', 'B88E6A')

def load(p): return [json.loads(l) for l in open(p, encoding='utf-8')]

def buffer_at(rows, upto_t, drop_before=None):
    """Engine-buffer reconstruction (append/merge semantics, cap 8)."""
    samples = []; weight = 1.0
    for r in rows:
        if r['t'] > upto_t: break
        if drop_before is not None and r['t'] < drop_before: continue
        if r['act'] == 'append':
            samples.append([r['x'], r['y'], float(r['rssi']), r['t']]); weight = 1.0
        elif r['act'] == 'merge' and samples:
            w = min(8.0, weight)
            samples[-1][2] = (samples[-1][2]*w + r['rssi'])/(w+1)
            weight = w+1
    return samples

def solve(buf, p0cap=-45.0, margin=25.0):
    """v4.5 grid solve replica. p0cap=None reproduces v4.3/v4.4 scoring."""
    if buf is None or len(buf) < 8: return None
    raw = np.array([[s[0], s[1], s[2]] for s in buf])
    stride = max(1, len(raw)//160)
    s = raw[::stride]; N = len(s)
    if math.hypot(s[:,0].max()-s[:,0].min(), s[:,1].max()-s[:,1].min()) < 3: return None
    x0, x1 = s[:,0].min()-margin, s[:,0].max()+margin
    y0, y1 = s[:,1].min()-margin, s[:,1].max()+margin
    cell = max(1.0, max(x1-x0, y1-y0)/96)
    cols = int((x1-x0)/cell)+1; rows = int((y1-y0)/cell)+1
    cx = x0 + np.arange(cols)*cell; cy = y0 + np.arange(rows)*cell
    gx, gy = np.meshgrid(cx, cy)
    dx = gx[...,None]-s[:,0]; dy = gy[...,None]-s[:,1]
    d = np.maximum(0.7, np.hypot(dx, dy)); L = 10*np.log10(d); r = s[:,2]
    meanR = r.mean(); meanL = L.mean(axis=2); varL = (L**2).mean(axis=2)-meanL**2
    cov = (L*r).mean(axis=2)-meanL*meanR
    fitN = np.clip(np.where(varL > 0.01, -cov/np.maximum(varL,1e-9), 2.7), 1.5, 5.0)
    p0 = meanR + fitN*meanL
    resid = r - (p0[...,None]-fitN[...,None]*L)
    sse = (resid**2).sum(axis=2) + 24*(fitN-2.7)**2
    if p0cap is not None:
        sse = sse + 24*np.maximum(0.0, p0-p0cap)**2
    pen = sse*min(1.0, 30.0/N)/(2*36.0)
    w = np.exp(-(pen-pen.min())); w[w<1e-8]=0; W=w.sum()
    mx=(w*gx).sum()/W; my=(w*gy).sum()/W
    sxx=(w*(gx-mx)**2).sum()/W; syy=(w*(gy-my)**2).sum()/W; sxy=(w*(gx-mx)*(gy-my)).sum()/W
    tr=sxx+syy; det=sxx*syy-sxy*sxy; disc=math.sqrt(max(0,tr*tr/4-det))
    bi = np.unravel_index(np.argmin(pen), pen.shape)
    return dict(x=mx, y=my, sig=max(0.8, math.sqrt(max(0,tr/2+disc))),
                n=float(fitN[bi]), p0=float(p0[bi]))

def peak_vantage(recs, band, t0=0, t1=1e9, win=5.0):
    """Closest-approach pseudo-truth: trail point of max 5 s-smoothed RSSI."""
    pts = [(r['t'], r['x'], r['y'], float(r['rssi'])) for r in recs
           if r['type'] == 'rssi' and r['band'] == band and t0 <= r['t'] <= t1]
    if len(pts) < 10: return None
    tsl = np.array([p[0] for p in pts]); best = None
    for (t, x, y, _) in pts:
        m = np.abs(tsl - t) <= win/2
        v = np.mean([pts[j][3] for j in np.where(m)[0]])
        if best is None or v > best[0]: best = (v, x, y, t)
    return best

def metrics(tr, tmax):
    if len(tr) < 5: return None
    fx, fy = tr[-1][1], tr[-1][2]
    after50 = [e for e in tr if e[0] > 50]
    conv50 = np.mean([math.hypot(e[1]-fx, e[2]-fy) for e in after50]) if after50 else float('nan')
    late = [e for e in tr if e[0] > tmax*0.4]
    jit = np.mean([math.hypot(b[1]-a[1], b[2]-a[2]) for a, b in zip(late, late[1:])]) if len(late) > 1 else float('nan')
    over = [e for e in tr if e[0] > 60]
    overconf = np.mean([1.0 if math.hypot(e[1]-fx, e[2]-fy) > 2*e[3] else 0.0 for e in over]) if over else float('nan')
    return dict(conv50=conv50, sig_final=tr[-1][3], jitter=jit, overconf=overconf, fx=fx, fy=fy)

def detector_sim(recs, band, solve_times, thresh=7.0, hint_streak=3,
                 mat_count=30, mat_age=120.0):
    """v4.5 engine movement machinery at the app's real solve cadence."""
    rows = [r for r in recs if r['type'] == 'rssi' and r['band'] == band]
    if not rows: return []
    t_first = rows[0]['t']
    raws_t = [(r['t'], r['x'], r['y'], float(r['rssi'])) for r in rows
              if r['act'] in ('append','merge')]
    streak = 0; drop_before = None; events = []
    for t in solve_times:
        buf = buffer_at(rows, t, drop_before)
        o = solve(buf)
        if o is None: continue
        nraw = [rr for rr in raws_t if rr[0] <= t and (drop_before is None or rr[0] >= drop_before)]
        if len(nraw) < mat_count or (t - t_first) < mat_age: continue
        k = min(12, len(nraw)//3)
        if k < 6: continue
        stat = float(np.mean([abs(v - (o['p0'] - 10*o['n']*math.log10(
            max(0.7, math.hypot(x-o['x'], y-o['y'])))))
            for (_, x, y, v) in nraw[-k:]]))
        if stat > thresh: streak += 1
        else: streak = 0; continue
        if streak >= 2:
            rec30 = buf[-30:]
            orec = solve(rec30) if len(rec30) >= 8 else None
            if orec is not None:
                dd = math.hypot(orec['x']-o['x'], orec['y']-o['y'])
                if dd > max(3.0, 1.5*o['sig'] + 3.0):
                    events.append(('ADOPT', t)); drop_before = rec30[0][3]; streak = 0
                elif streak >= hint_streak:
                    events.append(('HINT', t)); streak = 0
            elif streak >= 5:
                events.append(('RELOCATE', t)); streak = 0
    return events

if __name__ == '__main__':
    print("=== A) solver metrics: v4.4 scoring (no cap) vs v4.5 (P0 cap -45) ===")
    for logname, path in LOGS.items():
        recs = load(path)
        tmax = recs[-1]['t']
        solve_ts = collections.defaultdict(list)
        for r in recs:
            if r['type'] == 'solve' and not r.get('viaMesh'):
                solve_ts[r['band']].append(r['t'])
        print(f"----- log {logname} -----")
        for band, ts in sorted(solve_ts.items()):
            times = ts[::3]
            if times and times[-1] != ts[-1]: times.append(ts[-1])
            truth = None
            if logname in ('1536', '1544'):
                p = (peak_vantage(recs, band, 215, 1e9) if (logname, band) == MOVED
                     else peak_vantage(recs, band))
                truth = (p[1], p[2]) if p else None
            rows_b = [r for r in recs if r['type'] == 'rssi' and r['band'] == band]
            for name, cap in [('v4.4', None), ('v4.5', -45.0)]:
                tr = []
                for t in times:
                    o = solve(buffer_at(rows_b, t), p0cap=cap)
                    if o: tr.append((t, o['x'], o['y'], o['sig']))
                m = metrics(tr, tmax)
                if m is None: continue
                acc = f" | ERR {math.hypot(m['fx']-truth[0], m['fy']-truth[1]):5.1f} m" if truth else ""
                print(f"  {band} {name} conv50 {m['conv50']:5.2f} | sig {m['sig_final']:5.2f}"
                      f" | jit {m['jitter']:5.2f} | overconf {m['overconf']*100:3.0f}%{acc}")

    print("\n=== B) movement detector at real solve cadence (v4.5 config) ===")
    print("(expect: HINTs shortly after t=210 for 1536/B88E6A; few/none elsewhere)")
    for logname, path in LOGS.items():
        recs = load(path)
        solve_ts = collections.defaultdict(list)
        for r in recs:
            if r['type'] == 'solve' and not r.get('viaMesh'):
                solve_ts[r['band']].append(r['t'])
        for band, ts in sorted(solve_ts.items()):
            ev = detector_sim(recs, band, ts)
            moved = (logname, band) == MOVED
            if ev or moved:
                tag = "  <-- MOVED at ~210 s" if moved else ""
                print(f"  {logname}/{band}{tag}: "
                      + (", ".join(f"{e[0]}@t={e[1]:.0f}" for e in ev) if ev else "no events"))
