#ifndef HRM_INJECT_CHIME_H
#define HRM_INJECT_CHIME_H

#include <stdint.h>

namespace hrm {

// INJECT cue (2026-12-15, user request): ONE beep when the band enters INJECT,
// TWO when it leaves it (identity saved, Cancel, the 10-min timeout, or SOS).
// It replaces the continuous 10 Hz strobe that beeped for the whole injection
// on buzzer builds. Loop-owned and non-blocking: the caller reports every
// applied state change and drives the actuator with update()'s level.
class InjectChime {
public:
    static constexpr uint32_t kBeepOnMs = 100u;
    static constexpr uint32_t kBeepOffMs = 100u;
    static constexpr uint32_t kBeepPeriodMs = kBeepOnMs + kBeepOffMs;
    static constexpr uint8_t kEnterBeeps = 1u;
    static constexpr uint8_t kLeaveBeeps = 2u;

    static constexpr uint32_t durationMs(uint8_t beeps) {
        return beeps == 0u ? 0u
                           : (uint32_t)beeps * kBeepOnMs +
                                 (uint32_t)(beeps - 1u) * kBeepOffMs;
    }

    InjectChime() : active_(false), beeps_(0), started_at_(0), chimes_(0) {}

    // Re-applying the same state (an advert refresh) is not a transition and
    // stays silent. A new chime replaces one still playing, so a fast
    // enter-then-leave reports where the band ended up.
    void transition(uint32_t now, bool wasInject, bool isInject) {
        if (wasInject == isInject) return;
        active_ = true;
        beeps_ = isInject ? kEnterBeeps : kLeaveBeeps;
        started_at_ = now;
        ++chimes_;
    }

    // Retires an expired chime and returns the actuator level for `now`.
    bool update(uint32_t now) {
        if (!active_) return false;
        const uint32_t elapsed = now - started_at_;
        if (elapsed >= durationMs(beeps_)) {
            active_ = false;
            return false;
        }
        return (elapsed % kBeepPeriodMs) < kBeepOnMs;
    }

    bool active() const { return active_; }
    uint8_t lastBeeps() const { return beeps_; }
    uint32_t chimes() const { return chimes_; }

private:
    bool active_;
    uint8_t beeps_;
    uint32_t started_at_;
    uint32_t chimes_;
};

}  // namespace hrm

#endif  // HRM_INJECT_CHIME_H
