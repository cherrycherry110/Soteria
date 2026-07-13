import json, math, collections, os
import numpy as np

LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   'FieldLogs', 'Soteria-SurveyLog_2026-07-13_1347.jsonl')
recs = [json.loads(l) for l in open(LOG)]

ESP32 = {'444D7A', 'B88E6A'}
NRF   = {'1DC29A', '759F06'}

def replay_buffers(upto_t, band):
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

def solve(raw, nprior=24.0, neff_cap=30.0, sigma=6.0, margin=25.0):
    if raw is None or len(raw) < 8: return None
    stride = max(1, len(raw)//160)
    s = raw[::stride]
    n = len(s)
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
    fitN = np.where(varL>0.01, -cov/np.maximum(varL,1e-9), 2.7)
    fitN = np.clip(fitN, 1.5, 5.0)
    p0 = meanR + fitN*meanL
    resid = r - (p0[...,None] - fitN[...,None]*L)
    sse = (resid**2).sum(axis=2)
    sse += nprior*(fitN-2.7)**2
    pen = sse*min(1.0, neff_cap/n)/(2*sigma*sigma)
    w = np.exp(-(pen-pen.min())); w[w<1e-8]=0
    W = w.sum()
    mx = (w*gx).sum()/W; my = (w*gy).sum()/W
    sxx = (w*(gx-mx)**2).sum()/W; syy = (w*(gy-my)**2).sum()/W
    sxy = (w*(gx-mx)*(gy-my)).sum()/W
    tr = sxx+syy; det = sxx*syy-sxy*sxy
    disc = math.sqrt(max(0, tr*tr/4-det))
    l1 = max(0, tr/2+disc)
    bi = np.unravel_index(np.argmin(pen), pen.shape)
    return dict(x=mx, y=my, sig=max(0.8, math.sqrt(l1)),
                bx=gx[bi], by=gy[bi], bn=fitN[bi], bp0=p0[bi], n=n)

# ---- overview ----
bands = sorted({r['band'] for r in recs if r['type']=='rssi'})
tmax = recs[-1]['t']
poses = [r for r in recs if r['type']=='pose']
xs = [p['x'] for p in poses]; ys = [p['y'] for p in poses]
trail = sum(math.hypot(xs[i+1]-xs[i], ys[i+1]-ys[i]) for i in range(len(xs)-1))
q = collections.Counter(p['quality'] for p in poses)
print(f"duration {tmax:.0f}s, bands {bands}, trail ~{trail:.0f} m, pose quality {dict(q)}")
events = [r for r in recs if r['type']=='event']
print("events:", [(round(r['t'],1), r.get('what'), r.get('band','')) for r in events] or "none")

solve_log = collections.defaultdict(list)
for r in recs:
    if r['type']=='solve' and not r.get('viaMesh'): solve_log[r['band']].append(r)
mesh_solves = collections.Counter(r['band'] for r in recs if r['type']=='solve' and r.get('viaMesh'))
if mesh_solves: print("viaMesh solves:", dict(mesh_solves))
flags = collections.Counter(r['band'] for r in recs if r['type']=='solve' and r.get('mismatch'))
print("mismatch flags:", dict(flags) or "none")

# ---- validation: replay (nprior=24) vs last app solve ----
print("\nvalidation vs app (v4.3, nprior=24):")
for band in bands:
    if not solve_log[band]: print(f"  {band}: no direct solves"); continue
    sl = solve_log[band][-1]
    raw = replay_buffers(sl['t'], band)
    o = solve(raw)
    print(f"  {band} t={sl['t']:6.1f}  app ({sl['x']:6.1f},{sl['y']:6.1f}) σ{sl['sMaj']:5.1f}"
          f" | replay ({o['x']:6.1f},{o['y']:6.1f}) σ{o['sig']:5.1f}")

# ---- per-band packet stats + fast noise ----
print(f"\n{'band':7} {'chip':6} {'pkts':>5} {'appended':>8} {'rssi mean':>9} {'range':>12} {'fast-noise sd':>13}")
for b in bands:
    rows = [r for r in recs if r['type']=='rssi' and r['band']==b and r['act'] in ('append','merge','hold')]
    if not rows: continue
    rs = [r['rssi'] for r in rows]
    napp = sum(1 for r in rows if r['act']=='append')
    # fast noise: consecutive packets <0.4 s apart, phone moved <0.25 m -> delta/sqrt(2)
    deltas = []
    for a, c in zip(rows, rows[1:]):
        if c['t']-a['t'] < 0.4 and math.hypot(c['x']-a['x'], c['y']-a['y']) < 0.25:
            deltas.append(c['rssi']-a['rssi'])
    fn = np.std(deltas)/math.sqrt(2) if len(deltas) > 20 else float('nan')
    chip = 'ESP32' if b in ESP32 else ('nRF52' if b in NRF else '?')
    print(f"{b:7} {chip:6} {len(rows):5d} {napp:8d} {np.mean(rs):9.1f} [{min(rs):4d},{max(rs):4d}] {fn:10.1f} dB (n={len(deltas)})")

# ---- residual sd under best whole-history fit (geometry removed) ----
print("\nresidual sd under final best-cell fit (measurement scatter after geometry removed):")
for b in bands:
    raw = replay_buffers(tmax, b)
    o = solve(raw)
    if o is None: print(f"  {b}: not solvable"); continue
    d = np.maximum(0.7, np.hypot(raw[:,0]-o['bx'], raw[:,1]-o['by']))
    pred = o['bp0'] - o['bn']*10*np.log10(d)
    res = raw[:,2] - pred
    chip = 'ESP32' if b in ESP32 else 'nRF52'
    print(f"  {b} ({chip}): resid sd {res.std():4.1f} dB, fit n={o['bn']:.1f} P0={o['bp0']:.0f},"
          f" worst |res| {np.abs(res).max():4.1f} dB, frac>12dB {np.mean(np.abs(res)>12)*100:3.0f}%")

# ---- solve trajectories: position stability + sigma over time (app-logged) ----
print("\napp solve trajectories (raw solves from log):")
for b in bands:
    sl = solve_log[b]
    if len(sl) < 5: continue
    fx, fy = sl[-1]['x'], sl[-1]['y']
    late = [s for s in sl if s['t'] > tmax*0.4]
    drift = max(math.hypot(s['x']-fx, s['y']-fy) for s in late)
    jit = np.mean([math.hypot(b2['x']-a['x'], b2['y']-a['y']) for a, b2 in zip(late, late[1:])])
    sigs = [(round(s['t']), round(s['sMaj'],1)) for s in sl[::max(1,len(sl)//8)]]
    chip = 'ESP32' if b in ESP32 else 'nRF52'
    print(f"  {b} ({chip}): {len(sl)} solves, final σ {sl[-1]['sMaj']:.1f} m, late drift-from-final {drift:.1f} m, jitter {jit:.2f} m")
    print(f"     σ(t): {sigs}")
