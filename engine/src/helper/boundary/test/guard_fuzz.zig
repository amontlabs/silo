//! A bounded fuzz of the guard of compressed replies against real
//! compressors, which its own `guard` target never met (it codes with `stored.zig`, whose blocks
//! hold the bytes as they are and decode as they arrive).
//!
//! Each run makes a reply: random bytes, text, repeats, and a value put in 0 to 2 times;
//! compresses it in one of the four codings, in one piece or flushed every so often as a stream of
//! events is; and passes it through the boundary's loop in pieces of the size one read gives. It
//! then checks what the program got before the cut:
//!
//! - `raw`: a run of 12 bytes of the value, as it is, in the bytes forwarded;
//! - `decoded`: a run of 12 in what a fresh decoder makes of the bytes forwarded;
//! - `live`: a reply with no value in it passes whole and is not cut.
//!
//! The test runs 300 replies from a fixed seed with `fixed`, where the
//! loop forwards a zstd reply only up to the end of its last whole block (`zstd_blocks.zig`).

const std = @import("std");
const proto = @import("../boundary.zig");
const guard = proto.guard;
const decode = proto.decode;
const match = proto.match;
const zstd_blocks = @import("../zstd_blocks.zig");

extern fn silo_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

const gpa = std.testing.allocator;

fn firstRun(bytes: []const u8, value: []const u8, w: usize) ?usize {
    var i: usize = 0;
    while (i + w <= value.len) : (i += 1) {
        if (std.mem.find(u8, bytes, value[i..][0..w])) |at| return at;
    }
    return null;
}

const Collect = struct {
    out: *std.ArrayList(u8),
    failed: bool = false,
    pub fn plain(s: *Collect, bytes: []const u8) void {
        s.out.appendSlice(gpa, bytes) catch |err| switch (err) {
            error.OutOfMemory => s.failed = true,
        };
    }
};

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

fn isZstd(coding: decode.Coding) bool {
    return switch (coding) {
        .zstd => true,
        else => false,
    };
}

const Coding = struct { kind: c_int, coding: decode.Coding, name: []const u8 };
const codings = [_]Coding{
    .{ .kind = 1, .coding = .gzip, .name = "gzip" },
    .{ .kind = 2, .coding = .deflate, .name = "deflate" },
    .{ .kind = 4, .coding = .zstd, .name = "zstd" },
    .{ .kind = 5, .coding = .br, .name = "br" },
};

const Tally = struct { runs: u64 = 0, with_value: u64 = 0, raw: u64 = 0, decoded: u64 = 0, live: u64 = 0, cut_late: u64 = 0 };

const words = [_][]const u8{ "{\"type\":\"message\",", "\"content\":[", "\"text\":\"", "data: ", "\n\n", "\"id\":\"msg_01", "\"usage\":{\"input_tokens\":12}", "lorem ipsum dolor sit amet ", "0123456789", "\\u0041", "]}" };


fn fuzz(runs: u64, seed: u64, fixed: bool) ![codings.len]Tally {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var tallies: [codings.len]Tally = @splat(.{});
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var coded_buf: std.ArrayList(u8) = .empty;
    defer coded_buf.deinit(gpa);
    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(gpa);
    var held: std.ArrayList(u8) = .empty;
    defer held.deinit(gpa);
    var readable: std.ArrayList(u8) = .empty;
    defer readable.deinit(gpa);
    const scratch = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(scratch);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_+/=.";

    var run: u64 = 0;
    while (run < runs) : (run += 1) {
        // The value.
        var value_buf: [64]u8 = undefined;
        const value = value_buf[0 .. 16 + r.uintLessThan(usize, 49)];
        for (value) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        var mask: [64]u8 = @splat('*');
        var set = match.Set.init(gpa, &.{.{ .value = value, .mask = mask[0..value.len] }}, .{ .mode = .runs }) catch continue;
        defer set.deinit(gpa);

        // The reply.
        body.clearRetainingCapacity();
        const times: usize = if (r.uintLessThan(u8, 4) == 0) 0 else 1 + r.uintLessThan(usize, 2);
        var put: usize = 0;
        const segments = 1 + r.uintLessThan(usize, 6);
        for (0..segments) |s| {
            if (put < times and (s == segments - 1 or r.boolean())) {
                try body.appendSlice(gpa, value);
                put += 1;
            }
            const len = r.uintLessThan(usize, 40_000);
            switch (r.uintLessThan(u8, 3)) {
                0 => {
                    const start = body.items.len;
                    try body.resize(gpa, start + len);
                    r.bytes(body.items[start..]);
                },
                1 => while (body.items.len < len) try body.appendSlice(gpa, words[r.uintLessThan(usize, words.len)]),
                else => if (body.items.len > 0) {
                    const from = r.uintLessThan(usize, body.items.len);
                    const n = @min(len, body.items.len - from);
                    // The copy is of the list itself: room is made first, so it does not move.
                    try body.ensureUnusedCapacity(gpa, n);
                    body.appendSliceAssumeCapacity(body.items[from..][0..n]);
                },
            }
        }
        while (put < times) : (put += 1) try body.appendSlice(gpa, value);

        const ci = r.uintLessThan(usize, codings.len);
        const coding = codings[ci];
        const flush: usize = if (r.boolean()) 0 else 64 + r.uintLessThan(usize, 20_000);
        try coded_buf.resize(gpa, body.items.len + body.items.len / 2 + 4096);
        const coded_len = silo_bench_compress(coding.kind, body.items.ptr, body.items.len, coded_buf.items.ptr, coded_buf.items.len, flush);
        if (coded_len == 0) continue;
        const coded = coded_buf.items[0..coded_len];
        const piece: usize = switch (r.uintLessThan(u8, 3)) {
            0 => 16384,
            1 => 1 + r.uintLessThan(usize, 20_000),
            else => 1 + r.uintLessThan(usize, 64),
        };

        // The boundary's loop.
        forwarded.clearRetainingCapacity();
        held.clearRetainingCapacity();
        var g = try guard.Guard.init(gpa, &set, coding.coding, 1 << 30);
        defer g.deinit(gpa);
        var sink: Null = .{};
        var walker: zstd_blocks.Walker = .{};
        var at: usize = 0;
        var cut = false;
        while (at < coded.len) {
            const n = @min(piece, coded.len - at);
            const p = coded[at..][0..n];
            at += n;
            g.content(p, &sink);
            if (fixed and isZstd(coding.coding)) walker.feed(p);
            switch (if (at == coded.len) g.finish() else g.verdict()) {
                .forward => if (fixed) {
                    const upto: usize = if (isZstd(coding.coding) and at != coded.len) @intCast(walker.settled) else at;
                    try forwarded.appendSlice(gpa, coded[forwarded.items.len..upto]);
                } else {
                    try forwarded.appendSlice(gpa, held.items);
                    held.clearRetainingCapacity();
                    try forwarded.appendSlice(gpa, p);
                },
                .hold => if (!fixed) try held.appendSlice(gpa, p),
                .cut => {
                    cut = true;
                    break;
                },
            }
        }

        const t = &tallies[ci];
        t.runs += 1;
        if (times == 0) {
            if (cut or forwarded.items.len != coded.len) {
                t.live += 1;
            }
            continue;
        }
        t.with_value += 1;
        if (!cut) t.cut_late += 1;
        if (firstRun(forwarded.items, value, 12) != null) {
            t.raw += 1;
        }
        readable.clearRetainingCapacity();
        if (decode.Decoder.init(coding.coding, 1 << 30)) |dec_| {
            var dec = dec_;
            defer dec.deinit();
            var col: Collect = .{ .out = &readable };
            // A stream cut short stops the decoder there: what came before is what the program
            // reads.
            dec.feed(forwarded.items, scratch, &col) catch |err| switch (err) {
                error.BadCoding, error.TooLarge => {},
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (col.failed) return error.OutOfMemory;
        } else |err| switch (err) {
            // Every coding here has a decoder.
            error.BadCoding, error.TooLarge, error.OutOfMemory => return err,
        }
        if (firstRun(readable.items, value, 12) != null) {
            t.decoded += 1;
        }
    }
    return tallies;
}

test "guard fuzz: the guard with zstd held to whole blocks leaks no value and cuts no clean reply" {
    const tallies = try fuzz(300, 20261201, true);
    var with_value: u64 = 0;
    for (tallies) |t| {
        with_value += t.with_value;
        try std.testing.expectEqual(@as(u64, 0), t.raw);
        try std.testing.expectEqual(@as(u64, 0), t.decoded);
        try std.testing.expectEqual(@as(u64, 0), t.live);
        try std.testing.expectEqual(@as(u64, 0), t.cut_late);
    }
    try std.testing.expect(with_value > 0);
}
