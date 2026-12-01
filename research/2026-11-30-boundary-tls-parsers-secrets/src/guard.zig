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
    scratch: []u8,
    cut: Cut = .none,

    pub const scratch_len = 64 * 1024;

    pub fn init(gpa: std.mem.Allocator, set: *const redact.Set, coding: decode.Coding, limit: u64) (decode.Error || error{OutOfMemory})!Guard {
        var dec = try decode.Decoder.init(coding, limit);
        errdefer dec.deinit();
        var det = try redact.Detector.init(gpa, set);
        errdefer det.deinit(gpa);
        const scratch = try gpa.alloc(u8, scratch_len);
        return .{ .dec = dec, .det = det, .scratch = scratch };
    }

    pub fn deinit(g: *Guard, gpa: std.mem.Allocator) void {
        // The decoded copy may hold a value.
        std.crypto.secureZero(u8, g.scratch);
        gpa.free(g.scratch);
        g.det.deinit(gpa);
        g.dec.deinit();
        g.* = undefined;
    }

    /// Takes the next bytes of the reply's content, as the host sent them. What they decode to
    /// goes to `sink.plain(bytes)`, for whoever reads the reply's content.
    pub fn content(g: *Guard, bytes: []const u8, sink: anytype) void {
        if (g.cut != .none) return;
        var tee: Tee(@TypeOf(sink)) = .{ .det = &g.det, .sink = sink };
        g.dec.feed(bytes, g.scratch, &tee) catch |err| {
            g.cut = switch (err) {
                error.TooLarge => .too_large,
                error.BadCoding, error.OutOfMemory => .not_decodable,
            };
            return;
        };
        if (g.det.found.count() > 0) g.cut = .value_found;
    }

    fn Tee(comptime Sink: type) type {
        return struct {
            det: *redact.Detector,
            sink: Sink,
            pub fn plain(t: *@This(), bytes: []const u8) void {
                t.det.feed(bytes);
                t.sink.plain(bytes);
            }
        };
    }

    pub fn verdict(g: *const Guard) Verdict {
        if (g.cut != .none) return .cut;
        return if (g.det.pending()) .hold else .forward;
    }

    /// The reply's content ended. What was held goes on, unless the reply is cut.
    pub fn finish(g: *const Guard) Verdict {
        return if (g.cut != .none) .cut else .forward;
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
    if (g.finish() == .forward) forwarded = coded.len;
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
