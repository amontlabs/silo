//! Silo's resolver (`name-lookups`): every lookup a computer makes is answered here, on this
//! Mac's loopback, where the network stack sends it (`-dns-upstream`).
//!
//! - A closed computer looks nothing up: `REFUSED`, and nothing is sent anywhere.
//! - A limited computer looks up only the hosts on its lists. Any other name, a name inside
//!   (`.local`, a single label) and a reverse lookup is answered "no such name" here, and asked of
//!   no other server, so the name never leaves the Mac: it cannot carry data out.
//! - An open computer's lookups go to Silo's upstream resolver, but for names inside and reverse
//!   lookups of addresses inside, answered "no such name" here: Silo's resolver answers public
//!   names only, and the local network is never asked.
//!
//! Every answer that comes back is rewritten: `HTTPS` and `SVCB` records are left out, so no
//! program finds the keys that would hide its host's name in the handshake (Encrypted Client
//! Hello), and every address no connection may reach is left out (`device-out-of-reach`). Each
//! address kept is remembered with the name it answered (`ResolvedCache`): a limited computer's
//! connection is allowed only to an address Silo gave for the host its handshake names.
//!
//! The boundary's own lookups, of the hosts it connects to, go the same way (`resolveHost`).
//! Every socket to the upstream resolver is bound to the default route (`egress.zig`).

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");
const egress = @import("egress.zig");
const policy = @import("policy.zig");
const c = std.c;

pub const Lookup = policy.Lookup;

pub const type_a: u16 = 1;
pub const type_ns: u16 = 2;
pub const type_cname: u16 = 5;
pub const type_soa: u16 = 6;
pub const type_ptr: u16 = 12;
pub const type_mx: u16 = 15;
pub const type_aaaa: u16 = 28;
pub const type_srv: u16 = 33;
pub const type_dname: u16 = 39;
pub const type_opt: u16 = 41;
pub const type_svcb: u16 = 64;
pub const type_https: u16 = 65;
pub const type_ixfr: u16 = 251;
pub const type_axfr: u16 = 252;
const class_in: u16 = 1;

pub const rcode_noerror: u4 = 0;
pub const rcode_formerr: u4 = 1;
pub const rcode_servfail: u4 = 2;
pub const rcode_nxdomain: u4 = 3;
pub const rcode_notimp: u4 = 4;
pub const rcode_refused: u4 = 5;

const flag_qr: u16 = 0x8000;
const flag_aa: u16 = 0x0400;
const flag_tc: u16 = 0x0200;
const flag_rd: u16 = 0x0100;
const flag_ra: u16 = 0x0080;

/// The largest message, over TCP.
pub const message_max = 65535;
/// What Silo tells the upstream resolver it takes over UDP (the DNS flag day's size).
const edns_size: u16 = 1232;
/// The longest TTL an answer keeps: what the computer caches is never longer than what Silo does.
const ttl_max: u32 = 3600;

/// Where Silo's upstream resolver is, and how it is reached.
pub const Upstream = struct {
    /// A public resolver, reached by the default route. Which one the Mac's users should get is
    /// still to rule (`name-lookups`, audit notes: a proxy in fake-IP mode).
    address: net.Address = .{ .ip = net.ipv4(1, 1, 1, 1), .port = 53 },
    /// Tests only, to reach a resolver on loopback (`net.Dial`).
    dial: net.Dial = .{},
    /// How long one try waits for an answer.
    timeout_ms: i32 = 2000,
    /// How many times a query is sent over UDP before giving up.
    tries: u8 = 2,
    /// Ends every wait on the resolver when readable (`net.waitOr`): the server stops. -1 for none.
    cancel: net.Fd = -1,

    /// How long one exchange may take in all: every try over UDP, then one over TCP.
    pub fn budgetMs(up: Upstream) i64 {
        return @as(i64, up.timeout_ms) * (@as(i64, up.tries) + 1);
    }
};

/// What Silo said to one lookup, for the record.
pub const Outcome = enum { refused, not_found, empty, forwarded, failed, malformed };

/// What the resolver tells whoever keeps the record.
pub const Facts = struct {
    ptr: *anyopaque,
    lookupFn: *const fn (ptr: *anyopaque, name: []const u8, qtype: u16, outcome: Outcome) void,
    /// The first lookup of a name: the earliest sign of a host seen for the first time.
    firstSeenFn: *const fn (ptr: *anyopaque, name: []const u8) void,
};

/// The policy the resolver answers by: the one in force when each lookup is answered.
pub const Policy = struct {
    ptr: *anyopaque,
    lookupFn: *const fn (ptr: *anyopaque, name: []const u8) Lookup,
};

// ---- Names -----------------------------------------------------------------------------------

/// A name as text: lowercase, its labels joined by dots, without the last dot.
pub const Name = struct {
    buf: [254]u8 = undefined,
    len: u8 = 0,

    pub fn text(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

/// Reads the uncompressed name at `msg[at..]` into `out`, and returns where it ends. A label that
/// holds a dot, a space, a control byte or a byte past ASCII has no unambiguous text and is
/// refused, as is a compression pointer: a query's name is written whole.
fn readQueryName(msg: []const u8, at: usize, out: *Name) ?usize {
    var i = at;
    out.len = 0;
    while (true) {
        if (i >= msg.len) return null;
        const l = msg[i];
        i += 1;
        if (l == 0) return i;
        if (l > 63) return null;
        if (i + l > msg.len) return null;
        if (out.len != 0) {
            if (out.len + 1 > 253) return null;
            out.buf[out.len] = '.';
            out.len += 1;
        }
        if (@as(usize, out.len) + l > 253) return null;
        for (msg[i .. i + l]) |b| {
            if (b <= 0x20 or b >= 0x7f or b == '.') return null;
            out.buf[out.len] = std.ascii.toLower(b);
            out.len += 1;
        }
        i += l;
    }
}

/// Reads a name that may be compressed into its wire form, lowercase, in `out`. Returns where
/// the name ends in `msg` and how long the wire form is.
fn readWireName(msg: []const u8, at: usize, out: *[255]u8) ?struct { end: usize, len: usize } {
    var i = at;
    var n: usize = 0;
    var end: ?usize = null;
    while (true) {
        if (i >= msg.len) return null;
        const l = msg[i];
        if (l & 0xc0 == 0xc0) {
            if (i + 1 >= msg.len) return null;
            if (end == null) end = i + 2;
            const to = (@as(usize, l & 0x3f) << 8) | msg[i + 1];
            // A pointer goes back, so a name cannot point into itself for ever.
            if (to >= i) return null;
            i = to;
            continue;
        }
        if (l & 0xc0 != 0) return null;
        if (n + 1 + l > out.len) return null;
        out[n] = l;
        n += 1;
        i += 1;
        if (l == 0) return .{ .end = end orelse i, .len = n };
        if (i + l > msg.len) return null;
        for (msg[i .. i + l], 0..) |b, k| out[n + k] = std.ascii.toLower(b);
        n += l;
        i += l;
    }
}

/// `text` in wire form, lowercase, in `out`; null when it is no name.
fn wireOf(text: []const u8, out: *[255]u8) ?[]const u8 {
    const t = std.mem.trimEnd(u8, text, ".");
    if (t.len == 0 or t.len > 253) return null;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, t, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return null;
        out[n] = @intCast(label.len);
        n += 1;
        for (label) |b| {
            out[n] = std.ascii.toLower(b);
            n += 1;
        }
    }
    out[n] = 0;
    return out[0 .. n + 1];
}

/// Whether `name` is a reverse lookup Silo answers itself: any whose address is one no
/// connection reaches, and any that names no single address. A reverse lookup of a home
/// address, sent on, is answered by the home router (`name-lookups`, audit notes).
pub fn isPrivateReverse(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, ".in-addr.arpa") or std.mem.eql(u8, name, "in-addr.arpa")) {
        const head = if (name.len > "in-addr.arpa".len) name[0 .. name.len - ".in-addr.arpa".len] else return true;
        var octets: [4]u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, head, '.');
        while (it.next()) |label| {
            if (n == 4) return true;
            octets[3 - n] = std.fmt.parseInt(u8, label, 10) catch return true;
            n += 1;
        }
        if (n != 4) return true;
        return egress.isDeniedIp(.{ .ip = @bitCast(octets), .port = 0 });
    }
    if (std.mem.endsWith(u8, name, ".ip6.arpa") or std.mem.eql(u8, name, "ip6.arpa")) {
        const head = if (name.len > "ip6.arpa".len) name[0 .. name.len - ".ip6.arpa".len] else return true;
        var bytes: [16]u8 = @splat(0);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, head, '.');
        while (it.next()) |label| {
            if (n == 32 or label.len != 1) return true;
            const d = std.fmt.charToDigit(label[0], 16) catch return true;
            const pos = 31 - n;
            bytes[pos / 2] |= if (pos % 2 == 0) d << 4 else d;
            n += 1;
        }
        if (n != 32) return true;
        return egress.isDeniedIp(.{ .ip6 = bytes, .port = 0 });
    }
    return false;
}

/// Whether `name` is written as an address in another notation (`127.1`, `0x7f000001`): its
/// last label starts with a digit, which no top-level domain does.
fn looksLikeAddress(name: []const u8) bool {
    const t = std.mem.trimEnd(u8, name, ".");
    const last = if (std.mem.findScalarLast(u8, t, '.')) |i| t[i + 1 ..] else t;
    return last.len == 0 or std.ascii.isDigit(last[0]);
}

fn isHostNameText(host: []const u8) bool {
    const t = std.mem.trimEnd(u8, host, ".");
    if (t.len == 0 or t.len > 253) return false;
    var label: usize = 0;
    for (t) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {
            label += 1;
            if (label > 63) return false;
        },
        '.' => {
            if (label == 0) return false;
            label = 0;
        },
        else => return false,
    };
    return label != 0;
}

// ---- Messages --------------------------------------------------------------------------------

/// A query, as read.
pub const Query = struct {
    id: u16,
    rd: bool,
    opcode: u4,
    name: Name = .{},
    qtype: u16 = 0,
    qclass: u16 = 0,
    /// The question as it came, its name's case kept: what the answer repeats.
    question: []const u8 = "",
    /// The question asked upstream, when it is not `question`: a limited computer's in its one
    /// form (`policy.Lookup.listed`).
    asked: []const u8 = "",
    /// What the computer takes over UDP: 512, or what its OPT record says.
    udp_size: u16 = 512,
    has_opt: bool = false,
    /// The header could be read, the question could not.
    malformed: bool = false,
};

fn askedOf(q: *const Query) []const u8 {
    return if (q.asked.len > 0) q.asked else q.question;
}

/// The types a limited computer's listed host is looked up by. Any other is answered empty here:
/// a type a program chooses is one more thing it could say to the servers on the way.
fn isStandardType(qtype: u16) bool {
    return switch (qtype) {
        type_a, type_ns, type_cname, type_soa, type_ptr, type_mx, 16, type_aaaa, type_srv, 257 => true,
        else => false,
    };
}

fn readU16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

fn writeU16(b: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], v, .big);
}

/// Whether two questions are the same: the name in any case, the type and class exactly.
fn sameQuestion(a: []const u8, b: []const u8) bool {
    if (a.len != b.len or a.len < 5) return false;
    const n = a.len - 4;
    return std.ascii.eqlIgnoreCase(a[0..n], b[0..n]) and std.mem.eql(u8, a[n..], b[n..]);
}

/// Reads a query. Null when it is not even one to answer: shorter than a header, or an answer.
pub fn parseQuery(msg: []const u8) ?Query {
    if (msg.len < 12) return null;
    const flags = readU16(msg, 2);
    if (flags & flag_qr != 0) return null;
    var q: Query = .{ .id = readU16(msg, 0), .rd = flags & flag_rd != 0, .opcode = @intCast((flags >> 11) & 0xf) };
    if (readU16(msg, 4) != 1 or readU16(msg, 6) != 0 or readU16(msg, 8) != 0) {
        q.malformed = true;
        return q;
    }
    const end = readQueryName(msg, 12, &q.name) orelse {
        q.malformed = true;
        return q;
    };
    if (end + 4 > msg.len) {
        q.malformed = true;
        return q;
    }
    q.qtype = readU16(msg, end);
    q.qclass = readU16(msg, end + 2);
    q.question = msg[12 .. end + 4];
    // An OPT record in the additional section says how large an answer over UDP may be.
    var at = end + 4;
    var ar = readU16(msg, 10);
    while (ar > 0) : (ar -= 1) {
        if (at + 11 > msg.len) break;
        if (msg[at] != 0) break;
        if (readU16(msg, at + 1) == type_opt) {
            q.has_opt = true;
            q.udp_size = std.math.clamp(readU16(msg, at + 3), 512, 4096);
        }
        at += 11 + readU16(msg, at + 9);
    }
    return q;
}

/// Writes an answer Silo gives itself, with no record: `rcode`, and the question as asked.
fn local(q: *const Query, rcode: u4, out: []u8) []const u8 {
    var flags: u16 = flag_qr | flag_ra | @as(u16, q.opcode) << 11 | rcode;
    if (q.rd) flags |= flag_rd;
    writeU16(out, 0, q.id);
    writeU16(out, 2, flags);
    const has_question = !q.malformed and q.question.len > 0;
    writeU16(out, 4, if (has_question) 1 else 0);
    writeU16(out, 6, 0);
    writeU16(out, 8, 0);
    writeU16(out, 10, 0);
    var n: usize = 12;
    if (has_question) {
        @memcpy(out[12..][0..q.question.len], q.question);
        n += q.question.len;
        if (q.has_opt) {
            n += writeOpt(out[n..]);
            writeU16(out, 10, 1);
        }
    }
    return out[0..n];
}

/// An OPT record with no option: Silo passes none of the computer's on, and none back.
fn writeOpt(out: []u8) usize {
    out[0] = 0;
    writeU16(out, 1, type_opt);
    writeU16(out, 3, edns_size);
    @memset(out[5..9], 0);
    writeU16(out, 9, 0);
    return 11;
}

/// The query Silo asks upstream: its own id, recursion desired, the question as the computer
/// asked it, and an OPT record of its own.
fn upstreamQuery(id: u16, question: []const u8, out: []u8) []const u8 {
    writeU16(out, 0, id);
    writeU16(out, 2, flag_rd);
    writeU16(out, 4, 1);
    writeU16(out, 6, 0);
    writeU16(out, 8, 0);
    writeU16(out, 10, 1);
    @memcpy(out[12..][0..question.len], question);
    const n = 12 + question.len;
    return out[0 .. n + writeOpt(out[n..])];
}

/// An address an answer gave, and for how long.
pub const Found = struct { address: net.Address, ttl: u32 };

/// What a rewrite kept of an answer.
pub const Rewritten = struct {
    bytes: []const u8,
    rcode: u4,
    found: [32]Found = undefined,
    found_len: usize = 0,
    /// Addresses left out because no connection may reach them.
    denied: usize = 0,
};

pub const RewriteError = error{ Malformed, Mismatch, TooLong };

/// Rewrites the upstream answer `msg`, asked under `upstream_id`, to the query `q`, into `out`:
/// - the answer section keeps only the records of the name asked and the names it is an alias
///   of (CNAME), with no `HTTPS` or `SVCB` record and no address no connection reaches;
/// - the authority section keeps only its SOA, for the time a "no such name" is remembered;
/// - the additional section keeps nothing but Silo's own OPT record, if the computer sent one.
/// Every name is written uncompressed, and every TTL at most `ttl_max`.
pub fn rewrite(q: *const Query, upstream_id: u16, msg: []const u8, out: []u8) RewriteError!Rewritten {
    if (msg.len < 12) return error.Malformed;
    if (readU16(msg, 0) != upstream_id) return error.Mismatch;
    const flags = readU16(msg, 2);
    if (flags & flag_qr == 0) return error.Mismatch;
    if (readU16(msg, 4) != 1) return error.Mismatch;
    const asked = askedOf(q);
    if (12 + asked.len > msg.len) return error.Mismatch;
    if (!sameQuestion(msg[12..][0..asked.len], asked)) return error.Mismatch;
    const rcode: u4 = @intCast(flags & 0xf);
    var r: Rewritten = .{ .bytes = &.{}, .rcode = rcode };

    var w: Writer = .{ .out = out };
    w.int16(q.id);
    var oflags: u16 = flag_qr | flag_ra | rcode | (flags & flag_aa);
    if (q.rd) oflags |= flag_rd;
    w.int16(oflags);
    w.int16(1);
    const counts_at = w.n;
    w.int16(0);
    w.int16(0);
    w.int16(0);
    w.bytes(q.question);

    // The names the answer may be about: the one asked, and each it is an alias of.
    var chain: [16][255]u8 = undefined;
    var chain_len: [16]usize = undefined;
    var chains: usize = 1;
    const qwire = wireOf(q.name.text(), &chain[0]) orelse return error.Malformed;
    chain_len[0] = qwire.len;

    var at = 12 + asked.len;
    var kept = [2]u16{ 0, 0 };
    const counts = [2]u16{ readU16(msg, 6), readU16(msg, 8) };
    for (counts, 0..) |count, section| {
        for (0..count) |_| {
            var owner: [255]u8 = undefined;
            const o = readWireName(msg, at, &owner) orelse return error.Malformed;
            at = o.end;
            if (at + 10 > msg.len) return error.Malformed;
            const rtype = readU16(msg, at);
            const rclass = readU16(msg, at + 2);
            const ttl = @min(std.mem.readInt(u32, msg[at + 4 ..][0..4], .big), ttl_max);
            const rdlen = readU16(msg, at + 8);
            const rdata_at = at + 10;
            if (rdata_at + rdlen > msg.len) return error.Malformed;
            at = rdata_at + rdlen;
            if (section == 1) {
                // Only the SOA of a "no such name" or of an empty answer.
                if (rtype != type_soa) continue;
                try w.record(owner[0..o.len], rtype, rclass, ttl, msg, rdata_at, rdlen);
                kept[1] += 1;
                continue;
            }
            if (rtype == type_https or rtype == type_svcb) continue;
            var in_chain = false;
            for (0..chains) |k| {
                if (std.mem.eql(u8, chain[k][0..chain_len[k]], owner[0..o.len])) in_chain = true;
            }
            if (!in_chain) continue;
            switch (rtype) {
                type_a, type_aaaa => {
                    const a: net.Address = if (rtype == type_a) a: {
                        if (rdlen != 4) return error.Malformed;
                        break :a .{ .ip = @bitCast(msg[rdata_at..][0..4].*), .port = 0 };
                    } else a: {
                        if (rdlen != 16) return error.Malformed;
                        break :a .{ .ip6 = msg[rdata_at..][0..16].*, .port = 0 };
                    };
                    if (egress.isDeniedIp(a)) {
                        r.denied += 1;
                        continue;
                    }
                    // No more addresses than Silo remembers: each one the computer gets, it may
                    // connect to.
                    if (r.found_len == r.found.len) continue;
                    r.found[r.found_len] = .{ .address = a, .ttl = ttl };
                    r.found_len += 1;
                },
                type_cname => if (chains < chain.len) {
                    const t = readWireName(msg, rdata_at, &chain[chains]) orelse return error.Malformed;
                    chain_len[chains] = t.len;
                    chains += 1;
                },
                else => {},
            }
            try w.record(owner[0..o.len], rtype, rclass, ttl, msg, rdata_at, rdlen);
            kept[0] += 1;
        }
    }
    if (q.has_opt) {
        if (w.n + 11 > w.out.len) return error.TooLong;
        w.n += writeOpt(w.out[w.n..]);
    }
    if (w.failed) return error.TooLong;
    writeU16(out, counts_at, kept[0]);
    writeU16(out, counts_at + 2, kept[1]);
    writeU16(out, counts_at + 4, if (q.has_opt) 1 else 0);
    r.bytes = out[0..w.n];
    return r;
}

/// Writes a message into a buffer; `failed` once it would not fit.
const Writer = struct {
    out: []u8,
    n: usize = 0,
    failed: bool = false,

    fn bytes(w: *Writer, b: []const u8) void {
        if (w.failed or w.n + b.len > w.out.len) {
            w.failed = true;
            return;
        }
        @memcpy(w.out[w.n..][0..b.len], b);
        w.n += b.len;
    }

    fn int16(w: *Writer, v: u16) void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .big);
        w.bytes(&b);
    }

    fn int32(w: *Writer, v: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .big);
        w.bytes(&b);
    }

    fn name(w: *Writer, msg: []const u8, at: usize) RewriteError!usize {
        var buf: [255]u8 = undefined;
        const n = readWireName(msg, at, &buf) orelse return error.Malformed;
        w.bytes(buf[0..n.len]);
        return n.end;
    }

    /// One record, every name in its data written whole: a name compressed against a record
    /// left out would point at nothing.
    fn record(w: *Writer, owner: []const u8, rtype: u16, rclass: u16, ttl: u32, msg: []const u8, rdata_at: usize, rdlen: u16) RewriteError!void {
        w.bytes(owner);
        w.int16(rtype);
        w.int16(rclass);
        w.int32(ttl);
        const len_at = w.n;
        w.int16(0);
        const start = w.n;
        const end = rdata_at + rdlen;
        // Every name read must end inside the record's data.
        const rdata = msg[0..end];
        var at = rdata_at;
        switch (rtype) {
            type_cname, type_ns, type_ptr, type_dname => at = try w.name(rdata, at),
            type_mx => {
                if (rdlen < 3) return error.Malformed;
                w.bytes(msg[at..][0..2]);
                at = try w.name(rdata, at + 2);
            },
            type_srv => {
                if (rdlen < 7) return error.Malformed;
                w.bytes(msg[at..][0..6]);
                at = try w.name(rdata, at + 6);
            },
            type_soa => {
                at = try w.name(rdata, at);
                at = try w.name(rdata, at);
                if (at + 20 > end) return error.Malformed;
                w.bytes(msg[at..][0..20]);
                at += 20;
            },
            else => {
                w.bytes(msg[at..end]);
                at = end;
            },
        }
        if (at != end) return error.Malformed;
        if (w.failed) return;
        const len = w.n - start;
        if (len > 0xffff) return error.TooLong;
        writeU16(w.out, len_at, @intCast(len));
    }
};

// ---- What Silo resolved ----------------------------------------------------------------------

/// The addresses Silo's answers gave, each with the name it answered, for as long as a computer
/// may still connect to it: a limited computer reaches only an address Silo gave for the host
/// its handshake names. Bounded: past its size an entry that has ended makes room, else the one
/// given longest ago, never one just given. Times are on the monotonic clock.
pub const ResolvedCache = struct {
    mutex: c.pthread_mutex_t = .{},
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    /// Counts every address given, so that the one given longest ago is always one entry, even
    /// among several given in the same millisecond.
    given: u64 = 0,

    pub const capacity = 4096;
    /// However short a TTL, an address stays this long: a program connects just after it looks up.
    pub const min_keep_s: u32 = 60;
    /// And this much longer than its TTL, for a connection opened as the TTL ends.
    pub const grace_s: u32 = 60;

    const Entry = struct {
        ip: [16]u8,
        host: [253]u8,
        host_len: u8,
        given_seq: u64,
        expires_ms: i64,

        fn hostText(e: *const Entry) []const u8 {
            return e.host[0..e.host_len];
        }
    };

    fn key(a: net.Address) [16]u8 {
        if (a.ip6) |b| return b;
        var out: [16]u8 = @splat(0);
        out[10] = 0xff;
        out[11] = 0xff;
        out[12..16].* = @bitCast(a.ip);
        return out;
    }

    /// Remembers that `a` answered `host` for `ttl_s` seconds.
    pub fn put(self: *ResolvedCache, a: net.Address, host: []const u8, ttl_s: u32) void {
        if (host.len == 0 or host.len > 253) return;
        const ip = key(a);
        const now = net.monotonicMs();
        const expires = now + @as(i64, @max(ttl_s, min_keep_s) + grace_s) * 1000;
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        var ended: ?usize = null;
        var oldest: usize = 0;
        for (self.entries[0..self.len], 0..) |*e, i| {
            if (std.mem.eql(u8, &e.ip, &ip) and std.ascii.eqlIgnoreCase(e.hostText(), host)) {
                e.expires_ms = @max(e.expires_ms, expires);
                self.given += 1;
                e.given_seq = self.given;
                return;
            }
            if (ended == null and e.expires_ms <= now) ended = i;
            if (e.given_seq < self.entries[oldest].given_seq) oldest = i;
        }
        const i = ended orelse if (self.len < capacity) blk: {
            self.len += 1;
            break :blk self.len - 1;
        } else oldest;
        const e = &self.entries[i];
        e.ip = ip;
        _ = std.ascii.lowerString(e.host[0..host.len], host);
        e.host_len = @intCast(host.len);
        self.given += 1;
        e.given_seq = self.given;
        e.expires_ms = expires;
    }

    /// Whether Silo gave `a` as an address of `host`, and it may still be connected to.
    pub fn allows(self: *ResolvedCache, a: net.Address, host: []const u8) bool {
        const ip = key(a);
        const now = net.monotonicMs();
        _ = c.pthread_mutex_lock(&self.mutex);
        defer _ = c.pthread_mutex_unlock(&self.mutex);
        for (self.entries[0..self.len]) |*e| {
            if (e.expires_ms <= now) continue;
            if (std.mem.eql(u8, &e.ip, &ip) and std.ascii.eqlIgnoreCase(e.hostText(), host)) return true;
        }
        return false;
    }
};

// ---- Asking upstream -------------------------------------------------------------------------

pub const ExchangeError = error{ Unreachable, Malformed };

/// Asks `up` the question of `q`, and rewrites its answer into `out`. Over UDP first, `tries`
/// times; over TCP when the answer was cut, or when `tcp` says the computer asked over TCP.
pub fn exchange(up: Upstream, q: *const Query, tcp: bool, out: []u8) ExchangeError!Rewritten {
    return exchangeBy(up, q, tcp, out, net.monotonicMs() + up.budgetMs());
}

/// `exchange`, every step of it by one `deadline` on the monotonic clock: the route, the
/// connection, each write and each read share it, and bytes that trickle in never extend it.
pub fn exchangeBy(up: Upstream, q: *const Query, tcp: bool, out: []u8, deadline: i64) ExchangeError!Rewritten {
    var id_bytes: [2]u8 = undefined;
    net.entropy(&id_bytes);
    const id = std.mem.readInt(u16, &id_bytes, .big);
    var query_buf: [12 + 260 + 11]u8 = undefined;
    const query = upstreamQuery(id, askedOf(q), &query_buf);
    var answer_buf: [message_max]u8 = undefined;
    if (!tcp) {
        const answer = try askUdp(up, id, q, query, &answer_buf, deadline);
        if (readU16(answer, 2) & flag_tc == 0) return rewrite(q, id, answer, out) catch error.Malformed;
    }
    const answer = try askTcp(up, query, &answer_buf, deadline);
    // Cut over TCP as well: what it holds is not the whole answer, and none of it is given.
    if (readU16(answer, 2) & flag_tc != 0) return error.Malformed;
    return rewrite(q, id, answer, out) catch error.Malformed;
}

fn askUdp(up: Upstream, id: u16, q: *const Query, query: []const u8, buf: []u8, deadline: i64) ExchangeError![]const u8 {
    const fd = net.udpSocket(up.address, up.dial) catch return error.Unreachable;
    defer net.close(fd);
    var tries: u8 = 0;
    while (tries < up.tries) : (tries += 1) {
        net.sendTo(fd, query, up.address) catch return error.Unreachable;
        const try_deadline = @min(net.monotonicMs() + up.timeout_ms, deadline);
        while (true) {
            const left = leftOf(try_deadline) catch break;
            const got = net.recvFromOr(fd, buf, left, up.cancel) catch |err| switch (err) {
                error.TimedOut => break,
                error.Closed => return error.Unreachable,
            };
            // Only the resolver asked, with the id and the question asked: anything else is a
            // guess at them, and is dropped.
            if (!sameAddress(got.from, up.address)) continue;
            const answer = buf[0..got.n];
            const asked = askedOf(q);
            if (answer.len < 12 + asked.len or readU16(answer, 0) != id) continue;
            if (!sameQuestion(answer[12..][0..asked.len], asked)) continue;
            return answer;
        }
        if (net.monotonicMs() >= deadline) break;
    }
    return error.Unreachable;
}

fn askTcp(up: Upstream, query: []const u8, buf: []u8, deadline: i64) ExchangeError![]const u8 {
    var dial = up.dial;
    dial.cancel = up.cancel;
    const fd = net.connectTcpWith(up.address, leftOf(deadline) catch return error.Unreachable, dial) catch return error.Unreachable;
    var s: net.Stream = .{ .fd = fd, .cancel = up.cancel };
    defer s.end(false);
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(query.len), .big);
    s.writeAll(&len_buf, leftOf(deadline) catch return error.Unreachable) catch return error.Unreachable;
    s.writeAll(query, leftOf(deadline) catch return error.Unreachable) catch return error.Unreachable;
    readFull(&s, &len_buf, deadline) catch return error.Unreachable;
    const len = std.mem.readInt(u16, &len_buf, .big);
    if (len > buf.len) return error.Malformed;
    readFull(&s, buf[0..len], deadline) catch return error.Unreachable;
    return buf[0..len];
}

/// The milliseconds left until `deadline`, on the monotonic clock.
fn leftOf(deadline: i64) net.Error!i32 {
    const left = deadline - net.monotonicMs();
    if (left <= 0) return error.TimedOut;
    return @intCast(@min(left, std.math.maxInt(i32)));
}

/// Fills `buf` by `deadline`, on the monotonic clock, however the bytes come.
fn readFull(s: *net.Stream, buf: []u8, deadline: i64) net.Error!void {
    var got: usize = 0;
    while (got < buf.len) {
        const n = try s.read(buf[got..], try leftOf(deadline));
        if (n == 0) return error.Closed;
        got += n;
    }
}

fn sameAddress(a: net.Address, b: net.Address) bool {
    if (a.port != b.port) return false;
    return std.mem.eql(u8, &ResolvedCache.key(a), &ResolvedCache.key(b));
}

// ---- Answering a computer --------------------------------------------------------------------

/// What the resolver works with.
pub const Resolver = struct {
    policy: Policy,
    upstream: Upstream = .{},
    cache: *ResolvedCache,
    facts: ?Facts = null,
    /// The names looked up so far, by a hash, for `first-seen-host`. Cleared when nearly full: a
    /// host may then be told again, never missed.
    seen: [seen_max]u64 = @splat(0),
    seen_len: usize = 0,
    seen_mutex: c.pthread_mutex_t = .{},

    const seen_max = 4096;

    fn fact(r: *Resolver, name: []const u8, qtype: u16, outcome: Outcome) void {
        const f = r.facts orelse return;
        f.lookupFn(f.ptr, name, qtype, outcome);
    }

    fn firstSeen(r: *Resolver, name: []const u8) void {
        const f = r.facts orelse return;
        const h = std.hash.Wyhash.hash(0x51105eed, name) | 1;
        _ = c.pthread_mutex_lock(&r.seen_mutex);
        if (r.seen_len >= seen_max * 3 / 4) {
            r.seen = @splat(0);
            r.seen_len = 0;
        }
        var slot = h % seen_max;
        const fresh = while (true) : (slot = (slot + 1) % seen_max) {
            if (r.seen[slot] == h) break false;
            if (r.seen[slot] == 0) {
                r.seen[slot] = h;
                r.seen_len += 1;
                break true;
            }
        };
        _ = c.pthread_mutex_unlock(&r.seen_mutex);
        if (fresh) f.firstSeenFn(f.ptr, name);
    }

    /// The answer to the query `msg`, in `out`, which holds `message_max` bytes; null when it is
    /// not one to answer.
    pub fn answer(r: *Resolver, msg: []const u8, tcp: bool, out: []u8) ?[]const u8 {
        return r.answerBy(msg, tcp, out, net.monotonicMs() + r.upstream.budgetMs(), r.upstream.cancel);
    }

    /// `answer`, by `deadline` on the monotonic clock, its waits on the upstream ended as soon
    /// as `cancel` is readable.
    pub fn answerBy(r: *Resolver, msg: []const u8, tcp: bool, out: []u8, deadline: i64, cancel: net.Fd) ?[]const u8 {
        const q = parseQuery(msg) orelse return null;
        if (q.malformed) {
            r.fact("", 0, .malformed);
            return local(&q, rcode_formerr, out);
        }
        var q_mut = q;
        const name = q.name.text();
        if (q.opcode != 0) {
            r.fact(name, q.qtype, .refused);
            return local(&q, rcode_notimp, out);
        }
        // A closed computer looks nothing up, a name inside or not.
        const verdict: Lookup = switch (r.policy.lookupFn(r.policy.ptr, name)) {
            .refuse => {
                r.fact(name, q.qtype, .refused);
                return local(&q, rcode_refused, out);
            },
            .not_found => .not_found,
            .forward => .forward,
            .listed => .listed,
        };
        if (q.qclass != class_in or q.qtype == type_axfr or q.qtype == type_ixfr) {
            r.fact(name, q.qtype, .refused);
            return local(&q, rcode_refused, out);
        }
        // Names inside, and reverse lookups of addresses inside, are answered here in every mode;
        // in a limited computer, every name not on its lists.
        const not_listed = switch (verdict) {
            .not_found => true,
            .refuse, .forward, .listed => false,
        };
        if (name.len == 0 or policy.namesInside(name) or isPrivateReverse(name) or not_listed) {
            r.fact(name, q.qtype, .not_found);
            return local(&q, rcode_nxdomain, out);
        }
        // The keys that would hide the host's name in the handshake: never given.
        if (q.qtype == type_https or q.qtype == type_svcb) {
            r.fact(name, q.qtype, .empty);
            return local(&q, rcode_noerror, out);
        }
        // A limited computer's host is asked in one form: its name lowercase, a standard type.
        var canonical: [255 + 4]u8 = undefined;
        switch (verdict) {
            .listed => {
                if (!isStandardType(q.qtype)) {
                    r.fact(name, q.qtype, .empty);
                    return local(&q, rcode_noerror, out);
                }
                var wire: [255]u8 = undefined;
                const w = wireOf(name, &wire) orelse return local(&q, rcode_formerr, out);
                @memcpy(canonical[0..w.len], w);
                writeU16(&canonical, w.len, q.qtype);
                writeU16(&canonical, w.len + 2, q.qclass);
                q_mut.asked = canonical[0 .. w.len + 4];
            },
            .forward, .refuse, .not_found => {},
        }
        r.firstSeen(name);
        var up = r.upstream;
        up.cancel = cancel;
        const got = exchangeBy(up, &q_mut, tcp, out, deadline) catch {
            r.fact(name, q.qtype, .failed);
            return local(&q, rcode_servfail, out);
        };
        r.fact(name, q.qtype, .forwarded);
        // Too large for the computer over UDP: cut, and it asks again over TCP. None of its
        // addresses reached the computer, so none is remembered.
        if (!tcp and got.bytes.len > q.udp_size) {
            const cut = local(&q, got.rcode, out);
            writeU16(out, 2, readU16(cut, 2) | flag_tc);
            return cut;
        }
        // Remembered only once the answer that carries them is the one given.
        for (got.found[0..got.found_len]) |f| r.cache.put(f.address, name, f.ttl);
        return got.bytes;
    }
};

/// Looks `host` up for a connection the boundary opens itself, through Silo's upstream resolver,
/// IPv4 then IPv6, and returns the first address a connection may reach. A name written as an
/// address, a name inside and a reverse name are never asked. Nothing is remembered: what a
/// computer may connect to is only what Silo answered it (`ResolvedCache`). `no_answer` when the
/// resolver could not be reached, apart from a name that has no address.
pub fn resolveHost(up: Upstream, host: []const u8, port: u16) net.Resolved {
    if (!isHostNameText(host) or looksLikeAddress(host) or policy.namesInside(host) or isPrivateReverse(host)) return .not_found;
    var refused = false;
    var failed = false;
    var wire: [255]u8 = undefined;
    const w = wireOf(host, &wire) orelse return .not_found;
    for ([_]u16{ type_a, type_aaaa }) |qtype| {
        var q: Query = .{ .id = 0, .rd = true, .opcode = 0, .qtype = qtype, .qclass = class_in };
        var question: [255 + 4]u8 = undefined;
        @memcpy(question[0..w.len], w);
        writeU16(&question, w.len, qtype);
        writeU16(&question, w.len + 2, class_in);
        q.question = question[0 .. w.len + 4];
        const trimmed = std.mem.trimEnd(u8, host, ".");
        q.name.len = @intCast(trimmed.len);
        _ = std.ascii.lowerString(q.name.buf[0..trimmed.len], trimmed);
        var buf: [message_max]u8 = undefined;
        const got = exchange(up, &q, false, &buf) catch {
            failed = true;
            continue;
        };
        if (got.found_len > 0) {
            var a = got.found[0].address;
            a.port = port;
            return .{ .found = a };
        }
        if (got.denied > 0) refused = true;
    }
    if (refused) return .refused;
    if (failed) return .no_answer;
    return .not_found;
}

// ---- The server on loopback ------------------------------------------------------------------

const Pair = struct { udp: net.Fd, tcp: net.Fd, port: u16 };

/// Binds TCP and UDP on `127.0.0.1` on the same ephemeral port. TCP is bound first so the
/// kernel avoids active TCP listeners and TIME_WAIT sockets; colliding ports are held until
/// return so each retry gets a fresh port.
fn bindLoopbackPair() !Pair {
    var held: [32]net.Fd = undefined;
    var held_len: usize = 0;
    defer for (held[0..held_len]) |fd| net.close(fd);
    while (held_len < held.len) {
        const tcp = try net.listenTcp(net.Address.loopback(0));
        const port = net.boundPort(tcp);
        if (port == 0) {
            held[held_len] = tcp;
            held_len += 1;
            continue;
        }
        const udp = net.listenUdp(net.Address.loopback(port)) catch |err| switch (err) {
            error.ListenFailed => {
                held[held_len] = tcp;
                held_len += 1;
                continue;
            },
        };
        return .{ .udp = udp, .tcp = tcp, .port = port };
    }
    return error.ListenFailed;
}

/// Silo's resolver on `127.0.0.1`, over UDP and TCP on one port: the address the network stack
/// is given as its `-dns-upstream`.
pub const Server = struct {
    resolver: *Resolver,
    udp: net.Fd = -1,
    tcp: net.Fd = -1,
    port: u16 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    udp_inflight: std.atomic.Value(u32) = .init(0),
    tcp_workers: net.Workers(tcp_max) = .{},
    udp_thread: ?std.Thread = null,
    tcp_thread: ?std.Thread = null,
    /// Its write end is closed when the server stops: every wait of every query, on the computer
    /// or on the upstream, ends at once.
    cancel_pipe: [2]net.Fd = .{ -1, -1 },
    /// Tests only: the TCP loop's thread cannot be started, and this runs just before it is tried.
    test_no_tcp_thread: bool = false,
    test_before_tcp_thread: ?*const fn (s: *Server) void = null,
    /// Tests only: a UDP worker waits this long after its answer, before it ends.
    test_answer_hold_ms: u32 = 0,

    /// Queries over UDP answered at once; past it a query is dropped, and the computer asks
    /// again. TCP connections have a limit of their own, so slow ones never hold UDP's places.
    const udp_max = 64;
    const tcp_max = 16;
    /// How long one query over TCP may take, from its first byte to the last of its answer.
    const tcp_message_ms = 10_000;
    const poll_ms = 200;

    pub fn start(s: *Server) !void {
        if (c.pipe(&s.cancel_pipe) != 0) return error.NoPipe;
        errdefer for (&s.cancel_pipe) |*fd| {
            if (fd.* >= 0) net.close(fd.*);
            fd.* = -1;
        };
        const pair = try bindLoopbackPair();
        // Not blocking: a connection gone between `poll` and `accept` does not hold the loop.
        net.setNonBlocking(pair.tcp) catch {
            net.close(pair.tcp);
            net.close(pair.udp);
            return error.ListenFailed;
        };
        s.udp = pair.udp;
        s.tcp = pair.tcp;
        s.port = pair.port;
        errdefer s.closeSockets();
        s.udp_thread = try std.Thread.spawn(.{}, udpLoop, .{s});
        if (builtin.is_test) {
            if (s.test_before_tcp_thread) |f| f(s);
        }
        const spawned = if (builtin.is_test and s.test_no_tcp_thread) error.SystemResources else std.Thread.spawn(.{}, tcpLoop, .{s});
        s.tcp_thread = spawned catch |err| {
            // As `stop` does: every wait ends, the UDP loop is joined and each query it took has
            // been answered, before the sockets and the pipe are closed.
            s.stopping.store(true, .release);
            net.close(s.cancel_pipe[1]);
            s.cancel_pipe[1] = -1;
            if (s.udp_thread) |t| t.join();
            s.udp_thread = null;
            while (s.udp_inflight.load(.acquire) > 0) {
                var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
                _ = c.nanosleep(&ts, null);
            }
            return err;
        };
    }

    pub fn address(s: *const Server) net.Address {
        return net.Address.loopback(s.port);
    }

    /// Stops both loops, cuts every TCP connection, and waits for every query under way to end.
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        net.close(s.cancel_pipe[1]);
        if (s.udp_thread) |t| t.join();
        if (s.tcp_thread) |t| t.join();
        s.udp_thread = null;
        s.tcp_thread = null;
        s.tcp_workers.cancel();
        s.tcp_workers.wait();
        while (s.udp_inflight.load(.acquire) > 0) {
            var ts: c.timespec = .{ .sec = 0, .nsec = 5_000_000 };
            _ = c.nanosleep(&ts, null);
        }
        net.close(s.cancel_pipe[0]);
        s.cancel_pipe = .{ -1, -1 };
        s.closeSockets();
    }

    fn closeSockets(s: *Server) void {
        if (s.udp >= 0) net.close(s.udp);
        if (s.tcp >= 0) net.close(s.tcp);
        s.udp = -1;
        s.tcp = -1;
    }

    fn takeUdp(s: *Server) bool {
        if (s.udp_inflight.fetchAdd(1, .acq_rel) >= udp_max) {
            _ = s.udp_inflight.fetchSub(1, .acq_rel);
            return false;
        }
        return true;
    }

    const Datagram = struct { s: *Server, from: net.Address, len: usize, buf: [message_max]u8 };

    fn udpLoop(s: *Server) void {
        var buf: [message_max]u8 = undefined;
        while (!s.stopping.load(.acquire)) {
            const got = net.recvFromOr(s.udp, &buf, poll_ms, s.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            if (!s.takeUdp()) continue;
            const d = std.heap.page_allocator.create(Datagram) catch {
                _ = s.udp_inflight.fetchSub(1, .acq_rel);
                continue;
            };
            d.* = .{ .s = s, .from = got.from, .len = got.n, .buf = undefined };
            @memcpy(d.buf[0..got.n], buf[0..got.n]);
            const t = std.Thread.spawn(.{}, answerDatagram, .{d}) catch {
                std.heap.page_allocator.destroy(d);
                _ = s.udp_inflight.fetchSub(1, .acq_rel);
                continue;
            };
            t.detach();
        }
    }

    fn answerDatagram(d: *Datagram) void {
        const s = d.s;
        defer {
            std.heap.page_allocator.destroy(d);
            _ = s.udp_inflight.fetchSub(1, .acq_rel);
        }
        var out: [message_max]u8 = undefined;
        const deadline = net.monotonicMs() + s.resolver.upstream.budgetMs();
        const reply = s.resolver.answerBy(d.buf[0..d.len], false, &out, deadline, s.cancel_pipe[0]) orelse return;
        if (builtin.is_test and s.test_answer_hold_ms > 0) {
            var ts: c.timespec = .{ .sec = 0, .nsec = @as(c_long, s.test_answer_hold_ms) * 1_000_000 };
            _ = c.nanosleep(&ts, null);
        }
        // A computer that is gone asks again, or not: nothing to do.
        net.sendTo(s.udp, reply, d.from) catch |err| switch (err) {
            error.Closed, error.TimedOut => {},
        };
    }

    fn tcpLoop(s: *Server) void {
        while (!s.stopping.load(.acquire)) {
            net.waitOr(s.tcp, true, poll_ms, s.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const fd = net.accept(s.tcp) orelse continue;
            const slot = s.tcp_workers.take(fd, tcp_max) orelse {
                net.close(fd);
                continue;
            };
            const t = std.Thread.spawn(.{}, answerStream, .{ s, fd, slot }) catch {
                net.close(fd);
                s.tcp_workers.release(slot);
                continue;
            };
            t.detach();
        }
    }

    fn answerStream(s: *Server, fd: net.Fd, slot: usize) void {
        var stream: net.Stream = .{ .fd = fd, .cancel = s.cancel_pipe[0] };
        defer {
            stream.end(false);
            s.tcp_workers.release(slot);
        }
        const bufs = std.heap.page_allocator.alloc(u8, 2 * message_max) catch return;
        defer std.heap.page_allocator.free(bufs);
        const in = bufs[0..message_max];
        const out = bufs[message_max..];
        while (!s.stopping.load(.acquire)) {
            const deadline = net.monotonicMs() + tcp_message_ms;
            var len_buf: [2]u8 = undefined;
            readFull(&stream, &len_buf, deadline) catch return;
            const len = std.mem.readInt(u16, &len_buf, .big);
            readFull(&stream, in[0..len], deadline) catch return;
            // One deadline from the first byte of the query to the last of the answer.
            const reply = s.resolver.answerBy(in[0..len], true, out, deadline, s.cancel_pipe[0]) orelse return;
            std.mem.writeInt(u16, &len_buf, @intCast(reply.len), .big);
            stream.writeAll(&len_buf, leftOf(deadline) catch return) catch return;
            stream.writeAll(reply, leftOf(deadline) catch return) catch return;
        }
    }
};

// ---- Tests -----------------------------------------------------------------------------------

const testing = std.testing;
const config = @import("config.zig");

/// A query for `name` of `qtype`, with an OPT record when `opt`.
fn testQuery(id: u16, name: []const u8, qtype: u16, opt: bool, out: []u8) []const u8 {
    var wire: [255]u8 = undefined;
    // No name: an empty message, which no reader takes for a query.
    const w = wireOf(name, &wire) orelse return out[0..0];
    writeU16(out, 0, id);
    writeU16(out, 2, flag_rd);
    writeU16(out, 4, 1);
    writeU16(out, 6, 0);
    writeU16(out, 8, 0);
    writeU16(out, 10, if (opt) 1 else 0);
    @memcpy(out[12..][0..w.len], w);
    var n = 12 + w.len;
    writeU16(out, n, qtype);
    writeU16(out, n + 2, class_in);
    n += 4;
    if (opt) n += writeOpt(out[n..]);
    return out[0..n];
}

/// A resolver upstream on loopback that answers every name with a public and a private address,
/// an `HTTPS` record, a record of another name, and an `SVCB` record in the additional section;
/// `cname.*` as an alias of `real.example.net`; `missing.*` with "no such name"; `private.*` with
/// private addresses only. It notes every name it is asked.
const MockUpstream = struct {
    udp: net.Fd = -1,
    tcp: net.Fd = -1,
    port: u16 = 0,
    /// Over UDP it answers with the answer cut (TC), so the asker comes back over TCP.
    cut_udp: bool = false,
    /// Over TCP too, it says its answer is cut, and gives it all the same.
    cut_tcp: bool = false,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: c.pthread_mutex_t = .{},
    names: [512][254]u8 = undefined,
    name_lens: [512]u8 = undefined,
    /// Each name as it came, its case kept.
    raw: [512][254]u8 = undefined,
    asked: usize = 0,
    udp_thread: ?std.Thread = null,
    tcp_thread: ?std.Thread = null,

    fn start(m: *MockUpstream) !void {
        const pair = try bindLoopbackPair();
        m.udp = pair.udp;
        m.tcp = pair.tcp;
        m.port = pair.port;
        errdefer {
            net.close(m.udp);
            net.close(m.tcp);
            m.udp = -1;
            m.tcp = -1;
        }
        m.udp_thread = try std.Thread.spawn(.{}, udpLoop, .{m});
        errdefer {
            m.stopping.store(true, .release);
            if (m.udp_thread) |t| t.join();
            m.udp_thread = null;
        }
        m.tcp_thread = try std.Thread.spawn(.{}, tcpLoop, .{m});
    }

    fn stop(m: *MockUpstream) void {
        m.stopping.store(true, .release);
        if (m.udp_thread) |t| t.join();
        if (m.tcp_thread) |t| t.join();
        net.close(m.udp);
        net.close(m.tcp);
    }

    fn upstream(m: *const MockUpstream) Upstream {
        return .{ .address = net.Address.loopback(m.port), .dial = .{ .test_unchecked = true }, .timeout_ms = 1000, .tries = 1 };
    }

    fn count(m: *MockUpstream) usize {
        _ = c.pthread_mutex_lock(&m.mutex);
        defer _ = c.pthread_mutex_unlock(&m.mutex);
        return m.asked;
    }

    fn askedFor(m: *MockUpstream, i: usize) []const u8 {
        return m.names[i][0..m.name_lens[i]];
    }

    fn note(m: *MockUpstream, name: []const u8, question: []const u8) void {
        _ = c.pthread_mutex_lock(&m.mutex);
        defer _ = c.pthread_mutex_unlock(&m.mutex);
        const i = m.asked % m.names.len;
        @memcpy(m.names[i][0..name.len], name);
        // The labels as sent, joined by dots.
        var n: usize = 0;
        var at: usize = 0;
        while (at < question.len and question[at] != 0 and n < 254) {
            const l = question[at];
            if (n > 0) {
                m.raw[i][n] = '.';
                n += 1;
            }
            const take = @min(l, 254 - n);
            @memcpy(m.raw[i][n..][0..take], question[at + 1 ..][0..take]);
            n += take;
            at += 1 + l;
        }
        m.name_lens[i] = @intCast(name.len);
        m.asked += 1;
    }

    fn rr(w: *Writer, owner_ptr: u16, rtype: u16, ttl: u32, rdata: []const u8) void {
        w.int16(owner_ptr);
        w.int16(rtype);
        w.int16(class_in);
        w.int32(ttl);
        w.int16(@intCast(rdata.len));
        w.bytes(rdata);
    }

    fn reply(m: *MockUpstream, msg: []const u8, out: []u8) ?[]const u8 {
        const q = parseQuery(msg) orelse return null;
        if (q.malformed) return null;
        m.note(q.name.text(), q.question);
        const name = q.name.text();
        var w: Writer = .{ .out = out };
        w.int16(q.id);
        const missing = std.mem.startsWith(u8, name, "missing.");
        w.int16(flag_qr | flag_rd | flag_ra | @as(u16, if (missing) rcode_nxdomain else 0));
        w.int16(1);
        const counts_at = w.n;
        w.int16(0);
        w.int16(0);
        w.int16(0);
        w.bytes(q.question);
        const qname_ptr: u16 = 0xc000 | 12;
        var an: u16 = 0;
        var ns: u16 = 0;
        var ar: u16 = 0;
        if (missing) {
            // SOA: names compressed against the question.
            var soa: [2 + 2 + 20]u8 = undefined;
            writeU16(&soa, 0, qname_ptr);
            writeU16(&soa, 2, qname_ptr);
            @memset(soa[4..], 0);
            rr(&w, qname_ptr, type_soa, 900, &soa);
            ns += 1;
        } else if (std.mem.startsWith(u8, name, "cname.")) {
            const cname_rdata_at = w.n + 12;
            rr(&w, qname_ptr, type_cname, 300, "\x04real\x07example\x03net\x00");
            rr(&w, 0xc000 | @as(u16, @intCast(cname_rdata_at)), type_a, 300, &.{ 93, 184, 216, 35 });
            an += 2;
        } else if (std.mem.startsWith(u8, name, "private.")) {
            if (q.qtype == type_aaaa) {
                rr(&w, qname_ptr, type_aaaa, 300, &.{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 });
                rr(&w, qname_ptr, type_aaaa, 300, &.{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0, 10, 0, 0, 1 });
                an += 2;
            } else {
                rr(&w, qname_ptr, type_a, 300, &.{ 10, 0, 0, 5 });
                rr(&w, qname_ptr, type_a, 300, &.{ 169, 254, 169, 254 });
                rr(&w, qname_ptr, type_a, 300, &.{ 198, 18, 0, 1 });
                an += 3;
            }
        } else if (std.mem.startsWith(u8, name, "many.") and q.qtype == type_a) {
            // Forty public addresses.
            for (0..40) |i| rr(&w, qname_ptr, type_a, 300, &.{ 93, 184, 217, @intCast(i + 1) });
            an += 40;
        } else if (std.mem.startsWith(u8, name, "v6only.") and q.qtype == type_a) {
            // No IPv4 address.
        } else if (q.qtype == type_aaaa) {
            rr(&w, qname_ptr, type_aaaa, 300, &.{ 0x26, 0x06, 0x28, 0, 2, 0x20, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1 });
            rr(&w, qname_ptr, type_aaaa, 300, &.{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 });
            an += 2;
        } else {
            rr(&w, qname_ptr, type_a, 99999, &.{ 93, 184, 216, 34 });
            rr(&w, qname_ptr, type_a, 300, &.{ 10, 0, 0, 5 });
            rr(&w, qname_ptr, type_https, 300, "\x00\x01\x00\x00\x05\x00\x04ECH!");
            // A record of a name nobody asked.
            w.bytes("\x04evil\x07example\x00");
            w.int16(type_a);
            w.int16(class_in);
            w.int32(300);
            w.int16(4);
            w.bytes(&.{ 1, 2, 3, 4 });
            an += 4;
            rr(&w, qname_ptr, type_svcb, 300, "\x00\x01\x00");
            rr(&w, qname_ptr, type_a, 300, &.{ 192, 168, 1, 1 });
            ar += 2;
        }
        writeU16(out, counts_at, an);
        writeU16(out, counts_at + 2, ns);
        writeU16(out, counts_at + 4, ar);
        return out[0..w.n];
    }

    fn udpLoop(m: *MockUpstream) void {
        var buf: [message_max]u8 = undefined;
        var out: [message_max]u8 = undefined;
        while (!m.stopping.load(.acquire)) {
            const got = net.recvFrom(m.udp, &buf, 50) catch continue;
            const answer = m.reply(buf[0..got.n], &out) orelse continue;
            if (m.cut_udp) {
                // The header and the question, and TC.
                const q = parseQuery(buf[0..got.n]) orelse continue;
                writeU16(&out, 2, readU16(&out, 2) | flag_tc);
                writeU16(&out, 6, 0);
                writeU16(&out, 8, 0);
                writeU16(&out, 10, 0);
                net.sendTo(m.udp, out[0 .. 12 + q.question.len], got.from) catch |err| switch (err) {
                    error.Closed, error.TimedOut => {},
                };
                continue;
            }
            net.sendTo(m.udp, answer, got.from) catch |err| switch (err) {
                error.Closed, error.TimedOut => {},
            };
        }
    }

    fn tcpLoop(m: *MockUpstream) void {
        var in: [message_max]u8 = undefined;
        var out: [message_max]u8 = undefined;
        while (!m.stopping.load(.acquire)) {
            net.wait(m.tcp, true, 50) catch continue;
            const fd = net.accept(m.tcp) orelse continue;
            var s: net.Stream = .{ .fd = fd };
            defer s.end(false);
            var len_buf: [2]u8 = undefined;
            readFull(&s, &len_buf, net.monotonicMs() + 1000) catch continue;
            const len = std.mem.readInt(u16, &len_buf, .big);
            readFull(&s, in[0..len], net.monotonicMs() + 1000) catch continue;
            const answer = m.reply(in[0..len], &out) orelse continue;
            if (m.cut_tcp) writeU16(&out, 2, readU16(&out, 2) | flag_tc);
            std.mem.writeInt(u16, &len_buf, @intCast(answer.len), .big);
            s.writeAll(&len_buf, 1000) catch continue;
            s.writeAll(answer, 1000) catch continue;
        }
    }
};

/// A policy read from a configuration's text, as the boundary's own is.
const TestPolicy = struct {
    cfg: config.Config,

    fn init(text: []const u8) !TestPolicy {
        return .{ .cfg = try config.parse(testing.allocator, text) };
    }
    fn deinit(p: *TestPolicy) void {
        p.cfg.deinit();
    }
    fn lookup(ptr: *anyopaque, name: []const u8) Lookup {
        const p: *TestPolicy = @ptrCast(@alignCast(ptr));
        return policy.lookupBy(&p.cfg, name);
    }
    fn of(p: *TestPolicy) Policy {
        return .{ .ptr = p, .lookupFn = lookup };
    }
};

const TestFacts = struct {
    lookups: usize = 0,
    first_seen: usize = 0,
    last_first_seen: [254]u8 = undefined,
    last_len: usize = 0,

    fn lookup(ptr: *anyopaque, _: []const u8, _: u16, _: Outcome) void {
        const f: *TestFacts = @ptrCast(@alignCast(ptr));
        f.lookups += 1;
    }
    fn seen(ptr: *anyopaque, name: []const u8) void {
        const f: *TestFacts = @ptrCast(@alignCast(ptr));
        f.first_seen += 1;
        @memcpy(f.last_first_seen[0..name.len], name);
        f.last_len = name.len;
    }
    fn of(f: *TestFacts) Facts {
        return .{ .ptr = f, .lookupFn = lookup, .firstSeenFn = seen };
    }
};

/// The rcode, the count of answers, and whether any record of `rtype` is in the answer.
const Read = struct {
    rcode: u4,
    an: u16,
    ns: u16,
    ar: u16,
    tc: bool,
    addresses: [8]net.Address = undefined,
    n_addresses: usize = 0,
    types: [16]u16 = undefined,
    n_types: usize = 0,

    fn of(msg: []const u8) !Read {
        try testing.expect(msg.len >= 12);
        const flags = readU16(msg, 2);
        try testing.expect(flags & flag_qr != 0);
        var r: Read = .{ .rcode = @intCast(flags & 0xf), .an = readU16(msg, 6), .ns = readU16(msg, 8), .ar = readU16(msg, 10), .tc = flags & flag_tc != 0 };
        var name: [255]u8 = undefined;
        var at = (readWireName(msg, 12, &name) orelse return error.TestUnexpectedResult).end + 4;
        for (0..@as(usize, r.an) + r.ns + r.ar) |_| {
            at = (readWireName(msg, at, &name) orelse return error.TestUnexpectedResult).end;
            const t = readU16(msg, at);
            const len = readU16(msg, at + 8);
            if (r.n_types < r.types.len) {
                r.types[r.n_types] = t;
                r.n_types += 1;
            }
            if (t == type_a and r.n_addresses < r.addresses.len) {
                r.addresses[r.n_addresses] = .{ .ip = @bitCast(msg[at + 10 ..][0..4].*), .port = 0 };
                r.n_addresses += 1;
            }
            at += 10 + len;
        }
        try testing.expectEqual(msg.len, at);
        return r;
    }

    fn has(r: *const Read, t: u16) bool {
        return std.mem.findScalar(u16, r.types[0..r.n_types], t) != null;
    }
};

test "a closed computer's lookups are refused, and nothing is asked of any server" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"closed","allow":["github.com"],"roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    for ([_][]const u8{ "github.com", "example.com", "printer.local", "1.1.168.192.in-addr.arpa" }) |name| {
        const a = try Read.of(r.answer(testQuery(7, name, type_a, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_refused, a.rcode);
        try testing.expectEqual(@as(u16, 0), a.an);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());
}

test "a limited computer's names not on its lists never leave the Mac" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"read":["registry.npmjs.org"],"roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // Data carried in a name, a name inside, a single label, reverse lookups, a name on no list.
    for ([_][]const u8{
        "c2VjcmV0.attacker.example", "printer.local",                                                            "router",      "nas.home.arpa",
        "1.1.168.192.in-addr.arpa",  "8.8.8.8.in-addr.arpa",                                                     "example.com", "sub.github.com",
        "github.com.evil.example",   "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.ip6.arpa",
    }) |name| {
        for ([_]u16{ type_a, type_aaaa, 16, type_https }) |qtype| {
            const a = try Read.of(r.answer(testQuery(9, name, qtype, true, &qbuf), false, &out).?);
            try testing.expectEqual(rcode_nxdomain, a.rcode);
            try testing.expectEqual(@as(u16, 0), a.an);
        }
    }
    // The keys that would hide a listed host's name: an empty answer, asked of nobody.
    for ([_]u16{ type_https, type_svcb }) |qtype| {
        const a = try Read.of(r.answer(testQuery(10, "github.com", qtype, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_noerror, a.rcode);
        try testing.expectEqual(@as(u16, 0), a.an);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());

    // A listed host is asked, its case kept, and the answer keeps only its public address.
    const a = try Read.of(r.answer(testQuery(11, "GitHub.com.", type_a, true, &qbuf), false, &out).?);
    try testing.expectEqual(@as(usize, 1), mock.count());
    try testing.expectEqualStrings("github.com", mock.askedFor(0));
    try testing.expectEqual(rcode_noerror, a.rcode);
    try testing.expectEqual(@as(u16, 1), a.an);
    try testing.expectEqual(@as(u16, 1), a.ar); // Silo's own OPT, nothing else.
    try testing.expect(!a.has(type_https) and !a.has(type_svcb));
    try testing.expectEqual(net.ipv4(93, 184, 216, 34), a.addresses[0].ip);
    try testing.expect(cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 443 }, "github.com"));
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 443 }, "example.com"));
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(10, 0, 0, 5), .port = 443 }, "github.com"));
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(1, 2, 3, 4), .port = 443 }, "github.com"));
    // Read hosts are listed too.
    _ = r.answer(testQuery(12, "registry.npmjs.org", type_a, false, &qbuf), false, &out).?;
    try testing.expectEqual(@as(usize, 2), mock.count());
}

test "an open computer's public names are asked, names inside and private reverse lookups are not" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"open","roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var facts: TestFacts = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache, .facts = facts.of() };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    for ([_][]const u8{ "printer.local", "router", "4.1.168.192.in-addr.arpa", "254.169.254.169.in-addr.arpa", "10.in-addr.arpa", "1.0.0.127.in-addr.arpa" }) |name| {
        const a = try Read.of(r.answer(testQuery(1, name, type_ptr, false, &qbuf), false, &out).?);
        try testing.expectEqual(rcode_nxdomain, a.rcode);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());
    // A public name: asked, its HTTPS, SVCB, private and unasked records left out.
    const a = try Read.of(r.answer(testQuery(2, "example.com", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(@as(u16, 1), a.an);
    try testing.expectEqual(@as(u16, 0), a.ar);
    try testing.expect(!a.has(type_https) and !a.has(type_svcb));
    // An alias: the CNAME and its target's address, the names written whole.
    const b = try Read.of(r.answer(testQuery(3, "cname.example.org", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(@as(u16, 2), b.an);
    try testing.expect(b.has(type_cname));
    try testing.expect(cache.allows(.{ .ip = net.ipv4(93, 184, 216, 35), .port = 0 }, "cname.example.org"));
    // No such name: its SOA kept, whole.
    const m = try Read.of(r.answer(testQuery(4, "missing.example.org", type_a, false, &qbuf), false, &out).?);
    try testing.expectEqual(rcode_nxdomain, m.rcode);
    try testing.expectEqual(@as(u16, 1), m.ns);
    // A public address's reverse lookup is asked.
    _ = r.answer(testQuery(5, "8.8.8.8.in-addr.arpa", type_ptr, false, &qbuf), false, &out).?;
    try testing.expectEqual(@as(usize, 4), mock.count());
    // Each name is first seen once.
    _ = r.answer(testQuery(6, "example.com", type_aaaa, false, &qbuf), false, &out).?;
    try testing.expectEqual(@as(usize, 4), facts.first_seen);
    try testing.expectEqual(@as(usize, 11), facts.lookups);
}

test "the resolver answers over UDP and TCP on loopback, and asks again over TCP when cut" {
    var mock: MockUpstream = .{ .cut_udp = true };
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"roots":"r"}
    );
    defer p.deinit();
    var cache: ResolvedCache = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
    var server: Server = .{ .resolver = &r };
    try server.start();
    defer server.stop();

    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // Over UDP: the upstream's cut answer is asked again over TCP, and the whole answer given.
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    try net.sendTo(fd, testQuery(21, "github.com", type_a, false, &qbuf), server.address());
    const got = try net.recvFrom(fd, &out, 3000);
    const a = try Read.of(out[0..got.n]);
    try testing.expectEqual(@as(u16, 21), readU16(&out, 0));
    try testing.expectEqual(@as(u16, 1), a.an);
    // An unlisted name, never asked.
    try net.sendTo(fd, testQuery(22, "leak.attacker.example", type_a, false, &qbuf), server.address());
    const got2 = try net.recvFrom(fd, &out, 3000);
    try testing.expectEqual(rcode_nxdomain, (try Read.of(out[0..got2.n])).rcode);

    // Over TCP.
    const tfd = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
    var s: net.Stream = .{ .fd = tfd };
    defer s.end(false);
    const q = testQuery(23, "github.com", type_a, false, &qbuf);
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(q.len), .big);
    try s.writeAll(&len_buf, 1000);
    try s.writeAll(q, 1000);
    try readFull(&s, &len_buf, net.monotonicMs() + 3000);
    const len = std.mem.readInt(u16, &len_buf, .big);
    try readFull(&s, out[0..len], net.monotonicMs() + 3000);
    try testing.expectEqual(@as(u16, 1), (try Read.of(out[0..len])).an);
    // Over UDP, cut, then over TCP; then once over TCP, as the computer asked.
    try testing.expectEqual(@as(usize, 3), mock.count());
}

test "the boundary's own lookups: addresses in other notations are never asked, private answers refused" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var cache: ResolvedCache = .{};
    for ([_][]const u8{ "127.1", "2130706433", "0x7f.1", "0x7f000001", "2852039166", "0251.0376.0251.0376", "10.1", "0.0.0.0", "0", "printer.local", "router", "a..b", "x y.com" }) |name| {
        try testing.expect(resolveHost(mock.upstream(), name, 443) == .not_found);
    }
    try testing.expectEqual(@as(usize, 0), mock.count());
    switch (resolveHost(mock.upstream(), "api.example.com", 443)) {
        .found => |a| {
            try testing.expectEqual(net.ipv4(93, 184, 216, 34), a.ip);
            try testing.expectEqual(@as(u16, 443), a.port);
        },
        else => return error.TestUnexpectedResult,
    }
    // No IPv4 address: the IPv6 one.
    switch (resolveHost(mock.upstream(), "v6only.example.com", 443)) {
        .found => |a| try testing.expect(a.ip6 != null),
        else => return error.TestUnexpectedResult,
    }
    // Every address private, cloud metadata, fake-IP or NAT64: refused, and none remembered.
    switch (resolveHost(mock.upstream(), "private.example.com", 443)) {
        .refused => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(10, 0, 0, 5), .port = 0 }, "private.example.com"));
    switch (resolveHost(mock.upstream(), "missing.example.com", 443)) {
        .not_found => {},
        else => return error.TestUnexpectedResult,
    }
}

test "reverse names Silo answers itself" {
    for ([_][]const u8{ "1.1.168.192.in-addr.arpa", "5.0.0.10.in-addr.arpa", "1.0.0.127.in-addr.arpa", "in-addr.arpa", "10.in-addr.arpa", "x.1.1.1.in-addr.arpa", "1.1.1.1.1.in-addr.arpa", "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.e.f.ip6.arpa", "0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.d.f.ip6.arpa", "ip6.arpa", "f.ip6.arpa" }) |n| {
        try testing.expect(isPrivateReverse(n));
    }
    for ([_][]const u8{ "8.8.8.8.in-addr.arpa", "1.1.1.1.in-addr.arpa", "1.1.1.1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.7.4.6.0.6.2.ip6.arpa", "example.com" }) |n| {
        try testing.expect(!isPrivateReverse(n));
    }
}

test "the bounded cache keeps what ends last and forgets what has ended" {
    var cache: ResolvedCache = .{};
    for (0..ResolvedCache.capacity + 10) |i| {
        cache.put(.{ .ip = net.ipv4(8, 8, @intCast(i >> 8), @intCast(i & 0xff)), .port = 0 }, "a.example", @intCast(i));
    }
    try testing.expectEqual(@as(usize, ResolvedCache.capacity), cache.len);
    // The latest is kept; one address and host given the same address twice is one entry.
    try testing.expect(cache.allows(.{ .ip = net.ipv4(8, 8, 4, 9), .port = 0 }, "A.EXAMPLE"));
    cache.put(.{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 }, "b.example", 5);
    cache.put(.{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 }, "b.example", 5);
    var same: usize = 0;
    for (cache.entries[0..cache.len]) |e| {
        if (std.mem.eql(u8, e.hostText(), "b.example")) same += 1;
    }
    try testing.expectEqual(@as(usize, 1), same);
    // Ended: no longer allowed.
    for (cache.entries[0..cache.len]) |*e| e.expires_ms = net.monotonicMs() - 1;
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 }, "b.example"));
}

test "model: whatever the policy and the name, a limited computer's upstream hears only listed names" {
    // Random policies and lookups against a reference: after every lookup, the answer's code is
    // the one the reference gives, the upstream was asked exactly when the reference says, and
    // no name the policy in force does not list has ever reached it.
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var prng = std.Random.DefaultPrng.init(20261203);
    const rand = prng.random();
    const hosts = [_][]const u8{ "github.com", "pypi.org", "api.example.com", "registry.npmjs.org" };
    const others = [_][]const u8{ "c2VjcmV0.attacker.example", "example.com", "sub.github.com", "github.com.evil.example", "printer.local", "router", "x.internal", "1.1.168.192.in-addr.arpa", "8.8.8.8.in-addr.arpa", "nas.home.arpa", "pypi.org.local", "a.localhost" };
    const modes = [_][]const u8{ "open", "limited", "closed" };
    var cache: ResolvedCache = .{};
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    var steps: usize = 0;
    for (0..60) |_| {
        const mode = modes[rand.uintLessThan(usize, modes.len)];
        var listed: [hosts.len]bool = undefined;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.print(testing.allocator, "{{\"computer\":\"c1\",\"mode\":\"{s}\",\"roots\":\"r\",\"allow\":[", .{mode});
        var first = true;
        for (hosts, &listed) |h, *l| {
            l.* = rand.boolean();
            if (!l.*) continue;
            try text.print(testing.allocator, "{s}\"{s}\"", .{ if (first) "" else ",", h });
            first = false;
        }
        try text.appendSlice(testing.allocator, "]}");
        var p = try TestPolicy.init(text.items);
        defer p.deinit();
        var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = &cache };
        for (0..20) |_| {
            steps += 1;
            const pick = rand.uintLessThan(usize, hosts.len + others.len);
            const base = if (pick < hosts.len) hosts[pick] else others[pick - hosts.len];
            var name_buf: [260]u8 = undefined;
            // Any case, and sometimes the last dot.
            for (base, 0..) |ch, i| name_buf[i] = if (rand.boolean()) std.ascii.toUpper(ch) else ch;
            var len = base.len;
            if (rand.boolean()) {
                name_buf[len] = '.';
                len += 1;
            }
            const qtypes = [_]u16{ type_a, type_aaaa, type_https, type_svcb, 16, type_ptr, 1000, 255 };
            const qtype = qtypes[rand.uintLessThan(usize, qtypes.len)];
            const is_listed = pick < hosts.len and listed[pick];
            const inside = policy.namesInside(base) or isPrivateReverse(base);
            // The reference.
            const want_rcode: u4, const want_asked: bool = if (std.mem.eql(u8, mode, "closed"))
                .{ rcode_refused, false }
            else if (inside or (std.mem.eql(u8, mode, "limited") and !is_listed))
                .{ rcode_nxdomain, false }
            else if (qtype == type_https or qtype == type_svcb)
                .{ rcode_noerror, false }
            else if (std.mem.eql(u8, mode, "limited") and !isStandardType(qtype))
                .{ rcode_noerror, false }
            else
                .{ rcode_noerror, true };
            const before = mock.count();
            const a = try Read.of(r.answer(testQuery(@intCast(steps & 0xffff), name_buf[0..len], qtype, rand.boolean(), &qbuf), false, &out).?);
            try testing.expectEqual(want_rcode, a.rcode);
            try testing.expectEqual(@as(usize, if (want_asked) 1 else 0), mock.count() - before);
            try testing.expect(!a.has(type_https) and !a.has(type_svcb));
            if (want_asked) {
                try testing.expect(std.ascii.eqlIgnoreCase(base, mock.askedFor(before % mock.names.len)));
                if (std.mem.eql(u8, mode, "limited")) {
                    try testing.expect(is_listed);
                    // In one form only: what the program wrote in its name's case is not sent.
                    try testing.expectEqualStrings(base, mock.raw[before % mock.names.len][0..base.len]);
                }
            }
        }
    }
    try testing.expect(steps == 1200);
}

test "an upstream answer cut or garbled anywhere is refused, never read past its end" {
    var mock: MockUpstream = .{};
    var qbuf: [512]u8 = undefined;
    const query = testQuery(0x4242, "example.com", type_a, true, &qbuf);
    const q = parseQuery(query).?;
    var good_buf: [message_max]u8 = undefined;
    const good = mock.reply(query, &good_buf).?;
    var out: [message_max]u8 = undefined;
    _ = try rewrite(&q, 0x4242, good, &out);
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var bad: [message_max]u8 = undefined;
    for (0..20_000) |i| {
        const len = if (i % 3 == 0) rand.uintLessThan(usize, good.len + 1) else good.len;
        @memcpy(bad[0..len], good[0..len]);
        for (0..rand.uintLessThan(usize, 4)) |_| {
            if (len == 0) break;
            bad[rand.uintLessThan(usize, len)] = rand.int(u8);
        }
        if (rewrite(&q, 0x4242, bad[0..len], &out)) |r| {
            // Whatever is kept reads back as a whole message with no address inside.
            const back = try Read.of(r.bytes);
            for (back.addresses[0..back.n_addresses]) |a| try testing.expect(!egress.isDeniedIp(a));
        } else |_| {}
    }
}

test "an answer cut for UDP pins none of the addresses it did not carry" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["many.example.com"],"roots":"r"}
    );
    defer p.deinit();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = cache };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    // No OPT record: 512 bytes over UDP, too few for forty addresses.
    const a = try Read.of(r.answer(testQuery(31, "many.example.com", type_a, false, &qbuf), false, &out) orelse return error.TestUnexpectedResult);
    try testing.expect(a.tc);
    try testing.expectEqual(@as(u16, 0), a.an);
    for (0..40) |i| try testing.expect(!cache.allows(.{ .ip = net.ipv4(93, 184, 217, @intCast(i + 1)), .port = 0 }, "many.example.com"));
}

test "every address an answer gives the computer is one Silo remembers" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"limited","allow":["many.example.com"],"roots":"r"}
    );
    defer p.deinit();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = cache };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const reply = r.answer(testQuery(32, "many.example.com", type_a, true, &qbuf), true, &out) orelse return error.TestUnexpectedResult;
    const a = try Read.of(reply);
    try testing.expect(a.an > 0);
    // Every A record of the answer, read back from its bytes.
    var name: [255]u8 = undefined;
    var at = (readWireName(reply, 12, &name) orelse return error.TestUnexpectedResult).end + 4;
    var seen: usize = 0;
    for (0..a.an) |_| {
        at = (readWireName(reply, at, &name) orelse return error.TestUnexpectedResult).end;
        const len = readU16(reply, at + 8);
        if (readU16(reply, at) == type_a) {
            seen += 1;
            const ip: u32 = @bitCast(reply[at + 10 ..][0..4].*);
            try testing.expect(cache.allows(.{ .ip = ip, .port = 0 }, "many.example.com"));
        }
        at += 10 + len;
    }
    try testing.expectEqual(@as(usize, a.an), seen);
}

test "a full cache makes room with what is oldest, never with an address just given" {
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    for (0..ResolvedCache.capacity) |i| {
        cache.put(.{ .ip = net.ipv4(8, 8, @intCast(i >> 8), @intCast(i & 0xff)), .port = 0 }, "old.example", 3600);
    }
    const fresh: net.Address = .{ .ip = net.ipv4(9, 9, 9, 9), .port = 0 };
    cache.put(fresh, "fresh.example", 0);
    cache.put(.{ .ip = net.ipv4(9, 9, 9, 10), .port = 0 }, "next.example", 0);
    try testing.expect(cache.allows(fresh, "fresh.example"));
    try testing.expect(cache.allows(.{ .ip = net.ipv4(9, 9, 9, 10), .port = 0 }, "next.example"));
    // The two oldest made room.
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(8, 8, 0, 0), .port = 0 }, "old.example"));
}

test "the boundary's own lookups pin nothing a computer may connect to" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    switch (resolveHost(mock.upstream(), "api.example.com", 443)) {
        .found => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 0 }, "api.example.com"));
}

test "slow TCP clients neither starve lookups over UDP nor hold the resolver when it stops" {
    var mock: MockUpstream = .{};
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"open","roots":"r"}
    );
    defer p.deinit();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = cache };
    var server: Server = .{ .resolver = &r };
    try server.start();
    var stopped = false;
    defer if (!stopped) server.stop();
    // Many TCP clients that send one byte of a length and nothing more.
    var slow: [72]net.Fd = undefined;
    var opened: usize = 0;
    defer for (slow[0..opened]) |fd| net.close(fd);
    for (&slow) |*fd| {
        fd.* = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
        opened += 1;
        var st: net.Stream = .{ .fd = fd.* };
        try st.writeAll("\x00", 1000);
    }
    var ts: c.timespec = .{ .sec = 0, .nsec = 300_000_000 };
    _ = c.nanosleep(&ts, null);
    // A lookup over UDP is answered at once.
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const fd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(fd);
    try net.sendTo(fd, testQuery(41, "example.com", type_a, false, &qbuf), server.address());
    const got = try net.recvFrom(fd, &out, 1500);
    try testing.expectEqual(@as(u16, 41), readU16(&out, 0));
    _ = got;
    // Stopping does not wait for the slow clients' time to run out.
    const t0 = net.monotonicMs();
    server.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 2000);
}

test "the boundary's own lookup with no resolver to answer is told apart from a name with no address" {
    // A port on loopback nothing listens on.
    const up: Upstream = .{ .address = net.Address.loopback(1), .dial = .{ .test_unchecked = true }, .timeout_ms = 200, .tries = 1 };
    switch (resolveHost(up, "api.example.com", 443)) {
        .no_answer => {},
        else => return error.TestUnexpectedResult,
    }
}

test "an answer over TCP that says it is cut is refused, and none of its addresses remembered" {
    var mock: MockUpstream = .{ .cut_tcp = true };
    try mock.start();
    defer mock.stop();
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"open","roots":"r"}
    );
    defer p.deinit();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = mock.upstream(), .cache = cache };
    var qbuf: [512]u8 = undefined;
    var out: [message_max]u8 = undefined;
    const a = try Read.of(r.answer(testQuery(51, "example.com", type_a, false, &qbuf), true, &out) orelse return error.TestUnexpectedResult);
    try testing.expectEqual(rcode_servfail, a.rcode);
    try testing.expectEqual(@as(u16, 0), a.an);
    try testing.expect(!cache.allows(.{ .ip = net.ipv4(93, 184, 216, 34), .port = 0 }, "example.com"));
}

test "the resolver stops at once, even while its upstream says nothing" {
    // An upstream that takes every query and never answers, over UDP and TCP.
    const silent = try bindLoopbackPair();
    defer net.close(silent.udp);
    defer net.close(silent.tcp);
    const port = silent.port;
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"open","roots":"r"}
    );
    defer p.deinit();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var r: Resolver = .{ .policy = p.of(), .upstream = .{ .address = net.Address.loopback(port), .dial = .{ .test_unchecked = true } }, .cache = cache };
    var server: Server = .{ .resolver = &r };
    try server.start();
    var stopped = false;
    defer if (!stopped) server.stop();
    var qbuf: [512]u8 = undefined;
    // One query over UDP, one over TCP: both wait on the upstream.
    const ufd = try net.udpSocket(server.address(), .{ .test_unchecked = true });
    defer net.close(ufd);
    try net.sendTo(ufd, testQuery(61, "example.com", type_a, false, &qbuf), server.address());
    const tfd = try net.connectTcpWith(server.address(), 1000, .{ .test_unchecked = true });
    var ts: net.Stream = .{ .fd = tfd };
    defer ts.end(false);
    const q = testQuery(62, "example.org", type_a, false, &qbuf);
    var len_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_buf, @intCast(q.len), .big);
    try ts.writeAll(&len_buf, 1000);
    try ts.writeAll(q, 1000);
    var nap: c.timespec = .{ .sec = 0, .nsec = 300_000_000 };
    _ = c.nanosleep(&nap, null);
    const t0 = net.monotonicMs();
    server.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 1000);
}

test "a resolver that cannot start its TCP loop ends its UDP loop and closes everything first" {
    var p = try TestPolicy.init(
        \\{"computer":"c1","mode":"open","roots":"r"}
    );
    defer p.deinit();
    const cache = try testing.allocator.create(ResolvedCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    // An upstream that never answers: the query below waits on it until the server stops.
    const silent = try net.listenUdp(net.Address.loopback(0));
    defer net.close(silent);
    var r: Resolver = .{ .policy = p.of(), .upstream = .{ .address = net.Address.loopback(net.boundPort(silent)), .dial = .{ .test_unchecked = true } }, .cache = cache };
    const InFlight = struct {
        var client: net.Fd = -1;
        var seen: u32 = 0;
        /// Sends a query and waits until a UDP worker has taken it.
        fn send(s: *Server) void {
            var qbuf: [512]u8 = undefined;
            client = net.udpSocket(s.address(), .{ .test_unchecked = true }) catch return;
            net.sendTo(client, testQuery(71, "example.com", type_a, false, &qbuf), s.address()) catch return;
            const deadline = net.monotonicMs() + 2000;
            while (s.udp_inflight.load(.acquire) < 1 and net.monotonicMs() < deadline) {
                var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = c.nanosleep(&ts, null);
            }
            seen = s.udp_inflight.load(.acquire);
        }
    };
    defer if (InFlight.client >= 0) net.close(InFlight.client);
    // The worker stays a while after its answer: a start that did not wait for it returns first.
    var server: Server = .{ .resolver = &r, .test_no_tcp_thread = true, .test_before_tcp_thread = InFlight.send, .test_answer_hold_ms = 200 };
    const t0 = net.monotonicMs();
    try testing.expectError(error.SystemResources, server.start());
    // A worker was answering a query when the start failed: it was ended and waited for.
    try testing.expectEqual(@as(u32, 1), InFlight.seen);
    try testing.expect(net.monotonicMs() - t0 < 1000);
    try testing.expectEqual(@as(u32, 0), server.udp_inflight.load(.acquire));
    try testing.expectEqual(@as(net.Fd, -1), server.udp);
    try testing.expectEqual(@as(net.Fd, -1), server.tcp);
    try testing.expectEqual([2]net.Fd{ -1, -1 }, server.cancel_pipe);
    try testing.expect(server.udp_thread == null);
}

test "binding a loopback pair gets matching UDP and TCP sockets on one port while other sockets are open" {
    var tcp_held: [32]net.Fd = undefined;
    var n_tcp: usize = 0;
    defer for (tcp_held[0..n_tcp]) |fd| net.close(fd);
    for (&tcp_held) |*slot| {
        slot.* = try net.listenTcp(net.Address.loopback(0));
        n_tcp += 1;
    }
    var udp_held: [32]net.Fd = undefined;
    var n_udp: usize = 0;
    defer for (udp_held[0..n_udp]) |fd| net.close(fd);
    for (&udp_held) |*slot| {
        slot.* = try net.listenUdp(net.Address.loopback(0));
        n_udp += 1;
    }
    const pair = try bindLoopbackPair();
    defer net.close(pair.udp);
    defer net.close(pair.tcp);
    try testing.expect(pair.port != 0);
    try testing.expectEqual(pair.port, net.boundPort(pair.tcp));
    try testing.expectEqual(pair.port, net.boundPort(pair.udp));
}
