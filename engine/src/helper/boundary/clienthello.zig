//! Reads the first message of a TLS connection, the ClientHello, before any TLS library sees it
//! (`ending-the-encrypted-connection`, `network-modes`).
//!
//! The boundary decides what to do with a connection from what the program says first: the
//! server name, which is the host; the protocols it offers after the handshake (ALPN); the TLS
//! versions it takes; and whether it carries an encrypted name (ECH). The bytes are only looked
//! at here. The same bytes then go to the TLS library, or on to the host unread.
//!
//! A ClientHello that does not fit in the first record is refused, so that this reader and the
//! library after it cannot be given two different messages.

const std = @import("std");

pub const record_max = 16384;

pub const Error = error{
    /// Not a TLS handshake record: plain HTTP, or anything else.
    NotTls,
    /// A TLS handshake record whose first message is not a ClientHello.
    NotAClientHello,
    /// The ClientHello goes past the first record.
    SplitAcrossRecords,
    /// The message contradicts itself: a length that goes past its container, or bytes left over.
    Malformed,
};

pub const alpn_max = 8;

pub const Hello = struct {
    /// The server name, as the program wrote it. Null when there is none.
    server_name: ?[]const u8 = null,
    /// Whether the name is an address written as digits and dots, which no name is.
    name_is_address: bool = false,
    alpn: [alpn_max][]const u8 = undefined,
    alpn_len: usize = 0,
    /// Whether the program offers TLS 1.3, and TLS 1.2.
    offers_tls13: bool = false,
    offers_tls12: bool = false,
    /// Whether the message carries the encrypted-name extension. Chrome and Firefox send one
    /// with random content on every connection, so its presence does not say a name is hidden.
    has_ech: bool = false,
    /// How many bytes the first record takes, header included.
    record_len: usize = 0,

    pub fn offers(h: *const Hello, protocol: []const u8) bool {
        for (h.alpn[0..h.alpn_len]) |p| {
            if (std.mem.eql(u8, p, protocol)) return true;
        }
        return false;
    }
};

/// How many bytes the first record takes, once its 5-byte header is there. Null when fewer than
/// 5 bytes are given.
pub fn recordLength(bytes: []const u8) Error!?usize {
    if (bytes.len < 5) {
        // What is there must already look like a handshake record.
        if (bytes.len >= 1 and bytes[0] != 22) return error.NotTls;
        if (bytes.len >= 2 and bytes[1] != 3) return error.NotTls;
        return null;
    }
    if (bytes[0] != 22 or bytes[1] != 3 or bytes[2] > 4) return error.NotTls;
    const len = std.mem.readInt(u16, bytes[3..5], .big);
    if (len == 0 or len > record_max) return error.NotTls;
    return 5 + @as(usize, len);
}

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(c: *Cursor, n: usize) Error![]const u8 {
        if (n > c.bytes.len - c.at) return error.Malformed;
        const out = c.bytes[c.at..][0..n];
        c.at += n;
        return out;
    }
    fn int(c: *Cursor, comptime T: type) Error!T {
        const b = try c.take(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], .big);
    }
    /// A vector with a length of `T` before it.
    fn vector(c: *Cursor, comptime T: type) Error!Cursor {
        const n = try c.int(T);
        return .{ .bytes = try c.take(n) };
    }
    fn done(c: *const Cursor) bool {
        return c.at == c.bytes.len;
    }
};

/// Reads the ClientHello in `bytes`, which holds the whole first record.
pub fn parse(bytes: []const u8) Error!Hello {
    const record_len = (try recordLength(bytes)) orelse return error.Malformed;
    if (bytes.len < record_len) return error.Malformed;
    var hello = try parseMessage(bytes[5..record_len]);
    hello.record_len = record_len;
    return hello;
}

/// Reads a ClientHello as a handshake message, with no record around it: `message` holds the
/// message and nothing after it. QUIC carries it this way.
pub fn parseMessage(message: []const u8) Error!Hello {
    var record: Cursor = .{ .bytes = message };
    if (try record.int(u8) != 1) return error.NotAClientHello;
    const len_bytes = try record.take(3);
    const body_len = (@as(usize, len_bytes[0]) << 16) | (@as(usize, len_bytes[1]) << 8) | len_bytes[2];
    if (body_len > record.bytes.len - record.at) return error.SplitAcrossRecords;
    // Nothing but the ClientHello is there.
    if (body_len != record.bytes.len - record.at) return error.Malformed;
    var body: Cursor = .{ .bytes = try record.take(body_len) };

    var hello: Hello = .{};
    const legacy_version = try body.int(u16);
    _ = try body.take(32);
    _ = try body.vector(u8);
    const suites = try body.vector(u16);
    if (suites.bytes.len == 0 or suites.bytes.len % 2 != 0) return error.Malformed;
    const compression = try body.vector(u8);
    if (compression.bytes.len == 0) return error.Malformed;
    hello.offers_tls12 = legacy_version >= 0x0303;
    if (body.done()) return hello;

    var extensions = try body.vector(u16);
    if (!body.done()) return error.Malformed;
    var seen_name = false;
    while (!extensions.done()) {
        const kind = try extensions.int(u16);
        var ext = try extensions.vector(u16);
        switch (kind) {
            // server_name
            0 => {
                if (seen_name) return error.Malformed;
                seen_name = true;
                var list = try ext.vector(u16);
                if (!ext.done()) return error.Malformed;
                while (!list.done()) {
                    const name_type = try list.int(u8);
                    const name = try list.vector(u16);
                    if (name_type != 0) continue;
                    // One host name at most.
                    if (hello.server_name != null) return error.Malformed;
                    if (name.bytes.len == 0) return error.Malformed;
                    hello.server_name = name.bytes;
                    hello.name_is_address = looksLikeAddress(name.bytes);
                }
            },
            // application_layer_protocol_negotiation
            16 => {
                var list = try ext.vector(u16);
                if (!ext.done()) return error.Malformed;
                while (!list.done()) {
                    const p = try list.vector(u8);
                    if (p.bytes.len == 0) return error.Malformed;
                    if (hello.alpn_len < alpn_max) {
                        hello.alpn[hello.alpn_len] = p.bytes;
                        hello.alpn_len += 1;
                    }
                }
            },
            // supported_versions
            43 => {
                var list = try ext.vector(u8);
                if (!ext.done()) return error.Malformed;
                hello.offers_tls12 = false;
                while (!list.done()) {
                    switch (try list.int(u16)) {
                        0x0304 => hello.offers_tls13 = true,
                        0x0303 => hello.offers_tls12 = true,
                        else => {},
                    }
                }
            },
            // encrypted_client_hello
            0xfe0d => hello.has_ech = true,
            else => {},
        }
    }
    return hello;
}

/// Digits and dots only, or a colon: an IPv4 or IPv6 address, not a name.
fn looksLikeAddress(name: []const u8) bool {
    var digits_and_dots = true;
    for (name) |c| {
        if (c == ':') return true;
        if (!((c >= '0' and c <= '9') or c == '.')) digits_and_dots = false;
    }
    return digits_and_dots;
}

/// A TLS alert record, to refuse a connection before any handshake: the program's TLS client
/// reports it as the failure of its connection.
pub fn alert(description: u8) [7]u8 {
    return .{ 21, 3, 3, 0, 2, 2, description };
}

pub const alert_handshake_failure = 40;
pub const alert_access_denied = 49;
pub const alert_protocol_version = 70;
pub const alert_internal_error = 80;
pub const alert_unrecognized_name = 112;

const testing = std.testing;

/// Builds a ClientHello record, for tests and for the fuzzer's seeds.
pub fn build(gpa: std.mem.Allocator, out: *std.ArrayList(u8), options: struct {
    server_name: ?[]const u8 = "api.anthropic.com",
    alpn: []const []const u8 = &.{ "h2", "http/1.1" },
    tls13: bool = true,
    ech: bool = false,
    padding: usize = 0,
}) !void {
    var ext: std.ArrayList(u8) = .empty;
    defer ext.deinit(gpa);
    const w = struct {
        fn int16(list: *std.ArrayList(u8), a: std.mem.Allocator, v: usize) !void {
            try list.appendSlice(a, &.{ @intCast(v >> 8), @truncate(v) });
        }
    };
    if (options.server_name) |name| {
        try w.int16(&ext, gpa, 0);
        try w.int16(&ext, gpa, name.len + 5);
        try w.int16(&ext, gpa, name.len + 3);
        try ext.append(gpa, 0);
        try w.int16(&ext, gpa, name.len);
        try ext.appendSlice(gpa, name);
    }
    if (options.alpn.len > 0) {
        var total: usize = 0;
        for (options.alpn) |p| total += 1 + p.len;
        try w.int16(&ext, gpa, 16);
        try w.int16(&ext, gpa, total + 2);
        try w.int16(&ext, gpa, total);
        for (options.alpn) |p| {
            try ext.append(gpa, @intCast(p.len));
            try ext.appendSlice(gpa, p);
        }
    }
    if (options.tls13) {
        try w.int16(&ext, gpa, 43);
        try w.int16(&ext, gpa, 5);
        try ext.appendSlice(gpa, &.{ 4, 0x03, 0x04, 0x03, 0x03 });
    }
    if (options.ech) {
        try w.int16(&ext, gpa, 0xfe0d);
        try w.int16(&ext, gpa, 10);
        try ext.appendSlice(gpa, &.{ 0, 0, 1, 0, 1, 0x42, 0, 0, 0, 0 });
    }
    if (options.padding > 0) {
        try w.int16(&ext, gpa, 21);
        try w.int16(&ext, gpa, options.padding);
        try ext.appendNTimes(gpa, 0, options.padding);
    }
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, &.{ 0x03, 0x03 });
    try body.appendNTimes(gpa, 0xaa, 32);
    try body.append(gpa, 0);
    try body.appendSlice(gpa, &.{ 0x00, 0x04, 0x13, 0x01, 0x13, 0x02 });
    try body.appendSlice(gpa, &.{ 0x01, 0x00 });
    try w.int16(&body, gpa, ext.items.len);
    try body.appendSlice(gpa, ext.items);

    try out.appendSlice(gpa, &.{ 22, 3, 1 });
    try w.int16(out, gpa, body.items.len + 4);
    try out.append(gpa, 1);
    try out.appendSlice(gpa, &.{ @intCast(body.items.len >> 16), @intCast((body.items.len >> 8) & 0xff), @truncate(body.items.len) });
    try out.appendSlice(gpa, body.items);
}

test "the name, the protocols, the versions and the encrypted-name extension are read" {
    const gpa = testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try build(gpa, &bytes, .{});
    var h = try parse(bytes.items);
    try testing.expectEqualStrings("api.anthropic.com", h.server_name.?);
    try testing.expect(!h.name_is_address);
    try testing.expect(h.offers("h2") and h.offers("http/1.1") and !h.offers("h3"));
    try testing.expect(h.offers_tls13 and h.offers_tls12);
    try testing.expect(!h.has_ech);
    try testing.expectEqual(bytes.items.len, h.record_len);
    try testing.expectEqual(@as(?usize, bytes.items.len), try recordLength(bytes.items));
    try testing.expectEqual(@as(?usize, null), try recordLength(bytes.items[0..4]));

    bytes.clearRetainingCapacity();
    try build(gpa, &bytes, .{ .server_name = null, .alpn = &.{}, .tls13 = false, .ech = true });
    h = try parse(bytes.items);
    try testing.expectEqual(@as(?[]const u8, null), h.server_name);
    try testing.expect(h.has_ech and !h.offers_tls13 and h.offers_tls12);

    for ([_][]const u8{ "192.168.1.10", "::1", "2001:db8::1" }) |address| {
        bytes.clearRetainingCapacity();
        try build(gpa, &bytes, .{ .server_name = address });
        h = try parse(bytes.items);
        try testing.expect(h.name_is_address);
    }
}

test "what is not a ClientHello in one record is refused by name" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotTls, recordLength("GET / HTTP/1.1\r\n"));
    try testing.expectError(error.NotTls, recordLength("\x16\x02"));
    try testing.expectError(error.NotTls, recordLength("\x16\x03\x01\x00\x00"));
    try testing.expectError(error.NotTls, recordLength("\x16\x03\x01\x40\x01"));
    try testing.expectError(error.NotTls, recordLength("\x17\x03\x03\x00\x10"));
    // A ServerHello where a ClientHello is expected.
    try testing.expectError(error.NotAClientHello, parse("\x16\x03\x03\x00\x04\x02\x00\x00\x00"));

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try build(gpa, &bytes, .{});
    // The message says it is longer than the record that holds it.
    var split = try gpa.dupe(u8, bytes.items);
    defer gpa.free(split);
    split[8] += 1;
    try testing.expectError(error.SplitAcrossRecords, parse(split));
    // Every way to cut the record short, or to change one length byte, is refused or read:
    // never a crash.
    for (0..bytes.items.len) |cut| {
        _ = parse(bytes.items[0..cut]) catch {};
    }
    for (0..bytes.items.len) |i| {
        const copy = try gpa.dupe(u8, bytes.items);
        defer gpa.free(copy);
        copy[i] +%= 1;
        _ = parse(copy) catch {};
        copy[i] = 0xff;
        _ = parse(copy) catch {};
    }
}
