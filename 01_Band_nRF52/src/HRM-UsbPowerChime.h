#ifndef HRM_USB_POWER_CHIME_H
#define HRM_USB_POWER_CHIME_H

#include <stdint.h>

namespace hrm {

// USB plug/unplug chime: three quick beeps when VBUS appears, two when it goes.
// Loop-owned and non-blocking. The caller feeds raw VBUS samples; a level must
// hold for kDebounceMs before it counts, so connector bounce cannot chime.
//
// The AYWHP prototype reboots at both USB transitions (BENCH-TESTS Tests #3 and
// #4), so a run-time edge alone would miss most real plugs and unplugs. The
// first settled level after boot is therefore compared with the level the
// caller persisted before the reset:
//   VBUS present -> connect chime, unless USB was already present and the reset
//                   was a warm one (RESET pin, watchdog, software reset such as
//                   the end of a flash, lockup): USB never left then.
//   VBUS absent  -> disconnect chime if USB was present before the reset (the
//                   unplug browned the board out before it could chime).
// Known limit: a USB-only session (no cell) ends by unplugging, which kills the
// board before it can record the unplug; the next battery-only boot then plays
// the disconnect chime it owed.
class UsbPowerChime {
public:
    static constexpr uint32_t kDebounceMs = 150u;
    static constexpr uint32_t kBeepOnMs = 50u;
    static constexpr uint32_t kBeepOffMs = 80u;
    static constexpr uint32_t kBeepPeriodMs = kBeepOnMs + kBeepOffMs;
    static constexpr uint8_t kConnectBeeps = 3u;
    static constexpr uint8_t kDisconnectBeeps = 2u;

    static constexpr uint32_t durationMs(uint8_t beeps) {
        return beeps == 0u ? 0u
                           : (uint32_t)beeps * kBeepOnMs +
                                 (uint32_t)(beeps - 1u) * kBeepOffMs;
    }

    UsbPowerChime()
        : was_present_(false), warm_reset_(false), has_candidate_(false),
          candidate_(false), known_(false), present_(false), active_(false),
          beeps_(0), candidate_since_(0), started_at_(0), chimes_(0) {}

    // wasPresent: the level persisted before this boot. warmReset: this boot
    // followed a RESET-pin, watchdog, software or lockup reset, not a power-on
    // or brown-out.
    void begin(bool wasPresent, bool warmReset) {
        was_present_ = wasPresent;
        warm_reset_ = warmReset;
    }

    // Feed one raw VBUS reading. Returns true when the settled level is first
    // established after boot or changes, so the caller can persist it.
    bool sample(uint32_t now, bool vbus) {
        if (!has_candidate_ || vbus != candidate_) {
            has_candidate_ = true;
            candidate_ = vbus;
            candidate_since_ = now;
            return false;
        }
        if (known_ && candidate_ == present_) return false;
        if ((uint32_t)(now - candidate_since_) < kDebounceMs) return false;

        present_ = candidate_;
        if (!known_) {
            known_ = true;
            if (present_) {
                if (!(was_present_ && warm_reset_)) start(now, kConnectBeeps);
            } else if (was_present_) {
                start(now, kDisconnectBeeps);
            }
        } else {
            start(now, present_ ? kConnectBeeps : kDisconnectBeeps);
        }
        return true;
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
    bool known() const { return known_; }
    bool present() const { return present_; }
    uint8_t lastBeeps() const { return beeps_; }
    uint32_t chimes() const { return chimes_; }

private:
    // A new chime replaces one still playing: a fast unplug-replug reports
    // the latest level rather than finishing a stale pattern.
    void start(uint32_t now, uint8_t beeps) {
        active_ = true;
        beeps_ = beeps;
        started_at_ = now;
        ++chimes_;
    }

    bool was_present_;
    bool warm_reset_;
    bool has_candidate_;
    bool candidate_;
    bool known_;
    bool present_;
    bool active_;
    uint8_t beeps_;
    uint32_t candidate_since_;
    uint32_t started_at_;
    uint32_t chimes_;
};

}  // namespace hrm

#endif  // HRM_USB_POWER_CHIME_H
