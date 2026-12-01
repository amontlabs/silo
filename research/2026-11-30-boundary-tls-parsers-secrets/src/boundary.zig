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
const call = @import("call.zig");
const facts = @import("facts.zig");
const ws = @import("ws.zig");
const rec = @import("record.zig");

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

const HostSet = struct {
    host: []const u8,
    set: match.Set,
    /// The name of each secret of the set, in its order.
    names: []const []const u8,
};

const Leaf = struct { host: []u8, der: []u8 };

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
        self.leaf_key_len = mint.privateKeyDer(self.leaf_key, &self.leaf_key_der).len;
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
                    // kind makes public, when the configuration names one.
                    const other_from = @min(cfg.known_prefix[oi], other.value.len);
                    try ins.append(a, .{ .value = other.value[other_from..], .mask = try maskFor(a, other, other_from) });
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
        for (self.leaves.items) |leaf| {
            if (std.mem.eql(u8, leaf.host, host)) return leaf.der;
        }
        var serial: [16]u8 = undefined;
        net.entropy(&serial);
        const now = @divTrunc(net.nowMs(), 1000);
        const der = try mint.leafCertificate(self.gpa, &self.authority, self.leaf_key.public_key, host, serial, now, 30);
        try self.leaves.append(self.gpa, .{ .host = try self.gpa.dupe(u8, host), .der = der });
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

/// Reads `CONNECT host:port`, answers it, and returns the name it gave.
fn readConnect(fd: net.Fd, name_buf: []u8) ?[]const u8 {
    var s: net.Stream = .{ .fd = fd };
    var buf: [4096]u8 = undefined;
    var got: usize = 0;
    const end = while (true) {
        if (got == buf.len) return null;
        // One byte at a time near the end, so nothing after the head is taken from the socket.
        const n = s.read(buf[got..][0..1], handshake_ms) catch return null;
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
    s.writeAll("HTTP/1.1 200 Connection established\r\n\r\n", handshake_ms) catch return null;
    @memcpy(name_buf[0..colon], target[0..colon]);
    return name_buf[0..colon];
}

pub fn serve(shared: *Shared, fd: net.Fd, way: Way) void {
    var name_buf: [256]u8 = undefined;
    var asked: ?net.Address = null;
    var named: ?[]const u8 = null;
    switch (way) {
        .handoff => asked = readHandoff(fd) orelse {
            net.close(fd);
            return;
        },
        .connect => named = readConnect(fd, &name_buf) orelse {
            net.close(fd);
            return;
        },
    }
    var conn: Connection = .{ .shared = shared, .id = shared.next_id.fetchAdd(1, .monotonic), .client = .{ .fd = fd }, .asked = asked, .named = named };
    conn.run();
}

const Connection = struct {
    shared: *Shared,
    id: u64,
    client: net.Stream,
    upstream: net.Stream = .{ .fd = -1 },
    asked: ?net.Address,
    named: ?[]const u8,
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
        // The address is the one the boundary finds for the name, whatever the computer asked for.
        var host_z: [255]u8 = undefined;
        @memcpy(host_z[0..self.host.len], self.host);
        host_z[self.host.len] = 0;
        const address = cfg.addressOf(self.host) orelse net.resolve(host_z[0..self.host.len :0], 443) orelse {
            self.refuse("name-not-found", clienthello.alert_unrecognized_name, &hello);
            return;
        };
        if (!cfg.isRead(self.host)) {
            if (hello.has_ech and cfg.mode == .limited and cfg.ech == .refuse) {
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

/// Writes facts of a model call to the record. A tool call's input is counted, with its first
/// bytes kept, and written when the call ends.
const RecordSink = struct {
    record: *rec.Record,
    conn: u64,
    request: u64,
    side: facts.Side,
    inputs: [16]Input = @splat(.{}),

    const Input = struct {
        bytes: u64 = 0,
        preview: [96]u8 = undefined,
        preview_len: usize = 0,
    };

    pub fn fact(s: *RecordSink, f: facts.Fact) void {
        var buf: [1024]u8 = undefined;
        var esc_buf: [1400]u8 = undefined;
        switch (f) {
            .tool_input => |v| {
                if (v.index >= s.inputs.len) return;
                const in = &s.inputs[v.index];
                in.bytes += v.bytes.len;
                const n = @min(v.bytes.len, in.preview.len - in.preview_len);
                @memcpy(in.preview[in.preview_len..][0..n], v.bytes[0..n]);
                in.preview_len += n;
            },
            .tool_call_end => |index| {
                if (index >= s.inputs.len) return;
                const in = &s.inputs[index];
                s.record.write("\"kind\":\"model\",\"id\":{d},\"request\":{d},\"side\":\"{t}\",\"fact\":\"tool_input index={d} bytes={d} starts={s}\"", .{ s.conn, s.request, s.side, index, in.bytes, rec.esc(&esc_buf, in.preview[0..in.preview_len]) });
                in.* = .{};
            },
            else => {
                const text = facts.asText(&buf, f).?;
                s.record.write("\"kind\":\"model\",\"id\":{d},\"request\":{d},\"side\":\"{t}\",\"fact\":\"{s}\"", .{ s.conn, s.request, s.side, rec.esc(&esc_buf, text) });
            },
        }
    }
};

const ModelBody = call.Body(RecordSink);

/// Reads the WebSocket frames of one direction and gives each text message to a parser.
const Tap = struct {
    frames: ws.Reader = .{},
    body: *ModelBody,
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
    body: ?*ModelBody,
    pub fn plain(t: *ToBody, bytes: []const u8) void {
        if (t.body) |b| b.plain(bytes);
    }
};

/// Gives decoded bytes of a request to the search for placeholders and to the parser.
const RequestTee = struct {
    detector: ?*redact.Detector,
    body: ?*ModelBody,
    pub fn plain(t: *RequestTee, bytes: []const u8) void {
        if (t.detector) |d| d.feed(bytes);
        if (t.body) |b| b.plain(bytes);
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
    request_body: ModelBody = undefined,
    reply_body: ModelBody = undefined,
    request_sink: RecordSink = undefined,
    reply_sink: RecordSink = undefined,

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
        gpa.free(self.cbuf);
        gpa.free(self.ubuf);
        gpa.free(self.out);
        gpa.free(self.scratch);
        gpa.free(self.dscratch);
        gpa.destroy(self);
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
        request.parse(head, self.conn.host, 443) catch |err| {
            self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
            self.answer("400 Bad Request", http1.refusalName(err));
            return false;
        };
        const is_head = std.mem.eql(u8, request.method.of(head), "HEAD");
        const path = request.path.of(head);
        const route: ?call.Route = if (config.Config.inList(shared.cfg.model_hosts, self.conn.host)) call.route(path) else null;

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
            self.note("\"request\",\"method\":\"{s}\",\"path\":\"{s}\",\"swaps\":{d},\"format\":\"{s}\"", .{ request.method.of(head), rec.esc(&path_buf, path), swapped.swaps().len, if (route) |r| r.format.name() else "" });
        }
        const sent = upstream.writeAll(swapped.head, idle_ms);
        std.crypto.secureZero(u8, self.out[0..swapped.head.len]);
        std.crypto.secureZero(u8, self.scratch);
        try sent;

        // The request's body, as it came.
        var request_reader: ?*ModelBody = null;
        if (route) |r| {
            self.request_sink = .{ .record = shared.record, .conn = self.conn.id, .request = self.requests, .side = .request };
            self.request_body.init(r.format, .request, .json, &self.request_sink);
            request_reader = &self.request_body;
            if (r.model) |m| self.request_sink.fact(.{ .model_asked = m });
        }
        const request_coding = decode.codingOf(if (request.fields.content_encoding) |s| s.of(head) else null);
        const upgrade = request.fields.upgrade_websocket;
        var rest = self.cbuf[head_len..self.clen];
        var body = http1.Body.init(request.body);
        const early_reply = try self.relayRequestBody(&body, &rest, request_coding, request_reader);
        if (request_reader) |rb| rb.finish();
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
            if (response.status == 101 and upgrade) {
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
    fn relayRequestBody(self: *Exchange, body: *http1.Body, rest: *[]u8, coding: decode.Coding, reader: ?*ModelBody) OneError!bool {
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
        try self.conn.client.writeAll(self.ubuf[0..end], idle_ms);
        std.mem.copyForwards(u8, self.ubuf[0 .. self.ulen - end], self.ubuf[end..self.ulen]);
        self.ulen -= end;
        return false;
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
    fn relayReply(self: *Exchange, response: *const http1.Response, head_len: usize, is_head: bool, route: ?call.Route) OneError!bool {
        const shared = self.conn.shared;
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        const head = self.ubuf[0..head_len];
        const kind = response.body(is_head);
        const coding = decode.codingOf(if (response.fields.content_encoding) |s| s.of(head) else null);

        var reader: ?*ModelBody = null;
        if (route) |r| {
            self.reply_sink = .{ .record = shared.record, .conn = self.conn.id, .request = self.requests, .side = .reply };
            const content_type = if (response.fields.content_type) |s| s.of(head) else "";
            const framing: call.Framing = if (std.ascii.startsWithIgnoreCase(content_type, "text/event-stream")) .events else .json;
            self.reply_body.init(r.format, .reply, framing, &self.reply_sink);
            reader = &self.reply_body;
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
        defer if (reader) |rb| {
            rb.finish();
            if (rb.unread > 0) self.note("\"model\",\"side\":\"reply\",\"documents\":{d},\"not_read\":{d}", .{ rb.documents, rb.unread });
        };

        const hs = self.host_set orelse {
            // No secret goes to this host: nothing to search for, the reply passes as it came.
            try client.writeAll(head, idle_ms);
            var decoder: ?decode.Decoder = null;
            defer if (decoder) |*d| d.deinit();
            var decodable = true;
            if (coding != .identity and reader != null) {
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
                    if (seg.kind == .content and reader != null and decodable) {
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
        redact.redactWhole(self.gpa, &hs.set, head, &removals) catch return self.cut("out-of-memory");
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
        var g = guard.Guard.init(self.gpa, &hs.set, coding, reply_decode_max) catch return self.cut("out-of-memory");
        defer g.deinit(self.gpa);
        var held: std.ArrayList(u8) = .empty;
        defer {
            std.crypto.secureZero(u8, held.items);
            held.deinit(self.gpa);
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
            // One piece as it came from the host, framing and content.
            var piece_len: usize = 0;
            while (piece_len < rest.len and !body.done()) {
                const seg = body.next(rest[piece_len..]) catch |err| return self.cut(http1.refusalName(err));
                if (seg.kind == .content) g.content(rest[piece_len..][0..seg.len], &to_body);
                piece_len += seg.len;
            }
            const piece = rest[0..piece_len];
            rest = rest[piece_len..];
            switch (if (body.done()) g.finish() else g.verdict()) {
                .forward => {
                    if (held.items.len > 0) {
                        try client.writeAll(held.items, idle_ms);
                        std.crypto.secureZero(u8, held.items);
                        held.clearRetainingCapacity();
                    }
                    try client.writeAll(piece, idle_ms);
                },
                .hold => {
                    if (held.items.len + piece.len > held_max) return self.cut("held-too-much");
                    held.appendSlice(self.gpa, piece) catch return self.cut("out-of-memory");
                },
                .cut => {
                    self.noteRemovals(&g.det.found, "body");
                    return self.cut(switch (g.cut) {
                        .value_found => "value-in-a-compressed-reply",
                        .not_decodable => "not-what-its-coding-says",
                        .too_large => "unpacks-past-the-limit",
                        .none => unreachable,
                    });
                },
            }
        }
        if (g.finish() == .cut) {
            self.noteRemovals(&g.det.found, "body");
            return self.cut("value-in-a-compressed-reply");
        }
        try client.writeAll(held.items, idle_ms);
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
        defer gpa.free(wire);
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
        var dec = decode.Decoder.init(coding, reply_decode_max) catch return self.cut("out-of-memory");
        defer dec.deinit();
        dec.feed(wire, self.dscratch, &sink) catch |err| return self.cut(if (err == error.TooLarge) "unpacks-past-the-limit" else "not-what-its-coding-says");
        if (sink.failed) return self.cut("out-of-memory");
        if (!dec.atEnd()) return self.cut("not-what-its-coding-says");

        var removals: redact.Removals = .{};
        redact.redactWhole(gpa, &hs.set, plain_list.items, &removals) catch return self.cut("out-of-memory");
        to_body.plain(plain_list.items);
        const keep = !response.fields.connection_close;
        if (removals.count() == 0) {
            try client.writeAll(head, idle_ms);
            try client.writeAll(wire, idle_ms);
            return keep;
        }
        self.noteRemovals(&removals, "body");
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

    /// After `101 Switching Protocols`: the connection is a WebSocket. Its frames pass as they
    /// come, and on a model host each text message is read as a document of the format.
    fn relayUpgraded(self: *Exchange, route: ?call.Route, head_len: usize) OneError!void {
        const shared = self.conn.shared;
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        var up_tap: ?Tap = null;
        var down_tap: ?Tap = null;
        if (route) |r| {
            self.request_sink = .{ .record = shared.record, .conn = self.conn.id, .request = self.requests, .side = .request };
            self.reply_sink = .{ .record = shared.record, .conn = self.conn.id, .request = self.requests, .side = .reply };
            self.request_body.init(r.format, .request, .messages, &self.request_sink);
            self.reply_body.init(r.format, .reply, .messages, &self.reply_sink);
            up_tap = .{ .body = &self.request_body };
            down_tap = .{ .body = &self.reply_body };
        }
        // What already came after the two heads.
        if (self.ulen > head_len) {
            const early = self.ubuf[head_len..self.ulen];
            if (down_tap) |*t| t.bytes(early);
            try client.writeAll(early, idle_ms);
        }
        self.ulen = 0;
        if (self.clen > 0) {
            if (up_tap) |*t| t.bytes(self.cbuf[0..self.clen]);
            try upstream.writeAll(self.cbuf[0..self.clen], idle_ms);
            self.clen = 0;
        }
        tunnel(client, upstream, if (up_tap) |*t| t else null, if (down_tap) |*t| t else null);
        if (route != null) {
            self.reply_body.finish();
            self.note("\"websocket\",\"sent_not_read\":{d},\"received_not_read\":{d}", .{ up_tap.?.unread + self.request_body.unread, down_tap.?.unread + self.reply_body.unread });
        }
    }
};
