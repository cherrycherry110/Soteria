#include <assert.h>
#include <stdint.h>
#include <stdio.h>

#include "../01_Band_nRF52/src/HRM-HeartMeasurementSchedule.h"

static void test_first_window_is_immediate_and_bounded()
{
    hrm::HeartMeasurementSchedule schedule(60000U, 10000U);
    assert(schedule.startDue(1234U));
    schedule.beginWindow(1234U);
    assert(schedule.windowActive());
    assert(!schedule.windowExpired(11233U));
    assert(schedule.windowExpired(11234U));
}

static void test_success_finishes_window_without_changing_start_to_start_cadence()
{
    hrm::HeartMeasurementSchedule schedule(60000U, 10000U);
    schedule.beginWindow(1000U);
    schedule.finishWindow();
    assert(!schedule.windowActive());
    assert(!schedule.startDue(60999U));
    assert(schedule.startDue(61000U));
}

static void test_timeout_waits_until_the_next_sixty_second_boundary()
{
    hrm::HeartMeasurementSchedule schedule(60000U, 10000U);
    schedule.beginWindow(5000U);
    assert(schedule.windowExpired(15000U));
    schedule.finishWindow();
    assert(!schedule.startDue(64999U));
    assert(schedule.startDue(65000U));
}

static void test_reset_rearms_an_immediate_window()
{
    hrm::HeartMeasurementSchedule schedule(60000U, 10000U);
    schedule.beginWindow(9000U);
    schedule.finishWindow();
    schedule.reset();
    assert(schedule.startDue(9010U));
}

static void test_period_and_window_are_rollover_safe()
{
    hrm::HeartMeasurementSchedule schedule(60000U, 10000U);
    const uint32_t start = UINT32_MAX - 5000U;
    schedule.beginWindow(start);
    assert(!schedule.windowExpired(4998U));
    assert(schedule.windowExpired(4999U));
    schedule.finishWindow();
    assert(!schedule.startDue(54998U));
    assert(schedule.startDue(54999U));
}

static void test_sparse_updates_do_not_miss_an_overdue_window()
{
    hrm::HeartMeasurementSchedule schedule(60000U, 10000U);
    schedule.beginWindow(0U);
    schedule.finishWindow();
    assert(schedule.startDue(0x80000010U));
}

int main()
{
    test_first_window_is_immediate_and_bounded();
    test_success_finishes_window_without_changing_start_to_start_cadence();
    test_timeout_waits_until_the_next_sixty_second_boundary();
    test_reset_rearms_an_immediate_window();
    test_period_and_window_are_rollover_safe();
    test_sparse_updates_do_not_miss_an_overdue_window();
    puts("HRM heart-measurement schedule tests: PASS");
    return 0;
}
