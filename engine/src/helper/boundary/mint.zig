//! Makes Silo's certificate authority and the certificate the boundary presents for each host
//! (`ending-the-encrypted-connection`).
//!
//! Everything is written here, in Zig, with the standard library's ECDSA: no TLS library is asked
//! to make a certificate, so the same code serves whichever one the helper links, and the
//! authority's private key is only ever used by this file.
//!
//! What a certificate holds follows what the clients were found to refuse (the notes of
//! `ending-the-encrypted-connection`): keys are ECDSA P-256; the authority has `basicConstraints`
//! and `keyUsage`, both critical, since Python 3.13 refuses an authority without them; a host's
//! certificate names the host in `subjectAltName`, since Go ignores the common name, and holds
//! the authority's key identifier, since Python 3.13 refuses one without it. Every certificate
//! starts a day before it is made, so a computer whose clock is behind still takes it.

const std = @import("std");

pub const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
pub const KeyPair = Ecdsa.KeyPair;

const Sha1 = std.crypto.hash.Sha1;

const day = 24 * 60 * 60;

// Object identifiers, in DER.
const oid_ecdsa_sha256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
const oid_ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
const oid_prime256v1 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
const oid_common_name = [_]u8{ 0x55, 0x04, 0x03 };
const oid_organization = [_]u8{ 0x55, 0x04, 0x0a };
const oid_basic_constraints = [_]u8{ 0x55, 0x1d, 0x13 };
const oid_key_usage = [_]u8{ 0x55, 0x1d, 0x0f };
const oid_ext_key_usage = [_]u8{ 0x55, 0x1d, 0x25 };
const oid_subject_alt_name = [_]u8{ 0x55, 0x1d, 0x11 };
const oid_subject_key_id = [_]u8{ 0x55, 0x1d, 0x0e };
const oid_authority_key_id = [_]u8{ 0x55, 0x1d, 0x23 };
const oid_server_auth = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };

const Tag = struct {
    const boolean = 0x01;
    const integer = 0x02;
    const bit_string = 0x03;
    const octet_string = 0x04;
    const oid = 0x06;
    const utf8_string = 0x0c;
    const utc_time = 0x17;
    const generalized_time = 0x18;
    const sequence = 0x30;
    const set = 0x31;
};

/// Builds DER values. Everything it makes lives in one arena, freed at once.
const Der = struct {
    arena: std.mem.Allocator,

    fn tlv(d: Der, tag: u8, parts: []const []const u8) ![]u8 {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        var head: [6]u8 = undefined;
        head[0] = tag;
        var head_len: usize = 2;
        if (len < 0x80) {
            head[1] = @intCast(len);
        } else if (len <= 0xff) {
            head[1] = 0x81;
            head[2] = @intCast(len);
            head_len = 3;
        } else if (len <= 0xffff) {
            head[1] = 0x82;
            head[2] = @intCast(len >> 8);
            head[3] = @truncate(len);
            head_len = 4;
        } else {
            return error.TooLong;
        }
        const out = try d.arena.alloc(u8, head_len + len);
        @memcpy(out[0..head_len], head[0..head_len]);
        var at = head_len;
        for (parts) |p| {
            @memcpy(out[at..][0..p.len], p);
            at += p.len;
        }
        return out;
    }

    fn seq(d: Der, parts: []const []const u8) ![]u8 {
        return d.tlv(Tag.sequence, parts);
    }

    fn oid(d: Der, bytes: []const u8) ![]u8 {
        return d.tlv(Tag.oid, &.{bytes});
    }

    /// A non-negative integer from big-endian bytes.
    fn uint(d: Der, bytes: []const u8) ![]u8 {
        var b = bytes;
        while (b.len > 1 and b[0] == 0) b = b[1..];
        // A leading zero keeps a high first bit from reading as a sign.
        if (b[0] & 0x80 != 0) return d.tlv(Tag.integer, &.{ &.{0}, b });
        return d.tlv(Tag.integer, &.{b});
    }

    fn bitString(d: Der, unused: u8, bytes: []const u8) ![]u8 {
        return d.tlv(Tag.bit_string, &.{ &.{unused}, bytes });
    }

    fn octets(d: Der, bytes: []const u8) ![]u8 {
        return d.tlv(Tag.octet_string, &.{bytes});
    }

    /// A time, as X.509 writes it: two digits of year up to 2049, four after.
    fn time(d: Der, unix: i64) ![]u8 {
        const secs: u64 = @intCast(unix);
        const epoch: std.time.epoch.EpochSeconds = .{ .secs = secs };
        const ymd = epoch.getEpochDay().calculateYearDay();
        const md = ymd.calculateMonthDay();
        const ds = epoch.getDaySeconds();
        var buf: [16]u8 = undefined;
        if (ymd.year < 2050) {
            const text = std.fmt.bufPrint(&buf, "{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
                ymd.year % 100, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
            }) catch unreachable;
            return d.tlv(Tag.utc_time, &.{text});
        }
        const text = std.fmt.bufPrint(&buf, "{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
            ymd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
        }) catch unreachable;
        return d.tlv(Tag.generalized_time, &.{text});
    }

    fn attribute(d: Der, kind: []const u8, text: []const u8) ![]u8 {
        return d.tlv(Tag.set, &.{try d.seq(&.{ try d.oid(kind), try d.tlv(Tag.utf8_string, &.{text}) })});
    }

    fn extension(d: Der, id: []const u8, critical: bool, value: []const u8) ![]u8 {
        const inner = try d.octets(value);
        if (critical) return d.seq(&.{ try d.oid(id), &.{ Tag.boolean, 1, 0xff }, inner });
        return d.seq(&.{ try d.oid(id), inner });
    }

    fn publicKeyInfo(d: Der, key: Ecdsa.PublicKey) ![]u8 {
        const point = key.toUncompressedSec1();
        return d.seq(&.{
            try d.seq(&.{ try d.oid(&oid_ec_public_key), try d.oid(&oid_prime256v1) }),
            try d.bitString(0, &point),
        });
    }

    /// The whole certificate: what is signed, how, and the signature.
    fn signed(d: Der, tbs: []const u8, signer: KeyPair) ![]u8 {
        // No noise: the signature is the deterministic one of RFC 6979.
        const sig = try signer.sign(tbs, null);
        var sig_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
        const sig_der = sig.toDer(&sig_buf);
        return d.seq(&.{ tbs, try d.seq(&.{try d.oid(&oid_ecdsa_sha256)}), try d.bitString(0, sig_der) });
    }
};

/// The key identifier of a public key: the SHA-1 of its bits, as RFC 5280 gives it.
fn keyId(key: Ecdsa.PublicKey) [Sha1.digest_length]u8 {
    var out: [Sha1.digest_length]u8 = undefined;
    Sha1.hash(&key.toUncompressedSec1(), &out, .{});
    return out;
}

pub const Error = error{ OutOfMemory, TooLong, BadHost, KeyFailed };

fn mapSign(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLong => error.TooLong,
        else => error.KeyFailed,
    };
}

pub const Authority = struct {
    key: KeyPair,
    /// The authority's certificate, in DER. Owned.
    cert: []u8,
    /// Its name, as the issuer of what it signs. Owned.
    name: []u8,
    key_id: [Sha1.digest_length]u8,

    /// Makes an authority from 32 secret random bytes. `now` is in seconds since 1970.
    pub fn create(gpa: std.mem.Allocator, seed: [32]u8, common_name: []const u8, now: i64, days: u32) Error!Authority {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const d: Der = .{ .arena = arena_state.allocator() };
        const key = KeyPair.generateDeterministic(seed) catch return error.KeyFailed;
        const made = makeAuthority(d, key, common_name, now, days) catch |err| return mapSign(err);
        const cert = try gpa.dupe(u8, made.cert);
        errdefer gpa.free(cert);
        const name = try gpa.dupe(u8, made.name);
        return .{ .key = key, .cert = cert, .name = name, .key_id = keyId(key.public_key) };
    }

    pub fn deinit(a: *Authority, gpa: std.mem.Allocator) void {
        gpa.free(a.cert);
        gpa.free(a.name);
        std.crypto.secureZero(u8, std.mem.asBytes(&a.key.secret_key));
        a.* = undefined;
    }
};

fn makeAuthority(d: Der, key: KeyPair, common_name: []const u8, now: i64, days: u32) !struct { cert: []u8, name: []u8 } {
    const name = try d.seq(&.{ try d.attribute(&oid_organization, "Silo"), try d.attribute(&oid_common_name, common_name) });
    const id = keyId(key.public_key);
    // The serial is the start of the key's identifier: fixed for one key, as an authority is.
    const extensions = try d.seq(&.{
        // An authority, which signs only host certificates: no authority below it.
        try d.extension(&oid_basic_constraints, true, try d.seq(&.{ &.{ Tag.boolean, 1, 0xff }, try d.uint(&.{0}) })),
        // It signs certificates and revocation lists: bits 5 and 6.
        try d.extension(&oid_key_usage, true, try d.bitString(1, &.{0x06})),
        try d.extension(&oid_subject_key_id, false, try d.octets(&id)),
    });
    const tbs = try d.seq(&.{
        // Version 3, which extensions need.
        &.{ 0xa0, 0x03, 0x02, 0x01, 0x02 },
        try d.uint(id[0..16]),
        try d.seq(&.{try d.oid(&oid_ecdsa_sha256)}),
        name,
        try d.seq(&.{ try d.time(now - day), try d.time(now + @as(i64, days) * day) }),
        name,
        try d.publicKeyInfo(key.public_key),
        try d.tlv(0xa3, &.{extensions}),
    });
    return .{ .cert = try d.signed(tbs, key), .name = name };
}

/// Whether `host` is a name a certificate can carry: letters, digits, `-`, `_` and dots, with no
/// empty label.
pub fn isHostName(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;
    var label: usize = 0;
    for (host) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => label += 1,
            '.' => {
                if (label == 0) return false;
                label = 0;
            },
            else => return false,
        }
        if (label > 63) return false;
    }
    return label != 0;
}

/// Makes the certificate for `host`, with `leaf`'s public key, signed by the authority. `serial`
/// is 16 random bytes. The result is DER, owned by the caller.
pub fn leafCertificate(gpa: std.mem.Allocator, authority: *const Authority, leaf: Ecdsa.PublicKey, host: []const u8, serial: [16]u8, now: i64, days: u32) Error![]u8 {
    if (!isHostName(host)) return error.BadHost;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const d: Der = .{ .arena = arena_state.allocator() };
    const der = makeLeaf(d, authority, leaf, host, serial, now, days) catch |err| return mapSign(err);
    return gpa.dupe(u8, der);
}

fn makeLeaf(d: Der, authority: *const Authority, leaf: Ecdsa.PublicKey, host: []const u8, serial: [16]u8, now: i64, days: u32) ![]u8 {
    var positive = serial;
    // A serial is a positive number, and not zero.
    positive[0] = (positive[0] & 0x7f) | 0x01;
    // The common name holds at most 64 bytes. A longer host is named only where it counts, in
    // `subjectAltName`, which is then critical, as a certificate without a subject needs.
    const named = host.len <= 64;
    const subject = if (named) try d.seq(&.{try d.attribute(&oid_common_name, host)}) else try d.seq(&.{});
    const extensions = try d.seq(&.{
        // Not an authority.
        try d.extension(&oid_basic_constraints, true, try d.seq(&.{})),
        // It signs handshakes: bit 0.
        try d.extension(&oid_key_usage, true, try d.bitString(7, &.{0x80})),
        try d.extension(&oid_ext_key_usage, false, try d.seq(&.{try d.oid(&oid_server_auth)})),
        // The host, as a DNS name.
        try d.extension(&oid_subject_alt_name, !named, try d.seq(&.{try d.tlv(0x82, &.{host})})),
        try d.extension(&oid_authority_key_id, false, try d.seq(&.{try d.tlv(0x80, &.{&authority.key_id})})),
        try d.extension(&oid_subject_key_id, false, try d.octets(&keyId(leaf))),
    });
    const tbs = try d.seq(&.{
        &.{ 0xa0, 0x03, 0x02, 0x01, 0x02 },
        try d.uint(&positive),
        try d.seq(&.{try d.oid(&oid_ecdsa_sha256)}),
        authority.name,
        try d.seq(&.{ try d.time(now - day), try d.time(now + @as(i64, days) * day) }),
        subject,
        try d.publicKeyInfo(leaf),
        try d.tlv(0xa3, &.{extensions}),
    });
    return d.signed(tbs, authority.key);
}

/// A private key in PKCS#8, the form every TLS library reads. The caller wipes `out` after use.
pub fn privateKeyDer(key: KeyPair, out: *[160]u8) []u8 {
    var arena_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    defer std.crypto.secureZero(u8, &arena_buf);
    const d: Der = .{ .arena = fba.allocator() };
    const secret = key.secret_key.toBytes();
    const point = key.public_key.toUncompressedSec1();
    // The key itself, as SEC 1 writes it, with its public key beside it.
    const ec = d.seq(&.{
        &.{ Tag.integer, 1, 1 },
        d.octets(&secret) catch unreachable,
        d.tlv(0xa1, &.{d.bitString(0, &point) catch unreachable}) catch unreachable,
    }) catch unreachable;
    const der = d.seq(&.{
        &.{ Tag.integer, 1, 0 },
        d.seq(&.{ d.oid(&oid_ec_public_key) catch unreachable, d.oid(&oid_prime256v1) catch unreachable }) catch unreachable,
        d.octets(ec) catch unreachable,
    }) catch unreachable;
    @memcpy(out[0..der.len], der);
    return out[0..der.len];
}

/// DER as PEM text. The caller frees the result.
pub fn pem(gpa: std.mem.Allocator, label: []const u8, der: []const u8) error{OutOfMemory}![]u8 {
    const enc = std.base64.standard.Encoder;
    const b64 = try gpa.alloc(u8, enc.calcSize(der.len));
    defer gpa.free(b64);
    _ = enc.encode(b64, der);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "-----BEGIN ");
    try out.appendSlice(gpa, label);
    try out.appendSlice(gpa, "-----\n");
    var at: usize = 0;
    while (at < b64.len) : (at += 64) {
        try out.appendSlice(gpa, b64[at..@min(b64.len, at + 64)]);
        try out.append(gpa, '\n');
    }
    try out.appendSlice(gpa, "-----END ");
    try out.appendSlice(gpa, label);
    try out.appendSlice(gpa, "-----\n");
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;
const Certificate = std.crypto.Certificate;

test "an authority and a host's certificate: the standard library's own checks take them" {
    const gpa = testing.allocator;
    const now: i64 = 1_796_000_000;
    var authority = try Authority.create(gpa, @splat(7), "Silo authority for tests", now, 3650);
    defer authority.deinit(gpa);
    const leaf_key = try KeyPair.generateDeterministic(@splat(9));
    const der = try leafCertificate(gpa, &authority, leaf_key.public_key, "api.anthropic.com", @splat(0xab), now, 30);
    defer gpa.free(der);

    const ca: Certificate = .{ .buffer = authority.cert, .index = 0 };
    const ca_parsed = try ca.parse();
    const leaf: Certificate = .{ .buffer = der, .index = 0 };
    const parsed = try leaf.parse();
    // The authority signs itself, and signs the host's certificate.
    try ca_parsed.verify(ca_parsed, now);
    try parsed.verify(ca_parsed, now);
    try parsed.verifyHostName("api.anthropic.com");
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("evil.example"));
    // A day before it was made it holds; two days before, and after its last day, it does not.
    try parsed.verify(ca_parsed, now - day + 60);
    try testing.expectError(error.CertificateNotYetValid, parsed.verify(ca_parsed, now - 2 * day));
    try testing.expectError(error.CertificateExpired, parsed.verify(ca_parsed, now + 31 * day));

    // Another authority's signature does not pass for this one's.
    var other = try Authority.create(gpa, @splat(8), "Silo authority for tests", now, 3650);
    defer other.deinit(gpa);
    const other_ca: Certificate = .{ .buffer = other.cert, .index = 0 };
    const other_parsed = try other_ca.parse();
    try testing.expect(std.meta.isError(parsed.verify(other_parsed, now)));
}

test "names a certificate cannot carry are refused, and a long host is named in subjectAltName" {
    const gpa = testing.allocator;
    const now: i64 = 1_796_000_000;
    var authority = try Authority.create(gpa, @splat(7), "Silo authority for tests", now, 3650);
    defer authority.deinit(gpa);
    const leaf_key = try KeyPair.generateDeterministic(@splat(9));
    for ([_][]const u8{ "", "a..b", ".a", "a.", "127.0.0.1:443", "host name", "h\x00st", "*.example.com" }) |bad| {
        try testing.expectError(error.BadHost, leafCertificate(gpa, &authority, leaf_key.public_key, bad, @splat(1), now, 30));
    }
    const long = "a-host-with-a-very-long-name.that-goes-past-the-sixty-four-bytes.of-a-common-name.example.com";
    const der = try leafCertificate(gpa, &authority, leaf_key.public_key, long, @splat(1), now, 30);
    defer gpa.free(der);
    const leaf: Certificate = .{ .buffer = der, .index = 0 };
    const parsed = try leaf.parse();
    try parsed.verifyHostName(long);
}

test "PEM and the private key's form" {
    const gpa = testing.allocator;
    const key = try KeyPair.generateDeterministic(@splat(3));
    var buf: [160]u8 = undefined;
    const der = privateKeyDer(key, &buf);
    try testing.expectEqual(@as(u8, 0x30), der[0]);
    const text = try pem(gpa, "PRIVATE KEY", der);
    defer gpa.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "-----BEGIN PRIVATE KEY-----\n"));
    try testing.expect(std.mem.endsWith(u8, text, "-----END PRIVATE KEY-----\n"));
}
