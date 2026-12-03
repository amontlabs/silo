//! The fix proposed for the zstd leak of this audit: know where each zstd block ends, and
//! forward nothing past the end of the last whole block.
//!
//! zstd's streaming decoder takes a compressed block's bytes and decodes none of them until the
//! block is whole, up to 128 KiB later. The prototype's guard decides on what was decoded, so it
//! lets those bytes go: the program gets the block's literals, the value among them, before the
//! guard sees the value. Reading the frame's own headers says where blocks end: every byte up to
//! `settled` was decoded and searched once it was fed, and the bytes after it wait.
//!
//! The walker follows RFC 8878: a frame's magic number and header, then blocks of three header
//! bytes and a body, then a checksum when the header asks for one; skippable frames are stepped
//! over whole. What it cannot read is left to the decoder, which refuses it, and the reply is cut.

const std = @import("std");

pub const Walker = struct {
    state: State = .magic,
    /// Bytes still to take for the item under way.
    need: u64 = 4,
    word: [4]u8 = undefined,
    got: u8 = 0,
    checksum: bool = false,
    last: bool = false,
    /// Bytes of the stream taken so far.
    at: u64 = 0,
    /// Every byte before this offset belongs to a whole block, a header or a checksum.
    settled: u64 = 0,
    broken: bool = false,

    const State = enum { magic, descriptor, header_rest, block_header, block_body, checksum, skip_size, skip_body };

    pub fn feed(w: *Walker, bytes: []const u8) void {
        var i: usize = 0;
        while (i < bytes.len and !w.broken) {
            switch (w.state) {
                .magic, .block_header, .skip_size => {
                    // Small fixed fields, gathered byte by byte.
                    w.word[w.got] = bytes[i];
                    w.got += 1;
                    i += 1;
                    w.at += 1;
                    if (w.got < w.need) continue;
                    w.got = 0;
                    w.fieldDone();
                },
                .descriptor => {
                    const fhd = bytes[i];
                    i += 1;
                    w.at += 1;
                    const single = (fhd >> 5) & 1 == 1;
                    w.checksum = (fhd >> 2) & 1 == 1;
                    if ((fhd >> 3) & 1 == 1) {
                        w.broken = true;
                        return;
                    }
                    const dict = [_]u64{ 0, 1, 2, 4 };
                    const fcs = [_]u64{ if (single) 1 else 0, 2, 4, 8 };
                    w.need = @as(u64, if (single) 0 else 1) + dict[fhd & 3] + fcs[fhd >> 6];
                    w.state = .header_rest;
                    if (w.need == 0) w.toBlocks();
                },
                .header_rest, .block_body, .checksum, .skip_body => {
                    const n: usize = @intCast(@min(w.need, bytes.len - i));
                    i += n;
                    w.at += n;
                    w.need -= n;
                    if (w.need > 0) continue;
                    switch (w.state) {
                        .header_rest => w.toBlocks(),
                        .block_body => w.blockDone(),
                        .checksum, .skip_body => w.toMagic(),
                        // Not the states of this prong: a walker that gets here is broken.
                        .magic, .descriptor, .block_header, .skip_size => w.broken = true,
                    }
                },
            }
        }
    }

    fn fieldDone(w: *Walker) void {
        switch (w.state) {
            .magic => {
                const magic = std.mem.readInt(u32, &w.word, .little);
                if (magic == 0xFD2FB528) {
                    w.state = .descriptor;
                    w.need = 1;
                } else if (magic & 0xFFFFFFF0 == 0x184D2A50) {
                    w.state = .skip_size;
                    w.need = 4;
                } else {
                    w.broken = true;
                }
            },
            .block_header => {
                const h = @as(u32, w.word[0]) | (@as(u32, w.word[1]) << 8) | (@as(u32, w.word[2]) << 16);
                w.last = h & 1 == 1;
                const kind = (h >> 1) & 3;
                if (kind == 3) {
                    w.broken = true;
                    return;
                }
                // An RLE block's body is the one byte it repeats.
                w.need = if (kind == 1) 1 else h >> 3;
                w.state = .block_body;
                if (w.need == 0) w.blockDone();
            },
            .skip_size => {
                w.need = std.mem.readInt(u32, &w.word, .little);
                w.state = .skip_body;
                if (w.need == 0) w.toMagic();
            },
            // Not a field gathered byte by byte: a walker that gets here is broken.
            .descriptor, .header_rest, .block_body, .checksum, .skip_body => w.broken = true,
        }
    }

    /// Whether the stream stands between two frames, whole: what a stream that ended must do.
    pub fn atFrameStart(w: *const Walker) bool {
        if (w.broken or w.got != 0) return false;
        return switch (w.state) {
            .magic => true,
            else => false,
        };
    }

    fn toBlocks(w: *Walker) void {
        w.settled = w.at;
        w.state = .block_header;
        w.need = 3;
    }

    fn blockDone(w: *Walker) void {
        w.settled = w.at;
        if (!w.last) {
            w.state = .block_header;
            w.need = 3;
        } else if (w.checksum) {
            w.state = .checksum;
            w.need = 4;
        } else {
            w.toMagic();
        }
    }

    fn toMagic(w: *Walker) void {
        w.settled = w.at;
        w.state = .magic;
        w.need = 4;
    }
};

test "the walker settles at each block's end, fed one byte at a time or whole" {
    // A frame with no content size and two raw blocks of 3 and 2 bytes, then a skippable frame.
    const frame = "\x28\xb5\x2f\xfd\x00\x38" ++ "\x18\x00\x00abc" ++ "\x11\x00\x00de" ++ "\x50\x2a\x4d\x18\x02\x00\x00\x00zz";
    var whole: Walker = .{};
    whole.feed(frame);
    try std.testing.expectEqual(@as(u64, frame.len), whole.settled);
    var bytewise: Walker = .{};
    var ends: [frame.len]u64 = undefined;
    for (frame, 0..) |b, i| {
        bytewise.feed(&.{b});
        ends[i] = bytewise.settled;
    }
    try std.testing.expectEqual(@as(u64, 6), ends[8]); // inside the first block: its header only
    try std.testing.expectEqual(@as(u64, 12), ends[11]); // the first block whole
    try std.testing.expectEqual(@as(u64, frame.len), ends[frame.len - 1]);
}
