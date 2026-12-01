//! How a computer moves between its states (`engine-states-and-failures`). One table says, for
//! each control and each state a computer can be in, whether the call is refused or where the
//! computer goes: while the driver works, and once it is done. A driver that fails
//! sends the computer back to the state it was in. The core starts and ends every control from
//! this table and from nothing else.

const std = @import("std");
const api = @import("../protocol/api.zig");

/// A call of the group `computers` that moves a computer from one state to another.
pub const Control = enum(u8) {
    start = 1,
    stop = 2,
    pause = 3,
    @"resume" = 4,
    drop = 5,
};

/// How a driver answered.
pub const Outcome = enum { done, failed };

/// Where a computer is once its driver has answered.
pub const End = union(enum) {
    state: api.ComputerState,
    /// The computer is removed, with every row that belongs to it.
    removed,
};

pub const Moving = struct {
    /// The state the computer is in while the driver works.
    during: api.ComputerState,
    /// Where it is once the driver is done.
    done: End,
};

/// What a control does to a computer in one state.
pub const Step = union(enum) {
    refused: api.ErrorCode,
    moves: Moving,
};

const States = std.EnumArray(api.ComputerState, Step);

const invalid: Step = .{ .refused = .invalid_state };
const still_running: Step = .{ .refused = .computer_running };

fn to(during: api.ComputerState, done: api.ComputerState) Step {
    return .{ .moves = .{ .during = during, .done = .{ .state = done } } };
}

const start: States = .init(.{
    .setting_up = invalid,
    .stopped = to(.starting, .running),
    .starting = invalid,
    .running = invalid,
    .stopping = invalid,
    .pausing = invalid,
    .paused = invalid,
    .resuming = invalid,
    .dropping = invalid,
    .restoring = invalid,
});

const stop: States = .init(.{
    .setting_up = invalid,
    .stopped = invalid,
    .starting = invalid,
    .running = to(.stopping, .stopped),
    .stopping = invalid,
    .pausing = invalid,
    .paused = to(.stopping, .stopped),
    .resuming = invalid,
    .dropping = invalid,
    .restoring = invalid,
});

const pause: States = .init(.{
    .setting_up = invalid,
    .stopped = invalid,
    .starting = invalid,
    .running = to(.pausing, .paused),
    .stopping = invalid,
    .pausing = invalid,
    .paused = invalid,
    .resuming = invalid,
    .dropping = invalid,
    .restoring = invalid,
});

const @"resume": States = .init(.{
    .setting_up = invalid,
    .stopped = invalid,
    .starting = invalid,
    .running = invalid,
    .stopping = invalid,
    .pausing = invalid,
    .paused = to(.resuming, .running),
    .resuming = invalid,
    .dropping = invalid,
    .restoring = invalid,
});

/// Every computer is a peer, set up or forked: any of them is dropped, once it is stopped.
const drop: States = .init(.{
    .setting_up = invalid,
    .stopped = .{ .moves = .{ .during = .dropping, .done = .removed } },
    .starting = invalid,
    .running = still_running,
    .stopping = invalid,
    .pausing = invalid,
    .paused = still_running,
    .resuming = invalid,
    .dropping = invalid,
    .restoring = invalid,
});

/// Every control, in every state. A control or a state added to the protocol does not compile
/// until it has its cells here.
pub const table: std.EnumArray(Control, States) = .init(.{
    .start = start,
    .stop = stop,
    .pause = pause,
    .@"resume" = @"resume",
    .drop = drop,
});

/// What `control` does to a computer in `state`.
pub fn step(control: Control, state: api.ComputerState) Step {
    return table.get(control).get(state);
}

/// Where a computer that `control` took from `before` is, once its driver answered with
/// `outcome`. A driver that failed changed nothing: the computer is in `before` again. The
/// control was started from the table, so `before` is a state it moves a computer from.
pub fn end(control: Control, before: api.ComputerState, outcome: Outcome) End {
    return switch (outcome) {
        .failed => .{ .state = before },
        .done => switch (step(control, before)) {
            .moves => |m| m.done,
            // A control that is refused starts no operation, so none ends.
            .refused => .{ .state = before },
        },
    };
}

/// Whether a computer is being made or being dropped. It does not exist yet, or is going: no
/// call starts anything on it.
pub fn beingMadeOrDropped(state: api.ComputerState) bool {
    return switch (state) {
        .setting_up, .dropping => true,
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .restoring => false,
    };
}

/// Whether a computer is in a state it stays in until something is asked of it: the states an
/// operation on its disk may start from.
pub fn settled(state: api.ComputerState) bool {
    return switch (state) {
        .stopped, .running, .paused => true,
        .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => false,
    };
}

test "the table moves a computer only from a settled state, to a state it then stays in" {
    for (std.enums.values(Control)) |control| {
        for (std.enums.values(api.ComputerState)) |state| {
            switch (step(control, state)) {
                .refused => try std.testing.expectEqual(End{ .state = state }, end(control, state, .done)),
                .moves => |m| {
                    try std.testing.expect(settled(state));
                    try std.testing.expect(!settled(m.during));
                    switch (m.done) {
                        .state => |s| try std.testing.expect(settled(s)),
                        .removed => try std.testing.expect(beingMadeOrDropped(m.during)),
                    }
                },
            }
            try std.testing.expectEqual(End{ .state = state }, end(control, state, .failed));
        }
    }
}
