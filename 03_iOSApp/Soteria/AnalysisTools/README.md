# AnalysisTools — offline survey-solver replay harness

Python tooling that replays real `SurveyLog` JSONL recordings through an exact numpy
re-implementation of `BandLocator.solve()`. This is how every solver change since v4.3 was
validated **before** shipping — it reproduced the app's in-field solves exactly, caught two
regressions that code review missed (the v4.4 lobe-teleport bug, the boundary-expansion σ
flip-flop), and produced the evidence for the rejected-ideas list in CLAUDE.md.

**Rule established 2026-07-13: no solver change ships without being replay-validated on ALL
field logs first.** Ideas that look right on paper (the MAP-consistent n-prior is the canonical
example) — or even ones that look spectacular at end-of-log (the always-on peak-anchor) — can
measurably regress on real walks replayed causally.

## Files

- `map_validate.py` — the base harness: `load()` / `replay_buffers()` / `solve()` (v4.3-shape
  grid posterior, OLS + prior-at-OLS scoring, switchable to MAP mode) / `metrics()`. Its
  `__main__` driver runs the MAP-vs-OLS comparison that led to REJECTING the MAP correction.
  Other scripts import it, so its driver stays behind `if __name__ == '__main__':`.
  NOTE: reflects v4.3/v4.4 scoring (no P0 cap) — historical baseline, don't "fix" it.
- `v44_validate.py` — replays the shipped v4.4 pipeline (saddle-test bimodality gate at 4 nats,
  dominant-lobe-by-mass, engine-side lobe hysteresis emulation, 0.25 m coarse-to-fine refine,
  boundary expansion present but DISABLED via threshold 99) against the v4.3 pipeline.
  Historical v4.3-vs-v4.4 comparison.
- `v45_validate.py` — the v4.5 regression baseline (P0 physical cap −45 dBm vs v4.4 on the
  four 2026-07-13 logs, peak-vantage accuracy, movement-detector sim). Its docstring records
  the v4.5 rejected-ideas list (always-on peak anchor, peak-based lobe selection, frozen
  detector reference) with the evidence. Superseded as config of record by
  `multifloor_validate.py`; kept as the single-level historical comparison.
- `multifloor_validate.py` — **the current regression baseline.** Validates the v1.3
  multi-floor level model (altitude dwell-clustering into walk levels, per-level intercepts
  with pooled slope, band-floor hypothesis with the vertical offset in the distance,
  level-aware movement detector) on the 2026-07-24 two-floor log, proves the movement
  machinery stops false-ADOPTing on floor changes while still catching the real 1536 move,
  and verifies the single-level path is bit-identical to v4.5 on all four 2026-07-13 logs
  (part D must print 0.000000). Its docstring carries the per-band slab-attenuation
  measurements (10–17 dB/storey) and the B1-vs-B2 variant evidence.
- `analyze1347.py` — per-board diagnostics of the 1347 log (packet rates, RSSI distributions,
  fitted P0/n, solve stability). Source of the "ESP32-C3 super mini receives 10–20 dB quieter
  than nRF52840" finding.
- `FieldLogs/` — the five ground-truthing walks (canonical, durable copies; originals were
  AirDrops in `~/Downloads/`):
  - `Soteria-SurveyLog_2026-07-13_1325.jsonl` — 162 s / 63 m / 4 bands. The v4.3 tuning log
    (identifiability-ridge diagnosis, nPriorWeight 8→24).
  - `Soteria-SurveyLog_2026-07-13_1347.jsonl` — 206 s / 87 m / 4 bands. The v4.3 validation +
    ESP32-vs-nRF comparison log. nRF bands: σ 0.8–1.5 m stable; ESP32 bands: 10–20 dB quieter
    (PCB antenna), σ 4–8 m — accepted, nRF-only development from here.
  - `Soteria-SurveyLog_2026-07-13_1536.jsonl` — 345 s / 256 m / 4 bands, free field, **with a
    ground-truth MOVE**: band B88E6A was picked up at t≈210 s and placed ~1.5 m from 444D7A
    (their post-move RSSI correlation jumps −0.06 → +0.56; B88E6A's post-move peak vantage
    lands 1.4 m from 444D7A's). The log that exposed the signed-mean detector cancellation
    and the ridge absorbing the move (n pinned at 5.0, P0 −21.5 dBm).
  - `Soteria-SurveyLog_2026-07-13_1544.jsonl` — 239 s / 220 m / 4 bands laid in a straight
    line ~10–23 m apart, walked mostly along the line. The four peak vantages are collinear
    to 0.0–0.4 m — the best ground truth we have. The log that quantified the ridge failure
    (759F06: 22.1 m error at 83/89 solves ambiguous) and motivated the P0 cap.
  - `Soteria-SurveyLog_2026-07-24_1601.jsonl` — 205 s / 4 bands, **TWO FLOORS** (1DC29A +
    7449FB lower, 759F06 + F9B86B upper; phone lower floor until t≈70, then upstairs,
    z≈3.15 m — ARKit's altitude trace is clean to centimeters). Slab attenuation measured
    at 10–17 dB/storey. The log that exposed the level-blind solver false-ADOPTing a "move"
    on a floor change (`moved-confirmed 9.0 m` at t=124.7 with no band moved) and motivated
    the v1.3 multi-floor level model.

## Running

Needs numpy.

macOS: do **not** run python with its cwd inside the Proton tree (directory enumeration
EPERMs there — file reads by absolute path are fine). E.g.:

```bash
python3 -m venv /tmp/soteria-venv && /tmp/soteria-venv/bin/pip install numpy
cd /tmp && /tmp/soteria-venv/bin/python "<this folder>/v45_validate.py"
```

Windows (Dropbox tree — no Proton issue): Python 3.12 + numpy are installed at
`C:\Users\tompr\AppData\Local\Programs\Python\Python312\python.exe` (winget, 2026-07-13).
Prepend `PYTHONIOENCODING=utf-8` (Git Bash) — the scripts print σ/→ characters that cp1252
chokes on.

## How the replay works (must stay in sync with the app)

- `replay_buffers(recs, upto_t, band)` reconstructs the engine's per-band sample buffer from the
  log's `rssi` rows: `act == "append"` appends `[x, y, rssi]` and resets the merge weight;
  `act == "merge"` folds into the newest sample as a capped running mean (cap 8) — mirroring
  `SurveyEngine`'s stationary-merge sampling. `hold`/`no-pose` rows are ignored.
- Solver constants mirror `BandLocator`: σ_rssi 6 dB, effective-N cap 30, nPriorWeight 24
  (`lam`), n clamped [1.5, 5], 25 m grid margin, ≤96 cells/side (1 m coarse floor), 160-sample
  stride cap, d floor 0.7 m. Since v1.3 also: level clustering (0.5 m bins, ±0.8 m claim,
  min 6 samples/level, 1.6 m separation), per-level intercepts with pooled slope, P0 cap on
  the loudest level, floor hypotheses = the level centers.
- Solve timestamps are taken from the log's own `solve` rows (every other one, for runtime), so
  the replay evaluates at the same buffer states the app did.
- `metrics()` are **self-consistency** measures (no ground truth): `conv50` (mean distance of
  post-50 s estimates to that config's final estimate), `sig_final`, `jitter` (mean solve-to-solve
  step, last 60 %), `σ-rough` (ellipse breathing), `overconf` (fraction of post-60 s solves with
  dist-to-final > 2·σ claimed).

## Log schema (one JSON object per line)

`type` field: `meta` (version/mode/ISO start) · `pose` (10 Hz: t, x, y, z, heading, pitch,
quality) · `rssi` (per hop-0 packet: t, band, rssi, x, y, z, act ∈ append/merge/hold/no-pose,
lat = pose-pairing latency ms) · `solve` (t, band, x, y, sigMajor/sigMinor/orient, n, p0,
viaMesh, mismatch) · `event` (t, what). `z`/`pitch`/`lat` exist only in v4.4+ logs (record-only
fields; the solver is 2-D). Field names differ slightly across rows — check one row before
scripting (`quality` not `q`, `what` not `msg`).
