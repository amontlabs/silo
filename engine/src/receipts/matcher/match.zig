//! The matcher (`reports-matched-to-facts`, `matching-reports-to-facts-v2`): reports of the
//! kernel, drained by the helper, held against the facts of the disk source and of the boundary.
//!
//! The rules, each from the decision or from the trial `MatcherRing`:
//!
//! - Keys are exact, never nearness in time, path or host name. A report matches a fact only in
//!   its own count: a restore and a fork take the guest's file keys and kernel numbers back, and
//!   open a new count once the paused guest's ring is drained.
//! - A fact is not matched yet until the ring is drained past its mark, since a report of it may
//!   still be in the ring, and the disk source has delivered every commit up to its own, since
//!   the comparer gives back late what a crash lost. Then one opinion is written, once, in the
//!   record's order. What a decision reads (names, a file's state, the first landing of its data,
//!   the first commit after a raw write) is read in commit order, whatever order facts came in.
//! - A fact's gap window runs from the kernel number at the moment of the last checkpoint or
//!   restore it comes after, never at that checkpoint's line, to its mark; it reaches back to the
//!   earliest report that accounts for the fact when that report came before the moment. A gap of
//!   the act ring in it makes the fact unattributed: gap, since the lost report could have been
//!   any run's. A gap outside it reaches nothing. A gap of the lifecycle ring before a report
//!   makes what the report's process is unknown: a fork or a `ptrace` attach may be lost.
//! - Name reports account for the facts of names in their transaction; attribute reports for
//!   the changes of mode or size in theirs. Both are folded per transaction and held against the
//!   names and the state the disk shows after it.
//! - A write report accounts for its file's changes of time or size in its own transaction and
//!   the one before, and for the file's content up to the first commit, from its transaction on and within
//!   `write_window` commits, that lands the file's data and is not wholly a raw write; a truncate
//!   or an unlink of the file ends that account.
//! - A file's creating report accounts for the first landing of its data within
//!   `create_window` commits, so overlayfs copy-up, which writes a file's data with no write
//!   report, is its creator's. A hard link creates no data.
//! - A raw write accounts for the `write` facts whose blocks it touches and the unowned blocks it
//!   covers in the first commit after it that touches them, and for no later one. A raw write
//!   to the filesystem's own blocks makes that fact a gap.
//! - TCP joins the boundary's line to the socket's SYN by initial sequence number and remote
//!   address and port; UDP to the socket's first send by source port, the original one before
//!   Docker's translation when the device report carries it.
//! - A fact is attributed to a run only when reports of that run's processes alone account for
//!   it; never shared out. A process touched by another (`ptrace`, a remote memory write) makes
//!   every later fact its reports account for unverified.

const std = @import("std");
const types = @import("types.zig");
const counts_mod = @import("counts.zig");
const procs_mod = @import("procs.zig");
const names_mod = @import("names.zig");
const opinions_mod = @import("opinions.zig");

const Count = types.Count;
const Number = types.Number;
const Tid = types.Tid;
const RunId = types.RunId;
const Reason = types.Reason;
const Report = types.Report;
const Fact = types.Fact;
const FileFact = types.FileFact;
const FileKey = types.FileKey;
const Moment = types.Moment;
const FactOpinion = types.FactOpinion;
const ReportOpinion = types.ReportOpinion;
const limits = types.limits;
const Counts = counts_mod.Counts;
const Procs = procs_mod.Procs;
const Names = names_mod.Names;
pub const Opinions = opinions_mod.Opinions;

pub const Error = types.Error || error{
    /// A restore or a fork asked for a new count while the paused guest's ring still held
    /// reports of the old one.
    RingNotDrained,
};

/// How many commits after a write's transaction its data can first land: ext4 writes dirty data
/// back within 30 s, six commits of 5 s, and a little more under load.
pub const write_window: Tid = 8;
/// How many commits after a file's creation the first landing of its data is its creator's.
pub const create_window: Tid = 2;

/// A fault planted on purpose, to show `matcher-sim` catches it. None ships: `Matcher` is the
/// matcher with none.
pub const Planted = enum {
    none,
    /// A fact's gap window starts at the kernel number at the checkpoint's line, as Wave 3C's
    /// model had it, not at the moment.
    window_at_line,
    /// A restore keeps the count it had.
    one_count_across_restore,
    /// A fact is decided before the ring is drained past its mark.
    opinion_before_drain,
    /// A fact with no report and a gap in its window is given to the run of the latest report.
    smear_onto_latest_run,
};

/// A commit the disk source delivered, with the helper's mark.
const CommitSeen = struct { count: Count, commit: Tid, mark: Number };

/// What the helper saw at one time: how far the ring was drained and the boundary's number.
pub const Mark = struct { count: Count, drained: Number, boundary: u64 };

/// The outcome of folding a file's name and attribute reports of one transaction.
const Fold = enum { matched, mismatch, cancelled_out, kernel_gap };

/// What the reports that account for one fact say, however many there are.
const Summary = struct {
    any: bool = false,
    run: ?RunId = null,
    several: bool = false,
    touched: bool = false,
    reason: ?Reason = null,
    /// The lowest number of a report that accounts for it.
    lowest: Number = std.math.maxInt(Number),
    /// Raw writes to the filesystem's own blocks touch it.
    metadata_raw: bool = false,

    fn opinion(self: *const Summary) FactOpinion {
        if (self.touched) return .unverified_touched;
        if (self.reason) |why| return .{ .unattributed = why };
        if (self.several) return .{ .unattributed = .several_runs };
        if (self.run) |x| return .{ .matched = x };
        return .{ .unattributed = .no_report };
    }
};

pub const Matcher = MatcherOf(.none);

pub fn MatcherOf(comptime planted: Planted) type {
    return struct {
        const Self = @This();

        /// The device of the filesystem the disk source reads.
        root_dev: u32,
        /// The byte offset of the root partition on the disk, for raw writes.
        partition_offset: u64,
        counts: Counts = .{},
        procs: Procs = .{},
        names: Names = .{},
        reports: [limits.reports]Report = undefined,
        report_len: u32 = 0,
        facts: [limits.facts]Fact = undefined,
        fact_len: u32 = 0,
        commits: [limits.commits]CommitSeen = undefined,
        commit_len: u32 = 0,
        marks: [limits.marks]Mark = undefined,
        mark_len: u32 = 0,
        opinions: Opinions = .{},
        // What deciding a fact leaves for later ones and for the reports' own opinions.
        /// Whether a decided fact's blocks are wholly raw writes.
        raw_only: [limits.facts]bool = @splat(false),
        /// Whether a report accounts for a decided fact.
        accounted: [limits.reports]bool = @splat(false),
        /// The first report whose own opinion may still be open.
        open_reports: u32 = 0,
        /// Something a report's opinion can hang on changed since reports were last settled.
        unsettled: bool = false,
        current: Count = 0,
        /// The computer stopped for good: what is still open gets no opinion.
        finished: bool = false,

        /// Sets up a matcher in place, with the boot's count open.
        pub fn init(self: *Self, root_dev: u32, partition_offset: u64) Error!void {
            self.* = .{ .root_dev = root_dev, .partition_offset = partition_offset };
            self.current = try self.counts.open(null, 0, 0);
        }

        /// The count the helper tags what it drains with.
        pub fn count(self: *const Self) Count {
            return self.current;
        }

        pub fn reportsSlice(self: *const Self) []const Report {
            return self.reports[0..self.report_len];
        }

        pub fn factsSlice(self: *const Self) []const Fact {
            return self.facts[0..self.fact_len];
        }

        // --- what comes in ----------------------------------------------------------------

        /// A report the helper drained.
        pub fn report(self: *Self, r: Report) Error!void {
            if (r.count >= self.counts.len) return error.UnknownCount;
            if (self.report_len == limits.reports) return error.TooMany;
            self.reports[self.report_len] = r;
            self.report_len += 1;
            self.unsettled = true;
            const at: procs_mod.At = .{ .count = r.count, .n = r.n };
            switch (r.body) {
                .fork => |f| if (!f.thread) try self.procs.fork(at, r.pser, f.child),
                .exec => |e| try self.procs.exec(at, r.pser, e.argv.slice()),
                .touch => |t| try self.procs.touch(at, t.target),
                .exit, .name, .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .connect => {},
            }
        }

        /// `ring` lost `len` reports from number `from` on, in count `c`. The helper tells the
        /// matcher of a loss before it says the ring is drained past it.
        pub fn lost(self: *Self, c: Count, ring: types.Ring, from: Number, len: Number) Error!void {
            try self.counts.lost(c, ring, from, len);
            self.unsettled = true;
        }

        /// Every report numbered below `through` in count `c` has been drained or counted lost.
        pub fn drained(self: *Self, c: Count, through: Number) Error!void {
            try self.counts.drainedTo(c, through);
            self.unsettled = true;
        }

        pub fn mark(self: *Self, m: Mark) Error!void {
            if (self.mark_len == limits.marks) return error.TooMany;
            self.marks[self.mark_len] = m;
            self.mark_len += 1;
            self.unsettled = true;
        }

        /// One commit of the disk source, every fact of it, with the helper's mark. `first_line`
        /// is the record line of its first fact; the others follow.
        pub fn commit(self: *Self, c: Count, tid: Tid, mark_n: Number, first_line: u64, facts: []const FileFact) Error!void {
            const info = try self.counts.info(c);
            if (self.commit_len == limits.commits) return error.TooMany;
            if (self.fact_len + facts.len > limits.facts) return error.TooMany;
            try self.names.apply(c, tid, facts);
            self.commits[self.commit_len] = .{ .count = c, .commit = tid, .mark = mark_n };
            self.commit_len += 1;
            for (facts, 0..) |f, i| {
                self.facts[self.fact_len] = .{
                    .line = first_line + i,
                    .count = c,
                    .mark = mark_n,
                    .body = .{ .file = .{ .commit = tid, .fact = f } },
                };
                self.fact_len += 1;
            }
            if (tid > info.commit) info.commit = tid;
            self.unsettled = true;
        }

        /// The disk source has delivered every commit of count `c` up to `through`, those a
        /// crash lost given back by the comparer: a fact of a commit up to it can be decided.
        pub fn delivered(self: *Self, c: Count, through: Tid) Error!void {
            const info = try self.counts.info(c);
            if (through > info.delivered) info.delivered = through;
            self.unsettled = true;
        }

        /// A line of the boundary.
        pub fn connection(self: *Self, c: Count, mark_n: Number, line: u64, conn: types.Connection) Error!void {
            const info = try self.counts.info(c);
            if (self.fact_len == limits.facts) return error.TooMany;
            self.facts[self.fact_len] = .{ .line = line, .count = c, .mark = mark_n, .body = .{ .connection = conn } };
            self.fact_len += 1;
            if (conn.boundary_n > info.boundary) info.boundary = conn.boundary_n;
            self.unsettled = true;
        }

        /// A checkpoint's line, with its moment.
        pub fn checkpoint(self: *Self, m: Moment) Error!void {
            try self.counts.addMoment(m);
        }

        /// A restore to the checkpoint whose moment is `to`, or a fork from it: a new count,
        /// once the paused guest's ring is drained up to `ring_head`, the kernel's next number.
        /// The restored guest starts from the checkpoint's disk and memory: no dirty page of the
        /// count it leaves survives into the new one, so no write report of the old count can
        /// land there, and the new count's facts are matched only with its own reports.
        pub fn restore(self: *Self, to: Moment, ring_head: Number) Error!Count {
            const info = try self.counts.infoConst(self.current);
            if (info.drained < ring_head) return error.RingNotDrained;
            self.unsettled = true;
            if (planted == .one_count_across_restore) return self.current;
            self.current = try self.counts.open(to.count, to.kernel, to.commit);
            return self.current;
        }

        /// The computer stopped for good: every report still open gets its last opinion.
        pub fn finish(self: *Self) Error!void {
            self.finished = true;
            self.unsettled = true;
            try self.settleReports();
        }

        // --- deciding facts ---------------------------------------------------------------

        /// Decides every fact that can be, in the record's order, and every report that can be.
        /// Returns how many facts got their opinion.
        pub fn decide(self: *Self) Error!u32 {
            var n: u32 = 0;
            while (self.opinions.decided_facts < self.fact_len) {
                const i = self.opinions.decided_facts;
                const f = &self.facts[i];
                const drained_past = planted == .opinion_before_drain or try self.counts.drainedPast(f.count, f.mark);
                // The disk source passed the point where every fact the decision reads must be.
                const disk_past = switch (f.body) {
                    .file => |x| (try self.counts.infoConst(f.count)).delivered >= x.commit,
                    .connection => true,
                };
                if (!drained_past or !disk_past) break;
                const opinion = try self.decideFact(i);
                try self.opinions.setFact(i, opinion);
                self.opinions.decided_facts += 1;
                n += 1;
            }
            if (n > 0) self.unsettled = true;
            try self.settleReports();
            return n;
        }

        /// The one opinion of fact `i`. Records what later facts and the reports' opinions need:
        /// whether its blocks are wholly raw writes, the raw writes it spends, and the reports
        /// that account for it.
        fn decideFact(self: *Self, i: u32) Error!FactOpinion {
            const f = &self.facts[i];
            var sum: Summary = .{};
            switch (f.body) {
                .file => |ff| {
                    self.raw_only[i] = self.rawOnly(f, &ff.fact);
                    try self.accountsFile(i, ff.commit, &ff.fact, &sum);
                },
                .connection => |c| self.accountsConnection(f, &c, &sum),
            }
            const lo = try self.counts.windowStart(f, planted == .window_at_line);
            var gap = self.counts.gapIn(f.count, lo, f.mark);
            // A report from before the moment that accounts for the fact reaches the window back
            // to itself: a gap after it could hold another run's report of the same act.
            if (sum.lowest < lo and self.counts.gapIn(f.count, sum.lowest, lo)) gap = true;
            if (sum.metadata_raw) gap = true;
            if (gap) {
                if (planted == .smear_onto_latest_run and !sum.any) {
                    if (self.latestRun(f.count)) |run| return .{ .matched = run };
                }
                return .{ .unattributed = .gap };
            }
            return sum.opinion();
        }

        fn latestRun(self: *const Self, c: Count) ?RunId {
            var best: ?*const Report = null;
            for (self.reports[0..self.report_len]) |*r| {
                if (r.count != c) continue;
                if (best == null or r.n >= best.?.n) best = r;
            }
            const r = best orelse return null;
            return switch (self.procs.runOf(&self.counts, r.pser, .{ .count = r.count, .n = r.n })) {
                .run => |run| run,
                .none => null,
            };
        }

        /// Report `j` accounts for the fact being decided.
        fn account(self: *Self, sum: *Summary, j: u32) void {
            self.accounted[j] = true;
            const r = &self.reports[j];
            sum.any = true;
            if (r.n < sum.lowest) sum.lowest = r.n;
            const at: procs_mod.At = .{ .count = r.count, .n = r.n };
            if (self.procs.touched(&self.counts, r.pser, at)) {
                sum.touched = true;
                return;
            }
            if (self.counts.lifecycleGapBefore(r.count, r.n)) {
                if (sum.reason == null) sum.reason = .gap;
                return;
            }
            switch (self.procs.runOf(&self.counts, r.pser, at)) {
                .run => |x| {
                    if (sum.run) |y| {
                        if (x != y) sum.several = true;
                    } else sum.run = x;
                },
                .none => |why| if (sum.reason == null) {
                    sum.reason = why;
                },
            }
        }

        fn inWindow(r: *const Report, f: *const Fact) bool {
            return r.count == f.count and r.n < f.mark;
        }

        fn accountsFile(self: *Self, i: u32, c: Tid, ff: *const FileFact, sum: *Summary) Error!void {
            const f = &self.facts[i];
            const raw_only = self.raw_only[i];
            const data = ff.isContent() and !raw_only and !ff.isTruncate();
            const is_name = switch (ff.op) {
                .create, .link, .unlink, .rename => true,
                .change, .write, .unowned => false,
            };
            const is_attr = switch (ff.op) {
                .change => ff.what.mode or ff.what.size,
                .create, .write, .unowned, .link, .unlink, .rename => false,
            };
            var folds: FoldCache = .{};
            for (self.reports[0..self.report_len], 0..) |*r, jj| {
                if (!inWindow(r, f)) continue;
                const j: u32 = @intCast(jj);
                switch (r.body) {
                    .name => |nm| {
                        const key = ff.file orelse continue;
                        if (!nm.file.eql(key)) continue;
                        if (nm.tid == c and is_name) {
                            if (try folds.get(self, f.count, key, nm.tid, f.mark) == .matched) self.account(sum, j);
                        } else if (creates(nm.op) and data and nm.tid <= c and c <= nm.tid + create_window) {
                            if (self.landed(i, key, nm.tid) and try folds.get(self, f.count, key, nm.tid, f.mark) == .matched) self.account(sum, j);
                        }
                    },
                    .setattr => |sa| {
                        const key = ff.file orelse continue;
                        if (!sa.file.eql(key) or sa.tid != c or !is_attr) continue;
                        if (try folds.get(self, f.count, key, sa.tid, f.mark) == .matched) self.account(sum, j);
                    },
                    .write => |w| {
                        const key = ff.file orelse continue;
                        if (!w.file.eql(key) or raw_only) continue;
                        // Data lands at a writeback from the write's transaction on, never before,
                        // and only its first landing is the write's: within the window, or up to
                        // the transaction a sync of the file made commit.
                        const in_reach = c <= w.tid + write_window or self.settledBySync(f, r, key, w.tid, c);
                        if (data and w.tid <= c and in_reach and self.landed(i, key, w.tid)) {
                            self.account(sum, j);
                            continue;
                        }
                        // One `write(2)` can change the time in one transaction and the size in
                        // the next: the report names the last, and accounts for a change of time
                        // or size in the one before. Its data never lands before it.
                        const near = switch (ff.op) {
                            .change => !ff.isTruncate() and (ff.what.size or ff.what.mtime or ff.what.blocks) and
                                (c == w.tid or c + 1 == w.tid),
                            .write => c == w.tid,
                            .create, .unowned, .link, .unlink, .rename => false,
                        };
                        if (near) self.account(sum, j);
                    },
                    .blkwrite => |b| {
                        if (!self.touchesBlocks(ff, b.offset, b.len)) continue;
                        if (!self.spends(j, f.count, c)) continue;
                        switch (ff.op) {
                            .write => {},
                            .unowned => if (!raw_only) continue,
                            .create, .change, .link, .unlink, .rename => {
                                if (ff.isMetadata()) sum.metadata_raw = true;
                            },
                        }
                        if (!ff.isMetadata()) self.account(sum, j);
                    },
                    .fork, .exec, .exit, .sync, .tcp_syn, .udp_send, .egress, .connect, .touch => {},
                }
            }
        }

        fn creates(op: types.NameOp) bool {
            return switch (op) {
                .create, .tmpfile => true,
                .link, .unlink, .rename, .rename_over => false,
            };
        }

        /// Whether commit `c` of count `cnt` is the first commit seen after the raw write `j`
        /// that touches its blocks: the one it accounts for. The disk source has delivered every
        /// commit up to `c` when it is asked.
        fn spends(self: *const Self, j: u32, cnt: Count, c: Tid) bool {
            const r = &self.reports[j];
            const b = switch (r.body) {
                .blkwrite => |x| x,
                else => return false,
            };
            for (self.facts[0..self.fact_len]) |*g| {
                if (g.count != cnt or g.mark <= r.n) continue;
                const gf = switch (g.body) {
                    .file => |x| x,
                    .connection => continue,
                };
                if (gf.commit < c and self.touchesBlocks(&gf.fact, b.offset, b.len)) return false;
            }
            return true;
        }

        /// Whether a sync of the file, reported after the write and before the fact's mark,
        /// settles the write against the fact at commit `c`: from the write's transaction's one
        /// before to the transaction that committed after the sync.
        fn settledBySync(self: *const Self, f: *const Fact, w: *const Report, key: FileKey, tid: Tid, c: Tid) bool {
            if (c + 1 < tid) return false;
            for (self.reports[0..self.report_len]) |*s| {
                if (!inWindow(s, f)) continue;
                switch (s.body) {
                    .sync => |y| if (y.file.eql(key) and y.head > w.n and c <= y.next_tid) return true,
                    else => {},
                }
            }
            return false;
        }

        /// Whether no commit of `key` from transaction `tid` to the fact `i`'s commit, before it,
        /// landed the file's data (not wholly a raw write), cut it to nothing or unlinked it:
        /// the account of a write or a creation in `tid` still reaches fact `i`.
        fn landed(self: *const Self, i: u32, key: FileKey, tid: Tid) bool {
            const f = &self.facts[i];
            const c = switch (f.body) {
                .file => |x| x.commit,
                .connection => return false,
            };
            if (c + 1 < tid) return false;
            // Every commit before `c` is delivered, though a commit the comparer gave back may
            // come after `i` in the record.
            for (self.facts[0..self.fact_len], 0..) |*g, gi| {
                if (gi == i or g.count != f.count) continue;
                const gf = switch (g.body) {
                    .file => |x| x,
                    .connection => continue,
                };
                const gk = gf.fact.file orelse continue;
                if (!gk.eql(key)) continue;
                if (gf.commit < tid or gf.commit >= c) continue;
                if (gf.fact.isTruncate()) return false;
                switch (gf.fact.op) {
                    .unlink => return false,
                    .create, .change, .write, .unowned, .link, .rename => {},
                }
                if (gf.fact.landsData() and !self.rawOnlyOf(@intCast(gi))) return false;
            }
            return true;
        }

        fn rawOnlyOf(self: *const Self, i: u32) bool {
            if (i < self.opinions.decided_facts) return self.raw_only[i];
            const f = &self.facts[i];
            return switch (f.body) {
                .file => |x| self.rawOnly(f, &x.fact),
                .connection => false,
            };
        }

        /// Whether every block of a `write` or `unowned` fact is covered by raw writes the
        /// kernel reported before its mark that it is the first commit to touch.
        fn rawOnly(self: *const Self, f: *const Fact, ff: *const FileFact) bool {
            switch (ff.op) {
                .write, .unowned => {},
                .create, .change, .link, .unlink, .rename => return false,
            }
            if (ff.range_count == 0) return false;
            const c = f.body.file.commit;
            for (ff.blocks()) |b| {
                var pos = self.partition_offset + b.start * types.block_size;
                const end = self.partition_offset + (b.start + b.len) * types.block_size;
                var steps: u32 = 0;
                while (pos < end) : (steps += 1) {
                    if (steps > self.report_len) return false;
                    var advanced = false;
                    for (self.reports[0..self.report_len], 0..) |*r, j| {
                        if (!inWindow(r, f)) continue;
                        switch (r.body) {
                            .blkwrite => |w| if (w.offset <= pos and pos < w.offset + w.len and self.spends(@intCast(j), f.count, c)) {
                                pos = w.offset + w.len;
                                advanced = true;
                            },
                            else => {},
                        }
                    }
                    if (!advanced) return false;
                }
            }
            return true;
        }

        fn touchesBlocks(self: *const Self, ff: *const FileFact, offset: u64, len: u64) bool {
            for (ff.blocks()) |b| {
                const lo = self.partition_offset + b.start * types.block_size;
                const hi = self.partition_offset + (b.start + b.len) * types.block_size;
                if (offset < hi and lo < offset + len) return true;
            }
            return false;
        }

        fn accountsConnection(self: *Self, f: *const Fact, c: *const types.Connection, sum: *Summary) void {
            switch (c.proto) {
                .tcp => for (self.reports[0..self.report_len], 0..) |*r, j| {
                    if (!inWindow(r, f)) continue;
                    switch (r.body) {
                        .tcp_syn => |s| if (s.isn == c.isn and s.flow.dst == c.flow.dst and s.flow.dport == c.flow.dport) self.account(sum, @intCast(j)),
                        else => {},
                    }
                },
                .udp => {
                    var sport = c.flow.sport;
                    for (self.reports[0..self.report_len]) |*r| {
                        if (!inWindow(r, f)) continue;
                        switch (r.body) {
                            .egress => |e| if (e.proto == .udp and sameFlow(e.flow, c.flow)) {
                                if (e.original_sport) |o| sport = o;
                            },
                            else => {},
                        }
                    }
                    // The socket's latest first send from that port: a port is reused over time.
                    var best: ?u32 = null;
                    for (self.reports[0..self.report_len], 0..) |*r, j| {
                        if (!inWindow(r, f)) continue;
                        switch (r.body) {
                            .udp_send => |u| if (u.flow.sport == sport and u.flow.dst == c.flow.dst and u.flow.dport == c.flow.dport) {
                                if (best == null or r.n >= self.reports[best.?].n) best = @intCast(j);
                            },
                            else => {},
                        }
                    }
                    if (best) |j| self.account(sum, j);
                },
            }
        }

        fn sameFlow(a: types.Flow, b: types.Flow) bool {
            return a.src == b.src and a.sport == b.sport and a.dst == b.dst and a.dport == b.dport;
        }

        /// The folds one fact's decision asked for, so each is made once.
        const FoldCache = struct {
            keys: [4]struct { key: FileKey, tid: Tid, fold: Fold } = undefined,
            len: u8 = 0,

            fn get(self: *FoldCache, m: *const Self, c: Count, key: FileKey, tid: Tid, below: Number) Error!Fold {
                for (self.keys[0..self.len]) |k| {
                    if (k.key.eql(key) and k.tid == tid) return k.fold;
                }
                const result = try m.fold(c, key, tid, below);
                if (self.len < self.keys.len) {
                    self.keys[self.len] = .{ .key = key, .tid = tid, .fold = result };
                    self.len += 1;
                }
                return result;
            }
        };

        /// Folds the name and attribute reports of `key` in transaction `tid`, numbered below
        /// `below`, from the names the disk showed before the commit, and holds the result
        /// against the names and the state it shows after.
        fn fold(self: *const Self, c: Count, key: FileKey, tid: Tid, below: Number) Error!Fold {
            var names = try self.names.at(&self.counts, c, key, tid -| 1);
            var made = false;
            var last_attr: ?*const Report = null;
            var first_n: ?Number = null;
            for (self.reports[0..self.report_len]) |*r| {
                if (r.count != c or r.n >= below) continue;
                switch (r.body) {
                    .name => |nm| {
                        if (!nm.file.eql(key) or nm.tid != tid) continue;
                        if (first_n == null) first_n = r.n;
                        switch (nm.op) {
                            .create, .tmpfile => {
                                made = true;
                                if (nm.op == .create) try names.add(nm.entry);
                            },
                            .link => try names.add(nm.entry),
                            .unlink, .rename_over => names.remove(&nm.entry),
                            .rename => {
                                if (nm.old) |*o| names.remove(o);
                                try names.add(nm.entry);
                            },
                        }
                    },
                    .setattr => |sa| {
                        if (!sa.file.eql(key) or sa.tid != tid) continue;
                        if (first_n == null) first_n = r.n;
                        last_attr = r;
                    },
                    else => {},
                }
            }
            const on_disk = try self.names.at(&self.counts, c, key, tid);
            // A kernel gap from the group's first report to the commit's mark may have cut it.
            if (first_n) |lo| {
                if (self.counts.gapIn(c, lo, below)) return .kernel_gap;
            }
            if (made and names.len == 0 and on_disk.len == 0) return .cancelled_out;
            if (!names.eql(&on_disk)) return .mismatch;
            if (last_attr) |ar| {
                const sa = ar.body.setattr;
                if (self.stateAfter(c, key, tid)) |st| {
                    if (sa.mode) |m| {
                        if ((st.mode & 0o7777) != (m & 0o7777)) return .mismatch;
                    }
                    if (sa.size) |s| {
                        if (!self.writeAfter(c, key, tid, ar.n, below) and st.size != s) return .mismatch;
                    }
                }
            }
            return .matched;
        }

        fn writeAfter(self: *const Self, c: Count, key: FileKey, tid: Tid, n: Number, below: Number) bool {
            for (self.reports[0..self.report_len]) |*r| {
                if (r.count != c or r.n <= n or r.n >= below) continue;
                switch (r.body) {
                    .write => |w| if (w.file.eql(key) and w.tid == tid) return true,
                    else => {},
                }
            }
            return false;
        }

        const State = struct { mode: u16, size: u64 };

        /// The file's mode and size once commit `tid` was applied, from its facts of the latest
        /// commit up to it, whatever order they came in.
        fn stateAfter(self: *const Self, c: Count, key: FileKey, tid: Tid) ?State {
            var st: ?State = null;
            var at: Tid = 0;
            for (self.facts[0..self.fact_len]) |*g| {
                if (g.count != c) continue;
                const gf = switch (g.body) {
                    .file => |x| x,
                    .connection => continue,
                };
                const gk = gf.fact.file orelse continue;
                if (!gk.eql(key) or gf.commit > tid) continue;
                switch (gf.fact.op) {
                    .create, .change => if (st == null or gf.commit >= at) {
                        st = .{ .mode = gf.fact.mode, .size = gf.fact.size };
                        at = gf.commit;
                    },
                    .write, .unowned, .link, .unlink, .rename => {},
                }
            }
            return st;
        }

        // --- the reports' own opinions ----------------------------------------------------

        fn commitSeen(self: *const Self, c: Count, tid: Tid) ?CommitSeen {
            for (self.commits[0..self.commit_len]) |s| {
                if (s.count == c and s.commit == tid) return s;
            }
            return null;
        }

        /// Gives every report it can its opinion. Only when something it can hang on changed,
        /// and only from the first report still open.
        fn settleReports(self: *Self) Error!void {
            if (!self.unsettled) return;
            self.unsettled = false;
            // Syncs first: they settle the writes reported before them.
            for (self.reports[self.open_reports..self.report_len], self.open_reports..) |*r, jj| {
                const j: u32 = @intCast(jj);
                if (self.opinions.ofReport(j) != null) continue;
                switch (r.body) {
                    .sync => |s| try self.settleSync(j, r, s.file, s.next_tid, s.head),
                    else => {},
                }
            }
            for (self.reports[self.open_reports..self.report_len], self.open_reports..) |*r, jj| {
                const j: u32 = @intCast(jj);
                if (self.opinions.ofReport(j) != null) continue;
                const closed = self.finished or r.count != self.current;
                const opinion: ?ReportOpinion = switch (r.body) {
                    .fork, .exec, .exit, .connect, .touch => ReportOpinion{ .none = .nothing_to_compare },
                    .sync => if (closed) ReportOpinion{ .none = .not_committed } else null,
                    .name => |nm| try self.settleName(r, nm.file, nm.tid, closed),
                    .setattr => |sa| try self.settleName(r, sa.file, sa.tid, closed),
                    .write => |w| blk: {
                        if (w.file.dev != self.root_dev) break :blk ReportOpinion{ .none = .not_read_from_outside };
                        if (self.accounted[j]) break :blk ReportOpinion.matched;
                        break :blk if (closed) ReportOpinion{ .none = .count_closed } else null;
                    },
                    .blkwrite, .tcp_syn, .udp_send => blk: {
                        if (self.accounted[j]) break :blk ReportOpinion.matched;
                        break :blk if (closed) ReportOpinion{ .none = .nothing_to_compare } else null;
                    },
                    .egress => |e| try self.settleEgress(r, &e, closed),
                };
                if (opinion) |o| try self.opinions.setReport(j, o);
            }
            while (self.open_reports < self.report_len and self.opinions.ofReport(self.open_reports) != null) {
                self.open_reports += 1;
            }
        }

        fn settleName(self: *const Self, r: *const Report, key: FileKey, tid: Tid, closed: bool) Error!?ReportOpinion {
            if (key.dev != self.root_dev) return .{ .none = .not_read_from_outside };
            const info = try self.counts.infoConst(r.count);
            const seen = (if (info.delivered >= tid) self.commitSeen(r.count, tid) else null) orelse {
                if (closed) return .{ .none = .not_committed };
                return null;
            };
            if (!try self.counts.drainedPast(r.count, seen.mark)) {
                if (closed) return .{ .none = .kernel_gap };
                return null;
            }
            return switch (try self.fold(r.count, key, tid, seen.mark)) {
                .matched => .matched,
                .mismatch => .mismatch,
                .cancelled_out => .{ .none = .cancelled_out },
                .kernel_gap => .{ .none = .kernel_gap },
            };
        }

        /// A sync that returned: once the disk passed the transaction that committed after it,
        /// matched if the file's content changed since the transaction of the writes it settles
        /// (those before it with no opinion yet), else a mismatch for it and for each of them.
        fn settleSync(self: *Self, j: u32, r: *const Report, key: FileKey, next_tid: Tid, head: Number) Error!void {
            if (key.dev != self.root_dev) return self.opinions.setReport(j, .{ .none = .not_read_from_outside });
            const info = try self.counts.infoConst(r.count);
            if (info.delivered < next_tid) {
                if (self.finished or r.count != self.current) return self.opinions.setReport(j, .{ .none = .not_committed });
                return;
            }
            var lo: ?Tid = null;
            for (self.reports[0..self.report_len], 0..) |*w, ww| {
                if (w.count != r.count or w.n >= head) continue;
                if (self.opinions.ofReport(@intCast(ww)) != null) continue;
                switch (w.body) {
                    .write => |x| if (x.file.eql(key)) {
                        if (lo == null or x.tid < lo.?) lo = x.tid;
                    },
                    else => {},
                }
            }
            const first = lo orelse return self.opinions.setReport(j, .{ .none = .nothing_to_compare });
            var shown = false;
            for (self.facts[0..self.fact_len], 0..) |*g, gi| {
                if (g.count != r.count) continue;
                const gf = switch (g.body) {
                    .file => |x| x,
                    .connection => continue,
                };
                const gk = gf.fact.file orelse continue;
                if (!gk.eql(key) or gf.commit + 1 < first or gf.commit > next_tid) continue;
                const raw = self.rawOnlyOf(@intCast(gi));
                if (gf.fact.isContent() and !raw) shown = true;
            }
            const verdict: ReportOpinion = if (shown) .matched else .mismatch;
            try self.opinions.setReport(j, verdict);
            for (self.reports[0..self.report_len], 0..) |*w, ww| {
                if (w.count != r.count or w.n >= head) continue;
                switch (w.body) {
                    .write => |x| if (x.file.eql(key) and self.opinions.ofReport(@intCast(ww)) == null) {
                        try self.opinions.setReport(@intCast(ww), verdict);
                    },
                    else => {},
                }
            }
        }

        /// The device's report of a packet: matched when the boundary saw it; a mismatch when the
        /// boundary passed the mark after the one that drained it without it.
        fn settleEgress(self: *const Self, r: *const Report, e: *const @FieldType(types.Body, "egress"), closed: bool) Error!?ReportOpinion {
            for (self.facts[0..self.fact_len]) |*f| {
                if (f.count != r.count) continue;
                const c = switch (f.body) {
                    .connection => |x| x,
                    .file => continue,
                };
                if (c.proto != e.proto) continue;
                const hit = switch (e.proto) {
                    .tcp => c.isn == e.isn and c.flow.dst == e.flow.dst and c.flow.dport == e.flow.dport,
                    .udp => sameFlow(c.flow, e.flow),
                };
                if (hit) return .matched;
            }
            var drained_at: ?usize = null;
            for (self.marks[0..self.mark_len], 0..) |m, k| {
                if (m.count == r.count and m.drained > r.n) {
                    drained_at = k;
                    break;
                }
            }
            if (drained_at) |k| {
                for (self.marks[k + 1 .. self.mark_len]) |m2| {
                    if (m2.count != r.count) continue;
                    const info = try self.counts.infoConst(r.count);
                    if (info.boundary >= m2.boundary) return .mismatch;
                    break;
                }
            }
            if (closed) return .{ .none = .nothing_to_compare };
            return null;
        }
    };
}
