#ifndef HRM_FIND_ME_WINDOW_H
#define HRM_FIND_ME_WINDOW_H

#include <stdint.h>

namespace hrm {

// Loop-owned Find Me timing. Command producers only advance a request
// generation; update() observes that generation and owns both activation and
// expiration. This avoids racing a callback by clearing its shared deadline.
class FindMeWindow {
public:
    static constexpr uint32_t kDurationMs = 10000u;
    static constexpr uint32_t kBurstOnMs = 50u;
    static constexpr uint32_t kBurstOffMs = 150u;
    static constexpr uint32_t kBurstPeriodMs = kBurstOnMs + kBurstOffMs;

    FindMeWindow()
        : observed_request_generation_(0), started_at_(0), active_(false) {}

    bool update(uint32_t now, uint32_t request_generation) {
        if (request_generation != observed_request_generation_) {
            observed_request_generation_ = request_generation;
            started_at_ = now;
            active_ = true;
        }

        if (active_ && (uint32_t)(now - started_at_) >= kDurationMs) {
            active_ = false;
        }
        return active_;
    }

    bool active() const { return active_; }

    // Start every command with a short ON pulse followed by a longer silent gap.
    // Using elapsed time keeps the cadence tied to the button press and safe
    // across millis() rollover.
    bool outputOn(uint32_t now) const {
        const uint32_t phase = (uint32_t)(now - started_at_) % kBurstPeriodMs;
        return active_ && phase < kBurstOnMs;
    }

private:
    uint32_t observed_request_generation_;
    uint32_t started_at_;
    bool active_;
};

}  // namespace hrm

#endif  // HRM_FIND_ME_WINDOW_H
