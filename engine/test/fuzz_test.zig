//! Every parser of bytes the engine did not write itself this run, fuzzed
//! (`fuzz-untrusted-parsers`): the protocol's header and messages, the sealing of a call, the
//! saved state and the slots of the log, the record's segments, lines and head, its times, the
//! receipts' lines, and the names of the record's directories. Each target reads any bytes
//! without a crash, a hang or a broken assertion, and what it reads whole it writes back the
//! same. `zig build test` runs every target on its corpus; `zig build test-fuzz --fuzz` fuzzes
//! them where the system supports it.
//!
//! Each format is also tested here on both sides of its limits, and round-trips.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const receipts = @import("receipts");
const loop = @import("loop");

const api = engine.api;
const core = engine.core;
const codec = core.codec;
const sys = io.sys;
const json = io.json;
const segment = recorder.segment;
const recording = loop.recording;
const SimSys = io.sim_sys.SimSys;
const Smith = std.testing.Smith;
const testing = std.testing;
const gpa = testing.allocator;

/// The bytes the fuzzer hands out, up to the size of `buf`.
fn bytesOf(smith: *Smith, buf: []u8, hash: u32) []u8 {
    return buf[0..smith.sliceWithHash(buf, hash)];
}

/// A corpus entry as `bytesOf` reads it: its length, then its bytes.
fn entry(list: *std.ArrayList([]const u8), bytes: []const u8) !void {
    const e = try gpa.alloc(u8, 4 + bytes.len);
    std.mem.writeInt(u32, e[0..4], @intCast(bytes.len), .little);
    @memcpy(e[4..], bytes);
    try list.append(gpa, e);
}

fn freeCorpus(list: *std.ArrayList([]const u8)) void {
    for (list.items) |e| gpa.free(e);
    list.deinit(gpa);
}

fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
    return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
}

// ---------------------------------------------------------------------------------------------
// The protocol: frames, messages and sealing
// ---------------------------------------------------------------------------------------------

fn fuzzHeader(_: void, smith: *Smith) anyerror!void {
    var buf: [api.header_size]u8 = undefined;
    const got = bytesOf(smith, &buf, 0x4801);
    if (got.len != buf.len) return;
    const h = api.decodeHeader(&buf) catch |err| {
        // Every failure has a verdict: closed, or refused by name.
        _ = api.headerVerdict(err);
        return;
    };
    // What decodes whole encodes back to the same bytes.
    var again: [api.header_size]u8 = undefined;
    api.encodeHeader(h, &again);
    try testing.expectEqualSlices(u8, &buf, &again);
}

test "fuzz: a frame's header" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var buf: [api.header_size]u8 = undefined;
    for ([_]api.Kind{ .hello, .register, .request, .read, .follow, .reply, .events }) |kind| {
        api.encodeHeader(header(kind, 7, 3, "body"), &buf);
        try entry(&corpus, &buf);
    }
    try entry(&corpus, &@as([api.header_size]u8, @splat(0xff)));
    try testing.fuzz({}, fuzzHeader, .{ .corpus = corpus.items });
}

/// Decodes `bytes` as a `T`; one that decodes is encoded and decoded again to the same value.
fn roundTrip(comptime T: type, bytes: []const u8, out: *T, again: *T, buf: []u8) !void {
    api.decodeAll(T, bytes, out) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return,
    };
    const encoded = try api.encodeToBuffer(T, out, buf);
    try api.decodeAll(T, encoded, again);
    try testing.expectEqualSlices(u8, &api.digest(T, out), &api.digest(T, again));
}

/// The messages a peer sends the engine, and those the engine sends a client.
const Messages = struct {
    request: *api.Request,
    request_again: *api.Request,
    sealed: *api.SealedRequest,
    sealed_again: *api.SealedRequest,
    read: *api.Read,
    read_again: *api.Read,
    reply: *api.ReplyBody,
    reply_again: *api.ReplyBody,
    events: *api.Events,
    events_again: *api.Events,
    hello: *api.Hello,
    hello_again: *api.Hello,
    out: *[api.body_size_max]u8,

    fn make() !Messages {
        var m: Messages = undefined;
        inline for (@typeInfo(Messages).@"struct".field_names) |name| {
            @field(m, name) = try gpa.create(@typeInfo(@FieldType(Messages, name)).pointer.child);
        }
        return m;
    }

    fn destroy(m: *const Messages) void {
        inline for (@typeInfo(Messages).@"struct".field_names) |name| gpa.destroy(@field(m, name));
    }
};

fn fuzzMessages(m: *const Messages, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, api.body_size_max);
    defer gpa.free(buf);
    const body = bytesOf(smith, buf, 0x4d01);
    try roundTrip(api.Request, body, m.request, m.request_again, m.out);
    try roundTrip(api.SealedRequest, body, m.sealed, m.sealed_again, m.out);
    try roundTrip(api.Read, body, m.read, m.read_again, m.out);
    try roundTrip(api.ReplyBody, body, m.reply, m.reply_again, m.out);
    try roundTrip(api.Events, body, m.events, m.events_again, m.out);
    try roundTrip(api.Hello, body, m.hello, m.hello_again, m.out);
    // Sealing reads the body as a request: what it seals is a request the core reads, and the
    // value it takes out ends the body.
    const key: [32]u8 = @splat(0x5e);
    const sealed = api.seal(&key, header(.request, 1, 1, body), body, m.out, m.request) catch return;
    try api.decodeAll(api.SealedRequest, sealed.body, m.sealed);
    if (sealed.secret_value) |v| try testing.expect(std.mem.endsWith(u8, body, v));
}

test "fuzz: the messages of the protocol, and the sealing of a call" {
    const m = try Messages.make();
    defer m.destroy();
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const calls = [_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
        .{ .secrets = .{ .add = .{ .name = try api.SecretName.init("github"), .allowed_hosts = hosts, .value = try api.SecretValue.init("ghp_value") } } },
        .{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = try api.Label.init("first") } } },
        .{ .ports = .{ .open = .{ .computer = @fromBackingInt(1), .guest_port = 8080, .kind = .forward } } },
    };
    for (calls) |c| {
        const request: api.Request = .{ .history = @fromBackingInt(9), .call = c };
        try entry(&corpus, try api.encodeToBuffer(api.Request, &request, m.out));
    }
    const read: api.Read = .{ .history = @fromBackingInt(9), .call = .{ .computers = .{ .list = {} } } };
    try entry(&corpus, try api.encodeToBuffer(api.Read, &read, m.out));
    var hello: api.Hello = .{ .versions = .{}, .role = .app };
    try hello.versions.append(1);
    try entry(&corpus, try api.encodeToBuffer(api.Hello, &hello, m.out));
    try testing.fuzz(&m, fuzzMessages, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// The saved state and the log
// ---------------------------------------------------------------------------------------------

const Saved = struct {
    state: *core.State,
    again: *core.State,
    buf: []u8,
    base: []const u8,
};

fn fuzzState(s: *const Saved, smith: *Smith) anyerror!void {
    const bytes = bytesOf(smith, s.buf, 0x5301);
    const saved = codec.decodeState(bytes, s.state) catch |err| switch (err) {
        error.StateDamaged, error.VersionUnsupported => return,
    };
    // A state that reads is one the engine could be in, and writes back the same.
    try s.state.check();
    const out = try gpa.alloc(u8, codec.state_size_max);
    defer gpa.free(out);
    const encoded = try codec.encodeState(s.state, saved.save, out);
    _ = try codec.decodeState(encoded, s.again);
    try testing.expectEqualSlices(u8, &api.digest(core.State, s.state), &api.digest(core.State, s.again));
}

fn fuzzLog(s: *const Saved, smith: *Smith) anyerror!void {
    var slots_buf: [3][core.limits.log_slot_size]u8 = undefined;
    var slots: [3][]const u8 = undefined;
    for (&slots, &slots_buf, 0..) |*slot, *b, i| {
        slot.* = bytesOf(smith, b, 0x4c01 + @as(u32, @intCast(i)));
        if (codec.decodeSlotHeader(slot.*)) |_| {} else |_| {}
    }
    const replayed = codec.replay(.none, s.state, s.base, &slots) catch |err| switch (err) {
        error.StateDamaged, error.LogDamaged, error.VersionUnsupported, error.CountersExhausted => return,
    };
    try testing.expect(replayed.applied <= slots.len);
    try s.state.check();
}

/// A state of every kind of row, saved; and the log of three inputs after it.
fn savedFixture(s: *Saved, corpus: *std.ArrayList([]const u8), log: *std.ArrayList([]const u8)) !void {
    core.invariants.fixture(s.state);
    const out = try gpa.alloc(u8, codec.state_size_max);
    defer gpa.free(out);
    const bytes = try codec.encodeState(s.state, 1, out);
    s.base = try gpa.dupe(u8, bytes);
    try entry(corpus, bytes);
    var slot: [core.limits.log_slot_size]u8 = undefined;
    var n: u64 = 0;
    while (n < 3) : (n += 1) {
        const body: core.input.Body = .{ .clock = .{ .awake_ns = 2000 + n } };
        const written = try codec.encodeSlot(.{ .input = s.state.last_input + 1 + n, .save = 1, .history = s.state.history, .wall_ns = 5, .awake_ns = 6 }, &body, &slot);
        try entry(log, written);
    }
}

test "fuzz: a saved state, and the slots of the log replayed over it" {
    var s: Saved = .{
        .state = try gpa.create(core.State),
        .again = try gpa.create(core.State),
        .buf = try gpa.alloc(u8, codec.state_size_max),
        .base = "",
    };
    defer {
        gpa.destroy(s.state);
        gpa.destroy(s.again);
        gpa.free(s.buf);
        gpa.free(s.base);
    }
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var log: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&log);
    try savedFixture(&s, &corpus, &log);
    try testing.fuzz(&s, fuzzState, .{ .corpus = corpus.items });
    // The log's corpus: its three slots, one after the other, as `fuzzLog` reads them.
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    for (log.items) |e| try joined.appendSlice(gpa, e);
    try testing.fuzz(&s, fuzzLog, .{ .corpus = &.{joined.items} });
}

test "a saved state cut short or changed anywhere is damage, and one written reads back the same" {
    const state = try gpa.create(core.State);
    defer gpa.destroy(state);
    const back = try gpa.create(core.State);
    defer gpa.destroy(back);
    core.invariants.fixture(state);
    const buf = try gpa.alloc(u8, codec.state_size_max);
    defer gpa.free(buf);
    const bytes = try codec.encodeState(state, 4, buf);
    try testing.expectEqual(@as(u64, 4), (try codec.decodeState(bytes, back)).save);
    try testing.expectEqualSlices(u8, &api.digest(core.State, state), &api.digest(core.State, back));
    // Every length short of the whole: damage, never a state.
    var len: usize = 0;
    while (len < bytes.len) : (len += 1) try testing.expectError(error.StateDamaged, codec.decodeState(bytes[0..len], back));
    // One more byte: damage.
    const longer = try gpa.alloc(u8, bytes.len + 1);
    defer gpa.free(longer);
    @memcpy(longer[0..bytes.len], bytes);
    longer[bytes.len] = 0;
    try testing.expectError(error.StateDamaged, codec.decodeState(longer, back));
    // A bit changed anywhere: the checksum holds it.
    var at: usize = 0;
    while (at < bytes.len) : (at += 1 + at / 8) {
        bytes[at] ^= 0x10;
        defer bytes[at] ^= 0x10;
        try testing.expectError(error.StateDamaged, codec.decodeState(bytes, back));
    }
}

test "a slot cut at every length is torn, and one written reads back the same" {
    var slot: [core.limits.log_slot_size]u8 = undefined;
    const body: core.input.Body = .{ .clock = .{ .awake_ns = 77 } };
    const s: codec.Slot = .{ .input = 3, .save = 2, .history = @fromBackingInt(5), .wall_ns = -1, .awake_ns = std.math.maxInt(u64) };
    const written = try codec.encodeSlot(s, &body, &slot);
    var back: core.input.Body = undefined;
    try testing.expectEqualDeep(s, try codec.decodeSlot(written, &back));
    try testing.expectEqualDeep(body, back);
    var len: usize = 0;
    while (len < written.len) : (len += 1) try testing.expectError(error.Torn, codec.decodeSlotHeader(written[0..len]));
}

// ---------------------------------------------------------------------------------------------
// The record: segments, lines, heads
// ---------------------------------------------------------------------------------------------

fn fuzzSegment(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const bytes = bytesOf(smith, buf, 0x5201);
    if (bytes.len >= segment.header_size) {
        if (segment.decodeHeader(bytes[0..segment.header_size])) |h| {
            var again: [segment.header_size]u8 = undefined;
            segment.encodeHeader(h, &again);
            try testing.expectEqualDeep(h, try segment.decodeHeader(&again));
        } else |_| {}
    }
    // Every frame a segment's bytes hold, and every line in one: read or refused, never more.
    var frames: segment.Frames = .{ .bytes = bytes };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var count: usize = 0;
    while (count <= bytes.len) : (count += 1) {
        switch (frames.next()) {
            .line => |l| if (segment.parseLineHead(arena.allocator(), l.bytes)) |_| {} else |_| {},
            .end, .torn, .damaged => break,
        }
    } else return error.FramesWithoutEnd;
    if (segment.parseLineHead(arena.allocator(), bytes)) |_| {} else |_| {}
}

/// A scope's files: its first segment, and its head.
fn scopeFiles(segment_out: *std.ArrayList(u8), head_out: *std.ArrayList(u8)) !void {
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.mkdirDurable("/r");
    const ops = sim.ops();
    var scope = try recorder.Scope.openWithSys(gpa, &ops, "/r/c1", 1);
    defer scope.close();
    const Note = struct {
        n: u64,
        pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
            try jw.objectField("n");
            try jw.write(f.n);
        }
    };
    for (1..4) |n| try scope.append(1_764_288_000_000_000_000 + @as(i64, @intCast(n)), .fact, "note", .{ .engine_event = .{ .seq = n, .history = 5 } }, Note{ .n = n });
    try scope.commit();
    var name_buf: [32]u8 = undefined;
    var path_buf: sys.PathBuf = undefined;
    const first = try sys.pathZ(&path_buf, "/r/c1/{s}", .{segment.segmentName(&name_buf, 1)});
    try segment_out.appendSlice(gpa, sim.contents(first) orelse return error.TestUnexpectedResult);
    try head_out.appendSlice(gpa, sim.contents("/r/c1/head").?);
}

test "fuzz: a segment's header, its frames and its lines" {
    var seg: std.ArrayList(u8) = .empty;
    defer seg.deinit(gpa);
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    try scopeFiles(&seg, &head);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try entry(&corpus, seg.items);
    try entry(&corpus, seg.items[segment.header_size..]);
    try testing.fuzz({}, fuzzSegment, .{ .corpus = corpus.items });
}

fn fuzzHeadFile(_: void, smith: *Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const bytes = bytesOf(smith, &buf, 0x4801);
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.writeDurable("/r/c1/head", bytes);
    const ops = sim.ops();
    const h = recorder.readHeadFileWithSys(gpa, &ops, "/r/c1") catch |err| switch (err) {
        error.Damaged => return,
        error.ReadFailed, error.NameTooLong, error.OutOfMemory => return err,
    };
    // A head that reads names a line.
    try testing.expect(h.?.seq > 0);
}

test "fuzz: a scope's head file" {
    var seg: std.ArrayList(u8) = .empty;
    defer seg.deinit(gpa);
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    try scopeFiles(&seg, &head);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try entry(&corpus, head.items);
    try entry(&corpus, "{\"v\":1,\"seq\":0,\"hash\":\"\",\"segment\":1}\n");
    try entry(&corpus, "{\"v\":2,\"seq\":1,\"hash\":\"00\",\"segment\":1}\n");
    try testing.fuzz({}, fuzzHeadFile, .{ .corpus = corpus.items });
}

test "a segment's header at every length and every change, and one written reads back" {
    const h: segment.Header = .{ .computer = 3, .segment = 7, .first_seq = 99, .prev = @splat(0xab) };
    var bytes: [segment.header_size]u8 = undefined;
    segment.encodeHeader(h, &bytes);
    try testing.expectEqualDeep(h, try segment.decodeHeader(&bytes));
    var at: usize = 0;
    while (at < bytes.len) : (at += 1) {
        bytes[at] ^= 0x01;
        defer bytes[at] ^= 0x01;
        // A change is damage, or a format this build does not read; never the same header.
        if (segment.decodeHeader(&bytes)) |other| {
            try testing.expect(!std.meta.eql(other, h));
        } else |_| {}
    }
}

// ---------------------------------------------------------------------------------------------
// Times, receipts, names
// ---------------------------------------------------------------------------------------------

fn fuzzTime(_: void, smith: *Smith) anyerror!void {
    var buf: [64]u8 = undefined;
    const text = bytesOf(smith, &buf, 0x5401);
    const t = json.parseRfc3339(text) orelse return;
    // A time that reads is the one its own form writes.
    var out: [30]u8 = undefined;
    try testing.expectEqualStrings(text, json.rfc3339(&out, t));
}

test "fuzz: a line's time" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for ([_][]const u8{ "1970-01-01T00:00:00.000000000Z", "2026-11-28T10:00:00.123456789Z", "2262-04-11T23:47:16.854775807Z", "2024-02-29T23:59:59.999999999Z", "2023-02-29T00:00:00.000000000Z" }) |t| try entry(&corpus, t);
    try testing.fuzz({}, fuzzTime, .{ .corpus = corpus.items });
}

test "a time written reads back the same, and every time past the limits does not read" {
    var buf: [30]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x7123);
    const r = prng.random();
    for (0..2000) |_| {
        const t = r.intRangeAtMost(i64, 0, std.math.maxInt(i64));
        try testing.expectEqual(@as(?i64, t), json.parseRfc3339(json.rfc3339(&buf, t)));
    }
    for ([_]i64{ 0, 1, std.time.ns_per_s - 1, std.time.ns_per_s, std.math.maxInt(i64) - 1, std.math.maxInt(i64) }) |t| {
        try testing.expectEqual(@as(?i64, t), json.parseRfc3339(json.rfc3339(&buf, t)));
    }
    try testing.expectEqual(@as(?i64, 0), json.parseRfc3339("1970-01-01T00:00:00.000000000Z"));
    try testing.expectEqual(@as(?i64, std.math.maxInt(i64)), json.parseRfc3339("2262-04-11T23:47:16.854775807Z"));
    const refused = [_][]const u8{
        // One nanosecond past the last instant there is.
        "2262-04-11T23:47:16.854775808Z",
        "1969-12-31T23:59:59.999999999Z",
        "2026-02-29T00:00:00.000000000Z",
        "2026-13-01T00:00:00.000000000Z",
        "2026-00-01T00:00:00.000000000Z",
        "2026-01-32T00:00:00.000000000Z",
        "2026-01-01T24:00:00.000000000Z",
        "2026-01-01T00:60:00.000000000Z",
        "2026-01-01T00:00:60.000000000Z",
        "2026-01-01T00:00:00.00000000Z",
        "2026-01-01T00:00:00.0000000000Z",
        "2026-01-01T00:00:00.000000000",
        "2026-01-01 00:00:00.000000000Z",
        "",
    };
    for (refused) |t| {
        if (json.parseRfc3339(t)) |got| {
            std.debug.print("{s} read as {d}\n", .{ t, got });
            return error.TestUnexpectedResult;
        }
    }
}

fn fuzzReceipts(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 8192);
    defer gpa.free(buf);
    const text = bytesOf(smith, buf, 0x5201);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = receipts.parseLines(a, text) catch |err| switch (err) {
        error.Damaged => return,
        error.OutOfMemory => return err,
    };
    // Lines that read make receipts that render.
    const all = try receipts.marks(a, lines);
    for (all) |m| {
        const r = receipts.receiptEndingAt("c1", lines, all, m.checkpoint) catch continue;
        _ = try receipts.render(a, &r, .markdown, true, true);
        _ = try receipts.render(a, &r, .jsonl, true, true);
    }
}

test "fuzz: the lines a receipt is made of" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try entry(&corpus,
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"done"}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2}
        \\
    );
    try entry(&corpus, "{\"seq\":1}\n{\n");
    try testing.fuzz({}, fuzzReceipts, .{ .corpus = corpus.items });
}

fn fuzzNames(_: void, smith: *Smith) anyerror!void {
    var buf: [48]u8 = undefined;
    const text = bytesOf(smith, &buf, 0x4e01);
    if (recording.parseU64(text)) |n| {
        var out: [24]u8 = undefined;
        // A number that reads is decimal digits: written back, it is the same number.
        try testing.expectEqual(@as(?u64, n), recording.parseU64(try std.fmt.bufPrint(&out, "{d}", .{n})));
    }
    if (recording.computerOfScope(text)) |id| {
        // A computer's directory that reads is named back to the same computer.
        try testing.expect(id != 0);
        var out: [24]u8 = undefined;
        try testing.expectEqual(@as(?u64, id), recording.computerOfScope(recorder.scopeName(&out, id)));
    }
    _ = segment.segmentNumber(text);
}

test "fuzz: the names of the record's directories and files" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for ([_][]const u8{ "c1", "c18446744073709551615", "engine", "000001.silorec", "c0", "c-1" }) |name| try entry(&corpus, name);
    try testing.fuzz({}, fuzzNames, .{ .corpus = corpus.items });
}

test "a number and a computer's directory, on both sides of their limits" {
    try testing.expectEqual(@as(?u64, 0), recording.parseU64("0"));
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), recording.parseU64("18446744073709551615"));
    for ([_][]const u8{ "18446744073709551616", "", "-1", "+1", " 1", "1 ", "0x1", "1.0", "01", "00" }) |bad| {
        if (recording.parseU64(bad)) |n| {
            std.debug.print("{s} read as {d}\n", .{ bad, n });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(@as(?u64, 1), recording.computerOfScope("c1"));
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), recording.computerOfScope("c18446744073709551615"));
    for ([_][]const u8{ "c0", "c", "", "engine", "C1", "c18446744073709551616", "c-1", "h1", "c+1", "c01" }) |bad| {
        try testing.expectEqual(@as(?u64, null), recording.computerOfScope(bad));
    }
}
