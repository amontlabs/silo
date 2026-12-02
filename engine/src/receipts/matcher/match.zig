//! The matcher (`reports-matched-to-facts`, `matching-reports-to-facts-v2`): reports of the
//! kernel, drained by the helper, held against the facts of the disk source and of the boundary.
//!
//! The rules, each from the decision or from the trial `MatcherRing`:
//!
//! - Keys are exact, never nearness in time, path or host name. A report matches a fact only in
//!   its own count: a restore and a fork take the guest's file keys and kernel numbers back, and
//!   open a new count once the paused guest's ring is drained.
//! - A fact is not matched yet until the ring is drained past its mark: a report of it may still
//!   be in the ring. Then one opinion is written, once, in the record's order.
//! - A fact's gap window runs from the kernel number at the moment of the last checkpoint or
//!   restore it comes after, never at that checkpoint's line, to its mark. A gap in it makes the
//!   fact unattributed: gap, since the lost report could have been any run's. A gap outside it
//!   reaches nothing.
//! - Name and attribute reports are folded per transaction and held against the names and the
//!   state the disk shows after it.
//! - A write report accounts for the file's content changes up to the first commit, from its
//!   transaction on, that lands the file's data and is not wholly a raw write the kernel
//!   reported; and for its file's changes in its own transaction and the one before. A raw
//!   write accounts for the `write` facts whose blocks it touches and the unowned blocks it covers.
//! - A file's creating report accounts for its data's first landing too, so overlayfs copy-up,
//!   which writes a file's data with no write report, is its creator's.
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
const NameSet = names_mod.NameSet;
pub const Opinions = opinions_mod.Opinions;

pub const Error = types.Error || error{
    /// A restore or a fork asked for a new count while the paused guest's ring still held
    /// reports of the old one.
    RingNotDrained,
};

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

const max_accounts = 64;

const Accounts = struct {
    items: [max_accounts]u32 = undefined,
    len: u32 = 0,

    fn add(self: *Accounts, j: u32) void {
        for (self.items[0..self.len]) |x| {
            if (x == j) return;
        }
        // Past the bound, more reports change nothing but "several runs", which one more
        // report of another run already says.
        if (self.len == max_accounts) return;
        self.items[self.len] = j;
        self.len += 1;
    }

    fn slice(self: *const Accounts) []const u32 {
        return self.items[0..self.len];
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
            const at: procs_mod.At = .{ .count = r.count, .n = r.n };
            switch (r.body) {
                .fork => |f| if (!f.thread) try self.procs.fork(at, r.pser, f.child),
                .exec => |e| try self.procs.exec(at, r.pser, e.argv.slice()),
                .touch => |t| try self.procs.touch(at, t.target),
                .exit, .name, .setattr, .write, .sync, .blkwrite, .tcp_syn, .udp_send, .egress, .connect => {},
            }
        }

        /// The ring lost `len` reports from number `from` on, in count `c`.
        pub fn lost(self: *Self, c: Count, from: Number, len: Number) Error!void {
            try self.counts.lost(c, from, len);
        }

        /// Every report numbered below `through` in count `c` has been drained or counted lost.
        pub fn drained(self: *Self, c: Count, through: Number) Error!void {
            try self.counts.drainedTo(c, through);
        }

        pub fn mark(self: *Self, m: Mark) Error!void {
            if (self.mark_len == limits.marks) return error.TooMany;
            self.marks[self.mark_len] = m;
            self.mark_len += 1;
        }

        /// One commit of the disk source, every fact of it, with the helper's mark. `first_line`
        /// is the record line of its first fact; the others follow.
        pub fn commit(self: *Self, c: Count, tid: Tid, mark_n: Number, first_line: u64, facts: []const FileFact) Error!void {
            const info = try self.counts.info(c);
            if (self.commit_len == limits.commits) return error.TooMany;
            if (self.fact_len + facts.len > limits.facts) return error.TooMany;
            try self.names.apply(&self.counts, c, tid, facts);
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
        }

        /// A line of the boundary.
        pub fn connection(self: *Self, c: Count, mark_n: Number, line: u64, conn: types.Connection) Error!void {
            const info = try self.counts.info(c);
            if (self.fact_len == limits.facts) return error.TooMany;
            self.facts[self.fact_len] = .{ .line = line, .count = c, .mark = mark_n, .body = .{ .connection = conn } };
            self.fact_len += 1;
            if (conn.boundary_n > info.boundary) info.boundary = conn.boundary_n;
        }

        /// A checkpoint's line, with its moment.
        pub fn checkpoint(self: *Self, m: Moment) Error!void {
            try self.counts.addMoment(m);
        }

        /// A restore to the checkpoint whose moment is `to`, or a fork from it: a new count,
        /// once the paused guest's ring is drained up to `ring_head`, the kernel's next number.
        pub fn restore(self: *Self, to: Moment, ring_head: Number) Error!Count {
            const info = try self.counts.infoConst(self.current);
            if (info.drained < ring_head) return error.RingNotDrained;
            if (planted == .one_count_across_restore) return self.current;
            self.current = try self.counts.open(to.count, to.kernel, to.commit);
            return self.current;
        }

        /// The computer stopped for good: every report still open gets its last opinion.
        pub fn finish(self: *Self) Error!void {
            self.finished = true;
            try self.settleReports();
        }

        // --- deciding ---------------------------------------------------------------------

        /// Decides every fact that can be, in the record's order, and every report that can be.
        /// Returns how many facts got their opinion.
        pub fn decide(self: *Self) Error!u32 {
            var n: u32 = 0;
            while (self.opinions.decided_facts < self.fact_len) {
                const i = self.opinions.decided_facts;
                const f = &self.facts[i];
                const ready = planted == .opinion_before_drain or try self.counts.drainedPast(f.count, f.mark);
                if (!ready) break;
                try self.opinions.setFact(i, try self.opinionOf(i));
                self.opinions.decided_facts += 1;
                n += 1;
            }
            try self.settleReports();
            return n;
        }

        /// The one opinion of fact `i`.
        pub fn opinionOf(self: *const Self, i: u32) Error!FactOpinion {
            const f = &self.facts[i];
            const lo = try self.counts.windowStart(f, planted == .window_at_line);
            const gap = self.counts.gapIn(f.count, lo, f.mark);
            var acc: Accounts = .{};
            try self.accounts(i, &acc);
            if (gap) {
                if (planted == .smear_onto_latest_run and acc.len == 0) {
                    if (self.latestRun(f.count)) |run| return .{ .matched = run };
                }
                return .{ .unattributed = .gap };
            }
            if (acc.len == 0) return .{ .unattributed = .no_report };
            return self.attribute(acc.slice());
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

        /// A fact's opinion from the reports that account for it. Never shared out.
        fn attribute(self: *const Self, acc: []const u32) FactOpinion {
            var run: ?RunId = null;
            var several = false;
            var reason: ?types.Reason = null;
            for (acc) |j| {
                const r = &self.reports[j];
                const at: procs_mod.At = .{ .count = r.count, .n = r.n };
                if (self.procs.touched(&self.counts, r.pser, at)) return .unverified_touched;
                switch (self.procs.runOf(&self.counts, r.pser, at)) {
                    .run => |x| {
                        if (run) |y| {
                            if (x != y) several = true;
                        } else run = x;
                    },
                    .none => |why| if (reason == null) {
                        reason = why;
                    },
                }
            }
            if (reason) |why| return .{ .unattributed = why };
            if (several) return .{ .unattributed = .several_runs };
            if (run) |x| return .{ .matched = x };
            return .{ .unattributed = .no_report };
        }

        /// Every report numbered below the fact's mark, in its count, that accounts for it.
        fn accounts(self: *const Self, i: u32, acc: *Accounts) Error!void {
            const f = &self.facts[i];
            switch (f.body) {
                .file => |ff| try self.accountsFile(i, ff.commit, &ff.fact, acc),
                .connection => |c| self.accountsConnection(f, &c, acc),
            }
        }

        fn inWindow(self: *const Self, r: *const Report, f: *const Fact) bool {
            _ = self;
            return r.count == f.count and r.n < f.mark;
        }

        fn accountsFile(self: *const Self, i: u32, c: Tid, ff: *const FileFact, acc: *Accounts) Error!void {
            const f = &self.facts[i];
            const raw_only = self.rawOnly(f, ff);
            for (self.reports[0..self.report_len], 0..) |*r, jj| {
                if (!self.inWindow(r, f)) continue;
                const j: u32 = @intCast(jj);
                switch (r.body) {
                    .name => |nm| {
                        const key = ff.file orelse continue;
                        if (!nm.file.eql(key)) continue;
                        if (nm.tid == c) {
                            if (try self.fold(f.count, key, nm.tid, f.mark) == .matched) acc.add(j);
                        } else if (nm.tid < c and created(nm.op) and !raw_only and ff.isContent()) {
                            if (self.landed(i, key, nm.tid) and try self.fold(f.count, key, nm.tid, f.mark) == .matched) acc.add(j);
                        }
                    },
                    .setattr => |sa| {
                        const key = ff.file orelse continue;
                        if (!sa.file.eql(key) or sa.tid != c) continue;
                        if (try self.fold(f.count, key, sa.tid, f.mark) == .matched) acc.add(j);
                    },
                    .write => |w| {
                        const key = ff.file orelse continue;
                        if (!w.file.eql(key) or raw_only) continue;
                        if (ff.isContent() and self.landed(i, key, w.tid)) {
                            acc.add(j);
                            continue;
                        }
                        const near = c == w.tid or c + 1 == w.tid;
                        const changed = switch (ff.op) {
                            .change, .write => true,
                            .create, .unowned, .link, .unlink, .rename => false,
                        };
                        if (near and changed) {
                            acc.add(j);
                            continue;
                        }
                        if (ff.isContent() and self.settledBySync(f, j, key, c)) acc.add(j);
                    },
                    .blkwrite => |b| switch (ff.op) {
                        .write => if (self.touchesBlocks(ff, b.offset, b.len)) acc.add(j),
                        .unowned => if (raw_only and self.touchesBlocks(ff, b.offset, b.len)) acc.add(j),
                        .create, .change, .link, .unlink, .rename => {},
                    },
                    .fork, .exec, .exit, .sync, .tcp_syn, .udp_send, .egress, .connect, .touch => {},
                }
            }
        }

        fn created(op: types.NameOp) bool {
            return switch (op) {
                .create, .tmpfile, .link => true,
                .unlink, .rename, .rename_over => false,
            };
        }

        /// Whether a sync of the file, reported after the write `j` and before the fact's mark,
        /// settles the write against the fact at commit `c`: from the write's transaction's one
        /// before to the transaction that committed after the sync.
        fn settledBySync(self: *const Self, f: *const Fact, j: u32, key: FileKey, c: Tid) bool {
            const w = &self.reports[j];
            const tid = switch (w.body) {
                .write => |x| x.tid,
                else => return false,
            };
            for (self.reports[0..self.report_len]) |*s| {
                if (!self.inWindow(s, f)) continue;
                switch (s.body) {
                    .sync => |y| {
                        if (!y.file.eql(key) or y.head <= w.n) continue;
                        if (c + 1 >= tid and c <= y.next_tid) return true;
                    },
                    else => {},
                }
            }
            return false;
        }

        /// Whether the content fact `i` of `key` is within the account of a write or a creation
        /// in transaction `tid`: from the transaction before it, up to the first commit from
        /// `tid` on that lands the file's data and is not wholly a raw write.
        fn landed(self: *const Self, i: u32, key: FileKey, tid: Tid) bool {
            const f = &self.facts[i];
            const c = switch (f.body) {
                .file => |x| x.commit,
                .connection => return false,
            };
            if (c + 1 < tid) return false;
            for (self.facts[0..i]) |*g| {
                if (g.count != f.count) continue;
                const gf = switch (g.body) {
                    .file => |x| x,
                    .connection => continue,
                };
                const gk = gf.fact.file orelse continue;
                if (!gk.eql(key)) continue;
                if (gf.commit < tid or gf.commit >= c) continue;
                if (gf.fact.landsData() and !self.rawOnly(g, &gf.fact)) return false;
            }
            return true;
        }

        /// Whether every block of a `write` or `unowned` fact is covered by raw writes the
        /// kernel reported before its mark.
        fn rawOnly(self: *const Self, f: *const Fact, ff: *const FileFact) bool {
            switch (ff.op) {
                .write, .unowned => {},
                .create, .change, .link, .unlink, .rename => return false,
            }
            if (ff.range_count == 0) return false;
            for (ff.blocks()) |b| {
                var pos = self.partition_offset + b.start * types.block_size;
                const end = self.partition_offset + (b.start + b.len) * types.block_size;
                var steps: u32 = 0;
                while (pos < end) : (steps += 1) {
                    if (steps > self.report_len) return false;
                    var advanced = false;
                    for (self.reports[0..self.report_len]) |*r| {
                        if (!self.inWindow(r, f)) continue;
                        switch (r.body) {
                            .blkwrite => |w| if (w.offset <= pos and pos < w.offset + w.len) {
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

        fn accountsConnection(self: *const Self, f: *const Fact, c: *const types.Connection, acc: *Accounts) void {
            switch (c.proto) {
                .tcp => for (self.reports[0..self.report_len], 0..) |*r, j| {
                    if (!self.inWindow(r, f)) continue;
                    switch (r.body) {
                        .tcp_syn => |s| if (s.isn == c.isn and s.flow.dst == c.flow.dst and s.flow.dport == c.flow.dport) acc.add(@intCast(j)),
                        else => {},
                    }
                },
                .udp => {
                    var sport = c.flow.sport;
                    for (self.reports[0..self.report_len]) |*r| {
                        if (!self.inWindow(r, f)) continue;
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
                        if (!self.inWindow(r, f)) continue;
                        switch (r.body) {
                            .udp_send => |u| if (u.flow.sport == sport and u.flow.dst == c.flow.dst and u.flow.dport == c.flow.dport) {
                                if (best == null or r.n >= self.reports[best.?].n) best = @intCast(j);
                            },
                            else => {},
                        }
                    }
                    if (best) |j| acc.add(j);
                },
            }
        }

        fn sameFlow(a: types.Flow, b: types.Flow) bool {
            return a.src == b.src and a.sport == b.sport and a.dst == b.dst and a.dport == b.dport;
        }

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
                if (on_disk.len > 0) {
                    if (self.stateAfter(c, key, tid)) |st| {
                        if (sa.mode) |m| {
                            if ((st.mode & 0o7777) != (m & 0o7777)) return .mismatch;
                        }
                        if (sa.size) |s| {
                            if (!self.writeAfter(c, key, tid, ar.n, below) and st.size != s) return .mismatch;
                        }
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

        /// The file's mode and size once commit `tid` was applied, from its facts.
        fn stateAfter(self: *const Self, c: Count, key: FileKey, tid: Tid) ?State {
            var st: ?State = null;
            for (self.facts[0..self.fact_len]) |*g| {
                if (g.count != c) continue;
                const gf = switch (g.body) {
                    .file => |x| x,
                    .connection => continue,
                };
                const gk = gf.fact.file orelse continue;
                if (!gk.eql(key) or gf.commit > tid) continue;
                switch (gf.fact.op) {
                    .create, .change => st = .{ .mode = gf.fact.mode, .size = gf.fact.size },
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

        /// Whether the fact `i` (already delivered) is accounted for by report `j`.
        fn accountedBy(self: *const Self, j: u32) Error!bool {
            const r = &self.reports[j];
            for (self.facts[0..self.fact_len], 0..) |*f, ii| {
                if (f.count != r.count or r.n >= f.mark) continue;
                var acc: Accounts = .{};
                try self.accounts(@intCast(ii), &acc);
                for (acc.slice()) |x| {
                    if (x == j) return true;
                }
            }
            return false;
        }

        fn settleReports(self: *Self) Error!void {
            // Syncs first: they settle the writes reported before them.
            for (self.reports[0..self.report_len], 0..) |*r, jj| {
                const j: u32 = @intCast(jj);
                if (self.opinions.ofReport(j) != null) continue;
                switch (r.body) {
                    .sync => |s| try self.settleSync(j, r, s.file, s.next_tid, s.head),
                    else => {},
                }
            }
            for (self.reports[0..self.report_len], 0..) |*r, jj| {
                const j: u32 = @intCast(jj);
                if (self.opinions.ofReport(j) != null) continue;
                const closed = self.finished or r.count != self.current;
                const opinion: ?ReportOpinion = switch (r.body) {
                    .fork, .exec, .exit, .connect, .touch, .sync => if (closed or !isSync(r)) ReportOpinion{ .none = .nothing_to_compare } else null,
                    .name => |nm| try self.settleName(r, nm.file, nm.tid, closed),
                    .setattr => |sa| try self.settleName(r, sa.file, sa.tid, closed),
                    .write => |w| blk: {
                        if (w.file.dev != self.root_dev) break :blk ReportOpinion{ .none = .not_read_from_outside };
                        if (try self.accountedBy(j)) break :blk ReportOpinion.matched;
                        break :blk if (closed) ReportOpinion{ .none = .count_closed } else null;
                    },
                    .blkwrite, .tcp_syn, .udp_send => blk: {
                        if (try self.accountedBy(j)) break :blk ReportOpinion.matched;
                        break :blk if (closed) ReportOpinion{ .none = .nothing_to_compare } else null;
                    },
                    .egress => |e| try self.settleEgress(r, &e, closed),
                };
                if (opinion) |o| try self.opinions.setReport(j, o);
            }
        }

        fn isSync(r: *const Report) bool {
            return switch (r.body) {
                .sync => true,
                else => false,
            };
        }

        fn settleName(self: *const Self, r: *const Report, key: FileKey, tid: Tid, closed: bool) Error!?ReportOpinion {
            if (key.dev != self.root_dev) return .{ .none = .not_read_from_outside };
            const seen = self.commitSeen(r.count, tid) orelse {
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
        /// matched if the file's content changed since its writes' transaction, else a mismatch
        /// for it and for every write it settles.
        fn settleSync(self: *Self, j: u32, r: *const Report, key: FileKey, next_tid: Tid, head: Number) Error!void {
            if (key.dev != self.root_dev) return self.opinions.setReport(j, .{ .none = .not_read_from_outside });
            var lo: ?Tid = null;
            for (self.reports[0..self.report_len]) |*w| {
                if (w.count != r.count or w.n >= head) continue;
                switch (w.body) {
                    .write => |x| if (x.file.eql(key)) {
                        if (lo == null or x.tid < lo.?) lo = x.tid;
                    },
                    else => {},
                }
            }
            const first = lo orelse return self.opinions.setReport(j, .{ .none = .nothing_to_compare });
            const info = try self.counts.infoConst(r.count);
            if (info.commit < next_tid) {
                if (self.finished or r.count != self.current) return self.opinions.setReport(j, .{ .none = .not_committed });
                return;
            }
            var shown = false;
            for (self.facts[0..self.fact_len]) |*g| {
                if (g.count != r.count) continue;
                const gf = switch (g.body) {
                    .file => |x| x,
                    .connection => continue,
                };
                const gk = gf.fact.file orelse continue;
                if (!gk.eql(key) or gf.commit + 1 < first or gf.commit > next_tid) continue;
                if (gf.fact.isContent() and !self.rawOnly(g, &gf.fact)) shown = true;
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
