//! What the engine answers from a computer's record, against what a reading of the whole record
//! gives (`mvp-api`, `old-records-stay-readable`): every page of `record.query` is the page
//! `recorder.query` reads from the files, and checkpoints and receipts are those the receipts
//! module finds in the whole record. Records of several computers, in many segments, with times
//! that go back, read before and after a restart, after lines were added while the engine was
//! stopped, and after the engine wrote lines of its own. A page or a receipt that holds a
//! secret's value is refused, and one that does not is handed out.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const receipts = @import("receipts");
const drivers = @import("drivers");
const client = @import("client");
const support = @import("support");

const api = engine.api;
const sys = io.sys;
const json = io.json;
const testing = std.testing;
const gpa = testing.allocator;

const t0: i64 = 1_764_288_000_000_000_000;

/// A line of a test record: a checkpoint's, or a fact or report of `kind` with a text.
const Spec = struct {
    is: recorder.Is,
    kind: []const u8,
    /// A checkpoint's number, its parent as the line names it, whether it was taken, its label.
    checkpoint: ?struct { id: u64, parent: Parent, taken: bool, label: ?[]const u8 } = null,
    text: []const u8 = "",

    const Parent = union(enum) { not_written, none, id: u64 };

    pub fn writeFields(s: Spec, jw: *json.Stringify) json.Error!void {
        if (s.checkpoint) |cp| {
            try jw.objectField("computer_id");
            try jw.write(@as(u64, 1));
            try jw.objectField("checkpoint");
            try jw.write(cp.id);
            switch (cp.parent) {
                .not_written => {},
                .none => {
                    try jw.objectField("parent");
                    try jw.write(null);
                },
                .id => |p| {
                    try jw.objectField("parent");
                    try jw.write(p);
                },
            }
            try jw.objectField("taken");
            try jw.write(cp.taken);
            try jw.objectField("label");
            try jw.write(cp.label);
            return;
        }
        try jw.objectField("text");
        try jw.write(s.text);
    }
};

const kinds = [_][]const u8{ "tool_call", "model_call", "file_change", "host_reached", "gap", "computer_note" };

/// Appends `count` lines to the scope at `dir`, numbered from `first` among the lines the test
/// writes to it: every 17th a checkpoint, every 7th a report, the others facts of each kind, at
/// times that mostly go on and sometimes go back. The checkpoints are numbered from `cp_base`:
/// the `j`th is taken with the one before as its parent (the first names no parent and the 2nd
/// none at all, as lines written before they named one), but every 5th, which is a line that
/// says the computer went back to the `j-2`th from the `j-1`th; the checkpoint after it is taken
/// with the `j-2`th as its parent. Line `secret_at` holds `secret`.
fn writeLines(dir: [:0]const u8, computer: u64, first: u64, count: u64, cp_base: u64, segment_size_max: u64, secret_at: ?u64, secret: []const u8) !void {
    var scope = try recorder.Scope.open(gpa, dir, computer);
    defer scope.close();
    scope.segment_size_max = segment_size_max;
    var text_buf: [256]u8 = undefined;
    var n = first;
    while (n < first + count) : (n += 1) {
        // Times go on by a second, and every 11th line goes back by a minute.
        const time = t0 + @as(i64, @intCast(n)) * std.time.ns_per_s - if (n % 11 == 0) @as(i64, 60) * std.time.ns_per_s else 0;
        const text = if (secret_at != null and secret_at.? == n)
            try std.fmt.bufPrint(&text_buf, "line {d} sends token={s} to the host", .{ n, secret })
        else
            try std.fmt.bufPrint(&text_buf, "line {d} of computer {d}: {s}", .{ n, computer, "some words of text from outside, long enough to fill a block" });
        if (n % 17 == 0) {
            const j = n / 17;
            const restore = j % 5 == 0;
            const id = cp_base + if (restore) j - 2 else j;
            const parent: Spec.Parent = if (j == 2) .not_written else if (j == 1) .none else if (restore) .{ .id = cp_base + j - 1 } else if (j % 5 == 1) .{ .id = cp_base + j - 3 } else .{ .id = id - 1 };
            var label_buf: [32]u8 = undefined;
            const label: ?[]const u8 = if (n % 3 == 0) null else try std.fmt.bufPrint(&label_buf, "label {d}", .{id});
            try scope.append(time, "computer_checkpoint", .{ .outside_fact = .recorder }, Spec{ .is = .fact, .kind = "computer_checkpoint", .checkpoint = .{ .id = id, .parent = parent, .taken = !restore, .label = label } });
        } else if (n % 7 == 0) {
            try scope.append(time, "agent_summary", .{ .inside_report = .probe }, Spec{ .is = .report, .kind = "agent_summary", .text = text });
        } else {
            const kind = kinds[n % kinds.len];
            try scope.append(time, kind, .{ .outside_fact = .boundary }, Spec{ .is = .fact, .kind = kind, .text = text });
        }
        // A commit flushes, which takes long on a Mac: one every 5,000 lines.
        if (n % 5000 == 0) try scope.commit();
    }
    try scope.commit();
}

/// An engine on a directory of the test, stopped and started again as the test needs, with a
/// Keychain in memory that it keeps the values of secrets in across its restarts.
const Bench = struct {
    tmp: support.TmpDir,
    mock: drivers.MockDriver = .{},
    kc: io.keychain.Memory = .init(gpa),
    kc_iface: io.keychain.Keychain = undefined,
    running: ?*support.Running = null,
    history: u128 = 0,
    reads: ?*client.ReadClient = null,

    fn make(self: *Bench, name: []const u8) !void {
        self.kc_iface = self.kc.keychain();
        self.tmp = try support.TmpDir.make(name);
        errdefer self.tmp.remove();
        try self.start();
        self.history = @backingInt(self.running.?.engine.state().history);
        try self.stop();
    }

    fn start(self: *Bench) !void {
        self.running = try support.Running.start(gpa, .{ .data = self.tmp.path(), .driver = self.mock.driver(), .clock_interval_ms = 3_600_000, .keychain = &self.kc_iface });
        self.reads = try client.ReadClient.open(gpa, self.tmp.path(), .{});
    }

    fn stop(self: *Bench) !void {
        if (self.reads) |r| r.close();
        self.reads = null;
        if (self.running) |r| try r.stop(gpa);
        self.running = null;
    }

    fn deinit(self: *Bench) void {
        self.stop() catch |err| std.debug.print("stop: {t}\n", .{err});
        self.tmp.remove();
        self.kc.deinit();
    }

    /// Adds the secret `token` of `value`, which no line of the record holds yet.
    fn addSecret(self: *Bench, value: []const u8) !void {
        const cl = try client.Client.open(gpa, self.tmp.path(), .{});
        defer cl.close();
        var hosts: api.SecretHosts = .{};
        try hosts.append(try api.Host.init("api.github.com"));
        const added = try cl.call(&.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } });
        try testing.expect(added == .accepted);
        try support.waitIdle(self.tmp.path());
    }

    /// The directory of the scope of `computer`, 0 for the engine's.
    fn dir(self: *const Bench, buf: *sys.PathBuf, computer: u64) ![:0]const u8 {
        if (computer == 0) return sys.pathZ(buf, "{s}/record/h{x:0>32}/engine", .{ self.tmp.path(), self.history });
        return sys.pathZ(buf, "{s}/record/h{x:0>32}/c{d}", .{ self.tmp.path(), self.history, computer });
    }
};

/// What `record.query` answers: the lines of a page and where the next starts, or a refusal.
const Answer = union(enum) {
    page: struct { text: []const u8, next: ?u64 },
    refused: api.ErrorCode,

    fn expectSame(want: Answer, got: Answer) !void {
        switch (want) {
            .refused => |code| switch (got) {
                .refused => |c| return testing.expectEqual(code, c),
                .page => return error.TestUnexpectedResult,
            },
            .page => |p| switch (got) {
                .refused => |c| {
                    std.debug.print("refused {t}, expected a page\n", .{c});
                    return error.TestUnexpectedResult;
                },
                .page => |g| {
                    try testing.expectEqual(p.next, g.next);
                    try testing.expectEqualStrings(p.text, g.text);
                },
            },
        }
    }
};

/// The page a reading of the whole record gives for `q`, as the engine is to answer it: the
/// lines of one text at most, and no page of no line that says more come.
fn expected(arena: std.mem.Allocator, dir: [:0]const u8, computer: u64, q: api.RecordQuery) !Answer {
    var out: std.ArrayList(u8) = .empty;
    const page = recorder.query(arena, dir, computer, .{
        .since_ns = q.since_ns,
        .until_ns = q.until_ns,
        .kinds = q.kinds,
        .is = switch (q.is) {
            .all => null,
            .fact => .fact,
            .report => .report,
        },
        .limit = q.limit,
        .after_seq = q.after_seq,
        .byte_budget = api.RecordText.capacity,
    }, &out) catch |err| switch (err) {
        error.Damaged, error.ReadFailed, error.NameTooLong => return .{ .refused = .log_damaged },
        error.VersionUnsupported => return .{ .refused = .version_unsupported },
        error.OutOfMemory => return err,
    };
    if (page.lines == 0 and page.next_seq != null) return .{ .refused = .source_full };
    return .{ .page = .{ .text = out.items, .next = page.next_seq } };
}

fn served(arena: std.mem.Allocator, reads: *client.ReadClient, q: api.RecordQuery) !Answer {
    const r = try reads.readReply(&.{ .record = .{ .query = q } });
    defer reads.gpa.destroy(r);
    return switch (client.replyAs(.record_query, r)) {
        .answer => |p| .{ .page = .{ .text = try arena.dupe(u8, p.lines.slice()), .next = p.next_seq } },
        .refused => |code| .{ .refused = code },
        .other => error.TestUnexpectedResult,
    };
}

/// A query of the record of `computer`, 0 for the engine's, drawn from `r`: from a line, or
/// not; in a span of time, or not; of some kinds, or all; of facts, reports or both; of a few
/// lines, or as many as a page holds.
fn drawQuery(r: std.Random, computer: u64, lines: u64) api.RecordQuery {
    const span: i64 = @intCast(lines + 120);
    const since: ?i64 = if (r.boolean()) t0 + r.intRangeAtMost(i64, -120, span) * std.time.ns_per_s else null;
    const until: ?i64 = if (r.uintLessThan(u8, 3) == 0) t0 + r.intRangeAtMost(i64, -120, span) * std.time.ns_per_s else null;
    return .{
        .computer = if (computer == 0) null else @fromBackingInt(computer),
        .since_ns = since,
        .until_ns = until,
        .kinds = if (r.uintLessThan(u8, 3) == 0) r.int(u64) else null,
        .is = switch (r.uintLessThan(u8, 3)) {
            0 => .all,
            1 => .fact,
            else => .report,
        },
        .limit = switch (r.uintLessThan(u8, 4)) {
            0 => null,
            1 => r.uintLessThan(u32, 3),
            else => r.intRangeAtMost(u32, 1, 400),
        },
        .after_seq = if (r.boolean()) r.uintAtMost(u64, lines + 2) else null,
    };
}

/// Every query drawn, and every record read page by page from its start, against the whole
/// record's reading.
fn expectPagesOfWhole(b: *Bench, computers: []const u64, seed: u64) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    for (computers) |computer| {
        var dir_buf: sys.PathBuf = undefined;
        const dir = try b.dir(&dir_buf, computer);
        const lines = if (try recorder.readHeadFile(gpa, dir)) |h| h.seq else 0;
        for (0..150) |_| {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const q = drawQuery(prng.random(), computer, lines);
            const want = try expected(arena, dir, computer, q);
            const got = try served(arena, b.reads.?, q);
            want.expectSame(got) catch |err| {
                std.debug.print("computer {d}, query {any}\n", .{ computer, q });
                return err;
            };
        }
        // The whole record, a page after the other, as a client reads it.
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var whole: std.ArrayList(u8) = .empty;
        _ = try recorder.query(arena, dir, computer, .{}, &whole);
        var paged: std.ArrayList(u8) = .empty;
        var pages = client.RecordPages.init(b.reads.?, .{ .computer = if (computer == 0) null else @fromBackingInt(computer), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null });
        defer pages.deinit();
        while (try pages.next()) |p| switch (p) {
            .ok => |text| try paged.appendSlice(arena, text),
            .refused => |code| {
                std.debug.print("computer {d}: paging refused {t}\n", .{ computer, code });
                return error.TestUnexpectedResult;
            },
        };
        try testing.expectEqualStrings(whole.items, paged.items);
    }
}

test "every page of a record the engine hands out is the page a reading of the whole record gives" {
    var b: Bench = .{ .tmp = undefined };
    try b.make("reads-pages");
    defer b.deinit();
    // Three computers' records in many segments, and the engine's own.
    var dir_buf: sys.PathBuf = undefined;
    try writeLines(try b.dir(&dir_buf, 1), 1, 1, 700, 0, 4096, null, "");
    try writeLines(try b.dir(&dir_buf, 2), 2, 1, 260, 100, 2048, null, "");
    try writeLines(try b.dir(&dir_buf, 3), 3, 1, 20, 200, 64 << 20, null, "");
    try b.start();
    try expectPagesOfWhole(&b, &.{ 1, 2, 3, 0 }, 1);
    // Started again: what the engine knows of the records it read at its start.
    try b.stop();
    try b.start();
    try expectPagesOfWhole(&b, &.{ 1, 2, 3, 0 }, 2);
    // Lines added while the engine was stopped, in more segments.
    try b.stop();
    try writeLines(try b.dir(&dir_buf, 1), 1, 701, 300, 0, 4096, null, "");
    try writeLines(try b.dir(&dir_buf, 3), 3, 21, 40, 200, 1024, null, "");
    try b.start();
    try expectPagesOfWhole(&b, &.{ 1, 2, 3, 0 }, 3);
    // Lines the engine writes as it runs: a computer set up, checkpoints taken of it.
    const cl = try client.Client.open(gpa, b.tmp.path(), .{});
    defer cl.close();
    const setup = try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main: u64 = @backingInt(setup.accepted.computer.computer);
    try support.waitIdle(b.tmp.path());
    for (0..8) |_| {
        _ = try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = try api.Label.init("taken") } } });
        try support.waitIdle(b.tmp.path());
    }
    try expectPagesOfWhole(&b, &.{ main, 0 }, 4);
}

// ---------------------------------------------------------------------------------------------
// Checkpoints and receipts
// ---------------------------------------------------------------------------------------------

/// The record of `computer` read whole, as the receipts module reads it: its lines and the
/// checkpoints it shows taken, each with its parent.
const Whole = struct {
    lines: []receipts.Line,
    causal: []receipts.Causal,
    taken: []receipts.Mark,

    fn read(arena: std.mem.Allocator, dir: [:0]const u8, computer: u64) !Whole {
        var out: std.ArrayList(u8) = .empty;
        _ = try recorder.query(arena, dir, computer, .{}, &out);
        const lines = try receipts.parseLines(arena, out.items);
        const causal = try receipts.causalMarks(arena, lines);
        const taken = try arena.alloc(receipts.Mark, causal.len);
        for (causal, taken) |c, *t| t.* = c.mark;
        return .{ .lines = lines, .causal = causal, .taken = taken };
    }
};

/// Every page of `checkpoints.list` and `receipts.list` of `computer`, and a receipt and its
/// export for each checkpoint taken, against the whole record's reading.
fn expectCheckpointsAndReceipts(b: *Bench, computer: u64) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: sys.PathBuf = undefined;
    const dir = try b.dir(&dir_buf, computer);
    const whole = try Whole.read(arena, dir, computer);
    const id: api.ComputerId = @fromBackingInt(computer);
    const reads = b.reads.?;
    var name_buf: [24]u8 = undefined;
    const name = recorder.scopeName(&name_buf, computer);

    // The checkpoints, a page after the other.
    {
        var pages = client.Pages(.checkpoints_list).init(reads, .{ .checkpoints = .{ .list = .{ .computer = id, .after = null } } });
        defer pages.deinit();
        var at: usize = 0;
        while (try pages.next()) |p| {
            const page = switch (p) {
                .ok => |page| page,
                .refused => |code| {
                    std.debug.print("checkpoints.list refused {t}\n", .{code});
                    return error.TestUnexpectedResult;
                },
            };
            for (page.rows.constSlice()) |row| {
                const m = whole.taken[at];
                const line = &whole.lines[m.index];
                try testing.expectEqual(m.checkpoint, @backingInt(row.id));
                try testing.expectEqual(m.time_ns, row.created_at_ns);
                const label = receipts.strField(line.object, "label");
                if (label) |l| try testing.expectEqualStrings(l, row.label.?.slice()) else try testing.expect(row.label == null);
                const parent: ?u64 = if (line.object.get("parent")) |v| switch (v) {
                    .integer => |n| @intCast(n),
                    .null => null,
                    .bool, .float, .number_string, .string, .array, .object => return error.TestUnexpectedResult,
                } else whole.causal[at].parent;
                try testing.expectEqual(parent, if (row.parent) |pc| @backingInt(pc) else null);
                at += 1;
            }
        }
        try testing.expectEqual(whole.taken.len, at);
    }

    // The receipts, a page after the other, and one span of time.
    for ([_][2]?i64{ .{ null, null }, .{ t0 + 200 * std.time.ns_per_s, t0 + 600 * std.time.ns_per_s } }) |span| {
        var pages = client.Pages(.receipts_list).init(reads, .{ .receipts = .{ .list = .{ .computer = id, .since_ns = span[0], .until_ns = span[1], .after = null } } });
        defer pages.deinit();
        var want: std.ArrayList(receipts.Receipt) = .empty;
        for (whole.taken) |m| {
            const r = try receipts.receiptAlong(arena, name, whole.lines, whole.causal, null, m.checkpoint);
            if (span[0]) |since| if (r.to_time_ns < since) continue;
            if (span[1]) |until| if (r.to_time_ns >= until) continue;
            try want.append(arena, r);
        }
        var at: usize = 0;
        while (try pages.next()) |p| {
            const page = switch (p) {
                .ok => |page| page,
                .refused => |code| {
                    std.debug.print("receipts.list refused {t}\n", .{code});
                    return error.TestUnexpectedResult;
                },
            };
            for (page.rows.constSlice()) |row| {
                const r = want.items[at];
                try testing.expectEqual(r.id, @backingInt(row.id));
                try testing.expectEqual(r.from_checkpoint, if (row.from) |f| @backingInt(f) else null);
                try testing.expectEqual(r.to_time_ns, row.ended_ns);
                try testing.expectEqual(r.from_time_ns orelse r.lines[0].time_ns, row.started_ns);
                const label = receipts.strField(r.lines[r.lines.len - 1].object, "label");
                var title_buf: [128]u8 = undefined;
                const title = if (label) |l| try std.fmt.bufPrint(&title_buf, "Until checkpoint {d}, {s}", .{ r.id, l }) else try std.fmt.bufPrint(&title_buf, "Until checkpoint {d}", .{r.id});
                try testing.expectEqualStrings(title, row.title.slice());
                at += 1;
            }
        }
        try testing.expectEqual(want.items.len, at);
    }

    // Each receipt, and its export as text, which is the receipts module's rendering of it.
    for (whole.taken) |m| {
        const r = try receipts.receiptAlong(arena, name, whole.lines, whole.causal, null, m.checkpoint);
        const got = try reads.readReply(&.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(m.checkpoint) } } });
        defer reads.gpa.destroy(got);
        const receipt = switch (client.replyAs(.receipts_get, got)) {
            .answer => |a| a,
            .refused => |code| {
                std.debug.print("receipts.get {d} refused {t}\n", .{ m.checkpoint, code });
                return error.TestUnexpectedResult;
            },
            .other => return error.TestUnexpectedResult,
        };
        var facts: u64 = 0;
        for (r.lines) |*l| {
            if (l.is_fact and recorder.kindIndex(false, l.kind) != .control) facts += 1;
        }
        try testing.expectEqual(facts, receipt.facts.len + receipt.omitted_facts);
        try testing.expectEqual(r.from_checkpoint, if (receipt.summary.from) |f| @backingInt(f) else null);
        try expectExport(reads, .{ .by_id = @fromBackingInt(m.checkpoint) }, try receipts.render(arena, &r, .markdown, true, false));
    }
    // The span between the first and the last checkpoint taken.
    if (whole.taken.len >= 2) {
        const first = whole.taken[0].checkpoint;
        const last = whole.taken[whole.taken.len - 1].checkpoint;
        const r = try receipts.receiptAlong(arena, name, whole.lines, whole.causal, first, last);
        try expectExport(reads, .{ .between = .{ .computer = id, .from = @fromBackingInt(first), .to = @fromBackingInt(last) } }, try receipts.render(arena, &r, .markdown, true, false));
    }
}

fn expectExport(reads: *client.ReadClient, target: api.ReceiptGet, want: []const u8) !void {
    const got = try reads.read(&.{ .receipts = .{ .@"export" = .{ .target = target, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } });
    defer got.deinit(reads.gpa);
    switch (got) {
        .bytes => |text| try testing.expectEqualStrings(want, text),
        .reply => |r| {
            switch (client.replyAs(.receipts_export, r)) {
                .refused => |code| std.debug.print("export refused {t}\n", .{code}),
                .answer, .other => {},
            }
            return error.TestUnexpectedResult;
        },
    }
}

test "checkpoints and receipts the engine hands out are those the whole record shows" {
    var b: Bench = .{ .tmp = undefined };
    try b.make("reads-receipts");
    defer b.deinit();
    var dir_buf: sys.PathBuf = undefined;
    try writeLines(try b.dir(&dir_buf, 1), 1, 1, 900, 0, 4096, null, "");
    try writeLines(try b.dir(&dir_buf, 2), 2, 1, 120, 1000, 64 << 20, null, "");
    try b.start();
    try expectCheckpointsAndReceipts(&b, 1);
    try expectCheckpointsAndReceipts(&b, 2);
    // Read again: the same answers.
    try expectCheckpointsAndReceipts(&b, 1);
    // Lines added while the engine was stopped, and read after its start.
    try b.stop();
    try writeLines(try b.dir(&dir_buf, 1), 1, 901, 400, 0, 4096, null, "");
    try b.start();
    try expectCheckpointsAndReceipts(&b, 1);
    try expectCheckpointsAndReceipts(&b, 2);
    // A receipt named by a checkpoint no record took.
    const r = try b.reads.?.readReply(&.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(999_999) } } });
    defer b.reads.?.gpa.destroy(r);
    try testing.expectEqual(api.ErrorCode.unknown_receipt, client.replyAs(.receipts_get, r).refused);
}

test "a page or a receipt that holds a secret's value is refused, and the others are handed out" {
    var b: Bench = .{ .tmp = undefined };
    try b.make("reads-secret");
    defer b.deinit();
    const value = "s3cr3t-T0KEN-of-the-test-0123456789";
    // `secrets.add` refuses a value the record already holds (`secret-values-v2`), so the
    // secret comes first. Its value is kept in the Keychain across the stop.
    try b.start();
    try b.addSecret(value);
    try b.stop();
    // Line 400 of 600 holds the value: written past the engine, as a bug would put it there.
    var dir_buf: sys.PathBuf = undefined;
    try writeLines(try b.dir(&dir_buf, 1), 1, 1, 600, 0, 4096, 400, value);
    try b.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reads = b.reads.?;
    const dir = try b.dir(&dir_buf, 1);
    for ([_]struct { after: ?u64, limit: u32, holds: bool }{
        .{ .after = null, .limit = 100, .holds = false },
        .{ .after = 350, .limit = 100, .holds = true },
        .{ .after = 399, .limit = 1, .holds = true },
        .{ .after = 400, .limit = 150, .holds = false },
        .{ .after = 300, .limit = 99, .holds = false },
    }) |case| {
        const q: api.RecordQuery = .{ .computer = @fromBackingInt(1), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = case.limit, .after_seq = case.after };
        const got = try served(arena, reads, q);
        if (case.holds) {
            try (Answer{ .refused = .not_allowed }).expectSame(got);
        } else {
            try (try expected(arena, dir, 1, q)).expectSame(got);
        }
    }
    // The receipt that holds line 400 ends at checkpoint 24 (line 408); the one before does not,
    // nor the one after, 26: the computer went back to 23 at line 425, and 26 starts there.
    for ([_]struct { id: u64, holds: bool }{ .{ .id = 24, .holds = true }, .{ .id = 23, .holds = false }, .{ .id = 26, .holds = false } }) |case| {
        const r = try reads.readReply(&.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(case.id) } } });
        defer reads.gpa.destroy(r);
        switch (client.replyAs(.receipts_get, r)) {
            .refused => |code| {
                try testing.expect(case.holds);
                try testing.expectEqual(api.ErrorCode.not_allowed, code);
            },
            .answer => try testing.expect(!case.holds),
            .other => return error.TestUnexpectedResult,
        }
    }
}

test "a checkpoint's label that holds a secret's value is refused by the lists of checkpoints and receipts" {
    var b: Bench = .{ .tmp = undefined };
    try b.make("reads-label");
    defer b.deinit();
    const value = "s3cr3t-T0KEN-in-a-label-42";
    // The secret first, as `secrets.add` refuses a value the record holds; then, with the
    // engine stopped, three checkpoints each after a line of its own, the second's label
    // holding the value, written past the engine, as a bug would put it there.
    try b.start();
    try b.addSecret(value);
    try b.stop();
    var dir_buf: sys.PathBuf = undefined;
    {
        var scope = try recorder.Scope.open(gpa, try b.dir(&dir_buf, 1), 1);
        defer scope.close();
        var label_buf: [63]u8 = undefined;
        for (1..4) |id| {
            const at = t0 + @as(i64, @intCast(id)) * 2 * std.time.ns_per_s;
            try scope.append(at, "tool_call", .{ .outside_fact = .boundary }, Spec{ .is = .fact, .kind = "tool_call", .text = "a tool was called" });
            const label = if (id == 2) try std.fmt.bufPrint(&label_buf, "deploy {s}", .{value}) else try std.fmt.bufPrint(&label_buf, "label {d}", .{id});
            const parent: Spec.Parent = if (id == 1) .none else .{ .id = id - 1 };
            try scope.append(at + 1, "computer_checkpoint", .{ .outside_fact = .recorder }, Spec{ .is = .fact, .kind = "computer_checkpoint", .checkpoint = .{ .id = id, .parent = parent, .taken = true, .label = label } });
        }
        try scope.commit();
    }
    try b.start();
    const reads = b.reads.?;
    const id: api.ComputerId = @fromBackingInt(1);
    // The receipt that ends at checkpoint 2 holds its line, and is refused.
    {
        const r = try reads.readReply(&.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(2) } } });
        defer reads.gpa.destroy(r);
        try testing.expectEqual(api.ErrorCode.not_allowed, client.replyAs(.receipts_get, r).refused);
    }
    // So is every page of the lists that would hand out its label; a page after it is not.
    for ([_]struct { after: ?u64, holds: bool }{ .{ .after = null, .holds = true }, .{ .after = 1, .holds = true }, .{ .after = 2, .holds = false } }) |case| {
        const after: ?api.CheckpointId = if (case.after) |a| @fromBackingInt(a) else null;
        const after_receipt: ?api.ReceiptId = if (case.after) |a| @fromBackingInt(a) else null;
        const cps = try reads.readReply(&.{ .checkpoints = .{ .list = .{ .computer = id, .after = after } } });
        defer reads.gpa.destroy(cps);
        switch (client.replyAs(.checkpoints_list, cps)) {
            .refused => |code| {
                try testing.expect(case.holds);
                try testing.expectEqual(api.ErrorCode.not_allowed, code);
            },
            .answer => |list| {
                for (list.rows.constSlice()) |row| if (row.label) |l| {
                    if (std.mem.indexOf(u8, l.slice(), value) != null) {
                        std.debug.print("checkpoints.list after {any} hands out checkpoint {d}'s label: {s}\n", .{ case.after, @backingInt(row.id), l.slice() });
                        return error.TestUnexpectedResult;
                    }
                };
                try testing.expect(!case.holds);
            },
            .other => return error.TestUnexpectedResult,
        }
        const rcs = try reads.readReply(&.{ .receipts = .{ .list = .{ .computer = id, .since_ns = null, .until_ns = null, .after = after_receipt } } });
        defer reads.gpa.destroy(rcs);
        switch (client.replyAs(.receipts_list, rcs)) {
            .refused => |code| {
                try testing.expect(case.holds);
                try testing.expectEqual(api.ErrorCode.not_allowed, code);
            },
            .answer => |list| {
                for (list.rows.constSlice()) |row| if (std.mem.indexOf(u8, row.title.slice(), value) != null) {
                    std.debug.print("receipts.list after {any} hands out receipt {d}'s title: {s}\n", .{ case.after, @backingInt(row.id), row.title.slice() });
                    return error.TestUnexpectedResult;
                };
                try testing.expect(!case.holds);
            },
            .other => return error.TestUnexpectedResult,
        }
    }
}

// ---------------------------------------------------------------------------------------------
// What a read costs
// ---------------------------------------------------------------------------------------------

/// An allocator that counts the bytes it holds, and the most it held since `resetPeak`. The
/// engine's thread alone allocates with it.
const Counting = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// The most bytes held since the last call, above what was held then.
    fn peakSince(self: *Counting, base: usize) usize {
        return self.peak.load(.acquire) - base;
    }

    fn mark(self: *Counting) usize {
        const live = self.live.load(.acquire);
        self.peak.store(live, .release);
        return live;
    }

    fn grew(self: *Counting, n: usize) void {
        const now = self.live.fetchAdd(n, .acq_rel) + n;
        _ = self.peak.fetchMax(now, .acq_rel);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.grew(len);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret)) return false;
        if (new_len > memory.len) self.grew(new_len - memory.len) else _ = self.live.fetchSub(memory.len - new_len, .acq_rel);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        if (new_len > memory.len) self.grew(new_len - memory.len) else _ = self.live.fetchSub(memory.len - new_len, .acq_rel);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
        _ = self.live.fetchSub(memory.len, .acq_rel);
    }
};

test "a page of a long record, its checkpoints and a receipt cost the engine a few blocks, never the whole record" {
    var b: Bench = .{ .tmp = undefined };
    try b.make("reads-cost");
    defer b.deinit();
    // 20,000 lines in one segment: about 6.5 MiB.
    var dir_buf: sys.PathBuf = undefined;
    try writeLines(try b.dir(&dir_buf, 1), 1, 1, 20_000, 0, 64 << 20, null, "");
    var counting: Counting = .{ .child = gpa };
    const running = try support.Running.start(counting.allocator(), .{ .data = b.tmp.path(), .driver = b.mock.driver(), .clock_interval_ms = 3_600_000 });
    defer running.stop(counting.allocator()) catch |err| std.debug.print("stop: {t}\n", .{err});
    const reads = try client.ReadClient.open(gpa, b.tmp.path(), .{});
    defer reads.close();
    const id: api.ComputerId = @fromBackingInt(1);
    // The most the engine may hold at once, above what it holds between reads, for each read.
    const cases = [_]struct { name: []const u8, call: api.ReadCall, most: usize }{
        .{ .name = "the first page", .call = .{ .record = .{ .query = .{ .computer = id, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = 100, .after_seq = null } } }, .most = 1 << 20 },
        .{ .name = "a page in the middle", .call = .{ .record = .{ .query = .{ .computer = id, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = 100, .after_seq = 10_000 } } }, .most = 1 << 20 },
        .{ .name = "the last page", .call = .{ .record = .{ .query = .{ .computer = id, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = 100, .after_seq = 19_900 } } }, .most = 1 << 20 },
        .{ .name = "the checkpoints", .call = .{ .checkpoints = .{ .list = .{ .computer = id, .after = null } } }, .most = 4 << 20 },
        .{ .name = "the checkpoints, again", .call = .{ .checkpoints = .{ .list = .{ .computer = id, .after = null } } }, .most = 4 << 20 },
        .{ .name = "the receipts", .call = .{ .receipts = .{ .list = .{ .computer = id, .since_ns = null, .until_ns = null, .after = null } } }, .most = 4 << 20 },
        .{ .name = "a receipt", .call = .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(500) } } }, .most = 4 << 20 },
    };
    var failed = false;
    for (cases) |case| {
        const base = counting.mark();
        const got = try reads.read(&case.call);
        got.deinit(reads.gpa);
        const peak = counting.peakSince(base);
        if (peak > case.most) {
            std.debug.print("{s}: the engine held {d} bytes at once, more than {d}\n", .{ case.name, peak, case.most });
            failed = true;
        }
    }
    // An export of nearly the whole record, to a file and as a bundle: written as it is read,
    // it holds a part of its span, never the 6.5 MiB of it, nor the 22 times that a span read
    // whole costs.
    var out_dir = try support.TmpDir.make("reads-cost-out");
    defer out_dir.remove();
    for ([_]api.ExportFormat{ .markdown, .jsonl, .bundle }) |format| {
        var dest_buf: sys.PathBuf = undefined;
        const dest = try out_dir.sub(&dest_buf, @tagName(format));
        const base = counting.mark();
        const got = try reads.readReply(&.{ .receipts = .{ .@"export" = .{ .target = .{ .between = .{ .computer = id, .from = @fromBackingInt(1), .to = @fromBackingInt(1176) } }, .format = format, .include_record = true, .include_diffs = true, .dest_path = try api.Path.init(dest) } } });
        defer reads.gpa.destroy(got);
        switch (client.replyAs(.receipts_export, got)) {
            .answer => {},
            .refused => |code| {
                std.debug.print("export {t} refused {t}\n", .{ format, code });
                return error.TestUnexpectedResult;
            },
            .other => return error.TestUnexpectedResult,
        }
        const peak = counting.peakSince(base);
        if (peak > 4 << 20) {
            std.debug.print("the export as {t}: the engine held {d} bytes at once, more than {d}\n", .{ format, peak, @as(usize, 4 << 20) });
            failed = true;
        }
    }
    try testing.expect(!failed);
}
