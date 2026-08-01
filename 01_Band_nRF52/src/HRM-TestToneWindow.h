#ifndef HRM_TEST_TONE_WINDOW_H
#define HRM_TEST_TONE_WINDOW_H

#include <stdint.h>

namespace hrm {

// Loop-owned, non-blocking bench-test pulse. Command producers only advance a
// generation; update() guarantees the output request expires after 200 ms,
// including across millis() rollover.
class TestToneWindow {
public:
    static constexpr uint32_t kDurationMs = 200u;

    TestToneWindow()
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

private:
    uint32_t observed_request_generation_;
    uint32_t started_at_;
    bool active_;
};

}  // namespace hrm

#endif  // HRM_TEST_TONE_WINDOW_H
