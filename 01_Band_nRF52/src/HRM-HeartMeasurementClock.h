#pragma once

#include <stdint.h>

namespace hrm {

// Monotonic age of the last completed heart-rate measurement. millis() wraps
// every ~49 days, so observe() accumulates each unsigned delta into a separate
// seconds counter while the main loop is alive. The transmitted 32-bit age uses
// UINT32_MAX as "none yet" and saturates at UINT32_MAX-1 instead of ever wrapping
// to a dangerously false recent value (about 136 years after one measurement).
class HeartMeasurementClock {
public:
    static constexpr uint32_t kUnknownAgeSeconds = UINT32_MAX;
    static constexpr uint32_t kMaximumAgeSeconds = UINT32_MAX - 1U;

    HeartMeasurementClock() { reset(); }

    void reset() {
        has_observation_ = false;
        has_measurement_ = false;
        last_observed_ms_ = 0;
        age_seconds_ = 0;
        remainder_ms_ = 0;
    }

    void observe(uint32_t now_ms) {
        if (!has_observation_) {
            has_observation_ = true;
            last_observed_ms_ = now_ms;
            return;
        }

        const uint32_t delta_ms = now_ms - last_observed_ms_;
        last_observed_ms_ = now_ms;
        if (!has_measurement_ || age_seconds_ == kMaximumAgeSeconds) return;

        // 32-bit only (no __aeabi_uldivmod on every advert tick): with
        // remainder_ms_ < 1000 the sum of the two sub-second parts is < 2000,
        // so one conditional carry is exact and equals the 64-bit result.
        uint32_t elapsed_seconds = delta_ms / 1000U;
        uint32_t remainder = static_cast<uint32_t>(remainder_ms_) + (delta_ms % 1000U);
        if (remainder >= 1000U) {
            remainder -= 1000U;
            ++elapsed_seconds;   // delta_ms / 1000 <= 4 294 967, no overflow
        }
        remainder_ms_ = static_cast<uint16_t>(remainder);

        if (elapsed_seconds >= kMaximumAgeSeconds - age_seconds_) {
            age_seconds_ = kMaximumAgeSeconds;
            remainder_ms_ = 0;
        } else {
            age_seconds_ += elapsed_seconds;
        }
    }

    void recordMeasurement(uint32_t now_ms) {
        has_observation_ = true;
        has_measurement_ = true;
        last_observed_ms_ = now_ms;
        age_seconds_ = 0;
        remainder_ms_ = 0;
    }

    bool hasMeasurement() const { return has_measurement_; }

    uint32_t ageSeconds() const {
        return has_measurement_ ? age_seconds_ : kUnknownAgeSeconds;
    }

    uint8_t legacyAgeSeconds() const {
        if (!has_measurement_) return 0xFFU;
        return age_seconds_ > 254U ? 254U : static_cast<uint8_t>(age_seconds_);
    }

private:
    bool has_observation_;
    bool has_measurement_;
    uint32_t last_observed_ms_;
    uint32_t age_seconds_;
    uint16_t remainder_ms_;
};

}  // namespace hrm
