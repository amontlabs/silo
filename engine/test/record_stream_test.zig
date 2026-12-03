//! The lines of a computer's sources, sent by the helper's link (`managed_record.zig`) to a live
//! engine over `{data}/run/record.sock` (`record_server.zig`), and read back through the engine's
//! reads: the record, its checkpoints' cutoffs, receipts, their export and the hosts of a
//! computer (`lines-bypass-the-core`, `sources-number-their-lines-v2`).

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const loop = @import("loop");
const client = @import("client");
const support = @import("support");
const runner = @import("helper_runner");
const daemon = @import("helper_daemon");
const storage = @import("storage");

const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const rec = runner.managed_record;
const ring_drain = daemon.ring_drain;
const testing = std.testing;
const gpa = testing.allocator;

const secret_value = "streamsecretvalue77";

/// An engine on a directory of the test, with a Keychain in memory.
const Bench = struct {
    tmp: support.TmpDir,
    mock: drivers.MockDriver = .{},
    kc: io.keychain.Memory = .init(gpa),
    kc_iface: io.keychain.Keychain = undefined,
    running: ?*support.Running = null,
    reads: ?*client.ReadClient = null,
    calls: ?*client.Client = null,

    /// Starts the engine with the mock driver, or with `driver`.
    fn start(self: *Bench, name: []const u8, driver: ?drivers.Driver) !void {
        return self.startIdle(name, driver, 10 * 60 * 1000);
    }

    /// As `start`, a peer that sends nothing for `idle_ms` closed.
    fn startIdle(self: *Bench, name: []const u8, driver: ?drivers.Driver, idle_ms: u32) !void {
        self.kc_iface = self.kc.keychain();
        self.tmp = try support.TmpDir.make(name);
        self.running = try support.Running.start(gpa, .{ .data = self.tmp.path(), .driver = driver orelse self.mock.driver(), .clock_interval_ms = 3_600_000, .keychain = &self.kc_iface, .idle_timeout_ms = idle_ms });
        self.reads = try client.ReadClient.open(gpa, self.tmp.path(), .{});
        self.calls = try client.Client.open(gpa, self.tmp.path(), .{});
    }

    fn deinit(self: *Bench) void {
        if (self.calls) |c| c.close();
        if (self.reads) |r| r.close();
        if (self.running) |r| r.stop(gpa) catch |err| std.debug.print("stop: {t}\n", .{err});
        self.tmp.remove();
        self.kc.deinit();
    }

    fn call(self: *Bench, c: api.MutationCall) !void {
        const got = try self.calls.?.call(&c);
        try testing.expect(got == .accepted);
        try support.waitIdle(self.tmp.path());
    }

    fn setupMain(self: *Bench) !u64 {
        const got = try self.calls.?.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
        try support.waitIdle(self.tmp.path());
        return @backingInt(got.accepted.computer.computer);
    }

    /// Every line of `computer`'s record, as `record.query` hands them out, page after page.
    fn record(self: *Bench, arena: std.mem.Allocator, computer: u64) ![]const u8 {
        var all: std.ArrayList(u8) = .empty;
        var after: ?u64 = null;
        while (true) {
            const q: api.RecordQuery = .{ .computer = @fromBackingInt(computer), .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = 500, .after_seq = after };
            const r = try self.reads.?.readReply(&.{ .record = .{ .query = q } });
            defer gpa.destroy(r);
            const page = switch (client.replyAs(.record_query, r)) {
                .answer => |p| p,
                .refused, .other => return error.TestUnexpectedResult,
            };
            try all.appendSlice(arena, page.lines.slice());
            after = page.next_seq orelse break;
        }
        return all.items;
    }
};

/// Lines of `text` that hold every one of `needles`.
fn linesWith(text: []const u8, needles: []const []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        for (needles) |needle| {
            if (std.mem.indexOf(u8, line, needle) == null) break;
        } else n += 1;
    }
    return n;
}

/// Waits until the recorder acknowledged every line of each of `streams`.
fn waitHeld(link: *rec.Link, streams: []const rec.Stream) !void {
    const deadline = (try sys.tryAwakeNs()) + 10 * std.time.ns_per_s;
    while ((try sys.tryAwakeNs()) < deadline) {
        var all = true;
        for (streams) |s| {
            const n = link.snapshot(s);
            if (!n.welcomed or n.acked != n.next_n - 1 or n.len != 0) all = false;
        }
        if (all) return;
        sys.sleepMs(5);
    }
    return error.Timeout;
}

/// A line of the boundary as `boundary.record.Record` writes it.
fn boundary(link: *rec.Link, comptime fields: []const u8) void {
    const hook = link.boundaryHook();
    hook.line_fn(hook.ctx, "{\"t\":1,\"computer\":\"00000000000000aa\"," ++ fields ++ "}\n");
}

fn kernelRecord(kind: ring_drain.Kind, pser: u32, text: []const u8, gap_before: u32) ring_drain.Record {
    return .{
        .ring = .proc,
        .seq = 0,
        .kind = kind,
        .flags = 0,
        .gap_before = gap_before,
        .gap_more = false,
        .generation = 0,
        .stale = false,
        .ts = 0,
        .pid = 42,
        .pser = pser,
        .ino = 0,
        .gen = 0,
        .tid = 3,
        .dev = 0,
        .aux32 = 0,
        .aux = 0,
        .text = text,
        .text_whole = true,
        .passed_over_before = 0,
    };
}

fn fileFact(ino: u64, size: u64) storage.observer.Event {
    return .{ .fact = .{ .commit = 7, .fact = .{ .op = .create, .file = .{ .dev = 1, .ino = ino, .gen = 1 }, .size = size }, .checksum_unchecked = false } };
}

const all_streams = [_]rec.Stream{ .boundary, .disk_tap, .kernel_ring };

test "a helper's lines reach the record over record.sock: facts, reports, gaps, a secret's value replaced, cutoffs, receipts and hosts" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-stream", null);
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.setupMain();
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try b.call(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init(secret_value) } } });

    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200 });
    var link_alive = true;
    defer if (link_alive) link.destroy();
    try link.start();

    // Before the first checkpoint.
    boundary(link, "\"kind\":\"connection\",\"id\":1,\"host\":\"pypi.org\",\"address\":\"151.101.0.223:443\",\"way\":\"passed\",\"ech\":false,\"sent\":120,\"received\":4096");
    boundary(link, "\"kind\":\"connection\",\"id\":2,\"host\":\"evil.example\",\"address\":\"10.0.0.9:443\",\"way\":\"refused\",\"why\":\"not-allowed\",\"ech\":false");
    boundary(link, "\"kind\":\"model\",\"id\":3,\"request\":1,\"side\":\"reply\",\"fact\":\"tool_use Bash ls\"");
    boundary(link, "\"kind\":\"model\",\"id\":3,\"request\":1,\"side\":\"request\",\"fact\":\"model claude-x tokens 12\"");
    // The value of a secret the boundary did not know of: the recorder's filter takes it out.
    boundary(link, "\"kind\":\"first-seen-host\",\"host\":\"" ++ secret_value ++ ".example\"");
    link.diskEvent(fileFact(12, 5), null);
    link.diskEvent(.{ .gap = .{ .reason = .table_full, .block = 9 } }, null);
    const tap = link.kernelTap();
    const exec = kernelRecord(.exec, 7, "make\x00all\x00", 0);
    tap.record(tap.ctx, &exec);
    // Two records the kernel dropped before this one: an exact gap of two.
    const exit = kernelRecord(.exit, 7, "", 2);
    tap.record(tap.ctx, &exit);
    try waitHeld(link, &all_streams);

    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = try api.Label.init("first") } } });
    // After it.
    boundary(link, "\"kind\":\"connection\",\"id\":4,\"host\":\"files.pythonhosted.org\",\"address\":\"151.101.1.63:443\",\"way\":\"passed\",\"ech\":false,\"sent\":80,\"received\":900");
    boundary(link, "\"kind\":\"closed\",\"id\":4,\"host\":\"files.pythonhosted.org\",\"requests\":2,\"sent\":80,\"received\":900");
    link.diskEvent(fileFact(13, 77), null);
    try waitHeld(link, &all_streams);
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = try api.Label.init("second") } } });

    const text = try b.record(arena, main);
    // The boundary's facts, as the receipts read them.
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"host_reached\"", "\"is\":\"fact\"", "\"host\":\"pypi.org\"", "\"way\":\"passed\"", "\"bytes_out\":120", "\"bytes_in\":4096" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"host_reached\"", "\"host\":\"evil.example\"", "\"way\":\"refused\"", "\"denied\":true" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"host_reached\"", "\"host\":\"files.pythonhosted.org\"", "\"way\":\"closed\"", "\"requests\":2" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"tool_call\"", "\"fact\":\"tool_use Bash ls\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"model_call\"", "\"side\":\"request\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"first_seen_host\"", "\"outside\":\"boundary\"" }));
    // The disk tap's.
    try testing.expectEqual(@as(usize, 2), linesWith(text, &.{ "\"kind\":\"file_change\"", "\"outside\":\"disk_tap\"", "\"op\":\"create\"", "\"is\":\"fact\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"disk_gap\"", "\"reason\":\"table_full\"" }));
    // The kernel's reports, and the two it dropped as a gap of exactly two.
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"process\"", "\"is\":\"report\"", "\"inside\":\"kernel_ring\"", "\"op\":\"exec\"", "\"argv\":[\"make\",\"all\"]" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"process\"", "\"is\":\"report\"", "\"op\":\"exit\"" }));
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{ "\"kind\":\"gap\"", "\"first\":2", "\"missing\":2" }));
    // Every count opened with a mark naming its source.
    try testing.expectEqual(@as(usize, 3), linesWith(text, &.{ "\"mark\":\"count_open\"", "\"source_version\":1" }));
    // The secret's value never reached the record.
    try testing.expect(std.mem.indexOf(u8, text, secret_value) == null);
    // Each checkpoint names the last line of each count before its moment.
    try testing.expectEqual(@as(usize, 2), linesWith(text, &.{ "\"kind\":\"computer_checkpoint\"", "\"source_counts\":[" }));

    // The receipt between the two checkpoints holds the facts after the first, and none before.
    const r = try b.reads.?.readReply(&.{ .receipts = .{ .get = .{ .between = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2) } } } });
    defer gpa.destroy(r);
    const receipt = switch (client.replyAs(.receipts_get, r)) {
        .answer => |x| x,
        .refused, .other => return error.TestUnexpectedResult,
    };
    var host_facts: usize = 0;
    var file_facts: usize = 0;
    for (receipt.facts.constSlice()) |f| switch (f.kind) {
        .host_reached => host_facts += 1,
        .file_change => file_facts += 1,
        .model_call, .tool_call, .gap => {},
    };
    try testing.expectEqual(@as(usize, 2), host_facts);
    try testing.expectEqual(@as(usize, 1), file_facts);
    // Its export holds the lines of its span.
    const got = try b.reads.?.read(&.{ .receipts = .{ .@"export" = .{ .target = .{ .between = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2) } }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } });
    defer got.deinit(gpa);
    const exported = switch (got) {
        .bytes => |t| t,
        .reply => return error.TestUnexpectedResult,
    };
    try testing.expect(std.mem.indexOf(u8, exported, "files.pythonhosted.org") != null);
    try testing.expect(std.mem.indexOf(u8, exported, "pypi.org\"") == null);
    try testing.expect(std.mem.indexOf(u8, exported, secret_value) == null);

    // The hosts the boundary saw the computer reach, and refused it.
    const hr = try b.reads.?.readReply(&.{ .network = .{ .list_hosts = .{ .computer = @fromBackingInt(main) } } });
    defer gpa.destroy(hr);
    const lists = switch (client.replyAs(.network_list_hosts, hr)) {
        .answer => |x| x,
        .refused, .other => return error.TestUnexpectedResult,
    };
    try expectHosts(&.{ "pypi.org", "files.pythonhosted.org" }, lists.seen.constSlice());
    try expectHosts(&.{"evil.example"}, lists.denied.constSlice());
    try expectHosts(&.{}, lists.allowed.constSlice());
    // With the mock driver: no SSH, and no file changes to compare checkpoints by.
    try expectRefused(&b, .{ .computers = .{ .ssh_info = .{ .computer = @fromBackingInt(main) } } }, .not_supported_in_mvp);
    try expectRefused(&b, .{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } }, .not_supported_in_mvp);
    const got_main = try b.reads.?.readReply(&.{ .computers = .{ .get = .{ .computer = @fromBackingInt(main) } } });
    defer gpa.destroy(got_main);
    switch (client.replyAs(.computers_get, got_main)) {
        .answer => |row| try testing.expectEqual(@as(usize, 0), row.ssh_alias.slice().len),
        .refused, .other => return error.TestUnexpectedResult,
    }

    // The link stops: each count ends with its final number.
    link.destroy();
    link_alive = false;
    const ended = try b.record(arena, main);
    try testing.expectEqual(@as(usize, 3), linesWith(ended, &.{"\"mark\":\"count_end\""}));
    try testing.expectEqual(@as(usize, 0), linesWith(ended, &.{"\"cause\":\"source_died\""}));
}

fn expectHosts(want: []const []const u8, got: []const api.Host) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g.slice());
}

fn expectRefused(b: *Bench, call: api.ReadCall, code: api.ErrorCode) !void {
    const r = try b.reads.?.readReply(&call);
    defer gpa.destroy(r);
    switch (r.*) {
        .refused => |c| try testing.expectEqual(code, c),
        else => return error.TestUnexpectedResult,
    }
}

/// One frame to the recorder: its envelope and a frame of `recorder.counts`.
fn sendFrame(fd: sys.Fd, computer: u64, origin: [2]u8, frame: []const u8) !void {
    var buf: [256]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], @intCast(10 + frame.len), .little);
    std.mem.writeInt(u64, buf[4..12], computer, .little);
    buf[12] = origin[0];
    buf[13] = origin[1];
    @memcpy(buf[14..][0..frame.len], frame);
    try socket.sendAll(fd, buf[0 .. 14 + frame.len]);
}

/// An answer of the recorder as the link carries it: for `computer` and `origin`, what it is and
/// its first two numbers.
fn readAnswer(fd: sys.Fd, computer: u64, origin: [2]u8) !struct { what: u8, a: u64, b: u64 } {
    var reply: [rec.reply_size]u8 = undefined;
    try testing.expectEqual(reply.len, try socket.recvFull(fd, &reply));
    try testing.expectEqual(@as(u32, rec.reply_body_size), std.mem.readInt(u32, reply[0..4], .little));
    try testing.expectEqual(computer, std.mem.readInt(u64, reply[4..12], .little));
    try testing.expectEqualSlices(u8, &origin, reply[12..14]);
    return .{ .what = reply[14], .a = std.mem.readInt(u64, reply[15..23], .little), .b = std.mem.readInt(u64, reply[23..31], .little) };
}

fn hello(buf: *[21]u8, process: u64) []const u8 {
    buf[0] = 1;
    std.mem.writeInt(u64, buf[1..9], process, .little);
    std.mem.writeInt(u32, buf[9..13], 1, .little);
    std.mem.writeInt(u64, buf[13..21], 0, .little);
    return buf;
}

test "a source whose process ends without its final number leaves a gap of unknown size; a frame of no computer, or as the recorder, is refused" {
    var b: Bench = .{ .tmp = undefined };
    try b.start("record-died", null);
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const main = try b.setupMain();
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/run/record.sock", .{b.tmp.path()});
    const probe = [2]u8{ 1, 1 };

    {
        const fd = try socket.connect(path);
        defer sys.close(fd);
        socket.setTimeouts(fd, 5000);
        var h: [21]u8 = undefined;
        try sendFrame(fd, main, probe, hello(&h, 77));
        const welcome = try readAnswer(fd, main, probe);
        try testing.expectEqual(@as(u8, 1), welcome.what);
        const count = welcome.a;
        var line: [64]u8 = undefined;
        line[0] = 2;
        std.mem.writeInt(u64, line[1..9], count, .little);
        std.mem.writeInt(u64, line[9..17], 1, .little);
        line[17] = 4;
        @memcpy(line[18..22], "note");
        @memcpy(line[22..29], "{\"x\":1}");
        try sendFrame(fd, main, probe, line[0..29]);
        const ack = try readAnswer(fd, main, probe);
        try testing.expectEqual(@as(u8, 2), ack.what);
        try testing.expectEqual(count, ack.a);
        try testing.expectEqual(@as(u64, 1), ack.b);
        // The process ends here, its count not ended.
    }
    const deadline = (try sys.tryAwakeNs()) + 5 * std.time.ns_per_s;
    while (true) {
        const text = try b.record(arena, main);
        if (linesWith(text, &.{ "\"kind\":\"gap\"", "\"cause\":\"source_died\"", "\"after\":1", "\"missing\":null" }) == 1) break;
        if ((try sys.tryAwakeNs()) > deadline) return error.Timeout;
        sys.sleepMs(10);
    }
    try testing.expectEqual(@as(usize, 1), linesWith(try b.record(arena, main), &.{ "\"kind\":\"note\"", "\"is\":\"report\"", "\"inside\":\"probe\"" }));

    // A computer the engine does not hold, and a source that claims to be the recorder: closed
    // before anything is written.
    for ([_]struct { u64, [2]u8 }{ .{ main + 1000, probe }, .{ main, .{ 0, 3 } }, .{ main, .{ 2, 0 } } }) |bad| {
        const fd = try socket.connect(path);
        defer sys.close(fd);
        socket.setTimeouts(fd, 5000);
        var h: [21]u8 = undefined;
        try sendFrame(fd, bad[0], bad[1], hello(&h, 78));
        var reply: [rec.reply_size]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try socket.recvFull(fd, &reply));
    }
    // Only the probe's count was ever opened.
    try testing.expectEqual(@as(usize, 1), linesWith(try b.record(arena, main), &.{"\"mark\":\"count_open\""}));
}

/// A driver's SSH for the test: every name an alias, through Silo's entries file.
fn testSshInfo(_: *anyopaque, _: engine.core.ids.ComputerId, name: []const u8) ?api.SshInfo {
    var cmd: [64]u8 = undefined;
    return .{
        .ssh_alias = api.SshAlias.init(name) catch return null,
        .user = api.SshUser.init("silo") catch return null,
        .config_installed = false,
        .ssh_command = api.SshCommand.init(std.fmt.bufPrint(&cmd, "ssh -F entries {s}", .{name}) catch return null) catch return null,
    };
}

fn testSshAlias(_: *anyopaque, _: engine.core.ids.ComputerId, name: []const u8) ?api.SshAlias {
    return api.SshAlias.init(name) catch null;
}

fn diskFact(op: @import("matcher").types.FileOp, ino: u64, size: u64) storage.observer.Event {
    return .{ .fact = .{ .commit = 7, .fact = .{ .op = op, .file = .{ .dev = 1, .ino = ino, .gen = 1 }, .size = size }, .checksum_unchecked = false } };
}

test "a driver with SSH and the disk tap: ssh_info, the alias, and checkpoints compared by the file changes between them" {
    var b: Bench = .{ .tmp = undefined };
    var d = b.mock.driver();
    d.ssh_info_fn = testSshInfo;
    d.ssh_alias_fn = testSshAlias;
    d.supports_diff = true;
    try b.start("record-diff", d);
    defer b.deinit();
    const main = try b.setupMain();

    const r = try b.reads.?.readReply(&.{ .computers = .{ .ssh_info = .{ .computer = @fromBackingInt(main) } } });
    defer gpa.destroy(r);
    switch (client.replyAs(.computers_ssh_info, r)) {
        .answer => |info| {
            try testing.expectEqualStrings("main", info.ssh_alias.slice());
            try testing.expectEqualStrings("ssh -F entries main", info.ssh_command.slice());
        },
        .refused, .other => return error.TestUnexpectedResult,
    }
    const l = try b.reads.?.readReply(&.{ .computers = .{ .list = {} } });
    defer gpa.destroy(l);
    switch (client.replyAs(.computers_list, l)) {
        .answer => |list| try testing.expectEqualStrings("main", list.rows.constSlice()[0].ssh_alias.slice()),
        .refused, .other => return error.TestUnexpectedResult,
    }

    const link = try rec.Link.create(gpa, b.tmp.path(), main, .{ .retry_ms = 20, .heartbeat_ms = 200 });
    defer link.destroy();
    try link.start();
    link.diskEvent(diskFact(.create, 12, 5), null);
    link.diskEvent(diskFact(.create, 13, 1), null);
    try waitHeld(link, &.{.disk_tap});
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });
    link.diskEvent(diskFact(.write, 12, 9), null);
    link.diskEvent(diskFact(.unlink, 13, 0), null);
    link.diskEvent(diskFact(.create, 15, 4), null);
    // Made and gone between the two: no row.
    link.diskEvent(diskFact(.create, 16, 2), null);
    link.diskEvent(diskFact(.unlink, 16, 0), null);
    // A name linked to a file is a path made.
    link.diskEvent(diskFact(.link, 18, 6), null);
    try waitHeld(link, &.{.disk_tap});
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });
    // After the second: no row either.
    link.diskEvent(diskFact(.create, 17, 2), null);
    try waitHeld(link, &.{.disk_tap});
    try b.call(.{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(main), .label = null } } });

    const Want = struct { path: []const u8, kind: api.DiffKind, before: ?u64, after: ?u64 };
    const want = [_]Want{
        .{ .path = "<inode 12>", .kind = .changed, .before = 5, .after = 9 },
        .{ .path = "<inode 13>", .kind = .removed, .before = 1, .after = null },
        .{ .path = "<inode 15>", .kind = .added, .before = null, .after = 4 },
        .{ .path = "<inode 18>", .kind = .added, .before = null, .after = 6 },
    };
    for ([_]?u32{ null, 1 }) |after| {
        const dr = try b.reads.?.readReply(&.{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = after } } });
        defer gpa.destroy(dr);
        const rows = switch (client.replyAs(.checkpoints_diff, dr)) {
            .answer => |x| x.rows.constSlice(),
            .refused, .other => return error.TestUnexpectedResult,
        };
        const from: usize = if (after) |a| a else 0;
        try testing.expectEqual(want.len - from, rows.len);
        for (want[from..], rows) |w, row| {
            try testing.expectEqualStrings(w.path, row.path.slice());
            try testing.expectEqual(w.kind, row.kind);
            try testing.expectEqual(w.before, row.size_before);
            try testing.expectEqual(w.after, row.size_after);
        }
    }
    try expectRefused(&b, .{ .checkpoints = .{ .diff = .{ .computer = @fromBackingInt(main), .from = @fromBackingInt(1), .to = @fromBackingInt(9), .after = null } } }, .unknown_checkpoint);
}

test "an engine whose record socket cannot be made does not start, and leaves no socket of its callers behind" {
    var tmp = try support.TmpDir.make("record-sock-fails");
    defer tmp.remove();
    var b1: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&b1, "run"));
    // A directory where the record's socket goes: it cannot be removed to make the socket.
    var b2: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try tmp.sub(&b2, "run/record.sock"));
    var mock: drivers.MockDriver = .{};
    try testing.expectError(error.ListenFailed, loop.Engine.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .keychain = null }));
    var b3: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try tmp.sub(&b3, "run/engine.sock")));
}

test "a source that sends nothing past the idle time is closed, its count left open to take up again" {
    var b: Bench = .{ .tmp = undefined };
    try b.startIdle("record-idle", null, 300);
    defer b.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const main = try b.setupMain();
    var path_buf: sys.PathBuf = undefined;
    const path = try sys.pathZ(&path_buf, "{s}/run/record.sock", .{b.tmp.path()});
    const probe = [2]u8{ 1, 1 };
    const fd = try socket.connect(path);
    defer sys.close(fd);
    socket.setTimeouts(fd, 5000);
    var h: [21]u8 = undefined;
    try sendFrame(fd, main, probe, hello(&h, 77));
    try testing.expectEqual(@as(u8, 1), (try readAnswer(fd, main, probe)).what);
    // Nothing more is sent: the engine closes the peer.
    var more: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try socket.recvFull(fd, &more));
    const text = try b.record(arena_state.allocator(), main);
    try testing.expectEqual(@as(usize, 1), linesWith(text, &.{"\"mark\":\"count_open\""}));
    try testing.expectEqual(@as(usize, 0), linesWith(text, &.{"\"cause\":\"source_died\""}));
}

test "an engine whose start fails on any allocation, the record's server among them, leaves no socket and frees all it took" {
    var tmp = try support.TmpDir.make("record-start-oom");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    var b1: sys.PathBuf = undefined;
    var b2: sys.PathBuf = undefined;
    const engine_sock = try tmp.sub(&b1, "run/engine.sock");
    const record_sock = try tmp.sub(&b2, "run/record.sock");
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        if (loop.Engine.start(failing.allocator(), .{ .data = tmp.path(), .driver = mock.driver(), .keychain = null })) |e| {
            e.deinit(.clean);
            try testing.expect(fail_index > 0);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectError(error.NotFound, sys.stat(engine_sock));
            try testing.expectError(error.NotFound, sys.stat(record_sock));
        }
        try testing.expect(fail_index < 10_000);
    }
}
