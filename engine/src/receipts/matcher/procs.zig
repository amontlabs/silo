//! Processes and runs (`processes-in-the-record`). A process belongs to a run when the walk up
//! the processes that made it reaches that run's launch. A launch is an exec that carries a value
//! the helper put in it, outside the computer, for that run, and no exec before it carried: any
//! other exec that names `silo-run` starts nothing (`matching-reports-to-facts-v2`). Every lookup
//! is made from a point of a count, and sees only the reports in that point's past: a restore
//! takes the processes back with the guest.

const std = @import("std");
const types = @import("types.zig");
const counts_mod = @import("counts.zig");

const Count = types.Count;
const Number = types.Number;
const Serial = types.Serial;
const RunId = types.RunId;
const Reason = types.Reason;
const limits = types.limits;
const Error = types.Error;
const Counts = counts_mod.Counts;

/// A point in the history of a count: a report's place.
pub const At = struct { count: Count, n: Number };

const Fork = struct { at: At, child: Serial, creator: Serial };
const Root = struct { at: At, serial: Serial, run: RunId };
const Touch = struct { at: At, target: Serial };

/// A value the helper put in a run's launch.
pub const Launch = struct {
    run: RunId,
    name: types.Name,
    value: types.Name,
    /// Spent by the first exec that carried it.
    used: bool = false,
};

pub const RunOf = union(enum) {
    run: RunId,
    none: Reason,
};

pub const Procs = struct {
    forks: [limits.processes]Fork = undefined,
    fork_len: u32 = 0,
    roots: [limits.launches]Root = undefined,
    root_len: u32 = 0,
    launches: [limits.launches]Launch = undefined,
    launch_len: u32 = 0,
    touches: [limits.touches]Touch = undefined,
    touch_len: u32 = 0,
    /// Execs that named `silo-run` and carried no value the helper put in, or a spent one.
    forged: u32 = 0,

    /// The helper put `value` in the launch of run `run`, named `name`.
    pub fn launch(self: *Procs, run: RunId, name: []const u8, value: []const u8) Error!void {
        if (self.launch_len == limits.launches) return error.TooMany;
        self.launches[self.launch_len] = .{ .run = run, .name = try .of(name), .value = try .of(value) };
        self.launch_len += 1;
    }

    pub fn fork(self: *Procs, at: At, creator: Serial, child: Serial) Error!void {
        if (self.fork_len == limits.processes) return error.TooMany;
        self.forks[self.fork_len] = .{ .at = at, .child = child, .creator = creator };
        self.fork_len += 1;
    }

    /// An exec: the process becomes a run's root when its arguments hold
    /// `…/silo-run --token VALUE NAME`, the helper put VALUE in the launch of the run named NAME,
    /// and no exec carried VALUE before. A value is spent once, whatever count saw it: the helper
    /// puts a new one in every launch.
    pub fn exec(self: *Procs, at: At, serial: Serial, argv: []const u8) Error!void {
        var args: [8][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, argv, 0);
        while (it.next()) |a| {
            if (a.len == 0) continue;
            if (n == args.len) break;
            args[n] = a;
            n += 1;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (!std.mem.endsWith(u8, args[i], "/silo-run")) continue;
            if (i + 3 >= n or !std.mem.eql(u8, args[i + 1], "--token")) {
                self.forged += 1;
                return;
            }
            const value = args[i + 2];
            const name = args[i + 3];
            for (self.launches[0..self.launch_len]) |*l| {
                if (l.used) continue;
                if (!std.mem.eql(u8, l.value.slice(), value)) continue;
                if (!std.mem.eql(u8, l.name.slice(), name)) continue;
                if (self.root_len == limits.launches) return error.TooMany;
                l.used = true;
                self.roots[self.root_len] = .{ .at = at, .serial = serial, .run = l.run };
                self.root_len += 1;
                return;
            }
            self.forged += 1;
            return;
        }
    }

    pub fn touch(self: *Procs, at: At, target: Serial) Error!void {
        if (self.touch_len == limits.touches) return error.TooMany;
        self.touches[self.touch_len] = .{ .at = at, .target = target };
        self.touch_len += 1;
    }

    /// The fork records of `serial` in the past of `at`, before it: how many, and the last.
    fn forkOf(self: *const Procs, counts: *const Counts, serial: Serial, at: At) struct { n: u32, last: ?Fork } {
        var found: u32 = 0;
        var last: ?Fork = null;
        for (self.forks[0..self.fork_len]) |f| {
            if (f.child != serial) continue;
            if (!counts.visible(at.count, f.at.count, f.at.n)) continue;
            if (!counts.before(f.at.count, f.at.n, at.count, at.n)) continue;
            found += 1;
            last = f;
        }
        return .{ .n = found, .last = last };
    }

    fn rootOf(self: *const Procs, counts: *const Counts, serial: Serial, at: At) ?RunId {
        for (self.roots[0..self.root_len]) |r| {
            if (r.serial != serial) continue;
            if (!counts.visible(at.count, r.at.count, r.at.n)) continue;
            if (!counts.before(r.at.count, r.at.n, at.count, at.n) and !(r.at.count == at.count and r.at.n == at.n)) continue;
            return r.run;
        }
        return null;
    }

    fn touchedBefore(self: *const Procs, counts: *const Counts, serial: Serial, at: At) bool {
        for (self.touches[0..self.touch_len]) |t| {
            if (t.target != serial) continue;
            if (!counts.visible(at.count, t.at.count, t.at.n)) continue;
            if (counts.before(t.at.count, t.at.n, at.count, at.n)) return true;
        }
        return false;
    }

    /// The run of the process `serial` as of the report at `at`, walking up its creators.
    pub fn runOf(self: *const Procs, counts: *const Counts, serial: Serial, at: At) RunOf {
        if (serial == 0) return .{ .none = .no_serial };
        var cur = serial;
        var when = at;
        var steps: u32 = 0;
        while (steps < limits.walk) : (steps += 1) {
            const forks = self.forkOf(counts, cur, when);
            // A serial given twice names no one process from the second fork record on.
            if (forks.n > 1) return .{ .none = .serial_reused };
            if (self.rootOf(counts, cur, when)) |run| return .{ .run = run };
            const f = forks.last orelse {
                // No fork record: a process from before the ring, or one whose record the
                // lifecycle ring lost before this point.
                if (counts.lifecycleGapBefore(when.count, when.n)) return .{ .none = .gap };
                return .{ .none = .no_run };
            };
            if (f.creator == cur or f.creator == 0) return .{ .none = .no_run };
            cur = f.creator;
            when = f.at;
        }
        return .{ .none = .no_run };
    }

    /// Whether the process `serial`, or a process it came from, was touched by another before
    /// the report at `at` (or before it made the next one down).
    pub fn touched(self: *const Procs, counts: *const Counts, serial: Serial, at: At) bool {
        if (self.touch_len == 0) return false;
        var cur = serial;
        var when = at;
        var steps: u32 = 0;
        while (steps < limits.walk) : (steps += 1) {
            if (self.touchedBefore(counts, cur, when)) return true;
            if (self.rootOf(counts, cur, when) != null) return false;
            const f = self.forkOf(counts, cur, when).last orelse return false;
            if (f.creator == cur or f.creator == 0) return false;
            cur = f.creator;
            when = f.at;
        }
        return false;
    }
};

const testing = std.testing;

test "a run starts only from a value the helper put in, once" {
    var counts: Counts = .{};
    const c = try counts.open(null, 0, 0);
    var p: Procs = .{};
    try p.launch(1, "A", "aaaa");
    try p.fork(.{ .count = c, .n = 0 }, 1, 100);
    try p.exec(.{ .count = c, .n = 1 }, 100, "/usr/local/bin/silo-run\x00--token\x00aaaa\x00A\x00sh\x00");
    try p.fork(.{ .count = c, .n = 2 }, 100, 101);
    try testing.expectEqual(RunOf{ .run = 1 }, p.runOf(&counts, 101, .{ .count = c, .n = 3 }));
    // The same value again, and a launch with none, start nothing.
    try p.fork(.{ .count = c, .n = 4 }, 1, 300);
    try p.exec(.{ .count = c, .n = 5 }, 300, "/usr/local/bin/silo-run\x00--token\x00aaaa\x00A\x00sh\x00");
    try p.fork(.{ .count = c, .n = 6 }, 1, 301);
    try p.exec(.{ .count = c, .n = 7 }, 301, "/bin/true\x00/tmp/silo-run\x00A\x00");
    try testing.expectEqual(RunOf{ .none = .no_run }, p.runOf(&counts, 300, .{ .count = c, .n = 8 }));
    try testing.expectEqual(RunOf{ .none = .no_run }, p.runOf(&counts, 301, .{ .count = c, .n = 8 }));
    try testing.expectEqual(@as(u32, 2), p.forged);
}
