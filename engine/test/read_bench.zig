//! What reads of a large record cost the engine's one thread: its time and the most memory it
//! holds at once while it answers. `zig build bench -Dbench=<mode> -Dbench_n=<n>`:
//!
//! - `reads <lines>`: one computer's record of `lines` lines, a checkpoint taken every 200, read
//!   by a client over the engine's socket: a page at its start, middle and end, the whole record
//!   page by page, the checkpoints and receipts, a receipt, exports, and `record.verify`. While
//!   the whole record is paged through, a second client asks for `engine.status` again and again:
//!   how long it waits is how long the engine's thread is held.
//! - `startup <scopes>`: the record of `scopes` computers, each in ten segments, and what a start
//!   of the engine costs on it, and whether it writes a segment again.
//! - `vault <secrets>`: what the check of the secret vault costs on a page of 300 strings, and its
//!   redaction on a hostile text, with `secrets` values held.
//! - `secrets <secrets>`: a record of 20,000 lines read as in `reads`, with `secrets` values held
//!   by the engine: what the check of each page for a value adds.
//! - `export <lines>`: a receipt of `lines` facts, each of another host, rendered as Markdown and
//!   as JSON lines.
//!
//! On the machine's own disk, with the engine built as it ships (runtime safety checks on). It
//! measures; it checks nothing, and no test runs it.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const loop = @import("loop");
const drivers = @import("drivers");
const client = @import("client");
const support = @import("support");

const receipts = @import("receipts");

const api = engine.api;
const sys = io.sys;
const json = io.json;

/// An allocator that counts the bytes it holds, and the most it held since `resetPeak`.
const Counting = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn resetPeak(self: *Counting) void {
        self.peak.store(self.live.load(.acquire), .release);
    }

    /// The most bytes held since `resetPeak`, above what was held then.
    fn peakAbove(self: *Counting, base: usize) usize {
        return self.peak.load(.acquire) -| base;
    }

    fn grew(self: *Counting, n: usize) void {
        const now = self.live.fetchAdd(n, .acq_rel) + n;
        _ = self.peak.fetchMax(now, .acq_rel);
    }

    fn shrank(self: *Counting, n: usize) void {
        _ = self.live.fetchSub(n, .acq_rel);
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
        if (new_len > memory.len) self.grew(new_len - memory.len) else self.shrank(memory.len - new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        if (new_len > memory.len) self.grew(new_len - memory.len) else self.shrank(memory.len - new_len);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
        self.shrank(memory.len);
    }
};

fn nowNs() u64 {
    return sys.tryAwakeNs() catch |err| switch (err) {
        error.ClockFailed => @panic("bench: no clock"),
    };
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn mib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1 << 20);
}

const t0: i64 = 1_764_288_000_000_000_000;

/// The fields of a line of the bench's record: a checkpoint's, or a tool call's with a command
/// long enough that a line is about 315 bytes, as in the audit of 30 November.
const Fields = struct {
    checkpoint: ?u64,
    n: u64,

    pub fn writeFields(f: Fields, jw: *json.Stringify) json.Error!void {
        if (f.checkpoint) |cp| {
            try jw.objectField("computer_id");
            try jw.write(@as(u64, 1));
            try jw.objectField("checkpoint");
            try jw.write(cp);
            try jw.objectField("parent");
            if (cp > 1) try jw.write(cp - 1) else try jw.write(null);
            try jw.objectField("taken");
            try jw.write(true);
            try jw.objectField("label");
            var buf: [32]u8 = undefined;
            try jw.write(std.fmt.bufPrint(&buf, "cp {d}", .{cp}) catch "cp");
            return;
        }
        try jw.objectField("tool");
        try jw.write("bench");
        try jw.objectField("command");
        var buf: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "cargo test --package silo-bench --line {d:0>8} -- xxxxxxxxxxxxxxxxxxxxxx", .{f.n}) catch "cargo";
        try jw.write(text);
    }
};

const checkpoint_every = 200;

/// Writes `lines` lines into the scope at `dir`, a checkpoint every `checkpoint_every`, and
/// returns how many checkpoints it took.
fn writeRecord(gpa: std.mem.Allocator, dir: [:0]const u8, computer: u64, lines: u64, segment_size_max: ?u64) !u64 {
    var scope = try recorder.Scope.open(gpa, dir, computer);
    defer scope.close();
    if (segment_size_max) |m| scope.segment_size_max = m;
    var checkpoints: u64 = 0;
    var n: u64 = 1;
    while (n <= lines) : (n += 1) {
        const is_cp = n % checkpoint_every == 0;
        if (is_cp) checkpoints += 1;
        const time = t0 + @as(i64, @intCast(n)) * std.time.ns_per_ms;
        try scope.append(time, if (is_cp) "computer_checkpoint" else "tool_call", .{ .outside_fact = .recorder }, Fields{ .checkpoint = if (is_cp) checkpoints else null, .n = n });
        if (n % 4096 == 0) try scope.commit();
    }
    try scope.commit();
    return checkpoints;
}

/// The history of a new engine at `data`, which is made, started and stopped.
fn newHistory(gpa: std.mem.Allocator, data: [:0]const u8, driver: drivers.Driver) !u128 {
    const e = try loop.Engine.start(gpa, .{ .data = data, .driver = driver, .clock_interval_ms = 3_600_000 });
    const h = @backingInt(e.state().history);
    e.deinit(.clean);
    return h;
}

fn scopeDir(buf: *sys.PathBuf, data: []const u8, history: u128, computer: u64) ![:0]const u8 {
    return sys.pathZ(buf, "{s}/record/h{x:0>32}/c{d}", .{ data, history, computer });
}

const Measure = struct { ns: u64, peak: usize };

fn say(name: []const u8, m: Measure, extra: []const u8) void {
    std.debug.print("{s:<44} {d:>10.1} ms  {d:>9.2} MiB  {s}\n", .{ name, ms(m.ns), mib(m.peak), extra });
}

/// A client asking for `engine.status` again and again, until told to stop: the longest it
/// waited for an answer.
const Prober = struct {
    reads: *client.ReadClient,
    stop: std.atomic.Value(bool) = .init(false),
    longest_ns: u64 = 0,
    asked: u64 = 0,

    fn run(self: *Prober) void {
        while (!self.stop.load(.acquire)) {
            const start = nowNs();
            const r = self.reads.readReply(&.{ .engine = .status }) catch return;
            self.reads.gpa.destroy(r);
            const took = nowNs() - start;
            self.asked += 1;
            if (took > self.longest_ns) self.longest_ns = took;
        }
    }
};

fn usage() noreturn {
    std.debug.print("usage: bench reads <lines> | startup <scopes> | vault <secrets> | secrets <secrets> | export <lines>\n", .{});
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) usage();
    const n = std.fmt.parseInt(u64, args[2], 10) catch usage();
    if (std.mem.eql(u8, args[1], "reads")) return benchReads(n);
    if (std.mem.eql(u8, args[1], "startup")) return benchStartup(n);
    if (std.mem.eql(u8, args[1], "vault")) return benchVault(n);
    if (std.mem.eql(u8, args[1], "secrets")) return benchSecrets(n);
    if (std.mem.eql(u8, args[1], "export")) return benchExport(n);
    usage();
}

/// The engine's allocator, counted, and what each read costs it.
const Bench = struct {
    counting: Counting = .{ .child = std.heap.c_allocator },
    reads: *client.ReadClient = undefined,

    /// Carries out `call`, and what it cost the engine: its time as the client waited for it, and
    /// the most memory the engine held at once above what it held before.
    fn read(b: *Bench, call: api.ReadCall) !struct { Measure, client.Answer } {
        const base = b.counting.live.load(.acquire);
        b.counting.resetPeak();
        const start = nowNs();
        const got = try b.reads.read(&call);
        return .{ .{ .ns = nowNs() - start, .peak = b.counting.peakAbove(base) }, got };
    }

    fn readAndSay(b: *Bench, name: []const u8, call: api.ReadCall) !void {
        const m, const got = try b.read(call);
        defer got.deinit(b.reads.gpa);
        var buf: [96]u8 = undefined;
        const extra = switch (got) {
            .bytes => |bytes| std.fmt.bufPrint(&buf, "{d} bytes of text", .{bytes.len}) catch "",
            .reply => |r| switch (api.tagOf(api.ReadReply, r)) {
                .refused => std.fmt.bufPrint(&buf, "refused {t}", .{api.caseOf(api.ReadReply, "refused", r).*}) catch "",
                .record_query => std.fmt.bufPrint(&buf, "{d} lines", .{std.mem.count(u8, api.caseOf(api.ReadReply, "record_query", r).lines.slice(), "\n")}) catch "",
                .checkpoints_list => std.fmt.bufPrint(&buf, "{d} rows", .{api.caseOf(api.ReadReply, "checkpoints_list", r).rows.len}) catch "",
                .receipts_list => std.fmt.bufPrint(&buf, "{d} rows", .{api.caseOf(api.ReadReply, "receipts_list", r).rows.len}) catch "",
                .receipts_get => std.fmt.bufPrint(&buf, "{d} facts, {d} more", .{ api.caseOf(api.ReadReply, "receipts_get", r).facts.len, api.caseOf(api.ReadReply, "receipts_get", r).omitted_facts }) catch "",
                .record_verify => std.fmt.bufPrint(&buf, "ok {}, {d} lines", .{ api.caseOf(api.ReadReply, "record_verify", r).ok, api.caseOf(api.ReadReply, "record_verify", r).checked_lines }) catch "",
                .receipts_export => "written",
                .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .secrets_list => "",
                .checkpoints_diff, .links_list_pending, .ports_list, .record_head => "",
            },
        };
        say(name, m, extra);
    }
};

fn page(after: ?u64, limit: ?u32) api.ReadCall {
    return .{ .record = .{ .query = .{ .computer = @fromBackingInt(1), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = limit, .after_seq = after } } };
}

fn exportCall(target: api.ReceiptGet, format: api.ExportFormat, include_record: bool, dest: []const u8) !api.ReadCall {
    return .{ .receipts = .{ .@"export" = .{ .target = target, .format = format, .include_record = include_record, .include_diffs = false, .dest_path = try api.Path.init(dest) } } };
}

fn benchReads(lines: u64) !void {
    const gpa = std.heap.c_allocator;
    var tmp = try support.TmpDir.make("bench-reads");
    defer support.removeTree(gpa, tmp.path());
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    var mock: drivers.MockDriver = .{};
    const history = try newHistory(gpa, data, mock.driver());
    var dir_buf: sys.PathBuf = undefined;
    const dir = try scopeDir(&dir_buf, data, history, 1);
    const write_start = nowNs();
    const checkpoints = try writeRecord(gpa, dir, 1, lines, null);
    var size: u64 = 0;
    {
        const names = try sys.listDir(gpa, dir);
        defer sys.freeNames(gpa, names);
        for (names) |name| {
            var p: sys.PathBuf = undefined;
            size += (try sys.stat(try sys.pathZ(&p, "{s}/{s}", .{ dir, name }))).size;
        }
    }
    std.debug.print("record: {d} lines, {d} checkpoints, {d:.1} MiB, written in {d:.0} ms\n\n", .{ lines, checkpoints, mib(size), ms(nowNs() - write_start) });
    std.debug.print("{s:<44} {s:>13}  {s:>13}\n", .{ "read", "engine time", "engine peak" });

    var b: Bench = .{};
    const start = nowNs();
    const running = try support.Running.start(b.counting.allocator(), .{ .data = data, .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    say("engine start", .{ .ns = nowNs() - start, .peak = b.counting.peak.load(.acquire) }, "");
    defer running.stop(b.counting.allocator()) catch |err| std.debug.print("stop: {t}\n", .{err});
    const opts: client.Options = .{ .io_timeout_ms = 600_000, .retries = 0 };
    b.reads = try client.ReadClient.open(gpa, data, opts);
    defer b.reads.close();

    try b.readAndSay("record.query, first 100 lines", page(null, 100));
    try b.readAndSay("record.query, 100 lines from the middle", page(lines / 2, 100));
    try b.readAndSay("record.query, last 100 lines", page(lines - 100, 100));

    // The whole record, page by page, while another client asks for the engine's status.
    {
        const prober_reads = try client.ReadClient.open(gpa, data, opts);
        defer prober_reads.close();
        var prober: Prober = .{ .reads = prober_reads };
        const thread = try std.Thread.spawn(.{}, Prober.run, .{&prober});
        const base = b.counting.live.load(.acquire);
        b.counting.resetPeak();
        const whole_start = nowNs();
        var pages = client.RecordPages.init(b.reads, page(null, null).record.query);
        defer pages.deinit();
        var got_lines: u64 = 0;
        var count: u64 = 0;
        while (try pages.next()) |p| switch (p) {
            .ok => |text| {
                got_lines += std.mem.count(u8, text, "\n");
                count += 1;
            },
            .refused => |code| {
                std.debug.print("whole record: refused {t}\n", .{code});
                break;
            },
        };
        const took = nowNs() - whole_start;
        prober.stop.store(true, .release);
        thread.join();
        var buf: [128]u8 = undefined;
        say("whole record through the client", .{ .ns = took, .peak = b.counting.peakAbove(base) }, std.fmt.bufPrint(&buf, "{d} pages, {d} lines; status waited up to {d:.1} ms ({d} asked)", .{ count, got_lines, ms(prober.longest_ns), prober.asked }) catch "");
    }

    try b.readAndSay("checkpoints.list", .{ .checkpoints = .{ .list = .{ .computer = @fromBackingInt(1), .after = null } } });
    try b.readAndSay("checkpoints.list, again", .{ .checkpoints = .{ .list = .{ .computer = @fromBackingInt(1), .after = null } } });
    try b.readAndSay("receipts.list", .{ .receipts = .{ .list = .{ .computer = @fromBackingInt(1), .since_ns = null, .until_ns = null, .after = null } } });
    const middle: api.ReceiptId = @fromBackingInt(checkpoints / 2);
    try b.readAndSay("receipts.get, a receipt of 200 lines", .{ .receipts = .{ .get = .{ .by_id = middle } } });
    try b.readAndSay("receipts.get, the last receipt", .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(checkpoints) } } });
    try b.readAndSay("receipts.export markdown, 200 lines, as text", .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = middle }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } });
    var out_buf: sys.PathBuf = undefined;
    const whole: api.ReceiptGet = .{ .between = .{ .computer = @fromBackingInt(1), .from = @fromBackingInt(1), .to = @fromBackingInt(checkpoints) } };
    try b.readAndSay("receipts.export markdown, whole record, file", try exportCall(whole, .markdown, true, try tmp.sub(&out_buf, "whole.md")));
    try b.readAndSay("receipts.export jsonl, whole record, file", try exportCall(whole, .jsonl, true, try tmp.sub(&out_buf, "whole.jsonl")));
    try b.readAndSay("record.verify", .{ .record = .{ .verify = .{ .computer = @fromBackingInt(1) } } });
}

fn benchStartup(scopes: u64) !void {
    const gpa = std.heap.c_allocator;
    var tmp = try support.TmpDir.make("bench-startup");
    defer support.removeTree(gpa, tmp.path());
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    var mock: drivers.MockDriver = .{};
    const history = try newHistory(gpa, data, mock.driver());
    // Ten segments of each scope: 2,000 lines of about 315 bytes, 64 KiB a segment.
    const per_scope = 2000;
    var c: u64 = 1;
    while (c <= scopes) : (c += 1) {
        var dir_buf: sys.PathBuf = undefined;
        _ = try writeRecord(gpa, try scopeDir(&dir_buf, data, history, c), c, per_scope, 64 << 10);
    }
    var dir_buf: sys.PathBuf = undefined;
    const last_dir = try scopeDir(&dir_buf, data, history, scopes);
    const segments = try recorder.listSegments(gpa, &sys.real, last_dir);
    defer gpa.free(segments);
    var seg_buf: sys.PathBuf = undefined;
    const last_seg = try sys.pathZ(&seg_buf, "{s}/{d:0>6}.silorec", .{ last_dir, segments[segments.len - 1] });
    const before = try sys.stat(last_seg);
    std.debug.print("record: {d} scopes of {d} lines in {d} segments each\n\n", .{ scopes, per_scope, segments.len });
    var counting: Counting = .{ .child = std.heap.c_allocator };
    for (0..3) |round| {
        counting.resetPeak();
        const start = nowNs();
        const e = try loop.Engine.start(counting.allocator(), .{ .data = data, .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
        const took = nowNs() - start;
        const peak = counting.peak.load(.acquire);
        e.deinit(.clean);
        const after = try sys.stat(last_seg);
        var buf: [64]u8 = undefined;
        say(std.fmt.bufPrint(&buf, "engine start {d}", .{round + 1}) catch "", .{ .ns = took, .peak = peak }, if (before.sameFile(after)) "last segment kept" else "last segment written again");
    }
}

fn benchVault(secrets: u64) !void {
    const gpa = std.heap.c_allocator;
    var vault = try loop.secret_vault.Vault.init(gpa);
    defer vault.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..secrets) |i| {
        var value: [64]u8 = undefined;
        for (&value) |*v| v.* = 'A' + r.uintLessThan(u8, 26);
        try vault.put(@fromBackingInt(i + 1), &value);
    }
    // A page of 300 strings of 200 bytes, none holding a value.
    var strings: [300][200]u8 = undefined;
    for (&strings) |*s| {
        for (s) |*ch| ch.* = 'a' + r.uintLessThan(u8, 26);
    }
    var start = nowNs();
    var found: usize = 0;
    for (&strings) |*s| found += @intFromBool(vault.appearsIn(s));
    say("vault.appearsIn, 300 strings of 200 bytes", .{ .ns = nowNs() - start, .peak = 0 }, "");

    // A value of 4096 bytes of one letter and a text of 64 KiB of it: matches that overlap.
    var long_vault = try loop.secret_vault.Vault.init(gpa);
    defer long_vault.deinit();
    const long_value: [4096]u8 = @splat('a');
    try long_vault.put(@fromBackingInt(1), &long_value);
    const text = try gpa.alloc(u8, 64 << 10);
    defer gpa.free(text);
    @memset(text, 'a');
    start = nowNs();
    const red = try long_vault.redact(gpa, text);
    gpa.free(red);
    say("vault.redact, 64 KiB of one letter", .{ .ns = nowNs() - start, .peak = 0 }, "");
    if (found != 0) std.debug.print("found {d}\n", .{found});
}

fn benchSecrets(secrets: u64) !void {
    const gpa = std.heap.c_allocator;
    var tmp = try support.TmpDir.make("bench-secrets");
    defer support.removeTree(gpa, tmp.path());
    var data_buf: sys.PathBuf = undefined;
    const data = try tmp.sub(&data_buf, "data");
    var mock: drivers.MockDriver = .{};
    const history = try newHistory(gpa, data, mock.driver());
    var dir_buf: sys.PathBuf = undefined;
    const lines = 20_000;
    const checkpoints = try writeRecord(gpa, try scopeDir(&dir_buf, data, history, 1), 1, lines, null);
    var b: Bench = .{};
    const running = try support.Running.start(b.counting.allocator(), .{ .data = data, .driver = mock.driver(), .clock_interval_ms = 3_600_000 });
    defer running.stop(b.counting.allocator()) catch |err| std.debug.print("stop: {t}\n", .{err});
    const opts: client.Options = .{ .io_timeout_ms = 600_000, .retries = 0 };
    b.reads = try client.ReadClient.open(gpa, data, opts);
    defer b.reads.close();
    const cl = try client.Client.open(gpa, data, opts);
    defer cl.close();
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..secrets) |i| {
        var value: [64]u8 = undefined;
        for (&value) |*v| v.* = 'A' + r.uintLessThan(u8, 26);
        var name_buf: [16]u8 = undefined;
        var hosts: api.SecretHosts = .{};
        try hosts.append(try api.Host.init("example.com"));
        const reply = try cl.call(&.{ .secrets = .{ .add = .{ .name = try api.SecretName.init(try std.fmt.bufPrint(&name_buf, "s{d}", .{i})), .allowed_hosts = hosts, .value = try api.SecretValue.init(&value) } } });
        switch (reply) {
            .accepted => {},
            .refused => |code| std.debug.print("secrets.add refused {t}\n", .{code}),
        }
    }
    std.debug.print("record: {d} lines; {d} secrets held\n\n", .{ lines, secrets });
    try b.readAndSay("record.query, first 100 lines", page(null, 100));
    try b.readAndSay("record.query, a full page", page(lines / 2, null));
    try b.readAndSay("receipts.get, a receipt of 200 lines", .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(checkpoints / 2) } } });
    try b.readAndSay("receipts.get, another receipt", .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(checkpoints / 2 + 1) } } });
}

fn benchExport(lines: u64) !void {
    const gpa = std.heap.c_allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |distinct| {
        _ = arena_state.reset(.retain_capacity);
        var text: std.ArrayList(u8) = .empty;
        var n: u64 = 1;
        while (n <= lines) : (n += 1) {
            var host_buf: [32]u8 = undefined;
            const host = if (distinct) try std.fmt.bufPrint(&host_buf, "h{d}.example.com", .{n}) else "pypi.org";
            try text.print(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"{s}\",\"bytes_out\":10,\"bytes_in\":20}}\n", .{ n, host });
        }
        try text.print(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"engine_event\":3}},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"computer_id\":1,\"checkpoint\":1}}\n", .{lines + 1});
        const parsed = try receipts.parseLines(arena, text.items);
        const marks = try receipts.marks(arena, parsed);
        const r = try receipts.receiptEndingAt("c1", parsed, marks, 1);
        for ([_]receipts.Format{ .markdown, .jsonl }) |format| {
            var counting: Counting = .{ .child = gpa };
            const start = nowNs();
            const out = try receipts.render(counting.allocator(), &r, format, false, false);
            const took = nowNs() - start;
            counting.allocator().free(out);
            var buf: [64]u8 = undefined;
            say(std.fmt.bufPrint(&buf, "render {t}, {d} hosts", .{ format, if (distinct) lines else 1 }) catch "", .{ .ns = took, .peak = counting.peak.load(.acquire) }, "");
        }
    }
}
