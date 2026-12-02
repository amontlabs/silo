//! The prototype's boundary: what is done with each connection a computer opens
//! (`ending-the-encrypted-connection`, `network-modes`, `secret-placeholder`, `secret-values`).
//!
//! A connection arrives with the address the computer asked for. The boundary reads the first
//! TLS message, which names the host, and decides: refuse, pass unread, or end the encrypted
//! connection. To end it, it first reaches the host itself, at the address it finds for the
//! name, and checks the host's certificate against its own roots. Only then does it answer the
//! program, with a certificate it makes for that name. Between the two it reads HTTP/1.1
//! strictly: each request must name the connection's host, a placeholder is swapped in its
//! declared places, the body passes as it came, and the reply is searched for the values that
//! were sent before any of it goes on.
//!
//! Everything it sees is a line of the record. No line holds a value.

const std = @import("std");
const c = std.c;
const net = @import("net.zig");
const tls = @import("tls.zig");
const config = @import("config.zig");
const mint = @import("mint.zig");
const clienthello = @import("clienthello.zig");
const http1 = @import("http1.zig");
const swap = @import("swap.zig");
const match = @import("match.zig");
const redact = @import("redact.zig");
const guard = @import("guard.zig");
const decode = @import("decode.zig");
const stored = @import("stored.zig");
const model = @import("model.zig");
const ws = @import("ws.zig");
const rec = @import("record.zig");
const escaped = @import("escaped.zig");

const handshake_ms = 10_000;
const connect_ms = 10_000;
const idle_ms = 120_000;
const read_max = 64 * 1024;
/// What a request's body may decode to, for reading. Past it the body is forwarded unread.
const request_decode_max = 256 * 1024 * 1024;
/// What a reply's body may decode to, for searching. Past it the reply is cut.
const reply_decode_max = 1024 * 1024 * 1024;
/// How much of a compressed reply may be held while its end could start a value.
const held_max = 1024 * 1024;
/// What a reply held whole may decode to. Past it the reply goes through the streaming guard,
/// which decodes into 64 KiB at a time: a few kilobytes held whole must not cost gigabytes.
const held_decode_max = 16 * 1024 * 1024;

const HostSet = struct {
    host: []const u8,
    set: match.Set,
    /// The name of each secret of the set, in its order.
    names: []const []const u8,
};

const Leaf = struct { host: []u8, der: []u8, made: i64 };
/// How long a certificate made for a host lives, and how long it is used: a new one is made a
/// week before the old one ends, so a helper that runs for months never presents an expired one.
const leaf_days = 30;
const leaf_used_days = leaf_days - 7;

pub const Shared = struct {
    gpa: std.mem.Allocator,
    cfg: *const config.Config,
    record: *rec.Record,
    authority: mint.Authority,
    leaf_key: mint.KeyPair,
    leaf_key_der: [160]u8 = undefined,
    leaf_key_len: usize = 0,
    server_ctx: *tls.Ctx,
    client_ctx: *tls.Ctx,
    host_sets: []HostSet,
    /// Every placeholder Silo gave any computer, to note where one is seen.
    placeholders: ?match.Set,
    /// Every value this helper holds, for the record's last search.
    values: ?match.Set,
    leaves: std.ArrayList(Leaf) = .empty,
    leaves_mutex: c.pthread_mutex_t = .{},
    next_id: std.atomic.Value(u64) = .init(1),
    /// The format decoders of model calls, as the helper hands them over.
    decoders: ?model.Decoders = null,

    pub const InitError = error{ OutOfMemory, TlsSetupFailed, BadSecrets, KeyFailed, TooLong, BadHost };

    pub fn init(gpa: std.mem.Allocator, cfg: *const config.Config, record: *rec.Record, authority_seed: [32]u8) InitError!*Shared {
        swap.validate(cfg.secrets) catch return error.BadSecrets;
        var err: [200]u8 = undefined;
        const server_ctx = tls.stls_ctx_new(1, null, @intFromBool(cfg.tls13_only_inside), &err, err.len) orelse return error.TlsSetupFailed;
        const client_ctx = tls.stls_ctx_new(0, cfg.roots.ptr, 0, &err, err.len) orelse return error.TlsSetupFailed;

        var leaf_seed: [32]u8 = undefined;
        net.entropy(&leaf_seed);
        defer std.crypto.secureZero(u8, &leaf_seed);
        const now = @divTrunc(net.nowMs(), 1000);
        const self = try gpa.create(Shared);
        self.* = .{
            .gpa = gpa,
            .cfg = cfg,
            .record = record,
            .authority = try mint.Authority.create(gpa, authority_seed, "Silo authority (prototype)", now, 3650),
            .leaf_key = mint.KeyPair.generateDeterministic(leaf_seed) catch return error.KeyFailed,
            .server_ctx = server_ctx,
            .client_ctx = client_ctx,
            .host_sets = &.{},
            .placeholders = null,
            .values = null,
        };
        self.leaf_key_len = (mint.privateKeyDer(self.leaf_key, &self.leaf_key_der) catch return error.KeyFailed).len;
        try self.buildSets();
        if (self.values) |*v| record.values = v;
        return self;
    }

    /// What replaces a value in a reply: the placeholder when it has the value's length, so the
    /// program reads back what it holds; otherwise as many `*`.
    fn maskFor(a: std.mem.Allocator, secret: swap.Secret, from: usize) ![]const u8 {
        if (secret.placeholder.len == secret.value.len) return secret.placeholder[from..];
        const m = try a.alloc(u8, secret.value.len - from);
        @memset(m, '*');
        return m;
    }

    fn buildSets(self: *Shared) InitError!void {
        const cfg = self.cfg;
        const gpa = self.gpa;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // One set per host a secret of this computer goes to.
        var sets: std.ArrayList(HostSet) = .empty;
        var all: std.ArrayList(match.SecretIn) = .empty;
        var phs: std.ArrayList(match.SecretIn) = .empty;
        for (cfg.secrets) |secret| {
            if (secret.placeholder.len >= 8) try phs.append(a, .{ .value = secret.placeholder, .mask = secret.placeholder });
            if (secret.value.len == 0 or !std.mem.eql(u8, secret.computer, cfg.computer)) continue;
            try all.append(a, .{ .value = secret.value, .mask = try maskFor(a, secret, 0) });
            for (secret.hosts) |host| {
                const known = for (sets.items) |hs| {
                    if (std.ascii.eqlIgnoreCase(hs.host, host)) break true;
                } else false;
                if (known) continue;
                var ins: std.ArrayList(match.SecretIn) = .empty;
                var names: std.ArrayList([]const u8) = .empty;
                for (cfg.secrets, 0..) |other, oi| {
                    if (other.value.len == 0 or !std.mem.eql(u8, other.computer, cfg.computer)) continue;
                    if (!config.Config.inList(other.hosts, host)) continue;
                    // The part nothing in the computer knows: after the prefix the secret's
                    // kind makes public. In `runs`, at least after what its placeholder shares
                    // with it, since a run that starts in the public part answers guesses; in
                    // `whole` only the whole value matches, and no guess is answered.
                    const other_from = if (cfg.removal == .runs) swap.knownPrefix(other, cfg.known_prefix[oi]) else @min(cfg.known_prefix[oi], other.value.len);
                    try ins.append(a, .{ .value = other.value[other_from..], .mask = try maskFor(a, other, other_from), .public = other.value[0..other_from] });
                    try names.append(gpa, other.name);
                }
                const set = match.Set.init(gpa, ins.items, .{ .mode = cfg.removal, .window = cfg.window }) catch return error.BadSecrets;
                try sets.append(gpa, .{ .host = host, .set = set, .names = try names.toOwnedSlice(gpa) });
            }
        }
        self.host_sets = try sets.toOwnedSlice(gpa);
        if (all.items.len > 0) self.values = match.Set.init(gpa, all.items, .{ .mode = .runs }) catch return error.BadSecrets;
        // A placeholder is noted whole. One whose start comes again in it cannot be followed, and
        // is left out of the search of bodies.
        if (phs.items.len > 0) self.placeholders = match.Set.init(gpa, phs.items, .{ .mode = .whole }) catch null;
    }

    fn setFor(self: *Shared, host: []const u8) ?*const HostSet {
        for (self.host_sets) |*hs| {
            if (std.ascii.eqlIgnoreCase(hs.host, host)) return hs;
        }
        return null;
    }

    /// The certificate for `host`: made at the first connection to it, and kept.
    fn leafFor(self: *Shared, host: []const u8) ![]const u8 {
        _ = c.pthread_mutex_lock(&self.leaves_mutex);
        defer _ = c.pthread_mutex_unlock(&self.leaves_mutex);
        const now = @divTrunc(net.nowMs(), 1000);
        for (self.leaves.items, 0..) |leaf, i| {
            if (!std.mem.eql(u8, leaf.host, host)) continue;
            if (now - leaf.made < leaf_used_days * 86400) return leaf.der;
            // Old: a new one in its place. The old one may still be in use by a connection
            // under way, and is kept, behind it, until the helper stops.
            var serial: [16]u8 = undefined;
            net.entropy(&serial);
            const der = try mint.leafCertificate(self.gpa, &self.authority, self.leaf_key.public_key, host, serial, now, leaf_days);
            try self.leaves.append(self.gpa, .{ .host = leaf.host, .der = leaf.der, .made = std.math.minInt(i64) });
            self.leaves.items[i].der = der;
            self.leaves.items[i].made = now;
            return der;
        }
        var serial: [16]u8 = undefined;
        net.entropy(&serial);
        const der = try mint.leafCertificate(self.gpa, &self.authority, self.leaf_key.public_key, host, serial, now, leaf_days);
        try self.leaves.append(self.gpa, .{ .host = try self.gpa.dupe(u8, host), .der = der, .made = now });
        return der;
    }
};

/// How a connection reached the boundary.
pub const Way = enum {
    /// Handed over by the network stack, with the address the computer asked for.
    handoff,
    /// Through a proxy the program was told about, which names the host.
    connect,
};

/// Reads the PROXY protocol header the network stack puts before a connection it hands over,
/// and returns the address the computer asked for.
fn readHandoff(fd: net.Fd) ?net.Address {
    var s: net.Stream = .{ .fd = fd };
    var head: [16]u8 = undefined;
    var got: usize = 0;
    while (got < head.len) {
        const n = s.read(head[got..], handshake_ms) catch return null;
        if (n == 0) return null;
        got += n;
    }
    if (!std.mem.eql(u8, head[0..12], "\r\n\r\n\x00\r\nQUIT\n") or head[12] != 0x21) return null;
    const len = std.mem.readInt(u16, head[14..16], .big);
    var body: [216]u8 = undefined;
    if (len > body.len) return null;
    got = 0;
    while (got < len) {
        const n = s.read(body[got..len], handshake_ms) catch return null;
        if (n == 0) return null;
        got += n;
    }
    // TCP over IPv4: two addresses, then two ports.
    if (head[13] != 0x11 or len < 12) return null;
    // The address stays in the byte order of the network, as sockets take it.
    return .{ .ip = @bitCast(body[4..8].*), .port = std.mem.readInt(u16, body[10..12], .big) };
}

/// Reads `CONNECT host:port`, answers it, and returns the name and the port it gave.
fn readConnect(fd: net.Fd, name_buf: []u8, port: *u16) ?[]const u8 {
    var s: net.Stream = .{ .fd = fd };
    var buf: [4096]u8 = undefined;
    var got: usize = 0;
    // One deadline for the whole head, not one per byte.
    const deadline = net.nowMs() + handshake_ms;
    const end = while (true) {
        if (got == buf.len) return null;
        const left = deadline - net.nowMs();
        if (left <= 0) return null;
        // One byte at a time near the end, so nothing after the head is taken from the socket.
        const n = s.read(buf[got..][0..1], @intCast(left)) catch return null;
        if (n == 0) return null;
        got += n;
        if (std.mem.endsWith(u8, buf[0..got], "\r\n\r\n")) break got;
    };
    var it = std.mem.tokenizeScalar(u8, buf[0..end], ' ');
    const method = it.next() orelse return null;
    const target = it.next() orelse return null;
    if (!std.mem.eql(u8, method, "CONNECT")) return null;
    const colon = std.mem.findScalarLast(u8, target, ':') orelse return null;
    if (colon > name_buf.len) return null;
    port.* = std.fmt.parseInt(u16, target[colon + 1 ..], 10) catch return null;
    if (port.* == 0) return null;
    s.writeAll("HTTP/1.1 200 Connection established\r\n\r\n", handshake_ms) catch return null;
    @memcpy(name_buf[0..colon], target[0..colon]);
    return name_buf[0..colon];
}

pub fn serve(shared: *Shared, fd: net.Fd, way: Way) void {
    var name_buf: [256]u8 = undefined;
    var asked: ?net.Address = null;
    var named: ?[]const u8 = null;
    var port: u16 = 443;
    switch (way) {
        .handoff => asked = readHandoff(fd) orelse {
            net.close(fd);
            return;
        },
        .connect => named = readConnect(fd, &name_buf, &port) orelse {
            net.close(fd);
            return;
        },
    }
    if (asked) |a| port = a.port;
    var conn: Connection = .{ .shared = shared, .id = shared.next_id.fetchAdd(1, .monotonic), .client = .{ .fd = fd }, .asked = asked, .named = named, .port = port };
    conn.run();
}

const Connection = struct {
    shared: *Shared,
    id: u64,
    client: net.Stream,
    upstream: net.Stream = .{ .fd = -1 },
    asked: ?net.Address,
    named: ?[]const u8,
    /// The port the computer asked for, by the network stack or by `CONNECT`: the port reached.
    port: u16,
    host_buf: [254]u8 = undefined,
    host: []const u8 = "",

    fn refuse(self: *Connection, why: []const u8, alert: u8, hello: ?*const clienthello.Hello) void {
        var esc_buf: [300]u8 = undefined;
        const ech = if (hello) |h| h.has_ech else false;
        self.shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"way\":\"refused\",\"why\":\"{s}\",\"ech\":{}", .{ self.id, rec.esc(&esc_buf, self.host), why, ech });
        // Refused at once and in TLS's own words, never left to time out.
        const bytes = clienthello.alert(alert);
        self.client.writeAll(&bytes, 1000) catch {};
        self.client.end(false);
    }

    fn run(self: *Connection) void {
        const cfg = self.shared.cfg;
        if (cfg.mode == .closed) {
            self.refuse("network-closed", clienthello.alert_access_denied, null);
            return;
        }
        // The first TLS record, looked at and left in the socket.
        var peek_buf: [5 + clienthello.record_max]u8 = undefined;
        const deadline = net.nowMs() + handshake_ms;
        var have: usize = 0;
        const hello = while (true) {
            const left: i32 = @intCast(@max(1, deadline - net.nowMs()));
            const n = net.peek(self.client.fd, &peek_buf, left) catch |err| {
                self.refuse(if (err == error.TimedOut) "no-hello-in-time" else "closed-before-hello", clienthello.alert_handshake_failure, null);
                return;
            };
            if (n == 0 and have == 0) {
                self.refuse("closed-before-hello", clienthello.alert_handshake_failure, null);
                return;
            }
            const need = clienthello.recordLength(peek_buf[0..n]) catch {
                self.refuse("no-tls-hello", clienthello.alert_handshake_failure, null);
                return;
            };
            if (need) |len| {
                if (n >= len) {
                    break clienthello.parse(peek_buf[0..len]) catch |err| {
                        self.refuse(switch (err) {
                            error.SplitAcrossRecords => "hello-in-several-records",
                            error.NotAClientHello => "no-tls-hello",
                            else => "hello-malformed",
                        }, clienthello.alert_handshake_failure, null);
                        return;
                    };
                }
            }
            if (n == have) {
                // Nothing new although the socket was readable: the program closed mid-message.
                if (net.nowMs() >= deadline) {
                    self.refuse("no-hello-in-time", clienthello.alert_handshake_failure, null);
                    return;
                }
                var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
                _ = c.nanosleep(&ts, null);
            }
            have = n;
        };

        const name = hello.server_name orelse "";
        if (name.len == 0 or hello.name_is_address or !mint.isHostName(name)) {
            // No name to decide by. A limited computer reaches hosts by name only.
            self.host = "";
            if (cfg.mode == .limited or self.asked == null) {
                self.refuse(if (name.len == 0) "no-server-name" else "address-as-server-name", clienthello.alert_unrecognized_name, &hello);
                return;
            }
            self.pass(self.asked.?, &hello);
            return;
        }
        self.host = std.ascii.lowerString(&self.host_buf, name);
        if (self.named) |n| {
            if (!std.ascii.eqlIgnoreCase(n, self.host)) {
                self.refuse("name-differs-from-proxy-request", clienthello.alert_access_denied, &hello);
                return;
            }
        }
        if (cfg.mode == .limited and !config.Config.inList(cfg.allow, self.host) and !cfg.isRead(self.host)) {
            self.refuse("host-not-on-the-list", clienthello.alert_access_denied, &hello);
            return;
        }
        // The address is the one the boundary finds for the name, whatever the computer asked for,
        // on the port it asked for. The name is looked up once, the answer checked, and that
        // address is the one connected to: an answer that changes between two lookups gains
        // nothing.
        var host_z: [255]u8 = undefined;
        @memcpy(host_z[0..self.host.len], self.host);
        host_z[self.host.len] = 0;
        const named = cfg.addressOf(self.host);
        const address = named orelse net.resolve(host_z[0..self.host.len :0], self.port) orelse {
            self.refuse("name-not-found", clienthello.alert_unrecognized_name, &hello);
            return;
        };
        // A name is held to the rule the network stack holds an address to: what a rule names is
        // reached, and nothing else on the Mac or on its networks (`device-out-of-reach`).
        if (named == null and !net.isPublic(address)) {
            self.refuse("name-is-a-private-address", clienthello.alert_access_denied, &hello);
            return;
        }
        if (!cfg.isRead(self.host)) {
            if (hello.has_ech and cfg.mode == .limited) {
                self.refuse("encrypted-server-name", clienthello.alert_access_denied, &hello);
                return;
            }
            self.pass(address, &hello);
            return;
        }
        self.endTls(address, &hello, host_z[0..self.host.len :0]);
    }

    /// Passes the connection unread: the bytes go both ways as they come.
    fn pass(self: *Connection, address: net.Address, hello: *const clienthello.Hello) void {
        var esc_buf: [300]u8 = undefined;
        const up_fd = net.connectTcp(address, connect_ms) catch {
            self.refuse("host-out-of-reach", clienthello.alert_internal_error, hello);
            return;
        };
        self.upstream = .{ .fd = up_fd };
        tunnel(&self.client, &self.upstream, null, null);
        self.shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"way\":\"passed\",\"ech\":{},\"sent\":{d},\"received\":{d}", .{
            self.id, rec.esc(&esc_buf, self.host), hello.has_ech, self.upstream.written_total, self.client.written_total,
        });
        self.client.end(false);
        self.upstream.end(false);
    }

    fn endTls(self: *Connection, address: net.Address, hello: *const clienthello.Hello, host_z: [:0]const u8) void {
        const shared = self.shared;
        var esc_buf: [300]u8 = undefined;
        const host_esc = rec.esc(&esc_buf, self.host);

        // The host first: the program gets no answer until the host is known to be the real one.
        const up_fd = net.connectTcp(address, connect_ms) catch {
            self.refuse("host-out-of-reach", clienthello.alert_internal_error, hello);
            return;
        };
        self.upstream = .{ .fd = up_fd };
        // The boundary reads HTTP/1.1: that is the one protocol it offers the host and selects
        // for the program.
        const alpn_wire = "\x08http/1.1";
        self.upstream.conn = tls.stls_client_new(shared.client_ctx, up_fd, host_z.ptr, alpn_wire.ptr, alpn_wire.len) orelse {
            self.upstream.end(false);
            self.refuse("tls-setup-failed", clienthello.alert_internal_error, hello);
            return;
        };
        self.upstream.handshake(handshake_ms) catch {
            var f: tls.Fail = undefined;
            tls.stls_failure(self.upstream.conn.?, &f);
            var detail: [260]u8 = undefined;
            shared.record.write("\"kind\":\"handshake-failed\",\"id\":{d},\"host\":\"{s}\",\"side\":\"host\",\"why\":\"{s}\",\"check\":\"{s}\",\"alert_received\":\"{s}\",\"detail\":\"{s}\"", .{
                self.id,                                                                 host_esc,                                                           tls.whyHostSide(&f),
                if (f.verify != 0) std.mem.span(tls.stls_verify_text(f.verify)) else "", if (f.alert_received >= 0) tls.alertName(f.alert_received) else "", rec.esc(&detail, f.text()),
            });
            self.upstream.end(false);
            const bytes = clienthello.alert(clienthello.alert_handshake_failure);
            self.client.writeAll(&bytes, 1000) catch {};
            self.client.end(false);
            return;
        };

        const leaf = shared.leafFor(self.host) catch {
            self.upstream.end(true);
            self.refuse("certificate-not-made", clienthello.alert_internal_error, hello);
            return;
        };
        const offers_any = hello.alpn_len > 0;
        self.client.conn = tls.stls_server_new(shared.server_ctx, self.client.fd, leaf.ptr, leaf.len, shared.authority.cert.ptr, shared.authority.cert.len, &shared.leaf_key_der, shared.leaf_key_len, if (offers_any) "http/1.1" else null) orelse {
            self.upstream.end(true);
            self.refuse("tls-setup-failed", clienthello.alert_internal_error, hello);
            return;
        };
        self.client.handshake(handshake_ms) catch {
            var f: tls.Fail = undefined;
            tls.stls_failure(self.client.conn.?, &f);
            var detail: [260]u8 = undefined;
            shared.record.write("\"kind\":\"handshake-failed\",\"id\":{d},\"host\":\"{s}\",\"side\":\"computer\",\"why\":\"{s}\",\"alert_received\":\"{s}\",\"alert_sent\":\"{s}\",\"certificate_sent\":{},\"detail\":\"{s}\"", .{
                self.id,                                                            host_esc,                                                   tls.whyComputerSide(&f),
                if (f.alert_received >= 0) tls.alertName(f.alert_received) else "", if (f.alert_sent >= 0) tls.alertName(f.alert_sent) else "", f.cert_sent != 0,
                rec.esc(&detail, f.text()),
            });
            self.client.end(false);
            self.upstream.end(true);
            return;
        };
        // The library read the same name this boundary decided by.
        const lib_name = tls.stls_server_name(self.client.conn.?);
        if (lib_name == null or !std.ascii.eqlIgnoreCase(std.mem.span(lib_name.?), self.host)) {
            shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"way\":\"refused\",\"why\":\"name-read-differently\"", .{ self.id, host_esc });
            self.client.end(false);
            self.upstream.end(true);
            return;
        }
        shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"way\":\"ended\",\"ech\":{},\"inside\":\"{s} {s}\",\"outside\":\"{s} {s}\"", .{
            self.id,                                             host_esc,                                          hello.has_ech,
            std.mem.span(tls.stls_version(self.client.conn.?)),  std.mem.span(tls.stls_cipher(self.client.conn.?)), std.mem.span(tls.stls_version(self.upstream.conn.?)),
            std.mem.span(tls.stls_cipher(self.upstream.conn.?)),
        });

        var exchange = Exchange.create(self) catch {
            self.client.end(false);
            self.upstream.end(true);
            return;
        };
        defer exchange.destroy();
        const clean = exchange.run();
        shared.record.write("\"kind\":\"closed\",\"id\":{d},\"host\":\"{s}\",\"requests\":{d},\"sent\":{d},\"received\":{d}", .{ self.id, host_esc, exchange.requests, self.upstream.written_total, self.client.written_total });
        self.client.end(clean);
        self.upstream.end(true);
    }
};

/// Copies bytes both ways until one side ends. `up` and `down`, when given, are told the bytes
/// of each direction.
fn tunnel(client: *net.Stream, upstream: *net.Stream, up: ?*Tap, down: ?*Tap) void {
    var buf: [read_max]u8 = undefined;
    while (true) {
        const ready = net.waitEither(client, upstream, idle_ms) catch return;
        const from = if (ready == .first) client else upstream;
        const to = if (ready == .first) upstream else client;
        const n = from.read(&buf, idle_ms) catch return;
        if (n == 0) return;
        if (ready == .first) {
            if (up) |t| t.bytes(buf[0..n]);
        } else {
            if (down) |t| t.bytes(buf[0..n]);
        }
        to.writeAll(buf[0..n], idle_ms) catch return;
    }
}

/// The frames a host sends after `101`, searched: payloads of messages as content, a message's
/// fragments as one, and each control frame's payload whole, before the frame goes on as framing.
const HostFrames = struct {
    r: *redact.Redactor,
    set: *const match.Set,
    gpa: std.mem.Allocator,
    split: ws.Splitter = .{},
    control: [14 + 125]u8 = undefined,
    control_len: usize = 0,
    control_removals: redact.Removals = .{},

    const FeedError = ws.Splitter.SplitError || redact.Redactor.Error || error{OutOfMemory};

    fn feed(f: *HostFrames, bytes: []const u8) FeedError!void {
        var rest = bytes;
        while (rest.len > 0) {
            const seg = try f.split.next(rest);
            const b = rest[0..seg.len];
            rest = rest[seg.len..];
            switch (seg.kind) {
                .partial => {},
                .header => {
                    const h = f.split.header[0..f.split.header_len];
                    if (f.split.control) {
                        @memcpy(f.control[0..h.len], h);
                        f.control_len = h.len;
                        if (seg.end) try f.controlDone(h.len);
                    } else try f.r.framing(h);
                },
                .data => try f.r.content(b),
                .control => {
                    @memcpy(f.control[f.control_len..][0..b.len], b);
                    f.control_len += b.len;
                    if (seg.end) try f.controlDone(f.control_len - f.split.header_len + f.split.header_len);
                },
            }
        }
    }

    /// A control frame is whole: its payload is searched whole, then the frame goes on.
    fn controlDone(f: *HostFrames, _: usize) FeedError!void {
        const payload = f.control[f.split.header_len..f.control_len];
        try escaped.redactAll(f.gpa, f.set, payload, &f.control_removals, .{});
        try f.r.framing(f.control[0..f.control_len]);
        f.control_len = 0;
    }

    fn flush(f: *HostFrames, client: *net.Stream) net.Error!void {
        const ready = f.r.ready();
        if (ready.len == 0) return;
        try client.writeAll(ready, idle_ms);
        f.r.consume(ready.len);
    }
};

/// `tunnel`, with the host's side searched by `frames`. Returns why the host's frames could not
/// be searched, or null when the connection ended.
fn tunnelFrames(client: *net.Stream, upstream: *net.Stream, up: ?*Tap, down: ?*Tap, frames: *HostFrames) ?HostFrames.FeedError {
    var buf: [read_max]u8 = undefined;
    while (true) {
        const ready = net.waitEither(client, upstream, idle_ms) catch break;
        if (ready == .first) {
            const n = client.read(&buf, idle_ms) catch break;
            if (n == 0) break;
            if (up) |t| t.bytes(buf[0..n]);
            upstream.writeAll(buf[0..n], idle_ms) catch break;
        } else {
            const n = upstream.read(&buf, idle_ms) catch break;
            if (n == 0) break;
            if (down) |t| t.bytes(buf[0..n]);
            frames.feed(buf[0..n]) catch |err| return err;
            frames.flush(client) catch break;
        }
    }
    frames.r.finish();
    frames.flush(client) catch {};
    return null;
}

/// Writes the facts a decoder reads of a model call to the record, one line each.
const RecordSink = struct {
    record: *rec.Record,
    conn: u64,
    request: u64,

    fn line(ctx: *anyopaque, side: model.Side, text: []const u8) void {
        const s: *RecordSink = @ptrCast(@alignCast(ctx));
        var esc_buf: [1400]u8 = undefined;
        s.record.write("\"kind\":\"model\",\"id\":{d},\"request\":{d},\"side\":\"{t}\",\"fact\":\"{s}\"", .{ s.conn, s.request, side, rec.esc(&esc_buf, text) });
    }

    fn sink(s: *RecordSink) model.Sink {
        return .{ .ctx = s, .line = line };
    }
};

/// Reads the WebSocket frames of one direction and gives each text message to a parser.
const Tap = struct {
    frames: ws.Reader = .{},
    body: *model.MaybeReader,
    /// Messages that could not be read: compressed, or a frame that broke the format.
    unread: u64 = 0,

    fn bytes(t: *Tap, b: []const u8) void {
        t.frames.feed(b, t) catch {
            t.unread += 1;
        };
    }
    pub fn message(t: *Tap, b: []const u8, info: ws.Reader.Info) void {
        if (info.text and !info.compressed) t.body.plain(b);
    }
    pub fn messageEnd(t: *Tap, info: ws.Reader.Info) void {
        if (info.compressed) {
            t.unread += 1;
        } else if (info.text) {
            t.body.endDocument();
        }
    }
};

/// Gives decoded bytes to a model call's parser, when there is one.
const ToBody = struct {
    body: *model.MaybeReader,
    pub fn plain(t: *ToBody, bytes: []const u8) void {
        t.body.plain(bytes);
    }
};

/// Gives decoded bytes of a request to the search for placeholders and to the parser.
const RequestTee = struct {
    detector: ?*redact.Detector,
    body: *model.MaybeReader,
    pub fn plain(t: *RequestTee, bytes: []const u8) void {
        if (t.detector) |d| d.feed(bytes);
        t.body.plain(bytes);
    }
};

/// The requests and replies of one connection whose encryption the boundary ended.
const Exchange = struct {
    conn: *Connection,
    gpa: std.mem.Allocator,
    /// Bytes read from the program and not used yet.
    cbuf: []u8,
    clen: usize = 0,
    /// Bytes read from the host and not used yet.
    ubuf: []u8,
    ulen: usize = 0,
    out: []u8,
    scratch: []u8,
    dscratch: []u8,
    requests: u64 = 0,
    host_set: ?*const HostSet,
    redactor: ?redact.Redactor = null,
    detector: ?redact.Detector = null,
    request_body: model.MaybeReader = .{},
    reply_body: model.MaybeReader = .{},
    sink: RecordSink = undefined,

    fn create(conn: *Connection) !*Exchange {
        const gpa = conn.shared.gpa;
        const self = try gpa.create(Exchange);
        errdefer gpa.destroy(self);
        const cbuf = try gpa.alloc(u8, http1.head_max + read_max);
        errdefer gpa.free(cbuf);
        const ubuf = try gpa.alloc(u8, http1.head_max + read_max);
        errdefer gpa.free(ubuf);
        const out = try gpa.alloc(u8, http1.head_max + 16 * 4096);
        errdefer gpa.free(out);
        const scratch = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(scratch);
        const dscratch = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(dscratch);
        self.* = .{ .conn = conn, .gpa = gpa, .cbuf = cbuf, .ubuf = ubuf, .out = out, .scratch = scratch, .dscratch = dscratch, .host_set = conn.shared.setFor(conn.host) };
        if (self.host_set) |hs| self.redactor = try redact.Redactor.init(gpa, &hs.set, read_max);
        if (conn.shared.placeholders) |*set| self.detector = try redact.Detector.init(gpa, set);
        return self;
    }

    fn destroy(self: *Exchange) void {
        const gpa = self.gpa;
        if (self.redactor) |*r| r.deinit(gpa);
        if (self.detector) |*d| d.deinit(gpa);
        // These held requests with the real values in them.
        std.crypto.secureZero(u8, self.out);
        std.crypto.secureZero(u8, self.scratch);
        std.crypto.secureZero(u8, self.cbuf);
        // And these held what hosts sent back, and its decoded copy: a value among it.
        std.crypto.secureZero(u8, self.ubuf);
        std.crypto.secureZero(u8, self.dscratch);
        gpa.free(self.cbuf);
        gpa.free(self.ubuf);
        gpa.free(self.out);
        gpa.free(self.scratch);
        gpa.free(self.dscratch);
        gpa.destroy(self);
    }

    /// The format of a request to a model host, when a decoder reads it.
    fn routeOf(self: *Exchange, path: []const u8) ?model.Route {
        const shared = self.conn.shared;
        if (!config.Config.inList(shared.cfg.model_hosts, self.conn.host)) return null;
        const d = shared.decoders orelse return null;
        return d.route(path);
    }

    fn note(self: *Exchange, comptime fmt: []const u8, args: anytype) void {
        var esc_buf: [300]u8 = undefined;
        self.conn.shared.record.write("\"kind\":" ++ fmt ++ ",\"id\":{d},\"request\":{d},\"host\":\"{s}\"", args ++ .{ self.conn.id, self.requests, rec.esc(&esc_buf, self.conn.host) });
    }

    /// Answers the program itself, in place of the host, and ends the connection.
    fn answer(self: *Exchange, status: []const u8, why: []const u8) void {
        var buf: [512]u8 = undefined;
        var body_buf: [200]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "Silo did not forward this: {s}.\n", .{why}) catch return;
        const text = std.fmt.bufPrint(&buf, "HTTP/1.1 {s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }) catch return;
        self.conn.client.writeAll(text, idle_ms) catch {};
    }

    /// Runs requests until the connection ends. Returns whether it ended as HTTP says it may:
    /// when not, the program's side is closed without a TLS goodbye, so that a cut reply reads
    /// as cut.
    fn run(self: *Exchange) bool {
        while (true) {
            const more = self.one() catch |err| switch (err) {
                error.Closed, error.TimedOut => return true,
                error.Cut => return false,
            };
            if (!more) return true;
        }
    }

    const OneError = net.Error || error{Cut};

    /// One request and its reply. Returns whether the connection can carry another.
    fn one(self: *Exchange) OneError!bool {
        const shared = self.conn.shared;
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;

        // The request's head.
        const head_len = while (true) {
            const end = http1.headEnd(self.cbuf[0..self.clen]) catch |err| {
                self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                self.answer("431 Request Header Fields Too Large", http1.refusalName(err));
                return false;
            };
            if (end) |e| break e;
            const n = try client.read(self.cbuf[self.clen..], idle_ms);
            if (n == 0) return false;
            self.clen += n;
        };
        self.requests += 1;
        const head = self.cbuf[0..head_len];
        var request: http1.Request = undefined;
        request.parse(head, self.conn.host, self.conn.port) catch |err| {
            self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
            self.answer("400 Bad Request", http1.refusalName(err));
            return false;
        };
        const is_head = std.mem.eql(u8, request.method.of(head), "HEAD");
        const path = request.path.of(head);
        const route: ?model.Route = self.routeOf(path);

        // The swap, and the placeholders left where they were.
        const swapped = swap.swap(head, &request, .{ .computer = shared.cfg.computer, .host = self.conn.host }, shared.cfg.secrets, self.out, self.scratch) catch |err| {
            self.note("\"request-refused\",\"why\":\"{s}\"", .{@errorName(err)});
            self.answer("400 Bad Request", "its head could not be rewritten");
            return false;
        };
        for (swapped.swaps()) |e| {
            self.note("\"secret-swapped\",\"secret\":\"{s}\",\"place\":\"{t}\"", .{ shared.cfg.secrets[e.secret].name, e.place });
        }
        for (swapped.notes()) |s| {
            var name_buf: [80]u8 = undefined;
            self.note("\"placeholder-seen\",\"secret\":\"{s}\",\"of\":\"{s}\",\"where\":\"{t}\",\"header\":\"{s}\",\"why\":\"{t}\"", .{
                shared.cfg.secrets[s.secret].name,                        shared.cfg.secrets[s.secret].computer, s.where,
                if (s.header) |h| rec.esc(&name_buf, h.of(head)) else "", s.why,
            });
        }
        {
            var path_buf: [300]u8 = undefined;
            // The path as the program wrote it. A value swapped into it is not in this copy.
            // Its length too: what is past the first 300 bytes is not in the record, and the
            // record says how much there was.
            self.note("\"request\",\"method\":\"{s}\",\"path\":\"{s}\",\"path_bytes\":{d},\"swaps\":{d},\"format\":\"{s}\"", .{ request.method.of(head), rec.esc(&path_buf, path), path.len, swapped.swaps().len, if (route) |r| r.name else "" });
        }
        var out_head = swapped.head;
        if (request.fields.upgrade_websocket and self.host_set != null) {
            // A host Silo searches is offered no WebSocket extension: `permessage-deflate` would
            // compress what it sends back, which the frame search does not decode.
            if (out_head.ptr != self.out.ptr) {
                std.mem.copyForwards(u8, self.out[0..out_head.len], out_head);
            }
            out_head = self.out[0..http1.dropHeader(self.out[0..out_head.len], "sec-websocket-extensions")];
        }
        const sent = upstream.writeAll(out_head, idle_ms);
        std.crypto.secureZero(u8, self.out[0..@max(out_head.len, swapped.head.len)]);
        std.crypto.secureZero(u8, self.scratch);
        try sent;

        // The request's body, as it came.
        self.sink = .{ .record = shared.record, .conn = self.conn.id, .request = self.requests };
        defer self.request_body.release();
        if (route) |r| {
            if (shared.decoders) |d| self.request_body.reader = d.open(r, .request, .json, self.sink.sink());
            if (r.model) |m| {
                var model_buf: [300]u8 = undefined;
                self.note("\"model\",\"side\":\"request\",\"model_asked\":\"{s}\"", .{rec.esc(&model_buf, m)});
            }
        }
        const request_coding = decode.codingOf(if (request.fields.content_encoding) |s| s.of(head) else null);
        const upgrade = request.fields.upgrade_websocket;
        var rest = self.cbuf[head_len..self.clen];
        var body = http1.Body.init(request.body);
        const early_reply = try self.relayRequestBody(&body, &rest, request_coding, &self.request_body);
        if (self.request_body.reader) |rd| {
            // What could not be read of the request is said, as it is for a reply, and so are
            // the UTF-16 halves read as U+FFFD: a call shaped to be read differently.
            if (rd.finishRequest()) |read| {
                if (read.lone_halves > 0) self.note("\"model\",\"side\":\"request\",\"documents\":{d},\"lone_utf16_halves\":{d}", .{ read.documents, read.lone_halves });
                if (read.tools_past_boundary) self.note("\"model\",\"side\":\"request\",\"tools\":\"run-at-the-provider\"", .{});
            } else |err| switch (err) {
                error.Unreadable => self.note("\"model\",\"side\":\"request\",\"not_read\":true", .{}),
            }
        }
        // What is left belongs to the next request.
        std.mem.copyForwards(u8, self.cbuf[0..rest.len], rest);
        self.clen = rest.len;

        // The reply.
        while (true) {
            const reply_head_len = while (true) {
                const end = http1.headEnd(self.ubuf[0..self.ulen]) catch |err| {
                    self.note("\"reply-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                    self.answer("502 Bad Gateway", "the host's reply could not be read");
                    return false;
                };
                if (end) |e| break e;
                const n = try upstream.read(self.ubuf[self.ulen..], idle_ms);
                if (n == 0) {
                    self.note("\"reply-refused\",\"why\":\"host-closed-before-reply\"", .{});
                    return false;
                }
                self.ulen += n;
            };
            var response: http1.Response = undefined;
            response.parse(self.ubuf[0..reply_head_len]) catch |err| {
                self.note("\"reply-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                self.answer("502 Bad Gateway", "the host's reply could not be read");
                return false;
            };
            if (response.status == 101 and !upgrade) {
                // A switch the boundary did not ask for, such as `h2c`: what follows is not read.
                return self.cut("upgrade-not-read");
            }
            if (response.status < 200) try self.searchHead(self.ubuf[0..reply_head_len], &response);
            if (response.status == 101) {
                try client.writeAll(self.ubuf[0..reply_head_len], idle_ms);
                try self.relayUpgraded(route, reply_head_len);
                return false;
            }
            if (response.status < 200) {
                // An interim reply, such as 100 Continue: forwarded, and the reply is still to come.
                try client.writeAll(self.ubuf[0..reply_head_len], idle_ms);
                std.mem.copyForwards(u8, self.ubuf[0 .. self.ulen - reply_head_len], self.ubuf[reply_head_len..self.ulen]);
                self.ulen -= reply_head_len;
                continue;
            }
            const keep = try self.relayReply(&response, reply_head_len, is_head, route);
            if (early_reply) return false;
            return keep and !request.fields.connection_close;
        }
    }

    /// Forwards the request's body. Returns true when the host answered before the body ended:
    /// the reply is then forwarded and the connection is not used again.
    fn relayRequestBody(self: *Exchange, body: *http1.Body, rest: *[]u8, coding: decode.Coding, reader: *model.MaybeReader) OneError!bool {
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        if (self.detector) |*d| d.reset();
        var decoder: ?decode.Decoder = null;
        defer if (decoder) |*d| d.deinit();
        var unread: ?[]const u8 = null;
        if (coding != .identity) {
            decoder = decode.Decoder.init(coding, request_decode_max) catch null;
            if (decoder == null) unread = "coding-not-read";
        }
        var tee: RequestTee = .{ .detector = if (self.detector) |*d| d else null, .body = reader };
        var early = false;

        while (!body.done()) {
            if (rest.len == 0) {
                // The host may answer before the body ends, with 100 Continue or with a refusal.
                const ready = net.waitEither(client, upstream, idle_ms) catch |err| return err;
                if (ready == .second) {
                    if (try self.interimOrEarly()) {
                        early = true;
                        break;
                    }
                    continue;
                }
                const n = try client.read(self.cbuf[0..read_max], idle_ms);
                if (n == 0) return error.Closed;
                rest.* = self.cbuf[0..n];
            }
            // Everything of this piece that belongs to the body goes on in one write, as it came.
            var used: usize = 0;
            while (used < rest.len and !body.done()) {
                const seg = body.next(rest.*[used..]) catch |err| {
                    // What was well-formed before the break was the program's to send.
                    try upstream.writeAll(rest.*[0..used], idle_ms);
                    self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                    return error.Cut;
                };
                const bytes = rest.*[used..][0..seg.len];
                // A placeholder in a request's trailer is noted as anywhere else.
                if (seg.kind == .trailer) {
                    if (self.detector) |*d| d.feed(bytes);
                }
                if (seg.kind == .content and unread == null) {
                    if (decoder) |*d| {
                        d.feed(bytes, self.dscratch, &tee) catch |err| {
                            unread = if (err == error.TooLarge) "unpacks-past-the-limit" else "not-what-its-coding-says";
                        };
                    } else {
                        tee.plain(bytes);
                    }
                }
                used += seg.len;
            }
            try upstream.writeAll(rest.*[0..used], idle_ms);
            rest.* = rest.*[used..];
        }
        if (unread) |why| self.note("\"request-body-not-read\",\"why\":\"{s}\",\"coding\":\"{s}\"", .{ why, coding.name() });
        if (self.detector) |*d| {
            for (d.found.slice()) |r| {
                self.note("\"placeholder-seen\",\"secret\":\"{s}\",\"where\":\"body\",\"form\":\"{s}\",\"at\":{d}", .{ self.placeholderName(r.secret), r.kind.name(), r.at });
            }
            if (d.found.more > 0) self.note("\"placeholder-seen\",\"where\":\"body\",\"more\":{d}", .{d.found.more});
        }
        return early;
    }

    /// The name of the secret whose placeholder has index `index` in the placeholders' set.
    fn placeholderName(self: *Exchange, index: u32) []const u8 {
        var n: u32 = 0;
        for (self.conn.shared.cfg.secrets) |s| {
            if (s.placeholder.len < 8) continue;
            if (n == index) return s.name;
            n += 1;
        }
        return "";
    }

    /// The host sent something while the request's body was still coming. An interim reply is
    /// forwarded; anything else is a reply ahead of time, left for the caller.
    fn interimOrEarly(self: *Exchange) OneError!bool {
        const upstream = &self.conn.upstream;
        const n = try upstream.read(self.ubuf[self.ulen..], idle_ms);
        if (n == 0) return error.Closed;
        self.ulen += n;
        const end = (http1.headEnd(self.ubuf[0..self.ulen]) catch return true) orelse return false;
        var response: http1.Response = undefined;
        response.parse(self.ubuf[0..end]) catch return true;
        if (response.status >= 200 or response.status == 101) return true;
        try self.searchHead(self.ubuf[0..end], &response);
        try self.conn.client.writeAll(self.ubuf[0..end], idle_ms);
        std.mem.copyForwards(u8, self.ubuf[0 .. self.ulen - end], self.ubuf[end..self.ulen]);
        self.ulen -= end;
        return false;
    }

    /// Searches a head the host sent before its reply (`1xx`, `101`) as the final head is: a
    /// value is replaced in place, and a value in what frames the reply cuts it.
    fn searchHead(self: *Exchange, head: []u8, response: *const http1.Response) OneError!void {
        const hs = self.host_set orelse return;
        var removals: redact.Removals = .{};
        escaped.redactAll(self.gpa, &hs.set, head, &removals, .{ .lines = false }) catch return self.cut("out-of-memory");
        if (removals.count() == 0) return;
        self.noteRemovals(&removals, "header");
        var again: http1.Response = undefined;
        again.parse(head) catch return self.cut("value-in-the-framing");
        if (again.status != response.status or again.fields.upgrade_websocket != response.fields.upgrade_websocket) return self.cut("value-in-the-framing");
    }

    fn cut(self: *Exchange, why: []const u8) OneError {
        self.note("\"reply-cut\",\"why\":\"{s}\"", .{why});
        return error.Cut;
    }

    fn noteRemovals(self: *Exchange, removals: *const redact.Removals, where: []const u8) void {
        const hs = self.host_set.?;
        for (removals.slice()) |r| {
            self.note("\"secret-removed\",\"secret\":\"{s}\",\"from\":\"{s}\",\"form\":\"{s}\",\"at\":{d},\"bytes\":{d}", .{ hs.names[r.secret], where, r.kind.name(), r.at, r.len });
        }
        if (removals.more > 0) self.note("\"secret-removed\",\"from\":\"{s}\",\"more\":{d}", .{ where, removals.more });
    }

    /// Forwards one reply. Returns whether the connection can carry another request.
    fn relayReply(self: *Exchange, response: *const http1.Response, head_len: usize, is_head: bool, route: ?model.Route) OneError!bool {
        const shared = self.conn.shared;
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        const head = self.ubuf[0..head_len];
        const kind = response.body(is_head);
        const coding = decode.codingOf(if (response.fields.content_encoding) |s| s.of(head) else null);

        const reader = &self.reply_body;
        if (route) |r| {
            const content_type = if (response.fields.content_type) |s| s.of(head) else "";
            const framing: model.Framing = if (std.ascii.startsWithIgnoreCase(content_type, "text/event-stream")) .events else .json;
            if (shared.decoders) |d| self.reply_body.reader = d.open(r, .reply, framing, self.sink.sink());
            // What the provider says of its limits travels in headers, under each provider's own
            // names: they are recorded as they are.
            for (response.headers()) |h| {
                const name = h.name.of(head);
                const lower = std.ascii.startsWithIgnoreCase;
                if (lower(name, "anthropic-ratelimit-") or lower(name, "x-ratelimit-") or lower(name, "x-codex-") or lower(name, "retry-after") or lower(name, "request-id") or lower(name, "x-request-id")) {
                    var n_buf: [80]u8 = undefined;
                    var v_buf: [200]u8 = undefined;
                    self.note("\"model\",\"side\":\"reply\",\"header\":\"{s}\",\"value\":\"{s}\"", .{ rec.esc(&n_buf, name), rec.esc(&v_buf, h.value.of(head)) });
                }
            }
        }
        self.note("\"reply\",\"status\":{d},\"coding\":\"{s}\",\"body\":\"{t}\"", .{ response.status, coding.name(), kind });

        var rest = self.ubuf[head_len..self.ulen];
        defer {
            std.mem.copyForwards(u8, self.ubuf[0..rest.len], rest);
            self.ulen = rest.len;
        }
        var body = http1.Body.init(kind);
        var to_body: ToBody = .{ .body = reader };
        defer if (reader.reader) |rd| {
            const read = rd.finishReply();
            reader.release();
            if (read.unread > 0 or read.lone_halves > 0) self.note("\"model\",\"side\":\"reply\",\"documents\":{d},\"not_read\":{d},\"lone_utf16_halves\":{d}", .{ read.documents, read.unread, read.lone_halves });
        };

        const hs = self.host_set orelse {
            // No secret goes to this host: nothing to search for, the reply passes as it came.
            try client.writeAll(head, idle_ms);
            var decoder: ?decode.Decoder = null;
            defer if (decoder) |*d| d.deinit();
            var decodable = true;
            if (coding != .identity and reader.reader != null) {
                decoder = decode.Decoder.init(coding, reply_decode_max) catch null;
                decodable = decoder != null;
            }
            while (!body.done()) {
                if (rest.len == 0) {
                    const n = try upstream.read(self.ubuf[0..read_max], idle_ms);
                    if (n == 0) {
                        if (kind == .until_close) break;
                        return error.Cut;
                    }
                    rest = self.ubuf[0..n];
                }
                // Everything of this piece that belongs to the reply goes on in one write.
                var used: usize = 0;
                while (used < rest.len and !body.done()) {
                    const seg = body.next(rest[used..]) catch |err| {
                        try client.writeAll(rest[0..used], idle_ms);
                        return self.cut(http1.refusalName(err));
                    };
                    const bytes = rest[used..][0..seg.len];
                    if (seg.kind == .content and reader.reader != null and decodable) {
                        if (decoder) |*d| {
                            d.feed(bytes, self.dscratch, &to_body) catch {
                                decodable = false;
                            };
                        } else {
                            to_body.plain(bytes);
                        }
                    }
                    used += seg.len;
                }
                try client.writeAll(rest[0..used], idle_ms);
                rest = rest[used..];
            }
            return kind != .until_close and !response.fields.connection_close;
        };

        // The head: a value in a header is replaced in place. If that changed how the reply is
        // framed, the reply cannot be forwarded as the host meant it.
        var removals: redact.Removals = .{};
        escaped.redactAll(self.gpa, &hs.set, head, &removals, .{ .lines = false }) catch return self.cut("out-of-memory");
        if (removals.count() > 0) {
            self.noteRemovals(&removals, "header");
            var again: http1.Response = undefined;
            again.parse(head) catch return self.cut("value-in-the-framing");
            if (again.status != response.status or !std.meta.eql(again.body(is_head), kind) or
                decode.codingOf(if (again.fields.content_encoding) |s| s.of(head) else null) != coding) return self.cut("value-in-the-framing");
        }

        if (coding == .identity) {
            try client.writeAll(head, idle_ms);
            const r = &self.redactor.?;
            r.reset();
            while (!body.done()) {
                if (rest.len == 0) {
                    const n = try upstream.read(self.ubuf[0..read_max], idle_ms);
                    if (n == 0) {
                        if (kind == .until_close) break;
                        return error.Cut;
                    }
                    rest = self.ubuf[0..n];
                }
                const seg = body.next(rest) catch |err| return self.cut(http1.refusalName(err));
                const bytes = rest[0..seg.len];
                switch (seg.kind) {
                    .content, .trailer => {
                        r.content(bytes) catch return self.cut("held-too-much");
                        if (seg.kind == .content) to_body.plain(bytes);
                    },
                    .framing => r.framing(bytes) catch return self.cut("held-too-much"),
                    .end => {},
                }
                rest = rest[seg.len..];
                const ready = r.ready();
                if (ready.len > 0) {
                    try client.writeAll(ready, idle_ms);
                    r.consume(ready.len);
                }
            }
            r.finish();
            try client.writeAll(r.ready(), idle_ms);
            r.consume(r.ready().len);
            self.noteRemovals(&r.removals, "body");
            return kind != .until_close and !response.fields.connection_close;
        }

        if (coding == .unknown) return self.cut("coding-not-read");

        // A compressed reply short enough to hold whole: searched before any of it goes on.
        if (kind == .length and kind.length <= shared.cfg.hold_whole_max) {
            return self.relayHeldWhole(response, head, kind.length, coding, &rest, &to_body);
        }

        // A compressed reply that streams: its bytes go on as they came, behind a decoded copy
        // that is searched. A value found cuts it.
        try client.writeAll(head, idle_ms);
        var relay = guard.Relay.init(self.gpa, &hs.set, coding, reply_decode_max, held_max) catch return self.cut("out-of-memory");
        defer relay.deinit(self.gpa);
        // The trailer, and the framing after it: no coding applies to it. Held, and searched
        // whole as a head is, before it goes.
        var tail: std.ArrayList(u8) = .empty;
        defer {
            std.crypto.secureZero(u8, tail.items);
            tail.deinit(self.gpa);
        }
        while (true) {
            var ended = body.done();
            if (!ended and rest.len == 0) {
                const n = try upstream.read(self.ubuf[0..read_max], idle_ms);
                if (n == 0) {
                    if (kind != .until_close) return error.Cut;
                    ended = true;
                } else {
                    rest = self.ubuf[0..n];
                }
            }
            // One piece as it came from the host, framing and content.
            while (rest.len > 0 and !body.done()) {
                const seg = body.next(rest) catch |err| return self.cut(http1.refusalName(err));
                if (seg.kind == .trailer or tail.items.len > 0) {
                    tail.appendSlice(self.gpa, rest[0..seg.len]) catch return self.cut("out-of-memory");
                } else {
                    relay.take(self.gpa, rest[0..seg.len], seg.kind == .content, &to_body) catch return self.cut("out-of-memory");
                }
                rest = rest[seg.len..];
            }
            ended = ended or body.done();
            switch (relay.decide(ended)) {
                .send => |n| {
                    if (n > 0) {
                        try client.writeAll(relay.heldBytes()[0..n], idle_ms);
                        relay.sent(n);
                    }
                },
                .held_too_much => return self.cut("held-too-much"),
                .cut => |why| {
                    self.noteRemovals(&relay.g.det.found, "body");
                    self.noteRemovals(&relay.g.raw.found, "body-as-sent");
                    return self.cut(switch (why) {
                        .value_found => "value-in-a-compressed-reply",
                        .not_decodable => "not-what-its-coding-says",
                        .too_large => "unpacks-past-the-limit",
                        .none => unreachable,
                    });
                },
            }
            if (ended) break;
        }
        if (tail.items.len > 0) {
            var tail_removals: redact.Removals = .{};
            escaped.redactAll(self.gpa, &hs.set, tail.items, &tail_removals, .{ .lines = false }) catch return self.cut("out-of-memory");
            self.noteRemovals(&tail_removals, "trailer");
            try client.writeAll(tail.items, idle_ms);
        }
        return kind != .until_close and !response.fields.connection_close;
    }

    const Plain = struct {
        list: *std.ArrayList(u8),
        gpa: std.mem.Allocator,
        failed: bool = false,
        pub fn plain(p: *Plain, bytes: []const u8) void {
            p.list.appendSlice(p.gpa, bytes) catch {
                p.failed = true;
            };
        }
    };

    /// Holds a compressed reply of a known, small length whole. With no value in it, it goes on
    /// as it came. With one, the value is replaced in the decoded body, which is written again
    /// in the same coding, uncompressed, with its new length: the one change this boundary makes
    /// to a reply's framing, and it is recorded.
    fn relayHeldWhole(self: *Exchange, response: *const http1.Response, head: []u8, length: u64, coding: decode.Coding, rest: *[]u8, to_body: *ToBody) OneError!bool {
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        const hs = self.host_set.?;
        const gpa = self.gpa;
        const wire = gpa.alloc(u8, @intCast(length)) catch return self.cut("out-of-memory");
        defer {
            // The host's bytes as they came: they may hold a value it sent back.
            std.crypto.secureZero(u8, wire);
            gpa.free(wire);
        }
        var have: usize = 0;
        while (have < wire.len) {
            if (rest.len == 0) {
                const n = try upstream.read(self.ubuf[0..read_max], idle_ms);
                if (n == 0) return error.Cut;
                rest.* = self.ubuf[0..n];
            }
            const n = @min(rest.len, wire.len - have);
            @memcpy(wire[have..][0..n], rest.*[0..n]);
            have += n;
            rest.* = rest.*[n..];
        }
        var plain_list: std.ArrayList(u8) = .empty;
        defer {
            std.crypto.secureZero(u8, plain_list.items);
            plain_list.deinit(gpa);
        }
        var sink: Plain = .{ .list = &plain_list, .gpa = gpa };
        var dec = decode.Decoder.init(coding, held_decode_max) catch return self.cut("out-of-memory");
        defer dec.deinit();
        dec.feed(wire, self.dscratch, &sink) catch |err| {
            if (err != error.TooLarge) return self.cut("not-what-its-coding-says");
            // Too large to hold decoded: searched as a reply that streams, from the bytes held.
            std.crypto.secureZero(u8, plain_list.items);
            plain_list.clearAndFree(gpa);
            return self.relayHeldStreaming(response, head, wire, coding, to_body);
        };
        if (sink.failed) return self.cut("out-of-memory");
        if (!dec.atEnd()) return self.cut("not-what-its-coding-says");

        var removals: redact.Removals = .{};
        escaped.redactAll(gpa, &hs.set, plain_list.items, &removals, .{}) catch return self.cut("out-of-memory");
        to_body.plain(plain_list.items);
        // The bytes as they came are searched too: what the decoder stepped over reaches the
        // program as it is. Written again from the decoded body, they are gone.
        var wire_found: redact.Removals = .{};
        {
            var det = redact.Detector.init(gpa, &hs.set) catch return self.cut("out-of-memory");
            defer det.deinit(gpa);
            det.feed(wire);
            wire_found = det.found;
        }
        const keep = !response.fields.connection_close;
        if (removals.count() == 0 and wire_found.count() == 0) {
            try client.writeAll(head, idle_ms);
            try client.writeAll(wire, idle_ms);
            return keep;
        }
        self.noteRemovals(&removals, "body");
        self.noteRemovals(&wire_found, "body-as-sent");
        const again = stored.encode(gpa, coding, plain_list.items) catch return self.cut("out-of-memory");
        defer gpa.free(again);
        // The head, with the new length in place of the old.
        const cl = for (response.headers()) |h| {
            if (http1.eqlIgnoreCase(h.name.of(head), "content-length")) break h.value;
        } else return self.cut("value-in-the-framing");
        var len_buf: [24]u8 = undefined;
        const len_text = std.fmt.bufPrint(&len_buf, "{d}", .{again.len}) catch unreachable;
        self.note("\"reply-rewritten\",\"why\":\"value-in-a-compressed-reply\",\"length_was\":{d},\"length_is\":{d}", .{ length, again.len });
        try client.writeAll(head[0..cl.start], idle_ms);
        try client.writeAll(len_text, idle_ms);
        try client.writeAll(head[cl.end..], idle_ms);
        try client.writeAll(again, idle_ms);
        return keep;
    }

    fn cutFrames(self: *Exchange, f: *HostFrames, err: HostFrames.FeedError) OneError {
        self.noteRemovals(&f.r.removals, "websocket");
        self.noteRemovals(&f.control_removals, "websocket-control");
        return self.cut(switch (err) {
            error.MaskedByHost => "websocket-frame-masked-by-host",
            error.CompressedNotRead => "websocket-message-compressed",
            error.BadFrame, error.BadControlFrame, error.BadSequence => "websocket-frame-malformed",
            error.HeldTooMuch => "held-too-much",
            error.OutOfMemory => "out-of-memory",
        });
    }

    /// A reply held whole whose decoded body is too large to hold: the bytes held go through
    /// the streaming guard, which keeps at most 64 KiB of what they decode to.
    fn relayHeldStreaming(self: *Exchange, response: *const http1.Response, head: []u8, wire: []const u8, coding: decode.Coding, to_body: *ToBody) OneError!bool {
        const client = &self.conn.client;
        const hs = self.host_set.?;
        var relay = guard.Relay.init(self.gpa, &hs.set, coding, reply_decode_max, held_max) catch return self.cut("out-of-memory");
        defer relay.deinit(self.gpa);
        relay.take(self.gpa, wire, true, to_body) catch return self.cut("out-of-memory");
        switch (relay.decide(true)) {
            .send => |n| {
                try client.writeAll(head, idle_ms);
                try client.writeAll(relay.heldBytes()[0..n], idle_ms);
                relay.sent(n);
            },
            .held_too_much => return self.cut("held-too-much"),
            .cut => |why| {
                self.noteRemovals(&relay.g.det.found, "body");
                self.noteRemovals(&relay.g.raw.found, "body-as-sent");
                return self.cut(switch (why) {
                    .value_found => "value-in-a-compressed-reply",
                    .not_decodable => "not-what-its-coding-says",
                    .too_large => "unpacks-past-the-limit",
                    .none => unreachable,
                });
            },
        }
        return !response.fields.connection_close;
    }

    /// After `101 Switching Protocols`: the connection is a WebSocket. Its frames pass as they
    /// come, and on a model host each text message is read as a document of the format.
    fn relayUpgraded(self: *Exchange, route: ?model.Route, head_len: usize) OneError!void {
        const shared = self.conn.shared;
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        var up_tap: ?Tap = null;
        var down_tap: ?Tap = null;
        defer self.reply_body.release();
        defer self.request_body.release();
        if (route) |r| {
            if (shared.decoders) |d| {
                self.request_body.reader = d.open(r, .request, .messages, self.sink.sink());
                self.reply_body.reader = d.open(r, .reply, .messages, self.sink.sink());
            }
            up_tap = .{ .body = &self.request_body };
            down_tap = .{ .body = &self.reply_body };
        }
        // What the host sends is searched frame by frame when a value went to it.
        var frames: ?HostFrames = null;
        if (self.redactor) |*r| {
            r.reset();
            frames = .{ .r = r, .set = &self.host_set.?.set, .gpa = self.gpa };
        }
        // What already came after the two heads.
        if (self.ulen > head_len) {
            const early = self.ubuf[head_len..self.ulen];
            if (down_tap) |*t| t.bytes(early);
            if (frames) |*f| {
                f.feed(early) catch |err| return self.cutFrames(f, err);
                try f.flush(client);
            } else try client.writeAll(early, idle_ms);
        }
        self.ulen = 0;
        if (self.clen > 0) {
            if (up_tap) |*t| t.bytes(self.cbuf[0..self.clen]);
            try upstream.writeAll(self.cbuf[0..self.clen], idle_ms);
            self.clen = 0;
        }
        if (frames) |*f| {
            const err = tunnelFrames(client, upstream, if (up_tap) |*t| t else null, if (down_tap) |*t| t else null, f);
            if (err) |e| {
                return self.cutFrames(f, e);
            }
            self.noteRemovals(&f.r.removals, "websocket");
            self.noteRemovals(&f.control_removals, "websocket-control");
        } else tunnel(client, upstream, if (up_tap) |*t| t else null, if (down_tap) |*t| t else null);
        if (up_tap) |up| if (down_tap) |down| {
            const replies: model.ReplyRead = if (self.reply_body.reader) |rd| rd.finishReply() else .{ .documents = 0, .unread = 0, .lone_halves = 0 };
            self.note("\"websocket\",\"sent_not_read\":{d},\"received_not_read\":{d}", .{ up.unread, down.unread + replies.unread });
        };
    }
};
