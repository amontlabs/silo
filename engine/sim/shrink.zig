//! Shrinking a failing history by removal (`core-and-its-loop-simulated`): actions are taken out
//! until the smallest history that still fails is left.
//!
//! 1. The shortest prefix that fails, by bisection.
//! 2. Removal of runs of actions, anywhere in the history: halves, then quarters, down to single
//!    actions, again and again until no single action can be taken out (delta debugging,
//!    Zeller's `ddmin`). Every candidate is run again from the start.
//! 3. Each action left is made simpler where the history still fails: no stop of the engine
//!    around it, no lost reply, a plain call, a driver that answers `ok`.
//!
//! The history fails or not as its `oracle` says, which runs it. An action means the same with
//! others removed around it (`actions.zig`), which is what makes removal sound. The oracle says
//! "fails" only of the failure that is being shrunk: the same law, broken in the same way. So a
//! history is never shrunk into one that fails for another reason, and the history given back is
//! run once more, to show it still fails that way.

const std = @import("std");
const actions = @import("actions.zig");

const Action = actions.Action;
const History = actions.History;

pub const Stats = struct {
    /// Actions of the failing history.
    from: usize,
    /// Actions of its shortest failing prefix.
    prefix: usize,
    /// Actions left once none could be removed.
    to: usize,
    /// Actions made simpler.
    simplified: usize = 0,
    /// Histories run to find out.
    runs: usize = 0,
};

pub const Error = error{
    /// The history that was kept does not fail any more: the oracle said so of the same actions
    /// before, so it does not always say the same of one history. It is reported, not run again.
    ShrunkHistoryNoLongerFails,
};

/// The ways an action is made simpler, tried in this order.
const Simpler = enum { calm, reply_kept, plain_call, from_your_mac, driver_ok, events_whole, one_register };

/// Makes `action` simpler in one way. Gives whether it changed.
fn simplify(action: *Action, how: Simpler) bool {
    switch (how) {
        .calm => {
            const around: *actions.Around = switch (action.*) {
                .call => |*a| &a.around,
                .register => |*a| &a.around,
                .driver => |*a| &a.around,
                .observe => |*a| &a.around,
                .clock => |*a| &a.around,
                .registers, .stale_result, .malformed, .follow, .connect, .restart, .save, .rebuild, .read, .settle => return false,
            };
            switch (around.crash) {
                .none => return false,
                .before_write, .torn_write, .after_flush => {},
            }
            around.* = actions.calm;
            return true;
        },
        .reply_kept => {
            const lost: *bool = switch (action.*) {
                .call => |*a| &a.reply_lost,
                .register => |*a| &a.reply_lost,
                .registers, .driver, .stale_result, .observe, .clock, .malformed, .follow, .connect, .restart, .save, .rebuild, .read, .settle => return false,
            };
            if (!lost.*) return false;
            lost.* = false;
            return true;
        },
        .plain_call => switch (action.*) {
            .call => |*a| switch (a.mode) {
                .fresh => return false,
                .again, .other_content, .old_number, .skipped_number => {
                    a.mode = .fresh;
                    return true;
                },
            },
            .register, .registers, .driver, .stale_result, .observe, .clock, .malformed, .follow, .connect, .restart, .save, .rebuild, .read, .settle => return false,
        },
        .from_your_mac => {
            const origin: *@import("engine").api.CallerOrigin = switch (action.*) {
                .call => |*a| &a.origin,
                .register => |*a| &a.origin,
                .registers, .driver, .stale_result, .observe, .clock, .malformed, .follow, .connect, .restart, .save, .rebuild, .read, .settle => return false,
            };
            switch (origin.*) {
                .host => return false,
                .computer => {},
            }
            origin.* = .host;
            return true;
        },
        .driver_ok => switch (action.*) {
            .driver => |*a| switch (a.outcome) {
                .ok => return false,
                .failed, .gave_up => {
                    a.outcome = .ok;
                    return true;
                },
            },
            .call, .register, .registers, .stale_result, .observe, .clock, .malformed, .follow, .connect, .restart, .save, .rebuild, .read, .settle => return false,
        },
        .events_whole => switch (action.*) {
            .follow => |*a| {
                if (a.cut_after == 0) return false;
                a.cut_after = 0;
                return true;
            },
            .call, .register, .registers, .driver, .stale_result, .observe, .clock, .malformed, .connect, .restart, .save, .rebuild, .read, .settle => return false,
        },
        .one_register => switch (action.*) {
            .registers => |*a| {
                if (a.count <= 1) return false;
                a.count = 1;
                return true;
            },
            .call, .register, .driver, .stale_result, .observe, .clock, .malformed, .follow, .connect, .restart, .save, .rebuild, .read, .settle => return false,
        },
    }
}

/// The smallest history this finds that still fails. `oracle.fails(history)` says whether a
/// history fails; `full` does. The caller owns the history returned.
pub fn minimize(gpa: std.mem.Allocator, full: *const History, oracle: anytype, stats: *Stats) !History {
    stats.* = .{ .from = full.len(), .prefix = full.len(), .to = full.len() };
    var candidate: History = .{};
    defer candidate.deinit(gpa);

    // 1. The shortest prefix that fails. A history stops at its first failure, so every
    // history longer than a failing prefix fails too.
    var low: usize = 0;
    var high: usize = full.len();
    while (low + 1 < high) {
        const mid = low + (high - low) / 2;
        candidate.clear();
        for (0..mid) |i| try candidate.appendFrom(gpa, full, i);
        stats.runs += 1;
        if (try oracle.fails(&candidate)) high = mid else low = mid;
    }
    stats.prefix = high;

    // 2. Removal. `kept` holds the positions, in `full`, of the actions still in.
    var kept: std.ArrayList(usize) = .empty;
    defer kept.deinit(gpa);
    for (0..high) |i| try kept.append(gpa, i);
    var chunk: usize = @max(1, kept.items.len / 2);
    while (true) {
        var removed = false;
        var start: usize = 0;
        while (start < kept.items.len) {
            const end = @min(start + chunk, kept.items.len);
            candidate.clear();
            for (kept.items[0..start]) |i| try candidate.appendFrom(gpa, full, i);
            for (kept.items[end..]) |i| try candidate.appendFrom(gpa, full, i);
            stats.runs += 1;
            if (try oracle.fails(&candidate)) {
                // The history fails without this run of actions: it stays out.
                kept.replaceRangeAssumeCapacity(start, end - start, &.{});
                removed = true;
            } else {
                start = end;
            }
        }
        if (chunk > 1) {
            chunk /= 2;
        } else if (!removed) {
            break;
        }
    }
    stats.to = kept.items.len;

    // 3. Each action left, made simpler where the history still fails.
    const left = try gpa.alloc(Action, kept.items.len);
    defer gpa.free(left);
    for (kept.items, left) |i, *action| {
        full.get(i, action) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.HistoryDamaged,
        };
    }
    const trial = try gpa.create(Action);
    defer gpa.destroy(trial);
    for (left, 0..) |*action, at| {
        for (std.enums.values(Simpler)) |how| {
            trial.* = action.*;
            if (!simplify(trial, how)) continue;
            candidate.clear();
            for (left, 0..) |*other, i| try candidate.append(gpa, if (i == at) trial else other);
            stats.runs += 1;
            if (try oracle.fails(&candidate)) {
                action.* = trial.*;
                stats.simplified += 1;
            }
        }
    }
    var out: History = .{};
    errdefer out.deinit(gpa);
    for (left) |*action| try out.append(gpa, action);
    // The history given back, run once more: it fails the way the oracle tells.
    stats.runs += 1;
    if (!try oracle.fails(&out)) return error.ShrunkHistoryNoLongerFails;
    return out;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// Fails when the history holds, in this order and with anything between them, a restart that
/// reconnects `11`, a save, and a restart that reconnects `22`.
const BuriedThree = struct {
    action: *Action,
    runs: usize = 0,

    pub fn fails(o: *BuriedThree, history: *const History) !bool {
        o.runs += 1;
        var found: usize = 0;
        for (0..history.len()) |i| {
            try history.get(i, o.action);
            const next = switch (o.action.*) {
                .restart => |r| (found == 0 and r.reconnect == 11) or (found == 2 and r.reconnect == 22),
                .save => found == 1,
                .call, .register, .registers, .driver, .stale_result, .observe, .clock, .malformed, .follow, .connect, .rebuild, .read, .settle => false,
            };
            if (next) found += 1;
        }
        return found == 3;
    }
};

test "a failure of three actions buried in a hundred is shrunk to those three" {
    const gpa = testing.allocator;
    var full: History = .{};
    defer full.deinit(gpa);
    // A hundred actions; the three that make the failure are the 31st, the 58th and the 83rd.
    for (0..100) |i| {
        const action: Action = switch (i) {
            30 => .{ .restart = .{ .reconnect = 11 } },
            57 => .save,
            82 => .{ .restart = .{ .reconnect = 22 } },
            else => switch (i % 4) {
                0 => .{ .connect = .{ .client = @intCast(i % 3) } },
                1 => .{ .follow = .{ .client = 1, .wake = false, .cut_after = 3 } },
                2 => .{ .restart = .{ .reconnect = 5 } },
                else => .{ .registers = .{ .count = 4 } },
            },
        };
        try full.append(gpa, &action);
    }
    const action = try gpa.create(Action);
    defer gpa.destroy(action);
    var oracle: BuriedThree = .{ .action = action };
    try testing.expect(try oracle.fails(&full));

    var stats: Stats = undefined;
    var small = try minimize(gpa, &full, &oracle, &stats);
    defer small.deinit(gpa);
    try testing.expectEqual(@as(usize, 100), stats.from);
    // Cutting the end alone leaves 83 actions: the rest is removal from inside the history.
    try testing.expectEqual(@as(usize, 83), stats.prefix);
    try testing.expectEqual(@as(usize, 3), stats.to);
    try testing.expectEqual(@as(usize, 3), small.len());
    try testing.expect(try oracle.fails(&small));
    try small.get(0, action);
    try testing.expectEqual(@as(u8, 11), action.restart.reconnect);
    try small.get(1, action);
    try testing.expect(action.* == .save);
    try small.get(2, action);
    try testing.expectEqual(@as(u8, 22), action.restart.reconnect);
    // Far fewer runs than one for each pair of actions.
    try testing.expect(stats.runs < 200);
}

test "a history of which nothing can be removed is left whole, and each action is made simpler" {
    const gpa = testing.allocator;
    var full: History = .{};
    defer full.deinit(gpa);
    const lost: Action = .{ .register = .{ .client = 0, .origin = .computer, .reply_lost = true, .around = .{ .crash = .torn_write, .reconnect = 1 } } };
    try full.append(gpa, &lost);
    try full.append(gpa, &.{ .follow = .{ .client = 1, .wake = true, .cut_after = 4 } });
    // Fails whenever both actions are there, whatever they carry.
    const Both = struct {
        pub fn fails(_: *@This(), history: *const History) !bool {
            return history.len() == 2;
        }
    };
    var oracle: Both = .{};
    var stats: Stats = undefined;
    var small = try minimize(gpa, &full, &oracle, &stats);
    defer small.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), small.len());
    try testing.expectEqual(@as(usize, 4), stats.simplified);
    const action = try gpa.create(Action);
    defer gpa.destroy(action);
    try small.get(0, action);
    try testing.expect(!action.register.reply_lost and action.register.around.crash == .none and action.register.origin == .host);
    try small.get(1, action);
    try testing.expectEqual(@as(u8, 0), action.follow.cut_after);
}

/// What a history breaks: a law, and what was wrong under it.
const Broken = struct { law: u8, detail: []const u8 };

/// A history breaks law 1 in one of two ways. With a save and then a restart, the restart loses
/// what was saved. With a restart and no save before it, the restart finds nothing to start from.
fn brokenBy(history: *const History, action: *Action) !?Broken {
    var saved = false;
    for (0..history.len()) |i| {
        try history.get(i, action);
        switch (action.*) {
            .save => saved = true,
            .restart => return .{ .law = 1, .detail = if (saved) "a restart lost what was saved" else "a restart found nothing to start from" },
            .call, .register, .registers, .driver, .stale_result, .observe, .clock, .malformed, .follow, .connect, .rebuild, .read, .settle => {},
        }
    }
    return null;
}

/// Says a history fails when it breaks `wanted.law`, and, when `in_the_same_way`, only when what
/// was wrong is `wanted.detail` too.
const SameFailure = struct {
    action: *Action,
    wanted: Broken,
    in_the_same_way: bool,

    pub fn fails(o: *SameFailure, history: *const History) !bool {
        const broken = try brokenBy(history, o.action) orelse return false;
        if (broken.law != o.wanted.law) return false;
        return !o.in_the_same_way or std.mem.eql(u8, broken.detail, o.wanted.detail);
    }
};

test "a history is shrunk into one that breaks the same law in the same way, never in another" {
    const gpa = testing.allocator;
    var full: History = .{};
    defer full.deinit(gpa);
    for (0..40) |i| {
        const action: Action = switch (i) {
            12 => .save,
            31 => .{ .restart = .{ .reconnect = 3 } },
            else => .{ .connect = .{ .client = @intCast(i % 3) } },
        };
        try full.append(gpa, &action);
    }
    const action = try gpa.create(Action);
    defer gpa.destroy(action);
    const wanted = (try brokenBy(&full, action)).?;
    try testing.expectEqualStrings("a restart lost what was saved", wanted.detail);

    // Held to the law and to what was wrong: the save stays, since without it the restart breaks
    // the law in the other way.
    var same_way: SameFailure = .{ .action = action, .wanted = wanted, .in_the_same_way = true };
    var stats: Stats = undefined;
    var small = try minimize(gpa, &full, &same_way, &stats);
    defer small.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), small.len());
    const kept = (try brokenBy(&small, action)).?;
    try testing.expectEqual(wanted.law, kept.law);
    try testing.expectEqualStrings(wanted.detail, kept.detail);

    // Held to the law alone, the same history shrinks into the other failure: one restart, which
    // breaks the same law and is not the failure that was found.
    var same_law: SameFailure = .{ .action = action, .wanted = wanted, .in_the_same_way = false };
    var other = try minimize(gpa, &full, &same_law, &stats);
    defer other.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), other.len());
    const drifted = (try brokenBy(&other, action)).?;
    try testing.expectEqual(wanted.law, drifted.law);
    try testing.expect(!std.mem.eql(u8, wanted.detail, drifted.detail));
}

/// Says the full history fails, and of any shorter one that it fails only until it has said so
/// once: an oracle that does not say the same of one history twice.
const Unsteady = struct {
    full: usize,
    said_fails: bool = false,

    pub fn fails(o: *Unsteady, history: *const History) !bool {
        if (history.len() == o.full) return false;
        if (o.said_fails) return false;
        o.said_fails = true;
        return true;
    }
};

test "a shrunk history that does not fail when it is run once more is reported, not given back" {
    const gpa = testing.allocator;
    var full: History = .{};
    defer full.deinit(gpa);
    for (0..8) |i| try full.append(gpa, &.{ .connect = .{ .client = @intCast(i % 3) } });
    var oracle: Unsteady = .{ .full = full.len() };
    var stats: Stats = undefined;
    try testing.expectError(error.ShrunkHistoryNoLongerFails, minimize(gpa, &full, &oracle, &stats));
}
