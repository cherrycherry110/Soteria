"""Validate the MAP-consistent n-prior fit against the current OLS+prior-at-OLS
scoring, on both field logs. Metrics are self-consistency (no ground truth):
  - conv50: mean distance of estimates after 50 s from that config's FINAL estimate
  - sig_final: final sigmaMajor
  - jitter: mean solve-to-solve position step in the last 60% of the run
  - overconf: fraction of solves (t > 60 s) where dist-to-final > 2*sigma claimed
  - sig_rough: mean |delta sigma| between consecutive solves (ellipse breathing)
"""
import json, math, collections, os
import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
LOGS = {
    '1325': os.path.join(_HERE, 'FieldLogs', 'Soteria-SurveyLog_2026-07-13_1325.jsonl'),
    '1347': os.path.join(_HERE, 'FieldLogs', 'Soteria-SurveyLog_2026-07-13_1347.jsonl'),
}

def load(path):
    return [json.loads(l) for l in open(path)]

def replay_buffers(recs, upto_t, band):
    samples = []; weight = 1.0
    for r in recs:
        if r['t'] > upto_t: break
        if r['type'] != 'rssi' or r['band'] != band: continue
        if r['act'] == 'append':
            samples.append([r['x'], r['y'], float(r['rssi'])]); weight = 1.0
        elif r['act'] == 'merge' and samples:
            w = min(8.0, weight)
            samples[-1][2] = (samples[-1][2]*w + r['rssi'])/(w+1)
            weight = w+1
    return np.array(samples) if samples else None

def solve(raw, mode='ols', lam=24.0, neff_cap=30.0, sigma=6.0, margin=25.0):
    if raw is None or len(raw) < 8: return None
    stride = max(1, len(raw)//160)
    s = raw[::stride]
    N = len(s)
    if math.hypot(s[:,0].max()-s[:,0].min(), s[:,1].max()-s[:,1].min()) < 3: return None
    x0, x1 = s[:,0].min()-margin, s[:,0].max()+margin
    y0, y1 = s[:,1].min()-margin, s[:,1].max()+margin
    cell = max(1.0, max(x1-x0, y1-y0)/96)
    cols = int((x1-x0)/cell)+1; rows = int((y1-y0)/cell)+1
    cx = x0 + np.arange(cols)*cell; cy = y0 + np.arange(rows)*cell
    gx, gy = np.meshgrid(cx, cy)
    dx = gx[...,None]-s[:,0]; dy = gy[...,None]-s[:,1]
    d = np.maximum(0.7, np.hypot(dx, dy))
    L = 10*np.log10(d)
    r = s[:,2]
    meanR = r.mean()
    meanL = L.mean(axis=2); varL = (L**2).mean(axis=2) - meanL**2
    cov = (L*r).mean(axis=2) - meanL*meanR
    if mode == 'ols':
        fitN = np.where(varL > 0.01, -cov/np.maximum(varL, 1e-9), 2.7)
    else:  # MAP: joint minimum of SSE + lam*(n-2.7)^2, P0 profiled out
        fitN = np.where(varL > 0.01,
                        (lam*2.7 - N*cov)/(N*varL + lam),
                        2.7)
    fitN = np.clip(fitN, 1.5, 5.0)
    p0 = meanR + fitN*meanL
    resid = r - (p0[...,None] - fitN[...,None]*L)
    sse = (resid**2).sum(axis=2) + lam*(fitN-2.7)**2
    pen = sse*min(1.0, neff_cap/N)/(2*sigma*sigma)
    w = np.exp(-(pen-pen.min())); w[w < 1e-8] = 0
    W = w.sum()
    mx = (w*gx).sum()/W; my = (w*gy).sum()/W
    sxx = (w*(gx-mx)**2).sum()/W; syy = (w*(gy-my)**2).sum()/W
    sxy = (w*(gx-mx)*(gy-my)).sum()/W
    tr = sxx+syy; det = sxx*syy-sxy*sxy
    disc = math.sqrt(max(0, tr*tr/4-det))
    return dict(x=mx, y=my, sig=max(0.8, math.sqrt(max(0, tr/2+disc))))

def run_config(recs, band, times, **kw):
    out = []
    for t in times:
        raw = replay_buffers(recs, t, band)
        o = solve(raw, **kw)
        if o: out.append((t, o['x'], o['y'], o['sig']))
    return out

def metrics(tr, tmax):
    if len(tr) < 5: return None
    fx, fy = tr[-1][1], tr[-1][2]
    after50 = [e for e in tr if e[0] > 50]
    conv50 = np.mean([math.hypot(e[1]-fx, e[2]-fy) for e in after50]) if after50 else float('nan')
    late = [e for e in tr if e[0] > tmax*0.4]
    jit = np.mean([math.hypot(b[1]-a[1], b[2]-a[2]) for a, b in zip(late, late[1:])])
    rough = np.mean([abs(b[3]-a[3]) for a, b in zip(late, late[1:])])
    over = [e for e in tr if e[0] > 60]
    overconf = np.mean([1.0 if math.hypot(e[1]-fx, e[2]-fy) > 2*e[3] else 0.0
                        for e in over]) if over else float('nan')
    return dict(conv50=conv50, sig_final=tr[-1][3], jitter=jit,
                rough=rough, overconf=overconf, fx=fx, fy=fy)

CONFIGS = [
    ('OLS lam=24 (current)', dict(mode='ols', lam=24.0)),
    ('MAP lam=24',           dict(mode='map', lam=24.0)),
    ('MAP lam=40',           dict(mode='map', lam=40.0)),
    ('MAP lam=60',           dict(mode='map', lam=60.0)),
]

if __name__ == '__main__':
  for logname, path in LOGS.items():
    recs = load(path)
    tmax = recs[-1]['t']
    solve_ts = collections.defaultdict(list)
    for r in recs:
        if r['type'] == 'solve' and not r.get('viaMesh'):
            solve_ts[r['band']].append(r['t'])
    print(f"\n===== log {logname} ({tmax:.0f}s) =====")
    for band, ts in sorted(solve_ts.items()):
        times = ts[::2]  # every other solve keeps runtime sane
        print(f"-- {band}")
        base_pos = None
        for name, kw in CONFIGS:
            tr = run_config(recs, band, times, **kw)
            m = metrics(tr, tmax)
            if m is None: print(f"   {name:22} no solves"); continue
            if base_pos is None: base_pos = (m['fx'], m['fy'])
            dshift = math.hypot(m['fx']-base_pos[0], m['fy']-base_pos[1])
            print(f"   {name:22} conv50 {m['conv50']:5.2f} m | σ_final {m['sig_final']:5.2f} m"
                  f" | jitter {m['jitter']:5.2f} m | σ-rough {m['rough']:5.2f}"
                  f" | overconf {m['overconf']*100:3.0f}% | final-shift {dshift:4.1f} m")
