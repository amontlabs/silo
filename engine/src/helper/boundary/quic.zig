//! Tells whether a UDP datagram starts a QUIC connection, and reads the host it names
//! (`ending-the-encrypted-connection`: "a connection to it over a transport the boundary does not
//! end, such as HTTP/3 over UDP, is refused").
//!
//! HTTP/3 runs over QUIC, which the boundary does not end. A QUIC connection starts with an
//! Initial packet, whose content is encrypted with a key anyone can derive from the packet
//! itself. Inside is the same ClientHello TLS sends, with the same server name. So the boundary
//! can refuse the packet and still record which host the program was reaching. The program then
//! falls back to TCP, which the boundary ends.
//!
//! Versions 1 (RFC 9001) and 2 (RFC 9369) are read. A ClientHello that does not fit in the first
//! packet gives no name: the packet is refused all the same, by its form.

const std = @import("std");
const clienthello = @import("clienthello.zig");

const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const Aes128 = std.crypto.core.aes.Aes128;
const Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;

pub const datagram_max = 1500;

pub const Seen = union(enum) {
    /// Not a QUIC packet that opens or sets up a connection.
    not_quic,
    /// A QUIC packet with a long header that is not an Initial of a known version: a later
    /// packet of a handshake, a version this reader does not know, or a version negotiation.
    long_header: u32,
    initial: Initial,
};

pub const Initial = struct {
    version: u32,
    /// The host the ClientHello names, when it fits in this packet and names one.
    server_name: ?[]const u8,
    /// Whether the packet's content was decrypted. A packet that is not, is still an Initial by
    /// its header.
    opened: bool,
};

const Version = struct {
    number: u32,
    salt: [20]u8,
    key_label: []const u8,
    iv_label: []const u8,
    hp_label: []const u8,
    /// The two bits of the first byte that say "Initial".
    initial_type: u2,
};

const versions = [_]Version{
    .{
        .number = 0x00000001,
        .salt = .{ 0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17, 0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a },
        .key_label = "quic key",
        .iv_label = "quic iv",
        .hp_label = "quic hp",
        .initial_type = 0,
    },
    .{
        .number = 0x6b3343cf,
        .salt = .{ 0x0d, 0xed, 0xe3, 0xde, 0xf7, 0x00, 0xa6, 0xdb, 0x81, 0x93, 0x81, 0xbe, 0x6e, 0x26, 0x9d, 0xcb, 0xf9, 0xbd, 0x2e, 0xd9 },
        .key_label = "quicv2 key",
        .iv_label = "quicv2 iv",
        .hp_label = "quicv2 hp",
        .initial_type = 1,
    },
};

/// HKDF-Expand-Label of TLS 1.3, with an empty context.
fn expandLabel(out: []u8, secret: [32]u8, label: []const u8) void {
    var info: [64]u8 = undefined;
    std.mem.writeInt(u16, info[0..2], @intCast(out.len), .big);
    info[2] = @intCast(6 + label.len);
    @memcpy(info[3..9], "tls13 ");
    @memcpy(info[9..][0..label.len], label);
    info[9 + label.len] = 0;
    Hkdf.expand(out, info[0 .. 10 + label.len], secret);
}

pub const Keys = struct { key: [16]u8, iv: [12]u8, hp: [16]u8 };

/// The keys of a client's Initial packets, from the connection id the client chose.
pub fn clientKeys(version: Version, dcid: []const u8) Keys {
    const initial = Hkdf.extract(&version.salt, dcid);
    var client: [32]u8 = undefined;
    expandLabel(&client, initial, "client in");
    var keys: Keys = undefined;
    expandLabel(&keys.key, client, version.key_label);
    expandLabel(&keys.iv, client, version.iv_label);
    expandLabel(&keys.hp, client, version.hp_label);
    return keys;
}

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(c: *Cursor, n: usize) ?[]const u8 {
        if (n > c.bytes.len - c.at) return null;
        const out = c.bytes[c.at..][0..n];
        c.at += n;
        return out;
    }
    /// A variable-length integer: the first two bits say how many bytes it takes.
    fn varint(c: *Cursor) ?u64 {
        const first = (c.take(1) orelse return null)[0];
        const len = @as(usize, 1) << @intCast(first >> 6);
        var v: u64 = first & 0x3f;
        const rest = c.take(len - 1) orelse return null;
        for (rest) |b| v = (v << 8) | b;
        return v;
    }
};

/// Reads one datagram. `scratch` is where a packet's content is decrypted, and the name
/// returned lies in it.
pub fn classify(datagram: []const u8, scratch: *[datagram_max]u8) Seen {
    if (datagram.len < 7 or datagram.len > datagram_max) return .not_quic;
    // A long header: the first bit set. The second is set in every version in use.
    if (datagram[0] & 0x80 == 0) return .not_quic;
    const version_number = std.mem.readInt(u32, datagram[1..5], .big);
    const version = for (versions) |v| {
        if (v.number == version_number) break v;
    } else return .{ .long_header = version_number };
    if ((datagram[0] >> 4) & 3 != version.initial_type) return .{ .long_header = version_number };

    var c: Cursor = .{ .bytes = datagram, .at = 5 };
    const closed: Seen = .{ .initial = .{ .version = version_number, .server_name = null, .opened = false } };
    const dcid_len = (c.take(1) orelse return closed)[0];
    if (dcid_len > 20) return closed;
    const dcid = c.take(dcid_len) orelse return closed;
    const scid_len = (c.take(1) orelse return closed)[0];
    if (scid_len > 20) return closed;
    _ = c.take(scid_len) orelse return closed;
    const token_len = c.varint() orelse return closed;
    _ = c.take(std.math.cast(usize, token_len) orelse return closed) orelse return closed;
    const length = std.math.cast(usize, c.varint() orelse return closed) orelse return closed;
    const pn_offset = c.at;
    // The packet number, up to 4 bytes, then the sample of 16 that masks the header.
    if (length < 20 or length > datagram.len - pn_offset) return closed;

    const keys = clientKeys(version, dcid);
    const aes = Aes128.initEnc(keys.hp);
    var mask: [16]u8 = undefined;
    aes.encrypt(&mask, datagram[pn_offset + 4 ..][0..16]);
    const first = datagram[0] ^ (mask[0] & 0x0f);
    const pn_len: usize = (first & 3) + 1;
    var header: [64 + 4]u8 = undefined;
    if (pn_offset + pn_len > header.len) return closed;
    @memcpy(header[0..pn_offset], datagram[0..pn_offset]);
    header[0] = first;
    var nonce = keys.iv;
    for (0..pn_len) |i| {
        const b = datagram[pn_offset + i] ^ mask[1 + i];
        header[pn_offset + i] = b;
        nonce[12 - pn_len + i] ^= b;
    }
    const sealed = datagram[pn_offset + pn_len .. pn_offset + length];
    if (sealed.len < 16) return closed;
    const plain = scratch[0 .. sealed.len - 16];
    Gcm.decrypt(plain, sealed[0 .. sealed.len - 16], sealed[sealed.len - 16 ..][0..16].*, header[0 .. pn_offset + pn_len], nonce, keys.key) catch return closed;

    return .{ .initial = .{ .version = version_number, .server_name = nameIn(plain, scratch), .opened = true } };
}

const Piece = struct { offset: usize, data: []const u8 };

/// The server name of the ClientHello carried by the CRYPTO frames of `payload`, when the whole
/// message is there. The frames may come in any order.
fn nameIn(payload: []u8, scratch: *[datagram_max]u8) ?[]const u8 {
    var pieces: [16]Piece = undefined;
    var n: usize = 0;
    var c: Cursor = .{ .bytes = payload };
    while (c.at < payload.len) {
        const kind = c.varint() orelse return null;
        switch (kind) {
            // PADDING and PING have no content.
            0x00, 0x01 => {},
            // ACK: the largest acknowledged, the delay, the count of ranges, the first range,
            // then the ranges, and three counts more when it reports ECN.
            0x02, 0x03 => {
                _ = c.varint() orelse return null;
                _ = c.varint() orelse return null;
                const ranges = c.varint() orelse return null;
                _ = c.varint() orelse return null;
                var i: u64 = 0;
                while (i < ranges) : (i += 1) {
                    _ = c.varint() orelse return null;
                    _ = c.varint() orelse return null;
                }
                if (kind == 0x03) {
                    for (0..3) |_| _ = c.varint() orelse return null;
                }
            },
            // CRYPTO: where its bytes go in the handshake's stream, and the bytes.
            0x06 => {
                const offset = std.math.cast(usize, c.varint() orelse return null) orelse return null;
                const len = std.math.cast(usize, c.varint() orelse return null) orelse return null;
                const data = c.take(len) orelse return null;
                if (n == pieces.len) return null;
                pieces[n] = .{ .offset = offset, .data = data };
                n += 1;
            },
            // Anything else has no place in a client's first packet.
            else => return null,
        }
    }
    // The message, put together from its start. `payload` is in `scratch`; the message is built
    // in a buffer of its own and copied back.
    var message: [datagram_max]u8 = undefined;
    var have: usize = 0;
    var progress = true;
    while (progress) {
        progress = false;
        for (pieces[0..n]) |p| {
            if (p.offset <= have and p.offset + p.data.len > have) {
                const from = have - p.offset;
                const take = p.data.len - from;
                if (have + take > message.len) return null;
                @memcpy(message[have..][0..take], p.data[from..]);
                have += take;
                progress = true;
            }
        }
    }
    if (have < 4) return null;
    const body_len = (@as(usize, message[1]) << 16) | (@as(usize, message[2]) << 8) | message[3];
    if (4 + body_len > have) return null;
    const hello = clienthello.parseMessage(message[0 .. 4 + body_len]) catch return null;
    const name = hello.server_name orelse return null;
    if (name.len == 0 or name.len > 255) return null;
    @memcpy(scratch[0..name.len], name);
    return scratch[0..name.len];
}

/// Builds a client's Initial packet around a ClientHello, as a QUIC client does: for tests, and
/// for the fuzzer's seeds.
pub fn buildInitial(version: Version, dcid: []const u8, hello: []const u8, split: bool, out: *[datagram_max]u8) []u8 {
    // The frames: the ClientHello in one CRYPTO frame, or in two sent out of order, then padding.
    var payload: [1200]u8 = @splat(0);
    var at: usize = 0;
    const put = struct {
        fn frame(buf: []u8, pos: *usize, offset: usize, data: []const u8) void {
            buf[pos.*] = 0x06;
            buf[pos.* + 1] = 0x40 | @as(u8, @intCast(offset >> 8));
            buf[pos.* + 2] = @truncate(offset);
            buf[pos.* + 3] = 0x40 | @as(u8, @intCast(data.len >> 8));
            buf[pos.* + 4] = @truncate(data.len);
            @memcpy(buf[pos.* + 5 ..][0..data.len], data);
            pos.* += 5 + data.len;
        }
    };
    if (split) {
        const half = hello.len / 2;
        put.frame(&payload, &at, half, hello[half..]);
        at += 3;
        put.frame(&payload, &at, 0, hello[0..half]);
    } else {
        put.frame(&payload, &at, 0, hello);
    }
    const plain = payload[0..1162];

    var n: usize = 0;
    out[0] = 0xc0 | (@as(u8, version.initial_type) << 4) | 0x03;
    std.mem.writeInt(u32, out[1..5], version.number, .big);
    out[5] = @intCast(dcid.len);
    @memcpy(out[6..][0..dcid.len], dcid);
    n = 6 + dcid.len;
    out[n] = 0;
    out[n + 1] = 0;
    n += 2;
    // The length of the packet number and what follows, in two bytes.
    const length = 4 + plain.len + 16;
    out[n] = 0x40 | @as(u8, @intCast(length >> 8));
    out[n + 1] = @truncate(length);
    n += 2;
    const pn_offset = n;
    @memcpy(out[n..][0..4], &[_]u8{ 0, 0, 0, 2 });
    n += 4;

    const keys = clientKeys(version, dcid);
    var nonce = keys.iv;
    nonce[11] ^= 2;
    var tag: [16]u8 = undefined;
    Gcm.encrypt(out[n..][0..plain.len], &tag, plain, out[0..n], nonce, keys.key);
    @memcpy(out[n + plain.len ..][0..16], &tag);
    const total = n + plain.len + 16;
    const aes = Aes128.initEnc(keys.hp);
    var mask: [16]u8 = undefined;
    aes.encrypt(&mask, out[pn_offset + 4 ..][0..16]);
    out[0] ^= mask[0] & 0x0f;
    for (0..4) |i| out[pn_offset + i] ^= mask[1 + i];
    return out[0..total];
}

/// The first bytes of a packet of each kind, for the fuzzer.
pub const seeds = [_][]const u8{
    "\xc3\x00\x00\x00\x01\x08\x83\x94\xc8\xf0\x3e\x51\x57\x08\x00\x00\x44\x9e\x7b\x9a\xec\x34\xd1\xb1\xc9\x8d\xd7\x68\x9f\xb8\xec\x11\xd2\x42\xb1\x23\xdc\x9b",
    "\xd3\x6b\x33\x43\xcf\x08\x83\x94\xc8\xf0\x3e\x51\x57\x08\x00\x00\x44\x9e\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
    "\xc0\x00\x00\x00\x00\x08\x83\x94\xc8\xf0\x3e\x51\x57\x08\x00\x00\x00\x00\x01",
    "\x40\x83\x94\xc8\xf0\x3e\x51\x57\x08\x01\x02\x03",
};

const testing = std.testing;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    const out = comptime blk: {
        var bytes: [text.len / 2]u8 = undefined;
        for (&bytes, 0..) |*b, i| b.* = std.fmt.parseInt(u8, text[2 * i ..][0..2], 16) catch @compileError("not hex: " ++ text);
        break :blk bytes;
    };
    return out;
}

test "the keys of RFC 9001's example connection" {
    const keys = clientKeys(versions[0], &hex("8394c8f03e515708"));
    try testing.expectEqualSlices(u8, &hex("1f369613dd76d5467730efcbe3b1a22d"), &keys.key);
    try testing.expectEqualSlices(u8, &hex("fa044b2f42a3fd3b46fb255c"), &keys.iv);
    try testing.expectEqualSlices(u8, &hex("9f50449e04a0e810283a1e9933adedd2"), &keys.hp);
}

test "an Initial packet of each version gives the host its ClientHello names" {
    const gpa = testing.allocator;
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(gpa);
    try clienthello.build(gpa, &record, .{ .server_name = "api.anthropic.com", .alpn = &.{"h3"} });
    const hello = record.items[5..];
    var packet: [datagram_max]u8 = undefined;
    var scratch: [datagram_max]u8 = undefined;
    for (versions) |version| {
        for ([_]bool{ false, true }) |split| {
            const datagram = buildInitial(version, &hex("8394c8f03e515708"), hello, split, &packet);
            const seen = classify(datagram, &scratch);
            try testing.expectEqual(version.number, seen.initial.version);
            try testing.expect(seen.initial.opened);
            try testing.expectEqualStrings("api.anthropic.com", seen.initial.server_name.?);
            // One bit changed anywhere: still an Initial by its header, and no name is trusted.
            datagram[datagram.len - 20] ^= 1;
            const damaged = classify(datagram, &scratch);
            try testing.expect(!damaged.initial.opened and damaged.initial.server_name == null);
        }
    }
}

test "what is not a client's first packet" {
    var scratch: [datagram_max]u8 = undefined;
    // A DNS query, a short-header packet, and a long header of an unknown version.
    try testing.expectEqual(Seen.not_quic, classify("\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03api", &scratch));
    try testing.expectEqual(Seen.not_quic, classify(seeds[3], &scratch));
    try testing.expectEqual(Seen{ .long_header = 0 }, classify(seeds[2], &scratch));
    try testing.expectEqual(Seen{ .long_header = 0xff00001d }, classify("\xc0\xff\x00\x00\x1d\x08\x01\x02\x03\x04\x05\x06\x07\x08\x00", &scratch));
    // A Handshake packet of version 1 is a long header that is not an Initial.
    try testing.expectEqual(Seen{ .long_header = 1 }, classify("\xe0\x00\x00\x00\x01\x08\x01\x02\x03\x04\x05\x06\x07\x08\x00", &scratch));
}
