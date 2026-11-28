//! Caller sessions (`call-ids`), as TigerBeetle's client sessions work. `register` opens a
//! session; each request of a session carries the next number. A repeat of the last number with
//! the same content gets the first reply and does nothing; with other content it is refused with
//! `content_differs`. An older number is refused as `number_too_low`, and a session the table no
//! longer holds as `session_evicted`: neither is ever carried out again.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const state_mod = @import("state.zig");
const input = @import("input.zig");
const checked = @import("checked.zig");
const Planted = @import("planted.zig").Planted;

const State = state_mod.State;

pub const Check = union(enum) {
    /// A new request: carry it out. Holds the position of its session.
    fresh: usize,
    /// A repeat of the last request: answer with its reply and do nothing.
    repeat: api.Reply,
    /// Refuse, and change nothing.
    refuse: api.ErrorCode,
};

/// Decides what a request is, without changing anything.
pub fn check(comptime planted: Planted, state: *const State, request: *const input.Request) Check {
    const index = state_mod.indexOf(&state.sessions, request.session) orelse
        return .{ .refuse = .session_evicted };
    const session = &state.sessions.items[index];
    if (request.number < session.last_number) return .{ .refuse = .number_too_low };
    if (request.number != session.last_number) {
        const next = checked.add(u64, session.last_number, 1) catch |err| switch (err) {
            error.Overflow => return .{ .refuse = .invalid_input },
        };
        if (request.number == next) return .{ .fresh = index };
        return .{ .refuse = .invalid_input };
    }
    // The last number again, and not 0, which no request carries: a repeat.
    const same = std.mem.eql(u8, &session.content_hash, &request.content_hash);
    return switch (planted) {
        .repeat_runs_again => .{ .fresh = index },
        .content_differs_ignored => .{ .repeat = session.reply },
        .none, .ring_skips_seq_check, .history_not_checked, .replay_drops_last_slot => if (same)
            .{ .repeat = session.reply }
        else
            .{ .refuse = .content_differs },
    };
}

/// Keeps the reply of a request that was carried out.
pub fn record(state: *State, index: usize, request: *const input.Request, reply: api.Reply, input_seq: u64) void {
    const session = &state.sessions.items[index];
    session.last_number = request.number;
    session.content_hash = request.content_hash;
    session.reply = reply;
    session.last_input = input_seq;
}

/// The position of the session to evict when the table is full: the one used longest ago.
pub fn oldest(state: *const State) usize {
    std.debug.assert(state.sessions.len == limits.sessions);
    var found: usize = 0;
    for (state.sessions.constSlice(), 0..) |*session, i| {
        if (session.last_input < state.sessions.items[found].last_input) found = i;
    }
    return found;
}

pub fn emptyRow(id: ids.SessionId, input_seq: u64) state_mod.Session {
    return .{
        .id = id,
        .last_number = 0,
        .content_hash = @splat(0),
        .reply = .{ .refused = .invalid_input },
        .last_input = input_seq,
    };
}
