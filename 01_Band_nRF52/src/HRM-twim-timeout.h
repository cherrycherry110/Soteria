#ifndef HRM_TWIM_TIMEOUT_H
#define HRM_TWIM_TIMEOUT_H

#include <stddef.h>
#include <stdint.h>

namespace hrm_twim {

// Rollover-safe elapsed-time comparison for finite TWIM event waits.
inline bool deadlineExpired(uint32_t started_us,
                            uint32_t now_us,
                            uint32_t timeout_us)
{
    return static_cast<uint32_t>(now_us - started_us) >= timeout_us;
}

// Rollover-safe absolute-deadline comparison for application backoff gates.
inline bool deadlineReached(uint32_t now, uint32_t deadline)
{
    return static_cast<int32_t>(now - deadline) >= 0;
}

// Some loop gates use zero as an explicit "run now" sentinel. Keep that
// meaning independent of uptime; a normal signed deadline comparison treats
// zero as future during the second half of the uint32 millisecond range.
inline bool deadlineReachedOrImmediate(uint32_t now, uint32_t deadline)
{
    return deadline == 0U || deadlineReached(now, deadline);
}

// RingBuffer uses one array slot as its full/empty sentinel. Bound EasyDMA to
// the usable slots so a generic Wire.requestFrom() cannot overwrite memory or
// leave the ring head at the invalid one-past-end index.
inline size_t boundedRxQuantity(size_t requested, size_t backing_capacity)
{
    if (backing_capacity == 0U) return 0U;
    const size_t usable_capacity = backing_capacity - 1U;
    return requested < usable_capacity ? requested : usable_capacity;
}

// EasyDMA AMOUNT is not trustworthy after a TWIM receive error (for example,
// OVERRUN means earlier data was lost). Publish no bytes on any error.
inline size_t validatedRxAmount(size_t transferred,
                                size_t bounded_quantity,
                                bool transfer_error)
{
    if (transfer_error) return 0U;
    return transferred < bounded_quantity ? transferred : bounded_quantity;
}

// A repeated-start transfer may suspend only after a clean first phase. Any
// latched TWIM error must release the bus with STOP, even if the caller asked
// to keep the transaction open for a second phase.
inline bool shouldIssueStop(bool stop_requested, bool transfer_error)
{
    return stop_requested || transfer_error;
}

// LASTTX/LASTRX marks the start of the final byte, so the ERROR event may
// arrive only after the initial STOP/SUSPEND choice. Keep both observations in
// one tested outcome so callers cannot accidentally ignore the late event.
struct TerminalOutcome
{
    bool transfer_error;
    bool requires_stop;
};

inline TerminalOutcome terminalOutcome(bool stop_was_issued,
                                       bool error_before_terminal,
                                       bool error_after_terminal)
{
    const bool transfer_error = error_before_terminal || error_after_terminal;
    const TerminalOutcome outcome = {
        transfer_error,
        transfer_error && !stop_was_issued
    };
    return outcome;
}

struct TerminalFinalizeResult
{
    bool completed;
    bool transfer_error;
    uint32_t error_source;
};

// Execute the post-STOP/SUSPEND phase through injected register/task operations.
// A late error is discovered only after SUSPENDED, where nRF52840 requires
// RESUME before STOP. The production Wire implementation and host fake-register
// tests both run this exact state transition and side-effect ordering.
template <typename TerminalOps>
inline TerminalFinalizeResult finalizeTerminal(TerminalOps &ops,
                                               bool stop_was_issued,
                                               bool error_before_terminal)
{
    const TerminalOutcome terminal = terminalOutcome(
        stop_was_issued, error_before_terminal, ops.errorEvent());
    TerminalFinalizeResult result = {true, terminal.transfer_error, 0U};

    if (terminal.requires_stop) {
        ops.clearStopped();
        ops.issueResume();
        ops.issueStop();
        if (!ops.waitStopped()) {
            ops.recover();
            result.completed = false;
            return result;
        }
        ops.clearStopped();
    }

    if (terminal.transfer_error) result.error_source = ops.consumeError();
    return result;
}

// Returns and clears the timeout latch set by bounded Wire. Every current
// transfer helper consumes it immediately in loop context.
bool takeTimeout();

// Diagnostic snapshot from the most recent controller transaction: raw nRF52
// ERRORSRC bits, zero for no hardware error, or bit 31 for a bounded timeout.
// This is observational only and does not clear fault state.
uint32_t lastErrorSource();

// One bounded recovery attempt for a line-low fault detected before START on
// the global Wire/TWIM0 bus. Pins are Arduino variant indices, matching
// Wire.setPins(). This does not set the transaction-timeout latch.
void recoverBus(uint8_t sda_pin, uint8_t scl_pin);

}  // namespace hrm_twim

#endif  // HRM_TWIM_TIMEOUT_H
