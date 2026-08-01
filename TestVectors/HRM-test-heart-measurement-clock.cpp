#include <assert.h>
#include <stdint.h>
#include <stdio.h>

#include "../01_Band_nRF52/src/HRM-HeartMeasurementClock.h"

static void test_no_measurement_has_explicit_unknown_sentinels()
{
    hrm::HeartMeasurementClock clock;
    clock.observe(1000U);
    assert(!clock.hasMeasurement());
    assert(clock.ageSeconds() == UINT32_MAX);
    assert(clock.legacyAgeSeconds() == 0xFFU);
}

static void test_age_accumulates_seconds_without_losing_millisecond_remainder()
{
    hrm::HeartMeasurementClock clock;
    clock.recordMeasurement(1000U);
    clock.observe(1999U);
    assert(clock.ageSeconds() == 0U);
    clock.observe(2001U);
    assert(clock.ageSeconds() == 1U);
    clock.observe(3500U);
    assert(clock.ageSeconds() == 2U);
    clock.observe(4000U);
    assert(clock.ageSeconds() == 3U);
}

static void test_new_measurement_resets_the_elapsed_age()
{
    hrm::HeartMeasurementClock clock;
    clock.recordMeasurement(10U);
    clock.observe(7010U);
    assert(clock.ageSeconds() == 7U);
    clock.recordMeasurement(7025U);
    assert(clock.ageSeconds() == 0U);
}

static void test_millis_rollover_does_not_reset_or_stop_the_clock()
{
    hrm::HeartMeasurementClock clock;
    clock.recordMeasurement(UINT32_MAX - 500U);
    clock.observe(499U);
    assert(clock.ageSeconds() == 1U);
    clock.observe(1499U);
    assert(clock.ageSeconds() == 2U);
}

static void test_sparse_observation_larger_than_signed_half_range_advances()
{
    hrm::HeartMeasurementClock clock;
    clock.recordMeasurement(0U);
    clock.observe(0x800003E8U);
    assert(clock.ageSeconds() == 2147484U);
}

static void test_legacy_byte_caps_but_full_age_keeps_advancing()
{
    hrm::HeartMeasurementClock clock;
    clock.recordMeasurement(0U);
    clock.observe(255000U);
    assert(clock.legacyAgeSeconds() == 254U);
    assert(clock.ageSeconds() == 255U);
    clock.observe(7205000U);
    assert(clock.legacyAgeSeconds() == 254U);
    assert(clock.ageSeconds() == 7205U);
}

static void test_full_age_saturates_instead_of_wrapping_to_a_false_recent_value()
{
    hrm::HeartMeasurementClock clock;
    uint32_t now = 0U;
    clock.recordMeasurement(now);
    for (int i = 0; i < 1001; ++i) {
        now += UINT32_MAX;
        clock.observe(now);
    }
    assert(clock.ageSeconds() == UINT32_MAX - 1U);
    now += UINT32_MAX;
    clock.observe(now);
    assert(clock.ageSeconds() == UINT32_MAX - 1U);
}

int main()
{
    test_no_measurement_has_explicit_unknown_sentinels();
    test_age_accumulates_seconds_without_losing_millisecond_remainder();
    test_new_measurement_resets_the_elapsed_age();
    test_millis_rollover_does_not_reset_or_stop_the_clock();
    test_sparse_observation_larger_than_signed_half_range_advances();
    test_legacy_byte_caps_but_full_age_keeps_advancing();
    test_full_age_saturates_instead_of_wrapping_to_a_false_recent_value();
    puts("HRM heart-measurement clock tests: PASS");
    return 0;
}
