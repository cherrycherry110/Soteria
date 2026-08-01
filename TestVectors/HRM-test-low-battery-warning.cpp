#include <assert.h>
#include <stdint.h>
#include <stdio.h>

#include "../01_Band_nRF52/src/HRM-FindMeWindow.h"
#include "../01_Band_nRF52/src/HRM-LowBatteryWarning.h"

using hrm::FindMeWindow;
using hrm::LowBatteryWarning;

static void test_unknown_and_noncritical_battery_are_silent() {
    LowBatteryWarning warning;
    assert(!warning.update(0, false, 0, false, false));
    assert(!warning.update(1, true, LowBatteryWarning::kAlmostEmptyPercent + 1,
                           false, false));
}

static void test_three_quick_beeps_repeat_every_ten_minutes() {
    LowBatteryWarning warning;
    const uint32_t start = 1000;

    assert(warning.update(start, true, LowBatteryWarning::kAlmostEmptyPercent,
                          false, false));
    assert(warning.burstActive());
    assert(warning.update(start + 99, true, 0, false, false));
    assert(!warning.update(start + 100, true, 0, false, false));
    assert(warning.burstActive());
    assert(warning.update(start + 200, true, 0, false, false));
    assert(!warning.update(start + 300, true, 0, false, false));
    assert(warning.update(start + 400, true, 0, false, false));
    assert(warning.update(start + 499, true, 0, false, false));
    assert(!warning.update(start + 500, true, 0, false, false));
    assert(!warning.burstActive());

    assert(!warning.update(start + LowBatteryWarning::kRepeatIntervalMs - 1,
                           true, 0, false, false));
    assert(warning.update(start + LowBatteryWarning::kRepeatIntervalMs,
                          true, 0, false, false));
}

static void test_loop_cadence_yields_exactly_three_edges_per_burst() {
    LowBatteryWarning warning;
    const uint32_t interval = LowBatteryWarning::kRepeatIntervalMs;
    const uint32_t expected_edges[] = {
        0, 200, 400,
        interval, interval + 200, interval + 400,
        2 * interval, 2 * interval + 200, 2 * interval + 400,
    };
    uint8_t edge_count = 0;
    bool was_on = false;

    for (uint32_t now = 0; now <= 2 * interval + 500; now += 50) {
        const bool on = warning.update(now, true, 0, false, false);
        if (on && !was_on) {
            assert(edge_count < sizeof(expected_edges) / sizeof(expected_edges[0]));
            assert(now == expected_edges[edge_count]);
            ++edge_count;
        }
        was_on = on;
    }

    assert(edge_count == sizeof(expected_edges) / sizeof(expected_edges[0]));
}

static void test_sos_suppresses_and_preempts_warning() {
    LowBatteryWarning warning;

    assert(!warning.update(0, true, 5, true, false));
    assert(!warning.burstActive());
    assert(!warning.update(900, true, 5, true, false));

    assert(warning.update(1000, true, 5, false, false));
    assert(warning.burstActive());
    assert(!warning.update(1050, true, 5, true, false));
    assert(!warning.burstActive());

    assert(warning.update(2000, true, 5, false, false));
    assert(warning.burstActive());
}

static void test_low_first_seen_during_prolonged_sos_warns_on_release() {
    LowBatteryWarning warning;
    const uint32_t sos_started = 0xF0000000u;

    assert(!warning.update(sos_started, true, 5, true, false));
    assert(!warning.burstActive());

    // More than 2^31 ms later, after millis() has wrapped, the suppressed
    // warning is still pending and must start as soon as SOS releases.
    const uint32_t released = sos_started + 0x80000001u;
    assert(warning.update(released, true, 5, false, false));
    assert(warning.burstActive());
}

static void test_preempted_burst_survives_prolonged_sos() {
    LowBatteryWarning warning;
    const uint32_t burst_started = UINT32_MAX - 20u;

    assert(warning.update(burst_started, true, 5, false, false));
    const uint32_t sos_started = burst_started + 5u;
    assert(!warning.update(sos_started, true, 5, true, false));
    assert(!warning.burstActive());

    const uint32_t released = sos_started + 0x80000001u;
    assert(warning.update(released, true, 5, false, false));
    assert(warning.burstActive());
}

static void test_scheduled_warning_becomes_due_during_prolonged_sos() {
    LowBatteryWarning warning;
    const uint32_t first_burst = 0xF0000000u;

    assert(warning.update(first_burst, true, 5, false, false));
    assert(!warning.update(first_burst + 500u, true, 5, false, false));

    const uint32_t sos_started = first_burst + 1000u;
    assert(!warning.update(sos_started, true, 5, true, false));

    // This release is more than the signed half-range beyond the original
    // ten-minute deadline and also crosses millis() zero.
    const uint32_t released = sos_started + 0x80000001u +
                              LowBatteryWarning::kRepeatIntervalMs;
    assert(warning.update(released, true, 5, false, false));
    assert(warning.burstActive());
}

static void test_brief_suppression_before_deadline_preserves_cadence() {
    LowBatteryWarning warning;

    assert(warning.update(100, true, 5, false, false));
    assert(!warning.update(600, true, 5, false, false));
    assert(!warning.update(1000, true, 5, true, false));
    assert(!warning.update(2000, true, 5, false, false));
    assert(!warning.update(600099, true, 5, false, false));
    assert(warning.update(600100, true, 5, false, false));
}

static void test_explicit_actuator_use_defers_warning() {
    LowBatteryWarning warning;

    assert(!warning.update(100, true, 0, false, true));
    assert(!warning.update(200, true, 0, false, true));
    assert(warning.update(201, true, 0, false, false));

    assert(!warning.update(250, true, 0, false, true));
    assert(warning.update(300, true, 0, false, false));
}

static void test_real_find_me_window_preempts_then_releases_warning() {
    FindMeWindow find_me;
    LowBatteryWarning warning;

    assert(warning.update(0, true, 0, false, false));

    const bool find_me_started = find_me.update(50, 1);
    assert(find_me_started);
    assert(!warning.update(50, true, 0, false, find_me_started));
    assert(!warning.burstActive());

    const uint32_t find_me_last_ms = 50 + FindMeWindow::kDurationMs - 1;
    assert(find_me.update(find_me_last_ms, 1));
    assert(!warning.update(find_me_last_ms, true, 0, false, true));

    const uint32_t released_at = 50 + FindMeWindow::kDurationMs;
    assert(!find_me.update(released_at, 1));
    assert(warning.update(released_at, true, 0, false, false));
}

static void test_recovery_rearms_an_immediate_warning() {
    LowBatteryWarning warning;

    assert(warning.update(100, true, 0, false, false));
    assert(!warning.update(600, true,
                           LowBatteryWarning::kAlmostEmptyPercent + 1,
                           false, false));
    assert(warning.update(700, true, LowBatteryWarning::kAlmostEmptyPercent,
                          false, false));
}

static void test_repeat_deadline_survives_millis_wraparound() {
    LowBatteryWarning warning;
    const uint32_t start = UINT32_MAX - 250;

    assert(warning.update(start, true, 0, false, false));
    assert(!warning.update(start + 500, true, 0, false, false));
    assert(!warning.update(start + LowBatteryWarning::kRepeatIntervalMs - 1,
                           true, 0, false, false));
    assert(warning.update(start + LowBatteryWarning::kRepeatIntervalMs,
                          true, 0, false, false));
}

int main() {
    test_unknown_and_noncritical_battery_are_silent();
    test_three_quick_beeps_repeat_every_ten_minutes();
    test_loop_cadence_yields_exactly_three_edges_per_burst();
    test_sos_suppresses_and_preempts_warning();
    test_low_first_seen_during_prolonged_sos_warns_on_release();
    test_preempted_burst_survives_prolonged_sos();
    test_scheduled_warning_becomes_due_during_prolonged_sos();
    test_brief_suppression_before_deadline_preserves_cadence();
    test_explicit_actuator_use_defers_warning();
    test_real_find_me_window_preempts_then_releases_warning();
    test_recovery_rearms_an_immediate_warning();
    test_repeat_deadline_survives_millis_wraparound();
    puts("PASS HRM low-battery warning scheduler tests");
    return 0;
}
