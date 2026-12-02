//! Watches a compressed reply for secret values as it passes (`secret-values`).
//!
//! The reply's bytes go on as the host sent them. The guard decodes a copy and searches it. A
//! compressed stream cannot be changed in the middle, so a value found in it is not replaced:
//! the reply is cut before the bytes that would give the value, and the record says so. To be
//! able to cut in time, the bytes of a piece are held while what they decode to ends with what
//! could be the start of a value. When the next piece shows it is not one, they go on.
//!
//! A reply that cannot be searched is cut too: a coding that does not decode, or one that
//! unpacks past the limit.

const std = @import("std");
const decode = @import("decode.zig");
const redact = @import("redact.zig");
const zstd_blocks = @import("zstd_blocks.zig");
const escaped = @import("escaped.zig");

pub const Verdict = enum {
    /// Everything given so far may be forwarded.
    forward,
    /// What was given since the last `forward` must wait for more.
    hold,
    /// The reply must end here. Nothing given since the last `forward` is sent.
    cut,
};

pub const Cut = enum { none, value_found, not_decodable, too_large };

pub const Guard = struct {
    dec: decode.Decoder,
    det: redact.Detector,
    /// The same search over the bytes as they came, before decoding. A coding carries bytes its
    /// decoder steps over (a gzip name, comment or extra field, a zstd skippable frame, brotli
    /// metadata) and bytes it stores as they are (a zstd raw block or raw literals). A program
    /// reads them all; none of them reaches `det`.
    raw: redact.Detector,
    /// The decoded copy as a reader decodes it again: percent, JSON and HTML escapes, and lines
    /// an event stream cut (`escaped.zig`).
    esc: escaped.Detector,
    /// The view of a second reader, which reads an escape again inside the first's view: a URL
    /// in JSON, JSON in JSON or in a URL.
    esc2: escaped.Detector,
    /// The decoded copy as a reader of hex reads it: a value echoed in hex, in either case.
    hex: escaped.Detector,
    /// The same, its pairs read one digit later.
    hex_odd: escaped.Detector,
    scratch: []u8,
    cut: Cut = .none,

    pub const scratch_len = 64 * 1024;

    pub fn init(gpa: std.mem.Allocator, set: *const redact.Set, coding: decode.Coding, limit: u64) (decode.Error || error{OutOfMemory})!Guard {
        var dec = try decode.Decoder.init(coding, limit);
        errdefer dec.deinit();
        var det = try redact.Detector.init(gpa, set);
        errdefer det.deinit(gpa);
        var raw = try redact.Detector.init(gpa, set);
        errdefer raw.deinit(gpa);
        var esc = try escaped.Detector.init(gpa, set, .{});
        errdefer esc.deinit(gpa);
        var esc2 = try escaped.Detector.init(gpa, set, .{ .nest = true });
        errdefer esc2.deinit(gpa);
        var hex = try escaped.Detector.init(gpa, set, .{ .hex = true });
        errdefer hex.deinit(gpa);
        var hex_odd = try escaped.Detector.init(gpa, set, .{ .hex = true, .hex_odd = true });
        errdefer hex_odd.deinit(gpa);
        const scratch = try gpa.alloc(u8, scratch_len);
        return .{ .dec = dec, .det = det, .raw = raw, .esc = esc, .esc2 = esc2, .hex = hex, .hex_odd = hex_odd, .scratch = scratch };
    }

    pub fn deinit(g: *Guard, gpa: std.mem.Allocator) void {
        // The decoded copy may hold a value.
        std.crypto.secureZero(u8, g.scratch);
        gpa.free(g.scratch);
        g.raw.deinit(gpa);
        g.esc.deinit(gpa);
        g.esc2.deinit(gpa);
        g.hex.deinit(gpa);
        g.hex_odd.deinit(gpa);
        g.det.deinit(gpa);
        g.dec.deinit();
        g.* = undefined;
    }

    /// Takes the next bytes of the reply's content, as the host sent them. What they decode to
    /// goes to `sink.plain(bytes)`, for whoever reads the reply's content.
    /// Whether the reply is cut, for whatever reason.
    pub fn isCut(g: *const Guard) bool {
        return switch (g.cut) {
            .none => false,
            else => true,
        };
    }

    pub fn content(g: *Guard, bytes: []const u8, sink: anytype) void {
        if (g.isCut()) return;
        var tee: Tee(@TypeOf(sink)) = .{ .det = &g.det, .esc = &g.esc, .esc2 = &g.esc2, .hex = &g.hex, .hex_odd = &g.hex_odd, .sink = sink };
        g.dec.feed(bytes, g.scratch, &tee) catch |err| {
            g.cut = switch (err) {
                error.TooLarge => .too_large,
                error.BadCoding, error.OutOfMemory => .not_decodable,
            };
            return;
        };
        g.raw.feed(bytes);
        if (g.det.found.count() > 0 or g.esc.foundAny() or g.esc2.foundAny() or g.hex.foundAny() or g.hex_odd.foundAny() or g.raw.found.count() > 0) g.cut = .value_found;
    }

    fn Tee(comptime Sink: type) type {
        return struct {
            det: *redact.Detector,
            esc: *escaped.Detector,
            esc2: *escaped.Detector,
            hex: *escaped.Detector,
            hex_odd: *escaped.Detector,
            sink: Sink,
            pub fn plain(t: *@This(), bytes: []const u8) void {
                t.det.feed(bytes);
                t.esc.feed(bytes);
                t.esc2.feed(bytes);
                t.hex.feed(bytes);
                t.hex_odd.feed(bytes);
                t.sink.plain(bytes);
            }
        };
    }

    pub fn verdict(g: *const Guard) Verdict {
        if (g.isCut()) return .cut;
        return if (g.det.pending() or g.raw.pending() or g.esc.pending() or g.esc2.pending() or g.hex.pending() or g.hex_odd.pending()) .hold else .forward;
    }

    /// The reply's content ended. What was held goes on, unless the reply is cut. A coded stream
    /// that stops before its end is cut: its last bytes were taken by the decoder and never
    /// decoded, so they were never searched (a zstd block cut short gives nothing, and its
    /// literals may hold a value as it is).
    pub fn finish(g: *Guard) Verdict {
        if (!g.isCut()) {
            g.esc.finish();
            g.esc2.finish();
            g.hex.finish();
            g.hex_odd.finish();
            if (g.esc.foundAny() or g.esc2.foundAny() or g.hex.foundAny() or g.hex_odd.foundAny()) g.cut = .value_found;
        }
        if (!g.isCut() and !g.dec.atEnd()) g.cut = .not_decodable;
        return if (g.isCut()) .cut else .forward;
    }
};

/// The boundary's loop for a compressed reply that streams: the bytes of the body as they came,
/// framing and content, held until what they decode to was searched, and forwarded up to where
/// the guard and the coding's own framing allow.
pub const Relay = struct {
    g: Guard,
    /// zstd decodes a compressed block only once all of it came: the content after the end of
    /// the last whole block waits.
    walker: ?zstd_blocks.Walker,
    /// The wire bytes not forwarded yet, framing and content, in order.
    held: std.ArrayList(u8) = .empty,
    /// Where each held run of content starts, in the wire and in the content.
    marks: std.ArrayList(Mark) = .empty,
    /// Wire offset of `held[0]`, and how much content was taken in all.
    wire_base: u64 = 0,
    content_total: u64 = 0,
    held_max: usize,

    const Mark = struct { wire_at: u64, content_at: u64, len: u64 };

    pub const Decision = union(enum) {
        /// The first `n` held bytes may go now.
        send: usize,
        cut: Cut,
        held_too_much,
    };

    pub fn init(gpa: std.mem.Allocator, set: *const redact.Set, coding: decode.Coding, limit: u64, held_max: usize) (decode.Error || error{OutOfMemory})!Relay {
        return .{ .g = try Guard.init(gpa, set, coding, limit), .walker = switch (coding) {
            .zstd => .{},
            else => null,
        }, .held_max = held_max };
    }

    pub fn deinit(r: *Relay, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, r.held.items);
        r.held.deinit(gpa);
        r.marks.deinit(gpa);
        r.g.deinit(gpa);
    }

    /// Takes the next bytes of the body as the host sent them. Content goes to the guard, and
    /// what it decodes to to `sink.plain`.
    pub fn take(r: *Relay, gpa: std.mem.Allocator, bytes: []const u8, is_content: bool, sink: anytype) error{OutOfMemory}!void {
        if (bytes.len == 0) return;
        if (is_content) {
            r.g.content(bytes, sink);
            if (r.walker) |*w| w.feed(bytes);
            const wire_at = r.wire_base + r.held.items.len;
            const last: ?*Mark = if (r.marks.items.len > 0) &r.marks.items[r.marks.items.len - 1] else null;
            const joins = if (last) |m| m.wire_at + m.len == wire_at else false;
            if (last) |m| {
                if (joins) m.len += bytes.len;
            }
            if (!joins) try r.marks.append(gpa, .{ .wire_at = wire_at, .content_at = r.content_total, .len = bytes.len });
            r.content_total += bytes.len;
        }
        try r.held.appendSlice(gpa, bytes);
    }

    /// What may go now. `body_done`: the body ended, and nothing more comes.
    pub fn decide(r: *Relay, body_done: bool) Decision {
        const v = if (body_done) r.g.finish() else r.g.verdict();
        switch (v) {
            .cut => return .{ .cut = r.g.cut },
            .hold => return if (r.held.items.len > r.held_max) .held_too_much else .{ .send = 0 },
            .forward => {},
        }
        var upto = r.content_total;
        if (r.walker) |w| {
            if (body_done) {
                // The decoder said the stream ended; the frame's own framing must say the same.
                if (!w.atFrameStart()) {
                    r.g.cut = .not_decodable;
                    return .{ .cut = .not_decodable };
                }
            } else {
                upto = @min(upto, w.settled);
            }
        }
        // The wire up to the first content byte past `upto`: framing after the last content that
        // may go goes with it.
        var wire_end = r.wire_base + r.held.items.len;
        for (r.marks.items) |m| {
            if (m.content_at + m.len <= upto) continue;
            wire_end = if (upto <= m.content_at) m.wire_at else m.wire_at + (upto - m.content_at);
            break;
        }
        const n: usize = @intCast(wire_end - r.wire_base);
        if (n == 0 and r.held.items.len > r.held_max) return .held_too_much;
        return .{ .send = n };
    }

    /// The first `n` held bytes were forwarded.
    pub fn sent(r: *Relay, n: usize) void {
        if (n == 0) return;
        std.crypto.secureZero(u8, r.held.items[0..n]);
        r.held.replaceRangeAssumeCapacity(0, n, &.{});
        r.wire_base += n;
        var drop: usize = 0;
        for (r.marks.items) |*m| {
            if (m.wire_at + m.len <= r.wire_base) {
                drop += 1;
                continue;
            }
            if (m.wire_at < r.wire_base) {
                const k = r.wire_base - m.wire_at;
                m.wire_at += k;
                m.content_at += k;
                m.len -= k;
            }
            break;
        }
        if (drop > 0) r.marks.replaceRangeAssumeCapacity(0, drop, &.{});
    }

    pub fn heldBytes(r: *const Relay) []const u8 {
        return r.held.items;
    }
};

const testing = std.testing;
const stored = @import("stored.zig");
const match = @import("match.zig");

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

/// Sends `coded` through a guard in pieces. Returns how many of its bytes were forwarded, and
/// whether the reply was cut.
fn through(set: *const redact.Set, coding: decode.Coding, coded: []const u8, rnd: std.Random, max_piece: usize) !struct { forwarded: usize, cut: Cut } {
    var g = try Guard.init(testing.allocator, set, coding, 1 << 30);
    defer g.deinit(testing.allocator);
    var sink: Null = .{};
    var forwarded: usize = 0;
    var at: usize = 0;
    while (at < coded.len) {
        const n = @min(coded.len - at, 1 + rnd.uintLessThan(usize, max_piece));
        g.content(coded[at..][0..n], &sink);
        at += n;
        switch (g.verdict()) {
            .forward => forwarded = at,
            .hold => {},
            .cut => return .{ .forwarded = forwarded, .cut = g.cut },
        }
    }
    switch (g.finish()) {
        .forward => forwarded = coded.len,
        .hold, .cut => {},
    }
    return .{ .forwarded = forwarded, .cut = g.cut };
}

test "a reply with no value passes whole; one with a value is cut before the value's bytes" {
    const gpa = testing.allocator;
    const value = "sk-ant-" ++ "api03-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP";
    const mask_: [value.len]u8 = @splat('*');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var prng = std.Random.DefaultPrng.init(111);
    const rnd = prng.random();
    const clean = "{\"ok\":true,\"items\":[1,2,3],\"note\":\"nothing to see\"}\n";
    const before = "{\"account\":{\"id\":7,\"key\":\"";
    const dirty = before ++ value ++ "\"}}\n";
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try redact.Set.init(gpa, &secrets, .{ .mode = mode });
        defer set.deinit(gpa);
        inline for (.{ decode.Coding.gzip, decode.Coding.deflate, decode.Coding.zstd, decode.Coding.br }) |coding| {
            const clean_coded = try stored.encode(gpa, coding, clean);
            defer gpa.free(clean_coded);
            const dirty_coded = try stored.encode(gpa, coding, dirty);
            defer gpa.free(dirty_coded);
            // Stored codings keep the bytes as they are, so where the value starts is known.
            const value_at = std.mem.find(u8, dirty_coded, value).?;
            for (0..200) |_| {
                const ok = try through(&set, coding, clean_coded, rnd, 20);
                try testing.expectEqual(Cut.none, ok.cut);
                try testing.expectEqual(clean_coded.len, ok.forwarded);

                const bad = try through(&set, coding, dirty_coded, rnd, 20);
                try testing.expectEqual(Cut.value_found, bad.cut);
                // Nothing of the value went out: not even its first byte.
                try testing.expect(bad.forwarded <= value_at);
            }
        }
    }
}

test "a reply that is not what its coding says, or unpacks past the limit, is cut" {
    const gpa = testing.allocator;
    const value = "0123456789abcdefghijklmnopqrstuv";
    const mask_: [value.len]u8 = @splat('*');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try redact.Set.init(gpa, &secrets, .{});
    defer set.deinit(gpa);
    var sink: Null = .{};

    var g = try Guard.init(gpa, &set, .gzip, 1 << 20);
    g.content("this is not gzip", &sink);
    try testing.expectEqual(Verdict.cut, g.verdict());
    try testing.expectEqual(Cut.not_decodable, g.cut);
    g.deinit(gpa);

    const big = try gpa.alloc(u8, 200_000);
    defer gpa.free(big);
    @memset(big, 'a');
    const coded = try stored.encode(gpa, .zstd, big);
    defer gpa.free(coded);
    g = try Guard.init(gpa, &set, .zstd, 100_000);
    g.content(coded, &sink);
    try testing.expectEqual(Cut.too_large, g.cut);
    g.deinit(gpa);
}
