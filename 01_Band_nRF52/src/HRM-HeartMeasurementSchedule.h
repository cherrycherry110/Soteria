#pragma once

#include <stdint.h>

namespace hrm {

// Rollover-safe start-to-start scheduler for bounded heart-measurement windows.
// The first window after reset is due immediately. finishWindow() never changes
// the cadence anchor: success and timeout both wait until period_ms has elapsed
// from the last window's start before another sensor wake is due.
class HeartMeasurementSchedule {
public:
    HeartMeasurementSchedule(uint32_t period_ms, uint32_t window_ms)
        : period_ms_(period_ms),
          window_ms_(window_ms),
          last_start_ms_(0),
          window_started_ms_(0),
          has_started_(false),
          window_active_(false) {}

    bool startDue(uint32_t now_ms) const {
        return !window_active_ &&
               (!has_started_ || static_cast<uint32_t>(now_ms - last_start_ms_) >= period_ms_);
    }

    void beginWindow(uint32_t now_ms) {
        last_start_ms_ = now_ms;
        window_started_ms_ = now_ms;
        has_started_ = true;
        window_active_ = true;
    }

    // grace_ms lengthens only the current window's deadline (e.g. while a
    // slow pulse awaits its confirming interval). It never moves the
    // start-to-start cadence anchor.
    bool windowExpired(uint32_t now_ms, uint32_t grace_ms = 0U) const {
        return window_active_ &&
               static_cast<uint32_t>(now_ms - window_started_ms_) >= window_ms_ + grace_ms;
    }

    void finishWindow() { window_active_ = false; }

    void reset() {
        has_started_ = false;
        window_active_ = false;
        last_start_ms_ = 0;
        window_started_ms_ = 0;
    }

    bool windowActive() const { return window_active_; }

private:
    uint32_t period_ms_;
    uint32_t window_ms_;
    uint32_t last_start_ms_;
    uint32_t window_started_ms_;
    bool has_started_;
    bool window_active_;
};

}  // namespace hrm
