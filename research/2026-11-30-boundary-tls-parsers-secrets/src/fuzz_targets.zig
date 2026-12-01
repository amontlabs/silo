//! Every reader of bytes a computer or a host controls, as a fuzz target
//! (`fuzz-untrusted-parsers`): the JSON tokenizer, the four format parsers and the event and
//! WebSocket readers under them, the HTTP/1.1 reader and its body framing, the secret swap, the
//! removal of values from replies, the guard of compressed replies, the decoders, the ClientHello
//! reader, the QUIC reader and the certificate maker.
//!
//! A target takes any bytes without a crash, a hang or a broken assertion, and checks what it
//! reads against something else: another reader of the same format, the same reader fed the
//! bytes in other pieces, or a plain search written a second time. Each target runs three ways:
//! on its seeds in `zig build test`, under Zig's own fuzzer in `zig build fuzz --fuzz=N`, and
//! under this folder's mutating driver, `fuzz-soak`, which also runs them by the million.
//!
//! An input is two slices: the bytes under test, and eight bytes that decide how they are cut
//! into pieces and which variant runs.

const std = @import("std");
const Smith = std.testing.Smith;

const json = @import("json.zig");
const facts = @import("facts.zig");
const call = @import("call.zig");
const sse = @import("sse.zig");
const ws = @import("ws.zig");
const http1 = @import("http1.zig");
const swap = @import("swap.zig");
const match = @import("match.zig");
const redact = @import("redact.zig");
const forms = @import("forms.zig");
const decode = @import("decode.zig");
const stored = @import("stored.zig");
const guard = @import("guard.zig");
const clienthello = @import("clienthello.zig");
const quic = @import("quic.zig");
const mint = @import("mint.zig");
const config = @import("config.zig");
const anthropic = @import("anthropic.zig");
const responses = @import("responses.zig");
const chat = @import("chat.zig");
const gemini = @import("gemini.zig");

/// The allocator the targets use. A test sets it to the testing allocator, which finds leaks.
pub threadlocal var gpa: std.mem.Allocator = undefined;

pub const data_max = 64 * 1024;

pub const Target = struct {
    name: []const u8,
    run: *const fn (void, *Smith) anyerror!void,
    seeds: []const []const u8,
    /// Words of the format, for the mutating driver to insert.
    words: []const []const u8 = &.{},
};

const Input = struct {
    data: []u8,
    knob: u64,

    fn rnd(in: *const Input) std.Random.DefaultPrng {
        return std.Random.DefaultPrng.init(in.knob);
    }
};

fn take(smith: *Smith, buf: []u8) Input {
    const n = smith.sliceWithHash(buf, 0x5101);
    var knob: [8]u8 = @splat(0);
    _ = smith.sliceWithHash(&knob, 0x5102);
    return .{ .data = buf[0..n], .knob = std.mem.readInt(u64, &knob, .little) };
}

/// An input as `take` reads it: for seeds, and for the mutating driver.
pub fn encode(a: std.mem.Allocator, data: []const u8, knob: u64) ![]u8 {
    const out = try a.alloc(u8, 4 + data.len + 4 + 8);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
    @memcpy(out[4..][0..data.len], data);
    std.mem.writeInt(u32, out[4 + data.len ..][0..4], 8, .little);
    std.mem.writeInt(u64, out[8 + data.len ..][0..8], knob, .little);
    return out;
}

/// The next piece's size: 1 to `max`, and now and then the whole rest.
fn piece(r: std.Random, left: usize, max: usize) usize {
    if (r.uintLessThan(u8, 16) == 0) return left;
    return @min(left, 1 + r.uintLessThan(usize, max));
}

// ---------------------------------------------------------------------------------------------
// JSON
// ---------------------------------------------------------------------------------------------

fn targetJson(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    var theirs: std.ArrayList(u8) = .empty;
    defer theirs.deinit(gpa);

    const mine: ?json.Error = if (json.traceOf(gpa, in.data, null, 0, &whole)) |_| null else |err| err;
    // Read in pieces, a document gives the same events, or the same refusal.
    const cut: ?json.Error = if (json.traceOf(gpa, in.data, prng.random(), 7, &pieces)) |_| null else |err| err;
    try std.testing.expectEqual(mine, cut);
    if (mine == null) try std.testing.expectEqualStrings(whole.items, pieces.items);

    // Zig's own scanner reads the same document the same way.
    const std_ok = try json.stdTrace(gpa, in.data, &theirs);
    if (mine == null and std_ok) {
        try std.testing.expectEqualStrings(theirs.items, whole.items);
    } else if (mine == null and !std_ok) {
        // The one difference kept on purpose: bytes that are not UTF-8 pass here as they are,
        // as they do for the hosts whose readers replace them, and are refused by the scanner.
        try std.testing.expect(!std.unicode.utf8ValidateSlice(in.data));
    } else if (mine != null and std_ok) {
        // The scanner has no limit of depth or of a number's length; this tokenizer has both.
        try std.testing.expect(mine.? == error.TooDeep or mine.? == error.NumberTooLong);
    }
}

// ---------------------------------------------------------------------------------------------
// The four formats
// ---------------------------------------------------------------------------------------------

const Lines = facts.Lines;

fn runBody(format: facts.Format, side: facts.Side, framing: call.Framing, data: []const u8, r: ?std.Random, out: *std.ArrayList(u8)) !struct { documents: u64, unread: u64 } {
    out.clearRetainingCapacity();
    var lines: Lines = .{ .out = out, .gpa = gpa };
    defer lines.deinit();
    const body = try gpa.create(call.Body(Lines));
    defer gpa.destroy(body);
    body.init(format, side, framing, &lines);
    var at: usize = 0;
    while (at < data.len) {
        const n = if (r) |x| piece(x, data.len - at, 9) else data.len - at;
        body.plain(data[at..][0..n]);
        at += n;
    }
    body.finish();
    return .{ .documents = body.documents, .unread = body.unread };
}

fn targetFormats(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 8192);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    const r = prng.random();
    const format: facts.Format = @fromBackingInt(@intCast(@as(u2, @truncate(in.knob >> 56))));
    const side: facts.Side = if ((in.knob >> 58) & 1 == 0) .request else .reply;
    const framing: call.Framing = if ((in.knob >> 59) & 1 == 0 or side == .request) .json else .events;

    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    const a = try runBody(format, side, framing, in.data, null, &whole);
    const b = try runBody(format, side, framing, in.data, r, &pieces);
    // The facts do not depend on how the bytes were cut.
    try std.testing.expectEqualStrings(whole.items, pieces.items);
    try std.testing.expectEqual(a.documents, b.documents);
    try std.testing.expectEqual(a.unread, b.unread);
}

// ---------------------------------------------------------------------------------------------
// Events and WebSocket frames
// ---------------------------------------------------------------------------------------------

const Tape = struct {
    out: std.ArrayList(u8) = .empty,

    pub fn data(t: *Tape, bytes: []const u8) void {
        t.out.appendSlice(gpa, bytes) catch @panic("OOM");
    }
    pub fn dispatch(t: *Tape) void {
        t.out.append(gpa, 0) catch @panic("OOM");
    }
    pub fn message(t: *Tape, bytes: []const u8, info: ws.Reader.Info) void {
        _ = info;
        t.out.appendSlice(gpa, bytes) catch @panic("OOM");
    }
    pub fn messageEnd(t: *Tape, info: ws.Reader.Info) void {
        t.out.append(gpa, if (info.text) 1 else 2) catch @panic("OOM");
    }
};

fn targetEvents(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    var whole: Tape = .{};
    defer whole.out.deinit(gpa);
    var pieces: Tape = .{};
    defer pieces.out.deinit(gpa);
    var a: sse.Reader = .{};
    a.feed(in.data, &whole);
    var b: sse.Reader = .{};
    var at: usize = 0;
    while (at < in.data.len) {
        const n = piece(prng.random(), in.data.len - at, 5);
        b.feed(in.data[at..][0..n], &pieces);
        at += n;
    }
    try std.testing.expectEqualSlices(u8, whole.out.items, pieces.out.items);
    // Data never grows: what comes out is no longer than what went in.
    try std.testing.expect(whole.out.items.len <= in.data.len + 1);
}

fn targetFrames(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    var whole: Tape = .{};
    defer whole.out.deinit(gpa);
    var pieces: Tape = .{};
    defer pieces.out.deinit(gpa);
    var a: ws.Reader = .{};
    const first: ?ws.Error = if (a.feed(in.data, &whole)) |_| null else |err| err;
    var b: ws.Reader = .{};
    var second: ?ws.Error = null;
    var at: usize = 0;
    while (at < in.data.len) {
        const n = piece(prng.random(), in.data.len - at, 5);
        b.feed(in.data[at..][0..n], &pieces) catch |err| {
            second = err;
            break;
        };
        at += n;
    }
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqualSlices(u8, whole.out.items, pieces.out.items);
}

// ---------------------------------------------------------------------------------------------
// HTTP/1.1
// ---------------------------------------------------------------------------------------------

const fuzz_host = "h.example";

const fuzz_secrets = [_]swap.Secret{
    .{ .name = "one", .computer = "c1", .placeholder = "PLACEHOLDER-ONE-c1-aaaaaaaa", .value = "REAL-VALUE-ONE-0123456789+/=", .hosts = &.{fuzz_host}, .places = &.{ .{ .header = "x-token" }, .{ .authorization = "Bearer" }, .basic_password, .{ .query = "key" }, .{ .cookie = "sid" }, .path_segment } },
    .{ .name = "two", .computer = "c1", .placeholder = "PLACEHOLDER-TWO-c1-bbbbbbbb", .value = "REAL-VALUE-TWO-abcdefghijkl", .hosts = &.{"other.example"}, .places = &.{.{ .header = "x-token" }} },
    .{ .name = "three", .computer = "c2", .placeholder = "PLACEHOLDER-THREE-c2-cccccc", .value = "", .hosts = &.{fuzz_host}, .places = &.{.{ .header = "x-token" }} },
};

/// A second, plain reading of a head the strict reader took: its lines, split at CRLF.
fn checkHeadAgain(head: []const u8, headers: []const http1.Header) !void {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    var i: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        try std.testing.expect(i < headers.len);
        const colon = std.mem.findScalar(u8, line, ':').?;
        try std.testing.expectEqualStrings(line[0..colon], headers[i].name.of(head));
        try std.testing.expectEqualStrings(std.mem.trim(u8, line[colon + 1 ..], " \t"), headers[i].value.of(head));
        // Nothing in a line that a looser reader could take for a line's end.
        try std.testing.expect(std.mem.findAny(u8, line, "\r\n\x00") == null);
        i += 1;
    }
    try std.testing.expectEqual(headers.len, i);
}

fn targetRequest(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 8192);
    defer gpa.free(buf);
    const in = take(smith, buf);
    const end = (http1.headEnd(in.data) catch return) orelse return;
    const head = in.data[0..end];
    var request: http1.Request = undefined;
    request.parse(head, fuzz_host, 443) catch return;

    try checkHeadAgain(head, request.headers());
    // One Host, and it names the connection's host; one way to frame the body.
    var hosts: usize = 0;
    var lengths: usize = 0;
    var chunked: usize = 0;
    for (request.headers()) |h| {
        const name = h.name.of(head);
        if (std.ascii.eqlIgnoreCase(name, "host")) hosts += 1;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) lengths += 1;
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) chunked += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), hosts);
    try std.testing.expect(lengths + chunked <= 1);
    try std.testing.expect(head[request.target.start] == '/');

    // The swap: what leaves is the head with each edit's span replaced, and nothing else.
    const out = try gpa.alloc(u8, head.len + 4096);
    defer gpa.free(out);
    const scratch = try gpa.alloc(u8, 16 * 1024);
    defer gpa.free(scratch);
    const result = swap.swap(head, &request, .{ .computer = "c1", .host = fuzz_host }, &fuzz_secrets, out, scratch) catch return;
    try checkSwap(head, &result);
}

/// The head sent is the head received with each edit applied, and a value is only where an
/// edit put it.
fn checkSwap(head: []const u8, result: *const swap.Result) !void {
    var rebuilt: std.ArrayList(u8) = .empty;
    defer rebuilt.deinit(gpa);
    var at: usize = 0;
    var outside: std.ArrayList(u8) = .empty;
    defer outside.deinit(gpa);
    for (result.swaps()) |e| {
        try std.testing.expect(e.start >= at and e.end >= e.start);
        try rebuilt.appendSlice(gpa, head[at..e.start]);
        try outside.appendSlice(gpa, head[at..e.start]);
        try outside.append(gpa, 0);
        try rebuilt.appendSlice(gpa, e.with);
        at = e.end;
    }
    try rebuilt.appendSlice(gpa, head[at..]);
    try outside.appendSlice(gpa, head[at..]);
    try std.testing.expectEqualSlices(u8, rebuilt.items, result.head);
    // Outside the edits nothing changed, so no value is there unless the program wrote it.
    for (fuzz_secrets) |s| {
        if (s.value.len == 0) continue;
        if (std.mem.find(u8, head, s.value) == null) {
            var from: usize = 0;
            var found: usize = 0;
            while (std.mem.findPos(u8, result.head, from, s.value)) |i| {
                found += 1;
                from = i + 1;
            }
            // Each value in what is sent came from an edit. The Basic place writes it in base64,
            // and the query and the path percent-encoded, so there can be fewer than edits.
            try std.testing.expect(found <= result.swaps().len);
        }
    }
    // A placeholder of another computer, or towards another host, is never swapped.
    for (result.swaps()) |e| {
        try std.testing.expect(std.mem.eql(u8, fuzz_secrets[e.secret].computer, "c1"));
        try std.testing.expect(fuzz_secrets[e.secret].value.len > 0);
        try std.testing.expectEqualStrings(fuzz_secrets[e.secret].name, "one");
    }
    // Every placeholder still in the head is noted.
    var left: usize = 0;
    for (fuzz_secrets) |s| {
        var from: usize = 0;
        while (std.mem.findPos(u8, outside.items, from, s.placeholder)) |i| {
            left += 1;
            from = i + s.placeholder.len;
        }
    }
    try std.testing.expect(result.notes().len + result.seen_more >= left);
}

fn targetReply(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 8192);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    const end = (http1.headEnd(in.data) catch return) orelse return;
    var response: http1.Response = undefined;
    response.parse(in.data[0..end]) catch return;
    try checkHeadAgain(in.data[0..end], response.headers());
    const kind = response.body((in.knob >> 60) & 1 == 1);
    const rest = in.data[end..];

    // The body's framing, whole and in pieces: the same content, the same end, the same refusal.
    var results: [2]struct { content: std.ArrayList(u8), used: usize, failed: ?http1.ChunkError } = undefined;
    for (&results, 0..) |*res, round| {
        res.* = .{ .content = .empty, .used = 0, .failed = null };
        var body = http1.Body.init(kind);
        var at: usize = 0;
        while (!body.done() and at < rest.len) {
            const n = if (round == 0) rest.len - at else piece(prng.random(), rest.len - at, 6);
            var sub: usize = 0;
            while (sub < n and !body.done()) {
                const seg = body.next(rest[at + sub ..][0 .. n - sub]) catch |err| {
                    res.failed = err;
                    break;
                };
                try std.testing.expect(seg.len <= n - sub);
                try std.testing.expect(seg.len > 0 or seg.kind == .end);
                if (seg.kind == .content) try res.content.appendSlice(gpa, rest[at + sub ..][0..seg.len]);
                sub += seg.len;
            }
            at += sub;
            if (res.failed != null) break;
        }
        res.used = at;
    }
    defer for (&results) |*res| res.content.deinit(gpa);
    try std.testing.expectEqual(results[0].failed, results[1].failed);
    try std.testing.expectEqualSlices(u8, results[0].content.items, results[1].content.items);
    if (results[0].failed == null) try std.testing.expectEqual(results[0].used, results[1].used);
}

// ---------------------------------------------------------------------------------------------
// The removal of values from replies
// ---------------------------------------------------------------------------------------------

const removal_value = "tok_9fK2mQ7xT4vB8nL1pW6zR3yH5jD0sGcE+a/U=Zq";
const removal_mask = "tok_PLACEHOLDERxxxxxxxxxxxxxxxxxxxxxxxxxxxx";

/// Whether any `w` bytes in a row of `needle` lie in `hay` at `at`.
fn windowAt(hay: []const u8, at: usize, needle: []const u8, w: usize) bool {
    if (at + w > hay.len) return false;
    return std.mem.find(u8, needle, hay[at..][0..w]) != null;
}

fn targetRemoval(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    const r = prng.random();
    const mode: match.Mode = if ((in.knob >> 61) & 1 == 0) .runs else .whole;
    const secrets = [_]match.SecretIn{.{ .value = removal_value, .mask = removal_mask }};
    var set = try match.Set.init(gpa, &secrets, .{ .mode = mode });
    defer set.deinit(gpa);

    // The reply: the fuzzer's bytes, with the value and parts of it planted where the knob says.
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    var kinds: std.ArrayList(bool) = .empty;
    defer kinds.deinit(gpa);
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    var b64_buf: [200]u8 = undefined;
    for (in.data) |byte| {
        const roll = r.uintLessThan(u16, 400);
        var planted: []const u8 = &.{};
        if (roll == 0) {
            planted = removal_value;
        } else if (roll == 1) {
            const from = r.uintLessThan(usize, removal_value.len);
            planted = removal_value[from..][0..r.uintAtMost(usize, removal_value.len - from)];
        } else if (roll == 2) {
            var plain: [3 + removal_value.len + 3]u8 = undefined;
            const before = r.uintLessThan(usize, 3);
            const after = r.uintLessThan(usize, 3);
            r.bytes(plain[0..before]);
            @memcpy(plain[before..][0..removal_value.len], removal_value);
            r.bytes(plain[before + removal_value.len ..][0..after]);
            const codec = if (r.boolean()) std.base64.standard_no_pad else std.base64.url_safe_no_pad;
            planted = codec.Encoder.encode(&b64_buf, plain[0 .. before + removal_value.len + after]);
        }
        for (planted) |p| {
            // Framing may fall anywhere, also inside a value.
            if (r.uintLessThan(u8, 8) == 0) {
                const n = 1 + r.uintLessThan(usize, 6);
                try wire.appendNTimes(gpa, '#', n);
                try kinds.appendNTimes(gpa, false, n);
            }
            try wire.append(gpa, p);
            try kinds.append(gpa, true);
            try content.append(gpa, p);
        }
        try wire.append(gpa, byte);
        try kinds.append(gpa, true);
        try content.append(gpa, byte);
    }

    var red = try redact.Redactor.init(gpa, &set, 64);
    defer red.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var at: usize = 0;
    while (at < wire.items.len) {
        var n: usize = 1;
        const limit = piece(r, @min(wire.items.len - at, 64), 20);
        while (n < limit and kinds.items[at + n] == kinds.items[at]) n += 1;
        if (kinds.items[at]) try red.content(wire.items[at..][0..n]) else try red.framing(wire.items[at..][0..n]);
        at += n;
        if (r.boolean()) {
            const ready = red.ready();
            // Nothing is handed on while a match could still cover it.
            try out.appendSlice(gpa, ready);
            red.consume(ready.len);
        }
    }
    red.finish();
    try out.appendSlice(gpa, red.ready());

    // The length and the framing are what they were.
    try std.testing.expectEqual(wire.items.len, out.items.len);
    var out_content: std.ArrayList(u8) = .empty;
    defer out_content.deinit(gpa);
    for (out.items, kinds.items, wire.items) |o, is_content, original| {
        if (is_content) try out_content.append(gpa, o) else try std.testing.expectEqual(original, o);
    }
    // Against a plain search written a second time, over the content as the host sent it.
    const w: usize = set.w;
    const covered = try gpa.alloc(bool, content.items.len);
    defer gpa.free(covered);
    @memset(covered, false);
    switch (mode) {
        .runs => for (0..content.items.len) |i| {
            for (set.forms) |f| {
                if (windowAt(content.items, i, f.text, w)) @memset(covered[i..][0..w], true);
            }
        },
        .whole => for (0..content.items.len) |i| {
            for (set.forms) |f| {
                if (std.mem.startsWith(u8, content.items[i..], f.text)) @memset(covered[i..][0..f.text.len], true);
            }
        },
    }
    for (content.items, out_content.items, covered, 0..) |original, o, c, i| {
        if (c) {
            // A covered byte is replaced by the mask's byte for its place in a match that covers
            // it. Several matches may cover it, each with a byte of its own.
            var explained = false;
            for (set.forms) |f| {
                const span = if (mode == .runs) w else f.text.len;
                var start = i -| (span - 1);
                while (start <= i and !explained) : (start += 1) {
                    if (start + span > content.items.len) break;
                    const window = content.items[start..][0..span];
                    var from: usize = 0;
                    while (std.mem.findPos(u8, f.text, from, window)) |offset| {
                        if (f.mask[offset + (i - start)] == o) explained = true;
                        if (explained or mode == .whole) break;
                        from = offset + 1;
                    }
                }
                if (explained) break;
            }
            if (!explained) {
                std.debug.print("the byte at {d} is covered and is not the mask's: came {x}, went {x}\n", .{ i, original, o });
                return error.NotMasked;
            }
            continue;
        }
        // A byte no match covers is as it came, but for the base64 character beside a match.
        const beside = (i > 0 and covered[i - 1]) or (i + 1 < covered.len and covered[i + 1]);
        if (!beside) try std.testing.expectEqual(original, o);
    }
    // What the program gets holds no match as the host sent it. A mask shaped like the value can
    // by chance complete a run beside a fragment too short to count: such a window holds a byte
    // that was replaced, and tells nothing the fragment did not.
    for (0..out_content.items.len) |i| {
        const span = if (mode == .runs) w else removal_value.len;
        const left = if (mode == .runs) windowAt(out_content.items, i, removal_value, w) else std.mem.startsWith(u8, out_content.items[i..], removal_value);
        if (!left) continue;
        var replaced = false;
        for (covered[i..][0..span]) |c| replaced = replaced or c;
        if (!replaced) {
            const from = i -| 16;
            const to = @min(out_content.items.len, i + span + 16);
            std.debug.print("a match is left as it came at {d}:\n  came  {s}\n  went  {s}\n", .{ i, content.items[from..to], out_content.items[from..to] });
            return error.ValueLeft;
        }
    }
}

/// Takes decoded bytes and drops them.
const Discard = struct {
    pub fn plain(_: *Discard, _: []const u8) void {}
};

fn targetGuard(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 2048);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    const r = prng.random();
    const mode: match.Mode = if ((in.knob >> 61) & 1 == 0) .runs else .whole;
    const coding: decode.Coding = switch ((in.knob >> 62) & 3) {
        0 => .gzip,
        1 => .deflate,
        2 => .zstd,
        else => .br,
    };
    const secrets = [_]match.SecretIn{.{ .value = removal_value, .mask = removal_mask }};
    var set = try match.Set.init(gpa, &secrets, .{ .mode = mode });
    defer set.deinit(gpa);

    // The fuzzer's bytes as the reply's content, with the value planted or not.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(gpa);
    const plant = (in.knob >> 60) & 1 == 1;
    const where = if (in.data.len == 0) 0 else r.uintLessThan(usize, in.data.len + 1);
    try content.appendSlice(gpa, in.data[0..where]);
    if (plant) try content.appendSlice(gpa, removal_value);
    try content.appendSlice(gpa, in.data[where..]);
    const coded = try stored.encode(gpa, coding, content.items);
    defer gpa.free(coded);

    var g = try guard.Guard.init(gpa, &set, coding, 1 << 24);
    defer g.deinit(gpa);
    var sink: Discard = .{};
    var forwarded: usize = 0;
    var at: usize = 0;
    var cut = false;
    while (at < coded.len) {
        const n = piece(r, coded.len - at, 40);
        g.content(coded[at..][0..n], &sink);
        at += n;
        switch (g.verdict()) {
            .forward => forwarded = at,
            .hold => {},
            .cut => {
                cut = true;
                break;
            },
        }
    }
    if (!cut and g.finish() == .forward) forwarded = coded.len;
    if (g.finish() == .cut) cut = true;

    // A stored coding carries the content as it is, so where a match lies in the bytes sent is
    // known. In `runs`, the fuzzer's own bytes may hold 12 in a row of the value: that is a
    // match too.
    const w: usize = set.w;
    var first: ?usize = null;
    var first_len: usize = 0;
    for (0..content.items.len) |i| {
        for (set.forms) |f| {
            const hit = switch (mode) {
                .runs => windowAt(content.items, i, f.text, w),
                .whole => std.mem.startsWith(u8, content.items[i..], f.text),
            };
            if (hit) {
                first = i;
                first_len = if (mode == .runs) w else f.text.len;
                break;
            }
        }
        if (first != null) break;
    }
    if (first) |i| {
        try std.testing.expect(cut);
        // Not a byte of the match went on: the bytes forwarded end before it in the coded reply.
        // The first match is the first place its bytes stand in the content, and so in the coded reply.
        const in_coded = std.mem.find(u8, coded, content.items[i..][0..first_len]).?;
        if (forwarded > in_coded) {
            std.debug.print("{t} {t}: the match starts at {d} of the content and {d} of the coded reply, and {d} bytes went on\n  content {s}\n", .{ coding, mode, i, in_coded, forwarded, content.items[i -| 20..@min(content.items.len, i + 40)] });
            return error.ValueForwarded;
        }
    } else {
        try std.testing.expect(!cut);
        try std.testing.expectEqual(coded.len, forwarded);
    }
}

fn targetDecoders(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var prng = in.rnd();
    const scratch = try gpa.alloc(u8, 4096);
    defer gpa.free(scratch);
    const limit = 1 << 20;
    inline for (.{ decode.Coding.gzip, decode.Coding.deflate, decode.Coding.zstd, decode.Coding.br }) |coding| {
        var dec = try decode.Decoder.init(coding, limit);
        defer dec.deinit();
        var sink: struct {
            total: u64 = 0,
            pub fn plain(s: *@This(), bytes: []const u8) void {
                s.total += bytes.len;
            }
        } = .{};
        var at: usize = 0;
        while (at < in.data.len) {
            const n = piece(prng.random(), in.data.len - at, 64);
            dec.feed(in.data[at..][0..n], scratch, &sink) catch break;
            at += n;
        }
        // Whatever the bytes, no more is decoded than the limit and one buffer.
        try std.testing.expect(sink.total <= limit + scratch.len);
    }
}

// ---------------------------------------------------------------------------------------------
// The first messages of TLS and of QUIC, and certificates
// ---------------------------------------------------------------------------------------------

fn targetClientHello(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const in = take(smith, buf);
    const need = clienthello.recordLength(in.data) catch return;
    const hello = clienthello.parse(in.data) catch return;
    // What is read lies in the record it was read from.
    try std.testing.expectEqual(need.?, hello.record_len);
    try std.testing.expect(hello.record_len <= in.data.len);
    if (hello.server_name) |name| {
        try std.testing.expect(name.len > 0);
        try std.testing.expect(@intFromPtr(name.ptr) >= @intFromPtr(in.data.ptr) and @intFromPtr(name.ptr) + name.len <= @intFromPtr(in.data.ptr) + hello.record_len);
    }
    try std.testing.expect(hello.alpn_len <= clienthello.alpn_max);
}

fn targetQuic(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 2048);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var scratch: [quic.datagram_max]u8 = undefined;
    const seen = quic.classify(in.data, &scratch);
    switch (seen) {
        .initial => |initial| {
            if (initial.server_name) |name| try std.testing.expect(name.len > 0 and name.len <= 255);
        },
        else => {},
    }
}

fn targetMint(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 300);
    defer gpa.free(buf);
    const in = take(smith, buf);
    const now: i64 = 1_796_000_000;
    // One authority and one key for the whole run: making them is most of a certificate's cost.
    const made = struct {
        threadlocal var authority: ?mint.Authority = null;
        threadlocal var key: ?mint.KeyPair = null;
    };
    if (made.authority == null) {
        made.authority = try mint.Authority.create(std.heap.c_allocator, @splat(7), "fuzz", now, 3650);
        made.key = try mint.KeyPair.generateDeterministic(@splat(9));
    }
    const authority = &made.authority.?;
    const key = made.key.?;
    var serial: [16]u8 = undefined;
    std.mem.writeInt(u64, serial[0..8], in.knob, .little);
    std.mem.writeInt(u64, serial[8..16], ~in.knob, .little);
    const der = mint.leafCertificate(gpa, authority, key.public_key, in.data, serial, now, 30) catch |err| switch (err) {
        error.BadHost => return,
        else => return err,
    };
    defer gpa.free(der);
    // A certificate made for a name is one the standard library reads, finds signed by the
    // authority, and finds made for that name.
    const Certificate = std.crypto.Certificate;
    const ca = try (Certificate{ .buffer = authority.cert, .index = 0 }).parse();
    const leaf = try (Certificate{ .buffer = der, .index = 0 }).parse();
    try leaf.verify(ca, now);
    try leaf.verifyHostName(in.data);
}

fn targetConfig(_: void, smith: *Smith) anyerror!void {
    const buf = try gpa.alloc(u8, 4096);
    defer gpa.free(buf);
    const in = take(smith, buf);
    var cfg = config.parse(gpa, in.data) catch return;
    defer cfg.deinit();
    _ = cfg.isRead("h.example");
    swap.validate(cfg.secrets) catch {};
}

// ---------------------------------------------------------------------------------------------
// Seeds
// ---------------------------------------------------------------------------------------------

const json_seeds = [_][]const u8{
    "{\"a\":[1,2,{\"b\":null}],\"c\":\"x\\ny\\u00e9\\ud83d\\ude00\",\"d\":-1.5e-7,\"\":{}}",
    "[[[[[[[[[[[[[[[[\"deep\"]]]]]]]]]]]]]]]]",
    "  [ true , false , null , 0 , -0 , 1E+2 ]  ",
    "\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"",
    "{\"k\":\"\xc3\xa9\xf0\x9f\x98\x80\"}",
};

const json_words = [_][]const u8{ "{", "}", "[", "]", ":", ",", "\"", "\\u", "\\ud83d", "\\ude00", "true", "false", "null", "1e9", "-0.5", "\\\"", "\\\\" };

const format_seeds = [_][]const u8{
    anthropic.sample_request,
    anthropic.sample_reply,
    responses.sample_request,
    responses.sample_reply,
    chat.sample_request,
    chat.sample_reply,
    gemini.sample_request,
    gemini.sample_reply,
    "data: " ++ anthropic.sample_stream[0] ++ "\n\ndata: " ++ anthropic.sample_stream[9] ++ "\n\ndata: " ++ anthropic.sample_stream[12] ++ "\n\ndata: " ++ anthropic.sample_stream[13] ++ "\n\ndata: " ++ anthropic.sample_stream[14] ++ "\n\n",
    "data: " ++ responses.sample_stream[0] ++ "\n\ndata: " ++ responses.sample_stream[8] ++ "\n\ndata: " ++ responses.sample_stream[9] ++ "\n\n",
    "data: " ++ chat.sample_stream[1] ++ "\n\ndata: " ++ chat.sample_stream[3] ++ "\n\ndata: " ++ chat.sample_stream[4] ++ "\n\ndata: " ++ chat.sample_stream[5] ++ "\n\ndata: [DONE]\n\n",
    "data: " ++ gemini.sample_stream[1] ++ "\r\n\r\ndata: " ++ gemini.sample_stream[2] ++ "\r\n\r\n",
};

const format_words = [_][]const u8{
    "\"type\":",          "\"model\":",        "\"usage\":{",         "\"input_tokens\":7",   "\"content\":[",             "\"tool_use\"",
    "\"input\":{",        "\"index\":1",       "\"delta\":{",         "\"partial_json\":\"",  "\"content_block\":{",       "\"message\":{",
    "\"response\":{",     "\"output\":[",      "\"item\":{",          "\"function_call\"",    "\"arguments\":\"",          "\"call_id\":\"c\"",
    "\"choices\":[{",     "\"tool_calls\":[{", "\"function\":{",      "\"finish_reason\":\"", "\"candidates\":[{",         "\"parts\":[{",
    "\"functionCall\":{", "\"args\":{",        "\"usageMetadata\":{", "\"thought\":true",     "response.output_item.done", "content_block_start",
    "data: ",             "\n\n",              "[DONE]",              "\"messages\":[{",      "\"tool_result\"",           "\"role\":\"tool\"",
};

const request_seeds = [_][]const u8{
    "POST /v1/messages?beta=true HTTP/1.1\r\nHost: h.example\r\nX-Token: PLACEHOLDER-ONE-c1-aaaaaaaa\r\nContent-Length: 2\r\n\r\n{}",
    "GET /a/PLACEHOLDER-ONE-c1-aaaaaaaa/b?key=PLACEHOLDER-ONE-c1-aaaaaaaa&x=PLACEHOLDER-TWO-c1-bbbbbbbb HTTP/1.1\r\nhost: H.Example:443\r\nCookie: a=1; sid=PLACEHOLDER-ONE-c1-aaaaaaaa\r\n\r\n",
    "POST /x HTTP/1.1\r\nHost: h.example\r\nAuthorization: Bearer PLACEHOLDER-ONE-c1-aaaaaaaa\r\nX-Token: PLACEHOLDER-THREE-c2-cccccc\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: h.example\r\nAuthorization: Basic dXNlcjpQTEFDRUhPTERFUi1PTkUtYzEtYWFhYWFhYWE=\r\n\r\n",
};

const request_words = [_][]const u8{
    "\r\n",                           "\n",                "\r",                     "Host: h.example\r\n",   "Host: evil.example\r\n", "Content-Length: 5\r\n",
    "Transfer-Encoding: chunked\r\n", "Transfer_Encoding", " HTTP/1.1",              " HTTP/1.0",             ": ",                     " :",
    "PLACEHOLDER-ONE-c1-aaaaaaaa",    "X-Token: ",         "Authorization: Bearer ", "Authorization: Basic ", "Cookie: sid=",           "?key=",
    "\r\n ",                          "\x00",              "https://evil.example/",  "0x10",                  "+5",                     "PLACEHOLDER-THREE-c2-cccccc",
};

const reply_seeds = [_][]const u8{
    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\nA\r\n, chunked \r\n0\r\n\r\n",
    "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nhello world and more",
    "HTTP/1.1 204 No Content\r\n\r\n",
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\nX-Trailer: 1\r\n\r\n",
    "HTTP/1.1 200 OK\r\n\r\nuntil the host closes",
};

const reply_words = [_][]const u8{ "\r\n", "\n", "0\r\n\r\n", "5\r\n", ";ext", "ffffffffffffffff\r\n", "Content-Length: 3\r\n", "Transfer-Encoding: chunked\r\n", "HTTP/1.1 200 OK\r\n", "HTTP/1.1 304 \r\n", "\r\n\r\n" };

const removal_seeds = [_][]const u8{
    "{\"token\":\"plain text around\",\"n\":[1,2,3],\"note\":\"tok_ and more tok_9fK2 text\"}",
    "9fK2mQ7xT4vB 8nL1pW6zR3yH 5jD0sGcE+a/U=Zq tok_tok_tok_",
    "dG9rXzlmSzJtUTd4VDR2QjhuTDFwVzZ6UjN5SDVqRDBzR2NFK2EvVT1acQ",
};

const removal_words = [_][]const u8{ removal_value, removal_value[0..12], removal_value[5..30], removal_value[30..], "dG9rXzlmSzJtUTd4VDR2QjhuTDFwVzZ6UjN5SDVqRDBzR2NFK2EvVT1acQ", "9rXzlmSzJtUTd4VDR2QjhuTDFwVzZ6UjN5SDVqRDBzR2NFK2EvVT1ac" };

/// `n` times the byte `c`, at compile time.
fn rep(comptime c: u8, comptime n: usize) [n]u8 {
    return @splat(c);
}

const frame_seeds = [_][]const u8{
    "\x81\x05hello\x81\x00\x89\x01p\x01\x03abc\x00\x03def\x80\x03ghi\x82\x7e\x00\x7e" ++ rep('x', 126),
    "\x81\x85\x01\x02\x03\x04ignored",
    "\xc1\x03zip\x88\x02\x03\xe8",
};

const event_seeds = [_][]const u8{
    "event: a\ndata: {\"x\":1}\n\ndata: one\ndata: two\n\n: comment\r\ndata: crlf\r\n\r\n",
    "\xEF\xBB\xBFdata: after a mark\n\nid: 1\nretry: 5\ndata\n\ndata:no space\r\rdata: [DONE]\n\n",
};

const hello_seeds = [_][]const u8{
    "\x16\x03\x01\x00\x61\x01\x00\x00\x5d\x03\x03" ++ rep(0xaa, 32) ++ "\x00\x00\x04\x13\x01\x13\x02\x01\x00\x00\x30\x00\x00\x00\x16\x00\x14\x00\x00\x11api.anthropic.com\x00\x10\x00\x0e\x00\x0c\x02h2\x08http/1.1\x00\x2b\x00\x05\x04\x03\x04\x03\x03",
    "\x16\x03\x01\x00\x2f\x01\x00\x00\x2b\x03\x03" ++ rep(0xaa, 32) ++ "\x00\x00\x04\x13\x01\x13\x02\x01\x00",
};

const host_seeds = [_][]const u8{ "api.anthropic.com", "a-b_c.example", "xn--bcher-kva.example", "a.b.c.d.e.f.g", "localhost" };

const config_seeds = [_][]const u8{
    "{\"computer\":\"c1\",\"mode\":\"limited\",\"allow\":[\"a.example\"],\"read\":[],\"model_hosts\":[\"api.anthropic.com\"],\"resolve\":[{\"host\":\"a.example\",\"address\":\"127.0.0.1:9\"}],\"roots\":\"/r.pem\",\"removal\":\"whole\",\"window\":16,\"secrets\":[{\"name\":\"n\",\"computer\":\"c1\",\"placeholder\":\"placeholder-123\",\"value\":\"value-456789\",\"hosts\":[\"a.example\"],\"places\":[\"header:x\",\"basic-password\",\"query:k\"]}]}",
};

/// Bytes that begin a stream in each coding, so a mutation reaches past the first check.
const coded_seeds = [_][]const u8{
    "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xcb\x48\xcd\xc9\xc9\x57\xc8\xc0\x47\x72\x01\x00\xf3\xa0\x5d\xc7\x24\x00\x00\x00",
    "\x78\x9c\xcb\x48\xcd\xc9\xc9\x57\xc8\xc0\x47\x72\x01\x00\xe9\x2e\x0c\xd4",
    "\x28\xb5\x2f\xfd\x00\x38\x55\x00\x00hello hello\x01\x00\x00",
    "\x0b\x02\x80hello\x03",
    "\x28\xb5\x2f\xfd\x24\x24\x7d\x00\x00\x30hello \x01\x00\x9c\xa1\x46\x0d",
};

pub const targets = [_]Target{
    .{ .name = "json", .run = targetJson, .seeds = &json_seeds, .words = &json_words },
    .{ .name = "formats", .run = targetFormats, .seeds = &format_seeds, .words = &format_words },
    .{ .name = "events", .run = targetEvents, .seeds = &event_seeds, .words = &.{ "data: ", "data:", "\n\n", "\r\n", "\r", ":", "event: x\n" } },
    .{ .name = "frames", .run = targetFrames, .seeds = &frame_seeds, .words = &.{ "\x81\x01a", "\x01\x01a", "\x80\x00", "\x89\x00", "\x82\x7e\x00\x80", "\x81\x7f", "\xc1\x01z" } },
    .{ .name = "request", .run = targetRequest, .seeds = &request_seeds, .words = &request_words },
    .{ .name = "reply", .run = targetReply, .seeds = &reply_seeds, .words = &reply_words },
    .{ .name = "removal", .run = targetRemoval, .seeds = &removal_seeds, .words = &removal_words },
    .{ .name = "guard", .run = targetGuard, .seeds = &removal_seeds, .words = &removal_words },
    .{ .name = "decoders", .run = targetDecoders, .seeds = &coded_seeds, .words = &.{ "\x1f\x8b\x08", "\x28\xb5\x2f\xfd", "\x78\x9c", "\x00\x00\xff\xff" } },
    .{ .name = "clienthello", .run = targetClientHello, .seeds = &hello_seeds, .words = &.{ "\x00\x00", "\x00\x10", "\x00\x2b", "\xfe\x0d", "\x16\x03\x01" } },
    .{ .name = "quic", .run = targetQuic, .seeds = &quic.seeds, .words = &.{ "\xc0\x00\x00\x00\x01", "\x08", "\x00\x44" } },
    .{ .name = "mint", .run = targetMint, .seeds = &host_seeds, .words = &.{ ".", "-", "_", "*", "xn--" } },
    .{ .name = "config", .run = targetConfig, .seeds = &config_seeds, .words = &.{ "\"secrets\":[", "\"places\":[\"", "header:", "\"value\":\"", "\"mode\":\"closed\"" } },
};
