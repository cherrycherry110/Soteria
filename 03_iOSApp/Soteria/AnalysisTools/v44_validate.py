"""Replay both field logs through the v4.4 solver pipeline (dominant-lobe
stats when ambiguous, boundary-expansion retry, coarse-to-fine refinement)
and compare against the v4.3 pipeline (global mean, fixed margin, 1 m cells).
"""
import json, math, collections
import numpy as np
from map_validate import LOGS, load, replay_buffers, metrics

def penalty_surface(s, meanR, nEff, x0, y0, cell, cols, rows):
    cx = x0 + np.arange(cols)*cell; cy = y0 + np.arange(rows)*cell
    gx, gy = np.meshgrid(cx, cy)
    dx = gx[...,None]-s[:,0]; dy = gy[...,None]-s[:,1]
    d = np.maximum(0.7, np.hypot(dx, dy))
    L = 10*np.log10(d)
    r = s[:,2]
    meanL = L.mean(axis=2); varL = (L**2).mean(axis=2) - meanL**2
    cov = (L*r).mean(axis=2) - meanL*meanR
    fitN = np.where(varL > 0.01, -cov/np.maximum(varL, 1e-9), 2.7)
    fitN = np.clip(fitN, 1.5, 5.0)
    p0 = meanR + fitN*meanL
    resid = r - (p0[...,None] - fitN[...,None]*L)
    sse = (resid**2).sum(axis=2) + 24*(fitN-2.7)**2
    pen = sse*nEff/(2*6.0*6.0)
    return pen, gx, gy

def lobe_stats(pen, gx, gy, near=None, far=None):
    w = np.exp(-(pen - pen.min()))
    w = np.where(w < 1e-8, 0, w)
    if near is not None and far is not None:
        mask = np.hypot(gx-near[0], gy-near[1]) <= np.hypot(gx-far[0], gy-far[1])
        w = w*mask
    W = w.sum()
    if W <= 0: return None
    mx = (w*gx).sum()/W; my = (w*gy).sum()/W
    sxx = (w*(gx-mx)**2).sum()/W; syy = (w*(gy-my)**2).sum()/W
    sxy = (w*(gx-mx)*(gy-my)).sum()/W
    return mx, my, sxx, syy, sxy, W

def solve_v44(raw, margin=25.0, allow_expand=True):
    if raw is None or len(raw) < 8: return None
    stride = max(1, len(raw)//160)
    s = raw[::stride]
    N = len(s)
    if math.hypot(s[:,0].max()-s[:,0].min(), s[:,1].max()-s[:,1].min()) < 3: return None
    x0, x1 = s[:,0].min()-margin, s[:,0].max()+margin
    y0, y1 = s[:,1].min()-margin, s[:,1].max()+margin
    cell = max(1.0, max(x1-x0, y1-y0)/96)
    cols = int((x1-x0)/cell)+1; rows = int((y1-y0)/cell)+1
    meanR = s[:,2].mean()
    nEff = min(1.0, 30.0/N)
    pen, gx, gy = penalty_surface(s, meanR, nEff, x0, y0, cell, cols, rows)
    bi = np.unravel_index(np.argmin(pen), pen.shape)
    bx, by = gx[bi], gy[bi]

    if allow_expand:
        w = np.exp(-(pen - pen.min())); w = np.where(w < 1e-8, 0, w)
        edge = w[0,:].sum() + w[-1,:].sum() + w[:,0].sum() + w[:,-1].sum()
        if edge > 99*w.sum():
            return solve_v44(raw, margin=margin*2, allow_expand=False)

    farmask = np.hypot(gx-bx, gy-by) >= 6
    ambiguous = False; second = None; bimodal = False
    if farmask.any():
        pf = np.where(farmask, pen, np.inf)
        si = np.unravel_index(np.argmin(pf), pf.shape)
        ambiguous = (pf[si] - pen.min()) < 1.2
        second = (gx[si], gy[si])
        if ambiguous:
            # Saddle test: true twin lobes have a VALLEY between them; a
            # broad single blob does not (its midpoint scores as well as
            # the "modes"). Only split stats for genuine bimodality.
            midx, midy = (bx+second[0])/2, (by+second[1])/2
            ci = int(round((midx - gx[0,0])/ (gx[0,1]-gx[0,0])))
            ri = int(round((midy - gy[0,0])/ (gy[1,0]-gy[0,0])))
            if 0 <= ri < pen.shape[0] and 0 <= ci < pen.shape[1]:
                bimodal = (pen[ri, ci] - pen.min()) > 4.0

    st = lobe_stats(pen, gx, gy,
                    near=(bx, by) if bimodal else None,
                    far=second if bimodal else None)
    if st is None: return None
    mx, my, sxx, syy, sxy, wgt = st

    secondary = None
    if bimodal and second is not None:
        twin = lobe_stats(pen, gx, gy, near=second, far=(bx, by))
        if twin is not None:
            if twin[5] > wgt:      # heavier lobe wins (mass, not argmin)
                secondary = (mx, my)
                mx, my, sxx, syy, sxy, wgt = twin
            else:
                secondary = (twin[0], twin[1])

    if (not ambiguous) and cell > 0.3 and (sxx+syy) < 6.25:
        span, fcell = 4.0, 0.25
        fx0, fy0 = mx-span, my-span
        fcols = int(span*2/fcell)+1
        fpen, fgx, fgy = penalty_surface(s, meanR, nEff, fx0, fy0, fcell, fcols, fcols)
        fst = lobe_stats(fpen, fgx, fgy)
        if fst is not None:
            mx, my, sxx, syy, sxy, _ = fst

    tr = sxx+syy; det = sxx*syy-sxy*sxy
    disc = math.sqrt(max(0, tr*tr/4-det))
    return dict(x=mx, y=my, sig=max(0.8, math.sqrt(max(0, tr/2+disc))),
                ambiguous=ambiguous, secondary=secondary)

def solve_v43(raw, margin=25.0):
    if raw is None or len(raw) < 8: return None
    stride = max(1, len(raw)//160)
    s = raw[::stride]
    N = len(s)
    if math.hypot(s[:,0].max()-s[:,0].min(), s[:,1].max()-s[:,1].min()) < 3: return None
    x0, x1 = s[:,0].min()-margin, s[:,0].max()+margin
    y0, y1 = s[:,1].min()-margin, s[:,1].max()+margin
    cell = max(1.0, max(x1-x0, y1-y0)/96)
    cols = int((x1-x0)/cell)+1; rows = int((y1-y0)/cell)+1
    meanR = s[:,2].mean()
    nEff = min(1.0, 30.0/N)
    pen, gx, gy = penalty_surface(s, meanR, nEff, x0, y0, cell, cols, rows)
    st = lobe_stats(pen, gx, gy)
    if st is None: return None
    mx, my, sxx, syy, sxy, _ = st
    tr = sxx+syy; det = sxx*syy-sxy*sxy
    disc = math.sqrt(max(0, tr*tr/4-det))
    return dict(x=mx, y=my, sig=max(0.8, math.sqrt(max(0, tr/2+disc))))

for logname, path in LOGS.items():
    recs = load(path)
    tmax = recs[-1]['t']
    solve_ts = collections.defaultdict(list)
    for r in recs:
        if r['type'] == 'solve' and not r.get('viaMesh'):
            solve_ts[r['band']].append(r['t'])
    print(f"\n===== log {logname} ({tmax:.0f}s) =====")
    for band, ts in sorted(solve_ts.items()):
        times = ts[::2]
        rows = {}
        for name, fn in [('v4.3', solve_v43), ('v4.4', solve_v44)]:
            tr = []
            n_amb = 0
            prev = None   # displayed position → engine-side lobe hysteresis
            for t in times:
                raw = replay_buffers(recs, t, band)
                o = fn(raw)
                if o:
                    x, y = o['x'], o['y']
                    if o.get('ambiguous') and o.get('secondary') and prev:
                        sx, sy = o['secondary']
                        if math.hypot(sx-prev[0], sy-prev[1]) < math.hypot(x-prev[0], y-prev[1]):
                            x, y = sx, sy
                    prev = (x, y)
                    tr.append((t, x, y, o['sig']))
                    n_amb += 1 if o.get('ambiguous') else 0
            m = metrics(tr, tmax)
            rows[name] = (m, n_amb, tr)
        base = rows['v4.3'][0]
        for name in ('v4.3', 'v4.4'):
            m, n_amb, tr = rows[name]
            if m is None: print(f"  {band} {name}: no solves"); continue
            shift = math.hypot(m['fx']-base['fx'], m['fy']-base['fy'])
            amb = f" amb {n_amb}" if name == 'v4.4' else ""
            print(f"  {band} {name}: conv50 {m['conv50']:5.2f} m | σ_final {m['sig_final']:5.2f} m"
                  f" | jitter {m['jitter']:5.2f} m | σ-rough {m['rough']:5.2f}"
                  f" | overconf {m['overconf']*100:3.0f}% | Δfinal {shift:4.1f} m{amb}")
