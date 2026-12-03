#pragma once

#include <stdint.h>

namespace hrm {

// Decides which inter-beat intervals may produce a published BPM.
//
// ACTIVE closes each measurement window at the FIRST accepted interval (the
// sensor then sleeps for ten minutes), so one bad interval is one wrong
// reading on air. Two bands:
//
//   [min_ms, slow_ms]  accepted on its own -- the historical 300-2000 ms
//                      behaviour, unchanged.
//   (slow_ms, max_ms]  bradycardia (below 60000/slow_ms BPM). A single MISSED
//                      beat at 40-60 BPM doubles the interval into exactly this
//                      band, so an interval here is only a candidate. It is
//                      accepted when the NEXT interval is also in this band and
//                      agrees within agreement_pct of the longer of the two; the
//                      accepted interval is their mean. A disagreeing slow
//                      interval replaces the candidate (sliding pair).
//
// Anything outside [min_ms, max_ms] is rejected and also drops a pending
// candidate: the beats around it are no longer known to be adjacent true
// beats. reset() must follow every estimator reset (finger-off, window start
// or end, transport recovery) for the same reason.
//
// Residual risk, by design: two consecutive missed beats at 40-60 BPM still
// read as a confirmed 20-30 BPM pulse.
class HeartIntervalFilter
{
public:
    enum Verdict { kRejected, kPending, kAccepted };

    HeartIntervalFilter(uint32_t min_ms, uint32_t slow_ms, uint32_t max_ms,
                        uint32_t agreement_pct)
        : min_ms_(min_ms),
          slow_ms_(slow_ms),
          max_ms_(max_ms),
          agreement_pct_(agreement_pct),
          candidate_ms_(0) {}

    Verdict note(uint32_t interval_ms, uint32_t& accepted_ms)
    {
        if (interval_ms < min_ms_ || interval_ms > max_ms_) {
            candidate_ms_ = 0;
            return kRejected;
        }
        if (interval_ms <= slow_ms_) {
            candidate_ms_ = 0;
            accepted_ms = interval_ms;
            return kAccepted;
        }
        if (candidate_ms_ != 0 && agrees(candidate_ms_, interval_ms)) {
            accepted_ms = (candidate_ms_ + interval_ms) / 2U;
            candidate_ms_ = 0;
            return kAccepted;
        }
        candidate_ms_ = interval_ms;
        return kPending;
    }

    // A slow interval is waiting for its confirming partner.
    bool candidatePending() const { return candidate_ms_ != 0; }

    void reset() { candidate_ms_ = 0; }

private:
    bool agrees(uint32_t a, uint32_t b) const
    {
        const uint32_t longer = a > b ? a : b;
        const uint32_t diff = a > b ? a - b : b - a;
        return diff * 100U <= longer * agreement_pct_;
    }

    uint32_t min_ms_;
    uint32_t slow_ms_;
    uint32_t max_ms_;
    uint32_t agreement_pct_;
    uint32_t candidate_ms_;   // 0 = none; intervals are >= min_ms_ > 0
};

}  // namespace hrm
