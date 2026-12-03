//! The kernel's counts, what the ring lost in each, how far the helper drained each, and the
//! moments of checkpoints and restores: everything that says whether a fact can be decided yet
//! and which gaps can reach it.
//!
//! A count opens at the boot, and at every restore and fork once the paused guest's ring is
//! drained. A restore takes the kernel's numbers back, so (count, number) names a report, and a
//! number alone does not. A count opened by a restore starts from a checkpoint of its parent: the
//! reports of the parent numbered below that checkpoint's moment are the restored guest's past.

const std = @import("std");
const types = @import("types.zig");

const Count = types.Count;
const Number = types.Number;
const Moment = types.Moment;
const limits = types.limits;
const Error = types.Error;

pub const Parent = struct { count: Count, below: Number, commit: types.Tid };

pub const CountInfo = struct {
    /// The count it was restored or forked from, and the kernel number at the moment it
    /// starts from: of the parent's reports, only those below it are in this count's past.
    parent: ?Parent,
    /// The kernel's number when it opened: a restore starts at the checkpoint's number.
    start: Number,
    /// Every report numbered below this has been drained, or counted lost.
    drained: Number,
    /// The last commit the disk source delivered in this count.
    commit: types.Tid = 0,
    /// The disk source has delivered every commit of this count up to this one: a fact of a
    /// later one can still come, given back by the comparer after a crash.
    delivered: types.Tid = 0,
    /// The boundary's last number delivered while this count was open.
    boundary: u64 = 0,
};

/// A run of numbers a ring lost: [from, from + len).
pub const Gap = struct { count: Count, ring: types.Ring, from: Number, len: Number };

/// A transaction of the disk the disk source could not give whole: what the disk shows from it
/// on, in its count, is not known.
pub const DiskGap = struct { count: Count, commit: types.Tid };

pub const Counts = struct {
    infos: [limits.counts]CountInfo = undefined,
    len: u32 = 0,
    gaps: [limits.gaps]Gap = undefined,
    gap_len: u32 = 0,
    disk_gaps: [limits.gaps]DiskGap = undefined,
    disk_gap_len: u32 = 0,
    moments: [limits.moments]Moment = undefined,
    moment_len: u32 = 0,

    /// Opens a count. The first one has no parent; one opened by a restore or a fork starts from
    /// the moment of a checkpoint of its parent: the kernel's number and the disk's commit then.
    pub fn open(self: *Counts, parent: ?Count, below: Number, commit: types.Tid) Error!Count {
        if (self.len == limits.counts) return error.TooMany;
        if (parent) |p| {
            if (p >= self.len) return error.UnknownCount;
        }
        const id: Count = self.len;
        self.infos[id] = .{
            .parent = if (parent) |p| .{ .count = p, .below = below, .commit = commit } else null,
            .start = below,
            .drained = below,
            .commit = commit,
            .delivered = commit,
        };
        self.len += 1;
        return id;
    }

    pub fn info(self: *Counts, c: Count) Error!*CountInfo {
        if (c >= self.len) return error.UnknownCount;
        return &self.infos[c];
    }

    pub fn infoConst(self: *const Counts, c: Count) Error!CountInfo {
        if (c >= self.len) return error.UnknownCount;
        return self.infos[c];
    }

    /// `ring` lost `len` reports from number `from` on.
    pub fn lost(self: *Counts, c: Count, ring: types.Ring, from: Number, len: Number) Error!void {
        if (c >= self.len) return error.UnknownCount;
        if (len == 0) return;
        if (self.gap_len == limits.gaps) return error.TooMany;
        self.gaps[self.gap_len] = .{ .count = c, .ring = ring, .from = from, .len = len };
        self.gap_len += 1;
    }

    /// The disk source lost transaction `commit` of count `c`, or part of it.
    pub fn diskLost(self: *Counts, c: Count, commit: types.Tid) Error!void {
        if (c >= self.len) return error.UnknownCount;
        for (self.disk_gaps[0..self.disk_gap_len]) |*g| {
            if (g.count != c) continue;
            // One gap per count, at its earliest commit: what follows it is unknown already.
            if (commit < g.commit) g.commit = commit;
            return;
        }
        if (self.disk_gap_len == limits.gaps) return error.TooMany;
        self.disk_gaps[self.disk_gap_len] = .{ .count = c, .commit = commit };
        self.disk_gap_len += 1;
    }

    /// Whether the disk source lost a transaction of `c` up to `commit`: what the disk shows at
    /// `commit` is not known. A count restored or forked from a moment inherits its parent's
    /// disk at the moment's commit, and so a gap of the parent up to it.
    pub fn diskGapUpTo(self: *const Counts, c: Count, commit: types.Tid) bool {
        var cur = c;
        var upto = commit;
        var steps: u32 = 0;
        while (steps < limits.counts) : (steps += 1) {
            for (self.disk_gaps[0..self.disk_gap_len]) |g| {
                if (g.count == cur and g.commit <= upto) return true;
            }
            if (cur >= self.len) return false;
            const p = self.infos[cur].parent orelse return false;
            cur = p.count;
            upto = p.commit;
        }
        return false;
    }

    /// Every report numbered below `through` in `c` has left the ring.
    pub fn drainedTo(self: *Counts, c: Count, through: Number) Error!void {
        const i = try self.info(c);
        if (through > i.drained) i.drained = through;
    }

    /// Whether the ring has been drained past `mark` in `c`: no report of the act behind a fact
    /// with that mark can still be in it.
    pub fn drainedPast(self: *const Counts, c: Count, mark: Number) Error!bool {
        const i = try self.infoConst(c);
        return i.drained >= mark;
    }

    /// Whether a gap of the act ring of `c` lies in [lo, hi). Lifecycle gaps are read by
    /// `lifecycleGapBefore`.
    pub fn gapIn(self: *const Counts, c: Count, lo: Number, hi: Number) bool {
        for (self.gaps[0..self.gap_len]) |g| {
            if (g.count != c) continue;
            switch (g.ring) {
                .act => {},
                .lifecycle => continue,
            }
            if (g.from < hi and lo < g.from + g.len) return true;
        }
        return false;
    }

    /// Whether the lifecycle ring lost a report before the point (`c`, `n`), in its past: a fork
    /// or a `ptrace` attach that could change who the process at that point is. A gap numbered
    /// after the point never counts, so an opinion does not depend on when it is decided.
    pub fn lifecycleGapBefore(self: *const Counts, c: Count, n: Number) bool {
        for (self.gaps[0..self.gap_len]) |g| {
            switch (g.ring) {
                .lifecycle => {},
                .act => continue,
            }
            if (!self.visible(c, g.count, g.from)) continue;
            if (self.before(g.count, g.from, c, n)) return true;
        }
        return false;
    }

    /// Whether the report (`rc`, `n`) is in the past of count `c`: in `c` itself, or in a count
    /// `c` was restored or forked from, below the moment it starts from. A report of a branch
    /// a restore left is in no later count's past.
    pub fn visible(self: *const Counts, c: Count, rc: Count, n: Number) bool {
        var cur = c;
        var below: Number = std.math.maxInt(Number);
        var steps: u32 = 0;
        while (steps <= self.len) : (steps += 1) {
            if (cur >= self.len) return false;
            if (cur == rc) return n < below;
            const p = self.infos[cur].parent orelse return false;
            below = p.below;
            cur = p.count;
        }
        return false;
    }

    /// Whether (`a`, `an`) comes before (`b`, `bn`) in the history of `b`'s count. Both must be in
    /// the past of `b`.
    pub fn before(self: *const Counts, a: Count, an: Number, b: Count, bn: Number) bool {
        if (a == b) return an < bn;
        // `a` is an ancestor of `b`: everything of `a` in `b`'s past came before `b` opened.
        return self.visible(b, a, an);
    }

    pub fn addMoment(self: *Counts, m: Moment) Error!void {
        if (m.count >= self.len) return error.UnknownCount;
        if (self.moment_len == limits.moments) return error.TooMany;
        self.moments[self.moment_len] = m;
        self.moment_len += 1;
    }

    /// Where a fact's gap window starts: the kernel number at the moment of the last checkpoint
    /// or restore of its count that the fact comes after, placed by the fact's own source (its
    /// commit, or the boundary's number). With none, the count's start. `at_line` takes the
    /// kernel number at the checkpoint's line instead: the fault `window_at_line` plants.
    pub fn windowStart(self: *const Counts, fact: *const types.Fact, at_line: bool) Error!Number {
        const i = try self.infoConst(fact.count);
        var lo = i.start;
        for (self.moments[0..self.moment_len]) |m| {
            if (m.count != fact.count) continue;
            const after = switch (fact.body) {
                .file => |f| f.commit > m.commit,
                .connection => |c| c.boundary_n > m.boundary,
            };
            if (!after) continue;
            const k = if (at_line) m.kernel_at_line else m.kernel;
            if (k > lo) lo = k;
        }
        return lo;
    }
};

const testing = std.testing;

test "a report is in the past of a restored count only below the moment it starts from" {
    var c: Counts = .{};
    const boot = try c.open(null, 0, 0);
    const restored = try c.open(boot, 5, 0);
    try testing.expect(c.visible(restored, boot, 4));
    try testing.expect(!c.visible(restored, boot, 5));
    try testing.expect(c.visible(restored, restored, 9));
    try testing.expect(!c.visible(boot, restored, 0));
    const again = try c.open(restored, 7, 0);
    try testing.expect(c.visible(again, boot, 4));
    try testing.expect(!c.visible(again, boot, 6));
    try testing.expect(c.visible(again, restored, 6));
}

test "a gap reaches a window only when it lies in it, in the same count" {
    var c: Counts = .{};
    const boot = try c.open(null, 0, 0);
    const other = try c.open(boot, 0, 0);
    try c.lost(boot, .act, 3, 2);
    try testing.expect(c.gapIn(boot, 0, 4));
    try testing.expect(c.gapIn(boot, 4, 9));
    try testing.expect(!c.gapIn(boot, 5, 9));
    try testing.expect(!c.gapIn(boot, 0, 3));
    try testing.expect(!c.gapIn(other, 0, 9));
}

test "a count restored or forked from a moment at or after a disk gap inherits it" {
    var c: Counts = .{};
    const root = try c.open(null, 0, 0);
    try c.diskLost(root, 10);
    // A fork at commit 10, the first transaction missing: its disk is not known.
    const at_gap = try c.open(root, 5, 10);
    try std.testing.expect(c.diskGapUpTo(at_gap, 0));
    // A fork at commit 9 starts from a disk the source read whole.
    const before = try c.open(root, 5, 9);
    try std.testing.expect(!c.diskGapUpTo(before, 9));
    try std.testing.expect(c.diskGapUpTo(root, 10));
    try std.testing.expect(!c.diskGapUpTo(root, 9));
}
