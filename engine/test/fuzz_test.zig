//! Every parser of bytes the engine did not write itself this run, fuzzed
//! (`fuzz-untrusted-parsers`): the protocol's header and messages (a follow among them), the
//! sealing of a call, validation of what reaches the core (a call's body, a host, held to how the
//! C library reads addresses, a URL a program asked to open, a clock), the saved state and the
//! slots of the log, with their checksums made to hold again so the bytes behind them are read
//! too, the record's segments, lines and head, a scope opened, verified and queried over them,
//! its times, the receipts' lines and every form a receipt is written in from them, the names of
//! the record's directories, the vault's redaction of any text, the escaping of any text
//! (`io/printable.zig` and the JSON encoder's strings), which never lets a control or an
//! invisible character reach a terminal, and the `silo` command's command line, the times it is
//! given, a record line it writes for a person and a secret's value it reads from a descriptor.
//! Each target reads any bytes without a crash, a hang or a broken assertion, and what it reads
//! whole it writes back the same. `zig build test` runs every target on its corpus;
//! `zig build test-fuzz --fuzz` fuzzes them where the system supports it.
//! Tests planted with a broken parser, check or redaction show the targets catch it
//! (`check-must-catch-a-fault`).
//!
//! Each format is also tested here on both sides of its limits, and round-trips.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const receipts = @import("receipts");
const loop = @import("loop");
const command = @import("command");
const support = @import("support");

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
    // The bytes a value decodes from are its one encoding: no other bytes read as the same
    // value, so a digest of the encoding, which a repeated call is told apart by, is the
    // digest of the value.
    try testing.expectEqualSlices(u8, bytes, encoded);
    try api.decodeAll(T, encoded, again);
    try testing.expectEqualSlices(u8, &api.digest(T, out), &api.digest(T, again));
}

test "W4A: bytes changed anywhere in a message read as nothing, or as the value they encode" {
    const m = try Messages.make();
    defer m.destroy();
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    var bodies: std.ArrayList([]u8) = .empty;
    defer {
        for (bodies.items) |b| gpa.free(b);
        bodies.deinit(gpa);
    }
    const calls = [_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
        .{ .secrets = .{ .add = .{ .name = try api.SecretName.init("github"), .allowed_hosts = hosts, .value = try api.SecretValue.init("ghp_value") } } },
        .{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = try api.Label.init("first") } } },
        .{ .checkpoints = .{ .create = .{ .computer = @fromBackingInt(1), .label = null } } },
        .{ .ports = .{ .open = .{ .computer = @fromBackingInt(1), .guest_port = 8080, .kind = .forward } } },
    };
    for (calls) |c| {
        const request: api.Request = .{ .history = @fromBackingInt(9), .call = c };
        try bodies.append(gpa, try gpa.dupe(u8, try api.encodeToBuffer(api.Request, &request, m.out)));
    }
    const read: api.Read = .{ .history = @fromBackingInt(9), .call = .{ .record = .{ .query = .{ .computer = null, .since_ns = -1, .until_ns = null, .kinds = 3, .is = .fact, .limit = 10, .after_seq = null } } } };
    try bodies.append(gpa, try gpa.dupe(u8, try api.encodeToBuffer(api.Read, &read, m.out)));
    var events: api.Events = .{ .history = @fromBackingInt(9), .records = .{} };
    try events.records.append(.{ .seq = @fromBackingInt(1), .ends_input = true, .event = .{ .computer_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(2), .parent = null, .taken = true, .label = try api.Label.init("x") } } });
    try bodies.append(gpa, try gpa.dupe(u8, try api.encodeToBuffer(api.Events, &events, m.out)));
    var reply: api.ReplyBody = .{ .read = .{ .record_head = .{ .seq = 4, .hash = @splat(7), .time_ns = 5 } } };
    try bodies.append(gpa, try gpa.dupe(u8, try api.encodeToBuffer(api.ReplyBody, &reply, m.out)));
    reply = .{ .call = .{ .accepted = .{ .link_callback = .{ .op = @fromBackingInt(1), .link = @fromBackingInt(2), .port = @fromBackingInt(3), .host_port = 4 } } } };
    try bodies.append(gpa, try gpa.dupe(u8, try api.encodeToBuffer(api.ReplyBody, &reply, m.out)));

    var prng: std.Random.DefaultPrng = .init(0x4a4a);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    var runs: usize = 0;
    for (bodies.items) |body| {
        for (0..4000) |_| {
            @memcpy(buf[0..body.len], body);
            var len = body.len;
            // A byte set to an edge or to anything, a bit flipped, the end cut or a byte added.
            switch (random.enumValue(enum { edge, any, flip, cut, add })) {
                .edge => buf[random.uintLessThan(usize, len)] = ([_]u8{ 0, 1, 2, 0x7f, 0x80, 0xff })[random.uintLessThan(usize, 6)],
                .any => buf[random.uintLessThan(usize, len)] = random.int(u8),
                .flip => buf[random.uintLessThan(usize, len)] ^= @as(u8, 1) << random.int(u3),
                .cut => len = random.uintLessThan(usize, len),
                .add => {
                    buf[len] = random.int(u8);
                    len += 1;
                },
            }
            const bytes = buf[0..len];
            try roundTrip(api.Request, bytes, m.request, m.request_again, m.out);
            try roundTrip(api.SealedRequest, bytes, m.sealed, m.sealed_again, m.out);
            try roundTrip(api.Read, bytes, m.read, m.read_again, m.out);
            try roundTrip(api.ReplyBody, bytes, m.reply, m.reply_again, m.out);
            try roundTrip(api.Events, bytes, m.events, m.events_again, m.out);
            try roundTrip(api.Hello, bytes, m.hello, m.hello_again, m.out);
            try roundTrip(api.Follow, bytes, m.follow, m.follow_again, m.out);
            runs += 1;
        }
    }
    try testing.expectEqual(bodies.items.len * 4000, runs);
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
    for (1..4) |n| try scope.append(1_764_288_000_000_000_000 + @as(i64, @intCast(n)), "note", .{ .engine_event = .{ .seq = n, .history = 5 } }, Note{ .n = n });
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

/// A corpus entry as two calls of `bytesOf` read it, `first` then `second`.
fn entryPair(list: *std.ArrayList([]const u8), first: []const u8, second: []const u8) !void {
    const e = try gpa.alloc(u8, 8 + first.len + second.len);
    std.mem.writeInt(u32, e[0..4], @intCast(first.len), .little);
    @memcpy(e[4..][0..first.len], first);
    std.mem.writeInt(u32, e[4 + first.len ..][0..4], @intCast(second.len), .little);
    @memcpy(e[8 + first.len ..], second);
    try list.append(gpa, e);
}

/// A corpus entry as `bytesOf` then a number read it.
fn entryAndNumber(list: *std.ArrayList([]const u8), bytes: []const u8, n: u64) !void {
    const e = try gpa.alloc(u8, 12 + bytes.len);
    std.mem.writeInt(u32, e[0..4], @intCast(bytes.len), .little);
    @memcpy(e[4..][0..bytes.len], bytes);
    std.mem.writeInt(u64, e[4 + bytes.len ..][0..8], n, .little);
    try list.append(gpa, e);
}

/// Whether `a` and `b` are the same JSON value. Neither reading is an error: one that does not
/// read is not the same.
fn sameJson(a: std.mem.Allocator, x: []const u8, y: []const u8) !bool {
    const vx = std.json.parseFromSliceLeaky(std.json.Value, a, x, .{}) catch return false;
    const vy = std.json.parseFromSliceLeaky(std.json.Value, a, y, .{}) catch return false;
    const sx = try std.json.Stringify.valueAlloc(a, vx, .{});
    const sy = try std.json.Stringify.valueAlloc(a, vy, .{});
    return std.mem.eql(u8, sx, sy);
}

/// The headings a receipt's Markdown has of its own, each once.
const own_headings = [_][]const u8{ "## Facts", "### Model calls", "### Tool calls", "### File changes", "### Hosts", "### Gaps in the record", "### Changes made by Silo", "## Reports (unverified)", "## Diffs", "## Record" };

/// The lines of a receipt's Markdown that are neither a heading, an item, a row nor in a fence.
const own_prose = [_][]const u8{ "", "None.", "Seen by Silo from outside the computer.", "What programs inside the computer said about themselves. Silo has not checked them." };

/// Fails unless `md` is a receipt's Markdown in the engine's own shape, whatever the record held:
/// nothing a terminal must not show and no `<`; its first line the title; every other line one
/// of its own headings, each once, an item, a row of the hosts' table with the table's four `|`
/// and no other, a line of its own, or a line of a fenced block; and every fenced block closed,
/// with no backtick in it and JSON in it, one value for the diffs and one per line for the
/// record. Gives how many lines the record's block holds.
fn checkMarkdown(a: std.mem.Allocator, md: []const u8) !usize {
    if (!io.printable.allShown(md, false)) return error.MarkdownShowsControl;
    if (std.mem.indexOfScalar(u8, md, '<') != null) return error.MarkdownHoldsTag;
    var seen: [own_headings.len]bool = @splat(false);
    var fence: ?enum { json, jsonl } = null;
    var fenced: std.ArrayList(u8) = .empty;
    var record_lines: usize = 0;
    var it = std.mem.splitScalar(u8, md, '\n');
    var first = true;
    while (it.next()) |line| {
        if (first) {
            first = false;
            const n = if (std.mem.startsWith(u8, line, "# Receipt ")) line["# Receipt ".len..] else return error.MarkdownForeignLine;
            _ = std.fmt.parseInt(u64, n, 10) catch return error.MarkdownForeignLine;
            continue;
        }
        if (fence) |f| {
            if (std.mem.eql(u8, line, "```")) {
                if (f == .json and !(try sameJson(a, fenced.items, fenced.items))) return error.FenceNotJson;
                fence = null;
                continue;
            }
            if (std.mem.indexOfScalar(u8, line, '`') != null) return error.FenceHoldsBacktick;
            switch (f) {
                .json => try fenced.appendSlice(a, line),
                .jsonl => {
                    if (!(try sameJson(a, line, line))) return error.FenceNotJson;
                    record_lines += 1;
                },
            }
            continue;
        }
        if (std.mem.eql(u8, line, "```json")) {
            fence = .json;
            fenced.clearRetainingCapacity();
            continue;
        }
        if (std.mem.eql(u8, line, "```jsonl")) {
            fence = .jsonl;
            continue;
        }
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "#")) {
            const at = for (own_headings, 0..) |h, i| {
                if (std.mem.eql(u8, line, h)) break i;
            } else return error.MarkdownForeignHeading;
            if (seen[at]) return error.MarkdownHeadingTwice;
            seen[at] = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "|")) {
            if (std.mem.count(u8, line, "|") != 4) return error.HostRowCells;
            continue;
        }
        if (std.mem.startsWith(u8, line, "- ")) continue;
        for (own_prose) |p| {
            if (std.mem.eql(u8, line, p)) break;
        } else return error.MarkdownForeignLine;
    }
    if (fence != null) return error.FenceNotClosed;
    return record_lines;
}

/// Fails unless every line of `text` is JSON, the same as the line of `same_as` it stands for
/// when given, and shows a terminal nothing it must not but a tab.
fn checkJsonLines(a: std.mem.Allocator, text: []const u8, same_as: ?[]const receipts.Line) !void {
    if (!io.printable.allShown(text, true)) return error.JsonLinesShowControl;
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (line.len == 0) continue;
        if (same_as) |lines| {
            if (i >= lines.len) return error.JsonLinesTooMany;
            if (!(try sameJson(a, lines[i].raw, line))) return error.JsonLineMeansOther;
        } else if (!(try sameJson(a, line, line))) return error.JsonLineNotJson;
    }
    if (same_as) |lines| if (i != lines.len + 1) return error.JsonLinesTooFew;
}

/// Fails unless every form receipt `r` is written in is safe and in its shape: its Markdown as
/// `checkMarkdown` checks it, with a line of the record for each it holds; its JSON lines and the
/// files of its bundle JSON that shows a terminal nothing it must not, the record's lines the
/// same JSON as the record's.
fn checkReceiptForms(a: std.mem.Allocator, r: *const receipts.Receipt) !void {
    const md = try receipts.render(a, r, .markdown, true, true);
    if (try checkMarkdown(a, md) != r.lines.len) return error.MarkdownRecordOther;
    try checkJsonLines(a, try receipts.render(a, r, .jsonl, true, true), null);
    const b = try receipts.bundle(a, r, true, true);
    if (try checkMarkdown(a, b.receipt_md) != 0) return error.MarkdownRecordOther;
    try checkJsonLines(a, b.record_jsonl.?, r.lines);
    try checkJsonLines(a, b.diffs_json.?, null);
}

fn fuzzReceipts(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 8192);
    defer gpa.free(buf);
    const text = bytesOf(smith, buf, 0x5201);
    // The computer's name, which whoever named it chose.
    var name_buf: [64]u8 = undefined;
    const computer = bytesOf(smith, &name_buf, 0x5202);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = receipts.parseLines(a, text) catch |err| switch (err) {
        error.Damaged => return,
        error.OutOfMemory => return err,
    };
    const all = try receipts.marks(a, lines);
    for (all) |m| {
        const r = receipts.receiptEndingAt(computer, lines, all, m.checkpoint) catch continue;
        try checkReceiptForms(a, &r);
    }
}

test "fuzz: the lines a receipt is made of" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    try entryPair(&corpus,
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"done"}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2}
        \\
    , "c1");
    try entry(&corpus, "{\"seq\":1}\n{\n");
    try entryPair(&corpus,
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"a|b<i>`\u009b\u202e\u2028\u3164\udb40\udd68","bytes_out":1}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"file_change","path":"```\u0000</code>\u00ad\udb40\udc41"}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"t`o<b>\n## Facts","text":"\\\\<x>&\u0007"}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","checkpoint":1}
        \\
    , "x\n# Receipt 9 [a](javascript:1) ![i](x) <b>`|\\\x1b\xc2\x9b\u{202e}\u{3164}\xff");
    try testing.fuzz({}, fuzzReceipts, .{ .corpus = corpus.items });
}

const StringWriter = fn (*std.Io.Writer, []const u8) std.Io.Writer.Error!void;

/// Fails unless `write` writes `text` as one JSON string that shows a terminal nothing it must
/// not, and that reads back as `text` when `text` is UTF-8.
fn checkJsonString(comptime write: StringWriter, text: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(&aw.writer, text);
    if (!io.printable.allShown(aw.written(), false)) return error.StringShowsControl;
    const back = std.json.parseFromSlice([]const u8, gpa, aw.written(), .{}) catch return error.StringNotJson;
    defer back.deinit();
    if (std.unicode.utf8ValidateSlice(text) and !std.mem.eql(u8, back.value, text)) return error.StringReadsBackOther;
}

/// Fails unless `write` writes `text` for a person with nothing a terminal must not show, and
/// text that holds only what is shown and no line end as it is.
fn checkEscaped(comptime write: StringWriter, text: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(&aw.writer, text);
    if (!io.printable.allShown(aw.written(), false)) return error.EscapedShowsControl;
    if (io.printable.allShown(text, false) and std.mem.indexOfScalar(u8, text, '\n') == null and
        !std.mem.eql(u8, aw.written(), text)) return error.EscapedChangedShownText;
}

/// Fails unless `write` writes `text` with nothing a terminal must not show but a tab, and,
/// when `text` is JSON, as the same JSON.
fn checkSafeJson(comptime write: StringWriter, text: []const u8) !void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(&aw.writer, text);
    if (!io.printable.allShown(aw.written(), true)) return error.SafeJsonShowsControl;
    const want = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch return;
    defer want.deinit();
    const got = std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{}) catch return error.SafeJsonNotJson;
    defer got.deinit();
    const x = try std.json.Stringify.valueAlloc(gpa, want.value, .{});
    defer gpa.free(x);
    const y = try std.json.Stringify.valueAlloc(gpa, got.value, .{});
    defer gpa.free(y);
    if (!std.mem.eql(u8, x, y)) return error.SafeJsonMeansOther;
}

const Cut = fn ([]const u8, usize) []const u8;

/// Fails unless `cut` gives a start of `text` of at most `max` bytes, at most three short of them;
/// exactly `max` of them when those are UTF-8, so no whole character is dropped; and UTF-8 when
/// the text is.
fn checkCut(comptime cut: Cut, text: []const u8, max: usize) !void {
    const got = cut(text, max);
    if (!std.mem.startsWith(u8, text, got)) return error.CutNotAStart;
    if (got.len > max) return error.CutTooLong;
    if (text.len > max and got.len + 3 < max) return error.CutTooShort;
    const start = text[0..@min(text.len, max)];
    if (std.unicode.utf8ValidateSlice(start) and !std.mem.eql(u8, got, start)) return error.CutDropsWholeCharacter;
    if (std.unicode.utf8ValidateSlice(text) and !std.unicode.utf8ValidateSlice(got)) return error.CutSplitsCharacter;
}

fn fuzzPrintable(_: void, smith: *Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    const text = bytesOf(smith, &buf, 0x5901);
    try checkJsonString(json.writeStringLiteral, text);
    try checkEscaped(io.printable.writeEscaped, text);
    try checkSafeJson(io.printable.writeSafeJson, text);
    const max = smith.valueWithHash(u16, 0x5902) % (text.len + 2);
    try checkCut(io.printable.cut, text, max);
}

test "fuzz: the escaping of any text, as JSON, for a person, and cut to a size" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    // Text, and where to cut it: inside a character, after one, and before a byte that
    // continues none.
    const cases = [_]struct { []const u8, u64 }{
        .{ "plain", 3 },
        .{ "\x1b[2J\x07\x7f", 2 },
        .{ "\xc2\x9b\xc2\x85\u{202e}\u{2066}\u{200b}\u{feff}\u{ad}", 5 },
        .{ "\u{2028}\u{2029}\u{e0041}\u{1f600}caf\u{e9}", 12 },
        .{ "\xff\xe2\x80\xc0\xaf\xed\xa0\x80", 3 },
        .{ "{\"a\":[\"\\u009b\",1,\t\"\u{202e}\"]}\n{}", 9 },
        .{ "\"\\\n\r\t\x08\x0c", 4 },
        .{ "a\u{1f600}\x80", 5 },
        .{ "\u{3164}\u{ffa0}\u{e0168}\u{fe0f}\u{34f}\u{1d173}", 7 },
        // One JSON value each, so the JSON made safe is read back and held to the same value:
        // a line end, a tab and white space between its tokens; DEL, a C1 control, a bidi
        // control, a tag and a variation selector raw in its strings, and escaped.
        .{ "{\"a\":\"x\u{7f}\u{85}\xc2\x9b\u{202e}\u{e0041}\u{e0168}\u{3164}\",\r\n\t\"b\":[1,\"\\u001b\\u202e\\udb40\\udd68\"]}", 10 },
        .{ "[\"\u{2028}\",\t\"\u{feff}\u{ad}\",\r{\"\u{200b}k\":null}]", 6 },
        .{ "\"\u{1f600}\u{e0100}\"", 4 },
    };
    // The corpus holds JSON values, so a run on it alone holds JSON made safe to the same value.
    var values: usize = 0;
    for (cases) |e| {
        try entryAndNumber(&corpus, e[0], e[1]);
        const v = std.json.parseFromSlice(std.json.Value, gpa, e[0], .{}) catch continue;
        v.deinit();
        values += 1;
    }
    try testing.expectEqual(@as(usize, 3), values);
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

/// Fails unless every URL `valid` takes is one a browser of the Mac may be handed: `https` to a
/// host `validHost` takes, and printable ASCII with no space.
fn checkUrl(comptime valid: fn ([]const u8) bool, url: []const u8) !void {
    if (!valid(url)) return;
    const rest = if (std.mem.startsWith(u8, url, "https://")) url[8..] else return error.UrlWithoutScheme;
    if (rest.len == 0) return error.UrlEmpty;
    for (url) |c| if (c <= 0x20 or c > 0x7e) return error.UrlWithByteNotPrintable;
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    const host = if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| authority[0..colon] else authority;
    if (!core.input.validHost(host)) return error.UrlHostNotPublic;
}

/// The C library's reader of IPv4 addresses, which resolvers use: it takes decimal, octal and hex
/// parts, and one to four of them.
/// `inp` is a C `struct in_addr *`: its one field is a `uint32_t`, so the pointer is 4-aligned.
extern "c" fn inet_aton(cp: [*:0]const u8, inp: *align(4) [4]u8) c_int;

/// Fails unless every host `valid` takes that `inet_aton` reads as an address is that address
/// written in four decimal parts, and a public one: no other spelling of an address passes, and
/// none IANA's registry marks as not reachable from the internet.
fn checkHost(comptime valid: fn ([]const u8) bool, host: []const u8) !void {
    if (host.len > api.Host.capacity or !valid(host)) return;
    var z: [api.Host.capacity + 1]u8 = undefined;
    @memcpy(z[0..host.len], host);
    z[host.len] = 0;
    var addr: [4]u8 align(4) = undefined;
    if (inet_aton(z[0..host.len :0].ptr, &addr) == 0) return;
    var dotted: [16]u8 = undefined;
    const canonical = try std.fmt.bufPrint(&dotted, "{d}.{d}.{d}.{d}", .{ addr[0], addr[1], addr[2], addr[3] });
    if (!std.mem.eql(u8, canonical, host)) return error.HostIsAnotherSpellingOfAnAddress;
    if (notGloballyReachable(addr)) return error.HostIsALocalAddress;
}

/// Whether `addr` is in a block of IANA's IPv4 special-purpose address registry that is not
/// reachable from the internet, written from the registry by prefix and length, apart from the
/// check under test.
fn notGloballyReachable(addr: [4]u8) bool {
    const blocks = [_]struct { prefix: [4]u8, len: u5 }{
        .{ .prefix = .{ 0, 0, 0, 0 }, .len = 8 }, // "this network"
        .{ .prefix = .{ 10, 0, 0, 0 }, .len = 8 }, // private
        .{ .prefix = .{ 100, 64, 0, 0 }, .len = 10 }, // shared address space
        .{ .prefix = .{ 127, 0, 0, 0 }, .len = 8 }, // loopback
        .{ .prefix = .{ 169, 254, 0, 0 }, .len = 16 }, // link local
        .{ .prefix = .{ 172, 16, 0, 0 }, .len = 12 }, // private
        .{ .prefix = .{ 192, 0, 0, 0 }, .len = 24 }, // IETF protocol assignments
        .{ .prefix = .{ 192, 0, 2, 0 }, .len = 24 }, // documentation, TEST-NET-1
        .{ .prefix = .{ 192, 168, 0, 0 }, .len = 16 }, // private
        .{ .prefix = .{ 198, 18, 0, 0 }, .len = 15 }, // benchmarking
        .{ .prefix = .{ 198, 51, 100, 0 }, .len = 24 }, // documentation, TEST-NET-2
        .{ .prefix = .{ 203, 0, 113, 0 }, .len = 24 }, // documentation, TEST-NET-3
        .{ .prefix = .{ 224, 0, 0, 0 }, .len = 4 }, // multicast
        .{ .prefix = .{ 240, 0, 0, 0 }, .len = 4 }, // reserved, and the broadcast address
    };
    const value = std.mem.readInt(u32, &addr, .big);
    for (blocks) |blk| {
        const mask: u32 = ~@as(u32, 0) << @intCast(32 - @as(u6, blk.len));
        if (value & mask == std.mem.readInt(u32, &blk.prefix, .big)) return true;
    }
    return false;
}

/// Fails unless `a` and `b` are the same input: the same fields, compared as the codec writes
/// them. Their bytes are not compared: a union leaves the room its active case does not fill
/// undefined, and it holds whatever the stack held there.
fn expectSameInput(a: *const core.input.Input, b: *const core.input.Input) !void {
    const da = api.digest(core.input.Body, &a.body);
    const db = api.digest(core.input.Body, &b.body);
    if (!std.mem.eql(u8, &da, &db)) return error.InputsDiffer;
}

fn fuzzValidate(_: void, smith: *Smith) anyerror!void {
    var buf: [api.body_size_max]u8 = undefined;
    const body = bytesOf(smith, &buf, 0x5601);
    // A host: taken only when no resolver reads it as an address other than the one it says.
    try checkHost(core.input.validHost, body[0..@min(body.len, api.Host.capacity)]);
    // A call's sealed body, as the core reads it: validated the same twice, or refused twice.
    const raw: core.input.Raw = .{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, body), .sealed = body } };
    const first = core.input.validate(&raw);
    const second = core.input.validate(&raw);
    if (first) |a| {
        const b = try second;
        try expectSameInput(&a, &b);
    } else |err| try testing.expectError(err, second);
    // A URL a program asked to open: taken only when it is one.
    const url = body[0..@min(body.len, api.Url.capacity)];
    try checkUrl(core.input.validUrl, url);
    const link: core.input.Raw = .{ .observation = .{ .link_requested = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .url = try api.Url.init(url) } } };
    if (core.input.validate(&link)) |_| try testing.expect(core.input.validUrl(url)) else |_| {}
    // A clock, at any time.
    var at: [8]u8 = @splat(0);
    @memcpy(at[0..@min(8, body.len)], body[0..@min(8, body.len)]);
    const clock: core.input.Raw = .{ .clock = .{ .awake_ns = std.mem.readInt(u64, &at, .little) } };
    if (core.input.validate(&clock)) |_| {} else |_| {}
}

test "fuzz: validation of a call's body, a host, a URL a program asked to open, and a clock" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    var out: [api.body_size_max]u8 = undefined;
    var sealed_req: api.SealedRequest = .{ .history = @fromBackingInt(9), .call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } } };
    try entry(&corpus, try api.encodeToBuffer(api.SealedRequest, &sealed_req, &out));
    sealed_req.call = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } };
    try entry(&corpus, try api.encodeToBuffer(api.SealedRequest, &sealed_req, &out));
    for ([_][]const u8{ "https://login.example.com/cb?code=1", "http://a", "https://", "https://a b", "ftp://a", "https://a\x7f" }) |u| try entry(&corpus, u);
    for (host_spellings) |h| try entry(&corpus, h);
    try testing.fuzz({}, fuzzValidate, .{ .corpus = corpus.items });
}

/// Names, addresses spelled every way `inet_aton` reads them, and names whose last label starts
/// with a digit, which `inet_aton` does not read (`a.0x1`) but a host check must still refuse.
const host_spellings = [_][]const u8{
    "8.8.8.8",         "1.1.1.1",       "api.example.com", "0x7f.0x0.0x0.0x1",  "0x7f000001",
    "0x7f.0x1",        "0177.0.0.0x1",  "0xa.0x0.0x0.0x1", "0xc0.0xa8.0x1.0x1", "0xa9.0xfe.0xa9.0xfe",
    "0xa9fea9fe",      "127.1",         "2130706433",      "017700000001",      "a.0x1",
    "0x8.0x8.0x8.0x8", "1password.com", "0x.example.com",  "198.18.0.1",        "192.0.2.1",
    "203.0.113.9",     "192.0.0.8",
};

test "V1: an input validated twice is the same input, whatever the bytes no field of it holds" {
    var out: [api.body_size_max]u8 = undefined;
    const setup: api.SealedRequest = .{ .history = @fromBackingInt(9), .call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } } };
    const body = try api.encodeToBuffer(api.SealedRequest, &setup, &out);
    const raw: core.input.Raw = .{ .frame = .{ .origin = .host, .header = header(.request, 1, 1, body), .sealed = body } };
    var a = try core.input.validate(&raw);
    var b = try core.input.validate(&raw);
    // A short call leaves most of the room of the union of calls unused: what the stack held
    // there before is no part of the input. Each is given its own byte there.
    const setup_at = @intFromPtr(&b.body.request.call.computers_setup) - @intFromPtr(&b.body);
    const unused = setup_at + @sizeOf(api.Setup) + 16;
    try testing.expect(unused < setup_at + @sizeOf(core.input.SecretMeta));
    std.mem.asBytes(&a.body)[unused] = 0x00;
    std.mem.asBytes(&b.body)[unused] = 0xa5;
    try testing.expect(!std.mem.eql(u8, std.mem.asBytes(&a.body), std.mem.asBytes(&b.body)));
    try expectSameInput(&a, &b);

    // Planted: a field that differs is caught (`check-must-catch-a-fault`).
    var c = b;
    c.body.request.number +%= 1;
    try testing.expectError(error.InputsDiffer, expectSameInput(&a, &c));
}

test "AUDIT-A: no host taken is another spelling of an address, nor a local one" {
    for (host_spellings) |h| try checkHost(core.input.validHost, h);
}

test "planted: a command line read without a parameter its action requires is caught" {
    const forgets = struct {
        fn parse(words: []const []const u8) command.parse.Request {
            var req = command.parse.parse(words);
            switch (req.what) {
                .run => |*p| for (command.table.specOf(p.action).params, 0..) |param, i| {
                    if (param.required) {
                        p.slots[i].len = 0;
                        break;
                    }
                },
                else => {},
            }
            return req;
        }
    }.parse;
    var buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const words = [_][]const u8{ "computers", "get", "1" };
    try testing.expectError(error.RequiredMissing, checkCommandLine(forgets, &words, &out));
    try checkCommandLine(command.parse.parse, &words, &out);
}

test "planted: a bundle read without --dest-path is caught" {
    const ignores = struct {
        fn parse(words: []const []const u8) command.parse.Request {
            var with: [16][]const u8 = undefined;
            @memcpy(with[0..words.len], words);
            with[words.len] = "--dest-path";
            with[words.len + 1] = "/tmp/b";
            var req = command.parse.parse(with[0 .. words.len + 2]);
            switch (req.what) {
                .run => |*p| for (command.table.specOf(p.action).params, 0..) |param, i| {
                    if (std.mem.eql(u8, param.name, "dest_path")) p.slots[i].len = 0;
                },
                else => {},
            }
            return req;
        }
    }.parse;
    var buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const words = [_][]const u8{ "receipts", "export", "2", "--format", "bundle" };
    try testing.expectError(error.NeedsMissing, checkCommandLine(ignores, &words, &out));
    try checkCommandLine(command.parse.parse, &words, &out);
}

test "planted: a secret's value repeated in what a command line gets wrong is caught" {
    const repeats = struct {
        fn parse(words: []const []const u8) command.parse.Request {
            var req = command.parse.parse(words);
            switch (req.what) {
                // The word given is said as a flag's name, which is said as it is.
                .usage => |*u| u.problem = .{ .global_value = words[2] },
                else => {},
            }
            return req;
        }
    }.parse;
    var buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const words = [_][]const u8{ "secrets", "add", "ghp_value", "--value-stdin" };
    try testing.expectError(error.SecretValueRepeated, checkCommandLine(repeats, &words, &out));
    out = .fixed(&buf);
    try checkCommandLine(command.parse.parse, &words, &out);
}

test "planted: a host check that takes an address spelled in hex is caught" {
    // The check of before: a name is taken when its last label holds a letter, and `x` is one.
    const takesHex = struct {
        fn valid(host: []const u8) bool {
            for (host) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '.')) return false;
            const last = host[(std.mem.lastIndexOfScalar(u8, host, '.') orelse 0)..];
            for (last) |c| if (std.ascii.isLower(c)) return true;
            return false;
        }
    }.valid;
    try testing.expectError(error.HostIsAnotherSpellingOfAnAddress, checkHost(takesHex, "0x7f.0x0.0x0.0x1"));
    try checkHost(core.input.validHost, "0x7f.0x0.0x0.0x1");
}

test "planted: a host check that takes a loopback address is caught" {
    const takesAll = struct {
        fn valid(_: []const u8) bool {
            return true;
        }
    }.valid;
    try testing.expectError(error.HostIsALocalAddress, checkHost(takesAll, "127.0.0.1"));
    try checkHost(core.input.validHost, "127.0.0.1");
}

test "a URL on both sides of its limits" {
    // The longest URL a link holds.
    const longest = comptime blk: {
        var url: [api.Url.capacity]u8 = @splat('a');
        url[0.."https://a.example/".len].* = "https://a.example/".*;
        break :blk url;
    };
    for ([_][]const u8{ "https://a.example", "https://a.example:8443/x", "https://a.example/!~", &longest }) |good| {
        try testing.expect(core.input.validUrl(good));
    }
    for ([_][]const u8{ "", "http://", "https://", "https//a", "HTTPS://a", "https://a b", "https://a\x20", "https://\x7f", "https://\x00", "https://a\xff", " https://a", "http://a.example", "https://a", "https://localhost/", "https://10.0.0.1/", "https://u@a.example/", "https://a.example:0/" }) |bad| {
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
// The command
// ---------------------------------------------------------------------------------------------

/// The bytes, cut at each zero byte, as the words of a command line.
fn wordsOf(bytes: []const u8, out: *[32][]const u8) []const []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |w| {
        if (n == out.len) break;
        out[n] = w;
        n += 1;
    }
    return out[0..n];
}

/// What every command line read must hold, whatever its words, read by `parseFn`. Returns what
/// does not hold, by name.
fn checkCommandLine(comptime parseFn: fn ([]const []const u8) command.parse.Request, words: []const []const u8, out: *std.Io.Writer) !void {
    const req = parseFn(words);
    switch (req.what) {
        // Whatever is wrong is said, and a word that looks like a secret's value, given to
        // `secrets add`, is never repeated.
        .usage => |u| {
            try command.help.writeProblem(out, &u);
            if (u.scope.action) |a| if (command.table.specOf(a).takes_secret) {
                for (words) |w| {
                    if (std.mem.startsWith(u8, w, "ghp_") and w.len > 4 and std.mem.indexOf(u8, out.buffered(), w) != null) return error.SecretValueRepeated;
                }
            };
            // A text the engine refuses carries the name the engine gives its rule.
            switch (u.problem) {
                .refused_value => |r| if (r.code != r.param.rule.refusal()) return error.RefusalMisnamed,
                else => {},
            }
        },
        .help => |scope| try command.help.writeHelp(out, scope),
        // A command line that reads gives every parameter its action needs, one of its forms
        // whole if it has forms, and what a word of a choice needs.
        .run => |p| {
            const s = command.table.specOf(p.action);
            for (s.params, 0..) |param, i| {
                if (param.required and p.slots[i].len == 0) return error.RequiredMissing;
            }
            var whole: usize = 0;
            for (s.forms) |form| {
                var all = true;
                for (form) |name| {
                    for (s.params, 0..) |param, i| {
                        if (std.mem.eql(u8, param.name, name) and p.slots[i].len == 0) all = false;
                    }
                }
                if (all) whole += 1;
            }
            if (s.forms.len > 0 and whole != 1) return error.NotOneFormWhole;
            for (s.needs) |n| {
                var chosen: ?[]const u8 = null;
                var needed_given = false;
                for (s.params, 0..) |param, i| {
                    if (std.mem.eql(u8, param.name, n.choice)) {
                        const ws = param.value.choice;
                        chosen = if (p.slots[i].len > 0) ws[p.slots[i].values[0].word] else param.default;
                    }
                    if (std.mem.eql(u8, param.name, n.needs)) needed_given = p.slots[i].len > 0;
                }
                if (chosen != null and std.mem.eql(u8, chosen.?, n.word) and !needed_given) return error.NeedsMissing;
            }
        },
        .version, .llms, .schema => {},
        // `silo proxy`: the id is a computer's, never zero.
        .proxy => |p| if (p.computer == 0) return error.RequiredMissing,
    }
}

fn fuzzCommandLine(_: void, smith: *Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    var words_buf: [32][]const u8 = undefined;
    const words = wordsOf(bytesOf(smith, &buf, 0x5c01), &words_buf);
    const out_buf = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(out_buf);
    var out: std.Io.Writer = .fixed(out_buf);
    try checkCommandLine(command.parse.parse, words, &out);
}

test "fuzz: the command line of silo" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for ([_][]const u8{
        "computers\x00setup\x00main\x00limited",
        "record\x00query\x003\x00--kind\x00file-change\x00--since=2026-11-30T09:00:00Z\x00--json",
        "record\x00verify",
        "receipts\x00export\x00--computer\x001\x00--from\x001\x00--to\x002\x00--format\x00bundle",
        "receipts\x00export\x002\x00--format\x00bundle\x00--dest-path\x00/tmp/b",
        "network\x00allow_host\x001\x00192.168.1.10\x00--json",
        "secrets\x00add\x00ghp_name\x00--host\x00localhost\x00--value-stdin",
        "network\x00allow_host\x001\x00127.0.0.1",
        "secrets\x00add\x00gh\x00--host\x00api.github.com\x00ghp_value",
        "secrets\x00add\x00gh\x00--value\x00ghp_value",
        "receipts\x00get\x00--computer\x001\x00--from\x001\x00--to\x002",
        "--schema\x00computers\x00setup",
        "--\x00-x",
    }) |line| try entry(&corpus, line);
    try testing.fuzz({}, fuzzCommandLine, .{ .corpus = corpus.items });
}

fn fuzzCommandTime(_: void, smith: *Smith) anyerror!void {
    var buf: [64]u8 = undefined;
    const t = command.time.parse(bytesOf(smith, &buf, 0x5c02)) orelse return;
    // A time read is an instant from 1970 on, and the form the record writes reads back to it.
    try testing.expect(t >= 0);
    var out: [30]u8 = undefined;
    try testing.expectEqual(@as(?i64, t), command.time.parse(json.rfc3339(&out, t)));
}

test "fuzz: a time given to silo" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for ([_][]const u8{ "2026-11-30T09:00:00Z", "2025-11-28T19:20:41.123456789Z", "2025-11-28T20:20:41.1+01:00", "2262-04-11T23:47:16.854775807Z", "1970-01-01T00:00:00z" }) |t| try entry(&corpus, t);
    try testing.fuzz({}, fuzzCommandTime, .{ .corpus = corpus.items });
}

fn fuzzRecordLineForAPerson(_: void, smith: *Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    const bytes = bytesOf(smith, &buf, 0x5c03);
    const out_buf = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(out_buf);
    var out: std.Io.Writer = .fixed(out_buf);
    // A width the fuzzer picks: every row stays within it, and starts with what the line is.
    const width = 40 + @as(usize, smith.value(u8));
    try command.text.writeRecordLine(gpa, &out, bytes, width);
    const printed = out.buffered();
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, printed, "\n"), '\n');
    const mark = rows.peek().?[0..18];
    while (rows.next()) |row| {
        try testing.expect(std.mem.startsWith(u8, row, mark));
        var cols: usize = 0;
        var it: io.printable.Iterator = .{ .bytes = row };
        while (it.next()) |item| cols += switch (item) {
            .char => |c| io.printable.columnsOf(c.cp),
            .byte => 1,
        };
        try testing.expect(cols <= width);
    }
    // Lines that end with their newline, with no control, no C1 and no invisible character.
    try testing.expect(std.mem.endsWith(u8, printed, "\n"));
    if (support.unsafeForTerminal(printed)) |at| {
        std.debug.print("unsafe for a terminal at {d}: {s}\n", .{ at, printed });
        return error.TestUnexpectedResult;
    }
    // A line is shown as a fact, or as a gap, only when it says it is a fact.
    if (std.mem.startsWith(u8, printed, "fact ") or std.mem.startsWith(u8, printed, "gap ")) {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("fact", parsed.value.object.get("is").?.string);
    }
}

test "fuzz: a record line written for a person" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    for ([_][]const u8{
        "{\"v\":1,\"seq\":3,\"time\":\"2026-11-30T09:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"pypi.org\"}",
        "{\"v\":1,\"seq\":4,\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"\\u001b[31m\"}",
        "{\"seq\":5,\"is\":\"fact\",\"kind\":\"gap\",\"lost\":{\"from\":1,\"to\":[2,3]}}",
        "not json \x1b]0;x\x07",
        "{\"seq\":6,\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"\\u202etcaf\\u202c \\u200b\\u2028 \\ufeff\"}",
        "{\"seq\":7,\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"\xe2\x80\xae raw\"}",
    }) |line| try entry(&corpus, line);
    try testing.fuzz({}, fuzzRecordLineForAPerson, .{ .corpus = corpus.items });
}

/// `bytes` without the one newline that ends them, as a secret's value is read.
fn withoutLastNewline(bytes: []const u8) []const u8 {
    if (std.mem.endsWith(u8, bytes, "\r\n")) return bytes[0 .. bytes.len - 2];
    if (std.mem.endsWith(u8, bytes, "\n")) return bytes[0 .. bytes.len - 1];
    return bytes;
}

fn fuzzSecretValue(_: void, smith: *Smith) anyerror!void {
    var buf: [command.secret_input.max + 64]u8 = undefined;
    const bytes = bytesOf(smith, &buf, 0x5c04);
    var fds: [2]sys.Fd = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    defer sys.close(fds[0]);
    try sys.writeAll(fds[1], bytes);
    sys.close(fds[1]);
    var value: command.secret_input.Buffer = undefined;
    defer std.crypto.secureZero(u8, &value);
    var prompt_buf: [256]u8 = undefined;
    var prompt: std.Io.Writer = .fixed(&prompt_buf);
    const want = withoutLastNewline(bytes);
    const got = command.secret_input.read(&value, .{ .fd = fds[0] }, &prompt, "gh") catch |err| switch (err) {
        error.Empty => return testing.expectEqual(@as(usize, 0), want.len),
        error.TooLong => return testing.expect(want.len > command.secret_input.max),
        // A descriptor that is no terminal is read to its end: it is never one line too many.
        error.MoreThanOneLine, error.Interrupted, error.Quit, error.NotATerminal, error.ReadFailed, error.WriteFailed => return err,
    };
    // The value is the bytes read, but the one newline that ends them, and nothing is asked.
    try testing.expect(got.len <= command.secret_input.max);
    try testing.expectEqualStrings(want, got);
    try testing.expectEqual(@as(usize, 0), prompt.end);
}

test "fuzz: a secret's value read from a descriptor" {
    var corpus: std.ArrayList([]const u8) = .empty;
    defer freeCorpus(&corpus);
    const longest: [command.secret_input.max]u8 = @splat('v');
    const one_more: [command.secret_input.max + 1]u8 = @splat('v');
    for ([_][]const u8{ "ghp_value", "ghp_value\n", "two\nlines\r\n", "", "\n", &longest, &one_more, longest ++ "\n", longest ++ "\r\n" }) |v| try entry(&corpus, v);
    try testing.fuzz({}, fuzzSecretValue, .{ .corpus = corpus.items });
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

test "planted: a cut that cuts nothing, or that drops a whole character before a stray byte, is caught" {
    const none = struct {
        fn cut(text: []const u8, _: usize) []const u8 {
            return text;
        }
    }.cut;
    // Backs up over every byte `10xxxxxx` at the cut, the one after it among them.
    const tooFar = struct {
        fn cut(text: []const u8, max: usize) []const u8 {
            if (text.len <= max) return text;
            var end = max;
            var back: usize = 0;
            while (back < 3 and end > 0 and text[end] & 0xc0 == 0x80) : (back += 1) end -= 1;
            return text[0..end];
        }
    }.cut;
    try testing.expectError(error.CutTooLong, checkCut(none, "a\u{1f600}x", 3));
    try testing.expectError(error.CutDropsWholeCharacter, checkCut(tooFar, "a\u{1f600}\x80", 5));
    try checkCut(io.printable.cut, "a\u{1f600}x", 3);
    try checkCut(io.printable.cut, "a\u{1f600}\x80", 5);
}

test "planted: text for a person written as it is, or with what is shown escaped, is caught" {
    const asIs = struct {
        fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
            try w.writeAll(text);
        }
    }.write;
    const allEscaped = struct {
        fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
            for (text) |b| try w.print("\\x{x:0>2}", .{b});
        }
    }.write;
    for ([_][]const u8{ "a\x1bb", "a\u{3164}b", "a\u{e0168}b" }) |text| {
        try testing.expectError(error.EscapedShowsControl, checkEscaped(asIs, text));
        try checkEscaped(io.printable.writeEscaped, text);
    }
    try testing.expectError(error.EscapedChangedShownText, checkEscaped(allEscaped, "caf\u{e9}"));
    try checkEscaped(io.printable.writeEscaped, "caf\u{e9}");
}

test "planted: JSON made safe that leaves a control as it is, or changes what it means, is caught" {
    const asIs = struct {
        fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
            try w.writeAll(text);
        }
    }.write;
    // Writes `?` for every character it would not show: safe, and other JSON.
    const replaced = struct {
        fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
            var it: io.printable.Iterator = .{ .bytes = text };
            while (it.next()) |item| switch (item) {
                .byte => try w.writeByte('?'),
                .char => |c| if (io.printable.isShown(c.cp) or c.cp == '\n' or c.cp == '\t') try w.writeAll(c.bytes) else try w.writeByte('?'),
            };
        }
    }.write;
    const text = "{\"a\":\"x\xc2\x9b\u{202e}\u{e0168}\"}";
    try testing.expectError(error.SafeJsonShowsControl, checkSafeJson(asIs, text));
    try testing.expectError(error.SafeJsonMeansOther, checkSafeJson(replaced, text));
    try checkSafeJson(io.printable.writeSafeJson, text);
}

test "planted: a receipt written with a name, a host or a line of the record as it is, is caught" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try receipts.parseLines(a,
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"a|b","bytes_out":1,"bytes_in":2}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"fact","kind":"file_change","path":"x`<b>"}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","checkpoint":1}
        \\
    );
    const r = try receipts.receiptEndingAt("x\n## Facts", lines, try receipts.marks(a, lines), 1);
    try checkReceiptForms(a, &r);
    const md = try receipts.render(a, &r, .markdown, true, true);
    const Plant = struct { escaped: []const u8, raw: []const u8, caught: anyerror };
    for ([_]Plant{
        // The computer's name as it is, in the header.
        .{ .escaped = "- Computer: `x\\u000a## Facts`", .raw = "- Computer: x\n## Facts", .caught = error.MarkdownHeadingTwice },
        // A host's `|` as it is, in its cell.
        .{ .escaped = "| `a\\u007cb` |", .raw = "| `a|b` |", .caught = error.HostRowCells },
        // A backtick of the record as it is, in its fenced block.
        .{ .escaped = "\"path\":\"x\\u0060", .raw = "\"path\":\"x`", .caught = error.FenceHoldsBacktick },
        // A `<` as it is.
        .{ .escaped = "\\u003cb>", .raw = "<b>", .caught = error.MarkdownHoldsTag },
    }) |p| {
        const at = std.mem.indexOf(u8, md, p.escaped) orelse return error.PlantNotFound;
        const broken = try std.mem.concat(a, u8, &.{ md[0..at], p.raw, md[at + p.escaped.len ..] });
        try testing.expectError(p.caught, checkMarkdown(a, broken));
    }
    // A line of the bundle's record that is other JSON than the record's.
    const b = try receipts.bundle(a, &r, true, true);
    const at = std.mem.indexOf(u8, b.record_jsonl.?, "\"bytes_in\":2").? + "\"bytes_in\":".len;
    const other = try a.dupe(u8, b.record_jsonl.?);
    other[at] = '3';
    try testing.expectError(error.JsonLineMeansOther, checkJsonLines(a, other, r.lines));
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
