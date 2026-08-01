#include <assert.h>
#include <stdint.h>
#include <stdio.h>

#include "../01_Band_nRF52/src/HRM-FindMeWindow.h"

using hrm::FindMeWindow;

static void test_initial_state_is_inactive() {
    FindMeWindow window;
    assert(!window.update(0, 0));
    assert(!window.active());
}

static void test_command_runs_for_exactly_ten_seconds() {
    FindMeWindow window;

    assert(window.update(100, 1));
    assert(window.update(100 + FindMeWindow::kDurationMs - 1, 1));
    assert(!window.update(100 + FindMeWindow::kDurationMs, 1));
    assert(!window.active());
}

static void test_command_starts_immediately_and_emits_50ms_pulses() {
    FindMeWindow window;
    const uint32_t start = 1000;

    assert(FindMeWindow::kBurstOnMs == 50u);
    assert(FindMeWindow::kBurstOffMs == 150u);
    assert(FindMeWindow::kBurstPeriodMs == 200u);

    assert(window.update(start, 1));
    assert(window.outputOn(start));
    assert(window.update(start + FindMeWindow::kBurstOnMs - 1u, 1));
    assert(window.outputOn(start + FindMeWindow::kBurstOnMs - 1u));

    assert(window.update(start + FindMeWindow::kBurstOnMs, 1));
    assert(!window.outputOn(start + FindMeWindow::kBurstOnMs));
    assert(window.update(start + FindMeWindow::kBurstPeriodMs - 1u, 1));
    assert(!window.outputOn(start + FindMeWindow::kBurstPeriodMs - 1u));
    assert(window.update(start + FindMeWindow::kBurstPeriodMs, 1));
    assert(window.outputOn(start + FindMeWindow::kBurstPeriodMs));

    assert(!window.update(start + FindMeWindow::kDurationMs, 1));
    assert(!window.outputOn(start + FindMeWindow::kDurationMs));
}

static void test_expired_command_never_resurrects() {
    FindMeWindow window;

    assert(window.update(100, 1));
    assert(!window.update(100 + FindMeWindow::kDurationMs, 1));
    assert(!window.update(0x80000000u + 100u + FindMeWindow::kDurationMs, 1));
    assert(!window.update(99, 1));
}

static void test_window_survives_millis_wraparound_and_zero_deadline() {
    FindMeWindow window;
    const uint32_t start = UINT32_MAX - (FindMeWindow::kDurationMs - 1u);

    assert(window.update(start, 1));
    assert(window.update(UINT32_MAX, 1));
    assert(!window.update(0, 1));
    assert(!window.active());
}

static void test_new_command_restarts_window_and_burst_phase() {
    FindMeWindow window;

    assert(window.update(100, 1));
    assert(window.update(275, 1));
    assert(!window.outputOn(275));
    assert(window.update(275, 2));
    assert(window.outputOn(275));
    assert(window.update(275 + FindMeWindow::kDurationMs - 1, 2));
    assert(!window.update(275 + FindMeWindow::kDurationMs, 2));
}

static void test_burst_cadence_survives_millis_wraparound() {
    FindMeWindow window;
    const uint32_t start = UINT32_MAX - (FindMeWindow::kBurstOnMs - 1u);

    assert(window.update(start, 1));
    assert(window.outputOn(start));
    assert(window.update(UINT32_MAX, 1));
    assert(window.outputOn(UINT32_MAX));
    assert(window.update(0, 1));
    assert(!window.outputOn(0));
    assert(window.update(FindMeWindow::kBurstOffMs - 1u, 1));
    assert(!window.outputOn(FindMeWindow::kBurstOffMs - 1u));
    assert(window.update(FindMeWindow::kBurstOffMs, 1));
    assert(window.outputOn(FindMeWindow::kBurstOffMs));
}

static void test_request_generation_can_wrap_to_zero() {
    FindMeWindow window;

    assert(window.update(100, UINT32_MAX));
    assert(!window.update(100 + FindMeWindow::kDurationMs, UINT32_MAX));
    assert(window.update(20000, 0));
    assert(window.active());
}

int main() {
    test_initial_state_is_inactive();
    test_command_runs_for_exactly_ten_seconds();
    test_command_starts_immediately_and_emits_50ms_pulses();
    test_expired_command_never_resurrects();
    test_window_survives_millis_wraparound_and_zero_deadline();
    test_new_command_restarts_window_and_burst_phase();
    test_burst_cadence_survives_millis_wraparound();
    test_request_generation_can_wrap_to_zero();
    puts("PASS HRM Find Me window tests");
    return 0;
}
