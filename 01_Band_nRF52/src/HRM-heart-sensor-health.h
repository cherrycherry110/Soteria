#pragma once

#include <stdint.h>

namespace hrm {

// Pure, allocation-free health state for the MAX30102. Hardware transactions
// stay in main.cpp; this class only decides when transport evidence is strong
// enough to change the on-air connected/malfunction meaning.
class HeartSensorHealth
{
public:
    enum : uint8_t {
        // A single NACK/short read is not proof that a hot-plugged sensor is
        // absent. Three consecutive sample failures trigger reconfiguration.
        kConsecutiveSampleFailures = 3,
        // Three sustained recovery/probe strikes are bounded evidence of an
        // absent or malfunctioning sensor and may publish BPM 0xFF.
        kFaultStrikes = 3,
        // Once faulted, require several successful FIFO transactions before
        // withdrawing 0xFF so a half-working device cannot flicker the UI.
        kConfirmationSuccesses = 3
    };

    enum : uint16_t {
        // At the 20 ms poll cadence this is at least five seconds of successful
        // FIFO-data reads. A stable run forgives old recovery strikes; isolated
        // future glitches therefore do not accumulate into a false malfunction.
        kStableSuccessesToClearStrikes = 250
    };

    HeartSensorHealth()
    {
        reset();
    }

    void reset()
    {
        confirmed_ = false;
        configured_ = false;
        consecutive_sample_failures_ = 0;
        fault_strikes_ = 0;
        confirmation_successes_ = 0;
        stable_successes_ = 0;
    }

    bool sensorConfirmed() const
    {
        return confirmed_;
    }

    bool canSample() const
    {
        return configured_;
    }

    uint8_t consecutiveSampleFailures() const
    {
        return consecutive_sample_failures_;
    }

    uint8_t faultStrikes() const
    {
        return fault_strikes_;
    }

    uint16_t stableSuccesses() const
    {
        return stable_successes_;
    }

    void noteConfigureSuccess()
    {
        configured_ = true;
        consecutive_sample_failures_ = 0;
        confirmation_successes_ = 0;
        stable_successes_ = 0;
        // Deliberately keep confirmed_ and fault_strikes_: a recovered sensor
        // that was previously connected stays connected, while a faulted/new
        // sensor must pass FIFO probation before 0xFF is withdrawn.
    }

    void noteConfigureFailure()
    {
        configured_ = false;
        consecutive_sample_failures_ = 0;
        confirmation_successes_ = 0;
        stable_successes_ = 0;
        addFaultStrike();
    }

    // A responsive pointer poll clears a transient transport-failure streak, but
    // only an actual FIFO-data read proves the full path strongly enough to
    // confirm a sensor or forgive accumulated recovery strikes. Returns true
    // exactly when this success newly confirms a faulted/new sensor.
    bool noteSampleSuccess(bool fifo_data_read)
    {
        if (!configured_) return false;

        consecutive_sample_failures_ = 0;
        if (!fifo_data_read) return false;

        if (!confirmed_) {
            if (confirmation_successes_ < kConfirmationSuccesses) {
                confirmation_successes_++;
            }
            if (confirmation_successes_ >= kConfirmationSuccesses) {
                confirmed_ = true;
                fault_strikes_ = 0;
                confirmation_successes_ = 0;
                stable_successes_ = 0;
                return true;
            }
            return false;
        }

        confirmation_successes_ = 0;
        if (stable_successes_ < kStableSuccessesToClearStrikes) {
            stable_successes_++;
        }
        if (stable_successes_ >= kStableSuccessesToClearStrikes) {
            fault_strikes_ = 0;
        }
        return false;
    }

    // Returns true when the caller must stop normal sampling and reconfigure.
    bool noteSampleFailure()
    {
        if (!configured_) return true;

        confirmation_successes_ = 0;
        stable_successes_ = 0;
        if (consecutive_sample_failures_ < kConsecutiveSampleFailures) {
            consecutive_sample_failures_++;
        }
        if (consecutive_sample_failures_ < kConsecutiveSampleFailures) {
            return false;
        }

        consecutive_sample_failures_ = 0;
        configured_ = false;
        addFaultStrike();
        return true;
    }

private:
    void addFaultStrike()
    {
        if (fault_strikes_ < kFaultStrikes) {
            fault_strikes_++;
        }
        if (fault_strikes_ >= kFaultStrikes) {
            confirmed_ = false;
        }
    }

    bool confirmed_;
    bool configured_;
    uint8_t consecutive_sample_failures_;
    uint8_t fault_strikes_;
    uint8_t confirmation_successes_;
    uint16_t stable_successes_;
};

// Keeps two concepts deliberately separate: the last real beat shown to the
// user as an age, and the adjacent-beat anchor used to calculate BPM. Transport
// recovery/finger-off clears only the estimator anchor so a long gap can never
// become a plausible interval, while the user-visible age keeps advancing.
class HeartBeatTiming
{
public:
    HeartBeatTiming()
    {
        resetSession();
    }

    void resetEstimator()
    {
        has_estimator_anchor_ = false;
    }

    void resetSession()
    {
        has_last_beat_ = false;
        has_estimator_anchor_ = false;
        last_beat_ms_ = 0;
        estimator_anchor_ms_ = 0;
    }

    // Returns true only when interval_ms was produced from adjacent beats.
    bool noteBeat(uint32_t now_ms, uint32_t& interval_ms)
    {
        const bool has_interval = has_estimator_anchor_;
        if (has_interval) interval_ms = now_ms - estimator_anchor_ms_;

        estimator_anchor_ms_ = now_ms;
        has_estimator_anchor_ = true;
        last_beat_ms_ = now_ms;
        has_last_beat_ = true;
        return has_interval;
    }

    bool hasLastBeat() const
    {
        return has_last_beat_;
    }

    uint32_t lastBeatMs() const
    {
        return last_beat_ms_;
    }

private:
    bool has_last_beat_;
    bool has_estimator_anchor_;
    uint32_t last_beat_ms_;
    uint32_t estimator_anchor_ms_;
};

}  // namespace hrm
