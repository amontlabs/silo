//! A bounded fuzz of the boundary's loop for a compressed reply
//! (`guard.Relay`, as `relayReply` runs it) against the real compressors of the four codings it
//! reads, and against what a host can do to their framing.
//!
//! Each run makes a reply as Track 5's `guard-fuzz` does (random bytes, text, repeats, a value
//! put in 0 to 2 times, in `runs` or `whole`), and then, at random:
//!
//! - writes the value escaped (percent, JSON `\/`, `\u00XX`) instead of as it is;
//! - puts the value where a decoder steps over it: a zstd skippable frame, a gzip file name;
//! - cuts the coded stream short anywhere.
//!
//! It passes the reply through the loop in pieces of the size one read gives, and checks:
//!
//! - `raw`: a run of 12 bytes of the value, as it is, in the bytes forwarded;
//! - `decoded`: a run of 12 in what a fresh decoder makes of them, read as a reader reads them
//!   (escapes undone);
//! - `live`: a whole reply with no value passes whole and is not cut;
//! - `not cut`: a whole reply with a value is cut.
//!
//! The test runs 300 replies from a fixed seed, and every check must hold on each.

const std = @import("std");
const proto = @import("../boundary.zig");
const guard = proto.guard;
const decode = proto.decode;
const match = proto.match;
const unescape = proto.unescape;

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

const View = struct {
    out: *std.ArrayList(u8),
    failed: bool = false,
    pub fn view(v: *View, b: u8, _: u64, _: u64, _: bool) void {
        v.out.append(gpa, b) catch |err| switch (err) {
            error.OutOfMemory => v.failed = true,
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

const Tally = struct {
    runs: u64 = 0,
    with_value: u64 = 0,
    escaped: u64 = 0,
    skipped: u64 = 0,
    truncated: u64 = 0,
    raw: u64 = 0,
    decoded: u64 = 0,
    live: u64 = 0,
    cut_late: u64 = 0,
};

const words = [_][]const u8{ "{\"type\":\"message\",", "\"content\":[", "\"text\":\"", "data: ", "\n\n", "\"id\":\"msg_01", "\"usage\":{\"input_tokens\":12}", "lorem ipsum dolor sit amet ", "0123456789", "\\u0041", "%2F", "&amp;", "]}" };


/// The value as a writer that escapes some of its bytes writes it.
fn escape(out: *std.ArrayList(u8), value: []const u8, how: u8) !void {
    for (value) |b| {
        const plain = std.ascii.isAlphanumeric(b);
        switch (how) {
            0 => if (plain or b == '-' or b == '.' or b == '_') try out.append(gpa, b) else try out.print(gpa, "%{X:0>2}", .{b}),
            1 => if (b == '/') try out.appendSlice(gpa, "\\/") else try out.append(gpa, b),
            else => if (plain) try out.append(gpa, b) else try out.print(gpa, "\\u{x:0>4}", .{b}),
        }
    }
}

fn fuzz(runs: u64, seed: u64) ![codings.len]Tally {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var tallies: [codings.len]Tally = @splat(.{});
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var coded_buf: std.ArrayList(u8) = .empty;
    defer coded_buf.deinit(gpa);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(gpa);
    var readable: std.ArrayList(u8) = .empty;
    defer readable.deinit(gpa);
    var viewed: std.ArrayList(u8) = .empty;
    defer viewed.deinit(gpa);
    const scratch = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(scratch);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_+/=.";

    var run: u64 = 0;
    while (run < runs) : (run += 1) {
        var value_buf: [64]u8 = undefined;
        const value = value_buf[0 .. 16 + r.uintLessThan(usize, 49)];
        for (value) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const mode: match.Mode = if (r.boolean()) .runs else .whole;
        var mask: [64]u8 = @splat('*');
        var set = match.Set.init(gpa, &.{.{ .value = value, .mask = mask[0..value.len] }}, .{ .mode = mode }) catch continue;
        defer set.deinit(gpa);

        const ci = r.uintLessThan(usize, codings.len);
        const coding = codings[ci];
        // What a host does to the reply: 0 nothing, 1 the value escaped, 2 the value where a
        // decoder steps over it (zstd and gzip), 3 the stream cut short.
        const twist: u8 = switch (r.uintLessThan(u8, 8)) {
            0 => 1,
            1 => switch (coding.coding) {
                .zstd, .gzip => 2,
                else => 0,
            },
            2 => 3,
            else => 0,
        };
        body.clearRetainingCapacity();
        const times: usize = if (twist == 2) 1 else if (r.uintLessThan(u8, 4) == 0) 0 else 1 + r.uintLessThan(usize, 2);
        var put: usize = 0;
        const segments = 1 + r.uintLessThan(usize, 6);
        const how = r.uintLessThan(u8, 3);
        for (0..segments) |s| {
            if (twist != 2 and put < times and (s == segments - 1 or r.boolean())) {
                if (twist == 1) try escape(&body, value, how) else try body.appendSlice(gpa, value);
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
        if (twist != 2) {
            while (put < times) : (put += 1) {
                if (twist == 1) try escape(&body, value, how) else try body.appendSlice(gpa, value);
            }
        }

        const flush: usize = if (r.boolean()) 0 else 64 + r.uintLessThan(usize, 20_000);
        try coded_buf.resize(gpa, body.items.len + body.items.len / 2 + 4096);
        const coded_len = silo_bench_compress(coding.kind, body.items.ptr, body.items.len, coded_buf.items.ptr, coded_buf.items.len, flush);
        if (coded_len == 0) continue;
        wire.clearRetainingCapacity();
        if (twist == 2 and isZstd(coding.coding)) {
            var head: [8]u8 = undefined;
            std.mem.writeInt(u32, head[0..4], 0x184D2A50 | @as(u32, r.uintLessThan(u8, 16)), .little);
            std.mem.writeInt(u32, head[4..8], @intCast(value.len), .little);
            try wire.appendSlice(gpa, &head);
            try wire.appendSlice(gpa, value);
            try wire.appendSlice(gpa, coded_buf.items[0..coded_len]);
        } else if (twist == 2) {
            const g = coded_buf.items[0..coded_len];
            try wire.appendSlice(gpa, g[0..10]);
            wire.items[3] |= if (r.boolean()) 0x08 else 0x10;
            try wire.appendSlice(gpa, value);
            try wire.append(gpa, 0);
            try wire.appendSlice(gpa, g[10..]);
        } else {
            try wire.appendSlice(gpa, coded_buf.items[0..coded_len]);
        }
        if (twist == 3 and wire.items.len > 1) wire.shrinkRetainingCapacity(1 + r.uintLessThan(usize, wire.items.len - 1));
        const coded = wire.items;
        const piece: usize = switch (r.uintLessThan(u8, 3)) {
            0 => 16384,
            1 => 1 + r.uintLessThan(usize, 20_000),
            else => 1 + r.uintLessThan(usize, 64),
        };

        // The boundary's loop.
        forwarded.clearRetainingCapacity();
        var relay = try guard.Relay.init(gpa, &set, coding.coding, 1 << 30, 1 << 20);
        defer relay.deinit(gpa);
        var sink: Null = .{};
        var at: usize = 0;
        var cut = false;
        while (at < coded.len) {
            const n = @min(piece, coded.len - at);
            try relay.take(gpa, coded[at..][0..n], true, &sink);
            at += n;
            switch (relay.decide(at == coded.len)) {
                .send => |k| {
                    try forwarded.appendSlice(gpa, relay.heldBytes()[0..k]);
                    relay.sent(k);
                },
                .cut, .held_too_much => {
                    cut = true;
                    break;
                },
            }
        }

        const t = &tallies[ci];
        t.runs += 1;
        switch (twist) {
            1 => t.escaped += 1,
            2 => t.skipped += 1,
            3 => t.truncated += 1,
            else => {},
        }
        if (times == 0) {
            if (twist != 3 and (cut or forwarded.items.len != coded.len)) {
                t.live += 1;
            }
            continue;
        }
        t.with_value += 1;
        if (!cut and twist != 3) {
            t.cut_late += 1;
        }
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
        viewed.clearRetainingCapacity();
        var un: unescape.Unescaper = .{ .opts = .{} };
        var v: View = .{ .out = &viewed };
        un.feed(readable.items, &v);
        un.finish(&v);
        if (v.failed) return error.OutOfMemory;
        if (firstRun(readable.items, value, 12) != null or firstRun(viewed.items, value, 12) != null) {
            t.decoded += 1;
        }
    }
    return tallies;
}

test "relay fuzz: a compressed reply through the boundary's loop leaks no value and cuts no clean reply" {
    const tallies = try fuzz(300, 20261202);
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
