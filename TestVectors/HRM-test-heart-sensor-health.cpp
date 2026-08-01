#include "../01_Band_nRF52/src/HRM-heart-sensor-health.h"

#include <cstdint>
#include <iostream>

static int failures = 0;

static void expect(bool condition, const char* message)
{
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        failures++;
    }
}

static void confirmHealthy(hrm::HeartSensorHealth& health)
{
    health.noteConfigureSuccess();
    for (uint8_t i = 0; i < hrm::HeartSensorHealth::kConfirmationSuccesses; ++i) {
        health.noteSampleSuccess(true);
    }
}

static void triggerRecovery(hrm::HeartSensorHealth& health)
{
    bool requested = false;
    for (uint8_t i = 0; i < hrm::HeartSensorHealth::kConsecutiveSampleFailures; ++i) {
        requested = health.noteSampleFailure();
    }
    expect(requested, "the bounded consecutive-failure threshold must request recovery");
}

int main()
{
    hrm::HeartSensorHealth health;
    expect(!health.sensorConfirmed() && !health.canSample(),
           "boot must publish sensor unavailable until the hardware proves itself");

    health.noteConfigureSuccess();
    expect(!health.sensorConfirmed() && health.canSample(),
           "configuration alone must enter probation, not flicker malfunction away");
    for (uint8_t i = 1; i < hrm::HeartSensorHealth::kConfirmationSuccesses; ++i) {
        health.noteSampleSuccess(true);
        expect(!health.sensorConfirmed(),
               "probation must require the full run of successful FIFO transactions");
    }
    health.noteSampleSuccess(true);
    expect(health.sensorConfirmed(),
           "a stable configured sensor must become connected");

    for (uint8_t i = 1; i < hrm::HeartSensorHealth::kConsecutiveSampleFailures; ++i) {
        expect(!health.noteSampleFailure(),
               "one or two transient FIFO failures must not reset or power-cycle the sensor");
        expect(health.sensorConfirmed() && health.canSample(),
               "transient FIFO failures must remain connected and publish waiting, not malfunction");
    }
    health.noteSampleSuccess(true);
    expect(health.consecutiveSampleFailures() == 0,
           "a successful transaction must clear the transient failure streak");

    triggerRecovery(health);
    expect(health.sensorConfirmed() && !health.canSample(),
           "first sustained failure must recover while retaining connected semantics");
    health.noteConfigureSuccess();
    expect(health.sensorConfirmed() && health.canSample(),
           "a successful recovery must resume sampling without an exclamation-state pulse");

    // Repeated sustained faults without a long stable run are a real malfunction.
    for (uint8_t episode = 1; episode < hrm::HeartSensorHealth::kFaultStrikes; ++episode) {
        triggerRecovery(health);
        if (episode + 1 < hrm::HeartSensorHealth::kFaultStrikes) {
            expect(health.sensorConfirmed(),
                   "malfunction must be debounced across bounded recovery episodes");
            health.noteConfigureSuccess();
        }
    }
    expect(!health.sensorConfirmed(),
           "repeated sustained recovery episodes must eventually publish malfunction");

    // A faulted/reconnected sensor must prove stable before removing '!'.
    health.noteConfigureSuccess();
    for (uint8_t i = 1; i < hrm::HeartSensorHealth::kConfirmationSuccesses; ++i) {
        health.noteSampleSuccess(true);
        expect(!health.sensorConfirmed(),
               "a reconnect must stay faulted throughout probation");
    }
    health.noteSampleSuccess(true);
    expect(health.sensorConfirmed(),
           "a stable reconnect must return from malfunction to connected/waiting");

    // Empty FIFO polls prove the bus is responsive, but not that the complete
    // FIFO-data path is healthy enough to confirm or forgive old fault strikes.
    health.reset();
    health.noteConfigureSuccess();
    for (uint8_t i = 0; i < hrm::HeartSensorHealth::kConfirmationSuccesses + 2; ++i) {
        health.noteSampleSuccess(false);
    }
    expect(!health.sensorConfirmed(),
           "empty FIFO polls must not confirm a new or faulted sensor");
    for (uint8_t i = 0; i < hrm::HeartSensorHealth::kConfirmationSuccesses; ++i) {
        health.noteSampleSuccess(true);
    }
    expect(health.sensorConfirmed(),
           "successful FIFO-data reads must confirm the sensor");

    triggerRecovery(health);
    expect(health.faultStrikes() == 1,
           "a sustained failure must retain one strike through recovery");
    health.noteConfigureSuccess();
    for (uint16_t i = 0;
         i + 1 < hrm::HeartSensorHealth::kStableSuccessesToClearStrikes;
         ++i) {
        health.noteSampleSuccess(true);
    }
    for (uint8_t i = 0; i < 10; ++i) health.noteSampleSuccess(false);
    expect(health.faultStrikes() == 1,
           "empty polls and a sub-window healthy run must not forgive a strike");
    health.noteSampleSuccess(true);
    expect(health.faultStrikes() == 0,
           "the complete stable FIFO-data window must forgive old strikes");
    expect((uint32_t)hrm::HeartSensorHealth::kStableSuccessesToClearStrikes * 20u >= 5000u,
           "the stable-success threshold must represent at least five seconds at 20 ms polling");

    // Presentation age and estimator continuity are separate: a recovery gap
    // keeps the user-visible last beat, but cannot become the next BPM interval.
    hrm::HeartBeatTiming timing;
    uint32_t interval_ms = 0;
    expect(!timing.noteBeat(1000, interval_ms),
           "the first beat must seed, not fabricate, an interval");
    expect(timing.hasLastBeat() && timing.lastBeatMs() == 1000,
           "the first real beat must start presentation age");
    expect(timing.noteBeat(1800, interval_ms) && interval_ms == 800,
           "continuous beats must produce their real interval");
    timing.resetEstimator();
    expect(timing.hasLastBeat() && timing.lastBeatMs() == 1800,
           "transient recovery must preserve presentation age");
    expect(!timing.noteBeat(10000, interval_ms),
           "the first beat after recovery must reseed the estimator");
    expect(timing.noteBeat(10850, interval_ms) && interval_ms == 850,
           "the second post-recovery beat must exclude the recovery gap");
    timing.resetSession();
    expect(!timing.hasLastBeat(),
           "an explicit inactive/new session transition must clear presentation age");

    // Configure failures are also bounded, debounced evidence of missing hardware.
    health.reset();
    confirmHealthy(health);
    for (uint8_t i = 1; i < hrm::HeartSensorHealth::kFaultStrikes; ++i) {
        health.noteConfigureFailure();
        expect(health.sensorConfirmed(),
               "a single failed recovery probe must not flicker a connected sensor to malfunction");
    }
    health.noteConfigureFailure();
    expect(!health.sensorConfirmed() && !health.canSample(),
           "bounded repeated probe failures must publish missing/malfunction");

    if (failures != 0) return 1;
    std::cout << "PASS HRM heart sensor health-state tests\n";
    return 0;
}
