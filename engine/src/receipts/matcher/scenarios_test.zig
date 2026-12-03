//! The synthetic runs of `research/2026-12-01-vm-kernel-wave2-counter-audit/poc/matcher`
//! (M1 to M12; the audit has no M5) and Track 7's control, each with the verdict the rules
//! expect, then the cases the decision and the trial `MatcherRing` add: `ptrace`, UDP by source
//! port, overlayfs copy-up, restores, the window from the moment, and "not matched yet".
//!
//! Every case has two runs: process 100 launches run A, process 200 run B. The kernel numbers
//! every report in order; a fact's mark is the kernel's next number when the fact is delivered.

const std = @import("std");
const types = @import("types.zig");
const match = @import("match.zig");

const testing = std.testing;
const FileFact = types.FileFact;
const FileKey = types.FileKey;
const Body = types.Body;
const FactOpinion = types.FactOpinion;

const root_dev: u32 = 0xFD00001;
const vda_offset: u64 = 1048576;
const run_a: types.RunId = 1;
const run_b: types.RunId = 2;
const value_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const value_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const notes: FileKey = .{ .dev = root_dev, .ino = 1000, .gen = 7 };

fn ip4(a: u8, b: u8, c: u8, d: u8) u128 {
    return 0xffff_0000_0000 | (@as(u128, a) << 24) | (@as(u128, b) << 16) | (@as(u128, c) << 8) | d;
}

fn World(comptime planted: match.Planted) type {
    return struct {
        const Self = @This();
        const M = match.MatcherOf(planted);

        m: *M,
        n: types.Number = 0,
        line: u64 = 0,
        /// The first fact's index of each commit or connection given, for the checks.
        given: [64]u32 = undefined,
        given_len: u32 = 0,

        fn init() !Self {
            const m = try testing.allocator.create(M);
            errdefer testing.allocator.destroy(m);
            try m.init(root_dev, vda_offset);
            var w: Self = .{ .m = m };
            try m.procs.launch(run_a, "A", value_a);
            try m.procs.launch(run_b, "B", value_b);
            try w.launch(100, "A", value_a);
            try w.launch(200, "B", value_b);
            return w;
        }

        fn deinit(self: *Self) void {
            testing.allocator.destroy(self.m);
        }

        fn launch(self: *Self, pser: types.Serial, name: []const u8, value: []const u8) !void {
            try self.rep(1, .{ .fork = .{ .child = pser } });
            var buf: [128]u8 = undefined;
            const argv = try std.fmt.bufPrint(&buf, "/usr/local/bin/silo-run\x00--token\x00{s}\x00{s}\x00sh\x00", .{ value, name });
            try self.rep(pser, .{ .exec = .{ .argv = try .of(argv) } });
        }

        /// A report, drained at once.
        fn rep(self: *Self, pser: types.Serial, body: Body) !void {
            try self.m.report(.{ .count = self.m.count(), .n = self.n, .pser = pser, .body = body });
            self.n += 1;
            try self.m.drained(self.m.count(), self.n);
        }

        /// A report the full ring lost: it takes a number, and the gap shows.
        fn lostOne(self: *Self, ring: types.Ring) !void {
            try self.m.lost(self.m.count(), ring, self.n, 1);
            self.n += 1;
            try self.m.drained(self.m.count(), self.n);
        }

        /// A report of the lifecycle ring (fork, exec, exit, ptrace) the ring lost.
        fn lostLifecycle(self: *Self) !void {
            try self.lostOne(.lifecycle);
        }

        /// A report of the act ring (files, sockets) the ring lost.
        fn lostAct(self: *Self) !void {
            try self.lostOne(.act);
        }

        fn commit(self: *Self, tid: types.Tid, facts: []const FileFact) !u32 {
            const first = self.m.fact_len;
            try self.m.commit(self.m.count(), tid, self.n, self.line, facts);
            try self.m.delivered(self.m.count(), tid);
            self.line += facts.len;
            _ = try self.m.decide();
            return first;
        }

        /// A commit the disk source read the time of, in nanoseconds of the guest's clock.
        fn commitAt(self: *Self, tid: types.Tid, time: u64, facts: []const FileFact) !u32 {
            const first = self.m.fact_len;
            try self.m.commitTimed(self.m.count(), tid, time, self.n, self.line, facts);
            try self.m.delivered(self.m.count(), tid);
            self.line += facts.len;
            _ = try self.m.decide();
            return first;
        }

        fn conn(self: *Self, c: types.Connection) !u32 {
            const first = self.m.fact_len;
            try self.m.connection(self.m.count(), self.n, self.line, c);
            self.line += 1;
            _ = try self.m.decide();
            return first;
        }

        fn expect(self: *Self, fact: u32, want: FactOpinion) !void {
            const got = self.m.opinions.ofFact(fact) orelse {
                std.debug.print("fact {d}: not matched yet, wanted {any}\n", .{ fact, want });
                return error.TestExpectedEqual;
            };
            if (!got.eql(want)) {
                std.debug.print("fact {d}: {any}, wanted {any}\n", .{ fact, got, want });
                return error.TestExpectedEqual;
            }
        }
    };
}

const W = World(.none);

fn write(file: FileKey, tid: types.Tid) Body {
    return .{ .write = .{ .file = file, .tid = tid } };
}

fn raw(block: u64) Body {
    return .{ .blkwrite = .{ .offset = vda_offset + block * types.block_size, .len = types.block_size } };
}

fn wfact(file: FileKey, block: u64) FileFact {
    var f: FileFact = .{ .op = .write, .file = file };
    f.ranges[0] = .{ .start = block, .len = 1 };
    f.range_count = 1;
    return f;
}

fn entry(parent: u64, name: []const u8) !types.Entry {
    return .{ .parent = parent, .name = try types.Name.of(name) };
}

test "M1: a raw write to a block of a file run A wrote once is B's, never A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, raw(5000));
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c50, .{ .matched = run_b });
}

test "M2: a new file's data lands as a change of blocks; a later raw write is B's" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2000, .gen = 9 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 10, .entry = try entry(500, "new.bin") } });
    try w.rep(100, write(key, 10));
    const c10 = try w.commit(10, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entry(500, "new.bin") }});
    const c11 = try w.commit(11, &.{.{ .op = .change, .file = key, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 4096 }});
    try w.rep(200, raw(6000));
    const c50 = try w.commit(50, &.{wfact(key, 6000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c11, .{ .matched = run_a });
    try w.expect(c50, .{ .matched = run_b });
}

test "M3: B's raw write lands before A's writeback; neither takes the other's commit" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.rep(200, raw(5000));
    const c10 = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644, .size = 8192 }});
    const c11 = try w.commit(11, &.{wfact(notes, 5000)});
    const c16 = try w.commit(16, &.{wfact(notes, 5001)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c11, .{ .matched = run_b });
    try w.expect(c16, .{ .matched = run_a });
}

test "M4: an append whose data lands at a later writeback is A's in both commits" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .mtime = true }, .mode = 0o644, .size = 12288 }});
    const c16 = try w.commit(16, &.{wfact(notes, 5002)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c16, .{ .matched = run_a });
}

test "M6: overlayfs copy-up writes the data with no write report; the creator's report accounts for it" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 3000, .gen = 4 };
    try w.rep(200, .{ .name = .{ .op = .create, .file = key, .tid = 20, .entry = try entry(600, "copied.bin") } });
    try w.rep(200, .{ .setattr = .{ .file = key, .tid = 20, .mode = 0o600 } });
    const c20 = try w.commit(20, &.{.{ .op = .create, .file = key, .mode = 0o600, .entry = try entry(600, "copied.bin") }});
    const c21 = try w.commit(21, &.{.{ .op = .change, .file = key, .what = .{ .size = true, .blocks = true }, .mode = 0o600, .size = 100000 }});
    try w.expect(c20, .{ .matched = run_b });
    try w.expect(c21, .{ .matched = run_b });
}

test "M7: B writes A's file 20 transactions later; the later commit is B's alone" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, write(notes, 30));
    const c32 = try w.commit(32, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c32, .{ .matched = run_b });
}

fn udpCase(nat: bool) !void {
    var w = try W.init();
    defer w.deinit();
    const dns = ip4(1, 1, 1, 1);
    try w.rep(100, .{ .connect = .{ .proto = .udp, .flow = .{ .dst = dns, .dport = 53 } } });
    try w.rep(200, .{ .fork = .{ .child = 300 } });
    const src: u128 = if (nat) ip4(172, 17, 0, 2) else ip4(192, 168, 127, 2);
    const sport: u16 = if (nat) 5353 else 41000;
    try w.rep(300, .{ .udp_send = .{ .flow = .{ .src = src, .sport = sport, .dst = dns, .dport = 53 } } });
    const seen: types.Flow = .{ .src = ip4(192, 168, 127, 2), .sport = 41000, .dst = dns, .dport = 53 };
    try w.rep(0, .{ .egress = .{ .proto = .udp, .flow = seen, .original_sport = sport } });
    const f = try w.conn(.{ .proto = .udp, .flow = seen, .boundary_n = 1 });
    try w.expect(f, .{ .matched = run_b });
}

test "M8: UDP is joined by source port: B's unconnected send to a server A connect()ed is B's" {
    try udpCase(false);
}

test "M9: the same behind Docker's translation, by the original source port" {
    try udpCase(true);
}

test "M10: a serial given twice names no one process from the second fork on" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, .{ .fork = .{ .child = 100 } });
    try w.rep(100, write(notes, 60));
    const c60 = try w.commit(60, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c60, .{ .unattributed = .serial_reused });
}

test "M11: an exec that names silo-run with no value the helper put in starts nothing" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, .{ .fork = .{ .child = 300 } });
    try w.rep(300, .{ .exec = .{ .argv = try .of("/bin/true\x00/tmp/silo-run\x00A\x00") } });
    try w.rep(300, write(notes, 70));
    const c70 = try w.commit(70, &.{wfact(notes, 5000)});
    try w.expect(c70, .{ .matched = run_b });
}

test "M12: A's launch value read and exec'd again by B starts nothing: a value is spent once" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, .{ .fork = .{ .child = 300 } });
    try w.rep(300, .{ .exec = .{ .argv = try .of("/usr/local/bin/silo-run\x00--token\x00" ++ value_a ++ "\x00A\x00sh\x00") } });
    try w.rep(300, write(notes, 70));
    const c70 = try w.commit(70, &.{wfact(notes, 5000)});
    try w.expect(c70, .{ .matched = run_b });
    try testing.expectEqual(@as(u32, 1), w.m.procs.forged);
}

test "Track 7's control: a raw write to a file no run wrote is the raw writer's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(5000));
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c50, .{ .matched = run_b });
}

test "a hidden write: a fact no report accounts for, with no gap, is unattributed: no report" {
    var w = try W.init();
    defer w.deinit();
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c50, .{ .unattributed = .no_report });
    var u: FileFact = .{ .op = .unowned };
    u.ranges[0] = .{ .start = 9000, .len = 1 };
    u.range_count = 1;
    const c51 = try w.commit(51, &.{u});
    try w.expect(c51, .{ .unattributed = .no_report });
}

test "two runs write one file in one transaction: several runs, never split" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.rep(200, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .unattributed = .several_runs });
}

test "ptrace: a process touched by another makes its later facts unverified, never its run's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, .{ .touch = .{ .target = 100 } });
    try w.rep(100, write(notes, 20));
    const c20 = try w.commit(20, &.{wfact(notes, 5001)});
    // A child made after the touch carries the touched memory.
    try w.rep(100, .{ .fork = .{ .child = 101 } });
    const other: FileKey = .{ .dev = root_dev, .ino = 1001, .gen = 1 };
    try w.rep(101, write(other, 30));
    const c30 = try w.commit(30, &.{wfact(other, 5100)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c20, .unverified_touched);
    try w.expect(c30, .unverified_touched);
}

test "UDP by source port: two runs to one server are told apart" {
    var w = try W.init();
    defer w.deinit();
    const dns = ip4(1, 1, 1, 1);
    const me = ip4(192, 168, 127, 2);
    try w.rep(100, .{ .udp_send = .{ .flow = .{ .src = me, .sport = 41001, .dst = dns, .dport = 53 } } });
    try w.rep(200, .{ .udp_send = .{ .flow = .{ .src = me, .sport = 41000, .dst = dns, .dport = 53 } } });
    const fb = try w.conn(.{ .proto = .udp, .flow = .{ .src = me, .sport = 41000, .dst = dns, .dport = 53 }, .boundary_n = 1 });
    const fa = try w.conn(.{ .proto = .udp, .flow = .{ .src = me, .sport = 41001, .dst = dns, .dport = 53 }, .boundary_n = 2 });
    try w.expect(fb, .{ .matched = run_b });
    try w.expect(fa, .{ .matched = run_a });
}

test "TCP is joined by its initial sequence number and remote address and port" {
    var w = try W.init();
    defer w.deinit();
    const web = ip4(1, 1, 1, 1);
    try w.rep(100, .{ .tcp_syn = .{ .flow = .{ .src = ip4(172, 17, 0, 2), .sport = 40000, .dst = web, .dport = 80 }, .isn = 77 } });
    const f = try w.conn(.{ .proto = .tcp, .flow = .{ .src = ip4(192, 168, 127, 3), .sport = 40945, .dst = web, .dport = 80 }, .isn = 77, .boundary_n = 1 });
    const g = try w.conn(.{ .proto = .tcp, .flow = .{ .src = ip4(192, 168, 127, 3), .sport = 40946, .dst = web, .dport = 80 }, .isn = 78, .boundary_n = 2 });
    try w.expect(f, .{ .matched = run_a });
    try w.expect(g, .{ .unattributed = .no_report });
}

test "a restore opens a new count: a report of one side never matches a fact of the other" {
    var w = try W.init();
    defer w.deinit();
    const moment: types.Moment = .{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 4, .boundary = 0 };
    try w.m.checkpoint(moment);
    // After the checkpoint, B writes file 1000 hidden from the kernel.
    const hidden = try w.commit(6, &.{wfact(notes, 5000)});
    try w.expect(hidden, .{ .unattributed = .no_report });
    // The restore takes the kernel's numbers and the file keys back; A writes the same key.
    try testing.expectError(error.RingNotDrained, w.m.restore(moment, w.n + 1, 6));
    // The paused guest committed transaction 7, which the disk source has not delivered.
    try testing.expectError(error.DiskNotDelivered, w.m.restore(moment, w.n, 7));
    _ = try w.m.restore(moment, w.n, 6);
    w.n = moment.kernel;
    try w.rep(100, write(notes, 5));
    const again = try w.commit(5, &.{wfact(notes, 5000)});
    try w.expect(again, .{ .matched = run_a });
    // The processes of the checkpoint's past are still known in the new count.
    try testing.expectEqual(@as(types.Count, 1), w.m.count());
}

test "one count across a restore frames the innocent run (planted)" {
    var w = try World(.one_count_across_restore).init();
    defer w.deinit();
    const moment: types.Moment = .{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 4, .boundary = 0 };
    try w.m.checkpoint(moment);
    // B's hidden write; its fact is delivered but not yet decided when the restore comes.
    try w.m.commit(w.m.count(), 6, w.n + 1, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(w.m.count(), 6);
    _ = try w.m.restore(moment, w.n, 6);
    w.n = moment.kernel;
    try w.rep(100, write(notes, 6));
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_a });
}

/// The trial's counterexample (9 states): the moment at kernel number 0; A writes a file (its
/// report fills the ring) and opens a connection (its report lost: a gap at 1); the line is
/// written at 2; the connection's fact lands after the line.
fn momentCase(comptime planted: match.Planted) !FactOpinion {
    var w = try World(planted).init();
    defer w.deinit();
    const at_moment = w.n;
    const key: FileKey = .{ .dev = root_dev, .ino = 4000, .gen = 1 };
    try w.rep(100, write(key, 1));
    try w.lostAct();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = at_moment, .kernel_at_line = w.n, .commit = 0, .boundary = 0 });
    const file = try w.commit(1, &.{wfact(key, 7000)});
    if (planted == .none) try w.expect(file, .{ .unattributed = .gap });
    const c = try w.conn(.{ .proto = .tcp, .flow = .{ .dst = ip4(1, 1, 1, 1), .dport = 80 }, .isn = 5, .boundary_n = 1 });
    return w.m.opinions.ofFact(c) orelse error.TestUnexpectedResult;
}

test "a fact's gap window starts at the checkpoint's moment, never at its line" {
    try testing.expect((try momentCase(.none)).eql(.{ .unattributed = .gap }));
    // From the line, the gap is outside the window and the honest connection looks hidden.
    try testing.expect((try momentCase(.window_at_line)).eql(.{ .unattributed = .no_report }));
}

test "a gap reaches only the facts whose window holds it" {
    var w = try W.init();
    defer w.deinit();
    try w.lostAct();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 5, .boundary = 0 });
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
}

test "a fact stays not matched yet until the ring is drained past its mark, then gets one opinion" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    // A's write is still in the ring: numbered, not drained.
    const n = w.n;
    w.n += 1;
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    try testing.expect(w.m.opinions.ofFact(0) == null);
    try w.m.report(.{ .count = c, .n = n, .pser = 100, .body = write(notes, 10) });
    try w.m.drained(c, w.n);
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_a });
}

test "an opinion before the ring drained calls an honest write hidden (planted)" {
    var w = try World(.opinion_before_drain).init();
    defer w.deinit();
    const c = w.m.count();
    w.n += 1;
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    try w.expect(0, .{ .unattributed = .no_report });
}

test "a hidden act in a gap's window is never smeared onto a run (planted)" {
    var w = try World(.smear_onto_latest_run).init();
    defer w.deinit();
    try w.lostAct();
    try w.rep(100, .{ .exit = {} });
    const f = try w.commit(9, &.{wfact(notes, 5000)});
    try w.expect(f, .{ .matched = run_a });
    var v = try W.init();
    defer v.deinit();
    try v.lostAct();
    try v.rep(100, .{ .exit = {} });
    const g = try v.commit(9, &.{wfact(notes, 5000)});
    try v.expect(g, .{ .unattributed = .gap });
}

test "names: a file created and removed in one transaction gets no opinion; a lie is a mismatch" {
    var w = try W.init();
    defer w.deinit();
    const tmp: FileKey = .{ .dev = root_dev, .ino = 5000, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = tmp, .tid = 12, .entry = try entry(500, "t") } });
    const first_cancel = w.m.report_len - 1;
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = tmp, .tid = 12, .entry = try entry(500, "t") } });
    const lie: FileKey = .{ .dev = root_dev, .ino = 5001, .gen = 1 };
    try w.rep(200, .{ .name = .{ .op = .create, .file = lie, .tid = 12, .entry = try entry(600, "never") } });
    const lie_report = w.m.report_len - 1;
    _ = try w.commit(12, &.{});
    try testing.expectEqual(types.ReportOpinion{ .none = .cancelled_out }, w.m.opinions.ofReport(first_cancel).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.opinions.ofReport(lie_report).?);
}

test "names: a rename and a chmod the disk shows are matched and account for the facts" {
    var w = try W.init();
    defer w.deinit();
    try w.m.names.knownAtStart(notes, try entry(500, "notes.txt"));
    try w.rep(100, .{ .name = .{ .op = .rename, .file = notes, .tid = 14, .entry = try entry(500, "n2"), .old = try entry(500, "notes.txt") } });
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 14, .mode = 0o600 } });
    const f = try w.commit(14, &.{
        .{ .op = .rename, .file = notes, .entry = try entry(500, "n2"), .old = try entry(500, "notes.txt") },
        .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600, .size = 8192 },
    });
    try w.expect(f, .{ .matched = run_a });
    try w.expect(f + 1, .{ .matched = run_a });
    try testing.expectEqual(types.ReportOpinion.matched, w.m.opinions.ofReport(w.m.report_len - 1).?);
}

test "a sync that returned with no content change makes it and its writes mismatches" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, write(notes, 20));
    const wr = w.m.report_len - 1;
    try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 21, .head = w.n } });
    const sy = w.m.report_len - 1;
    _ = try w.commit(20, &.{});
    _ = try w.commit(21, &.{});
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.opinions.ofReport(sy).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.opinions.ofReport(wr).?);
}

test "tmpfs and other filesystems the disk source does not read get no opinion" {
    var w = try W.init();
    defer w.deinit();
    const shm: FileKey = .{ .dev = 0x16, .ino = 3, .gen = 0 };
    try w.rep(100, write(shm, 1));
    _ = try w.m.decide();
    try testing.expectEqual(types.ReportOpinion{ .none = .not_read_from_outside }, w.m.opinions.ofReport(w.m.report_len - 1).?);
}

test "an egress report the boundary never saw is a mismatch once the boundary passed the next mark" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(0, .{ .egress = .{ .proto = .tcp, .flow = .{ .dst = ip4(9, 9, 9, 9), .dport = 443 }, .isn = 1234 } });
    const e = w.m.report_len - 1;
    try w.m.mark(.{ .count = c, .drained = w.n, .boundary = 0 });
    try w.m.mark(.{ .count = c, .drained = w.n, .boundary = 1 });
    _ = try w.conn(.{ .proto = .tcp, .flow = .{ .dst = ip4(1, 1, 1, 1), .dport = 80 }, .isn = 9, .boundary_n = 1 });
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.opinions.ofReport(e).?);
}

test "a write report never stays open: its count closing gives it its last opinion" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 30));
    const wr = w.m.report_len - 1;
    _ = try w.m.decide();
    try testing.expect(w.m.opinions.ofReport(wr) == null);
    try w.m.finish();
    try testing.expectEqual(types.ReportOpinion{ .none = .count_closed }, w.m.opinions.ofReport(wr).?);
}

// --- the review's cases ----------------------------------------------------------------------

test "65 reports of one fact: the 65th, of another run, still makes it several runs" {
    var w = try W.init();
    defer w.deinit();
    for (0..64) |_| try w.rep(100, write(notes, 10));
    try w.rep(200, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .unattributed = .several_runs });
}

test "with no commit times, a write's account ends past its commits: a first landing 65 commits later is no report" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c75 = try w.commit(10 + match.write_commits + 1, &.{wfact(notes, 5000)});
    try w.expect(c75, .{ .unattributed = .no_report });
}

const second: u64 = std.time.ns_per_s;

test "a write's account is bounded by time: 20 fsync commits in 5 s still leave A's writeback A's" {
    var w = try W.init();
    defer w.deinit();
    const other: FileKey = .{ .dev = root_dev, .ino = 3000, .gen = 1 };
    try w.rep(100, write(notes, 10));
    _ = try w.commitAt(10, 100 * second, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644 }});
    var t: types.Tid = 11;
    while (t <= 30) : (t += 1) {
        try w.rep(200, write(other, t));
        _ = try w.commitAt(t, 100 * second + (t - 10) * second / 4, &.{wfact(other, 7000 + t)});
    }
    const c31 = try w.commitAt(31, 105 * second, &.{wfact(notes, 5000)});
    try w.expect(c31, .{ .matched = run_a });
}

test "a write's account is bounded by time: a first landing 90 s later is no report" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    _ = try w.commitAt(10, 100 * second, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644 }});
    const c12 = try w.commitAt(12, 190 * second, &.{wfact(notes, 5000)});
    try w.expect(c12, .{ .unattributed = .no_report });
}

test "a create's account of its data's landing is bounded: B's hidden write 35 commits later is not A's" {
    var w = try W.init();
    defer w.deinit();
    const key: FileKey = .{ .dev = root_dev, .ino = 2100, .gen = 1 };
    try w.rep(100, .{ .name = .{ .op = .create, .file = key, .tid = 5, .entry = try entry(500, "touched") } });
    const c5 = try w.commit(5, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entry(500, "touched") }});
    const c40 = try w.commit(40, &.{.{ .op = .change, .file = key, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 4096 }});
    try w.expect(c5, .{ .matched = run_a });
    try w.expect(c40, .{ .unattributed = .no_report });
}

test "a truncate ends a write's open account: B's later hidden write is not A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.rep(200, .{ .setattr = .{ .file = notes, .tid = 11, .size = 0 } });
    _ = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .mtime = true }, .mode = 0o644, .size = 9000 }});
    const c11 = try w.commit(11, &.{.{ .op = .change, .file = notes, .what = .{ .size = true }, .mode = 0o644, .size = 0 }});
    const c13 = try w.commit(13, &.{wfact(notes, 5000)});
    try w.expect(c11, .{ .matched = run_b });
    try w.expect(c13, .{ .unattributed = .no_report });
}

test "a raw write is spent on the first commit after it: A's later writeback of the block is A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(5000));
    const c20 = try w.commit(20, &.{wfact(notes, 5000)});
    try w.rep(100, write(notes, 56));
    const c60 = try w.commit(60, &.{wfact(notes, 5000)});
    try w.expect(c20, .{ .matched = run_b });
    try w.expect(c60, .{ .matched = run_a });
}

test "a raw write after A's writeback is B's, and A's commit stays A's" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.rep(200, raw(5000));
    const c50 = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c50, .{ .matched = run_b });
}

test "a ptrace touch the lifecycle ring lost before a checkpoint makes A's later facts a gap" {
    var w = try W.init();
    defer w.deinit();
    try w.lostLifecycle();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 5, .boundary = 0 });
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    try w.expect(c10, .{ .unattributed = .gap });
}

test "a rename accounts for the name it moved, not for data landing in its commit" {
    var w = try W.init();
    defer w.deinit();
    try w.m.names.knownAtStart(notes, try entry(500, "notes.txt"));
    try w.rep(100, .{ .name = .{ .op = .rename, .file = notes, .tid = 14, .entry = try entry(500, "notes.txt.1"), .old = try entry(500, "notes.txt") } });
    const c14 = try w.commit(14, &.{
        .{ .op = .rename, .file = notes, .entry = try entry(500, "notes.txt.1"), .old = try entry(500, "notes.txt") },
        wfact(notes, 5000),
    });
    try w.expect(c14, .{ .matched = run_a });
    try w.expect(c14 + 1, .{ .unattributed = .no_report });
}

test "a chmod accounts for the change of mode, not for data landing in its commit" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 14, .mode = 0o600 } });
    const c14 = try w.commit(14, &.{
        .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600, .size = 8192 },
        wfact(notes, 5000),
    });
    try w.expect(c14, .{ .matched = run_a });
    try w.expect(c14 + 1, .{ .unattributed = .no_report });
}

test "a hard link accounts for its name, never for the file's data" {
    var w = try W.init();
    defer w.deinit();
    try w.m.names.knownAtStart(notes, try entry(500, "notes.txt"));
    try w.rep(100, .{ .name = .{ .op = .link, .file = notes, .tid = 14, .entry = try entry(600, "mine") } });
    const c14 = try w.commit(14, &.{.{ .op = .link, .file = notes, .entry = try entry(600, "mine") }});
    const c15 = try w.commit(15, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 16384 }});
    try w.expect(c14, .{ .matched = run_a });
    try w.expect(c15, .{ .unattributed = .no_report });
}

test "a sync is held against the writes it settles alone, not an earlier matched one" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 2));
    const early = w.m.report_len - 1;
    _ = try w.commit(2, &.{wfact(notes, 5000)});
    try testing.expectEqual(types.ReportOpinion.matched, w.m.opinions.ofReport(early).?);
    try w.rep(200, write(notes, 9));
    const late = w.m.report_len - 1;
    try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } });
    const sy = w.m.report_len - 1;
    _ = try w.commit(9, &.{});
    _ = try w.commit(10, &.{});
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.opinions.ofReport(sy).?);
    try testing.expectEqual(types.ReportOpinion.mismatch, w.m.opinions.ofReport(late).?);
}

test "a write report is not matched before the fact it accounts for is decided" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(100, write(notes, 10));
    const a_write = w.m.report_len - 1;
    // B's raw write of the block is numbered, still in the ring.
    const raw_n = w.n;
    w.n += 1;
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    try testing.expect(w.m.opinions.ofReport(a_write) == null);
    try w.m.report(.{ .count = c, .n = raw_n, .pser = 200, .body = raw(5000) });
    try w.m.drained(c, w.n);
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_b });
    try w.m.finish();
    try testing.expectEqual(types.ReportOpinion{ .none = .count_closed }, w.m.opinions.ofReport(a_write).?);
}

test "a gap between a report from before the moment and its fact's mark reaches the fact" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 10));
    try w.lostAct();
    try w.m.checkpoint(.{ .count = w.m.count(), .kernel = w.n, .kernel_at_line = w.n, .commit = 10, .boundary = 0 });
    const c12 = try w.commit(12, &.{wfact(notes, 5000)});
    try w.expect(c12, .{ .unattributed = .gap });
}

test "a raw write to a metadata block is a gap, not a hidden act" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(300));
    var f: FileFact = .{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o777, .size = 8192, .metadata = true };
    f.ranges[0] = .{ .start = 300, .len = 1 };
    f.range_count = 1;
    const c20 = try w.commit(20, &.{f});
    try w.expect(c20, .{ .unattributed = .gap });
}

/// A process with no fork record writes; a lifecycle report numbered after its fact's mark is
/// lost. The fact's opinion is the same whether it is decided before or after the loss is known.
fn futureGap(decide_first: bool) !FactOpinion {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(300, write(notes, 10));
    try w.m.commit(c, 10, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 10);
    if (decide_first) _ = try w.m.decide();
    try w.lostLifecycle();
    _ = try w.m.decide();
    return w.m.opinions.ofFact(0) orelse error.TestUnexpectedResult;
}

test "a gap numbered after a report never changes what the report's process is" {
    const early = try futureGap(true);
    const late = try futureGap(false);
    try testing.expect(early.eql(late));
    try testing.expect(early.eql(.{ .unattributed = .no_run }));
}

test "tables near their limits decide in one pass" {
    var w = try W.init();
    defer w.deinit();
    var tid: types.Tid = 100;
    while (w.m.report_len + 2 < types.limits.reports and w.m.fact_len + 1 < types.limits.facts and w.m.commit_len + 1 < types.limits.commits) : (tid += 1) {
        const key: FileKey = .{ .dev = root_dev, .ino = tid, .gen = 1 };
        try w.rep(100, write(key, tid));
        try w.rep(100, .{ .exit = {} });
        try w.m.commit(w.m.count(), tid, w.n, 0, &.{wfact(key, tid)});
        try w.m.delivered(w.m.count(), tid);
    }
    _ = try w.m.decide();
    try w.m.finish();
    try w.expect(w.m.fact_len - 1, .{ .matched = run_a });
}

test "a write report reaches back one transaction only for a change of time or size, never for data" {
    var w = try W.init();
    defer w.deinit();
    // B's hidden write lands its data in commit 1; A then writes the file in transaction 2.
    try w.rep(100, write(notes, 2));
    const c1 = try w.commit(1, &.{wfact(notes, 5000)});
    const c2 = try w.commit(2, &.{wfact(notes, 5001)});
    try w.expect(c1, .{ .unattributed = .no_report });
    try w.expect(c2, .{ .matched = run_a });
}

test "a fact the comparer gives back after a crash is read in its commit's place" {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    const key: FileKey = .{ .dev = root_dev, .ino = 8, .gen = 1 };
    try w.rep(200, .{ .name = .{ .op = .create, .file = key, .tid = 6, .entry = try entry(2, "f8") } });
    try w.rep(100, .{ .name = .{ .op = .link, .file = key, .tid = 16, .entry = try entry(3, "l16") } });
    // The create's commit was lost in a crash: the link's lands first, then the comparer's.
    try w.m.commit(c, 16, w.n, 0, &.{.{ .op = .link, .file = key, .entry = try entry(3, "l16") }});
    try w.m.delivered(c, 5);
    _ = try w.m.decide();
    try testing.expect(w.m.opinions.ofFact(0) == null);
    try w.m.commit(c, 6, w.n, 1, &.{.{ .op = .create, .file = key, .mode = 0o644, .entry = try entry(2, "f8") }});
    try w.m.delivered(c, 16);
    _ = try w.m.decide();
    try w.expect(0, .{ .matched = run_a });
    try w.expect(1, .{ .matched = run_b });
}

test "a sync stretches a write's account only to its first landing, never to another run's data" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 12));
    const c12 = try w.commit(12, &.{wfact(notes, 5000)});
    try w.rep(200, write(notes, 14));
    try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = 24, .head = w.n } });
    var t: types.Tid = 13;
    while (t < 14) : (t += 1) _ = try w.commit(t, &.{});
    const c14 = try w.commit(14, &.{wfact(notes, 5001)});
    t = 15;
    while (t <= 24) : (t += 1) _ = try w.commit(t, &.{});
    try w.expect(c12, .{ .matched = run_a });
    try w.expect(c14, .{ .matched = run_b });
}

test "a write reaches back one transaction for a change of time or size, never for a chmod" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, .{ .setattr = .{ .file = notes, .tid = 8, .mode = 0o600 } });
    try w.rep(200, write(notes, 9));
    const c8 = try w.commit(8, &.{.{ .op = .change, .file = notes, .what = .{ .mode = true }, .mode = 0o600 }});
    try w.expect(c8, .{ .matched = run_a });
}

/// B writes tx 9 and syncs; A's write of tx 2 landed in commit 2. Every commit is delivered and
/// the ring drained before one `decide`, or `decide` runs after each commit.
fn syncAgainstMatched(once: bool) !struct { sync: types.ReportOpinion, late: types.ReportOpinion } {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(100, write(notes, 2));
    try w.m.commit(c, 2, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 2);
    if (!once) _ = try w.m.decide();
    try w.rep(200, write(notes, 9));
    const late = w.m.report_len - 1;
    try w.rep(200, .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } });
    const sy = w.m.report_len - 1;
    try w.m.commit(c, 9, w.n, 1, &.{});
    try w.m.commit(c, 10, w.n, 1, &.{});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    return .{ .sync = w.m.opinions.ofReport(sy) orelse return error.TestUnexpectedResult, .late = w.m.opinions.ofReport(late) orelse return error.TestUnexpectedResult };
}

test "a sync decided in one pass is held against the writes it settles, never an accounted one" {
    const step = try syncAgainstMatched(false);
    const once = try syncAgainstMatched(true);
    try testing.expectEqual(types.ReportOpinion.mismatch, step.sync);
    try testing.expectEqual(types.ReportOpinion.mismatch, once.sync);
    try testing.expectEqual(types.ReportOpinion.mismatch, once.late);
}

/// B writes tx 9 and syncs; A's raw write covers the block of commit 9, still in the ring when
/// the disk delivers commit 10. `decide` runs before the ring drains, or only after.
fn syncBeforeRawDrains(early: bool) !types.ReportOpinion {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(200, write(notes, 9));
    const raw_n = w.n;
    w.n += 1;
    try w.m.report(.{ .count = c, .n = w.n, .pser = 200, .body = .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } } });
    const sy = w.m.report_len - 1;
    w.n += 1;
    try w.m.commit(c, 9, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.commit(c, 10, w.n, 1, &.{});
    try w.m.delivered(c, 10);
    if (early) _ = try w.m.decide();
    try w.m.report(.{ .count = c, .n = raw_n, .pser = 100, .body = raw(5000) });
    try w.m.drained(c, w.n);
    _ = try w.m.decide();
    return w.m.opinions.ofReport(sy) orelse error.TestUnexpectedResult;
}

test "a sync waits for every fact up to its commit to be decided" {
    const early = try syncBeforeRawDrains(true);
    const late = try syncBeforeRawDrains(false);
    try testing.expectEqual(types.ReportOpinion.mismatch, late);
    try testing.expectEqual(late, early);
}

test "a write never reaches back one transaction for a change that allocates blocks" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(100, write(notes, 2));
    const c1 = try w.commit(1, &.{.{ .op = .change, .file = notes, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 8192 }});
    try w.expect(c1, .{ .unattributed = .no_report });
}

test "unlinking a second hard link keeps a write's account open while the file has a name" {
    var w = try W.init();
    defer w.deinit();
    try w.m.names.knownAtStart(notes, try entry(2, "notes"));
    try w.rep(100, .{ .name = .{ .op = .link, .file = notes, .tid = 5, .entry = try entry(3, "alias") } });
    _ = try w.commit(5, &.{.{ .op = .link, .file = notes, .entry = try entry(3, "alias") }});
    try w.rep(100, write(notes, 10));
    _ = try w.commit(10, &.{.{ .op = .change, .file = notes, .what = .{ .mtime = true }, .mode = 0o644 }});
    try w.rep(100, .{ .name = .{ .op = .unlink, .file = notes, .tid = 11, .entry = try entry(3, "alias") } });
    _ = try w.commit(11, &.{.{ .op = .unlink, .file = notes, .entry = try entry(3, "alias") }});
    const c13 = try w.commit(13, &.{wfact(notes, 5000)});
    try w.expect(c13, .{ .matched = run_a });
}

test "a raw write over a file's newly allocated data blocks is the raw writer's, not a gap" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, raw(6000));
    var f: FileFact = .{ .op = .change, .file = notes, .what = .{ .size = true, .blocks = true }, .mode = 0o644, .size = 8192 };
    f.ranges[0] = .{ .start = 6000, .len = 1 };
    f.range_count = 1;
    const c20 = try w.commit(20, &.{f});
    try w.expect(c20, .{ .matched = run_b });
}

/// A writes tx 9 and syncs; commit 9 lands the data. `decide` runs after each commit, or once.
fn plainFsync(once: bool) !struct { write: types.ReportOpinion, sync: types.ReportOpinion } {
    var w = try W.init();
    defer w.deinit();
    const c = w.m.count();
    try w.rep(100, write(notes, 9));
    const wr = w.m.report_len - 1;
    try w.rep(100, .{ .sync = .{ .file = notes, .next_tid = 10, .head = w.n } });
    const sy = w.m.report_len - 1;
    try w.m.commit(c, 9, w.n, 0, &.{wfact(notes, 5000)});
    try w.m.delivered(c, 9);
    if (!once) _ = try w.m.decide();
    try w.m.commit(c, 10, w.n, 1, &.{});
    try w.m.delivered(c, 10);
    _ = try w.m.decide();
    return .{ .write = w.m.opinions.ofReport(wr) orelse return error.TestUnexpectedResult, .sync = w.m.opinions.ofReport(sy) orelse return error.TestUnexpectedResult };
}

test "a sync whose write a fact accounts for is matched, like the write" {
    for ([_]bool{ false, true }) |once| {
        const got = try plainFsync(once);
        try testing.expectEqual(types.ReportOpinion.matched, got.write);
        try testing.expectEqual(types.ReportOpinion.matched, got.sync);
    }
}

test "a disk gap makes the disk's later facts unattributed and leaves the boundary's facts alone" {
    var w = try W.init();
    defer w.deinit();
    // Before the gap: A's write is A's.
    try w.rep(100, write(notes, 10));
    const c10 = try w.commit(10, &.{wfact(notes, 5000)});
    // The disk source loses transaction 11.
    try w.m.diskGap(w.m.count(), 11);
    try w.rep(100, write(notes, 12));
    try w.rep(100, .{ .name = .{ .op = .link, .file = notes, .tid = 12, .entry = try entry(500, "copy") } });
    const c12 = try w.commit(12, &.{ wfact(notes, 5001), .{ .op = .link, .file = notes, .entry = try entry(500, "copy") } });
    // A TCP connection in the same window is the boundary's: still A's.
    const web = ip4(1, 1, 1, 1);
    try w.rep(100, .{ .tcp_syn = .{ .flow = .{ .src = ip4(172, 17, 0, 2), .sport = 40000, .dst = web, .dport = 80 }, .isn = 77 } });
    const f = try w.conn(.{ .proto = .tcp, .flow = .{ .src = ip4(192, 168, 127, 3), .sport = 40945, .dst = web, .dport = 80 }, .isn = 77, .boundary_n = 1 });
    try w.expect(c10, .{ .matched = run_a });
    try w.expect(c12, .{ .unattributed = .gap });
    try w.expect(c12 + 1, .{ .unattributed = .gap });
    try w.expect(f, .{ .matched = run_a });
    // The name report of the lost state's commit gets no opinion it cannot stand behind.
    _ = try w.m.decide();
    try w.m.finish();
    var silenced = false;
    for (0..w.m.report_len) |j| {
        if (w.m.opinions.ofReport(@intCast(j))) |o| switch (o) {
            .none => |why| switch (why) {
                .disk_gap => silenced = true,
                else => {},
            },
            else => {},
        };
    }
    try testing.expect(silenced);
}

test "a raw write whose range runs past 64 bits never traps the matcher" {
    var w = try W.init();
    defer w.deinit();
    try w.rep(200, .{ .blkwrite = .{ .offset = std.math.maxInt(u64) - 10, .len = std.math.maxInt(u64) } });
    try w.rep(200, .{ .blkwrite = .{ .offset = vda_offset + 5000 * types.block_size, .len = std.math.maxInt(u64) } });
    const c = try w.commit(50, &.{wfact(notes, 5000)});
    try w.expect(c, .{ .matched = run_b });
}
