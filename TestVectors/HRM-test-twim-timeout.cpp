#include "../01_Band_nRF52/src/HRM-twim-timeout.h"

#include <cstdint>
#include <iostream>

static int failures = 0;

static void expect(bool condition, const char* message)
{
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        failures++;
    }
}

struct FakeTerminalOps
{
    bool error_event;
    bool stop_wait_succeeds;
    bool suspended;
    bool stop_valid;
    uint32_t error_source;
    unsigned stopped_clears;
    unsigned resume_tasks;
    unsigned stop_tasks;
    unsigned invalid_stop_tasks;
    unsigned stop_waits;
    unsigned recoveries;
    unsigned error_consumes;
    uint32_t operation_trace;

    FakeTerminalOps(bool error,
                    bool wait_succeeds,
                    uint32_t source,
                    bool initially_suspended = false)
        : error_event(error),
          stop_wait_succeeds(wait_succeeds),
          suspended(initially_suspended),
          stop_valid(false),
          error_source(source),
          stopped_clears(0),
          resume_tasks(0),
          stop_tasks(0),
          invalid_stop_tasks(0),
          stop_waits(0),
          recoveries(0),
          error_consumes(0),
          operation_trace(0)
    {
    }

    bool errorEvent() const { return error_event; }
    void record(uint32_t operation) { operation_trace = (operation_trace << 4U) | operation; }
    void clearStopped()
    {
        stopped_clears++;
        record(1U);
    }
    void issueResume()
    {
        resume_tasks++;
        record(2U);
        suspended = false;
    }
    void issueStop()
    {
        stop_tasks++;
        record(3U);
        stop_valid = !suspended;
        if (!stop_valid) invalid_stop_tasks++;
    }
    bool waitStopped()
    {
        stop_waits++;
        record(4U);
        return stop_valid && stop_wait_succeeds;
    }
    void recover()
    {
        recoveries++;
        record(5U);
        suspended = false;
        error_event = false;
        error_source = 0;
    }
    uint32_t consumeError()
    {
        error_consumes++;
        record(6U);
        error_event = false;
        const uint32_t source = error_source;
        error_source = 0;
        return source;
    }
};

int main()
{
    expect(!hrm_twim::deadlineExpired(1000u, 5999u, 5000u),
           "deadline must remain open before timeout");
    expect(hrm_twim::deadlineExpired(1000u, 6000u, 5000u),
           "deadline must expire exactly at timeout");
    expect(hrm_twim::deadlineExpired(0xFFFFFF00u, 0x00001288u, 5000u),
           "deadline must remain correct across uint32 rollover");
    expect(!hrm_twim::deadlineExpired(0xFFFFFF00u, 0x00001287u, 5000u),
           "rollover deadline must not expire one microsecond early");
    expect(!hrm_twim::deadlineReached(0xFFFFFFF0u, 0x00000020u),
           "absolute deadline across rollover must remain pending");
    expect(hrm_twim::deadlineReached(0x00000020u, 0x00000020u),
           "absolute deadline must become ready exactly on time");
    expect(hrm_twim::deadlineReached(0x00000021u, 0x00000020u),
           "absolute deadline must remain ready after rollover");
    expect(hrm_twim::deadlineReachedOrImmediate(0x80000000u, 0u),
           "zero immediate sentinel must stay ready after half-range uptime");
    expect(!hrm_twim::deadlineReachedOrImmediate(100u, 200u),
           "nonzero future deadline must remain pending");

    // RingBuffer reserves one slot to distinguish full from empty. EasyDMA
    // must never be allowed to write the full backing-array capacity.
    expect(hrm_twim::boundedRxQuantity(0u, 64u) == 0u,
           "zero-byte requests must remain zero");
    expect(hrm_twim::boundedRxQuantity(63u, 64u) == 63u,
           "capacity-minus-one must remain unchanged");
    expect(hrm_twim::boundedRxQuantity(64u, 64u) == 63u,
           "full-capacity requests must reserve the ring sentinel slot");
    expect(hrm_twim::boundedRxQuantity(65u, 64u) == 63u,
           "oversized requests must be clamped before EasyDMA");
    expect(hrm_twim::boundedRxQuantity(1u, 0u) == 0u,
           "zero-capacity buffers must remain safe");

    expect(!hrm_twim::shouldIssueStop(false, false),
           "successful repeated-start transfer should suspend");
    expect(hrm_twim::shouldIssueStop(true, false),
           "caller-requested STOP must be honored");
    expect(hrm_twim::shouldIssueStop(false, true),
           "transfer errors must force STOP instead of leaving the bus suspended");
    expect(hrm_twim::shouldIssueStop(true, true),
           "error plus caller STOP must still stop");

    // Model the exact terminal-event timeline used by the real Wire paths.
    // LASTTX marks the start of the final byte, so a DNACK may latch only
    // after a clean repeated-start phase has already chosen SUSPEND.
    const hrm_twim::TerminalOutcome late_tx =
        hrm_twim::terminalOutcome(false, false, true);
    expect(late_tx.transfer_error,
           "a final-byte DNACK observed after SUSPEND must remain an error");
    expect(late_tx.requires_stop,
           "a final-byte DNACK observed after SUSPEND must force bounded STOP");

    const hrm_twim::TerminalOutcome clean_repeat =
        hrm_twim::terminalOutcome(false, false, false);
    expect(!clean_repeat.transfer_error && !clean_repeat.requires_stop,
           "a clean suspended transfer must preserve repeated-start semantics");

    const hrm_twim::TerminalOutcome already_stopped =
        hrm_twim::terminalOutcome(true, false, true);
    expect(already_stopped.transfer_error && !already_stopped.requires_stop,
           "a late error after completed STOP must fail without issuing STOP twice");

    const hrm_twim::TerminalOutcome early_error =
        hrm_twim::terminalOutcome(true, true, false);
    expect(early_error.transfer_error && !early_error.requires_stop,
           "an early error must remain latched after its initial STOP");

    // Execute the same terminal-finalization template used by TwoWire against
    // fake MMIO/task operations, including STOP, timeout/recovery, and sticky
    // error-source consumption.
    FakeTerminalOps late_ops(true, true, 2u, true);
    const hrm_twim::TerminalFinalizeResult late_final =
        hrm_twim::finalizeTerminal(late_ops, false, false);
    expect(late_final.completed && late_final.transfer_error &&
               late_final.error_source == 2u,
           "late DNACK must complete as an error with its source preserved");
    expect(late_ops.resume_tasks == 1u && late_ops.stop_tasks == 1u &&
               late_ops.invalid_stop_tasks == 0u && late_ops.stop_waits == 1u &&
               late_ops.stopped_clears == 2u && late_ops.recoveries == 0u,
           "late DNACK from SUSPENDED must RESUME before one bounded STOP");
    expect(late_ops.operation_trace == 0x123416u,
           "late DNACK order must be clear, RESUME, STOP, wait, clear, consume-error");
    expect(late_ops.error_consumes == 1u && !late_ops.error_event,
           "late DNACK must consume and clear the sticky error source");

    FakeTerminalOps clean_ops(false, true, 0u);
    const hrm_twim::TerminalFinalizeResult clean_final =
        hrm_twim::finalizeTerminal(clean_ops, false, false);
    expect(clean_final.completed && !clean_final.transfer_error &&
               clean_ops.stop_tasks == 0u && clean_ops.error_consumes == 0u,
           "clean repeated-start finalization must neither STOP nor clear errors");

    FakeTerminalOps early_ops(false, true, 1u);
    const hrm_twim::TerminalFinalizeResult early_final =
        hrm_twim::finalizeTerminal(early_ops, true, true);
    expect(early_final.completed && early_final.transfer_error &&
               early_final.error_source == 1u && early_ops.stop_tasks == 0u,
           "an early error already stopped must not issue a duplicate STOP");
    expect(early_ops.error_consumes == 1u,
           "an early error must consume its sticky error source");
    const hrm_twim::TerminalFinalizeResult clean_after_error =
        hrm_twim::finalizeTerminal(early_ops, false, false);
    expect(clean_after_error.completed && !clean_after_error.transfer_error &&
               early_ops.error_consumes == 1u,
           "a clean transfer after an error must not see a stale cause");

    FakeTerminalOps timeout_ops(true, false, 2u, true);
    const hrm_twim::TerminalFinalizeResult timeout_final =
        hrm_twim::finalizeTerminal(timeout_ops, false, false);
    expect(!timeout_final.completed && timeout_final.transfer_error &&
               timeout_ops.resume_tasks == 1u && timeout_ops.stop_tasks == 1u &&
               timeout_ops.invalid_stop_tasks == 0u && timeout_ops.stop_waits == 1u &&
               timeout_ops.recoveries == 1u,
           "a late-error STOP timeout must RESUME, then return through recovery");
    expect(timeout_ops.operation_trace == 0x12345u && timeout_ops.error_consumes == 0u,
           "timeout order must be clear, RESUME, STOP, wait, recovery without direct consume");
    const hrm_twim::TerminalFinalizeResult clean_after_recovery =
        hrm_twim::finalizeTerminal(timeout_ops, false, false);
    expect(clean_after_recovery.completed && !clean_after_recovery.transfer_error &&
               timeout_ops.operation_trace == 0x12345u,
           "a clean transfer after recovery must not see a stale error event");

    expect(hrm_twim::validatedRxAmount(4u, 4u, false) == 4u,
           "a clean exact-length receive must remain publishable");
    expect(hrm_twim::validatedRxAmount(5u, 4u, false) == 4u,
           "a clean DMA amount must remain bounded to the requested length");
    expect(hrm_twim::validatedRxAmount(4u, 4u, late_tx.transfer_error) == 0u,
           "a full-count errored receive must be discarded");
    expect(hrm_twim::validatedRxAmount(2u, 4u, early_error.transfer_error) == 0u,
           "a partial errored receive must be discarded");

    if (failures != 0) return 1;
    std::cout << "PASS HRM TWIM timeout policy tests\n";
    return 0;
}
