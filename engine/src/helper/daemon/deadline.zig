//! What the engine does when an operation's deadline passes (`computers-linux-main-on-a-mac`
//! rule 9 and A1, A4; `open-limited-or-closed`'s `GvKill`): a passed deadline kills only a helper
//! whose virtual machine is wanted gone. Otherwise the operation fails and the computer is shown
//! as not observed, and the helper is never ended for it. A narrowing whose deadline passed ends
//! gvproxy, never the helper. A resend never moves a deadline.

const std = @import("std");

/// An operation under way on a computer, as far as its deadline is concerned.
pub const Op = enum {
    /// A start whose helper has not said it runs.
    start,
    /// A start being given up: fenced, its helper maybe still alive.
    start_giving_up,
    stop,
    drop,
    /// A restore before its disk swap: the machine is stopped for the swap.
    restore_before_swap,
    /// A restore after its swap, its new generation not yet running: a start, which gives up by
    /// the same fence (A2) and waits for the same lock (A4).
    restore_restarting,
    /// A restore whose machine runs again, and an operation of it still under way: the machine is
    /// wanted.
    restore_running,
    pause,
    resume_,
    checkpoint,
    /// A network policy that lets through less than the last one the helper applied.
    narrowing,
    /// A network policy that lets through no less.
    widening,
};

/// What a passed deadline does.
pub const Action = enum {
    /// The start is given up: its fence is written and flushed before the lock is read
    /// (rule 10). Nothing is killed yet.
    give_up_start,
    /// The machine is wanted gone: the helper's job is killed by its label.
    kill_helper,
    /// The narrowing is told only once gvproxy is gone: the engine kills gvproxy, never the
    /// helper.
    kill_gvproxy,
    /// The machine is wanted: the operation fails and the computer is shown as not observed. A
    /// pause or resume goes back to where it was, a checkpoint keeps its files, a restore after
    /// its swap goes back to running.
    fail_not_observed,
};

pub fn onDeadline(op: Op) Action {
    return switch (op) {
        .start, .restore_restarting => .give_up_start,
        .start_giving_up, .stop, .drop, .restore_before_swap => .kill_helper,
        .narrowing => .kill_gvproxy,
        .restore_running, .pause, .resume_, .checkpoint, .widening => .fail_not_observed,
    };
}

/// Whether the machine is wanted gone while `op` is under way: the only operations whose
/// deadline may end the helper.
pub fn wantsGone(op: Op) bool {
    return switch (onDeadline(op)) {
        .kill_helper => true,
        .give_up_start, .kill_gvproxy, .fail_not_observed => false,
    };
}

/// A deadline: set once, when the operation's first step returns (for a start, once
/// `launchctl bootstrap` returned), and never moved by a resend.
pub const Deadline = struct {
    at_ns: ?u64 = null,

    pub fn set(d: *Deadline, now_ns: u64, span_ns: u64) void {
        if (d.at_ns != null) return;
        d.at_ns = now_ns +| span_ns;
    }

    pub fn passed(d: *const Deadline, now_ns: u64) bool {
        const at = d.at_ns orelse return false;
        return now_ns >= at;
    }

    pub fn clear(d: *Deadline) void {
        d.at_ns = null;
    }
};

const testing = std.testing;

test "a passed deadline kills only a helper whose machine is wanted gone" {
    for (std.enums.values(Op)) |op| {
        const a = onDeadline(op);
        const gone = switch (op) {
            .start_giving_up, .stop, .drop, .restore_before_swap => true,
            .start, .restore_restarting, .restore_running, .pause, .resume_, .checkpoint, .narrowing, .widening => false,
        };
        try testing.expectEqual(gone, wantsGone(op));
        if (!gone) try testing.expect(a != .kill_helper);
    }
    try testing.expect(onDeadline(.narrowing) == .kill_gvproxy);
    try testing.expect(onDeadline(.start) == .give_up_start);
    // A restore restarting its machine gives up as a start does: never straight to running.
    try testing.expect(onDeadline(.restore_restarting) == .give_up_start);
    try testing.expect(onDeadline(.restore_running) == .fail_not_observed);
}

test "a resend never moves a deadline" {
    var d: Deadline = .{};
    try testing.expect(!d.passed(0));
    d.set(100, 50);
    d.set(140, 50);
    try testing.expect(!d.passed(149));
    try testing.expect(d.passed(150));
    d.clear();
    try testing.expect(!d.passed(1000));
}
