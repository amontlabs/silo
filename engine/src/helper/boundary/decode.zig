//! Decodes a content coding as its bytes arrive: gzip, deflate, zstd and brotli.
//!
//! The boundary forwards a compressed body as it came and reads a decoded copy: to search a
//! reply for a secret's value, and to read a model call. The decoders are the C libraries zlib,
//! zstd and brotli, behind one small interface (`c/codec.c`), because they take input in pieces
//! and say how far they got. What a body may decode to is limited by the caller, in bytes: a few
//! kilobytes can unpack to gigabytes, and nothing of it is kept.

const std = @import("std");

pub const Coding = enum {
    identity,
    gzip,
    deflate,
    zstd,
    br,
    /// A coding this boundary does not decode, or several codings at once.
    unknown,

    pub fn name(c: Coding) []const u8 {
        return @tagName(c);
    }

    pub fn isIdentity(c: Coding) bool {
        return switch (c) {
            .identity => true,
            else => false,
        };
    }

    pub fn same(a: Coding, b: Coding) bool {
        return std.mem.eql(u8, @tagName(a), @tagName(b));
    }
};

/// The coding a `Content-Encoding` header names. Absent or `identity` is no coding.
pub fn codingOf(value: ?[]const u8) Coding {
    const raw = value orelse return .identity;
    const v = std.mem.trim(u8, raw, " \t");
    if (v.len == 0) return .identity;
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(v, "identity")) return .identity;
    if (eq(v, "gzip") or eq(v, "x-gzip")) return .gzip;
    if (eq(v, "deflate")) return .deflate;
    if (eq(v, "zstd")) return .zstd;
    if (eq(v, "br")) return .br;
    return .unknown;
}

const silo_dec = opaque {};
extern fn silo_dec_new(kind: c_int) ?*silo_dec;
extern fn silo_dec_free(d: ?*silo_dec) void;
extern fn silo_dec_step(d: *silo_dec, in: [*]const u8, in_len: usize, in_used: *usize, out: [*]u8, out_cap: usize, out_made: *usize) c_int;
extern fn silo_dec_at_end(d: *silo_dec) c_int;
extern fn silo_codec_versions() [*:0]const u8;

pub fn versions() []const u8 {
    return std.mem.span(silo_codec_versions());
}

pub const Kind = enum(c_int) { gzip = 1, zlib = 2, raw_deflate = 3, zstd = 4, brotli = 5 };

pub const Error = error{
    /// The bytes are not what the coding says.
    BadCoding,
    OutOfMemory,
    /// The body decodes to more than the limit.
    TooLarge,
};

pub const Decoder = struct {
    d: ?*silo_dec = null,
    coding: Coding,
    /// `deflate` is zlib's format by the standard, and bare deflate from some servers: the first
    /// byte tells.
    sniffed: bool = false,
    decoded: u64 = 0,
    limit: u64,

    pub fn init(coding: Coding, limit: u64) Error!Decoder {
        var self: Decoder = .{ .coding = coding, .limit = limit, .sniffed = switch (coding) {
            .deflate => false,
            else => true,
        } };
        switch (coding) {
            .gzip => try self.open(.gzip),
            .zstd => try self.open(.zstd),
            .br => try self.open(.brotli),
            // Opened on the first byte, which tells zlib's format from bare deflate.
            .deflate => {},
            .identity, .unknown => return error.BadCoding,
        }
        return self;
    }

    /// A raw deflate stream, as the messages of a WebSocket carry.
    pub fn initRaw(limit: u64) Error!Decoder {
        var self: Decoder = .{ .coding = .deflate, .limit = limit, .sniffed = true };
        try self.open(.raw_deflate);
        return self;
    }

    fn open(self: *Decoder, kind: Kind) Error!void {
        self.d = silo_dec_new(@backingInt(kind)) orelse return error.OutOfMemory;
    }

    pub fn deinit(self: *Decoder) void {
        silo_dec_free(self.d);
        self.d = null;
    }

    /// Decodes `in`, and hands each piece of what it decodes to `sink.plain(bytes)`. `scratch`
    /// is where the pieces are decoded to.
    pub fn feed(self: *Decoder, in: []const u8, scratch: []u8, sink: anytype) Error!void {
        var input = in;
        if (!self.sniffed) {
            if (input.len == 0) return;
            self.sniffed = true;
            // A zlib header: compression method 8 in the low four bits. Its second byte makes the
            // pair a multiple of 31, which is checked by zlib itself.
            try self.open(if (input[0] & 0x0f == 8 and input[0] >> 4 <= 7) .zlib else .raw_deflate);
        }
        const d = self.d orelse return error.BadCoding;
        while (true) {
            var used: usize = 0;
            var made: usize = 0;
            const rc = silo_dec_step(d, input.ptr, input.len, &used, scratch.ptr, scratch.len, &made);
            if (rc == -2) return error.OutOfMemory;
            if (rc < 0) return error.BadCoding;
            input = input[used..];
            if (made > 0) {
                self.decoded += made;
                if (self.decoded > self.limit) return error.TooLarge;
                sink.plain(scratch[0..made]);
            }
            // Done when the input is used up and the output did not fill: a full output may
            // mean more is waiting inside the decoder.
            if (rc == 1) return;
            if (input.len == 0 and made < scratch.len) return;
            if (used == 0 and made == 0) return;
        }
    }

    /// Whether the bytes so far end where the coded stream ends.
    pub fn atEnd(self: *const Decoder) bool {
        const d = self.d orelse return false;
        return silo_dec_at_end(d) != 0;
    }
};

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

/// Decodes `coded` in pieces of random sizes and returns what comes out.
fn decodeAll(coding: Coding, coded: []const u8, rnd: std.Random, limit: u64, out: *std.ArrayList(u8)) Error!bool {
    var dec = try Decoder.init(coding, limit);
    defer dec.deinit();
    var c: Collect = .{};
    defer c.out.deinit(testing.allocator);
    var scratch: [777]u8 = undefined;
    var at: usize = 0;
    while (at < coded.len) {
        const n = @min(coded.len - at, 1 + rnd.uintLessThan(usize, 50));
        try dec.feed(coded[at..][0..n], &scratch, &c);
        at += n;
    }
    if (c.failed) return error.OutOfMemory;
    out.clearRetainingCapacity();
    try out.appendSlice(testing.allocator, c.out.items);
    return dec.atEnd();
}

// "hello hello hello hello hello hello\n" as Python's gzip module writes it.
const plain = "hello hello hello hello hello hello\n";
const gz = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xcb\x48\xcd\xc9\xc9\x57\xc8\xc0\x47\x72\x01\x00\xf3\xa0\x5d\xc7\x24\x00\x00\x00";

test "the names of the codings" {
    try testing.expectEqual(Coding.identity, codingOf(null));
    try testing.expectEqual(Coding.identity, codingOf(" identity "));
    try testing.expectEqual(Coding.gzip, codingOf("GZIP"));
    try testing.expectEqual(Coding.br, codingOf("br"));
    try testing.expectEqual(Coding.zstd, codingOf("zstd"));
    try testing.expectEqual(Coding.deflate, codingOf("deflate"));
    try testing.expectEqual(Coding.unknown, codingOf("gzip, br"));
    try testing.expectEqual(Coding.unknown, codingOf("compress"));
}

test "gzip in pieces, two members in a row, a cut stream and a limit" {
    var prng = std.Random.DefaultPrng.init(91);
    const rnd = prng.random();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (0..50) |_| {
        try testing.expect(try decodeAll(.gzip, gz, rnd, 1 << 20, &out));
        try testing.expectEqualStrings(plain, out.items);
        // Two members one after the other decode to both.
        try testing.expect(try decodeAll(.gzip, gz ++ gz, rnd, 1 << 20, &out));
        try testing.expectEqualStrings(plain ++ plain, out.items);
        // Cut before its end, the stream is not at its end.
        try testing.expect(!try decodeAll(.gzip, gz[0 .. gz.len - 5], rnd, 1 << 20, &out));
    }
    try testing.expectError(error.TooLarge, decodeAll(.gzip, gz, rnd, 10, &out));
    try testing.expectError(error.BadCoding, decodeAll(.gzip, "not gzip at all", rnd, 1 << 20, &out));
    try testing.expectError(error.BadCoding, decodeAll(.gzip, gz ++ "trailing", rnd, 1 << 20, &out));
}
