//! How a computer moves between its states (`engine-states-and-failures`). One table says, for
//! each control and each state a computer can be in, whether the call is refused or where the
//! computer goes: while the driver works, and once it is done. A driver that fails
//! sends the computer back to the state it was in. A driver that gave up on its deadline leaves
//! a started or stopped computer not observed: its helper may live on, so it is never taken as
//! stopped until the helper is seen gone. A second table says, for each state, what the engine
//! does when it sees the helper of the computer exit. The core starts and ends every control,
//! and takes every exit, from these tables and from nothing else.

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

/// How a driver answered: done, failed, or gave up on its deadline without knowing.
pub const Outcome = enum { done, failed, gave_up };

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
    // A helper that may live is never launched a second time beside it.
    .not_observed = invalid,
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
    // A stop is how the engine ends a helper it lost sight of: once done, the helper is gone.
    .not_observed = to(.stopping, .stopped),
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
    .not_observed = invalid,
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
    .not_observed = invalid,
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
    .not_observed = still_running,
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
        // A start or a stop that gave up may have left a helper running: the computer is not
        // observed until its helper is seen gone. A pause, a resume or a drop changes no helper's
        // life, so the computer is where it was.
        .gave_up => switch (step(control, before)) {
            .moves => switch (control) {
                .start, .stop => .{ .state = .not_observed },
                .pause, .@"resume", .drop => .{ .state = before },
            },
            .refused => .{ .state = before },
        },
    };
}

/// What the engine does when it sees the current helper of a computer in `state` exit.
pub const Exit = enum {
    /// Nothing: no helper runs in this state.
    ignored,
    /// The computer stopped by itself: it is stopped, and nothing of its run stays.
    stopped,
    /// An operation holds the computer: the exit is kept, and the computer is stopped once the
    /// operation ends, whatever its driver answered.
    held,
};

pub const exits: std.EnumArray(api.ComputerState, Exit) = .init(.{
    .setting_up = .ignored,
    .stopped = .ignored,
    .starting = .held,
    .running = .stopped,
    .stopping = .held,
    .pausing = .held,
    .paused = .stopped,
    .resuming = .held,
    .dropping = .ignored,
    .restoring = .held,
    // A helper seen gone is the proof the computer is not running.
    .not_observed = .stopped,
});

pub fn exited(state: api.ComputerState) Exit {
    return exits.get(state);
}

/// Whether a program inside a computer in `state` may be asked about a link, or be forwarded
/// a callback: only while its run goes on. A computer that stops, is restored or exits has its
/// pending links cancelled and its open ports closed.
pub fn listens(state: api.ComputerState) bool {
    return switch (state) {
        .running, .pausing, .paused, .resuming => true,
        .setting_up, .stopped, .starting, .stopping, .dropping, .restoring, .not_observed => false,
    };
}

/// Whether a computer is being made or being dropped. It does not exist yet, or is going: no
/// call starts anything on it.
pub fn beingMadeOrDropped(state: api.ComputerState) bool {
    return switch (state) {
        .setting_up, .dropping => true,
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .restoring, .not_observed => false,
    };
}

/// Whether a computer is in a state it stays in until something is asked of it or seen of it.
pub fn settled(state: api.ComputerState) bool {
    return switch (state) {
        .stopped, .running, .paused, .not_observed => true,
        .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => false,
    };
}

/// Whether the engine knows where a computer is and nothing moves it: the states an operation
/// on its disk may start from. A computer not observed may have a helper writing its disk.
pub fn observedAndSettled(state: api.ComputerState) bool {
    return switch (state) {
        .stopped, .running, .paused => true,
        .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => false,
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
            // A control that gave up leaves its computer in a state it stays in.
            switch (step(control, state)) {
                .moves => switch (end(control, state, .gave_up)) {
                    .state => |s| try std.testing.expect(settled(s)),
                    .removed => return error.TestUnexpectedResult,
                },
                .refused => {},
            }
        }
    }
}

test "a start or a stop that gave up leaves the computer not observed, never stopped or running" {
    for (std.enums.values(api.ComputerState)) |state| {
        switch (step(.start, state)) {
            .moves => try std.testing.expectEqual(End{ .state = .not_observed }, end(.start, state, .gave_up)),
            .refused => {},
        }
        switch (step(.stop, state)) {
            .moves => try std.testing.expectEqual(End{ .state = .not_observed }, end(.stop, state, .gave_up)),
            .refused => {},
        }
    }
    // Only a stop or an exit leaves `not_observed`, and both end at stopped.
    try std.testing.expectEqual(Step{ .refused = .invalid_state }, step(.start, .not_observed));
    try std.testing.expectEqual(Exit.stopped, exited(.not_observed));
}

test "an exit stops only a computer whose run no operation is ending" {
    for (std.enums.values(api.ComputerState)) |state| {
        switch (exited(state)) {
            .stopped => try std.testing.expect(settled(state) and !beingMadeOrDropped(state)),
            .held => try std.testing.expect(!settled(state) and !beingMadeOrDropped(state)),
            .ignored => {},
        }
    }
}
