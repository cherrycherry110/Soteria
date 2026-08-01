# HRM Locator Acoustic Evidence and Validation Plan

**Status:** evidence-backed implementation candidate; physical acoustic validation pending  
**Reviewed:** 2026-08-01  
**Scope:** Codebase item 10 only; the approved Find Me timing envelope is immutable.

## Decision

1. **Preserve the approved envelope:** exactly 10,000 ms, repeating 50 ms ON / 150 ms OFF, with the actuator forced OFF at completion. Firmware host tests remain authoritative for timing and rollover behavior.
2. **Current AYWHP active-buzzer prototype:** keep the buzzer's internal carrier. The firmware must supply DC ON/OFF only; it cannot choose an acoustic frequency.
3. **Future passive-piezo build:** keep 4 kHz as the unvalidated baseline because the unidentified final transducer may be resonant there. Add a reproducible 1.25 kHz evaluation build to test a lower-frequency localization candidate; do not treat it as the production selection.
4. **Selection gate:** compare 4 kHz and 1.25 kHz on the final transducer, PCB, enclosure, mounting, body loading, battery range, and representative obstructions. Select only after detection, directional-localization, current, and hearing-safety results are all acceptable.

There is no defensible evidence for one universally optimal "rubble frequency." Audibility, directional localization, and propagation through rubble are separate outcomes.

## Firmware implementation

- `band_nrf52_active_buzzer`: fixed internal carrier; switched DC envelope only.
- `band_nrf52_piezo`: 4 kHz, 50% duty baseline via `BAND_PIEZO_CARRIER_HZ=4000`.
- `band_nrf52_piezo_1250_eval`: 1.25 kHz, 50% duty research candidate via `BAND_PIEZO_CARRIER_HZ=1250`.
- Carrier is compile-time configurable within the guarded nRF PWM evaluation range. The Find Me timing code is shared and unchanged.

The 1.25 kHz build exists to make physical comparison reproducible. It is not evidence that 1.25 kHz is louder, easier to find, safer, or better through rubble on this hardware.

## Source matrix

| Source | Inspected evidence | What it supports | Limitation here |
|---|---|---|---|
| [ISO 7731:2003 — Ergonomics: danger signals](https://www.iso.org/standard/33590.html) | Original standard record/text; clauses on audibility, distinguishability, spectral/temporal properties, and verification | Evaluate a signal against ambient masking and for recognition; nominal carrier or datasheet SPL is insufficient | Danger-warning standard, not a buried-person locator standard; it does not validate this cadence or a rubble carrier |
| Carlini et al., *Frontiers in Psychology* 15 (2024), article 1408073, [doi:10.3389/fpsyg.2024.1408073](https://doi.org/10.3389/fpsyg.2024.1408073) | Full-text sections on ITD, ILD, spectral/pinna cues, cones of confusion, and front/back errors | Frequencies below roughly 1.5 kHz can expose interaural-time cues; higher frequencies can expose interaural-level cues; broadband spectral cues help resolve ambiguity | General psychoacoustics, not wearable or rubble validation; it does not prove a 1.25 kHz pure tone is globally more localizable than 4 kHz |
| NIST, [PASS Sound Muffle Tests Using a Structural Firefighter Protective Ensemble](https://www.nist.gov/publications/pass-sound-muffle-tests-using-structural-firefighter-protective-ensemble-method) | Original test method, SPL results, orientation/covering configurations, and conclusions | Covering, body/garment position, orientation, and obstruction can materially alter received alarm level | Firefighter clothing is not concrete/brick/rebar rubble; attenuation values cannot be transferred quantitatively |
| NIST Technical Note 1641, [Performance of Personal Alert Safety Systems in Laboratory and Full-Scale Experiments](https://www.nist.gov/publications/performance-personal-alert-safety-systems-laboratory-and-full-scale-experiments) | Original laboratory/full-scale methods, measurements, and conclusions | Alarm performance depends on mounting and scenario, supporting installed and full-scale validation | Does not identify an optimum buried-wearable carrier or validate this cadence |
| Begault et al., NASA SHFE DRPP Report 12.07, NTRS 20080014096, [record](https://ntrs.nasa.gov/citations/20080014096), [PDF](https://ntrs.nasa.gov/api/citations/20080014096/downloads/20080014096.pdf) | PDF pp. 4–5, conditions 1–3; pp. 8–9, results/summary | Test alarm level and spectrum relative to the actual background rather than choosing frequency in isolation | Alarm suitability/preference experiment, not direction-finding or rubble transmission; references an older ISO method |
| Murata [PKM13EPYH4000-A0](https://pim.murata.com/en-global/pim/details/?partNum=PKM13EPYH4000-A0) first-party product record | Rated-frequency and SPL characteristics | A nominal 4 kHz resonator's specified SPL is tied to drive frequency and conditions; off-resonance output may fall substantially | Example component only; it is not the project's unidentified transducer, and free-field SPL does not predict installed output |
| NIOSH, [occupational-noise overview](https://www.cdc.gov/niosh/noise/about/index.html) and [3 dB exchange-rate explanation](https://www.cdc.gov/niosh/noise/about/noise.html) | 85 dBA eight-hour REL and dose framework | Starting point for cumulative exposure assessment | Does not by itself prove a short close-to-ear alarm is safe; maximum/peak level and repeated activations still require measurement |

The original NFPA text was not publicly available for direct inspection during this review. Do not claim NFPA compliance from secondary citations.

## Why 1.25 kHz is evaluation-only

- It lies within the lower-frequency region where interaural-time cues are useful.
- A 4 kHz source still provides interaural-level cues and may be much louder if the final piezo resonates near 4 kHz.
- Either pure tone lacks the broadband spectral information used for elevation and front/back disambiguation.
- Neither cue model establishes propagation through mixed rubble.
- A square-wave drive can excite harmonics and resonances, so validation must record the measured acoustic spectrum—not just the firmware timer value.

## Required physical validation

### SPL and spectrum

- Measure time-resolved, equivalent, and maximum/peak level at the wearer's ear and rescuer positions.
- Repeat across distance, azimuth, orientation, clothing, final enclosure openings, and body loading.
- Confirm actual active-buzzer carrier/harmonics and startup behavior during a 50 ms ON burst.
- Record ambient masking by octave or one-third-octave band.

### Passive-piezo comparison

Compare 4 kHz and 1.25 kHz:

1. At the intended electrical operating point, to measure real product performance.
2. At matched received SPL, to separate psychoacoustic localization from transducer efficiency.

For each carrier, record installed SPL, spectrum, current, battery sag, temperature, and driver heating. A broader 1.0/1.25/1.5 kHz sweep may follow if 1.25 kHz is viable.

### Obstruction and localization

- Test representative concrete, brick, rebar, timber, plaster, and mixed-rubble configurations where safely possible.
- Include air-void and direct-contact placements, multiple depths, and source orientations.
- Run blinded detection and direction-finding tasks separately.
- Report detection probability, time to detection, angular error, and front/back errors separately.

### Hearing safety and reliability

- Measure at-ear level in normal and accidentally occluded configurations.
- Assess repeated-command dose and peak/transient exposure conservatively.
- Verify every completion, cancellation, replacement, reset, and fault path leaves the actuator OFF.

## Claims explicitly not supported

- "4 kHz penetrates rubble best."
- "1 or 1.25 kHz always travels farther through rubble."
- "1.25 kHz is always easier to localize than 4 kHz."
- "Audible means directionally localizable."
- "The 50/150 ms cadence is optimal or mandated by ISO/NFPA."
- "Datasheet SPL equals installed or buried SPL."
- "NIST garment attenuation predicts rubble attenuation."
- "A ten-second alert is automatically hearing-safe."
- "PASS/workplace-warning compliance proves buried-person locator performance."

## Assistance disclosure

This research synthesis and the associated compile-time evaluation configuration were produced with Hermes Agent using delegated AI-assisted source review. The project uses full, transparent AI assistance for code. Source claims and physical safety/performance must be independently verified by the user before design selection or deployment.
