#!/usr/bin/env python3
"""Golden-vector tests for the Soteria BLE advertising contract.

Runs with no third-party dependencies:

    python3 TestVectors/test_contract_vectors.py     # standalone, prints PASS/FAIL
    pytest TestVectors/                              # or under pytest

Seven layers:
  1. A reference parser written straight from the offset tables in CLAUDE.md
     (the executable form of the contract) is run over every vector's on-air
     bytes and must reproduce the vector's `expected` block exactly.
  2. Structural invariants: payload lengths, magic bytes, nibble packing,
     entry-count budgets.
  3. The Mac-side sniffers' real decoders (mesh_sniff.decode and
     mesh_sniff_long.classify, imported from 01_Band_nRF52/tools/) are run
     over the bleak view (company id stripped) and checked against output
     mirrors built from the expected fields — offset drift in the sniffers
     fails here. (A purely cosmetic sniffer format change means updating the
     mirror functions below; that is deliberate and cheap.)
  4. A source guard ensures both Swift consumers assign an explicit `nil`
     battery when firmware publishes 0xFF, instead of retaining stale SOC,
     and reject malformed values above 100.
  5. A firmware source guard keeps battery-only advert refreshes out of the
     full state-reapply path and keeps the optional boot probe behind live BLE.
  6. Low-battery feedback guards pin the empty threshold, three-beep cadence,
     ten-minute repeat, SOS suppression, and actuator arbitration into firmware.
  7. A vendored nRF52 Wire guard requires finite TWIM event deadlines plus
     STOP/disable/reinitialization recovery for every shared-bus client.

This script does not execute the Swift parsers or complete embedded firmware;
its targeted source guards supplement, rather than replace, Xcode and
PlatformIO builds. Future XCTest/PlatformIO-native tests should load this same
JSON so all consumers share one truth.
"""

import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent / "01_Band_nRF52" / "tools"
sys.path.insert(0, str(TOOLS))

import mesh_sniff        # noqa: E402  (decode)
import mesh_sniff_long   # noqa: E402  (classify)

VECTORS = json.loads((HERE / "ble_contract_vectors.json").read_text())["vectors"]

STATE_NAMES = {0: "STANDBY", 1: "ACTIVE", 2: "INJECT"}


# --- 1. Reference parser: the CLAUDE.md offset tables as code -----------------

def parse_on_air(raw: bytes) -> dict:
    assert raw[0:2] == b"\xff\xff", "company id must be 0xFFFF"
    magic = raw[2:6]
    if magic == b"BAND":
        assert len(raw) in (12, 19, 23), \
            f"BAND payload must be 12, 19, or 23 bytes, got {len(raw)}"
        legacy = len(raw) < 19
        extended_age = len(raw) >= 23
        bpm = raw[7]
        battery = raw[10]
        legacy_age = None if raw[8] == 0xFF else raw[8]
        full_age = int.from_bytes(raw[19:23], "little") if extended_age else None
        measurement_age = (
            None if full_age == 0xFFFFFFFF else full_age
        ) if extended_age else legacy_age
        out = {
            "kind": "BAND",
            "legacy": legacy,
            "extended_age": extended_age,
            "state": raw[6],
            "state_name": STATE_NAMES.get(raw[6], "?"),
            "bpm": bpm,
            "bpm_meaning": ("waiting" if bpm == 0 else
                            "malfunction" if bpm == 0xFF else "reading"),
            "beat_age": raw[8],
            "beat_age_meaning": "none-yet" if raw[8] == 0xFF else "seconds",
            "measurement_age": measurement_age,
            "measurement_age_meaning": "none-yet" if measurement_age is None else "seconds",
            "counter": raw[9],
            "battery": battery,
            "battery_meaning": "unknown" if battery == 0xFF else "percent",
            "identity_present": raw[11] != 0,
        }
        if legacy:
            out.update(orig=None, boot=None, seq=None, hops=None)
        else:
            out.update(
                orig=raw[12:15].hex().upper(),
                boot=raw[15],
                seq=raw[16] | (raw[17] << 8),   # little-endian
                hops=raw[18],
            )
        return out
    if magic == b"BNDI":
        assert 14 <= len(raw) <= 26, f"BNDI payload must be 14..26 bytes, got {len(raw)}"
        return {
            "kind": "BNDI",
            "orig": raw[6:9].hex().upper(),
            "boot": raw[9],
            "version": raw[10],
            "total": raw[11] >> 4,
            "index": raw[11] & 0x0F,
            "hops": raw[12],
            "chunk_utf8": raw[13:].decode(),
        }
    if magic == b"BNDN":
        count = raw[12]
        assert 1 <= count <= 3, f"BNDN entry count must be 1..3, got {count}"
        assert len(raw) == 13 + 4 * count, \
            f"BNDN payload must be 13 + 4*count bytes, got {len(raw)} for count {count}"
        return {
            "kind": "BNDN",
            "reporter": raw[6:9].hex().upper(),
            "boot": raw[9],
            "seq": raw[10],
            "hops": raw[11],
            "count": count,
            "entries": [
                {"id": raw[13 + 4 * i:16 + 4 * i].hex().upper(),
                 "rssi": -raw[16 + 4 * i]}
                for i in range(count)
            ],
        }
    raise AssertionError(f"unknown magic {magic!r}")


def test_reference_parser_matches_expected():
    for v in VECTORS:
        got = parse_on_air(bytes.fromhex(v["on_air_hex"]))
        assert got == v["expected"], (
            f"[{v['name']}] reference parse mismatch:\n  got      {got}\n  expected {v['expected']}")


# --- 2. Structural invariants --------------------------------------------------

def test_structural_invariants():
    for v in VECTORS:
        raw = bytes.fromhex(v["on_air_hex"])
        exp = v["expected"]
        # Legacy primary advertising: flags use 3 bytes; each manufacturer AD
        # uses length + type + the full payload. Every vector must fit 31 bytes.
        assert 3 + 1 + 1 + len(raw) <= 31, f"[{v['name']}] primary advert exceeds 31 bytes"
        if exp["kind"] == "BAND":
            expected_len = 12 if exp["legacy"] else (23 if exp["extended_age"] else 19)
            assert len(raw) == expected_len, v["name"]
            if exp["extended_age"] and exp["measurement_age"] is not None:
                assert exp["measurement_age"] >= min(exp["beat_age"], 254), v["name"]
        elif exp["kind"] == "BNDI":
            assert 1 <= len(raw) - 13 <= 13, f"[{v['name']}] chunk must be 1..13 bytes"
            assert exp["index"] < exp["total"] <= 15, v["name"]
        elif exp["kind"] == "BNDN":
            assert len(raw) <= 25, f"[{v['name']}] BNDN exceeds the 25-byte budget"
        # hop-0 semantics: 0 = originator; relays only ever increment
        hops = exp.get("hops")
        if hops is not None:
            assert 0 <= hops <= 8, f"[{v['name']}] hops outside 0..TTL(8)"


def test_ios_battery_ingest_and_range_guards():
    app = HERE.parent / "03_iOSApp" / "Soteria" / "Soteria"
    stale_pattern = re.compile(
        r"if\s+let\s+battery\s*\{[^}]*band\.battery\s*=\s*battery", re.DOTALL)
    for filename in ("BLEScanner.swift", "InjectScanner.swift"):
        source = (app / filename).read_text()
        assert stale_pattern.search(source) is None, (
            f"[{filename}] 0xFF/nil battery would retain a stale percentage")
        assert "band.battery = battery" in source, (
            f"[{filename}] parsed battery is not assigned to the model")
        assert "raw <= 100" in source, (
            f"[{filename}] malformed battery values above 100 are not rejected")

    build_info = (app / "BuildInfo.swift").read_text()
    mode_switcher = (app / "AppModeSwitcher.swift").read_text()
    assert "static let date" in build_info
    assert "BuildInfo.date" in mode_switcher, (
        "build metadata property drift would break the iOS build")


def test_ios_unknown_battery_shows_warning():
    app = HERE.parent / "03_iOSApp" / "Soteria" / "Soteria"
    for filename in ("BandRow.swift", "InjectBandRow.swift"):
        source = (app / filename).read_text()
        label_start = source.index("private var batteryLabel")
        label_end = source.index("private static func batterySymbol", label_start)
        label_body = source[label_start:label_end]

        assert "else {" in label_body, (
            f"[{filename}] unavailable battery gauge still hides the battery UI")
        assert 'Image(systemName: "battery.0percent")' in label_body, (
            f"[{filename}] unavailable gauge warning lacks a battery icon")
        assert 'Image(systemName: "exclamationmark.triangle.fill")' in label_body, (
            f"[{filename}] unavailable gauge warning lacks a warning sign")
        assert '.accessibilityLabel("Battery gauge unavailable")' in label_body, (
            f"[{filename}] unavailable gauge warning lacks an accessibility label")


def test_ios_inject_reset_button_uses_full_label():
    source = (
        HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" / "InjectBandRow.swift"
    ).read_text()
    assert 'Text("RESET")' in source, (
        "the Inject SOS reset button must use the requested full RESET label")
    assert 'Text("RST")' not in source, (
        "the abbreviated RST button label must not return")


def test_ios_toolbar_icon_labels_share_a_vertical_centerline():
    app = HERE.parent / "03_iOSApp" / "Soteria" / "Soteria"
    design = (app / "SoteriaDesign.swift").read_text()
    content = (app / "ContentView.swift").read_text()
    inject = (app / "InjectView.swift").read_text()
    sort_menu = (app / "BandSortMenu.swift").read_text()

    helper_start = design.index("struct SoteriaToolbarIconLabel<Content: View>: View")
    helper_end = design.index("private struct SoteriaGlassCard", helper_start)
    helper = design[helper_start:helper_end]
    assert ".frame(width: 20, height: 20, alignment: .center)" in helper
    for baseline in ("firstTextBaseline", "lastTextBaseline"):
        assert re.search(
            rf"\.alignmentGuide\(\.{baseline}\)\s*\{{[^}}]*"
            r"VerticalAlignment\.center[^}]*\}",
            helper,
            re.DOTALL,
        ), f"{baseline} must resolve to the shared frame's vertical center"
    assert ".offset(y:" not in helper and ".padding(" not in helper, (
        "the shared centerline must not depend on glyph-specific compensation")

    # Verify each concrete trailing label, rather than relying only on wrapper
    # counts that could pass if an unrelated control were wrapped instead.
    wrapped_images = (
        (content, "arrow.clockwise", "Find refresh"),
        (inject, "arrow.clockwise", "Inject refresh"),
        (sort_menu, "arrow.up.arrow.down", "shared sort"),
    )
    for source, symbol, control in wrapped_images:
        assert re.search(
            r"\}\s*label:\s*\{\s*SoteriaToolbarIconLabel\s*\{\s*"
            rf"Image\(systemName:\s*\"{re.escape(symbol)}\"\)",
            source,
            re.DOTALL,
        ), f"the {control} label must use the shared centered wrapper"

    # Exact counts also make any newly added icon-only trailing control opt in
    # to this invariant rather than silently reintroducing mixed metrics.
    assert content.count("SoteriaToolbarIconLabel {") == 2
    assert inject.count("SoteriaToolbarIconLabel {") == 1
    assert sort_menu.count("SoteriaToolbarIconLabel {") == 1

    # Normal and busy share states must be siblings inside the same wrapper.
    share_start = content.index("// One share entry point")
    share_end = content.index(
        '.accessibilityLabel("Share report or collected map data")', share_start)
    share_block = content[share_start:share_end]
    assert re.search(
        r"\}\s*label:\s*\{\s*SoteriaToolbarIconLabel\s*\{\s*"
        r"if isExporting\s*\{\s*ProgressView\(\)\s*\}\s*else\s*\{\s*"
        r"Image\(systemName:\s*\"square\.and\.arrow\.up\"\)",
        share_block,
        re.DOTALL,
    ), "the share glyph and export spinner must use the same centered wrapper"
    assert ".offset(y:" not in share_block
    assert re.search(r"\.padding\(\s*\.(?:vertical|top|bottom)", share_block) is None


def test_ios_map_backdrop_is_opaque():
    app = HERE.parent / "03_iOSApp" / "Soteria" / "Soteria"
    design = (app / "SoteriaDesign.swift").read_text()
    map_view = (app / "SurveyMapView.swift").read_text()

    legacy_start = design.index("private var legacyGradient")
    legacy_end = design.index("/// The mode backdrops' fine dot pattern", legacy_start)
    legacy_body = design[legacy_start:legacy_end]

    assert ".background { SoteriaBackdrop() }" in map_view, (
        "the survey map must retain its neutral backdrop")
    assert "ZStack" in legacy_body, (
        "the neutral map backdrop needs an opaque base, not a translucent gradient alone")
    base_fill = legacy_body.index("Color(.systemGroupedBackground)")
    tint_gradient = legacy_body.index("LinearGradient(")
    assert base_fill < tint_gradient, (
        "the neutral map backdrop must paint its opaque base below the tint gradient")
    assert legacy_body.count("Color.clear") >= 2, (
        "the tint gradient should use transparent endpoints over the opaque map base")


def test_firmware_battery_refresh_safety_guards():
    source = (HERE.parent / "01_Band_nRF52" / "src" / "main.cpp").read_text()
    publish_start = source.index("static void battery_publish")
    publish_end = source.index("static void battery_note_failure", publish_start)
    publish_body = source[publish_start:publish_end]
    assert "battery_adv_refresh = true" in publish_body
    assert re.search(r"\badv_dirty\s*=", publish_body) is None, (
        "battery-only changes must not reapply state/reset the INJECT timeout")

    setup_start = source.index("void setup()")
    setup_end = source.index("void loop()", setup_start)
    setup_body = source[setup_start:setup_end]
    assert "battery_update(" not in setup_body, (
        "optional gauge I/O must be deferred out of setup until its POR delay has elapsed")

    loop_start = source.index("void loop()", setup_start)
    assert "battery_update(false)" in source[loop_start:], (
        "deferred gauge polling is missing from loop")

    status_start = source.index("static void print_status()")
    status_end = source.index("static void handle_serial()", status_start)
    status_body = source[status_start:status_end]
    assert "raw_soc=%u.%02u%%" in status_body, (
        "live status must expose unrounded MAX17048 SOC for plateau diagnosis")
    assert "raw_soc_hex=0x%04X" in status_body, (
        "live status must retain the exact MAX17048 SOC register value")
    assert "battery_age_ms=%lu" in status_body, (
        "status must disclose the age of its cached MAX17048 sample")
    assert "battery_failures=%u" in status_body, (
        "status must disclose failed polls while a cached sample remains publishable")


def test_low_battery_warning_integration_guards():
    firmware = HERE.parent / "01_Band_nRF52" / "src"
    source = (firmware / "main.cpp").read_text()
    find_me = (firmware / "HRM-FindMeWindow.h").read_text()
    scheduler = (firmware / "HRM-LowBatteryWarning.h").read_text()
    platformio = (firmware.parent / "platformio.ini").read_text()

    assert "kAlmostEmptyPercent = 12" in scheduler, (
        "warning threshold must stay aligned with the app's 0...12% empty icon")
    assert "10UL * 60UL * 1000UL" in scheduler, (
        "low-battery warnings must repeat every ten minutes")
    assert "kBeepCount = 3" in scheduler
    assert "kPhaseMs = 100" in scheduler, (
        "the three warning beeps must remain short and distinct")
    assert "sosActive || actuatorBusy" in scheduler, (
        "SOS and explicit feedback must suppress autonomous battery beeps")
    assert "static_cast<uint32_t>(now - last_burst_started_at_)" in scheduler, (
        "the ten-minute cadence must use rollover-safe unsigned elapsed time")
    assert "warning_pending_ = true" in scheduler, (
        "an overdue or interrupted warning must remain latched through suppression")
    assert "next_burst_at_" not in scheduler, (
        "an absolute warning deadline can become ambiguous after prolonged suppression")

    assert "kDurationMs = 10000u" in find_me
    assert "kBurstOnMs = 50u" in find_me, (
        "Find Me must emit very short 50 ms beeps")
    assert "kBurstOffMs = 150u" in find_me, (
        "Find Me beeps must retain a distinct 150 ms silent gap")
    assert "phase < kBurstOnMs" in find_me, (
        "Find Me output must use the asymmetric ON/OFF cadence")
    assert "(uint32_t)(now - started_at_) >= kDurationMs" in find_me, (
        "Find Me expiration must use rollover-safe elapsed time")
    assert "active_ = false" in find_me, (
        "an expired Find Me command must be retired permanently")
    assert "blink_until_ms" not in source, (
        "an uncleared absolute Find Me deadline can resurrect after 2^31 ms")
    generation_mutations = [
        line.strip()
        for line in source.splitlines()
        if re.search(
            r"(?:\+\+|--)find_me_request_generation"
            r"|find_me_request_generation\s*(?:=|\+=|-=|\+\+|--)",
            line,
        )
    ]
    assert len(generation_mutations) == 3
    assert generation_mutations[0] == (
        "static volatile uint32_t find_me_request_generation = 0;")
    assert all(
        line.count("++find_me_request_generation;") == 1
        for line in generation_mutations[1:]
    ), "only the two command producers may mutate the Find Me generation"

    feedback_start = source.index("static void feedback_update()")
    feedback_end = source.index("// ---- Periodic tick", feedback_start)
    feedback_body = source[feedback_start:feedback_end]
    assert "find_me_window.update(now, find_me_generation)" in feedback_body
    assert "find_me_window.outputOn(now)" in feedback_body, (
        "Find Me bursts must be anchored to the button command, not global uptime")
    assert "now / LED_BLINK_HALF_MS" not in feedback_body
    assert "low_battery_warning.update(" in feedback_body
    assert "state == BAND_ACTIVE" in feedback_body, (
        "the live SOS state must be passed into the warning scheduler")
    assert "if (low_battery_warning.burstActive())" in feedback_body
    assert "feedback_apply(low_battery_on ? 255 : 0)" in feedback_body, (
        "both on and off warning phases must own the actuator")
    assert feedback_body.index("if (find_me_active)") < feedback_body.index(
        "if (low_battery_warning.burstActive())"), (
        "an explicit Find Me command must retain priority over low-battery feedback")

    assert "#define BAND_PIEZO_PIN 25" in source, (
        "Rev-A BUZZ P0.13 must map to Feather Arduino D25")
    assert "[env:band_nrf52_piezo]" in platformio
    piezo_start = platformio.index("[env:band_nrf52_piezo]")
    piezo_end = platformio.index("[env:", piezo_start + 1)
    piezo_env = platformio[piezo_start:piezo_end]
    assert "extends = env:band_nrf52" in piezo_env
    assert "-D BAND_PIEZO_PIN=25" in piezo_env, (
        "the reproducible passive-piezo build must select D25/P0.13")
    assert "BAND_PIEZO_CARRIER_HZ" not in piezo_env, (
        "the production passive-piezo environment must use the source's explicit 4 kHz default")

    assert "#ifndef BAND_PIEZO_CARRIER_HZ" in source
    assert "#define BAND_PIEZO_CARRIER_HZ 4000" in source
    assert "PIEZO_PWM_CLOCK_HZ = 16000000UL" in source
    assert (
        "PIEZO_PWM_TOP = PIEZO_PWM_CLOCK_HZ / BAND_PIEZO_CARRIER_HZ"
        in source
    )
    assert "PIEZO_PWM_HALF = PIEZO_PWM_TOP / 2" in source, (
        "passive piezo output must be a configurable 50%-duty AC waveform")
    assert "candidate->setClockDiv(PWM_PRESCALER_PRESCALER_DIV_1)" in source
    assert "candidate->setMaxValue(PIEZO_PWM_TOP)" in source
    assert "feedback_pwm->writePin(FEEDBACK_PIN, PIEZO_PWM_HALF)" in source

    assert "[env:band_nrf52_piezo_1250_eval]" in platformio
    eval_start = platformio.index("[env:band_nrf52_piezo_1250_eval]")
    eval_end = platformio.find("[env:", eval_start + 1)
    piezo_eval = platformio[eval_start:eval_end if eval_end >= 0 else None]
    assert "extends = env:band_nrf52_piezo" in piezo_eval
    assert "-D BAND_PIEZO_CARRIER_HZ=1250" in piezo_eval, (
        "the evidence-backed lower-frequency candidate must be reproducible "
        "without replacing the 4 kHz baseline")


def test_active_buzzer_variant_uses_switched_dc_on_d30():
    firmware = HERE.parent / "01_Band_nRF52"
    source = (firmware / "src" / "main.cpp").read_text()
    platformio = (firmware / "platformio.ini").read_text()

    assert "[env:band_nrf52_active_buzzer]" in platformio
    env_start = platformio.index("[env:band_nrf52_active_buzzer]")
    active_env = platformio[env_start:]
    assert "extends = env:band_nrf52" in active_env
    assert "-D BAND_ACTIVE_BUZZER_PIN=30" in active_env, (
        "the AYWHP pad 022/P0.22 must use Feather framework pin D30")

    assert "#define FEEDBACK_PIN BAND_ACTIVE_BUZZER_PIN" in source
    apply_start = source.index("static void feedback_apply(int intensity)")
    active_start = source.index(
        "#elif defined(BAND_ACTIVE_BUZZER_PIN)", apply_start)
    active_end = source.index("#else", active_start)
    active_body = source[active_start:active_end]
    assert "digitalWrite(FEEDBACK_PIN, intensity == 0 ? LOW : HIGH)" in active_body
    assert "feedback_acquire_pwm" not in active_body, (
        "an active buzzer must receive switched DC, not PWM")


def test_status_identifies_feedback_artifact_and_output_state():
    source = (
        HERE.parent / "01_Band_nRF52" / "src" / "main.cpp"
    ).read_text()
    assert '#define FEEDBACK_MODE "active-buzzer-dc"' in source
    assert (
        'Serial.printf(" feedback=%s pin=D%u output=%s test_tone=%s",' in source
    )
    assert "FEEDBACK_MODE" in source
    assert "(unsigned)FEEDBACK_PIN" in source
    assert 'last_feedback > 0 ? "on" : "off"' in source
    assert 'test_tone_window.active() ? "active" : "idle"' in source


def test_active_buzzer_preloads_gate_off_and_sos_stays_silent():
    source = (
        HERE.parent / "01_Band_nRF52" / "src" / "main.cpp"
    ).read_text()

    setup_start = source.index("void setup()")
    setup_end = source.index("void loop()", setup_start)
    setup_body = source[setup_start:setup_end]
    preload_off = setup_body.index("digitalWrite(FEEDBACK_PIN, LOW);")
    enable_output = setup_body.index("pinMode(FEEDBACK_PIN, OUTPUT);")
    assert preload_off < enable_output, (
        "the MOSFET gate latch must be LOW before it becomes an output")

    feedback_start = source.index("static void feedback_update()")
    feedback_end = source.index("// ---- Periodic tick", feedback_start)
    feedback_body = source[feedback_start:feedback_end]
    assert "#if defined(BAND_PIEZO_PIN) || defined(BAND_ACTIVE_BUZZER_PIN)" in feedback_body
    active_state = feedback_body[feedback_body.index("case BAND_ACTIVE:"):]
    assert active_state.index("feedback_apply(0);") < active_state.index(
        "case BAND_INJECT:"), "SOS must not become a continuous active-buzzer tone"


def test_serial_test_tone_is_bounded_and_preempts_other_feedback():
    firmware = HERE.parent / "01_Band_nRF52" / "src"
    source = (firmware / "main.cpp").read_text()
    window = (firmware / "HRM-TestToneWindow.h").read_text()

    assert '#include "HRM-TestToneWindow.h"' in source
    assert "kDurationMs = 200u" in window
    assert "static volatile uint32_t test_tone_request_generation = 0;" in source
    assert "case 't': ++test_tone_request_generation; break;" in source

    feedback_start = source.index("static void feedback_update()")
    feedback_end = source.index("// ---- Periodic tick", feedback_start)
    feedback_body = source[feedback_start:feedback_end]
    assert "test_tone_window.update(now, test_tone_generation)" in feedback_body
    assert "find_me_active || test_tone_active" in feedback_body, (
        "the bench pulse must suppress autonomous low-battery feedback")
    test_priority = feedback_body.index("if (test_tone_active)")
    find_me_priority = feedback_body.index("if (find_me_active)")
    assert test_priority < find_me_priority
    test_branch = feedback_body[test_priority:find_me_priority]
    assert "feedback_apply(255);" in test_branch, (
        "the test command must hold one short DC-on pulse")


def test_nrf52_wire_has_bounded_twim_waits():
    source = (HERE.parent / "01_Band_nRF52" / "src" / "HRM-Wire-timeout.cpp").read_text()
    assert '#include "HRM-twim-timeout.h"' in source
    assert "hrm_wait_event_or_error" in source, (
        "shared Wire implementation lacks finite event waits")
    assert "hrm_twim_abort_and_recover" in source, (
        "TWIM timeout path lacks STOP/disable/reinitialization recovery")
    assert re.search(r"while\s*\(\s*!?_p_twim->EVENTS_", source) is None, (
        "vendored Wire still contains a direct unbounded TWIM event wait")

    wait_or_error_start = source.index("static HrmTwimWaitResult hrm_wait_event_or_error")
    wait_or_error_end = source.index("static bool hrm_wait_event(", wait_or_error_start)
    wait_or_error_body = source[wait_or_error_start:wait_or_error_end]
    assert "deadlineExpired(started_us, micros(), HRM_TWIM_EVENT_TIMEOUT_US)" in wait_or_error_body, (
        "event/error waits must retain the 5 ms deadline")

    wait_start = wait_or_error_end
    wait_end = source.index("static bool hrm_wait_pin_high", wait_start)
    wait_body = source[wait_start:wait_end]
    assert "deadlineExpired(started_us, micros(), timeout_us)" in wait_body, (
        "STOP/SUSPEND waits must remain bounded by their caller deadline")

    pin_wait_start = wait_end
    pin_wait_end = source.index("static void hrm_pin_i2c_input", pin_wait_start)
    pin_wait_body = source[pin_wait_start:pin_wait_end]
    assert "deadlineExpired(started_us, micros(), HRM_TWIM_STOP_TIMEOUT_US)" in pin_wait_body, (
        "hard-low pin recovery waits must remain bounded")

    terminal_pattern = re.compile(
        r"hrm_twim::finalizeTerminal\(\s*terminal_ops,\s*stop_issued,\s*"
        r"transfer_error\s*\)", re.S)

    terminal_ops_start = source.index("class HrmTwimTerminalOps")
    terminal_ops_end = source.index("TwoWire::TwoWire", terminal_ops_start)
    terminal_ops_body = source[terminal_ops_start:terminal_ops_end]
    assert "return _p_twim->EVENTS_ERROR != 0" in terminal_ops_body, (
        "production terminal ops must sample the live TWIM ERROR event")
    # These MMIO adapters are intentionally kept as single unconditional writes.
    # The callers clear EVENTS_SUSPENDED before the finalizer, so gating RESUME on
    # that event would silently reintroduce STOP-from-SUSPENDED while still leaving
    # the task names visible to a weak lexical check.
    resume_method_start = terminal_ops_body.index("void issueResume()")
    stop_method_start = terminal_ops_body.index("void issueStop()", resume_method_start)
    wait_method_start = terminal_ops_body.index("bool waitStopped()", stop_method_start)
    resume_method = terminal_ops_body[resume_method_start:stop_method_start].strip()
    stop_method = terminal_ops_body[stop_method_start:wait_method_start].strip()
    assert re.fullmatch(
        r"void issueResume\(\)\s*\{\s*"
        r"_p_twim->TASKS_RESUME\s*=\s*0x1UL;\s*\}",
        resume_method,
    ), "late-error RESUME must be an unconditional production MMIO write"
    assert re.fullmatch(
        r"void issueStop\(\)\s*\{\s*"
        r"_p_twim->TASKS_STOP\s*=\s*0x1UL;\s*\}",
        stop_method,
    ), "late-error STOP must be the direct production MMIO write"
    assert "hrm_wait_event(&_p_twim->EVENTS_STOPPED, HRM_TWIM_STOP_TIMEOUT_US)" in terminal_ops_body, (
        "production terminal ops must use the bounded STOP wait")
    assert "hrm_twim_abort_and_recover" in terminal_ops_body, (
        "production terminal ops must reach peripheral recovery")
    assert "_p_twim->EVENTS_ERROR = 0x0UL" in terminal_ops_body
    assert "_p_twim->ERRORSRC = error" in terminal_ops_body, (
        "production terminal ops must clear the sticky error source")

    def assert_terminal_path(body: str, label: str, timeout_return: str):
        outcome = terminal_pattern.search(body)
        assert outcome is not None, (
            f"{label} must execute the tested terminal finalizer")
        assert body.index("EVENTS_SUSPENDED = 0x0UL") < outcome.start(), (
            f"{label} must finalize only after SUSPENDED")
        setup = "HrmTwimTerminalOps terminal_ops(_p_twim, _uc_pinSDA, _uc_pinSCL)"
        assert setup in body[:outcome.start()], (
            f"{label} must bind the finalizer to the live TWIM and bus pins")
        completion = body.index("if (!terminal.completed)", outcome.end())
        error_use = body.index("terminal.transfer_error", completion)
        failure_body = body[completion:error_use]
        assert f"return {timeout_return};" in failure_body, (
            f"{label} must fail closed when terminal STOP recovery does not complete")

    request_start = source.index("uint8_t TwoWire::requestFrom")
    request_end = source.index("uint8_t TwoWire::requestFrom", request_start + 1)
    request_body = source[request_start:request_end]
    assert "boundedRxQuantity" in request_body
    assert "RXD.MAXCNT = bounded_quantity" in request_body, (
        "EasyDMA RX length must be bounded to the RingBuffer's usable capacity")
    assert "shouldIssueStop(stopBit, transfer_error)" in request_body, (
        "requestFrom errors must force STOP rather than leave TWIM suspended")
    dma_setup = request_body.index("_p_twim->RXD.MAXCNT = bounded_quantity")
    rx_stop_short = request_body.index("TWIM_SHORTS_LASTRX_STOP_Msk")
    rx_suspend_short = request_body.index("TWIM_SHORTS_LASTRX_SUSPEND_Msk")
    resume = request_body.index("_p_twim->TASKS_RESUME = 0x1UL", dma_setup)
    start_rx = request_body.index("_p_twim->TASKS_STARTRX = 0x1UL", resume)
    assert dma_setup < rx_stop_short < resume < start_rx, (
        "LASTRX->STOP must be armed in hardware after DMA setup and before RX starts")
    assert dma_setup < rx_suspend_short < resume < start_rx, (
        "stopBit=false RX must arm LASTRX->SUSPEND before RX starts")
    assert re.search(
        r"_p_twim->SHORTS\s*=\s*stopBit\s*\?\s*TWIM_SHORTS_LASTRX_STOP_Msk\s*"
        r":\s*TWIM_SHORTS_LASTRX_SUSPEND_Msk\s*;",
        request_body,
    ), "every clean RX terminal action must be pre-armed in hardware"
    assert "_p_twim->TASKS_SUSPEND = 0x1UL;" not in request_body, (
        "requestFrom must not reintroduce the LASTRX race with a delayed software SUSPEND")
    error_start = request_body.index("if (transfer_error)", start_rx)
    error_end = request_body.index(
        "if (!hrm_wait_event(&_p_twim->EVENTS_STOPPED", error_start)
    error_body = request_body[error_start:error_end]
    shortcuts_off = error_body.index("_p_twim->SHORTS = 0")
    stopped_check = error_body.index("if (!_p_twim->EVENTS_STOPPED)", shortcuts_off)
    resume_error = error_body.index("_p_twim->TASKS_RESUME = 0x1UL", stopped_check)
    stop_error = error_body.index("_p_twim->TASKS_STOP = 0x1UL", resume_error)
    assert shortcuts_off < stopped_check < resume_error < stop_error, (
        "an RX error must disable shortcuts, preserve a completed STOP, and "
        "RESUME before STOP in case LASTRX_SUSPEND already fired")
    assert_terminal_path(request_body, "requestFrom", "0")
    assert re.search(
        r"const size_t safe_amount\s*=\s*hrm_twim::validatedRxAmount\(\s*"
        r"_p_twim->RXD\.AMOUNT,\s*bounded_quantity,\s*terminal\.transfer_error\s*\)",
        request_body, re.S), (
        "requestFrom must discard every DMA byte when the terminal outcome is errored")
    assert "rxBuffer._iHead = (int)safe_amount" in request_body, (
        "requestFrom must publish only the validated RX amount")
    assert "return (uint8_t)safe_amount" in request_body, (
        "requestFrom must return only the validated RX amount")

    transmit_start = source.index("uint8_t TwoWire::endTransmission(bool")
    transmit_end = source.index("uint8_t TwoWire::endTransmission()", transmit_start)
    transmit_body = source[transmit_start:transmit_end]
    assert "shouldIssueStop(stopBit, transfer_error)" in transmit_body, (
        "endTransmission errors must force STOP rather than leave TWIM suspended")
    assert_terminal_path(transmit_body, "endTransmission", "4")

    recovery_start = source.index("static void hrm_twim_abort_and_recover")
    recovery_end = source.index("void hrm_twim::recoverBus", recovery_start)
    recovery_body = source[recovery_start:recovery_end]
    recovery_sequence = re.search(
        r"(?m)^  p_twim->EVENTS_STOPPED\s*=\s*0;\n"
        r"(?:^  //[^\n]*\n)*"
        r"^  p_twim->TASKS_RESUME\s*=\s*1;\n"
        r"^  p_twim->TASKS_STOP\s*=\s*1;\n"
        r"^  \(void\)hrm_wait_event\(&p_twim->EVENTS_STOPPED,\s*"
        r"HRM_TWIM_STOP_TIMEOUT_US\);",
        recovery_body,
    )
    assert recovery_sequence is not None, (
        "timeout recovery must unconditionally clear STOPPED, RESUME, STOP, then bounded-wait")
    enable = recovery_body.rindex("TWIM_ENABLE_ENABLE_Enabled")
    assert recovery_body.rindex("PSEL.SCL") < enable
    assert recovery_body.rindex("PSEL.SDA") < enable, (
        "timeout recovery must reconnect both pins before enabling TWIM")
    assert "p_twim->EVENTS_ERROR = 0" in recovery_body, (
        "timeout recovery must clear a sticky ERROR event before the next transaction")
    assert "p_twim->ERRORSRC = p_twim->ERRORSRC" in recovery_body, (
        "timeout recovery must clear sticky TWIM error-source bits")

    service_start = source.index("void TwoWire::onService")
    service_end = source.index("#if WIRE_INTERFACES_COUNT", service_start)
    service_body = source[service_start:service_end]
    assert service_body.count("boundedRxQuantity") >= 2, (
        "secondary-mode RX DMA length and received head must reserve the ring sentinel")


def test_shared_i2c_fault_containment_guards():
    firmware = HERE.parent / "01_Band_nRF52" / "src"
    main = (firmware / "main.cpp").read_text()
    timeout_header = (firmware / "HRM-twim-timeout.h").read_text()
    timeout_source = (firmware / "HRM-Wire-timeout.cpp").read_text()

    assert "bool takeTimeout()" in timeout_header
    assert "void recoverBus(uint8_t sda_pin, uint8_t scl_pin)" in timeout_header
    assert "hrm_twim_timeout_latched = true" in timeout_source
    assert "void hrm_twim::recoverBus" in timeout_source
    assert "shared_i2c_apply_fault();" in main
    assert "deadlineReachedOrImmediate(now, hr_next_action_ms)" in main, (
        "zero HR retry deadline must remain an immediate sentinel after long uptime")
    assert "shared_i2c_bus_clear_attempted" in main
    assert "recoverBus(HR_SDA_PIN, HR_SCL_PIN)" in main, (
        "a preflight line-low fault must reach bounded one-shot bus recovery")

    inactive_start = main.index("if (band_state != BAND_ACTIVE)")
    inactive_end = main.index("if (!hr_health.canSample())", inactive_start)
    inactive_body = main[inactive_start:inactive_end]
    assert inactive_body.count("hr_sleep();") == 1
    assert "if (hr_may_be_awake || hr_health.sensorConfirmed() || hr_health.canSample())" in inactive_body, (
        "MAX30102 shutdown must remain edge-triggered from physical/health state outside ACTIVE")

    runtime_failure_start = main.index("if (!io_ok)", inactive_end)
    runtime_failure_end = main.index("hr_health.noteSampleSuccess(", runtime_failure_start)
    runtime_failure_body = main[runtime_failure_start:runtime_failure_end]
    assert "hr_health.noteSampleFailure()" in runtime_failure_body
    assert "hr_enter_shutdown()" not in runtime_failure_body, (
        "one runtime sample failure must not issue another bus write or power-cycle the sensor")
    assert "hr_health.sensorConfirmed()" in runtime_failure_body
    assert "? 0 : MFR_BPM_MALFUNCTION" in runtime_failure_body, (
        "runtime failures must retain connected/waiting semantics until bounded health evidence faults")
    assert "static bool hr_wake(bool fresh_session)" in main
    assert "if (fresh_session) hr_beat_timing.resetSession();" in main
    assert "hr_wake(!was_confirmed)" in main, (
        "transient recovery must preserve the last-valid-beat timer while fresh/reconnected sessions reset it")

    health_header = (firmware / "HRM-heart-sensor-health.h").read_text()
    assert "kConsecutiveSampleFailures = 3" in health_header
    assert "kFaultStrikes = 3" in health_header
    assert "kConfirmationSuccesses = 3" in health_header
    stable_match = re.search(r"kStableSuccessesToClearStrikes\s*=\s*(\d+)", health_header)
    poll_match = re.search(r"#define HR_POLL_MS\s+(\d+)", main)
    assert stable_match and poll_match
    assert int(stable_match.group(1)) * int(poll_match.group(1)) >= 5000, (
        "fault-strike forgiveness must require at least five seconds of healthy FIFO-data polls")

    apply_start = main.index("static void apply_state()")
    apply_end = main.index("// ---- GATT callbacks", apply_start)
    apply_body = main[apply_start:apply_end]
    inactive_publish = apply_body.index("hr_publish_inactive();")
    advert_start = apply_body.index("start_adv_with(mfr_data, MFR_LEN);")
    assert inactive_publish < advert_start, (
        "STANDBY/INJECT must clear stale ACTIVE BPM/beat age before building their advert")

    sleep_start = main.index("static void hr_sleep()")
    sleep_end = main.index("static void hr_sort", sleep_start)
    sleep_body = main[sleep_start:sleep_end]
    assert "hr_publish_inactive();" in sleep_body
    assert "MFR_BPM_MALFUNCTION" not in sleep_body, (
        "an intentionally shut-down sensor is waiting, not malfunctioning")

    assert "static hrm::HeartBeatTiming hr_beat_timing;" in main
    assert "hr_beat_timing.resetEstimator();" in main
    assert "hr_beat_timing.noteBeat(now, interval_ms)" in main
    assert "hr_last_beat_ms" not in main, (
        "presentation age and estimator interval anchors must not share one timestamp")

    assert "bool sampled_fifo_data = false;" in main
    assert "sampled_fifo_data = true;" in main
    assert "hr_health.noteSampleSuccess(sampled_fifo_data);" in main, (
        "empty FIFO polls must not count toward confirmation or strike forgiveness")
    assert 'band_state != BAND_ACTIVE ? "inactive"' in main, (
        "serial diagnostics must not label an intentionally inactive sensor as faulted")

    helpers = ("max17048_read16", "hr_read_reg", "hr_write_reg")
    for index, name in enumerate(helpers):
        start = main.index(f"static bool {name}")
        following = [main.find("static bool ", start + 1),
                     main.find("static void ", start + 1)]
        end = min(pos for pos in following if pos != -1)
        body = main[start:end]
        assert "shared_i2c_can_start()" in body, f"{name} bypasses shared I2C backoff"
        assert "shared_i2c_consume_timeout()" in body, f"{name} does not surface TWIM timeouts"


# --- 3. Sniffer cross-checks (real code from 01_Band_nRF52/tools/) -------------
# Mirrors of the sniffers' output formats, built from the EXPECTED fields.

def mirror_decode(exp: dict) -> str:
    if exp["kind"] == "BAND":
        out = f"BAND state={exp['state_name']} bpm={exp['bpm']:3d} idp={1 if exp['identity_present'] else 0}"
        if exp["legacy"]:
            return out + " (legacy 12B)"
        out += f" orig={exp['orig']} boot={exp['boot']} seq={exp['seq']} hops={exp['hops']}"
        if exp["extended_age"]:
            age = "none" if exp["measurement_age"] is None else exp["measurement_age"]
            out += f" measurement_age={age}"
        return out
    if exp["kind"] == "BNDI":
        return (f"BNDI orig={exp['orig']} ver={exp['version']} "
                f"frag={exp['index'] + 1}/{exp['total']} hops={exp['hops']} "
                f"chunk={exp['chunk_utf8']!r}")
    if exp["kind"] == "BNDN":
        entries = " ".join(f"{e['id']}@{e['rssi']}dBm" for e in exp["entries"])
        return (f"BNDN reporter={exp['reporter']} seq={exp['seq']} "
                f"hops={exp['hops']} n={exp['count']} [{entries}]")
    raise AssertionError(exp["kind"])


def mirror_classify(exp: dict) -> tuple:
    if exp["kind"] == "BAND":
        if exp["legacy"]:
            return ("BAND-legacy", "?", 0, "")
        detail = f"seq={exp['seq']} state={exp['state']}"
        if exp["extended_age"]:
            age = "none" if exp["measurement_age"] is None else exp["measurement_age"]
            detail += f" measurement_age={age}"
        return ("BAND", exp["orig"], exp["hops"], detail)
    if exp["kind"] == "BNDI":
        return ("BNDI", exp["orig"], exp["hops"], f"frag={exp['index'] + 1}/{exp['total']}")
    if exp["kind"] == "BNDN":
        entries = " ".join(f"{e['id']}@{e['rssi']}" for e in exp["entries"])
        return ("BNDN", exp["reporter"], exp["hops"],
                f"seq={exp['seq']} n={exp['count']} [{entries}]")
    raise AssertionError(exp["kind"])


def test_mesh_sniff_decode():
    for v in VECTORS:
        bleak_view = bytes.fromhex(v["on_air_hex"])[2:]   # bleak strips the company id
        got = mesh_sniff.decode(bleak_view)
        want = mirror_decode(v["expected"])
        assert got == want, f"[{v['name']}] mesh_sniff.decode drift:\n  got  {got!r}\n  want {want!r}"


def test_mesh_sniff_long_classify():
    for v in VECTORS:
        bleak_view = bytes.fromhex(v["on_air_hex"])[2:]
        got = mesh_sniff_long.classify(bleak_view)
        want = mirror_classify(v["expected"])
        assert got == want, f"[{v['name']}] mesh_sniff_long.classify drift:\n  got  {got}\n  want {want}"


def test_find_mode_map_control_enters_300ms_before_sos_dome():
    content = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" / "ContentView.swift").read_text()
    scanner = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" / "BLEScanner.swift").read_text()
    transition = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" / "ModeTransition.swift").read_text()

    assert "func depthBottomEntrance(delay: Double = 0.88)" in transition

    dome = re.search(
        r"SOSDomeButton\(.*?\)\s*\.ignoresSafeArea\(\)\s*"
        r"(?:\s*//[^\n]*\n)*\s*\.depthBottomEntrance\(\)",
        content,
        re.S,
    )
    assert dome, "SOS dome must retain the 0.88 s default entrance"

    map_switch = re.search(
        r"\.accessibilityLabel\(viewMode == \.list.*?"
        r"\.depthBottomEntrance\(delay:\s*(?P<delay>[0-9.]+)\)",
        content,
        re.S,
    )
    assert map_switch, "map/list switch must have an explicit entrance lead"
    map_delay = float(map_switch.group("delay"))
    assert abs((0.88 - map_delay) - 0.30) < 1e-9, (
        "map/list switch must fly in about 300 ms before the SOS dome")

    assert "sosSignalDelayNanoseconds" not in content, (
        "the 300 ms request is UI entrance ordering, not an SOS radio delay")
    assert "sosWakeTask" not in content
    assert "func prepareWakeAll() -> (() -> Int)?" not in scanner

    activate = re.search(
        r"private func activateSOS\(\) -> Bool \{(?P<body>.*?)\n    \}",
        content,
        re.S,
    )
    assert activate, "activateSOS() body missing"
    body = activate.group("body")
    signal = body.index("scanner.wakeAll()")
    animation = body.index("sosRadiateStart = Date()")
    assert signal < animation, "wake must be enqueued immediately before showing a successful cascade"


def test_hr_minute_duty_cycle_and_measurement_age_guards():
    firmware = (HERE.parent / "01_Band_nRF52" / "src" / "main.cpp").read_text()
    row = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" / "BandRow.swift").read_text()
    scanner = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" / "BLEScanner.swift").read_text()
    freshness = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" / "HRMHeartMeasurementFreshness.swift").read_text()

    assert "#define HR_MEASUREMENT_PERIOD_MS 60000" in firmware
    assert "#define HR_MEASUREMENT_WINDOW_MS 10000" in firmware
    assert "hr_measurement_schedule.beginWindow(now);" in firmware
    assert "hr_measurement_schedule.finishWindow();" in firmware
    assert "hr_pause_sampling();" in firmware

    # Repeated adverts carry the last BPM while the sensor rests. Persist the
    # producer cursor and original anchor; packet receipt alone may not refresh it.
    assert "producerBoot: parsed.producerBoot" in scanner
    assert "producerSequence: parsed.producerSequence" in scanner
    assert "let producerBoot: UInt8? = data.count >= 18 ? data[15] : nil" in scanner
    assert "UInt16(data[16]) | (UInt16(data[17]) << 8)" in scanner
    assert "let delta = sequence &- other.sequence" in freshness
    assert "delta < 0x8000" in freshness
    assert "delta < 0x80" in freshness
    assert "livenessCounter: parsed.livenessCounter" in scanner
    assert "let livenessCounter: UInt8? = data.count >= 12 ? data[9] : nil" in scanner
    assert "lastBeatTime = min(existing, candidate)" in freshness
    assert "displayBPM = 0" in freshness
    assert "band.bpmUpdatedAt = now\n" not in scanner

    # Every current mesh BAND packet carries the uncapped age so a fresh app
    # launch can reconstruct an hours/days-old measurement instead of hovering
    # at the legacy byte's 254-second cap.
    assert "#define MFR_OFFSET_MEASUREMENT_AGE  19" in firmware
    assert "#define MFR_LEN                     23" in firmware
    assert "hr_measurement_clock.recordMeasurement(now);" in firmware
    assert "hr_measurement_clock.observe(now);" in firmware
    assert "hr_age_s=%lu" in firmware
    assert "if data.count >= 23" in scanner
    assert "UInt32(data[22]) << 24" in scanner
    assert "raw == UInt32.max ? nil : Int(raw)" in scanner

    # The visible clock must keep increasing beyond seconds.
    assert 'return "\\(minutes)m \\(secs)s"' in row
    assert 'return "\\(hours)h \\(mins)m"' in row
    assert 'return "\\(days)d \\(hrs)h"' in row
    assert '.accessibilityLabel("Last HR measurement \\(Self.formatDuration(elapsed)) ago")' in row
    frozen_start = row.index("private var frozenHeart")
    frozen_end = row.index("private var signalLabel", frozen_start)
    frozen = row[frozen_start:frozen_end]
    assert frozen.count("beatAgeBadge") == 3, (
        "unreachable rows must keep the last-measurement clock running in every sensor state")


def test_inactive_state_advances_life_generation_before_clearing_bpm():
    """A semantic BPM clear must never reuse the ACTIVE packet generation."""
    firmware = (HERE.parent / "01_Band_nRF52" / "src" / "main.cpp").read_text()
    apply_state = firmware[firmware.index("static void apply_state()") :]
    apply_state = apply_state[: apply_state.index("// ---- GATT callbacks")]

    advance = apply_state.index("life_generation_advance();")
    clear = apply_state.index("hr_publish_inactive();")
    advertise = apply_state.index("start_adv_with(mfr_data, MFR_LEN);")
    assert advance < clear < advertise

    tick_start = firmware.index("static void tick()")
    tick_end = firmware.index("// ---- Serial control", tick_start)
    tick = firmware[tick_start:tick_end]
    assert "band_state != BAND_ACTIVE" in tick
    assert "life_generation_advance();" not in tick
    assert "start_adv_with(mfr_data, MFR_LEN);" in tick


def test_ios_restore_hides_stale_heart_before_publish():
    """Modern and pre-feature rows normalize heart state before republishing."""
    scanner = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" /
               "BLEScanner.swift").read_text()
    restore = scanner[scanner.index("private func restoreSession()") :]
    restore = restore[: restore.index("// MARK: - CBCentralManagerDelegate")]
    marker = "band.normalizeHeartPresentationForRestore("
    assert marker in restore
    presentation = restore.index(marker)
    insert = restore.index("bandsByMesh[band.id] = band")
    publish = restore.index("republishBands()")
    assert presentation < insert < publish
    assert "else if elapsed >= Self.bpmStaleAfter" not in restore

    maintenance = scanner[scanner.index("private func recomputeReachability()") :]
    maintenance = maintenance[: maintenance.index("fileprivate func enqueue", 0)]
    assert "normalizedBand.normalizeHeartPresentationForRestore(" in maintenance
    assert "updated.heartFreshness = normalizedBand.heartFreshness" in maintenance

    models = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" /
              "BandModels.swift").read_text()
    legacy = models[models.index("bpm = HRMHeartMeasurementFreshness.legacyDisplayBPM(") :]
    legacy = legacy[: legacy.index("\n    }")]
    assert "lastReceivedBpm = bpm" in legacy

    freshness = (HERE.parent / "03_iOSApp" / "Soteria" / "Soteria" /
                 "HRMHeartMeasurementFreshness.swift").read_text()
    ingest = freshness[freshness.index("mutating func ingest(") :]
    ingest = ingest[: ingest.index("    /// Re-renders persisted heart state")]
    assert "if accepted {\n            receivedBPM = rawBPM\n        }" in ingest
    assert "accepted || receivedBPM == nil" not in ingest


# --- standalone runner ----------------------------------------------------------

if __name__ == "__main__":
    tests = [
        test_reference_parser_matches_expected,
        test_structural_invariants,
        test_ios_battery_ingest_and_range_guards,
        test_ios_unknown_battery_shows_warning,
        test_ios_inject_reset_button_uses_full_label,
        test_ios_toolbar_icon_labels_share_a_vertical_centerline,
        test_ios_map_backdrop_is_opaque,
        test_firmware_battery_refresh_safety_guards,
        test_low_battery_warning_integration_guards,
        test_nrf52_wire_has_bounded_twim_waits,
        test_shared_i2c_fault_containment_guards,
        test_find_mode_map_control_enters_300ms_before_sos_dome,
        test_hr_minute_duty_cycle_and_measurement_age_guards,
        test_inactive_state_advances_life_generation_before_clearing_bpm,
        test_ios_restore_hides_stale_heart_before_publish,
        test_mesh_sniff_decode,
        test_mesh_sniff_long_classify,
    ]
    failed = 0
    for t in tests:
        try:
            t()
            print(f"PASS  {t.__name__}")
        except AssertionError as e:
            failed += 1
            print(f"FAIL  {t.__name__}\n      {e}")
    print(f"\n{len(tests) - failed}/{len(tests)} test groups passed "
          f"({len(VECTORS)} vectors)")
    sys.exit(1 if failed else 0)
