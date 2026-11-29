//! How a computer moves between its states (`engine-states-and-failures`). One table says, for
//! each control, each role and each state a computer can be in, whether the call is refused or
//! where the computer goes: while the driver works, and once it is done. A driver that fails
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

/// What a control does to a computer of one role in one state.
pub const Step = union(enum) {
    refused: api.ErrorCode,
    moves: Moving,
};

const States = std.EnumArray(api.ComputerState, Step);
const Roles = std.EnumArray(api.Role, States);

const invalid: Step = .{ .refused = .invalid_state };
const still_running: Step = .{ .refused = .computer_running };
const main_stays: Step = .{ .refused = .cannot_drop_main };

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

/// Main is never dropped, whatever it is doing.
const drop_main: States = .init(.{
    .setting_up = main_stays,
    .stopped = main_stays,
    .starting = main_stays,
    .running = main_stays,
    .stopping = main_stays,
    .pausing = main_stays,
    .paused = main_stays,
    .resuming = main_stays,
    .dropping = main_stays,
    .restoring = main_stays,
});

/// A fork is dropped only once it is stopped.
const drop_fork: States = .init(.{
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

/// Every control, for every role, in every state. A control, a role or a state added to the
/// protocol does not compile until it has its cells here.
pub const table: std.EnumArray(Control, Roles) = .init(.{
    .start = .init(.{ .main = start, .fork = start }),
    .stop = .init(.{ .main = stop, .fork = stop }),
    .pause = .init(.{ .main = pause, .fork = pause }),
    .@"resume" = .init(.{ .main = @"resume", .fork = @"resume" }),
    .drop = .init(.{ .main = drop_main, .fork = drop_fork }),
});

/// What `control` does to a computer of `role` in `state`.
pub fn step(control: Control, role: api.Role, state: api.ComputerState) Step {
    return table.get(control).get(role).get(state);
}

/// Where a computer that `control` took from `before` is, once its driver answered with
/// `outcome`. A driver that failed changed nothing: the computer is in `before` again. The
/// control was started from the table, so `before` is a state it moves a computer from.
pub fn end(control: Control, role: api.Role, before: api.ComputerState, outcome: Outcome) End {
    return switch (outcome) {
        .failed => .{ .state = before },
        .done => switch (step(control, role, before)) {
            .moves => |m| m.done,
            // A control that is refused starts no operation, so none ends.
            .refused => .{ .state = before },
        },
    };
}

/// The refusal `control` gets for `role` in every state, when it gets one: it holds whatever
/// the computer is doing, so it is told before anything about what is under way.
pub fn refusedInEveryState(control: Control, role: api.Role) ?api.ErrorCode {
    return always.get(control).get(role);
}

const always: std.EnumArray(Control, std.EnumArray(api.Role, ?api.ErrorCode)) = blk: {
    var out: std.EnumArray(Control, std.EnumArray(api.Role, ?api.ErrorCode)) = .initFill(.initFill(null));
    for (std.enums.values(Control)) |control| {
        for (std.enums.values(api.Role)) |role| {
            out.getPtr(control).set(role, sameRefusal(table.get(control).get(role)));
        }
    }
    break :blk out;
};

/// The refusal every state of `states` gives, if they all give the same one.
fn sameRefusal(states: States) ?api.ErrorCode {
    var same: ?api.ErrorCode = null;
    for (std.enums.values(api.ComputerState), 0..) |state, i| {
        const code = switch (states.get(state)) {
            .refused => |c| c,
            .moves => return null,
        };
        if (i > 0) {
            const first = same orelse return null;
            if (first != code) return null;
        }
        same = code;
    }
    return same;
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
        for (std.enums.values(api.Role)) |role| {
            for (std.enums.values(api.ComputerState)) |state| {
                switch (step(control, role, state)) {
                    .refused => try std.testing.expectEqual(End{ .state = state }, end(control, role, state, .done)),
                    .moves => |m| {
                        try std.testing.expect(settled(state));
                        try std.testing.expect(!settled(m.during));
                        switch (m.done) {
                            .state => |s| try std.testing.expect(settled(s)),
                            .removed => try std.testing.expect(beingMadeOrDropped(m.during)),
                        }
                    },
                }
                try std.testing.expectEqual(End{ .state = state }, end(control, role, state, .failed));
            }
        }
    }
    try std.testing.expectEqual(@as(?api.ErrorCode, .cannot_drop_main), refusedInEveryState(.drop, .main));
    try std.testing.expectEqual(@as(?api.ErrorCode, null), refusedInEveryState(.drop, .fork));
    try std.testing.expectEqual(@as(?api.ErrorCode, null), refusedInEveryState(.start, .main));
}
