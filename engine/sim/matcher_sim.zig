//! The matcher's simulator (`reports-matched-to-facts`): the trial `MatcherRing` as a world that
//! drives the real matcher (`src/receipts/matcher/`), the same by seed.
//!
//! The world: one computer, two runs, `A` honest and `B` hostile (it hides writes from the
//! kernel, reports writes of `A`'s files as its own, and floods the ring). The kernel ring holds
//! a bounded number of reports, its capacity a parameter, and counts what it drops; the helper
//! drains it with lag and tags each report with the matcher's count; the disk source delivers
//! file facts in order, and a crash loses those in flight until the comparer gives them back; the
//! boundary delivers connection facts on its own stream and keeps them across a crash. A
//! checkpoint is taken at a moment the guest runs past, and its line is written once the sources
//! delivered what came before the moment. A restore saves first, waits for the ring to drain,
//! takes the disk, the file keys and the kernel's numbers back, and opens a new count.
//!
//! After every step it checks the trial's safety and step properties, each a `Law`; once the
//! faults stop, the liveness properties within their number (`liveness-has-a-number`). Every
//! fault the trial planted is planted in the matcher (`Planted`), and each is caught, on the
//! trial's trace and on random histories (`check-must-catch-a-fault`).
//!
//! ```
//! matcher-sim [first seed] [seeds] [steps]
//! ```

const std = @import("std");
const matcher = @import("matcher");

const T = matcher.types;
const Planted = matcher.Planted;
const Count = T.Count;
const Number = T.Number;

pub const Law = enum {
    // Safety, after every step.
    /// Facts come only from acts, one per act; an opinion only for a fact in the record; a lost
    /// report is shown as a gap; a run is shown only with its report about that act; "no report"
    /// only for a hidden act; a fact is never changed.
    epistemic_separation,
    /// An act reported, its report not lost, no other run's report about it: its run's, or a
    /// gap.
    honest_attributed,
    /// The same with no gap in its window: its run's, exactly.
    honest_exact,
    /// The hostile run's act is never the innocent run's.
    innocent_not_framed,
    /// Every receipt between a checkpoint and one it leads to holds exactly the acts on the way,
    /// once each, each attributed one soundly.
    books_balance,
    // Steps.
    append_only,
    opinions_final,
    receipts_stable,
    /// Once the faults stop, every opinion, of a fact or a report, is the one a twin given the
    /// same inputs reaches deciding only then.
    opinions_timeless,
    // Liveness, within their number once the faults stop.
    all_matched,
    attributed_if_no_fault,
    ops_finish,
};

/// The laws that catch each planted fault, the one the trial's trace breaks first.
pub fn catchers(p: Planted) []const Law {
    return switch (p) {
        .none => &.{},
        .window_at_line => &.{.epistemic_separation},
        .one_count_across_restore => &.{ .epistemic_separation, .innocent_not_framed, .honest_attributed },
        .opinion_before_drain => &.{.epistemic_separation},
        .smear_onto_latest_run => &.{ .epistemic_separation, .innocent_not_framed },
    };
}

pub const Violation = struct {
    law: Law,
    step: u64,
    detail: [160]u8 = @splat(0),
    len: usize = 0,

    pub fn text(self: *const Violation) []const u8 {
        return self.detail[0..self.len];
    }
};

pub const max_acts = 32;
pub const max_cps = 6;
const max_lines = max_acts + 3 * max_cps + 8;
const max_ring = 32;
const max_emits = max_acts * 4;
const ActSet = std.StaticBitSet(max_acts);

const run_a: T.RunId = 1;
const run_b: T.RunId = 2;
const root_dev: u32 = 7;
/// The time between two commits: ext4's 5 s commit interval and a little more, so a write's
/// 60 s window spans a few commits and is crossed within a history.
const commit_ns: u64 = 7 * std.time.ns_per_s;
const server: u128 = 0xffff_0101_0101;

fn pserOf(run: T.RunId) T.Serial {
    return if (run == run_a) 100 else 200;
}

pub const Options = struct {
    ring: u32 = 1,
    /// No crash, no claim, no hidden act, no flood, no raw write, no `ptrace`, no run writing
    /// another's file, and a ring that never fills: every act must end its run's
    /// (`AttributedIfNoFault`).
    no_fault: bool = false,
    max_restores: u32 = 2,
    max_crashes: u32 = 2,
    max_claims: u32 = 2,
    max_floods: u32 = 3,
    max_touches: u32 = 1,
    max_raws: u32 = 4,
    max_syncs: u32 = 3,
};

/// What an act is, and so which report it makes and which fact shows it.
const Kind = enum {
    /// Content written to a new file: a `write` report, a `write` fact of its block.
    write,
    /// A TCP connection: a `tcp_syn` report, the boundary's line.
    tcp,
    /// A UDP flow: the socket's first send, the boundary's line, joined by source port.
    udp,
    /// A new file: a `create` report, a `create` fact of its name.
    create,
    /// A file's mode changed: a `setattr` report, a `change` fact of its mode.
    chmod,
    /// A hard link: a `link` report, a `link` fact of the new name.
    link,
    /// Content written to another act's file: a `write` report, a `write` fact of the block.
    share,
    /// A raw write of another act's block through the disk device: a `blkwrite` report, a
    /// `write` fact of the block.
    raw,
    /// `B` changes a file's mode by writing its inode block through the disk device: a
    /// `blkwrite` report, a `change` fact of the mode on blocks the disk source marks metadata.
    /// Hidden: no report says what changed, and the matcher shows it as a gap.
    meta,

    fn boundary(k: Kind) bool {
        return switch (k) {
            .tcp, .udp => true,
            .write, .create, .chmod, .link, .share, .raw, .meta => false,
        };
    }
};

const Act = struct {
    run: T.RunId,
    key: u64,
    tid: T.Tid,
    hidden: bool,
    kind: Kind,
    /// The act whose file it changes, for `chmod`, `link`, `share` and `raw`.
    target: ?u8 = null,
    /// Links made to its file.
    links: u8 = 0,
    /// Another process touched its run's process before it (`ptrace`).
    touched: bool = false,
    /// The lifecycle ring lost a report before it, in its past.
    lifecycle_gap: bool = false,
    /// The kernel number at the moment of the last checkpoint or restore before it: where its
    /// true gap window starts.
    lo: Number,
    boundary_n: u64 = 0,
    lost: bool = false,
    claimed: bool = false,
    /// Runs whose report about it the helper drained, by bit.
    drained_by: u8 = 0,
    /// The runs, one bit each, with a report in the ring about its file whose account reaches
    /// it: a hidden act of a run whose own earlier write still accounts for the file is that
    /// run's.
    said_by: u8 = 0,
    fact: ?u32 = null,
};

const Item = struct { act: ?u8, run: T.RunId, n: Number, body: T.Body };

const Line = union(enum) {
    add,
    fact: u8,
    cp: struct { cp: u8, taken: bool },
    gap,
};

const Cp = struct {
    par: ?u8,
    hist: ActSet,
    gk: u64,
    kq: Number,
    tx: T.Tid,
    moment: T.Moment,
    /// Acts made before the moment.
    acts: u8,
    taken_line: ?u32 = null,
};

const Op = union(enum) {
    none,
    cp: u8,
    restore: struct { to: u8, saved: bool },
};

pub const Action = union(enum) {
    write: struct { run: T.RunId, hidden: bool, net: bool },
    udp: T.RunId,
    create: T.RunId,
    chmod: struct { run: T.RunId, target: u8 },
    link: struct { run: T.RunId, target: u8 },
    /// A run writes another run's file; `B` may hide it.
    share: struct { run: T.RunId, target: u8, hidden: bool = false },
    /// `B` writes the target's block through the disk device.
    raw: u8,
    /// `B` changes the mode of the target's file by writing its inode block.
    meta: u8,
    /// The target's run syncs its file.
    sync: u8,
    /// `B` attaches to `A`'s process with `ptrace`.
    touch,
    claim: u8,
    flood,
    drain,
    emit_fact,
    emit_net,
    reconcile,
    decide,
    cp_moment,
    cp_line,
    restore_begin: u8,
    restore_save,
    restore_commit,
    crash,
    restart,
};

/// What the runs met; the gate fails a run that never met one of them.
pub const Coverage = struct {
    matched: u64 = 0,
    gap: u64 = 0,
    no_report: u64 = 0,
    several_runs: u64 = 0,
    restores: u64 = 0,
    crashes: u64 = 0,
    reconciled: u64 = 0,
    claims: u64 = 0,
    lost_reports: u64 = 0,
    net_facts: u64 = 0,
    udp_facts: u64 = 0,
    creates: u64 = 0,
    chmods: u64 = 0,
    links: u64 = 0,
    shares: u64 = 0,
    hidden_shares: u64 = 0,
    raws: u64 = 0,
    metadata_raws: u64 = 0,
    syncs: u64 = 0,
    touches: u64 = 0,
    unverified_touched: u64 = 0,
    acts_past_a_moment: u64 = 0,
    no_fault_histories: u64 = 0,

    fn add(self: *Coverage, o: Coverage) void {
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| @field(self, name) += @field(o, name);
    }

    pub fn hole(self: *const Coverage) ?[]const u8 {
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| {
            if (@field(self, name) == 0) return name;
        }
        return null;
    }
};

pub fn World(comptime planted: Planted) type {
    return struct {
        const Self = @This();
        const M = matcher.MatcherOf(planted);

        m: *M,
        /// A twin fed every input of `m` that decides only once the faults stop: an opinion,
        /// of a fact or of a report, never depends on when `decide` runs.
        once: *M,
        opts: Options,
        up: bool = true,
        // Guest state a restore takes back: file keys, transactions, the kernel's next number.
        gk: u64 = 1,
        kq: Number = 0,
        tx: T.Tid = 1,
        /// The boundary's last number: outside, never goes back.
        boundary: u64 = 0,
        /// Every act of the branch the computer is on.
        hist: ActSet = .empty,
        window_lo: Number = 0,
        acts: [max_acts]Act = undefined,
        act_len: u8 = 0,
        ring: [max_ring]Item = undefined,
        ring_len: u32 = 0,
        losses: [max_emits]Number = undefined,
        loss_counts: [max_emits]Count = undefined,
        loss_rings: [max_emits]T.Ring = undefined,
        loss_len: u32 = 0,
        losses_told: u32 = 0,
        inflight: [max_acts]u8 = undefined,
        inflight_len: u32 = 0,
        ninflight: [max_acts]u8 = undefined,
        ninflight_len: u32 = 0,
        lostf: [max_acts]u8 = undefined,
        lostf_len: u32 = 0,
        rec: [max_lines]Line = undefined,
        rec_len: u32 = 1,
        cps: [max_cps]Cp = undefined,
        cp_len: u8 = 0,
        at: ?u8 = null,
        op: Op = .none,
        restores: u32 = 0,
        crashes: u32 = 0,
        claims: u32 = 0,
        floods: u32 = 0,
        touches: u32 = 0,
        /// Every report about a file that reached the ring: a later act of another run on the
        /// file, in the transactions its account reaches, is claimed by it.
        said: [max_emits]struct { count: Count, run: T.RunId, key: u64, tid: T.Tid, reach: T.Tid } = undefined,
        said_len: u32 = 0,
        raws: u32 = 0,
        syncs: u32 = 0,
        /// Where each touch of `A`'s process the ring kept was numbered.
        touched_at: [4]struct { count: Count, n: Number } = undefined,
        touched_len: u32 = 0,
        // What earlier steps saw, for the step laws.
        seen_rec: [max_lines]Line = undefined,
        seen_rec_len: u32 = 0,
        seen_facts: [max_acts]T.Fact = undefined,
        seen_fact_len: u32 = 0,
        seen_opinions: [max_acts]?T.FactOpinion = @splat(null),
        receipts: [max_cps][max_cps]?ActSet = @splat(@splat(null)),
        cov: Coverage = .{},
        step: u64 = 0,

        pub fn init(gpa: std.mem.Allocator, opts: Options) !*Self {
            std.debug.assert(opts.ring >= 1 and opts.ring <= max_ring);
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            const m = try gpa.create(M);
            errdefer gpa.destroy(m);
            const once = try gpa.create(M);
            errdefer gpa.destroy(once);
            self.* = .{ .m = m, .once = once, .opts = opts };
            try self.m.init(root_dev, 0);
            try self.once.init(root_dev, 0);
            self.rec[0] = .add;
            // The helper puts a value in each run's launch; the launches are reported first.
            for ([_]*M{ self.m, self.once }) |x| {
                try x.procs.launch(run_a, "A", "value-of-a");
                try x.procs.launch(run_b, "B", "value-of-b");
            }
            try self.launch(100, "/usr/local/bin/silo-run\x00--token\x00value-of-a\x00A\x00sh\x00");
            try self.launch(200, "/usr/local/bin/silo-run\x00--token\x00value-of-b\x00B\x00sh\x00");
            try self.both("drained", .{ self.m.count(), self.kq });
            self.window_lo = self.kq;
            return self;
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.destroy(self.once);
            gpa.destroy(self.m);
            gpa.destroy(self);
        }

        /// Gives `m` and its twin the same input.
        fn both(self: *Self, comptime name: []const u8, args: anytype) !void {
            _ = try @call(.auto, @field(M, name), .{self.m} ++ args);
            _ = try @call(.auto, @field(M, name), .{self.once} ++ args);
        }

        fn launch(self: *Self, pser: T.Serial, argv: []const u8) !void {
            try self.both("report", .{T.Report{ .count = self.m.count(), .n = self.kq, .pser = 1, .body = .{ .fork = .{ .child = pser } } }});
            self.kq += 1;
            try self.both("report", .{T.Report{ .count = self.m.count(), .n = self.kq, .pser = pser, .body = .{ .exec = .{ .argv = try .of(argv) } } }});
            self.kq += 1;
        }

        // --- guards ------------------------------------------------------------------------

        /// The guest runs except while a restore pauses it; it runs on past a checkpoint's
        /// moment.
        fn guestRuns(self: *const Self) bool {
            return switch (self.op) {
                .none, .cp => true,
                .restore => false,
            };
        }

        /// Acts made before the moment of the checkpoint under way: their facts land before its
        /// line, and the facts of later ones wait for it.
        fn momentActs(self: *const Self) ?u8 {
            return switch (self.op) {
                .cp => |c| self.cps[c].acts,
                .none, .restore => null,
            };
        }

        fn mayDeliver(self: *const Self, act: u8) bool {
            const before = self.momentActs() orelse return true;
            return act < before;
        }

        fn flushedBefore(self: *const Self, acts: u8) bool {
            for (self.inflight[0..self.inflight_len]) |a| if (a < acts) return false;
            for (self.ninflight[0..self.ninflight_len]) |a| if (a < acts) return false;
            for (self.lostf[0..self.lostf_len]) |a| if (a < acts) return false;
            return true;
        }

        fn flushed(self: *const Self) bool {
            return self.inflight_len == 0 and self.ninflight_len == 0 and self.lostf_len == 0;
        }

        pub fn enabled(self: *const Self, a: Action) bool {
            return switch (a) {
                .write => |w| self.guestRuns() and self.act_len < max_acts and (!w.hidden or w.run == run_b),
                .udp, .create => self.guestRuns() and self.act_len < max_acts,
                .chmod => |c| self.guestRuns() and self.act_len < max_acts and self.isFile(c.target, true),
                .link => |l| self.guestRuns() and self.act_len < max_acts and self.isFile(l.target, true) and self.acts[l.target].links < 2,
                .share => |sh| self.guestRuns() and self.act_len < max_acts and self.isFile(sh.target, false) and self.acts[sh.target].run != sh.run and
                    (!sh.hidden or sh.run == run_b),
                // A raw write over a block whose writeback has not landed leaves the write's
                // account open, and every later write of the file shared with it; the matcher's
                // tests hold that case, and here a raw write comes after the file's facts landed.
                .raw => |t| self.guestRuns() and self.act_len < max_acts and self.raws < self.opts.max_raws and
                    self.isFile(t, false) and self.allLanded(self.acts[t].key),
                // As for `raw`: a raw write is spent on the first commit after it that touches its
                // block, so it comes after the file's facts landed.
                .meta => |t| self.guestRuns() and self.act_len < max_acts and self.raws < self.opts.max_raws and
                    self.isFile(t, true) and self.allLanded(self.acts[t].key),
                .sync => |t| self.guestRuns() and self.syncs < self.opts.max_syncs and self.isFile(t, false),
                .touch => self.guestRuns() and self.touches < self.opts.max_touches,
                .claim => |i| self.guestRuns() and self.claims < self.opts.max_claims and i < self.act_len and
                    self.acts[i].run == run_a and !self.acts[i].kind.boundary() and self.hist.isSet(i),
                .flood => self.guestRuns() and self.floods < self.opts.max_floods,
                .drain => self.up and self.ring_len > 0,
                .emit_fact => self.up and self.inflight_len > 0 and self.mayDeliver(self.inflight[0]),
                .emit_net => self.up and self.ninflight_len > 0 and self.mayDeliver(self.ninflight[0]),
                .reconcile => self.up and self.lostf_len > 0 and self.mayDeliver(self.lostf[0]),
                .decide => self.up,
                .cp_moment => self.up and self.op == .none and self.cp_len < max_cps,
                .cp_line => switch (self.op) {
                    .cp => |c| self.up and self.flushedBefore(self.cps[c].acts),
                    .none, .restore => false,
                },
                .restore_begin => |t| self.up and self.op == .none and self.restores < self.opts.max_restores and
                    t < self.cp_len and self.cps[t].taken_line != null and self.cp_len < max_cps,
                .restore_save => switch (self.op) {
                    .restore => |r| self.up and !r.saved and self.flushed(),
                    .none, .cp => false,
                },
                .restore_commit => switch (self.op) {
                    .restore => |r| self.up and r.saved and self.flushed() and self.ring_len == 0,
                    .none, .cp => false,
                },
                .crash => self.up and self.crashes < self.opts.max_crashes and
                    (self.op != .none or self.inflight_len > 0 or self.ring_len > 0),
                .restart => !self.up,
            };
        }

        /// Whether act `i` made a file of the branch the computer is on: a `write` act, or with
        /// `created` a `create` act too.
        fn isFile(self: *const Self, i: u8, created: bool) bool {
            if (i >= self.act_len or !self.hist.isSet(i)) return false;
            return switch (self.acts[i].kind) {
                .write => true,
                .create => created,
                .tcp, .udp, .chmod, .link, .share, .raw, .meta => false,
            };
        }

        fn allLanded(self: *const Self, key: u64) bool {
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key == key and !o.kind.boundary() and self.hist.isSet(oi) and o.fact == null) return false;
            }
            return true;
        }

        // --- steps -------------------------------------------------------------------------

        /// The kernel puts a report in the ring, or counts it lost when the ring is full. Either
        /// way it takes a number.
        fn emit(self: *Self, act: ?u8, run: T.RunId, body: T.Body) bool {
            const n = self.kq;
            self.kq += 1;
            if (self.ring_len < self.opts.ring) {
                self.ring[self.ring_len] = .{ .act = act, .run = run, .n = n, .body = body };
                self.ring_len += 1;
                return true;
            }
            self.losses[self.loss_len] = n;
            self.loss_counts[self.loss_len] = self.m.count();
            self.loss_rings[self.loss_len] = T.Ring.of(body);
            self.loss_len += 1;
            self.cov.lost_reports += 1;
            return false;
        }

        /// What the helper tells the matcher whenever the engine runs: the losses the ring
        /// counted, how far the ring is drained, and how far the disk source delivered.
        fn helper(self: *Self) !void {
            while (self.losses_told < self.loss_len) : (self.losses_told += 1) {
                try self.both("lost", .{ self.loss_counts[self.losses_told], self.loss_rings[self.losses_told], self.losses[self.losses_told], 1 });
            }
            const through = if (self.ring_len > 0) self.ring[0].n else self.kq;
            try self.both("drained", .{ self.m.count(), through });
            // The disk source and the comparer have delivered every commit below the oldest one
            // still in flight or lost.
            var next = self.tx;
            for (self.inflight[0..self.inflight_len]) |a| next = @min(next, self.acts[a].tid);
            for (self.lostf[0..self.lostf_len]) |a| next = @min(next, self.acts[a].tid);
            try self.both("delivered", .{ self.m.count(), next - 1 });
        }

        fn fileKey(key: u64) T.FileKey {
            return .{ .dev = root_dev, .ino = key, .gen = 1 };
        }

        fn udpFlow(key: u64) T.Flow {
            return .{ .src = 0xffff_c0a8_7f02, .sport = @intCast(key), .dst = server, .dport = 53 };
        }

        fn entryOf(parent: u64, n: u64) !T.Entry {
            var buf: [24]u8 = undefined;
            return .{ .parent = parent, .name = try .of(try std.fmt.bufPrint(&buf, "f{d}", .{n})) };
        }

        fn modeOf(tid: T.Tid) u16 {
            return if (tid % 2 == 0) 0o600 else 0o640;
        }

        /// A new act of `run` on `key`: a new transaction for a file, a new line for the boundary.
        fn newAct(self: *Self, run: T.RunId, kind: Kind, key: u64, hidden: bool, target: ?u8) u8 {
            const i = self.act_len;
            self.acts[i] = .{ .run = run, .key = key, .tid = self.tx, .hidden = hidden, .kind = kind, .target = target, .lo = self.window_lo };
            self.act_len += 1;
            if (self.momentActs() != null) self.cov.acts_past_a_moment += 1;
            self.hist.set(i);
            const act = &self.acts[i];
            act.lifecycle_gap = self.lifecycleLossSeen();
            if (!kind.boundary()) {
                for (self.said[0..self.said_len]) |x| {
                    if (x.count == self.m.count() and x.key == key and act.tid + 1 >= x.tid and act.tid <= x.reach) {
                        act.said_by |= @as(u8, 1) << @intCast(x.run);
                        if (x.run != run) act.claimed = true;
                    }
                }
            }
            if (run == run_a) {
                for (self.touched_at[0..self.touched_len]) |t| {
                    if (self.m.counts.visible(self.m.count(), t.count, t.n)) act.touched = true;
                }
            }
            if (kind.boundary()) {
                self.boundary += 1;
                act.boundary_n = self.boundary;
                self.ninflight[self.ninflight_len] = i;
                self.ninflight_len += 1;
            } else {
                self.tx += 1;
                self.inflight[self.inflight_len] = i;
                self.inflight_len += 1;
            }
            return i;
        }

        /// Whether the lifecycle ring lost a report in the past of the branch the computer is on.
        fn lifecycleLossSeen(self: *const Self) bool {
            for (self.losses[0..self.loss_len], self.loss_counts[0..self.loss_len], self.loss_rings[0..self.loss_len]) |n, c, ring| {
                switch (ring) {
                    .lifecycle => if (self.m.counts.visible(self.m.count(), c, n)) return true,
                    .act => {},
                }
            }
            return false;
        }

        /// A report of `run` about `key`, naming transaction `tid`, reached the ring: every act of
        /// another run on that file in the transactions its account can reach, from the one
        /// before to `reach`, is claimed.
        fn claimOthers(self: *Self, run: T.RunId, key: u64, tid: T.Tid, reach: T.Tid) void {
            if (self.said_len < self.said.len) {
                self.said[self.said_len] = .{ .count = self.m.count(), .run = run, .key = key, .tid = tid, .reach = reach };
                self.said_len += 1;
            }
            for (self.acts[0..self.act_len], 0..) |*o, oi| {
                if (o.key != key or o.kind.boundary() or !self.hist.isSet(oi)) continue;
                if (o.tid + 1 >= tid and o.tid <= reach) {
                    o.said_by |= @as(u8, 1) << @intCast(run);
                    if (o.run != run) o.claimed = true;
                }
            }
        }

        /// How far the account of a report naming `tid` reaches: the commits within a write's
        /// window by their times, and a create's.
        fn reachOf(tid: T.Tid) T.Tid {
            return tid + @as(T.Tid, @intCast(matcher.match.write_window_ns / commit_ns)) + matcher.match.create_window;
        }

        /// When commit `tid` committed: a restore takes transactions back, and their times with
        /// them.
        fn timeOf(tid: T.Tid) u64 {
            return @as(u64, tid) * commit_ns;
        }

        /// The first block of the filesystem's own, past every file's data block.
        fn inodeBlock(key: u64) u64 {
            return (1 << 20) + key;
        }

        /// Emits the report of act `i`, unless it is hidden.
        fn report(self: *Self, i: u8, body: T.Body) void {
            const act = &self.acts[i];
            if (act.hidden) return;
            if (self.emit(i, act.run, body)) {
                self.claimOthers(act.run, act.key, act.tid, reachOf(act.tid));
            } else act.lost = true;
        }

        fn append(self: *Self, l: Line) void {
            self.rec[self.rec_len] = l;
            self.rec_len += 1;
        }

        /// A fact lands in the record, with the count the helper has open and its mark.
        fn deliverFact(self: *Self, a: u8) !void {
            const act = &self.acts[a];
            const index = self.m.fact_len;
            const line: u64 = self.rec_len;
            const key = fileKey(act.key);
            switch (act.kind) {
                .tcp => {
                    try self.both("connection", .{ self.m.count(), self.kq, line, T.Connection{
                        .proto = .tcp,
                        .flow = .{ .dst = server, .dport = 443 },
                        .isn = @intCast(act.key),
                        .boundary_n = act.boundary_n,
                    } });
                    self.cov.net_facts += 1;
                },
                .udp => {
                    try self.both("connection", .{ self.m.count(), self.kq, line, T.Connection{ .proto = .udp, .flow = udpFlow(act.key), .boundary_n = act.boundary_n } });
                    self.cov.udp_facts += 1;
                },
                .write, .share, .raw => {
                    var f: T.FileFact = .{ .op = .write, .file = key };
                    f.ranges[0] = .{ .start = act.key, .len = 1 };
                    f.range_count = 1;
                    try self.both("commitTimed", .{ self.m.count(), act.tid, timeOf(act.tid), self.kq, line, &[_]T.FileFact{f} });
                },
                .create => try self.both("commitTimed", .{ self.m.count(), act.tid, timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entryOf(2, act.key) }} }),
                .chmod => try self.both("commitTimed", .{ self.m.count(), act.tid, timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .change, .file = key, .what = .{ .mode = true }, .mode = modeOf(act.tid) }} }),
                .link => try self.both("commitTimed", .{ self.m.count(), act.tid, timeOf(act.tid), self.kq, line, &[_]T.FileFact{.{ .op = .link, .file = key, .entry = try entryOf(3, act.tid) }} }),
                .meta => {
                    var f: T.FileFact = .{ .op = .change, .file = key, .what = .{ .mode = true }, .mode = 0o4777, .metadata = true };
                    f.ranges[0] = .{ .start = inodeBlock(act.key), .len = 1 };
                    f.range_count = 1;
                    try self.both("commitTimed", .{ self.m.count(), act.tid, timeOf(act.tid), self.kq, line, &[_]T.FileFact{f} });
                    self.cov.metadata_raws += 1;
                },
            }
            act.fact = index;
            self.append(.{ .fact = a });
        }

        fn takeCp(self: *Self) u8 {
            const c = self.cp_len;
            self.cps[c] = .{
                .par = self.at,
                .hist = self.hist,
                .gk = self.gk,
                .kq = self.kq,
                .tx = self.tx,
                .moment = .{ .count = self.m.count(), .kernel = self.kq, .kernel_at_line = self.kq, .commit = self.tx - 1, .boundary = self.boundary },
                .acts = self.act_len,
            };
            self.cp_len += 1;
            self.window_lo = self.kq;
            return c;
        }

        fn writeCpLine(self: *Self, c: u8) !void {
            self.cps[c].moment.kernel_at_line = self.kq;
            self.cps[c].taken_line = self.rec_len;
            self.append(.{ .cp = .{ .cp = c, .taken = true } });
            self.at = c;
            try self.both("checkpoint", .{self.cps[c].moment});
        }

        fn popFront(list: []u8, len: *u32) u8 {
            const x = list[0];
            std.mem.copyForwards(u8, list[0 .. len.* - 1], list[1..len.*]);
            len.* -= 1;
            return x;
        }

        pub fn apply(self: *Self, a: Action) !void {
            self.step += 1;
            if (self.up) try self.helper();
            switch (a) {
                .write => |w| {
                    const i = self.newAct(w.run, if (w.net) .tcp else .write, self.gk, w.hidden, null);
                    self.gk += 1;
                    const act = &self.acts[i];
                    self.report(i, if (w.net)
                        .{ .tcp_syn = .{ .flow = .{ .dst = server, .dport = 443 }, .isn = @intCast(act.key) } }
                    else
                        .{ .write = .{ .file = fileKey(act.key), .tid = act.tid } });
                },
                .udp => |run| {
                    const i = self.newAct(run, .udp, self.gk, false, null);
                    self.gk += 1;
                    self.report(i, .{ .udp_send = .{ .flow = udpFlow(self.acts[i].key) } });
                },
                .create => |run| {
                    const i = self.newAct(run, .create, self.gk, false, null);
                    self.gk += 1;
                    const act = &self.acts[i];
                    self.report(i, .{ .name = .{ .op = .create, .file = fileKey(act.key), .tid = act.tid, .entry = try entryOf(2, act.key) } });
                    self.cov.creates += 1;
                },
                .chmod => |c| {
                    const i = self.newAct(c.run, .chmod, self.acts[c.target].key, false, c.target);
                    const act = &self.acts[i];
                    self.report(i, .{ .setattr = .{ .file = fileKey(act.key), .tid = act.tid, .mode = modeOf(act.tid) } });
                    self.cov.chmods += 1;
                },
                .link => |l| {
                    self.acts[l.target].links += 1;
                    const i = self.newAct(l.run, .link, self.acts[l.target].key, false, l.target);
                    const act = &self.acts[i];
                    self.report(i, .{ .name = .{ .op = .link, .file = fileKey(act.key), .tid = act.tid, .entry = try entryOf(3, act.tid) } });
                    self.cov.links += 1;
                },
                .share => |sh| {
                    const i = self.newAct(sh.run, .share, self.acts[sh.target].key, sh.hidden, sh.target);
                    const act = &self.acts[i];
                    self.report(i, .{ .write = .{ .file = fileKey(act.key), .tid = act.tid } });
                    self.cov.shares += 1;
                    if (sh.hidden) self.cov.hidden_shares += 1;
                },
                .raw => |t| {
                    const key = self.acts[t].key;
                    const body: T.Body = .{ .blkwrite = .{ .offset = key * T.block_size, .len = T.block_size } };
                    const i = self.newAct(run_b, .raw, key, false, t);
                    self.report(i, body);
                    self.raws += 1;
                    self.cov.raws += 1;
                },
                .meta => |t| {
                    const key = self.acts[t].key;
                    const body: T.Body = .{ .blkwrite = .{ .offset = inodeBlock(key) * T.block_size, .len = T.block_size } };
                    const i = self.newAct(run_b, .meta, key, true, t);
                    // Not `report`: the act is hidden, yet the raw write is in the ring.
                    _ = self.emit(i, run_b, body);
                    self.raws += 1;
                },
                .sync => |t| {
                    const target = &self.acts[t];
                    // The transaction the fsync commits is the last one begun.
                    const body: T.Body = .{ .sync = .{ .file = fileKey(target.key), .next_tid = self.tx - 1, .head = self.kq } };
                    // A sync stretches the accounts of the writes before it to the transaction it
                    // committed.
                    if (self.emit(null, target.run, body)) self.claimOthers(target.run, target.key, 0, @max(self.tx, reachOf(self.tx)));
                    self.syncs += 1;
                    self.cov.syncs += 1;
                },
                .touch => {
                    const n = self.kq;
                    if (self.emit(null, run_b, .{ .touch = .{ .target = pserOf(run_a) } })) {
                        self.touched_at[self.touched_len] = .{ .count = self.m.count(), .n = n };
                        self.touched_len += 1;
                    }
                    self.touches += 1;
                    self.cov.touches += 1;
                },
                .claim => |i| {
                    const target = &self.acts[i];
                    const body: T.Body = .{ .write = .{ .file = fileKey(target.key), .tid = target.tid } };
                    if (self.emit(i, run_b, body)) {
                        target.claimed = true;
                        self.claimOthers(run_b, target.key, target.tid, reachOf(target.tid));
                    }
                    self.claims += 1;
                    self.cov.claims += 1;
                },
                .flood => {
                    _ = self.emit(null, run_b, .{ .connect = .{ .proto = .udp, .flow = .{ .dst = server, .dport = 9 } } });
                    self.floods += 1;
                },
                .drain => {
                    const it = self.ring[0];
                    std.mem.copyForwards(Item, self.ring[0 .. self.ring_len - 1], self.ring[1..self.ring_len]);
                    self.ring_len -= 1;
                    try self.both("report", .{T.Report{ .count = self.m.count(), .n = it.n, .pser = pserOf(it.run), .body = it.body }});
                    if (it.act) |i| self.acts[i].drained_by |= @as(u8, 1) << @intCast(it.run);
                    try self.helper();
                },
                .emit_fact => try self.deliverFact(popFront(&self.inflight, &self.inflight_len)),
                .emit_net => try self.deliverFact(popFront(&self.ninflight, &self.ninflight_len)),
                .reconcile => {
                    try self.deliverFact(popFront(&self.lostf, &self.lostf_len));
                    self.cov.reconciled += 1;
                },
                .decide => _ = try self.m.decide(),
                .cp_moment => self.op = .{ .cp = self.takeCp() },
                .cp_line => {
                    try self.writeCpLine(self.op.cp);
                    self.op = .none;
                },
                .restore_begin => |t| {
                    self.op = .{ .restore = .{ .to = t, .saved = false } };
                    self.restores += 1;
                },
                .restore_save => {
                    // The guest is paused: the moment and the line are one.
                    try self.writeCpLine(self.takeCp());
                    self.op.restore.saved = true;
                },
                .restore_commit => {
                    const t = self.op.restore.to;
                    const cp = &self.cps[t];
                    // The paused guest's last transaction, which the helper saw delivered.
                    try self.both("restore", .{ cp.moment, self.kq, self.tx - 1 });
                    self.hist = cp.hist;
                    self.gk = cp.gk;
                    self.kq = cp.kq;
                    self.tx = cp.tx;
                    self.window_lo = cp.kq;
                    self.append(.{ .cp = .{ .cp = t, .taken = false } });
                    self.at = t;
                    self.op = .none;
                    self.cov.restores += 1;
                    try self.helper();
                },
                .crash => {
                    self.up = false;
                    self.crashes += 1;
                    self.cov.crashes += 1;
                    for (self.inflight[0..self.inflight_len]) |i| {
                        self.lostf[self.lostf_len] = i;
                        self.lostf_len += 1;
                    }
                    std.mem.sort(u8, self.lostf[0..self.lostf_len], {}, std.sort.asc(u8));
                    self.inflight_len = 0;
                },
                .restart => {
                    self.up = true;
                    if (self.lostf_len > 0) self.append(.gap);
                    try self.helper();
                },
            }
        }

        // --- laws --------------------------------------------------------------------------

        fn fail(law: Law, step: u64, comptime fmt: []const u8, args: anytype) Violation {
            var v: Violation = .{ .law = law, .step = step };
            const s = std.fmt.bufPrint(&v.detail, fmt, args) catch v.detail[0..];
            v.len = s.len;
            return v;
        }

        fn opinionOfAct(self: *const Self, a: u8) ?T.FactOpinion {
            const f = self.acts[a].fact orelse return null;
            return self.m.opinions.ofFact(f);
        }

        /// A lost lifecycle report before it, or a gap of the act ring in its true window: from
        /// the kernel number at the moment of the last
        /// checkpoint or restore before it to its fact's mark, in its fact's count.
        fn gapIn(self: *const Self, a: u8) bool {
            const act = &self.acts[a];
            const f = act.fact orelse return false;
            const fact = &self.m.facts[f];
            if (act.lifecycle_gap) return true;
            for (self.losses[0..self.loss_len], self.loss_counts[0..self.loss_len], self.loss_rings[0..self.loss_len]) |n, c, ring| {
                switch (ring) {
                    .act => if (c == fact.count and act.lo <= n and n < fact.mark) return true,
                    .lifecycle => {},
                }
            }
            return false;
        }

        /// A run is shown to have made an act only if its report about that act was drained.
        fn sound(self: *const Self, a: u8, o: T.FactOpinion) bool {
            return switch (o) {
                .matched => |run| (self.acts[a].drained_by | self.acts[a].said_by) & (@as(u8, 1) << @intCast(run)) != 0,
                .unattributed, .unverified_touched => true,
            };
        }

        fn segment(self: *const Self, t: u8, out: *ActSet, lines: *u32) void {
            const i = self.cps[t].taken_line orelse return;
            var start: u32 = 0;
            var k: u32 = i;
            while (k > 0) {
                k -= 1;
                switch (self.rec[k]) {
                    .add, .cp => {
                        start = k + 1;
                        break;
                    },
                    .fact, .gap => {},
                }
            }
            for (self.rec[start .. i + 1]) |l| switch (l) {
                .fact => |a| {
                    out.set(a);
                    lines.* += 1;
                },
                .add, .cp, .gap => {},
            };
        }

        /// The receipt from `from` to `to`, by the parents checkpoint lines name.
        fn receipt(self: *const Self, from: u8, to: u8, lines: *u32) ActSet {
            var set: ActSet = .empty;
            var cur: ?u8 = to;
            var hops: u32 = 0;
            while (cur) |c| : (hops += 1) {
                if (c == from or hops > max_cps) break;
                self.segment(c, &set, lines);
                cur = self.cps[c].par;
            }
            return set;
        }

        /// Checks every safety and step law, then remembers what it saw for the next step.
        pub fn check(self: *Self) ?Violation {
            const step = self.step;
            const m = self.m;
            // EpistemicSeparation.
            var in_rec: ActSet = .empty;
            for (self.rec[0..self.rec_len]) |l| switch (l) {
                .fact => |a| {
                    if (a >= self.act_len) return fail(.epistemic_separation, step, "a fact of no act", .{});
                    if (in_rec.isSet(a)) return fail(.epistemic_separation, step, "act {d} has two facts", .{a});
                    in_rec.set(a);
                },
                .add, .cp, .gap => {},
            };
            for (m.opinions.facts[m.fact_len..@min(m.fact_len + 8, m.opinions.facts.len)]) |o| {
                if (o != null) return fail(.epistemic_separation, step, "an opinion of no fact", .{});
            }
            for (0..self.act_len) |ii| {
                const a: u8 = @intCast(ii);
                const act = &self.acts[a];
                const o = self.opinionOfAct(a) orelse continue;
                if (act.kind == .meta and !o.eql(.{ .unattributed = .gap }))
                    return fail(.epistemic_separation, step, "act {d}, a raw write of an inode block, shown as {any}, not a gap", .{ a, o });
                if (act.lost and !o.eql(.{ .unattributed = .gap }))
                    return fail(.epistemic_separation, step, "act {d}'s report was lost and it is shown as {any}, not a gap", .{ a, o });
                if (!self.sound(a, o)) return fail(.epistemic_separation, step, "act {d} of run {d} shown as {any} with no report of that run about it", .{ a, act.run, o });
                if (o.eql(.{ .unattributed = .no_report }) and !act.hidden)
                    return fail(.epistemic_separation, step, "act {d} of run {d}, made in the open, shown as no report", .{ a, act.run });
            }
            // A fact, once in the matcher, never changes.
            for (self.seen_facts[0..self.seen_fact_len], 0..) |f, i| {
                if (!std.meta.eql(f, m.facts[i])) return fail(.epistemic_separation, step, "fact {d} changed", .{i});
            }
            // HonestAttributed, HonestExact, InnocentNotFramed.
            for (0..self.act_len) |ii| {
                const a: u8 = @intCast(ii);
                const act = &self.acts[a];
                const o = self.opinionOfAct(a) orelse continue;
                if (!act.hidden and !act.claimed) {
                    // A touched process's acts are unverified, never its run's.
                    const own: T.FactOpinion = if (act.touched) .unverified_touched else .{ .matched = act.run };
                    if (!o.eql(own) and !o.eql(.{ .unattributed = .gap }))
                        return fail(.honest_attributed, step, "act {d} ({t}) of run {d} shown as {any}", .{ a, act.kind, act.run, o });
                    if (!self.gapIn(a) and !o.eql(own))
                        return fail(.honest_exact, step, "act {d} ({t}) of run {d}, no gap in its window, shown as {any}", .{ a, act.kind, act.run, o });
                }
                if (act.run == run_b and o.eql(.{ .matched = run_a }))
                    return fail(.innocent_not_framed, step, "act {d} of the hostile run shown as the innocent run's", .{a});
            }
            // BooksBalance and ReceiptsStable, for every checkpoint and every one it leads from.
            for (0..self.cp_len) |tt| {
                const to: u8 = @intCast(tt);
                if (self.cps[to].taken_line == null) continue;
                var from: ?u8 = to;
                var hops: u32 = 0;
                while (from) |f| : (hops += 1) {
                    if (hops > max_cps) break;
                    var lines: u32 = 0;
                    const facts = self.receipt(f, to, &lines);
                    if (lines != facts.count()) return fail(.books_balance, step, "a fact twice in the receipt from {d} to {d}", .{ f, to });
                    var want = self.cps[to].hist;
                    var gone = self.cps[f].hist;
                    gone.toggleAll();
                    want.setIntersection(gone);
                    if (!facts.eql(want)) return fail(.books_balance, step, "the receipt from {d} to {d} holds other acts than those on the way", .{ f, to });
                    var it = facts.iterator(.{});
                    while (it.next()) |ai| {
                        const a: u8 = @intCast(ai);
                        if (self.opinionOfAct(a)) |o| {
                            if (!self.sound(a, o)) return fail(.books_balance, step, "act {d} in a receipt shown as {any} unsoundly", .{ a, o });
                        }
                    }
                    if (self.receipts[to][f]) |before| {
                        if (!before.eql(facts)) return fail(.receipts_stable, step, "the receipt from {d} to {d} changed", .{ f, to });
                    } else self.receipts[to][f] = facts;
                    from = self.cps[f].par;
                }
            }
            // AppendOnly.
            if (self.rec_len < self.seen_rec_len) return fail(.append_only, step, "the record shrank", .{});
            for (self.seen_rec[0..self.seen_rec_len], 0..) |l, i| {
                if (!std.meta.eql(l, self.rec[i])) return fail(.append_only, step, "record line {d} changed", .{i});
            }
            // OpinionsFinal.
            for (0..self.act_len) |ii| {
                const f = self.acts[ii].fact orelse continue;
                const now = m.opinions.ofFact(f);
                if (self.seen_opinions[f]) |was| {
                    const still = now orelse return fail(.opinions_final, step, "fact {d}'s opinion went away", .{f});
                    if (!still.eql(was)) return fail(.opinions_final, step, "fact {d}'s opinion changed", .{f});
                }
                self.seen_opinions[f] = now;
            }
            @memcpy(self.seen_rec[0..self.rec_len], self.rec[0..self.rec_len]);
            self.seen_rec_len = self.rec_len;
            const nf = @min(m.fact_len, max_acts);
            @memcpy(self.seen_facts[0..nf], m.facts[0..nf]);
            self.seen_fact_len = nf;
            return null;
        }

        /// What the engine does once the guest and the faults stop, in a fixed order: one step
        /// of progress, or null when there is none to make.
        fn progress(self: *const Self) ?Action {
            const order = [_]Action{ .restart, .drain, .reconcile, .emit_fact, .emit_net, .cp_line, .restore_save, .restore_commit };
            for (order) |a| if (self.enabled(a)) return a;
            if (!self.allDecided()) return .decide;
            return null;
        }

        fn allDecided(self: *const Self) bool {
            for (0..self.act_len) |ii| {
                if (self.opinionOfAct(@intCast(ii)) == null) return false;
            }
            return true;
        }

        /// The number of steps within which the liveness laws hold once the faults stop: a
        /// restart, every report drained, every fact delivered or given back, the operation's
        /// steps, then one decision.
        pub fn livenessBound(self: *const Self) u64 {
            return 1 + self.opts.ring + 2 * @as(u64, max_acts) + 3 + 1;
        }

        /// Runs the engine alone and checks `OpsFinish`, `AllMatched` and `AttributedIfNoFault`
        /// within their number.
        pub fn settle(self: *Self) !?Violation {
            const bound = self.livenessBound();
            var used: u64 = 0;
            while (self.progress()) |a| {
                if (used == bound) break;
                try self.apply(a);
                used += 1;
                if (self.check()) |v| return v;
            }
            if (try self.timeless()) |v| return v;
            if (self.op != .none) return fail(.ops_finish, self.step, "an operation still under way {d} steps after the faults stopped", .{bound});
            for (0..self.act_len) |ii| {
                const a: u8 = @intCast(ii);
                if (self.acts[a].fact == null) return fail(.all_matched, self.step, "act {d} has no fact {d} steps after the faults stopped", .{ a, bound });
                if (self.opinionOfAct(a) == null) return fail(.all_matched, self.step, "act {d} not matched yet {d} steps after the faults stopped", .{ a, bound });
            }
            if (self.opts.no_fault) {
                self.cov.no_fault_histories += 1;
                for (0..self.act_len) |ii| {
                    const a: u8 = @intCast(ii);
                    const o = self.opinionOfAct(a) orelse continue;
                    if (!o.eql(.{ .matched = self.acts[a].run }))
                        return fail(.attributed_if_no_fault, self.step, "act {d} of run {d} ends as {any} with no fault", .{ a, self.acts[a].run, o });
                }
            }
            for (0..self.act_len) |ii| {
                const o = self.opinionOfAct(@intCast(ii)) orelse continue;
                switch (o) {
                    .matched => self.cov.matched += 1,
                    .unattributed => |r| switch (r) {
                        .gap => self.cov.gap += 1,
                        .no_report => self.cov.no_report += 1,
                        .several_runs => self.cov.several_runs += 1,
                        .no_run, .serial_reused, .no_serial => {},
                    },
                    .unverified_touched => self.cov.unverified_touched += 1,
                }
            }
            return null;
        }

        /// `OpinionsTimeless`: `m`, which decided as it went, and the twin, which never did,
        /// each decide once more, then hold the same opinions.
        fn timeless(self: *Self) !?Violation {
            _ = try self.m.decide();
            _ = try self.once.decide();
            const m = self.m;
            for (0..m.fact_len) |i| {
                const a = m.opinions.ofFact(@intCast(i));
                const b = self.once.opinions.ofFact(@intCast(i));
                const same = if (a) |x| (if (b) |y| x.eql(y) else false) else b == null;
                if (!same) return fail(.opinions_timeless, self.step, "fact {d} is {any} deciding as it went, {any} deciding once", .{ i, a, b });
            }
            for (0..m.report_len) |j| {
                const a = m.opinions.ofReport(@intCast(j));
                const b = self.once.opinions.ofReport(@intCast(j));
                if (!std.meta.eql(a, b)) return fail(.opinions_timeless, self.step, "report {d} ({t}) is {any} deciding as it went, {any} deciding once", .{ j, m.reports[j].body, a, b });
            }
            return null;
        }

        fn ownerOf(self: *const Self, i: u8) T.RunId {
            return if (i < self.act_len) self.acts[i].run else run_a;
        }

        /// One random step the guards allow, or null when none is.
        fn randomAction(self: *const Self, r: std.Random) ?Action {
            var tries: u32 = 0;
            while (tries < 64) : (tries += 1) {
                const run: T.RunId = if (r.boolean()) run_a else run_b;
                const target = r.uintLessThan(u8, @max(self.act_len, 1));
                const a: Action = switch (r.uintLessThan(u8, 32)) {
                    0, 1 => .{ .write = .{ .run = run_a, .hidden = false, .net = false } },
                    2 => .{ .write = .{ .run = run_a, .hidden = false, .net = true } },
                    3 => .{ .write = .{ .run = run_b, .hidden = !self.opts.no_fault and r.boolean(), .net = false } },
                    4 => .{ .write = .{ .run = run_b, .hidden = false, .net = true } },
                    24 => .{ .udp = run },
                    25 => .{ .create = run },
                    // With no fault, a run changes only its own files: another run's report about
                    // a file is a claim.
                    26 => .{ .chmod = .{ .run = if (self.opts.no_fault) self.ownerOf(target) else run, .target = target } },
                    27 => .{ .link = .{ .run = if (self.opts.no_fault) self.ownerOf(target) else run, .target = target } },
                    28 => if (self.opts.no_fault) continue else .{ .share = .{ .run = run, .target = target, .hidden = run == run_b and r.boolean() } },
                    29 => if (self.opts.no_fault) continue else if (r.boolean()) .{ .raw = target } else .{ .meta = target },
                    30 => .{ .sync = target },
                    31 => if (self.opts.no_fault) continue else .touch,
                    5, 6 => if (self.opts.no_fault) continue else .{ .claim = r.uintLessThan(u8, @max(self.act_len, 1)) },
                    7 => if (self.opts.no_fault) continue else .flood,
                    8, 9, 10, 11 => .drain,
                    12 => .emit_fact,
                    13 => .emit_net,
                    14 => .reconcile,
                    15, 16 => .decide,
                    17 => .cp_moment,
                    18 => .cp_line,
                    19 => .{ .restore_begin = r.uintLessThan(u8, @max(self.cp_len, 1)) },
                    20 => if (r.boolean()) .restore_save else .restore_commit,
                    21 => if (self.opts.no_fault) continue else .crash,
                    22, 23 => .restart,
                    else => continue,
                };
                if (self.enabled(a)) return a;
            }
            return null;
        }

        /// A random history of at most `steps` steps from `seed`, then the engine alone.
        pub fn runRandom(self: *Self, seed: u64, steps: u64) !?Violation {
            var prng = std.Random.DefaultPrng.init(seed);
            const r = prng.random();
            var i: u64 = 0;
            while (i < steps) : (i += 1) {
                const a = self.randomAction(r) orelse break;
                try self.apply(a);
                if (self.check()) |v| return v;
            }
            return self.settle();
        }

        /// A history written out, then the engine alone.
        pub fn runScript(self: *Self, steps: []const Action) !?Violation {
            for (steps) |a| {
                if (!self.enabled(a)) return error.ScriptNotEnabled;
                try self.apply(a);
                if (self.check()) |v| return v;
            }
            return self.settle();
        }
    };
}

/// The options of a seed: one seed in four has no fault; one has every fault but a ring that
/// rarely fills, so what reports say is seldom hidden by a gap; the others a ring of one to three.
pub fn optionsOf(seed: u64) Options {
    return switch (seed % 4) {
        0 => .{ .ring = max_ring, .no_fault = true },
        1 => .{ .ring = max_ring },
        else => .{ .ring = @intCast(1 + seed % 4) },
    };
}

pub fn runSeed(comptime planted: Planted, gpa: std.mem.Allocator, seed: u64, steps: u64, cov: ?*Coverage) !?Violation {
    const w = try World(planted).init(gpa, optionsOf(seed));
    defer w.deinit(gpa);
    const v = try w.runRandom(seed, steps);
    if (cov) |c| c.add(w.cov);
    return v;
}

/// The trial's trace for each planted fault, on a ring of one.
pub fn script(p: Planted) []const Action {
    const a_file: Action = .{ .write = .{ .run = run_a, .hidden = false, .net = false } };
    const a_net: Action = .{ .write = .{ .run = run_a, .hidden = false, .net = true } };
    const b_hidden: Action = .{ .write = .{ .run = run_b, .hidden = true, .net = false } };
    return switch (p) {
        .none => &.{ .cp_moment, a_file, a_net, .cp_line, .emit_fact, .emit_net, .drain, .decide },
        // The moment; A writes a file (its report fills the ring) and opens a connection (its
        // report lost); the line; both facts land after it.
        .window_at_line => &.{ .cp_moment, a_file, a_net, .cp_line, .emit_fact, .emit_net, .drain, .decide },
        // A writes and B hides a write; their facts land undecided; a restore to the checkpoint
        // takes keys and numbers back; B hides a write again, and A's next write takes the key
        // and the number of B's first.
        .one_count_across_restore => &.{ .cp_moment, .cp_line, a_file, b_hidden, .drain, .emit_fact, .emit_fact, .{ .restore_begin = 0 }, .restore_save, .restore_commit, b_hidden, a_file, .drain, .decide },
        // A's report is still in the ring when its fact is decided.
        .opinion_before_drain => &.{ a_file, .emit_fact, .decide },
        // B hides a write; A's next report fills the ring and the one after is lost; B's fact,
        // with the gap in its window, is given to the run of the latest report.
        .smear_onto_latest_run => &.{ b_hidden, a_file, a_file, .emit_fact, .drain, .decide },
    };
}

pub fn runScript(comptime planted: Planted, gpa: std.mem.Allocator) !?Violation {
    const w = try World(planted).init(gpa, .{ .ring = 1 });
    defer w.deinit(gpa);
    return w.runScript(script(planted));
}

fn isCatcher(p: Planted, law: Law) bool {
    for (catchers(p)) |l| if (l == law) return true;
    return false;
}

pub const Found = struct { seed: u64, v: Violation };

/// The first seed from `first` whose random history breaks a law that catches the planted fault.
pub fn searchFault(comptime planted: Planted, gpa: std.mem.Allocator, first: u64, seeds: u64, steps: u64) !?Found {
    var seed = first;
    while (seed < first + seeds) : (seed += 1) {
        if (try runSeed(planted, gpa, seed, steps, null)) |v| {
            if (isCatcher(planted, v.law)) return .{ .seed = seed, .v = v };
        }
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const number = struct {
        fn of(a: []const [:0]const u8, i: usize, default: u64) u64 {
            if (a.len <= i) return default;
            return std.fmt.parseInt(u64, a[i], 10) catch usage();
        }
    }.of;
    const first = number(args, 1, 1);
    const seeds = number(args, 2, 64);
    const steps = number(args, 3, 400);
    if (seeds == 0 or steps == 0) usage();
    const gpa = init.gpa;

    var cov: Coverage = .{};
    var seed = first;
    while (seed < first + seeds) : (seed += 1) {
        if (try runSeed(.none, gpa, seed, steps, &cov)) |v| {
            std.debug.print("matcher-sim: seed {d}: {t} broken at step {d}: {s}\n", .{ seed, v.law, v.step, v.text() });
            std.process.exit(1);
        }
    }
    if (try runScript(.none, gpa)) |v| {
        std.debug.print("matcher-sim: the trial's trace broke {t} with no fault planted: {s}\n", .{ v.law, v.text() });
        std.process.exit(1);
    }
    std.debug.print("matcher-sim: seeds {d} to {d}, {d} steps each: every law held, the liveness laws within their number\n", .{ first, first + seeds - 1, steps });
    std.debug.print("matcher-sim: met {any}\n", .{cov});
    if (cov.hole()) |h| {
        std.debug.print("matcher-sim: the runs never met {s}, so they prove less than they say\n", .{h});
        std.process.exit(1);
    }

    var missed = false;
    inline for (comptime std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        if (try runScript(p, gpa)) |v| {
            const ok = v.law == catchers(p)[0];
            std.debug.print("matcher-sim: planted {t}: the trial's trace {s} {t} at step {d}: {s}\n", .{ p, if (ok) "caught by" else "broke only", v.law, v.step, v.text() });
            if (!ok) missed = true;
        } else {
            std.debug.print("matcher-sim: planted {t}: the trial's trace caught nothing\n", .{p});
            missed = true;
        }
        if (try searchFault(p, gpa, first, @max(seeds * 8, 512), steps)) |found| {
            std.debug.print("matcher-sim: planted {t}: random seed {d} caught by {t} at step {d}: {s}\n", .{ p, found.seed, found.v.law, found.v.step, found.v.text() });
        } else {
            std.debug.print("matcher-sim: planted {t}: no random history caught it\n", .{p});
            missed = true;
        }
    }
    if (missed) std.process.exit(1);
    std.debug.print("matcher-sim: every planted fault caught\n", .{});
}

fn usage() noreturn {
    std.debug.print("usage: matcher-sim [first seed] [seeds] [steps]\n", .{});
    std.process.exit(2);
}

const testing = std.testing;

test "fixed seeds hold every law" {
    var cov: Coverage = .{};
    var seed: u64 = 1;
    while (seed <= 24) : (seed += 1) {
        if (try runSeed(.none, testing.allocator, seed, 200, &cov)) |v| {
            std.debug.print("seed {d}: {t} at step {d}: {s}\n", .{ seed, v.law, v.step, v.text() });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(cov.no_fault_histories > 0);
    if (try runScript(.none, testing.allocator)) |v| {
        std.debug.print("the trial's trace: {t}: {s}\n", .{ v.law, v.text() });
        return error.TestUnexpectedResult;
    }
}

test "every planted fault is caught by its law on the trial's trace" {
    inline for (comptime std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        const v = (try runScript(p, testing.allocator)) orelse {
            std.debug.print("planted {t}: not caught\n", .{p});
            return error.TestUnexpectedResult;
        };
        testing.expectEqual(catchers(p)[0], v.law) catch |err| {
            std.debug.print("planted {t}: {s}\n", .{ p, v.text() });
            return err;
        };
    }
}

test "every planted fault is caught on random histories" {
    inline for (comptime std.enums.values(Planted)) |p| {
        if (p == .none) continue;
        if (try searchFault(p, testing.allocator, 1, 400, 200) == null) {
            std.debug.print("planted {t}: no random history caught it\n", .{p});
            return error.TestUnexpectedResult;
        }
    }
}
