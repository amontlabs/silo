//! Every parser of bytes the engine did not write itself this run, fuzzed
//! (`fuzz-untrusted-parsers`): the protocol's header and messages (a follow among them), the
//! sealing of a call, validation of what reaches the core (a call's body, a URL a program asked
//! to open, a clock), the saved state and the slots of the log, with their checksums made to
//! hold again so the bytes behind them are read too, the record's segments, lines and head, a
//! scope opened, verified and queried over them, its times, the receipts' lines and every form
//! a receipt is written in from them, the names of the record's directories, the vault's
//! redaction of any text, and the escaping of any text (`io/printable.zig` and the JSON
//! encoder's strings), which never lets a control or an invisible character reach a terminal.
//! Each target reads any bytes without a crash, a hang or a broken assertion, and what it reads
//! whole it writes back the same. `zig build test` runs every target on its corpus; `zig build test-fuzz --fuzz` fuzzes
//! them where the system supports it. Tests planted with a broken parser, check or redaction
//! show the targets catch it (`check-must-catch-a-fault`).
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
    follow: *api.Follow,
    follow_again: *api.Follow,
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
    try roundTrip(api.Follow, body, m.follow, m.follow_again, m.out);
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
    try hello.versions.append(api.version);
    try entry(&corpus, try api.encodeToBuffer(api.Hello, &hello, m.out));
    const follow: api.Follow = .{ .history = @fromBackingInt(9), .after = @fromBackingInt(41) };
    try entry(&corpus, try api.encodeToBuffer(api.Follow, &follow, m.out));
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
    // Made to hold its checksum again, so the bytes behind it are read, not refused at the door.
    if (smith.valueWithHash(bool, 0x5302) and bytes.len >= codec.state_header_size) codec.resealState(bytes);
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
        const bytes = bytesOf(smith, b, 0x4c01 + @as(u32, @intCast(i)));
        // Made to hold its checksum again, so its header and body are read past it.
        if (smith.valueWithHash(bool, 0x4c11 + @as(u32, @intCast(i))) and bytes.len >= 32) codec.resealSlot(bytes);
        slot.* = bytes;
        if (codec.decodeSlotHeader(slot.*)) |_| {} else |_| {}
    }
    const replayed = codec.replay(.none, s.state, s.base, &slots) catch |err| switch (err) {
        error.StateDamaged, error.LogDamaged, error.VersionUnsupported, error.CountersExhausted => return,
    };
    try testing.expect(replayed.applied <= slots.len);
    try s.state.check();
}

/// A corpus entry as `bytesOf` reads it, then a flag that is set: its checksum is made to hold.
fn resealedEntry(list: *std.ArrayList([]const u8), bytes: []const u8) !void {
    const e = try gpa.alloc(u8, 4 + bytes.len + 8);
    std.mem.writeInt(u32, e[0..4], @intCast(bytes.len), .little);
    @memcpy(e[4..][0..bytes.len], bytes);
    std.mem.writeInt(u64, e[4 + bytes.len ..][0..8], 1, .little);
    try list.append(gpa, e);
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
    // The saved state with bytes changed past its header and its checksum made to hold again:
    // read past the checksum, and refused or read whole.
    for ([_]usize{ 0, 7, 100, 1000 }) |at| {
        const changed = try gpa.dupe(u8, s.base);
        defer gpa.free(changed);
        const i = @min(codec.state_header_size + at, changed.len - 1);
        changed[i] ^= 0x5a;
        try resealedEntry(&corpus, changed);
    }
    try testing.fuzz(&s, fuzzState, .{ .corpus = corpus.items });
    // The log's corpus: its three slots, each followed by its flag to make its checksum hold
    // again, as `fuzzLog` reads them; then the same with the last byte of each slot changed and
    // every flag set.
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    var resealed: std.ArrayList(u8) = .empty;
    defer resealed.deinit(gpa);
    for (log.items) |e| {
        try joined.appendSlice(gpa, e);
        try joined.appendSlice(gpa, &std.mem.toBytes(@as(u64, 0)));
        try resealed.appendSlice(gpa, e);
        resealed.items[resealed.items.len - 1] ^= 0x01;
        try resealed.appendSlice(gpa, &std.mem.toBytes(@as(u64, 1)));
    }
    try testing.fuzz(&s, fuzzLog, .{ .corpus = &.{ joined.items, resealed.items } });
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
    // Lines that read make receipts that render, and show a terminal nothing they must not:
    // JSON lines keep a tab between two values, and Markdown holds no `<` at all, so no text of
    // the record is read as HTML.
    const all = try receipts.marks(a, lines);
    for (all) |m| {
        const r = receipts.receiptEndingAt("c1", lines, all, m.checkpoint) catch continue;
        const md = try receipts.render(a, &r, .markdown, true, true);
        if (!terminalSafe(md, false)) return error.MarkdownShowsControl;
        if (std.mem.indexOfScalar(u8, md, '<') != null) return error.MarkdownHoldsTag;
        const jl = try receipts.render(a, &r, .jsonl, true, true);
        if (!terminalSafe(jl, true)) return error.JsonLinesShowControl;
        var it = std.mem.splitScalar(u8, jl, '\n');
        while (it.next()) |line| if (line.len > 0) {
            _ = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch return error.JsonLineNotJson;
        };
        const b = try receipts.bundle(a, &r, true, true);
        if (!terminalSafe(b.receipt_md, false) or !terminalSafe(b.record_jsonl.?, true) or !terminalSafe(b.diffs_json.?, true)) return error.BundleShowsControl;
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
    try entry(&corpus,
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"a|b<i>`\u009b\u202e\u2028","bytes_out":1}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"file_change","path":"```\u0000</code>\u00ad\udb40\udc41"}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"t`o<b>","text":"\\\\<x>&\u0007"}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","checkpoint":1}
        \\
    );
    try testing.fuzz({}, fuzzReceipts, .{ .corpus = corpus.items });
}

/// Whether `out` shows a terminal no control character but the newline, and the tab with `tab`;
/// no DEL, no C1 control, no byte that is not UTF-8, and no bidi, zero-width, separator or tag
/// character. Written apart from `io/printable.zig`, which it checks.
fn terminalSafe(out: []const u8, tab: bool) bool {
    var i: usize = 0;
    while (i < out.len) {
        const b = out[i];
        if (b == '\n' or (tab and b == '\t') or (b >= 0x20 and b < 0x7f)) {
            i += 1;
            continue;
        }
        if (b < 0x80) return false;
        const len = std.unicode.utf8ByteSequenceLength(b) catch return false;
        if (i + len > out.len) return false;
        const cp = std.unicode.utf8Decode(out[i..][0..len]) catch return false;
        if (cp < 0xa0 or cp == 0xad or cp == 0x61c or cp == 0x180e or (cp >= 0x200b and cp <= 0x200f) or (cp >= 0x2028 and cp <= 0x202e) or
            (cp >= 0x2060 and cp <= 0x206f) or cp == 0xfeff or (cp >= 0xfff9 and cp <= 0xfffb) or (cp >= 0xe0000 and cp <= 0xe007f)) return false;
        i += len;
    }
    return true;
}

const StringWriter = fn (*std.Io.Writer, []const u8) std.Io.Writer.Error!void;

/// Fails unless `write` writes `text` as one JSON string that shows a terminal nothing it must
/// not, and that reads back as `text` when `text` is UTF-8.
fn checkJsonString(comptime write: StringWriter, text: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(&aw.writer, text);
    if (!terminalSafe(aw.written(), false)) return error.StringShowsControl;
    const back = std.json.parseFromSlice([]const u8, gpa, aw.written(), .{}) catch return error.StringNotJson;
    defer back.deinit();
    if (std.unicode.utf8ValidateSlice(text) and !std.mem.eql(u8, back.value, text)) return error.StringReadsBackOther;
}

fn fuzzPrintable(_: void, smith: *Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const text = bytesOf(smith, &buf, 0x5901);
    try checkJsonString(json.writeStringLiteral, text);
    // Text for a person: nothing it must not show, a tab among them.
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try io.printable.writeEscaped(&aw.writer, text);
    if (!terminalSafe(aw.written(), false)) return error.EscapedShowsControl;
    // JSON made safe: whatever the bytes, nothing it must not show; JSON stays the same JSON.
    aw.clearRetainingCapacity();
    try io.printable.writeSafeJson(&aw.writer, text);
    if (!terminalSafe(aw.written(), true)) return error.SafeJsonShowsControl;
    if (std.json.parseFromSlice(std.json.Value, gpa, text, .{})) |want| {
        defer want.deinit();
        const got = std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{}) catch return error.SafeJsonNotJson;
        defer got.deinit();
        const a = try std.json.Stringify.valueAlloc(gpa, want.value, .{});
        defer gpa.free(a);
        const b = try std.json.Stringify.valueAlloc(gpa, got.value, .{});
        defer gpa.free(b);
        if (!std.mem.eql(u8, a, b)) return error.SafeJsonMeansOther;
    } else |_| {}
    // A cut: a start of the text, at most `max` bytes, at most three short of them, and UTF-8
    // when the text is.
    const max = smith.valueWithHash(u16, 0x5902) % (text.len + 2);
    const cut = io.printable.cut(text, max);
    try testing.expect(std.mem.startsWith(u8, text, cut));
    try testing.expect(cut.len <= max or cut.len == text.len);
    if (text.len > max) try testing.expect(cut.len + 3 >= max);
    if (std.unicode.utf8ValidateSlice(text)) try testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "fuzz: the escaping of any text, as JSON, for a person, and cut to a size" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for ([_][]const u8{
        "plain",                                       "\x1b[2J\x07\x7f",                  "\xc2\x9b\xc2\x85\u{202e}\u{2066}\u{200b}\u{feff}\u{ad}",
        "\u{2028}\u{2029}\u{e0041}\u{1f600}caf\u{e9}", "\xff\xe2\x80\xc0\xaf\xed\xa0\x80", "{\"a\":[\"\\u009b\",1,\t\"\u{202e}\"]}\n{}",
        "\"\\\n\r\t\x08\x0c",
    }) |t| try entry(&corpus, t);
    try testing.fuzz({}, fuzzPrintable, .{ .corpus = corpus.items });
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

// ---------------------------------------------------------------------------------------------
// Validation: what reaches the core
// ---------------------------------------------------------------------------------------------

/// Fails unless every URL `valid` takes is one a browser of the Mac may be handed: `http` or
/// `https`, something after it, and printable ASCII with no space.
fn checkUrl(comptime valid: fn ([]const u8) bool, url: []const u8) !void {
    if (!valid(url)) return;
    const rest = if (std.mem.startsWith(u8, url, "https://")) url[8..] else if (std.mem.startsWith(u8, url, "http://")) url[7..] else return error.UrlWithoutScheme;
    if (rest.len == 0) return error.UrlEmpty;
    for (url) |c| if (c <= 0x20 or c > 0x7e) return error.UrlWithByteNotPrintable;
}

fn fuzzValidate(_: void, smith: *Smith) anyerror!void {
    var buf: [api.body_size_max]u8 = undefined;
    const body = bytesOf(smith, &buf, 0x5601);
    // A call's sealed body, as the core reads it: validated the same twice, or refused twice.
    const raw: core.input.Raw = .{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, body), .sealed = body } };
    const first = core.input.validate(&raw);
    const second = core.input.validate(&raw);
    if (first) |a| {
        const b = try second;
        try testing.expectEqualSlices(u8, std.mem.asBytes(&a.body), std.mem.asBytes(&b.body));
    } else |err| try testing.expectError(err, second);
    // A URL a program asked to open: taken only when it is one.
    const url = body[0..@min(body.len, api.Url.capacity)];
    try checkUrl(core.input.validUrl, url);
    const link: core.input.Raw = .{ .observation = .{ .link_requested = .{ .computer = @fromBackingInt(1), .url = try api.Url.init(url), .callback_port = null } } };
    if (core.input.validate(&link)) |_| try testing.expect(core.input.validUrl(url)) else |_| {}
    // A clock, at any time.
    var at: [8]u8 = @splat(0);
    @memcpy(at[0..@min(8, body.len)], body[0..@min(8, body.len)]);
    const clock: core.input.Raw = .{ .clock = .{ .awake_ns = std.mem.readInt(u64, &at, .little) } };
    if (core.input.validate(&clock)) |_| {} else |_| {}
}

test "fuzz: validation of a call's body, a URL a program asked to open, and a clock" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var out: [api.body_size_max]u8 = undefined;
    var sealed_req: api.SealedRequest = .{ .history = @fromBackingInt(9), .call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } } };
    try entry(&corpus, try api.encodeToBuffer(api.SealedRequest, &sealed_req, &out));
    sealed_req.call = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } };
    try entry(&corpus, try api.encodeToBuffer(api.SealedRequest, &sealed_req, &out));
    for ([_][]const u8{ "https://login.example.com/cb?code=1", "http://a", "https://", "https://a b", "ftp://a", "https://a\x7f" }) |u| try entry(&corpus, u);
    try testing.fuzz({}, fuzzValidate, .{ .corpus = corpus.items });
}

test "a URL on both sides of its limits" {
    // The longest URL a link holds.
    const longest = comptime blk: {
        var url: [api.Url.capacity]u8 = @splat('a');
        url[0..8].* = "https://".*;
        break :blk url;
    };
    for ([_][]const u8{ "http://a", "https://a", "https://!~", &longest }) |good| {
        try testing.expect(core.input.validUrl(good));
    }
    for ([_][]const u8{ "", "http://", "https://", "https//a", "HTTPS://a", "https://a b", "https://a\x20", "https://\x7f", "https://\x00", "https://a\xff", " https://a" }) |bad| {
        if (core.input.validUrl(bad)) {
            std.debug.print("taken: {s}\n", .{bad});
            return error.TestUnexpectedResult;
        }
    }
}

// ---------------------------------------------------------------------------------------------
// The vault's redaction
// ---------------------------------------------------------------------------------------------

/// Fails unless `redact` leaves no form of a value the vault holds in `text`, outside the
/// placeholders it writes.
fn checkRedact(comptime redact: fn (*const loop.secret_vault.Vault, std.mem.Allocator, []const u8) error{OutOfMemory}![]u8, v: *const loop.secret_vault.Vault, values: []const []const u8, text: []const u8) !void {
    const out = try redact(v, gpa, text);
    defer gpa.free(out);
    // Each placeholder is cut out, a byte no form holds in its place, so that what remains is
    // what the text held outside every match.
    var forms_of: [2]loop.secret_vault.Forms = undefined;
    for (values, 0..) |value, i| forms_of[i].fill(value);
    defer for (forms_of[0..values.len]) |*f| f.wipe();
    const cut = for (0..256) |b| {
        const byte: u8 = @intCast(b);
        if (!inAnyForm(forms_of[0..values.len], byte)) break byte;
    } else return;
    const rest = try gpa.dupe(u8, out);
    defer gpa.free(rest);
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, rest, at, "silo-secret-")) |i| {
        var end = i + "silo-secret-".len;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        @memset(rest[i..end], cut);
        at = end;
    }
    for (forms_of[0..values.len]) |*f| if (f.foundIn(rest)) return error.ValueLeftAfterRedaction;
}

fn inAnyForm(forms_of: []const loop.secret_vault.Forms, byte: u8) bool {
    for (forms_of) |*f| {
        for (f.slices()) |form| {
            if (std.mem.indexOfScalar(u8, form, byte) != null) return true;
        }
    }
    return false;
}

fn vaultRedact(v: *const loop.secret_vault.Vault, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    return v.redact(a, text);
}

fn fuzzRedact(_: void, smith: *Smith) anyerror!void {
    var first_buf: [24]u8 = undefined;
    var second_buf: [24]u8 = undefined;
    var text_buf: [512]u8 = undefined;
    const first = bytesOf(smith, &first_buf, 0x5701);
    const second = bytesOf(smith, &second_buf, 0x5702);
    const text = bytesOf(smith, &text_buf, 0x5703);
    var v = try loop.secret_vault.Vault.init(gpa);
    defer v.deinit();
    var values: [2][]const u8 = undefined;
    var n: usize = 0;
    for ([_][]const u8{ first, second }) |value| {
        if (value.len == 0) continue;
        try v.put(@fromBackingInt(n + 1), value);
        values[n] = value;
        n += 1;
    }
    try checkRedact(vaultRedact, &v, values[0..n], text);
}

fn redactCorpus(corpus: *std.ArrayList([]const u8)) !void {
    const cases = [_][3][]const u8{
        .{ "hunter2", "", "https://x/?a=hunter2&b=aHVudGVyMg&c=aHVudGVyMg==" },
        .{ "a\"b\\c", "b\\c+/", "{\"v\":\"a\\\"b\\\\c\"} b\\c+/ YVwiYlxj" },
        .{ "abcd", "cdef", "xxabcdefyy silo-secret-1 abcdabcd" },
        .{ "~~~???", "?", "fn5+Pz8/ fn5-Pz8_ ~~~???" },
    };
    for (cases) |case| {
        var e: std.ArrayList(u8) = .empty;
        defer e.deinit(gpa);
        for (case) |part| {
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(part.len), .little);
            try e.appendSlice(gpa, &len);
            try e.appendSlice(gpa, part);
        }
        try corpus.append(gpa, try e.toOwnedSlice(gpa));
    }
}

test "fuzz: the vault's redaction of any text, with any two values" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try redactCorpus(&corpus);
    try testing.fuzz({}, fuzzRedact, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// A scope of the record opened, verified and queried over any segment
// ---------------------------------------------------------------------------------------------

/// Fails unless a scope whose first segment and head are `seg` and `head` reads the same to every
/// reader: a scope that verifies whole opens for writing, and its query hands out every line it
/// verified. Nothing crashes on any bytes.
fn checkScope(seg: []const u8, head: ?[]const u8) !void {
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.writeDurable("/r/c1/000001.silorec", seg);
    if (head) |h| sim.writeDurable("/r/c1/head", h);
    const ops = sim.ops();
    const report = try recorder.verifyWithSys(gpa, &ops, "/r/c1", 1);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const page = recorder.queryWithSys(gpa, &ops, "/r/c1", 1, .{}, &out);
    switch (report.outcome) {
        .intact => {
            const p = try page;
            try testing.expectEqual(report.lines, p.lines);
        },
        .damaged, .torn_tail, .version_unsupported => {},
    }
    var scope = recorder.Scope.openWithSys(gpa, &ops, "/r/c1", 1) catch |err| switch (err) {
        error.Damaged, error.VersionUnsupported => {
            switch (report.outcome) {
                .intact => return error.IntactScopeDoesNotOpen,
                .damaged, .torn_tail, .version_unsupported => return,
            }
        },
        else => return err,
    };
    defer scope.close();
    // What opened verifies whole against the head its writer holds.
    try testing.expectEqual(recorder.Outcome.intact, (try scope.verify()).outcome);
}

fn fuzzScope(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    var head_buf: [256]u8 = undefined;
    const seg = bytesOf(smith, buf, 0x5801);
    const head = bytesOf(smith, &head_buf, 0x5802);
    try checkScope(seg, if (head.len == 0) null else head);
}

test "fuzz: a scope opened, verified and queried over any segment and head" {
    var seg: std.ArrayList(u8) = .empty;
    defer seg.deinit(gpa);
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    try scopeFiles(&seg, &head);
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    // Whole with its head, with no head, cut short, and changed in a line.
    for ([_]struct { cut: usize, flip: ?usize, head: bool }{
        .{ .cut = seg.items.len, .flip = null, .head = true },
        .{ .cut = seg.items.len, .flip = null, .head = false },
        .{ .cut = seg.items.len - 7, .flip = null, .head = true },
        .{ .cut = seg.items.len - 7, .flip = null, .head = false },
        .{ .cut = seg.items.len, .flip = segment.header_size + 20, .head = true },
    }) |case| {
        var e: std.ArrayList(u8) = .empty;
        defer e.deinit(gpa);
        const bytes = try gpa.dupe(u8, seg.items[0..case.cut]);
        defer gpa.free(bytes);
        if (case.flip) |at| bytes[at] ^= 0x01;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(bytes.len), .little);
        try e.appendSlice(gpa, &len);
        try e.appendSlice(gpa, bytes);
        const h: []const u8 = if (case.head) head.items else "";
        std.mem.writeInt(u32, &len, @intCast(h.len), .little);
        try e.appendSlice(gpa, &len);
        try e.appendSlice(gpa, h);
        try corpus.append(gpa, try e.toOwnedSlice(gpa));
    }
    try testing.fuzz({}, fuzzScope, .{ .corpus = corpus.items });
}

// ---------------------------------------------------------------------------------------------
// Planted: the targets catch a parser, a check or a redaction that is broken
// ---------------------------------------------------------------------------------------------

test "planted: a URL check that takes a space is caught" {
    const takesSpace = struct {
        fn valid(url: []const u8) bool {
            return std.mem.startsWith(u8, url, "https://") and url.len > 8;
        }
    }.valid;
    try testing.expectError(error.UrlWithByteNotPrintable, checkUrl(takesSpace, "https://a b"));
    try checkUrl(core.input.validUrl, "https://a b");
}

test "planted: a JSON string that leaves a C1 control or a bidi control as it is, is caught" {
    const plain = struct {
        fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
            var jw: json.Stringify = .{ .writer = w };
            jw.write(text) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
            };
        }
    }.write;
    for ([_][]const u8{ "a\xc2\x9bb", "a\u{202e}b" }) |text| {
        try testing.expectError(error.StringShowsControl, checkJsonString(plain, text));
        try checkJsonString(json.writeStringLiteral, text);
    }
}

test "planted: a redaction that leaves a value in base64 is caught" {
    const rawOnly = struct {
        fn redact(v: *const loop.secret_vault.Vault, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
            const out = try a.dupe(u8, text);
            const value = v.value(@fromBackingInt(1)) orelse return out;
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, out, at, value)) |i| {
                @memset(out[i..][0..value.len], '*');
                at = i + value.len;
            }
            return out;
        }
    }.redact;
    var v = try loop.secret_vault.Vault.init(gpa);
    defer v.deinit();
    try v.put(@fromBackingInt(1), "hunter2");
    const values = [_][]const u8{"hunter2"};
    try testing.expectError(error.ValueLeftAfterRedaction, checkRedact(rawOnly, &v, &values, "a=hunter2&b=aHVudGVyMg"));
    try checkRedact(vaultRedact, &v, &values, "a=hunter2&b=aHVudGVyMg");
}

test "a head that names a line its segment does not hold is damage to the writer and to every reader" {
    var seg: std.ArrayList(u8) = .empty;
    defer seg.deinit(gpa);
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    try scopeFiles(&seg, &head);
    try checkScope(seg.items, head.items);
    const wrong = try gpa.dupe(u8, head.items);
    defer gpa.free(wrong);
    const at = std.mem.indexOf(u8, wrong, "\"seq\":").? + "\"seq\":".len;
    wrong[at] = '9';
    try checkScope(seg.items, wrong);
    var sim: SimSys = .init(gpa, .{});
    defer sim.deinit();
    sim.writeDurable("/r/c1/000001.silorec", seg.items);
    sim.writeDurable("/r/c1/head", wrong);
    const ops = sim.ops();
    try testing.expect((try recorder.verifyWithSys(gpa, &ops, "/r/c1", 1)).outcome != .intact);
    try testing.expectError(error.Damaged, recorder.Scope.openWithSys(gpa, &ops, "/r/c1", 1));
}
