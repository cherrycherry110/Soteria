#pragma once

#include <stdint.h>

namespace hrm {

// Non-blocking low-battery warning scheduler. The caller supplies the current
// battery/state snapshot and applies the returned on/off state to the board's
// feedback actuator. Keeping timing here independent of Arduino makes the
// safety-critical suppression and repeat behavior host-testable.
class LowBatteryWarning {
public:
    // Match the app's empty-battery symbol range (0...12%).
    static constexpr uint8_t kAlmostEmptyPercent = 12;
    static constexpr uint32_t kRepeatIntervalMs = 10UL * 60UL * 1000UL;
    static constexpr uint32_t kPhaseMs = 100;
    static constexpr uint8_t kBeepCount = 3;
    static constexpr uint32_t kBurstDurationMs =
        (2UL * kBeepCount - 1UL) * kPhaseMs;

    bool update(uint32_t now,
                bool batteryKnown,
                uint8_t batteryPercent,
                bool sosActive,
                bool actuatorBusy) {
        const bool almostEmpty =
            batteryKnown && batteryPercent <= kAlmostEmptyPercent;

        if (!almostEmpty) {
            almost_empty_ = false;
            warning_pending_ = false;
            burst_active_ = false;
            // The cadence anchor (has_last_burst_ / last_burst_started_at_)
            // deliberately survives a recovery: a SOC flickering 12 <-> 13 %
            // (the gauge rounds half-up and is polled every 60 s) must not
            // re-burst on every re-entry, only every kRepeatIntervalMs.
            return false;
        }

        if (!almost_empty_) {
            almost_empty_ = true;
            // Warn promptly on the first critical sample, unless a burst
            // played within the cadence (threshold flicker). After a long
            // recovery the unsigned elapsed time is >= the cadence again, so
            // a genuine new low transition still warns at once; only a
            // re-entry landing in the 10 min just after the 49.7-day wrap of
            // the anchor waits one cadence.
            warning_pending_ = !has_last_burst_ ||
                static_cast<uint32_t>(now - last_burst_started_at_) >=
                    kRepeatIntervalMs;
        }

        // Derive cadence from elapsed unsigned time rather than an absolute
        // deadline. Once due, latch the warning until higher-priority feedback
        // releases it; even multi-week SOS/Find Me suppression cannot make it
        // look like a future deadline after the signed half-range.
        if (has_last_burst_ &&
            static_cast<uint32_t>(now - last_burst_started_at_) >=
                kRepeatIntervalMs) {
            warning_pending_ = true;
        }

        // SOS has absolute priority. Explicit feedback commands (for example,
        // Find Me) also win; an interrupted/overdue warning retries once free.
        if (sosActive || actuatorBusy) {
            if (burst_active_) {
                warning_pending_ = true;
            }
            burst_active_ = false;
            return false;
        }

        if (burst_active_) {
            const uint32_t elapsed = now - burst_started_at_;
            if (elapsed < kBurstDurationMs) {
                return ((elapsed / kPhaseMs) & 1U) == 0U;
            }
            burst_active_ = false;
        }

        if (warning_pending_) {
            warning_pending_ = false;
            burst_active_ = true;
            burst_started_at_ = now;
            last_burst_started_at_ = now;
            has_last_burst_ = true;
            return true;
        }

        return false;
    }

    bool burstActive() const {
        return burst_active_;
    }

private:
    bool almost_empty_ = false;
    bool warning_pending_ = false;
    bool burst_active_ = false;
    bool has_last_burst_ = false;
    uint32_t burst_started_at_ = 0;
    uint32_t last_burst_started_at_ = 0;
};

}  // namespace hrm
