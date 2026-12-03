//! The record's file format, version 1 (`record-file-format`, `formats-carry-versions`).
//!
//! A scope's record is a run of segments `000001.silorec`, `000002.silorec`, ... Each starts with
//! a header of 128 bytes:
//!
//! ```
//!   0  magic "SILOREC\0"        8  format u16 = 1        10  compression u8 = 0   11  reserved [5]
//!  16  computer u64            24  segment u32           28  reserved [4]
//!  32  first_seq u64           40  prev [32]             72  reserved [24]
//!  96  SHA-256 of bytes 0..96
//! ```
//!
//! then frames: a length u32, the CRC-32C of the line u32, and one line of canonical JSON with no
//! newline. Every line names its format (`"v":1`), its number in the scope (`seq`, from 1) and the
//! SHA-256 of the line before it (`prev`, 64 zero digits for the first). Integers are
//! little-endian. A reader states the versions it reads and refuses any other.

const std = @import("std");

const api = @import("engine").api;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const magic = "SILOREC\x00".*;
pub const header_size = 128;
pub const format_version: u16 = 1;
pub const formats_read = [_]u16{1};
/// Lines a reader of this build understands: version 2 adds a source inside the computer,
/// `"source":{"inside":...}`, and is otherwise version 1.
pub const line_versions_read = [_]u16{ 1, 2 };
pub const compression_none: u8 = 0;
pub const frame_header_size = 8;
/// The longest line. Longer content is stored by reference.
pub const line_size_max = 1 << 20;

pub const Header = struct {
    computer: u64,
    segment: u32,
    first_seq: u64,
    prev: [32]u8,
};

pub const HeaderError = error{ Damaged, VersionUnsupported };

pub fn encodeHeader(h: Header, out: *[header_size]u8) void {
    @memset(out, 0);
    out[0..8].* = magic;
    std.mem.writeInt(u16, out[8..10], format_version, .little);
    out[10] = compression_none;
    std.mem.writeInt(u64, out[16..24], h.computer, .little);
    std.mem.writeInt(u32, out[24..28], h.segment, .little);
    std.mem.writeInt(u64, out[32..40], h.first_seq, .little);
    out[40..72].* = h.prev;
    Sha256.hash(out[0..96], out[96..128], .{});
}

pub fn decodeHeader(bytes: *const [header_size]u8) HeaderError!Header {
    var sum: [32]u8 = undefined;
    Sha256.hash(bytes[0..96], &sum, .{});
    if (!std.mem.eql(u8, &sum, bytes[96..128])) return error.Damaged;
    if (!std.mem.eql(u8, bytes[0..8], &magic)) return error.Damaged;
    const format = std.mem.readInt(u16, bytes[8..10], .little);
    if (std.mem.indexOfScalar(u16, &formats_read, format) == null) return error.VersionUnsupported;
    if (bytes[10] != compression_none) return error.VersionUnsupported;
    for (bytes[11..16]) |b| if (b != 0) return error.Damaged;
    for (bytes[28..32]) |b| if (b != 0) return error.Damaged;
    for (bytes[72..96]) |b| if (b != 0) return error.Damaged;
    return .{
        .computer = std.mem.readInt(u64, bytes[16..24], .little),
        .segment = std.mem.readInt(u32, bytes[24..28], .little),
        .first_seq = std.mem.readInt(u64, bytes[32..40], .little),
        .prev = bytes[40..72].*,
    };
}

pub fn segmentName(buf: *[32]u8, segment: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>6}.silorec", .{segment}) catch |err| switch (err) {
        error.NoSpaceLeft => buf[0..0],
    };
}

/// The number of a segment's file name, or null for any other name.
pub fn segmentNumber(name: []const u8) ?u32 {
    if (!std.mem.endsWith(u8, name, ".silorec")) return null;
    const digits = name[0 .. name.len - ".silorec".len];
    if (digits.len != 6) return null;
    const n = std.fmt.parseInt(u32, digits, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return null,
    };
    if (n == 0) return null;
    return n;
}

pub fn encodeFrameHeader(line: []const u8, out: *[frame_header_size]u8) void {
    std.mem.writeInt(u32, out[0..4], @intCast(line.len), .little);
    std.mem.writeInt(u32, out[4..8], api.crc32c(line), .little);
}

pub fn lineHash(line: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(line, &out, .{});
    return out;
}

pub fn hexOf(hash: *const [32]u8) [64]u8 {
    return std.fmt.bytesToHex(hash.*, .lower);
}

/// The fields every line carries, as a reader checks them.
/// Where a line comes from, as it says: an event of the engine in one history, or something
/// outside the engine.
pub const LineSource = struct {
    engine_event: ?u64 = null,
    history: ?[]const u8 = null,
    outside: ?[]const u8 = null,
    inside: ?[]const u8 = null,
};

pub const LineHead = struct {
    v: u16,
    seq: u64,
    prev: []const u8,
    time: []const u8,
    computer: []const u8,
    source: LineSource = .{},
    is: []const u8,
    kind: []const u8,
};

pub const LineError = error{ Damaged, VersionUnsupported, OutOfMemory };

/// Reads the fields every line carries. The caller frees the result with `arena`.
pub fn parseLineHead(arena: std.mem.Allocator, line: []const u8) LineError!LineHead {
    // Parse the full head in one pass on the common path; on any error (including OutOfMemory
    // while materializing an escaped string), check the version with a stack scratch allocator
    // first so an unsupported version always reports `VersionUnsupported`.
    if (std.json.parseFromSliceLeaky(LineHead, arena, line, .{ .ignore_unknown_fields = true })) |head| {
        if (std.mem.indexOfScalar(u16, &line_versions_read, head.v) == null) return error.VersionUnsupported;
        return head;
    } else |err| {
        const Loose = struct { v: ?u16 = null };
        var scratch: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        const loose_alloc = switch (err) {
            error.OutOfMemory => fba.allocator(),
            else => arena,
        };
        if (std.json.parseFromSliceLeaky(Loose, loose_alloc, line, .{ .ignore_unknown_fields = true })) |loose| {
            const v = loose.v orelse return error.Damaged;
            if (std.mem.indexOfScalar(u16, &line_versions_read, v) == null) return error.VersionUnsupported;
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Damaged,
            };
        } else |loose_err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => switch (loose_err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Damaged,
                },
            };
        }
    }
}

/// Walks the frames of one segment held in memory.
pub const Frames = struct {
    bytes: []const u8,
    pos: usize = header_size,

    pub const Next = union(enum) {
        line: struct { offset: usize, bytes: []const u8 },
        end,
        /// A frame that stops before its end, or one of length zero: what a stop in the middle
        /// of a write leaves. No line is empty, so a length of zero is bytes never written: the
        /// zeros a file holds when its length reached the disk and its bytes did not.
        torn: usize,
        /// A whole frame whose checksum does not match.
        damaged: usize,
    };

    pub fn next(self: *Frames) Next {
        if (self.pos == self.bytes.len) return .end;
        // A segment shorter than its header is cut short at its start: there is no frame to read.
        if (self.pos > self.bytes.len) return .{ .torn = 0 };
        const at = self.pos;
        if (self.bytes.len - at < frame_header_size) return .{ .torn = at };
        const len = std.mem.readInt(u32, self.bytes[at..][0..4], .little);
        const crc = std.mem.readInt(u32, self.bytes[at + 4 ..][0..4], .little);
        if (len == 0) return .{ .torn = at };
        if (len > line_size_max) return .{ .damaged = at };
        if (self.bytes.len - at - frame_header_size < len) return .{ .torn = at };
        const line = self.bytes[at + frame_header_size ..][0..len];
        if (api.crc32c(line) != crc) return .{ .damaged = at };
        self.pos = at + frame_header_size + len;
        return .{ .line = .{ .offset = at, .bytes = line } };
    }
};

test "a header round-trips and refuses a newer format" {
    var h: [header_size]u8 = undefined;
    encodeHeader(.{ .computer = 3, .segment = 1, .first_seq = 1, .prev = @splat(0) }, &h);
    const back = try decodeHeader(&h);
    try std.testing.expectEqual(@as(u64, 3), back.computer);
    var newer = h;
    std.mem.writeInt(u16, newer[8..10], 2, .little);
    Sha256.hash(newer[0..96], newer[96..128], .{});
    try std.testing.expectError(error.VersionUnsupported, decodeHeader(&newer));
    var damaged = h;
    damaged[20] ^= 1;
    try std.testing.expectError(error.Damaged, decodeHeader(&damaged));
    try std.testing.expectEqual(@as(?u32, 12), segmentNumber("000012.silorec"));
    try std.testing.expectEqual(@as(?u32, null), segmentNumber("head"));
}

test "a frame of length zero is torn, never an empty line" {
    var bytes: [header_size + 16]u8 = @splat(0);
    encodeHeader(.{ .computer = 1, .segment = 1, .first_seq = 1, .prev = @splat(0) }, bytes[0..header_size]);
    // CRC-32C of no bytes is 0: eight zero bytes would otherwise be a whole frame.
    try std.testing.expectEqual(@as(u32, 0), api.crc32c(""));
    var frames: Frames = .{ .bytes = &bytes };
    try std.testing.expectEqual(Frames.Next{ .torn = header_size }, frames.next());
}

test "a segment shorter than its header is torn at its start, never read past its end" {
    const bytes: [header_size - 1]u8 = @splat(0);
    for (0..bytes.len + 1) |len| {
        var frames: Frames = .{ .bytes = bytes[0..len] };
        try std.testing.expectEqual(Frames.Next{ .torn = 0 }, frames.next());
    }
}

test "parseLineHead reads v1 and v2 in one pass and still distinguishes newer versions from damage" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok1 = try parseLineHead(arena, "{\"v\":1,\"seq\":7,\"prev\":\"00\",\"time\":\"2026-01-01T00:00:00Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"gap\",\"extra\":123}");
    try std.testing.expectEqual(@as(u16, 1), ok1.v);
    try std.testing.expectEqual(@as(u64, 7), ok1.seq);
    const ok2 = try parseLineHead(arena, "{\"v\":2,\"seq\":8,\"prev\":\"00\",\"time\":\"2026-01-01T00:00:00Z\",\"computer\":\"c1\",\"source\":{\"inside\":\"probe\"},\"is\":\"report\",\"kind\":\"gap\"}");
    try std.testing.expectEqual(@as(u16, 2), ok2.v);
    try std.testing.expectError(error.VersionUnsupported, parseLineHead(arena, "{\"v\":3,\"different_shape\":true}"));
    try std.testing.expectError(error.VersionUnsupported, parseLineHead(arena, "{\"v\":3,\"seq\":7,\"prev\":\"00\",\"time\":\"2026-01-01T00:00:00Z\",\"computer\":\"c1\",\"source\":{},\"is\":\"fact\",\"kind\":\"gap\"}"));
    try std.testing.expectError(error.Damaged, parseLineHead(arena, "{\"v\":1,\"seq\":7}"));
    try std.testing.expectError(error.Damaged, parseLineHead(arena, "{\"seq\":7}"));
    try std.testing.expectError(error.Damaged, parseLineHead(arena, "{not json"));
    // Even under an OOM allocator when a string needs unescaping, an unsupported version still
    // reports VersionUnsupported before OutOfMemory, while a supported version reports OutOfMemory.
    try std.testing.expectError(error.VersionUnsupported, parseLineHead(std.testing.failing_allocator, "{\"v\":3,\"prev\":\"\\u0030\"}"));
    try std.testing.expectError(error.OutOfMemory, parseLineHead(std.testing.failing_allocator, "{\"v\":1,\"prev\":\"\\u0030\"}"));
}
