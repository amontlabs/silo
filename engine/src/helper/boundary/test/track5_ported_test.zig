//! Track 5's in-process reproducers (`../../2026-12-01-boundary-parsers-exploit-audit/
//! exploits_test.zig`), ported to run the patched prototype's own code where Track 5 ran a copy
//! of the boundary's loop: `guard.Relay` for the streaming loop, `escaped.redactAll` for what the
//! boundary searches held whole, `swap.knownPrefix` for the set it builds, and `http1` as it now
//! reads a reply's head. The assertions are Track 5's, unchanged. No value here is real.

const std = @import("std");
const proto = @import("../boundary.zig");
const guard = proto.guard;
const decode = proto.decode;
const match = proto.match;
const redact = proto.redact;
const swap = proto.swap;
const http1 = proto.http1;
const record = proto.record;
const escaped = proto.escaped;
const zstd_blocks = proto.zstd_blocks;

const testing = std.testing;
const gpa = testing.allocator;
const print = std.debug.print;

/// The prototype's benchmark compressors: 1 gzip, 2 zlib, 4 zstd, 5 brotli.
extern fn silo_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

fn compress(kind: c_int, plain: []const u8, flush_every: usize) ![]u8 {
    const out = try gpa.alloc(u8, plain.len + plain.len / 2 + 4096);
    defer gpa.free(out);
    const n = silo_bench_compress(kind, plain.ptr, plain.len, out.ptr, out.len, flush_every);
    if (n == 0) return error.CompressFailed;
    return gpa.dupe(u8, out[0..n]);
}

/// Where the first run of `w` bytes of `value` lies in `bytes`.
fn firstRun(bytes: []const u8, value: []const u8, w: usize) ?usize {
    var i: usize = 0;
    while (i + w <= value.len) : (i += 1) {
        if (std.mem.find(u8, bytes, value[i..][0..w])) |at| return at;
    }
    return null;
}

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    pub fn plain(c: *Collect, bytes: []const u8) void {
        c.out.appendSlice(gpa, bytes) catch @panic("OOM");
    }
};

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

/// What a fresh decoder makes of `coded`, as far as it goes: what the program's own decoder
/// reads from the bytes it was given.
fn decodePrefix(coding: decode.Coding, coded: []const u8, out: *std.ArrayList(u8)) void {
    var dec = decode.Decoder.init(coding, 1 << 30) catch return;
    defer dec.deinit();
    var c: Collect = .{};
    defer c.out.deinit(gpa);
    var scratch: [64 * 1024]u8 = undefined;
    dec.feed(coded, &scratch, &c) catch {};
    out.appendSlice(gpa, c.out.items) catch @panic("OOM");
}

/// The boundary's streaming path for a compressed reply, as the patched `relayReply` runs it:
/// one piece per read from the host, given to `guard.Relay`, and what it says may go is what
/// the program gets. Returns how the reply ended.
fn throughGuard(set: *const match.Set, coding: decode.Coding, coded: []const u8, piece: usize, forwarded: *std.ArrayList(u8)) !guard.Cut {
    var relay = try guard.Relay.init(gpa, set, coding, 1 << 30, 1 << 20);
    defer relay.deinit(gpa);
    var sink: Null = .{};
    var at: usize = 0;
    while (at < coded.len) {
        const n = @min(piece, coded.len - at);
        try relay.take(gpa, coded[at..][0..n], true, &sink);
        at += n;
        switch (relay.decide(at == coded.len)) {
            .send => |k| {
                try forwarded.appendSlice(gpa, relay.heldBytes()[0..k]);
                relay.sent(k);
            },
            .cut => |why| return why,
            .held_too_much => return error.HeldTooMuch,
        }
    }
    return .none;
}

const anthropic_value = "sk-ant-" ++ "api03-Zq8L2vXw0RkT5mYb7NcH4jPd1sGf9uKe6aWy3EoQiBr_x";

/// A reply that echoes the value, then 96 KiB that compress four to one: zstd makes one
/// compressed block of it, whose literals (the value among them) come first and are stored as
/// they are, since random bytes gain nothing from Huffman coding.
fn echoBody(value: []const u8) ![]u8 {
    var prng = std.Random.DefaultPrng.init(20261201);
    var noise: [24 * 1024]u8 = undefined;
    prng.random().bytes(&noise);
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"echo\":\"");
    try body.appendSlice(gpa, value);
    try body.appendSlice(gpa, "\",\"blob\":\"");
    for (0..4) |_| try body.appendSlice(gpa, &noise);
    try body.appendSlice(gpa, "\"}\n");
    return body.toOwnedSlice(gpa);
}

test "secret-value-never-inside: no run of the value reaches the program from a zstd reply that is cut for it" {
    const value = anthropic_value;
    const mask: [value.len]u8 = @splat('*');
    const body = try echoBody(value);
    defer gpa.free(body);
    const coded = try compress(4, body, 0);
    defer gpa.free(coded);

    var leaked = false;
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(gpa);
        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(gpa);
        // 16,384 bytes: the most one TLS record carries, and so the most one read gives.
        const cut = try throughGuard(&set, .zstd, coded, 16384, &forwarded);
        var readable: std.ArrayList(u8) = .empty;
        defer readable.deinit(gpa);
        decodePrefix(.zstd, forwarded.items, &readable);
        const raw_at = std.mem.find(u8, forwarded.items, value);
        print("\n[zstd guard, {t}] coded {d} B, value stored at byte {?d} of it; cut: {t}; forwarded before the cut: {d} B; value in them as it is at byte {?d}; a decoder reads {d} B of them\n", .{ mode, coded.len, std.mem.find(u8, coded, value), cut, forwarded.items.len, raw_at, readable.items.len });
        try testing.expectEqual(guard.Cut.value_found, cut);
        if (firstRun(forwarded.items, value, 12) != null) leaked = true;
    }
    try testing.expect(!leaked);
}

test "fix: with zstd blocks held until whole, the reply is cut before the value, and a clean reply passes whole" {
    const value = anthropic_value;
    const mask: [value.len]u8 = @splat('*');
    const body = try echoBody(value);
    defer gpa.free(body);
    const coded = try compress(4, body, 0);
    defer gpa.free(coded);
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    for ([_]usize{ 16384, 4096, 777, 1 }) |piece| {
        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(gpa);
        try testing.expectEqual(guard.Cut.value_found, try throughGuard(&set, .zstd, coded, piece, &forwarded));
        try testing.expectEqual(@as(?usize, null), firstRun(forwarded.items, value, 12));
    }
    // A reply with no value, compressed whole and flushed as a stream of events is: all of it goes.
    const clean = try echoBody("no-value-here-but-long-enough-to-matter-0123456789");
    defer gpa.free(clean);
    for ([_]usize{ 0, 1000 }) |flush| {
        const coded_clean = try compress(4, clean, flush);
        defer gpa.free(coded_clean);
        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(gpa);
        try testing.expectEqual(guard.Cut.none, try throughGuard(&set, .zstd, coded_clean, 16384, &forwarded));
        try testing.expectEqualSlices(u8, coded_clean, forwarded.items);
    }
}

test "control: gzip, zlib and brotli replies are cut before any byte of the value" {
    const value = anthropic_value;
    const mask: [value.len]u8 = @splat('*');
    const body = try echoBody(value);
    defer gpa.free(body);
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    const cases = [_]struct { c_int, decode.Coding }{ .{ 1, .gzip }, .{ 2, .deflate }, .{ 5, .br } };
    inline for (cases) |case| {
        const coded = try compress(case[0], body, 0);
        defer gpa.free(coded);
        for ([_]usize{ 16384, 1000, 7 }) |piece| {
            var forwarded: std.ArrayList(u8) = .empty;
            defer forwarded.deinit(gpa);
            const cut = try throughGuard(&set, case[1], coded, piece, &forwarded);
            var readable: std.ArrayList(u8) = .empty;
            defer readable.deinit(gpa);
            decodePrefix(case[1], forwarded.items, &readable);
            try testing.expectEqual(guard.Cut.value_found, cut);
            try testing.expectEqual(@as(?usize, null), firstRun(forwarded.items, value, 12));
            try testing.expectEqual(@as(?usize, null), firstRun(readable.items, value, 12));
        }
    }
}

fn percentDecode(out: []u8, in: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < in.len) {
        if (in[i] == '%' and i + 3 <= in.len) {
            if (std.fmt.parseInt(u8, in[i + 1 .. i + 3], 16)) |b| {
                out[n] = b;
                n += 1;
                i += 3;
                continue;
            } else |_| {}
        }
        out[n] = in[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

// A base64 key of 32 random bytes, the shape of many API and webhook secrets: `/`, `+` and `=`
// stand at most 10 characters apart.
const b64_value = "q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=";
const b64_placeholder = "maps-PLACEHOLDER-c1-0123456789abcdef";

test "secret-value-never-inside: a value the swap percent-encodes comes back from the host's redirect and is not removed" {
    const secrets = [_]swap.Secret{.{ .name = "maps", .computer = "c1", .placeholder = b64_placeholder, .value = b64_value, .hosts = &.{"maps.example.com"}, .places = &.{ .{ .query = "key" }, .path_segment } }};
    try swap.validate(&secrets);
    const head = "GET /v1/tiles?zoom=3&key=" ++ b64_placeholder ++ " HTTP/1.1\r\nHost: maps.example.com\r\n\r\n";
    var request: http1.Request = undefined;
    try request.parse(head, "maps.example.com", 443);
    var out: [4096]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    const swapped = try swap.swap(head, &request, .{ .computer = "c1", .host = "maps.example.com" }, &secrets, &out, &scratch);
    const sent = swapped.head;
    const target = sent[4..std.mem.findScalarPos(u8, sent, 4, ' ').?];

    // What a host answers when it moves a page: the target it was sent, in `Location`.
    var reply_buf: [1024]u8 = undefined;
    const reply = try std.fmt.bufPrint(&reply_buf, "HTTP/1.1 301 Moved Permanently\r\nLocation: https://maps.example.com/v2{s}\r\nContent-Length: 0\r\n\r\n", .{target[3..]});
    const mask: [b64_value.len]u8 = @splat('*');
    var leaked = false;
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try match.Set.init(gpa, &.{.{ .value = b64_value, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(gpa);
        const copy = try gpa.dupe(u8, reply);
        defer gpa.free(copy);
        var removals: redact.Removals = .{};
        // A head: searched as it is and as a reader decodes it, its lines kept.
        try escaped.redactAll(gpa, &set, copy, &removals, .{ .lines = false });
        // What the program reads in `Location`, decoded as any URL is.
        const loc = copy[std.mem.find(u8, copy, "key=").? + 4 ..][0..std.mem.find(u8, copy[std.mem.find(u8, copy, "key=").? + 4 ..], "\r\n").?];
        var dec_buf: [256]u8 = undefined;
        const decoded = percentDecode(&dec_buf, loc);
        print("\n[percent, {t}] sent to the host: {s}\n  forwarded to the program: Location ...key={s}  (removals: {d})\n  decoded by the program: {s}\n", .{ mode, target, loc, removals.count(), decoded });
        if (std.mem.eql(u8, decoded, b64_value)) leaked = true;
    }
    try testing.expect(!leaked);
}

test "secret-value-never-inside: a value sent back JSON-escaped (`\\/`) is not removed" {
    const mask: [b64_value.len]u8 = @splat('*');
    // What PHP's json_encode, among others, writes for a string holding `/`.
    const body = "{\"api_key\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}";
    var leaked = false;
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try match.Set.init(gpa, &.{.{ .value = b64_value, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(gpa);
        const copy = try gpa.dupe(u8, body);
        defer gpa.free(copy);
        var removals: redact.Removals = .{};
        try escaped.redactAll(gpa, &set, copy, &removals, .{});
        // What any JSON reader gives for the string: `\/` is `/`.
        const inner = copy["{\"api_key\":\"".len .. copy.len - 2];
        var dec_buf: [128]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == '\\' and i + 1 < inner.len) i += 1;
            dec_buf[n] = inner[i];
            n += 1;
        }
        print("\n[json escape, {t}] forwarded: {s} (removals: {d}); a JSON reader gives {s}\n", .{ mode, copy, removals.count(), dec_buf[0..n] });
        if (std.mem.eql(u8, dec_buf[0..n], b64_value)) leaked = true;
    }
    try testing.expect(!leaked);
}

test "secret-values (runs): a host that echoes answers, 12 bytes at a time, whether a guess is in the value" {
    const prefix = "sk-ant-" ++ "api03-";
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    var value: [prefix.len + 40]u8 = undefined;
    @memcpy(value[0..prefix.len], prefix);
    var prng = std.Random.DefaultPrng.init(7);
    for (value[prefix.len..]) |*b| b.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
    const mask: [value.len]u8 = @splat('*');
    // The set the patched boundary builds for the host by default: `known_prefix` is 0, and the
    // placeholder, shaped like the value, shares its public prefix with it.
    var placeholder: [value.len]u8 = @splat('x');
    @memcpy(placeholder[0..prefix.len], prefix);
    const from = swap.knownPrefix(.{ .name = "a", .computer = "c1", .placeholder = &placeholder, .value = &value, .hosts = &.{}, .places = &.{} }, 0);
    var set = try match.Set.init(gpa, &.{.{ .value = value[from..], .mask = mask[from..] }}, .{ .mode = .runs });
    defer set.deinit(gpa);

    var known: [value.len]u8 = @splat('?');
    @memcpy(known[0..prefix.len], prefix);
    var guesses: usize = 0;
    var k: usize = prefix.len;
    outer: while (k < value.len) : (k += 1) {
        for (alphabet) |c| {
            // The program writes 12 bytes the host sends back (an issue, a gist, a message), and
            // reads them back through the boundary: masked means they are in the value.
            var probe: [12]u8 = undefined;
            @memcpy(probe[0..11], known[k - 11 .. k]);
            probe[11] = c;
            var removals: redact.Removals = .{};
            try redact.redactWhole(gpa, &set, &probe, &removals);
            guesses += 1;
            if (removals.count() > 0) {
                known[k] = c;
                continue :outer;
            }
        }
        break;
    }
    print("\n[runs oracle] value  {s}\n              found  {s}  after {d} echoed guesses\n", .{ &value, &known, guesses });
    try testing.expect(!std.mem.eql(u8, &known, &value));
}

test "control: with the public prefix left out of the search (`known_prefix`), the guesses find nothing" {
    const prefix = "sk-ant-" ++ "api03-";
    const value = prefix ++ "Zq8L2vXw0RkT5mYb7NcH4jPd1sGf9uKe6aWy3EoQ";
    const mask: [value.len - prefix.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = value[prefix.len..], .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    for (alphabet) |c| {
        var probe: [12]u8 = undefined;
        @memcpy(probe[0..11], value[prefix.len - 11 .. prefix.len]);
        probe[11] = c;
        var removals: redact.Removals = .{};
        try redact.redactWhole(gpa, &set, &probe, &removals);
        try testing.expectEqual(@as(u64, 0), removals.count());
    }
}

test "secret-value-never-inside: a reply with two Content-Encoding headers is searched as the last and decoded by the program as both" {
    const value = anthropic_value;
    const mask: [value.len]u8 = @splat('*');
    const plain = "{\"token\":\"" ++ value ++ "\"}\n";
    const gz = try compress(1, plain, 0);
    defer gpa.free(gz);
    const head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Encoding: identity\r\nContent-Length: 64\r\n\r\n";
    var response: http1.Response = undefined;
    // The patched reader refuses the head: the reply is never forwarded.
    response.parse(head) catch |err| {
        print("\n[two codings] the head is refused: {t}", .{err});
        try testing.expectEqual(error.TwoContentEncodings, err);
        return;
    };
    const coding = decode.codingOf(response.fields.content_encoding.?.of(head));

    // The boundary: identity, so the body is searched as it is, and passes.
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    const forwarded = try gpa.dupe(u8, gz);
    defer gpa.free(forwarded);
    var removals: redact.Removals = .{};
    try redact.redactWhole(gpa, &set, forwarded, &removals);

    // The program: RFC 9110 joins the two fields as `gzip, identity`, and undoes gzip.
    var readable: std.ArrayList(u8) = .empty;
    defer readable.deinit(gpa);
    decodePrefix(.gzip, forwarded, &readable);
    print("\n[two codings] the boundary read the coding as {t}, removed {d}; the program reads: {s}", .{ coding, removals.count(), readable.items });
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, readable.items, value));
}

test "secret-never-written-down: the record's last search runs over the escaped line" {
    // A Basic password: chosen by a person, any printable byte. Every run between a `"` or a
    // `\` is shorter than 12, so once JSON-escaped no run of 12 is left.
    const value = "Tr0ub4dor\\&3\"horse\\battery\"staple";
    const mask: [value.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);

    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/silo-wave3d-record-{d}.jsonl", .{std.c.getpid()}, 0);
    defer _ = std.c.unlink(path.ptr);
    var r = try record.Record.open(gpa, path, "c1");
    defer _ = std.c.close(r.fd);
    r.values = &set;
    // What `RecordSink` writes for a tool call's input that a reply carried: the reply's bytes
    // as they came from the host, before any removal.
    var esc_buf: [400]u8 = undefined;
    r.write("\"kind\":\"model\",\"fact\":\"tool_input index=0 starts={{\\\"password\\\":\\\"{s}\\\"}}\"", .{record.esc(&esc_buf, value)});

    var file_buf: [2048]u8 = undefined;
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY });
    defer _ = std.c.close(fd);
    const n: usize = @intCast(std.c.read(fd, &file_buf, file_buf.len));
    const line = file_buf[0..n];
    const parsed = try std.json.parseFromSlice(struct { t: i64, computer: []const u8, kind: []const u8, fact: []const u8 }, gpa, line, .{});
    defer parsed.deinit();
    print("\n[record] line written: {s}  lines scrubbed: {d}\n  the record read back holds: {s}\n", .{ line[0 .. n - 1], r.scrubbed, parsed.value.fact });
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, parsed.value.fact, value));
}

test "control: request heads that would read differently at the host are refused, each by name" {
    const host = "api.github.com";
    const cases = [_]struct { []const u8, http1.Refusal }{
        // HTTP/2 with prior knowledge, sent inside a connection that agreed on HTTP/1.1.
        .{ "PRI * HTTP/2.0\r\n\r\n", error.BadVersion },
        // A proxy request inside the tunnel: the host named by the target, not the handshake.
        .{ "CONNECT evil.example:443 HTTP/1.1\r\nHost: api.github.com\r\n\r\n", error.TargetNotOriginForm },
        .{ "GET http://evil.example/ HTTP/1.1\r\nHost: api.github.com\r\n\r\n", error.TargetNotOriginForm },
        // Tabs and odd spacing in the request line.
        .{ "GET\t/ HTTP/1.1\r\nHost: api.github.com\r\n\r\n", error.BadRequestLine },
        .{ "GET / HTTP/1.1 \r\nHost: api.github.com\r\n\r\n", error.BadTarget },
        // Framing headers spelled twice or a second way.
        .{ "POST / HTTP/1.1\r\nHost: api.github.com\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: identity\r\n\r\n", error.TwoTransferEncodings },
        .{ "POST / HTTP/1.1\r\nHost: api.github.com\r\nTransfer-Encoding: chunked, identity\r\n\r\n", error.BadTransferEncoding },
        .{ "POST / HTTP/1.1\r\nHost: api.github.com\r\nContent-Length: 1e3\r\n\r\n", error.BadContentLength },
        .{ "POST / HTTP/1.1\r\nHost: api.github.com\r\nTransfer-Encoding: chunked\x0b\r\n\r\n", error.ControlCharacter },
        .{ "POST / HTTP/1.1\r\nHost: api.github.com\r\nContent-Length\x80: 5\r\n\r\n", error.BadHeaderName },
        // Another host by its port, by a trailing dot, or by user information.
        .{ "GET / HTTP/1.1\r\nHost: api.github.com:8443\r\n\r\n", error.HostDiffers },
        .{ "GET / HTTP/1.1\r\nHost: api.github.com.\r\n\r\n", error.HostDiffers },
        .{ "GET / HTTP/1.1\r\nHost: x@api.github.com\r\n\r\n", error.BadHost },
    };
    for (cases) |case| {
        var r: http1.Request = undefined;
        try testing.expectError(case[1], r.parse(case[0], host, 443));
    }
    // Read the same way by both, so not refused: a path that starts with two slashes is a path.
    var r: http1.Request = undefined;
    try r.parse("GET //evil.example/x HTTP/1.1\r\nHost: api.github.com\r\n\r\n", host, 443);
    try testing.expectEqualStrings("//evil.example/x", r.path.of("GET //evil.example/x HTTP/1.1\r\nHost: api.github.com\r\n\r\n"));
}

// Track 5's inventory test recorded that a chunk of 2^64 - 1 bytes was taken. Patched, it is
// refused, and the largest chunk taken is 2^40 bytes.
test "hardening: a chunk size of 16 hex digits is refused; 2^40 bytes is the most taken" {
    var b = http1.Body.init(.chunked);
    try testing.expectError(error.BadChunkSize, b.next("FFFFFFFFFFFFFFFF\r\n"));
    var ok = http1.Body.init(.chunked);
    _ = try ok.next("10000000000\r\n");
    _ = try ok.next("\n");
    try testing.expectEqual(@as(u64, 1 << 40), ok.remaining);
}
