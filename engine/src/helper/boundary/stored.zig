//! Writes bytes in a content coding without compressing them: gzip, deflate, zstd and brotli
//! each have a way to carry bytes as they are.
//!
//! When the boundary removes a value from a compressed reply it holds whole, the reply's content
//! changes, so its compressed bytes have to be written again. Written this way they are valid in
//! the coding the reply's headers name, and no compressor is needed. The reply grows to its
//! plain size plus a few bytes, on the rare replies that held a value.

const std = @import("std");
const decode = @import("decode.zig");

pub const Error = error{ OutOfMemory, CodingNotWritten };

/// `plain` in `coding`, uncompressed. The caller frees the result.
pub fn encode(gpa: std.mem.Allocator, coding: decode.Coding, plain: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    switch (coding) {
        .gzip => {
            try out.appendSlice(gpa, &.{ 0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xff });
            try deflateStored(gpa, &out, plain);
            var tail: [8]u8 = undefined;
            std.mem.writeInt(u32, tail[0..4], std.hash.Crc32.hash(plain), .little);
            std.mem.writeInt(u32, tail[4..8], @truncate(plain.len), .little);
            try out.appendSlice(gpa, &tail);
        },
        .deflate => {
            try out.appendSlice(gpa, &.{ 0x78, 0x01 });
            try deflateStored(gpa, &out, plain);
            var tail: [4]u8 = undefined;
            std.mem.writeInt(u32, &tail, std.hash.Adler32.hash(plain), .big);
            try out.appendSlice(gpa, &tail);
        },
        .zstd => {
            // The frame's magic number, a header with no content size, and a window of 128 KiB,
            // the size of the largest block.
            try out.appendSlice(gpa, &.{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x38 });
            const block_max = 128 * 1024;
            var at: usize = 0;
            while (true) {
                const n = @min(plain.len - at, block_max);
                const last = at + n == plain.len;
                // Three bytes: the last-block bit, the type (0, raw), and the size.
                const head: u32 = (@as(u32, @intCast(n)) << 3) | @intFromBool(last);
                try out.appendSlice(gpa, &.{ @truncate(head), @truncate(head >> 8), @truncate(head >> 16) });
                try out.appendSlice(gpa, plain[at..][0..n]);
                at += n;
                if (last) break;
            }
        },
        .br => {
            // Bits are written from each byte's low end. The stream starts with one 0 bit, a
            // window of 64 KiB. Each uncompressed block is: not last (0), a length of 4 nibbles
            // (00), the length minus one (16 bits), uncompressed (1), then zero bits up to the
            // next byte, then the bytes. The stream ends with a last, empty block (1, 1).
            const block_max = 65536;
            var at: usize = 0;
            var first = true;
            while (at < plain.len) {
                const n = @min(plain.len - at, block_max);
                var bits: u32 = 0;
                var count: u5 = 0;
                if (first) count = 1;
                // ISLAST = 0 and MNIBBLES = 0 are three zero bits.
                count += 3;
                bits |= @as(u32, @intCast(n - 1)) << count;
                count += 16;
                bits |= @as(u32, 1) << count;
                try out.appendSlice(gpa, &.{ @truncate(bits), @truncate(bits >> 8), @truncate(bits >> 16) });
                try out.appendSlice(gpa, plain[at..][0..n]);
                at += n;
                first = false;
            }
            // ISLAST and ISLASTEMPTY, after the window's bit when nothing came before.
            try out.append(gpa, if (first) 0x06 else 0x03);
        },
        .identity, .unknown => return error.CodingNotWritten,
    }
    return out.toOwnedSlice(gpa);
}

fn deflateStored(gpa: std.mem.Allocator, out: *std.ArrayList(u8), plain: []const u8) error{OutOfMemory}!void {
    const block_max = 65535;
    var at: usize = 0;
    while (true) {
        const n = @min(plain.len - at, block_max);
        const last = at + n == plain.len;
        var head: [5]u8 = undefined;
        head[0] = @intFromBool(last);
        std.mem.writeInt(u16, head[1..3], @intCast(n), .little);
        std.mem.writeInt(u16, head[3..5], ~@as(u16, @intCast(n)), .little);
        try out.appendSlice(gpa, &head);
        try out.appendSlice(gpa, plain[at..][0..n]);
        at += n;
        if (last) break;
    }
}

const testing = std.testing;

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,
    pub fn plain(c: *Collect, bytes: []const u8) void {
        c.out.appendSlice(testing.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
};

test "what is written in each coding decodes to the same bytes, with the real decoders" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(101);
    const rnd = prng.random();
    const sizes = [_]usize{ 0, 1, 35, 65535, 65536, 65537, 131072, 131073, 300_000 };
    const scratch = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(scratch);
    for (sizes) |size| {
        const plain = try gpa.alloc(u8, size);
        defer gpa.free(plain);
        rnd.bytes(plain);
        inline for (.{ decode.Coding.gzip, decode.Coding.deflate, decode.Coding.zstd, decode.Coding.br }) |coding| {
            const coded = try encode(gpa, coding, plain);
            defer gpa.free(coded);
            var dec = try decode.Decoder.init(coding, 1 << 30);
            defer dec.deinit();
            var c: Collect = .{};
            defer c.out.deinit(gpa);
            var at: usize = 0;
            while (at < coded.len) {
                const n = @min(coded.len - at, 1 + rnd.uintLessThan(usize, 40_000));
                try dec.feed(coded[at..][0..n], scratch, &c);
                at += n;
            }
            try testing.expect(dec.atEnd());
            try testing.expectEqualSlices(u8, plain, c.out.items);
        }
    }
}
