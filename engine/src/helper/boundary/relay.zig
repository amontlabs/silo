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
const builtin = @import("builtin");
const c = std.c;
const net = @import("net.zig");
const egress = @import("egress.zig");
const dns = @import("dns.zig");
const tls = @import("tls.zig");
const config = @import("config.zig");
const policy = @import("policy.zig");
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
/// What a limited computer's request to a model host may hold, read whole before it is sent.
const request_hold_max = 32 * 1024 * 1024;

const HostSet = struct {
    host: []const u8,
    set: match.Set,
    /// The name of each secret of the set, in its order.
    names: []const []const u8,
    /// False once a newer policy detached a value of the set: the set is freed and its values
    /// wiped, and no connection reaches the host by this policy.
    live: bool = true,
};

const Leaf = struct { host: []u8, der: []u8, made: i64 };
/// How long a certificate made for a host lives, and how long it is used: a new one is made a
/// week before the old one ends, so a helper that runs for months never presents an expired one.
const leaf_days = 30;
const leaf_used_days = leaf_days - 7;

/// One policy, with what the boundary works out of it: the search of each host a secret goes
/// to, every placeholder, every value. Each connection holds the one it was decided by, and
/// reads only it; it is freed, its values wiped, once a newer one is in force and the last
/// connection that holds it has left.
pub const Applied = struct {
    gpa: std.mem.Allocator,
    cfg: config.Config,
    host_sets: []HostSet = &.{},
    /// Every placeholder Silo gave any computer, to note where one is seen.
    placeholders: ?match.Set = null,
    /// Every value of this policy, for the record's last search.
    values: ?match.Set = null,
    refs: std.atomic.Value(usize) = .init(1),
    /// Guards `host_sets` against `wipeDetached`, which may run while a connection this policy
    /// still decides looks up its host's search.
    sets_mutex: c.pthread_mutex_t = .{},

    pub const InitError = error{ OutOfMemory, BadSecrets };

    /// Takes `cfg` over, even when it fails: its values are then wiped and freed.
    pub fn create(gpa: std.mem.Allocator, cfg: config.Config) InitError!*Applied {
        var owned = cfg;
        swap.validate(owned.secrets) catch {
            owned.deinit();
            return error.BadSecrets;
        };
        const self = gpa.create(Applied) catch {
            owned.deinit();
            return error.OutOfMemory;
        };
        self.* = .{ .gpa = gpa, .cfg = owned };
        self.buildSets() catch |err| {
            self.destroy();
            return err;
        };
        return self;
    }

    fn acquire(self: *Applied) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Applied) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }

    fn destroy(self: *Applied) void {
        const gpa = self.gpa;
        for (self.host_sets) |*hs| {
            if (!hs.live) continue;
            hs.set.deinit(gpa);
            gpa.free(hs.names);
        }
        gpa.free(self.host_sets);
        if (self.placeholders) |*s| s.deinit(gpa);
        if (self.values) |*s| s.deinit(gpa);
        self.cfg.deinit();
        gpa.destroy(self);
    }

    /// The policy `p` points into.
    fn of(p: *const config.Config) *Applied {
        return @constCast(@as(*const Applied, @fieldParentPtr("cfg", p)));
    }

    fn valuesSet(self: *const Applied) ?*const match.Set {
        return if (self.values) |*v| v else null;
    }

    /// What replaces a value in a reply: the placeholder when it has the value's length, so the
    /// program reads back what it holds; otherwise as many `*`.
    fn maskFor(a: std.mem.Allocator, secret: swap.Secret, from: usize) ![]const u8 {
        if (secret.placeholder.len == secret.value.len) return secret.placeholder[from..];
        const m = try a.alloc(u8, secret.value.len - from);
        @memset(m, '*');
        return m;
    }

    fn buildSets(self: *Applied) InitError!void {
        const cfg = &self.cfg;
        const gpa = self.gpa;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        // One set per host a secret of this computer goes to.
        var sets: std.ArrayList(HostSet) = .empty;
        errdefer {
            for (sets.items) |*hs| {
                hs.set.deinit(gpa);
                gpa.free(hs.names);
            }
            sets.deinit(gpa);
        }
        var all: std.ArrayList(match.SecretIn) = .empty;
        var phs: std.ArrayList(match.SecretIn) = .empty;
        for (cfg.secrets) |secret| {
            if (secret.placeholder.len >= 8) try phs.append(a, .{ .value = secret.placeholder, .mask = secret.placeholder });
            if (!cfg.holds(secret)) continue;
            try all.append(a, .{ .value = secret.value, .mask = try maskFor(a, secret, 0) });
            for (secret.hosts) |host| {
                const known = for (sets.items) |hs| {
                    if (std.ascii.eqlIgnoreCase(hs.host, host)) break true;
                } else false;
                if (known) continue;
                var ins: std.ArrayList(match.SecretIn) = .empty;
                var names: std.ArrayList([]const u8) = .empty;
                errdefer names.deinit(gpa);
                for (cfg.secrets, 0..) |other, oi| {
                    if (!cfg.holds(other)) continue;
                    if (!config.Config.inList(other.hosts, host)) continue;
                    // The part nothing in the computer knows: after the prefix the secret's
                    // kind makes public. In `runs`, at least after what its placeholder shares
                    // with it, since a run that starts in the public part answers guesses; in
                    // `whole` only the whole value matches, and no guess is answered.
                    const other_from = switch (cfg.removal) {
                        .runs => swap.knownPrefix(other, cfg.known_prefix[oi]),
                        .whole => @min(cfg.known_prefix[oi], other.value.len),
                    };
                    try ins.append(a, .{ .value = other.value[other_from..], .mask = try maskFor(a, other, other_from), .public = other.value[0..other_from] });
                    try names.append(gpa, other.name);
                }
                var set = match.Set.init(gpa, ins.items, .{ .mode = cfg.removal, .window = cfg.window }) catch return error.BadSecrets;
                errdefer set.deinit(gpa);
                const owned_names = try names.toOwnedSlice(gpa);
                sets.append(gpa, .{ .host = host, .set = set, .names = owned_names }) catch {
                    gpa.free(owned_names);
                    return error.OutOfMemory;
                };
            }
        }
        self.host_sets = try sets.toOwnedSlice(gpa);
        if (all.items.len > 0) self.values = match.Set.init(gpa, all.items, .{ .mode = .runs }) catch return error.BadSecrets;
        // A placeholder is noted whole. One whose start comes again in it cannot be followed, and
        // is left out of the search of bodies.
        if (phs.items.len > 0) self.placeholders = match.Set.init(gpa, phs.items, .{ .mode = .whole }) catch null;
    }

    fn setFor(self: *Applied, host: []const u8) ?*const HostSet {
        _ = c.pthread_mutex_lock(&self.sets_mutex);
        defer _ = c.pthread_mutex_unlock(&self.sets_mutex);
        for (self.host_sets) |*hs| {
            if (hs.live and std.ascii.eqlIgnoreCase(hs.host, host)) return hs;
        }
        return null;
    }

    /// Once `next` is in force and every connection it cut has left: wipes each value of this
    /// policy that `next` no longer gives to any host, and the searches that hold it. A
    /// connection still holding this policy holds only values `next` gives unchanged to its host
    /// (`policy.stillAllows`), so none of them reads what is wiped.
    fn wipeDetached(self: *Applied, next: *const config.Config) void {
        const gpa = self.gpa;
        for (self.cfg.secrets) |s| {
            if (!self.cfg.holds(s)) continue;
            const held: policy.Held = .{ .name = s.name, .digest = policy.digestOf(s) };
            const kept = for (s.hosts) |host| {
                if (policy.gives(next, host, held)) break true;
            } else false;
            if (kept) continue;
            _ = c.pthread_mutex_lock(&self.sets_mutex);
            defer _ = c.pthread_mutex_unlock(&self.sets_mutex);
            for (self.host_sets) |*hs| {
                if (!hs.live) continue;
                const holds_it = for (hs.names) |n| {
                    if (std.mem.eql(u8, n, s.name)) break true;
                } else false;
                if (!holds_it) continue;
                hs.set.deinit(gpa);
                gpa.free(hs.names);
                hs.live = false;
            }
            std.crypto.secureZero(u8, @constCast(s.value));
        }
        // The record searches with `next`'s values from now on.
        if (self.values) |*v| v.deinit(gpa);
        self.values = null;
    }
};

/// The policies of one computer: the one in force, every connection decided by one, and how a
/// newer one is applied.
pub const Policies = struct {
    gpa: std.mem.Allocator,
    record: *rec.Record,
    registry: policy.Registry,
    /// The policy in force: the one `registry` decides by.
    current: *Applied,
    /// Older policies a connection still holds: those whose cut connections had not all left
    /// when an apply gave up, and the one being replaced while an apply waits. The record
    /// searches with their values until the last connection holding each has left.
    lingering: std.ArrayList(*Applied) = .empty,
    /// The sets of values of `lingering`, as the record was last handed them.
    older: []*const match.Set = &.{},
    applying: c.pthread_mutex_t = .{},

    pub fn init(gpa: std.mem.Allocator, record: *rec.Record, first: *Applied) Policies {
        record.setValues(first.valuesSet(), &.{});
        return .{ .gpa = gpa, .record = record, .registry = policy.Registry.init(&first.cfg), .current = first };
    }

    pub fn deinit(self: *Policies) void {
        self.record.setValues(null, &.{});
        self.gpa.free(self.older);
        for (self.lingering.items) |l| l.release();
        self.lingering.deinit(self.gpa);
        self.current.release();
    }

    pub const ApplyError = policy.ApplyError || Applied.InitError;

    /// Applies `next`, which it takes over: every connection it no longer allows is cut, and it
    /// returns only once each of them has left, its sockets closed and its values wiped, and
    /// every value `next` detached is wiped. Only then may the helper acknowledge `next`'s
    /// epoch. `error.TimedOut`: `next` is in force, but connections it cut have not left in
    /// `timeout_ms`; the helper must not acknowledge it, and ends the computer's network.
    pub fn apply(self: *Policies, next_cfg: config.Config, timeout_ms: i64) ApplyError!void {
        _ = c.pthread_mutex_lock(&self.applying);
        defer _ = c.pthread_mutex_unlock(&self.applying);
        const next = try Applied.create(self.gpa, next_cfg);
        // Everything the apply needs is taken before anything changes: past `begin`, it cannot
        // fail but by its connections not leaving in time.
        const first_list = self.gpa.alloc(*const match.Set, self.lingering.items.len + 1) catch {
            next.release();
            return error.OutOfMemory;
        };
        const second_list = self.gpa.alloc(*const match.Set, self.lingering.items.len + 1) catch {
            self.gpa.free(first_list);
            next.release();
            return error.OutOfMemory;
        };
        self.lingering.ensureUnusedCapacity(self.gpa, 1) catch {
            self.gpa.free(first_list);
            self.gpa.free(second_list);
            next.release();
            return error.OutOfMemory;
        };
        _ = self.registry.begin(&next.cfg) catch |err| {
            self.gpa.free(first_list);
            self.gpa.free(second_list);
            next.release();
            return err;
        };
        const before = self.current;
        // The apply holds `before` until it has wiped what `next` detached: a publish lets go
        // of an older policy no connection holds, and with no connection open that is `before`.
        before.acquire();
        defer before.release();
        self.current = next;
        // Connections cut by `next` may still write lines while they end: searched with the
        // values they hold.
        self.lingering.appendAssumeCapacity(before);
        self.publish(first_list);
        self.registry.wait(timeout_ms) catch |err| {
            self.gpa.free(second_list);
            return err;
        };
        // Every connection `next` cut has left: those still holding `before` hold only values
        // `next` gives them unchanged, which the record searches with `next`'s.
        for (self.lingering.items, 0..) |l, i| {
            if (l != before) continue;
            _ = self.lingering.swapRemove(i);
            break;
        }
        self.publish(second_list);
        before.wipeDetached(&next.cfg);
        before.release();
    }

    /// Lets go of every older policy no connection holds any more.
    pub fn sweep(self: *Policies) error{OutOfMemory}!void {
        _ = c.pthread_mutex_lock(&self.applying);
        defer _ = c.pthread_mutex_unlock(&self.applying);
        self.publish(try self.gpa.alloc(*const match.Set, self.lingering.items.len));
    }

    /// Lets go of the older policies only this holds, and hands the record the values of the
    /// policy in force and of every older one still held, in `list`, which it takes over and
    /// which has room for one per older policy.
    fn publish(self: *Policies, list: []*const match.Set) void {
        // Decided once: those kept first, those only this holds after. A policy no longer in
        // force gains no connection, so once only this holds it, none ever will again.
        const items = self.lingering.items;
        var kept: usize = 0;
        for (items, 0..) |l, i| {
            if (l.refs.load(.acquire) == 1) continue;
            std.mem.swap(*Applied, &items[kept], &items[i]);
            kept += 1;
        }
        var n: usize = 0;
        for (items[0..kept]) |l| {
            if (l.valuesSet()) |v| {
                list[n] = v;
                n += 1;
            }
        }
        self.record.setValues(self.current.valuesSet(), list[0..n]);
        self.gpa.free(self.older);
        self.older = list;
        // Only now that the record no longer reads them.
        for (items[kept..]) |l| l.release();
        self.lingering.shrinkRetainingCapacity(kept);
    }
};

pub const Shared = struct {
    gpa: std.mem.Allocator,
    record: *rec.Record,
    policies: Policies,
    authority: mint.Authority,
    leaf_key: mint.KeyPair,
    leaf_key_der: [160]u8 = undefined,
    leaf_key_len: usize = 0,
    server_ctx: *tls.Ctx,
    client_ctx: *tls.Ctx,
    leaves: std.ArrayList(Leaf) = .empty,
    leaves_mutex: c.pthread_mutex_t = .{},
    next_id: std.atomic.Value(u64) = .init(1),
    /// The format decoders of model calls, as the helper hands them over.
    decoders: ?model.Decoders = null,
    /// Every address Silo's resolver gave, with the host it answered (`name-lookups`).
    resolved: dns.ResolvedCache = .{},
    /// Where Silo's resolver, and the boundary's own lookups, ask.
    upstream: dns.Upstream = .{},
    /// How the boundary connects to hosts: always held to the deny list and the default route,
    /// but in tests that reach a fixture on loopback.
    dial: net.Dial = .{},
    /// Tests only: a limited computer's connection handed over to an address on loopback is not
    /// held to `resolved`, which no test fixture's address is in.
    test_any_resolved: bool = false,

    pub const InitError = error{ OutOfMemory, TlsSetupFailed, BadSecrets, KeyFailed, TooLong, BadHost };

    /// Takes `cfg`, the first policy, over. Its roots and its TLS settings are the boundary's
    /// for as long as it runs; a newer policy changes what is allowed and the secrets, not them.
    pub fn init(gpa: std.mem.Allocator, cfg: config.Config, record: *rec.Record, authority_seed: [32]u8) InitError!*Shared {
        const first = try Applied.create(gpa, cfg);
        errdefer first.release();
        var err: [200]u8 = undefined;
        const server_ctx = tls.stls_ctx_new(1, null, @intFromBool(first.cfg.tls13_only_inside), &err, err.len) orelse return error.TlsSetupFailed;
        const client_ctx = tls.stls_ctx_new(0, first.cfg.roots.ptr, 0, &err, err.len) orelse return error.TlsSetupFailed;

        var leaf_seed: [32]u8 = undefined;
        net.entropy(&leaf_seed);
        defer std.crypto.secureZero(u8, &leaf_seed);
        const now = @divTrunc(net.nowMs(), 1000);
        const self = try gpa.create(Shared);
        self.* = .{
            .gpa = gpa,
            .record = record,
            .policies = Policies.init(gpa, record, first),
            .authority = try mint.Authority.create(gpa, authority_seed, "Silo authority (prototype)", now, 3650),
            .leaf_key = mint.KeyPair.generateDeterministic(leaf_seed) catch return error.KeyFailed,
            .server_ctx = server_ctx,
            .client_ctx = client_ctx,
        };
        self.leaf_key_len = (mint.privateKeyDer(self.leaf_key, &self.leaf_key_der) catch return error.KeyFailed).len;
        return self;
    }

    /// Silo's resolver for this computer, answering by the policy in force and writing what it
    /// answered to the record. It holds `self`, which must outlive it.
    pub fn resolver(self: *Shared) dns.Resolver {
        return .{
            .policy = .{ .ptr = self, .lookupFn = lookupName },
            .upstream = self.upstream,
            .cache = &self.resolved,
            .facts = .{ .ptr = self, .lookupFn = lookupFact, .firstSeenFn = firstSeenFact },
        };
    }

    fn lookupName(ptr: *anyopaque, name: []const u8) dns.Lookup {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        return self.policies.registry.lookup(name);
    }

    fn lookupFact(ptr: *anyopaque, name: []const u8, qtype: u16, outcome: dns.Outcome) void {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        var esc_buf: [600]u8 = undefined;
        self.record.write("\"kind\":\"lookup\",\"name\":\"{s}\",\"type\":{d},\"answer\":\"{s}\"", .{ rec.esc(&esc_buf, name), qtype, @tagName(outcome) });
    }

    fn firstSeenFact(ptr: *anyopaque, name: []const u8) void {
        const self: *Shared = @ptrCast(@alignCast(ptr));
        var esc_buf: [600]u8 = undefined;
        self.record.write("\"kind\":\"first-seen-host\",\"host\":\"{s}\"", .{rec.esc(&esc_buf, name)});
    }

    /// Whether a limited computer may connect to `a` for `host`: Silo's resolver gave it.
    fn resolvedFor(self: *Shared, a: net.Address, host: []const u8) bool {
        if (builtin.is_test and self.test_any_resolved) return true;
        return self.resolved.allows(a, host);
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
fn readHandoff(fd: net.Fd, cancel: net.Fd) ?net.Address {
    var s: net.Stream = .{ .fd = fd, .cancel = cancel };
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
    return switch (head[13]) {
        0x11 => if (len >= 12) .{ .ip = @bitCast(body[4..8].*), .port = std.mem.readInt(u16, body[10..12], .big) } else null,
        0x21 => if (len >= 36) .{ .ip6 = body[16..32].*, .port = std.mem.readInt(u16, body[34..36], .big) } else null,
        else => null,
    };
}

/// Reads `CONNECT host:port`, answers it, and returns the name and the port it gave.
fn readConnect(fd: net.Fd, name_buf: []u8, port: *u16, cancel: net.Fd) ?[]const u8 {
    var s: net.Stream = .{ .fd = fd, .cancel = cancel };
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
    serveOr(shared, fd, way, -1);
}

/// `serve`, every wait of which ends as soon as `cancel` is readable (`net.waitOr`): on the
/// program's side and the host's, while it connects, shakes hands or relays.
pub fn serveOr(shared: *Shared, fd: net.Fd, way: Way, cancel: net.Fd) void {
    var name_buf: [256]u8 = undefined;
    var asked: ?net.Address = null;
    var named: ?[]const u8 = null;
    var port: u16 = 443;
    switch (way) {
        .handoff => asked = readHandoff(fd, cancel) orelse {
            net.close(fd);
            return;
        },
        .connect => named = readConnect(fd, &name_buf, &port, cancel) orelse {
            net.close(fd);
            return;
        },
    }
    if (asked) |a| port = a.port;
    var conn: Connection = .{ .shared = shared, .id = shared.next_id.fetchAdd(1, .monotonic), .client = .{ .fd = fd, .cancel = cancel }, .asked = asked, .named = named, .port = port, .cancel = cancel };
    conn.run();
    conn.leave();
}

/// The network stack's handoffs, on a Unix socket only this user may open: each connection
/// starts with the PROXY protocol header that says the address the computer asked for, and is
/// served on its own thread (`serve(.handoff)`), at most `max_workers` at once. `stop` shuts
/// down every connection still served, and returns once each has ended.
pub const HandoffListener = struct {
    shared: *Shared,
    listener: net.UnixListener,
    stopping: std.atomic.Value(bool) = .init(false),
    workers: net.Workers(max_workers) = .{},
    limit: usize = max_workers,
    thread: ?std.Thread = null,
    /// Its write end is closed when the listener stops: every connection's waits end at once.
    cancel_pipe: [2]net.Fd = .{ -1, -1 },
    path_buf: [net.unix_path_max]u8 = undefined,
    path_len: usize = 0,

    pub const max_workers = 1024;
    const poll_ms = 100;

    pub const Options = struct {
        /// Connections served at once; past it one is closed as soon as it is taken.
        max_workers: usize = max_workers,
    };

    /// Listens at `path`, and serves every connection there until `stop`.
    pub fn start(l: *HandoffListener, shared: *Shared, path: []const u8, options: Options) !void {
        var pipe: [2]net.Fd = undefined;
        if (c.pipe(&pipe) != 0) return error.NoPipe;
        errdefer for (pipe) |fd| net.close(fd);
        const listener = try net.listenUnix(path);
        l.* = .{ .shared = shared, .listener = listener, .limit = options.max_workers, .cancel_pipe = pipe };
        @memcpy(l.path_buf[0..path.len], path);
        l.path_len = path.len;
        // The pipe is closed by the `errdefer` above, once.
        l.thread = std.Thread.spawn(.{}, loop, .{l}) catch |err| {
            l.listener.close(l.socketPath());
            return err;
        };
    }

    fn socketPath(l: *const HandoffListener) []const u8 {
        return l.path_buf[0..l.path_len];
    }

    /// Stops taking connections, cuts those under way, waits for them to end, and removes the
    /// socket if it is still this one.
    pub fn stop(l: *HandoffListener) void {
        // Every wait ends at once, the accept loop's and every connection's, whatever it waits
        // for; the program's side of each is shut down besides.
        l.stopping.store(true, .release);
        net.close(l.cancel_pipe[1]);
        if (l.thread) |t| t.join();
        l.thread = null;
        l.workers.cancel();
        l.workers.wait();
        net.close(l.cancel_pipe[0]);
        l.listener.close(l.socketPath());
    }

    fn loop(l: *HandoffListener) void {
        while (!l.stopping.load(.acquire)) {
            net.waitOr(l.listener.fd, true, poll_ms, l.cancel_pipe[0]) catch |err| switch (err) {
                error.TimedOut => continue,
                error.Closed => return,
            };
            const fd = net.accept(l.listener.fd) orelse continue;
            const slot = l.workers.take(fd, l.limit) orelse {
                net.close(fd);
                continue;
            };
            const t = std.Thread.spawn(.{}, serveOne, .{ l, fd, slot }) catch {
                net.close(fd);
                l.workers.release(slot);
                continue;
            };
            t.detach();
        }
    }

    fn serveOne(l: *HandoffListener, fd: net.Fd, slot: usize) void {
        defer l.workers.release(slot);
        serveOr(l.shared, fd, .handoff, l.cancel_pipe[0]);
    }
};

/// The two sockets of a connection, as the registry knows them.
const client_slot: u1 = 0;
const upstream_slot: u1 = 1;

const Connection = struct {
    shared: *Shared,
    id: u64,
    client: net.Stream,
    upstream: net.Stream = .{ .fd = -1 },
    /// Ends every wait of the connection when readable (`serveOr`); -1 for none.
    cancel: net.Fd = -1,
    asked: ?net.Address,
    named: ?[]const u8,
    /// The port the computer asked for, by the network stack or by `CONNECT`: the port reached.
    port: u16,
    host_buf: [254]u8 = undefined,
    host: []const u8 = "",
    /// The connection in the registry of its computer's policies.
    entry: policy.Entry = .{},
    /// The policy it was decided by, held until it leaves.
    applied: ?*Applied = null,
    /// The address it reaches the host at, once chosen: in an open computer, the one the
    /// computer asked for, a fact; the name in its hello is only what the program claims
    /// (`network-modes-v2`).
    dialed: ?net.Address = null,

    /// The dialed address as the record writes it, empty before one is chosen.
    fn dialedText(self: *const Connection, buf: *[64]u8) []const u8 {
        const a = self.dialed orelse return "";
        return a.written(buf);
    }

    /// What the registry hands a connection it lets through: the policy it was decided by.
    const Take = struct {
        conn: *Connection,
        pub fn take(t: Take, p: *const config.Config, _: policy.Decision) void {
            const a = Applied.of(p);
            a.acquire();
            t.conn.applied = a;
        }
    };

    fn registry(self: *Connection) *policy.Registry {
        return &self.shared.policies.registry;
    }

    /// Ends the program's side. Its socket is taken back from the registry first.
    fn endClient(self: *Connection, clean: bool) void {
        self.registry().detach(&self.entry, client_slot);
        self.client.end(clean);
    }

    fn endUpstream(self: *Connection, clean: bool) void {
        self.registry().detach(&self.entry, upstream_slot);
        self.upstream.end(clean);
    }

    /// Takes the connection out of the registry, once its sockets are closed and every value it
    /// held wiped, and lets go of its policy.
    fn leave(self: *Connection) void {
        self.registry().leave(&self.entry);
        if (self.applied) |a| a.release();
        self.applied = null;
    }

    fn refuse(self: *Connection, why: []const u8, alert: u8, hello: ?*const clienthello.Hello) void {
        var esc_buf: [300]u8 = undefined;
        const ech = if (hello) |h| h.has_ech else false;
        var addr_buf: [64]u8 = undefined;
        self.shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"address\":\"{s}\",\"way\":\"refused\",\"why\":\"{s}\",\"ech\":{}", .{ self.id, rec.esc(&esc_buf, self.host), self.dialedText(&addr_buf), why, ech });
        // Refused at once and in TLS's own words, never left to time out. A connection a
        // narrowing cut may have its socket shut down already: nothing more can be said then.
        const bytes = clienthello.alert(alert);
        self.client.writeAll(&bytes, 1000) catch |err| switch (err) {
            error.Closed, error.TimedOut => {},
        };
        self.endClient(false);
    }

    fn run(self: *Connection) void {
        switch (self.registry().mode()) {
            .closed => {
                self.refuse("network-closed", clienthello.alert_access_denied, null);
                return;
            },
            .open, .limited => {},
        }
        // The first TLS record, looked at and left in the socket.
        var peek_buf: [5 + clienthello.record_max]u8 = undefined;
        const deadline = net.nowMs() + handshake_ms;
        var have: usize = 0;
        const hello = while (true) {
            const left: i32 = @intCast(@max(1, deadline - net.nowMs()));
            const n = net.peek(self.client.fd, &peek_buf, left, self.cancel) catch |err| {
                self.refuse(switch (err) {
                    error.TimedOut => "no-hello-in-time",
                    error.Closed => "closed-before-hello",
                }, clienthello.alert_handshake_failure, null);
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
        const valid_name = !hello.name_is_address and mint.isHostName(name);
        if (valid_name) self.host = std.ascii.lowerString(&self.host_buf, name);
        if (self.named) |n| {
            if (!valid_name or !std.ascii.eqlIgnoreCase(n, self.host)) {
                self.refuse("name-differs-from-proxy-request", clienthello.alert_access_denied, &hello);
                return;
            }
        }
        // Decided by the policy in force, and registered with it, in one step: a newer policy
        // applied after cuts it if it no longer allows it.
        const decision = self.registry().enter(&self.entry, .{
            .host = self.host,
            .no_name = name.len == 0,
            .name_is_address = name.len != 0 and !valid_name,
            .ech = hello.has_ech,
        }, Take{ .conn = self });
        switch (decision) {
            .refuse => |why| {
                self.refuse(why, clienthello.alert_access_denied, &hello);
                return;
            },
            .read, .pass => {},
        }
        const applied = self.applied orelse {
            self.refuse("no-policy", clienthello.alert_internal_error, &hello);
            return;
        };
        if (!self.registry().attach(&self.entry, client_slot, self.client.fd)) {
            self.refuse("policy-narrowed", clienthello.alert_access_denied, &hello);
            return;
        }
        const cfg = &applied.cfg;

        var host_z: [255]u8 = undefined;
        @memcpy(host_z[0..self.host.len], self.host);
        host_z[self.host.len] = 0;
        const host = host_z[0..self.host.len :0];
        // Where the host is reached. An open computer's, at the address it asked for: a fact.
        // A limited computer's, at an address Silo's resolver gave for the host its hello names,
        // and no other (`name-lookups`). A host the configuration places is reached there.
        const address: net.Address = switch (cfg.mode) {
            .open => self.asked orelse cfg.addressOf(self.host) orelse self.lookUp(host, &hello) orelse return,
            .limited, .closed => cfg.addressOf(self.host) orelse if (self.asked) |a| a: {
                if (!self.shared.resolvedFor(a, self.host)) {
                    self.dialed = a;
                    self.refuse("address-not-resolved-for-host", clienthello.alert_access_denied, &hello);
                    return;
                }
                break :a a;
            } else self.lookUp(host, &hello) orelse return,
        };
        self.dialed = address;
        if (self.shared.dial.checked() and egress.isDeniedIp(address)) {
            self.refuse("destination-is-a-private-address", clienthello.alert_access_denied, &hello);
            return;
        }
        var dial = self.shared.dial;
        dial.cancel = self.cancel;
        const up_fd = net.connectTcpWith(address, connect_ms, dial) catch |err| {
            switch (err) {
                error.Denied => self.refuse("destination-is-a-private-address", clienthello.alert_access_denied, &hello),
                error.TunnelDefault => self.refuse("default-route-is-a-tunnel", clienthello.alert_internal_error, &hello),
                error.NoRoute => self.refuse("no-default-route", clienthello.alert_internal_error, &hello),
                error.Closed, error.TimedOut => self.refuse("host-out-of-reach", clienthello.alert_internal_error, &hello),
            }
            return;
        };
        self.upstream = .{ .fd = up_fd, .cancel = self.cancel };
        if (!self.registry().attach(&self.entry, upstream_slot, up_fd)) {
            self.endUpstream(false);
            self.refuse("policy-narrowed", clienthello.alert_access_denied, &hello);
            return;
        }
        switch (decision) {
            .pass => self.pass(&hello),
            .read => self.endTls(applied, &hello, host),
            .refuse => |why| {
                self.endUpstream(false);
                self.refuse(why, clienthello.alert_access_denied, &hello);
            },
        }
    }

    /// Looks the host up with Silo's resolver; refuses the connection and returns null when it
    /// has no address a connection may reach.
    fn lookUp(self: *Connection, host: []const u8, hello: *const clienthello.Hello) ?net.Address {
        var up = self.shared.upstream;
        up.cancel = self.cancel;
        return switch (dns.resolveHost(up, host, self.port)) {
            .found => |a| a,
            .refused => {
                self.refuse("name-is-a-private-address", clienthello.alert_access_denied, hello);
                return null;
            },
            .not_found => {
                self.refuse("name-not-found", clienthello.alert_unrecognized_name, hello);
                return null;
            },
            .no_answer => {
                self.refuse("host-out-of-reach", clienthello.alert_internal_error, hello);
                return null;
            },
        };
    }

    /// Passes the connection unread: the bytes go both ways as they come.
    fn pass(self: *Connection, hello: *const clienthello.Hello) void {
        var esc_buf: [300]u8 = undefined;
        tunnel(&self.client, &self.upstream, null, null);
        var addr_buf: [64]u8 = undefined;
        self.shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"address\":\"{s}\",\"way\":\"passed\",\"ech\":{},\"sent\":{d},\"received\":{d}", .{
            self.id, rec.esc(&esc_buf, self.host), self.dialedText(&addr_buf), hello.has_ech, self.upstream.written_total, self.client.written_total,
        });
        self.endClient(false);
        self.endUpstream(false);
    }

    fn endTls(self: *Connection, applied: *Applied, hello: *const clienthello.Hello, host_z: [:0]const u8) void {
        const shared = self.shared;
        var esc_buf: [300]u8 = undefined;
        const host_esc = rec.esc(&esc_buf, self.host);

        // The host first: the program gets no answer until the host is known to be the real one.
        // The boundary reads HTTP/1.1: that is the one protocol it offers the host and selects
        // for the program.
        const alpn_wire = "\x08http/1.1";
        const up_conn = tls.stls_client_new(shared.client_ctx, self.upstream.fd, host_z.ptr, alpn_wire.ptr, alpn_wire.len) orelse {
            self.endUpstream(false);
            self.refuse("tls-setup-failed", clienthello.alert_internal_error, hello);
            return;
        };
        self.upstream.conn = up_conn;
        self.upstream.handshake(handshake_ms) catch {
            var f: tls.Fail = undefined;
            tls.stls_failure(up_conn, &f);
            var detail: [260]u8 = undefined;
            shared.record.write("\"kind\":\"handshake-failed\",\"id\":{d},\"host\":\"{s}\",\"side\":\"host\",\"why\":\"{s}\",\"check\":\"{s}\",\"alert_received\":\"{s}\",\"detail\":\"{s}\"", .{
                self.id,                                                                 host_esc,                                                           tls.whyHostSide(&f),
                if (f.verify != 0) std.mem.span(tls.stls_verify_text(f.verify)) else "", if (f.alert_received >= 0) tls.alertName(f.alert_received) else "", rec.esc(&detail, f.text()),
            });
            self.endUpstream(false);
            const bytes = clienthello.alert(clienthello.alert_handshake_failure);
            self.client.writeAll(&bytes, 1000) catch |err| switch (err) {
                error.Closed, error.TimedOut => {},
            };
            self.endClient(false);
            return;
        };

        const leaf = shared.leafFor(self.host) catch {
            self.endUpstream(true);
            self.refuse("certificate-not-made", clienthello.alert_internal_error, hello);
            return;
        };
        const offers_any = hello.alpn_len > 0;
        const client_conn = tls.stls_server_new(shared.server_ctx, self.client.fd, leaf.ptr, leaf.len, shared.authority.cert.ptr, shared.authority.cert.len, &shared.leaf_key_der, shared.leaf_key_len, if (offers_any) "http/1.1" else null) orelse {
            self.endUpstream(true);
            self.refuse("tls-setup-failed", clienthello.alert_internal_error, hello);
            return;
        };
        self.client.conn = client_conn;
        self.client.handshake(handshake_ms) catch {
            var f: tls.Fail = undefined;
            tls.stls_failure(client_conn, &f);
            var detail: [260]u8 = undefined;
            shared.record.write("\"kind\":\"handshake-failed\",\"id\":{d},\"host\":\"{s}\",\"side\":\"computer\",\"why\":\"{s}\",\"alert_received\":\"{s}\",\"alert_sent\":\"{s}\",\"certificate_sent\":{},\"detail\":\"{s}\"", .{
                self.id,                                                            host_esc,                                                   tls.whyComputerSide(&f),
                if (f.alert_received >= 0) tls.alertName(f.alert_received) else "", if (f.alert_sent >= 0) tls.alertName(f.alert_sent) else "", f.cert_sent != 0,
                rec.esc(&detail, f.text()),
            });
            self.endClient(false);
            self.endUpstream(true);
            return;
        };
        // The library read the same name this boundary decided by.
        const same_name = if (tls.stls_server_name(client_conn)) |lib_name| std.ascii.eqlIgnoreCase(std.mem.span(lib_name), self.host) else false;
        if (!same_name) {
            shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"way\":\"refused\",\"why\":\"name-read-differently\"", .{ self.id, host_esc });
            self.endClient(false);
            self.endUpstream(true);
            return;
        }
        var addr_buf: [64]u8 = undefined;
        shared.record.write("\"kind\":\"connection\",\"id\":{d},\"host\":\"{s}\",\"address\":\"{s}\",\"way\":\"ended\",\"ech\":{},\"inside\":\"{s} {s}\",\"outside\":\"{s} {s}\"", .{
            self.id,                                     host_esc,                                   self.dialedText(&addr_buf),              hello.has_ech,
            std.mem.span(tls.stls_version(client_conn)), std.mem.span(tls.stls_cipher(client_conn)), std.mem.span(tls.stls_version(up_conn)), std.mem.span(tls.stls_cipher(up_conn)),
        });
        self.exchange(applied);
    }

    /// Reads the connection's requests and replies until it ends, then ends both sides.
    fn exchange(self: *Connection, applied: *Applied) void {
        var esc_buf: [300]u8 = undefined;
        const host_esc = rec.esc(&esc_buf, self.host);
        var ex = Exchange.create(self, applied) catch {
            self.endClient(false);
            self.endUpstream(true);
            return;
        };
        const clean = ex.run();
        const requests = ex.requests;
        // Its buffers wiped before the connection may leave.
        ex.destroy();
        self.shared.record.write("\"kind\":\"closed\",\"id\":{d},\"host\":\"{s}\",\"requests\":{d},\"sent\":{d},\"received\":{d}", .{ self.id, host_esc, requests, self.upstream.written_total, self.client.written_total });
        self.endClient(clean);
        self.endUpstream(true);
    }
};

/// Copies bytes both ways until one side ends. `up` and `down`, when given, are told the bytes
/// of each direction.
fn tunnel(client: *net.Stream, upstream: *net.Stream, up: ?*Tap, down: ?*Tap) void {
    var buf: [read_max]u8 = undefined;
    while (true) {
        const ready = net.waitEither(client, upstream, idle_ms) catch return;
        const from, const to, const tap = switch (ready) {
            .first => .{ client, upstream, up },
            .second => .{ upstream, client, down },
        };
        const n = from.read(&buf, idle_ms) catch return;
        if (n == 0) return;
        if (tap) |t| t.bytes(buf[0..n]);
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
        const from_program = switch (ready) {
            .first => true,
            .second => false,
        };
        if (from_program) {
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
    bestEffort(frames.flush(client));
    return null;
}

/// Whether a header's name is `want`, lower case, with `_` read as `-`.
fn headerNameIs(name: []const u8, want: []const u8) bool {
    if (name.len != want.len) return false;
    for (name, want) |a, b| {
        const folded = if (a == '_') '-' else std.ascii.toLower(a);
        if (folded != b) return false;
    }
    return true;
}

/// `text` with its `%XX` escapes decoded, in `buf`. Null when it does not fit.
fn percentDecoded(text: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (n == buf.len) return null;
        if (text[i] == '%' and i + 2 < text.len) {
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch {
                buf[n] = text[i];
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch {
                buf[n] = text[i];
                i += 1;
                continue;
            };
            buf[n] = hi * 16 + lo;
            i += 3;
        } else {
            buf[n] = text[i];
            i += 1;
        }
    }
    return buf[0..n];
}

const Basic = struct { user: []const u8, password: []const u8 };

/// The user and password of `Authorization: Basic <base64 of user:password>`, in `buf`.
fn basicOf(token: []const u8, buf: []u8) ?Basic {
    const dec = std.base64.standard.Decoder;
    const len = dec.calcSizeForSlice(token) catch return null;
    if (len > buf.len) return null;
    dec.decode(buf[0..len], token) catch return null;
    const colon = std.mem.findScalar(u8, buf[0..len], ':') orelse return null;
    return .{ .user = buf[0..colon], .password = buf[colon + 1 .. len] };
}

fn untilClose(kind: http1.BodyKind) bool {
    return switch (kind) {
        .until_close => true,
        .none, .length, .chunked => false,
    };
}

fn isContent(kind: http1.Segment.Kind) bool {
    return switch (kind) {
        .content => true,
        .framing, .trailer, .end => false,
    };
}

fn sameBody(a: http1.BodyKind, b: http1.BodyKind) bool {
    return switch (a) {
        .none => switch (b) {
            .none => true,
            .length, .chunked, .until_close => false,
        },
        .length => |la| switch (b) {
            .length => |lb| la == lb,
            .none, .chunked, .until_close => false,
        },
        .chunked => switch (b) {
            .chunked => true,
            .none, .length, .until_close => false,
        },
        .until_close => switch (b) {
            .until_close => true,
            .none, .length, .chunked => false,
        },
    };
}

/// A write whose failure changes nothing: the connection ends right after, either way.
fn bestEffort(result: net.Error!void) void {
    const sent = if (result) |_| true else |_| false;
    std.mem.doNotOptimizeAway(sent);
}

/// Writes the facts a decoder reads of a model call to the record, one line each, whole: escaped
/// for JSON, a line of `model.line_max` bytes takes at most twice as many.
pub const RecordSink = struct {
    record: *rec.Record,
    conn: u64,
    request: u64,

    fn line(ctx: *anyopaque, side: model.Side, text: []const u8) void {
        const s: *RecordSink = @ptrCast(@alignCast(ctx));
        var esc_buf: [2 * model.line_max]u8 = undefined;
        s.record.write("\"kind\":\"model\",\"id\":{d},\"request\":{d},\"side\":\"{t}\",\"fact\":\"{s}\"", .{ s.conn, s.request, side, rec.esc(&esc_buf, text) });
    }

    pub fn sink(s: *RecordSink) model.Sink {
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
    /// The policy that decided the connection: its secrets are the ones swapped and searched
    /// for. A newer policy that changes what this connection holds cuts it.
    applied: *Applied,
    secrets: []const swap.Secret,

    fn create(conn: *Connection, applied: *Applied) !*Exchange {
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
        self.* = .{ .conn = conn, .gpa = gpa, .cbuf = cbuf, .ubuf = ubuf, .out = out, .scratch = scratch, .dscratch = dscratch, .host_set = applied.setFor(conn.host), .applied = applied, .secrets = applied.cfg.secrets };
        errdefer if (self.redactor) |*red| red.deinit(gpa);
        if (self.host_set) |hs| self.redactor = try redact.Redactor.init(gpa, &hs.set, read_max);
        if (applied.placeholders) |*set| self.detector = try redact.Detector.init(gpa, set);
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
        if (!config.Config.inList(self.applied.cfg.model_hosts, self.conn.host)) return null;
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
        bestEffort(self.conn.client.writeAll(text, idle_ms));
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
        // Held to the policy in force now: a connection a newer policy no longer allows is cut
        // here, and its request goes nowhere (`NoPostRevocationTraffic`).
        const mode = self.conn.registry().gate(&self.conn.entry) orelse {
            self.note("\"request-refused\",\"why\":\"policy-narrowed\"", .{});
            return error.Cut;
        };
        const is_head = std.mem.eql(u8, request.method.of(head), "HEAD");
        const path = request.path.of(head);
        const route: ?model.Route = self.routeOf(path);
        // A limited computer reaches what its list says and nothing past it
        // (`tools-the-provider-runs`, `foreign-credential-on-a-secret-host`): a request to a model
        // host is read whole before any of it is sent, and refused when it turns on a tool the
        // provider runs, when it cannot be read, or when it carries a credential that is not
        // this computer's.
        const read_first = switch (mode) {
            .limited => config.Config.inList(self.applied.cfg.model_hosts, self.conn.host),
            .open, .closed => false,
        };
        // A credential of the program's own is noted on every host Silo reads
        // (`foreign-credential-on-a-secret-host`), and refused only on a limited computer's
        // model host.
        if (self.foreignCredential(head, &request)) |place| {
            var place_buf: [80]u8 = undefined;
            if (read_first) {
                self.note("\"request-refused\",\"why\":\"foreign-credential\",\"place\":\"{s}\"", .{rec.esc(&place_buf, place)});
                self.answer("403 Forbidden", "a limited computer sends a model host no credential but its own");
                return false;
            }
            self.note("\"foreign-credential\",\"place\":\"{s}\"", .{rec.esc(&place_buf, place)});
        }
        if (read_first and request.fields.upgrade_websocket) {
            // Its messages would go on before they are read.
            self.note("\"request-refused\",\"why\":\"websocket-not-read-before-sending\"", .{});
            self.answer("403 Forbidden", "a limited computer's messages to a model host are read before they are sent, which a WebSocket does not allow");
            return false;
        }

        // The swap, and the placeholders left where they were.
        const swapped = swap.swap(head, &request, .{ .computer = self.applied.cfg.computer, .host = self.conn.host }, self.secrets, self.out, self.scratch) catch |err| {
            self.note("\"request-refused\",\"why\":\"{s}\"", .{@errorName(err)});
            self.answer("400 Bad Request", "its head could not be rewritten");
            return false;
        };
        for (swapped.swaps()) |e| {
            self.note("\"secret-swapped\",\"secret\":\"{s}\",\"place\":\"{t}\"", .{ self.secrets[e.secret].name, e.place });
        }
        for (swapped.notes()) |s| {
            var name_buf: [80]u8 = undefined;
            self.note("\"placeholder-seen\",\"secret\":\"{s}\",\"of\":\"{s}\",\"where\":\"{t}\",\"header\":\"{s}\",\"why\":\"{t}\"", .{
                self.secrets[s.secret].name,                              self.secrets[s.secret].computer, s.where,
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
        const searched = if (self.host_set) |_| true else false;
        if (request.fields.upgrade_websocket and searched) {
            // A host Silo searches is offered no WebSocket extension: `permessage-deflate` would
            // compress what it sends back, which the frame search does not decode.
            if (out_head.ptr != self.out.ptr) {
                std.mem.copyForwards(u8, self.out[0..out_head.len], out_head);
            }
            out_head = self.out[0..http1.dropHeader(self.out[0..out_head.len], "sec-websocket-extensions")];
        }
        // What held the values swapped in is wiped as soon as the head is sent, and when it is
        // not sent at all.
        const swapped_len = @max(out_head.len, swapped.head.len);
        defer self.wipeHead(swapped_len);
        if (!read_first) {
            const sent = upstream.writeAll(out_head, idle_ms);
            self.wipeHead(swapped_len);
            try sent;
        }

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
        // A request read before it is sent is held here, as it came, until it is.
        var held: std.ArrayList(u8) = .empty;
        defer {
            std.crypto.secureZero(u8, held.items);
            held.deinit(self.gpa);
        }
        if (read_first and request.fields.expect_continue and !body.done()) {
            // The program waits to be told to send its body, which the host cannot tell it
            // before it has the head: the boundary tells it. The host's own `100` follows, and
            // HTTP lets a program read several.
            try client.writeAll("HTTP/1.1 100 Continue\r\n\r\n", idle_ms);
        }
        const sent_body = try self.relayRequestBody(&body, &rest, request_coding, &self.request_body, if (read_first) &held else null);
        const early_reply = sent_body.early;
        var tools_past = false;
        var call_read = sent_body.read_whole;
        if (self.request_body.reader) |rd| {
            // What could not be read of the request is said, as it is for a reply, and so are
            // the UTF-16 halves read as U+FFFD: a call shaped to be read differently.
            if (rd.finishRequest()) |read| {
                if (read.lone_halves > 0) self.note("\"model\",\"side\":\"request\",\"documents\":{d},\"lone_utf16_halves\":{d}", .{ read.documents, read.lone_halves });
                if (read.tools_past_boundary) {
                    tools_past = true;
                    if (!read_first) self.note("\"model\",\"side\":\"request\",\"tools\":\"run-at-the-provider\"", .{});
                }
            } else |err| switch (err) {
                error.Unreadable => {
                    call_read = false;
                    self.note("\"model\",\"side\":\"request\",\"not_read\":true", .{});
                },
            }
        } else call_read = false;
        // What is left belongs to the next request.
        std.mem.copyForwards(u8, self.cbuf[0..rest.len], rest);
        self.clen = rest.len;

        if (read_first) {
            // A request with no content turns nothing on. One with content goes on only when it
            // was read whole and turns on no tool the provider runs.
            const refused: ?[]const u8 = if (sent_body.content == 0) null else if (!call_read) "model-call-not-read" else if (tools_past) "tool-the-provider-runs" else null;
            if (refused) |why| {
                self.note("\"request-refused\",\"why\":\"{s}\"", .{why});
                self.answer("403 Forbidden", if (tools_past) "a limited computer's model call turns on no tool the model provider runs" else "a limited computer's model call is read before it is sent, and this one could not be");
                return false;
            }
            const sent = upstream.writeAll(out_head, idle_ms);
            self.wipeHead(swapped_len);
            try sent;
            try upstream.writeAll(held.items, idle_ms);
        }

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

    fn wipeHead(self: *Exchange, len: usize) void {
        std.crypto.secureZero(u8, self.out[0..len]);
        std.crypto.secureZero(u8, self.scratch);
    }

    /// How a request's body went.
    const BodyEnd = struct {
        /// The host answered before the body ended: the reply is then forwarded and the
        /// connection is not used again.
        early: bool = false,
        /// Every byte of its content was decoded and handed to the reader.
        read_whole: bool = true,
        /// Bytes of content, as they came.
        content: u64 = 0,
    };

    /// Forwards the request's body, or, with `hold`, keeps it there, as it came, for the caller
    /// to send once it has read it.
    fn relayRequestBody(self: *Exchange, body: *http1.Body, rest: *[]u8, coding: decode.Coding, reader: *model.MaybeReader, hold: ?*std.ArrayList(u8)) OneError!BodyEnd {
        const client = &self.conn.client;
        const upstream = &self.conn.upstream;
        if (self.detector) |*d| d.reset();
        var decoder: ?decode.Decoder = null;
        defer if (decoder) |*d| d.deinit();
        var unread: ?[]const u8 = null;
        switch (coding) {
            .identity => {},
            else => {
                decoder = decode.Decoder.init(coding, request_decode_max) catch null;
                if (decoder) |_| {} else unread = "coding-not-read";
            },
        }
        var tee: RequestTee = .{ .detector = if (self.detector) |*d| d else null, .body = reader };
        var end: BodyEnd = .{};

        while (!body.done()) {
            if (rest.len == 0) {
                // The host may answer before the body ends, with 100 Continue or with a refusal.
                // It has nothing to answer while the request is held.
                const from_host = if (hold) |_| false else switch (try net.waitEither(client, upstream, idle_ms)) {
                    .first => false,
                    .second => true,
                };
                if (from_host) {
                    if (try self.interimOrEarly()) {
                        end.early = true;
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
                    // What was well-formed before the break was the program's to send, unless
                    // the request is held: then none of it goes.
                    if (hold) |_| {} else try upstream.writeAll(rest.*[0..used], idle_ms);
                    self.note("\"request-refused\",\"why\":\"{s}\"", .{http1.refusalName(err)});
                    return error.Cut;
                };
                const bytes = rest.*[used..][0..seg.len];
                switch (seg.kind) {
                    // A placeholder in a request's trailer is noted as anywhere else.
                    .trailer => if (self.detector) |*d| d.feed(bytes),
                    .content => {
                        end.content += bytes.len;
                        if (unread) |_| {} else if (decoder) |*d| {
                            d.feed(bytes, self.dscratch, &tee) catch |err| {
                                unread = switch (err) {
                                    error.TooLarge => "unpacks-past-the-limit",
                                    else => "not-what-its-coding-says",
                                };
                            };
                        } else {
                            tee.plain(bytes);
                        }
                    },
                    .framing, .end => {},
                }
                used += seg.len;
            }
            if (hold) |h| {
                if (h.items.len + used > request_hold_max) {
                    self.note("\"request-refused\",\"why\":\"too-large-to-read-before-sending\"", .{});
                    self.answer("413 Content Too Large", "a limited computer's model call is read before it is sent, and this one is too large");
                    return error.Cut;
                }
                h.appendSlice(self.gpa, rest.*[0..used]) catch return error.Cut;
            } else try upstream.writeAll(rest.*[0..used], idle_ms);
            rest.* = rest.*[used..];
        }
        if (decoder) |*d| {
            // A coding that stops before the body does leaves bytes nobody read.
            if (unread == null and !d.atEnd()) unread = "not-what-its-coding-says";
        }
        end.read_whole = unread == null;
        if (unread) |why| self.note("\"request-body-not-read\",\"why\":\"{s}\",\"coding\":\"{s}\"", .{ why, coding.name() });
        if (self.detector) |*d| {
            for (d.found.slice()) |r| {
                self.note("\"placeholder-seen\",\"secret\":\"{s}\",\"where\":\"body\",\"form\":\"{s}\",\"at\":{d}", .{ self.placeholderName(r.secret), r.kind.name(), r.at });
            }
            if (d.found.more > 0) self.note("\"placeholder-seen\",\"where\":\"body\",\"more\":{d}", .{d.found.more});
        }
        return end;
    }

    /// The headers and query parameters a credential sits in, whatever its format. A header's
    /// name is compared with `_` read as `-`, as some servers read it.
    const credential_headers = [_][]const u8{ "authorization", "proxy-authorization", "x-api-key", "api-key", "x-goog-api-key" };
    const credential_params = [_][]const u8{ "key", "api_key", "apikey", "access_token", "token" };
    /// Cookies a host behind Cloudflare sets for bot management, which every program sends back:
    /// they sign nobody in.
    const benign_cookies = [_][]const u8{ "__cf_bm", "cf_clearance" };

    /// Where the request carries a credential that is not this computer's: not exactly a
    /// placeholder of a secret this connection may swap here, and not a token of a subscription
    /// sign-in of this computer on this host, which is known by its account since its token is
    /// renewed. Null when it carries none.
    fn foreignCredential(self: *Exchange, head: []const u8, request: *const http1.Request) ?[]const u8 {
        for (request.headers()) |h| {
            const name = h.name.of(head);
            for (credential_headers) |c_name| {
                if (!headerNameIs(name, c_name)) continue;
                const where: CredentialAt = if (std.mem.endsWith(u8, c_name, "authorization")) .authorization else .whole;
                if (!self.ownCredential(h.value.of(head), where)) return c_name;
            }
            if (headerNameIs(name, "cookie")) {
                // Some readers split cookies on `,` as well as `;`: each piece is one.
                var cookies = std.mem.tokenizeAny(u8, h.value.of(head), ";,");
                while (cookies.next()) |pair| {
                    const cookie = std.mem.trim(u8, pair, " \t");
                    if (cookie.len == 0) continue;
                    const eq = std.mem.findScalar(u8, cookie, '=') orelse cookie.len;
                    const benign = for (benign_cookies) |b| {
                        if (std.mem.eql(u8, std.mem.trim(u8, cookie[0..eq], " \t"), b)) break true;
                    } else false;
                    if (benign) continue;
                    if (!self.ownCredential(cookie[@min(eq + 1, cookie.len)..], .whole)) return "cookie";
                }
            }
        }
        const query = if (request.query) |q| q.of(head) else return null;
        var params = std.mem.tokenizeAny(u8, query, "&;");
        while (params.next()) |param| {
            const eq = std.mem.findScalar(u8, param, '=') orelse param.len;
            var name_buf: [64]u8 = undefined;
            // A name written with escapes is the name it decodes to; one too long to be a
            // credential's is none of them.
            const name = percentDecoded(param[0..eq], &name_buf) orelse continue;
            for (credential_params) |p_name| {
                if (!std.ascii.eqlIgnoreCase(name, p_name)) continue;
                var value_buf: [512]u8 = undefined;
                const value = percentDecoded(param[@min(eq + 1, param.len)..], &value_buf) orelse return "query";
                if (!self.ownCredential(value, .whole)) return "query";
            }
        }
        return null;
    }

    /// Where a credential sits: in `Authorization`, after a scheme, or alone, as a whole value.
    const CredentialAt = enum { authorization, whole };

    /// Schemes of `Authorization` that name no one: what follows is the whole credential.
    const bare_schemes = [_][]const u8{ "bearer", "token", "apikey", "api-key", "bot", "oauth" };
    /// Users of Basic that are no secret: a credential in the password goes with them.
    const basic_users = [_][]const u8{ "", "x-access-token", "oauth2", "token", "api", "user" };

    /// Whether `value` is exactly this computer's: a placeholder of a secret this connection may
    /// swap here, alone, or in `Authorization` after a scheme that names no one, or as Basic's
    /// password with a user that is no secret; or a token of one of its subscription sign-ins.
    fn ownCredential(self: *Exchange, value: []const u8, where: CredentialAt) bool {
        const host = self.conn.host;
        const trimmed = std.mem.trim(u8, value, " \t");
        var token: ?[]const u8 = null;
        var basic_buf: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &basic_buf);
        var basic: ?Basic = null;
        switch (where) {
            .whole => {},
            .authorization => if (std.mem.findScalar(u8, trimmed, ' ')) |sp| {
                const scheme = trimmed[0..sp];
                const rest = trimmed[sp + 1 ..];
                // One token after one space: anything more is not a credential of one piece.
                if (std.mem.findAny(u8, rest, " \t") == null) {
                    for (bare_schemes) |b| {
                        if (std.ascii.eqlIgnoreCase(scheme, b)) token = rest;
                    }
                    if (std.ascii.eqlIgnoreCase(scheme, "basic")) basic = basicOf(rest, &basic_buf);
                }
            },
        }
        for (self.secrets) |s| {
            if (!self.applied.cfg.holds(s) or !config.Config.inList(s.hosts, host)) continue;
            if (std.mem.eql(u8, trimmed, s.placeholder)) return true;
            if (token) |t| {
                if (std.mem.eql(u8, t, s.placeholder)) return true;
            }
            if (basic) |b| {
                if (!std.mem.eql(u8, b.password, s.placeholder)) continue;
                for (basic_users) |u| {
                    if (std.mem.eql(u8, b.user, u)) return true;
                }
                if (std.mem.eql(u8, b.user, s.placeholder)) return true;
            }
        }
        const d = self.conn.shared.decoders orelse return false;
        const account = d.accountOf(host, trimmed) orelse return false;
        for (self.applied.cfg.subscriptions) |sub| {
            if (std.ascii.eqlIgnoreCase(sub.host, host) and std.mem.eql(u8, sub.account, account)) return true;
        }
        return false;
    }

    /// The name of the secret whose placeholder has index `index` in the placeholders' set.
    fn placeholderName(self: *Exchange, index: u32) []const u8 {
        var n: u32 = 0;
        for (self.secrets) |s| {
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
        const hs = self.host_set orelse return;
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
            if (!coding.isIdentity() and reader.reader != null) {
                decoder = decode.Decoder.init(coding, reply_decode_max) catch null;
                decodable = decoder != null;
            }
            while (!body.done()) {
                if (rest.len == 0) {
                    const n = try upstream.read(self.ubuf[0..read_max], idle_ms);
                    if (n == 0) {
                        if (untilClose(kind)) break;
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
                    if (isContent(seg.kind) and reader.reader != null and decodable) {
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
            return !untilClose(kind) and !response.fields.connection_close;
        };

        // The head: a value in a header is replaced in place. If that changed how the reply is
        // framed, the reply cannot be forwarded as the host meant it.
        var removals: redact.Removals = .{};
        escaped.redactAll(self.gpa, &hs.set, head, &removals, .{ .lines = false }) catch return self.cut("out-of-memory");
        if (removals.count() > 0) {
            self.noteRemovals(&removals, "header");
            var again: http1.Response = undefined;
            again.parse(head) catch return self.cut("value-in-the-framing");
            if (again.status != response.status or !sameBody(again.body(is_head), kind) or
                !decode.codingOf(if (again.fields.content_encoding) |s| s.of(head) else null).same(coding)) return self.cut("value-in-the-framing");
        }

        if (coding.isIdentity()) {
            try client.writeAll(head, idle_ms);
            const r = if (self.redactor) |*red| red else return self.cut("not-searched");
            r.reset();
            while (!body.done()) {
                if (rest.len == 0) {
                    const n = try upstream.read(self.ubuf[0..read_max], idle_ms);
                    if (n == 0) {
                        if (untilClose(kind)) break;
                        return error.Cut;
                    }
                    rest = self.ubuf[0..n];
                }
                const seg = body.next(rest) catch |err| return self.cut(http1.refusalName(err));
                const bytes = rest[0..seg.len];
                switch (seg.kind) {
                    .content, .trailer => {
                        r.content(bytes) catch return self.cut("held-too-much");
                        if (isContent(seg.kind)) to_body.plain(bytes);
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
            return !untilClose(kind) and !response.fields.connection_close;
        }

        switch (coding) {
            .unknown => return self.cut("coding-not-read"),
            else => {},
        }

        // A compressed reply short enough to hold whole: searched before any of it goes on.
        switch (kind) {
            .length => |length| if (length <= self.applied.cfg.hold_whole_max) {
                return self.relayHeldWhole(response, head, length, coding, &rest, &to_body);
            },
            .none, .chunked, .until_close => {},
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
                    if (!untilClose(kind)) return error.Cut;
                    ended = true;
                } else {
                    rest = self.ubuf[0..n];
                }
            }
            // One piece as it came from the host, framing and content.
            while (rest.len > 0 and !body.done()) {
                const seg = body.next(rest) catch |err| return self.cut(http1.refusalName(err));
                const is_trailer = switch (seg.kind) {
                    .trailer => true,
                    .framing, .content, .end => false,
                };
                if (is_trailer or tail.items.len > 0) {
                    tail.appendSlice(self.gpa, rest[0..seg.len]) catch return self.cut("out-of-memory");
                } else {
                    relay.take(self.gpa, rest[0..seg.len], isContent(seg.kind), &to_body) catch return self.cut("out-of-memory");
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
                        .none => "cut-for-no-reason",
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
        return !untilClose(kind) and !response.fields.connection_close;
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
        const hs = self.host_set orelse return self.cut("not-searched");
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
            switch (err) {
                error.TooLarge => {},
                else => return self.cut("not-what-its-coding-says"),
            }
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
        const len_text = std.fmt.bufPrint(&len_buf, "{d}", .{again.len}) catch return self.cut("value-in-the-framing");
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
        const hs = self.host_set orelse return self.cut("not-searched");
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
                    .none => "cut-for-no-reason",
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
            if (self.host_set) |hs| {
                r.reset();
                frames = .{ .r = r, .set = &hs.set, .gpa = self.gpa };
            }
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

// Tests: connections driven end to end over socket pairs, the encryption left out.

const testing = std.testing;

/// The program's or the host's end of a test connection.
const Peer = struct {
    fd: c.fd_t,

    /// Reads what is there, waiting at most 5 s. 0 at the end.
    fn readSome(p: Peer, buf: []u8) !usize {
        var pfd = [1]c.pollfd{.{ .fd = p.fd, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&pfd, 1, 5000) <= 0) return error.TimedOut;
        const n = c.read(p.fd, buf.ptr, buf.len);
        // A reset ends the stream as a close does.
        if (n <= 0) return 0;
        return @intCast(n);
    }

    fn write(p: Peer, bytes: []const u8) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = c.write(p.fd, bytes[done..].ptr, bytes.len - done);
            if (n <= 0) return error.WriteFailed;
            done += @intCast(n);
        }
    }

    /// One HTTP message, its body framed by `Content-Length`. What came before the end when the
    /// stream ends first: empty when nothing did.
    fn message(p: Peer, buf: []u8) ![]u8 {
        var have: usize = 0;
        while (true) {
            if (std.mem.find(u8, buf[0..have], "\r\n\r\n")) |e| {
                if (have >= e + 4 + try contentLength(buf[0 .. e + 4])) return buf[0..have];
            }
            const n = try p.readSome(buf[have..]);
            if (n == 0) return buf[0..have];
            have += n;
        }
    }

    fn ended(p: Peer) !bool {
        var b: [64]u8 = undefined;
        return try p.readSome(&b) == 0;
    }
};

fn contentLength(head: []const u8) !usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const prefix = "content-length:";
        if (line.len > prefix.len and std.ascii.startsWithIgnoreCase(line, prefix)) {
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[prefix.len..], " "), 10);
        }
    }
    return 0;
}

/// Decoders that read a request as JSON text: a tool whose type starts `web_search` runs at the
/// provider. A credential `Bearer acct-<id>.<anything>` is a sign-in of the account `<id>`,
/// whatever its token, as a renewed subscription token is.
const FakeDecoders = struct {
    const Reader = struct {
        text: std.ArrayList(u8) = .empty,
    };

    fn route(_: *anyopaque, path: []const u8) ?model.Route {
        if (std.mem.startsWith(u8, path, "/v1/messages")) return .{ .format = 1, .name = "messages" };
        return null;
    }
    fn open(_: *anyopaque, _: model.Route, side: model.Side, _: model.Framing, _: model.Sink) ?model.Reader {
        switch (side) {
            .reply => return null,
            .request => {},
        }
        const r = testing.allocator.create(Reader) catch return null;
        r.* = .{};
        return .{ .ptr = r, .vtable = &reader_vtable };
    }
    fn accountOf(_: *anyopaque, _: []const u8, credential: []const u8) ?[]const u8 {
        const prefix = "Bearer acct-";
        if (!std.mem.startsWith(u8, credential, prefix)) return null;
        const rest = credential[prefix.len..];
        return rest[0 .. std.mem.findScalar(u8, rest, '.') orelse rest.len];
    }
    fn plain(ptr: *anyopaque, bytes: []const u8) void {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        r.text.appendSlice(testing.allocator, bytes) catch return;
    }
    fn endDocument(_: *anyopaque) void {}
    fn finishRequest(ptr: *anyopaque) model.Unreadable!model.RequestRead {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        return .{ .documents = 1, .lone_halves = 0, .tools_past_boundary = std.mem.find(u8, r.text.items, "\"type\":\"web_search") != null };
    }
    fn finishReply(_: *anyopaque) model.ReplyRead {
        return .{ .documents = 0, .unread = 0, .lone_halves = 0 };
    }
    fn release(ptr: *anyopaque) void {
        const r: *Reader = @ptrCast(@alignCast(ptr));
        r.text.deinit(testing.allocator);
        testing.allocator.destroy(r);
    }
    const reader_vtable: model.Reader.VTable = .{ .plain = plain, .endDocument = endDocument, .finishRequest = finishRequest, .finishReply = finishReply, .release = release };
    const vtable: model.Decoders.VTable = .{ .route = route, .open = open, .accountOf = accountOf };
    var unused: u8 = 0;
    fn decoders() model.Decoders {
        return .{ .ptr = &unused, .vtable = &vtable };
    }
};

/// A boundary with no TLS: its connections are handed over already decided, as `run` does.
const Harness = struct {
    record: rec.Record,
    log: [2]c.fd_t,
    shared: *Shared,
    text: std.ArrayList(u8) = .empty,

    fn create(cfg_text: []const u8, decoders: ?model.Decoders) !*Harness {
        const gpa = testing.allocator;
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        if (c.pipe(&h.log) != 0) return error.NoPipe;
        try net.setNonBlocking(h.log[0]);
        h.record = .{ .fd = h.log[1], .gpa = gpa, .computer = "c1" };
        h.text = .empty;
        const first = try Applied.create(gpa, try config.parse(gpa, cfg_text));
        h.shared = try gpa.create(Shared);
        h.shared.* = .{
            .gpa = gpa,
            .record = &h.record,
            .policies = Policies.init(gpa, &h.record, first),
            .authority = undefined,
            .leaf_key = undefined,
            .server_ctx = undefined,
            .client_ctx = undefined,
            .decoders = decoders,
        };
        return h;
    }

    fn destroy(h: *Harness) void {
        const gpa = testing.allocator;
        h.shared.policies.deinit();
        gpa.destroy(h.shared);
        _ = c.close(h.log[0]);
        _ = c.close(h.log[1]);
        h.text.deinit(gpa);
        gpa.destroy(h);
    }

    fn apply(h: *Harness, cfg_text: []const u8, timeout_ms: i64) !void {
        try h.shared.policies.apply(try config.parse(testing.allocator, cfg_text), timeout_ms);
    }

    /// Everything recorded so far.
    fn lines(h: *Harness) ![]const u8 {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = c.read(h.log[0], &buf, buf.len);
            if (n <= 0) break;
            try h.text.appendSlice(testing.allocator, buf[0..@intCast(n)]);
        }
        return h.text.items;
    }
};

/// One connection to `host`, decided by the policy in force and run on its own thread.
const TestConn = struct {
    conn: Connection,
    program: Peer,
    host: Peer,
    thread: std.Thread = undefined,

    fn open(h: *Harness, host: []const u8) !*TestConn {
        const gpa = testing.allocator;
        var a: [2]c.fd_t = undefined;
        var b: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &a) != 0) return error.NoSocket;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &b) != 0) return error.NoSocket;
        if (@hasDecl(c.SO, "NOSIGPIPE")) {
            const one: c_int = 1;
            for ([_]c.fd_t{ a[0], a[1], b[0], b[1] }) |fd| _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
        }
        try net.setNonBlocking(a[0]);
        try net.setNonBlocking(b[0]);
        const t = try gpa.create(TestConn);
        t.* = .{
            .conn = .{ .shared = h.shared, .id = h.shared.next_id.fetchAdd(1, .monotonic), .client = .{ .fd = a[0] }, .upstream = .{ .fd = b[0] }, .asked = null, .named = null, .port = 443 },
            .program = .{ .fd = a[1] },
            .host = .{ .fd = b[1] },
        };
        t.conn.host = std.ascii.lowerString(&t.conn.host_buf, host);
        const decision = t.conn.registry().enter(&t.conn.entry, .{ .host = t.conn.host }, Connection.Take{ .conn = &t.conn });
        try testing.expect(decision.same(.read));
        try testing.expect(t.conn.registry().attach(&t.conn.entry, client_slot, a[0]));
        try testing.expect(t.conn.registry().attach(&t.conn.entry, upstream_slot, b[0]));
        t.thread = try std.Thread.spawn(.{}, run, .{t});
        return t;
    }

    fn run(t: *TestConn) void {
        if (t.conn.applied) |applied| t.conn.exchange(applied);
        t.conn.leave();
    }

    fn close(t: *TestConn) void {
        _ = c.close(t.program.fd);
        _ = c.close(t.host.fd);
        t.thread.join();
        testing.allocator.destroy(t);
    }

    /// Sends `request`; the host, if it gets anything, answers `200 ok`. Returns what the host
    /// got, empty when nothing, and what the program got back.
    fn once(t: *TestConn, request: []const u8, host_buf: []u8, program_buf: []u8) !struct { host: []u8, program: []u8 } {
        try t.program.write(request);
        const at_host = try t.host.message(host_buf);
        if (at_host.len > 0) try t.host.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        return .{ .host = at_host, .program = try t.program.message(program_buf) };
    }
};

const secret_k =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-k-0123456789abcdef","hosts":["api.example.com"],"places":["header:x-api-key"]}
;
const secret_k_query_only =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-k-0123456789abcdef","hosts":["api.example.com"],"places":["query:key"]}
;
const secret_k_rotated =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-rotated-0123456","value":"VAL-k-0123456789abcdef","hosts":["api.example.com"],"places":["header:x-api-key"]}
;
const secret_k_elsewhere =
    \\{"name":"k","computer":"c1","placeholder":"PH-k-0123456789abcdef","value":"VAL-k-0123456789abcdef","hosts":["other.example.com"],"places":["header:x-api-key"]}
;
const request_k = "GET /a HTTP/1.1\r\nHost: api.example.com\r\nx-api-key: PH-k-0123456789abcdef\r\n\r\n";

test "a narrowing cuts every live connection it no longer allows before it is acknowledged" {
    // The host revoked (a host a secret goes to is always read, so the secret goes elsewhere
    // now), the network narrowed, the secret the connection holds detached.
    const nexts = [_][]const u8{
        \\{"computer":"c1","epoch":2,"mode":"limited","roots":"r","secrets":[
        ++ secret_k_elsewhere ++ "]}",
        \\{"computer":"c1","epoch":2,"mode":"closed","read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k ++ "]}",
        \\{"computer":"c1","epoch":2,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[]}
        ,
        // The place it swaps in taken away; its placeholder rotated.
        \\{"computer":"c1","epoch":2,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k_query_only ++ "]}",
        \\{"computer":"c1","epoch":2,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k_rotated ++ "]}",
    };
    for (nexts) |next| {
        const h = try Harness.create(
            \\{"computer":"c1","epoch":1,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[
        ++ secret_k ++ "]}", null);
        defer h.destroy();
        const t = try TestConn.open(h, "api.example.com");
        defer t.close();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        // A keep-alive request goes on, its placeholder swapped.
        const got = try t.once(request_k, &hb, &pb);
        try testing.expect(std.mem.find(u8, got.host, "x-api-key: VAL-k-0123456789abcdef") != null);
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));

        // Applied: returns once the connection is cut and gone, and only then.
        try h.apply(next, 2000);
        try testing.expectEqual(@as(u64, 2), h.shared.policies.registry.epoch());
        try testing.expectEqual(@as(usize, 0), h.shared.policies.registry.counts().live);
        // Both sides read the end: nothing more of it goes anywhere.
        try testing.expect(try t.program.ended());
        try testing.expect(try t.host.ended());
        try testing.expect(std.mem.find(u8, try h.lines(), "VAL-k") == null);
    }
}

test "a request read on a connection a narrowing cut goes nowhere" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    defer t.close();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    _ = try t.once(request_k, &hb, &pb);

    // Its sockets taken from the registry, as when the narrowing lands between two reads: the
    // narrowing cannot shut them, and the next request must be stopped by its own check.
    const reg = &h.shared.policies.registry;
    reg.detach(&t.conn.entry, client_slot);
    reg.detach(&t.conn.entry, upstream_slot);
    const Apply = struct {
        fn f(hh: *Harness, result: *?anyerror) void {
            hh.apply(
                \\{"computer":"c1","epoch":2,"mode":"limited","roots":"r","secrets":[]}
            , 5000) catch |err| {
                result.* = err;
            };
        }
    };
    var result: ?anyerror = null;
    const applier = try std.Thread.spawn(.{}, Apply.f, .{ h, &result });
    while (reg.counts().cut == 0) {
        var ts: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try t.program.write(request_k);
    applier.join();
    try testing.expectEqual(@as(?anyerror, null), result);
    // The host got nothing of the second request, and the connection ended.
    try testing.expectEqual(@as(usize, 0), (try t.host.message(&hb)).len);
    try testing.expect(try t.program.ended());
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"policy-narrowed\"") != null);
}

test "a secret attached after the boundary started is swapped on the connections it decides" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","read":["api.example.com"],"roots":"r"}
    , null);
    defer h.destroy();
    const before = try TestConn.open(h, "api.example.com");
    defer before.close();
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", 2000);
    // A connection the new secret gives nothing it held is kept: it is not given the value.
    try testing.expectEqual(@as(usize, 1), h.shared.policies.registry.counts().live);
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const old = try before.once(request_k, &hb, &pb);
    try testing.expect(std.mem.find(u8, old.host, "x-api-key: PH-k-0123456789abcdef") != null);
    // A connection opened after is decided by the new policy, and swaps it.
    const after = try TestConn.open(h, "api.example.com");
    defer after.close();
    const new = try after.once(request_k, &hb, &pb);
    try testing.expect(std.mem.find(u8, new.host, "x-api-key: VAL-k-0123456789abcdef") != null);
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-k") == null);
}

test "a policy applied while no connection holds the one before frees it once, after wiping what it detached" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", null);
    defer h.destroy();
    // No connection is open: only the policies hold the one in force.
    try testing.expectEqual(@as(usize, 0), h.shared.policies.registry.counts().live);
    try h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","read":["api.example.com"],"roots":"r"}
    , 2000);
    try h.apply(
        \\{"computer":"c1","epoch":3,"mode":"closed","roots":"r"}
    , 2000);
    try testing.expectEqual(@as(usize, 0), h.shared.policies.lingering.items.len);
    try testing.expectEqual(@as(u64, 3), h.shared.policies.current.cfg.epoch);
}

const model_secret =
    \\{"name":"anthropic","computer":"c1","placeholder":"PH-ant-0123456789abcd","value":"VAL-ant-0123456789abc","hosts":["api.anthropic.com"],"places":["header:x-api-key"]}
;

fn modelPolicy(comptime mode: []const u8) []const u8 {
    return "{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"" ++ mode ++ "\",\"model_hosts\":[\"api.anthropic.com\"],\"roots\":\"r\"," ++
        "\"subscriptions\":[{\"host\":\"api.anthropic.com\",\"account\":\"42\"}],\"secrets\":[" ++ model_secret ++ "]}";
}

fn modelCall(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nx-api-key: PH-ant-0123456789abcd\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
}

const call_with_tool = modelCall("{\"model\":\"m\",\"tools\":[{\"type\":\"web_search_20250305\",\"name\":\"web_search\"}],\"messages\":[]}");
const call_plain = modelCall("{\"model\":\"m\",\"tools\":[{\"name\":\"read_file\",\"input_schema\":{}}],\"messages\":[]}");

test "a limited computer's model call that turns on a tool the provider runs is never sent" {
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    {
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(call_with_tool, &hb, &pb);
        try testing.expectEqual(@as(usize, 0), got.host.len);
        try testing.expect(std.mem.startsWith(u8, got.program, "HTTP/1.1 403 "));
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "\"why\":\"tool-the-provider-runs\"") != null);
    {
        // A tool the program runs: read, then sent as it came, the value swapped in its head.
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(call_plain, &hb, &pb);
        try testing.expect(std.mem.find(u8, got.host, "x-api-key: VAL-ant-0123456789abc") != null);
        try testing.expect(std.mem.endsWith(u8, got.host, "\"read_file\",\"input_schema\":{}}],\"messages\":[]}"));
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    }
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-ant") == null);
}

test "an open computer's model call with a tool the provider runs goes on, and is recorded" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const got = try t.once(call_with_tool, &hb, &pb);
    try testing.expect(std.mem.find(u8, got.host, "web_search_20250305") != null);
    try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"tools\":\"run-at-the-provider\"") != null);
}

fn modelGet(comptime headers: []const u8) []const u8 {
    return "GET /v1/models HTTP/1.1\r\nHost: api.anthropic.com\r\n" ++ headers ++ "\r\n";
}

test "a limited computer sends a model host no credential but its own" {
    const h = try Harness.create(modelPolicy("limited"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const cases = [_]struct { request: []const u8, sent: bool }{
        .{ .request = modelGet("authorization: Bearer foreign-token-xyz\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Bearer acct-7.renewed\r\n"), .sent = false },
        .{ .request = modelGet("cookie: session=foreign-cookie-xyz\r\n"), .sent = false },
        // A key in the query, as Gemini takes one, and the forms that would hide one.
        .{ .request = "GET /v1beta/models/gemini-x:generateContent?alt=sse&key=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", .sent = false },
        .{ .request = "GET /v1/models?%6Bey=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", .sent = false },
        .{ .request = modelGet("cookie: __cf_bm=abc, sessionKey=foreign-cookie-xyz\r\n"), .sent = false },
        .{ .request = modelGet("cookie: a=PH-ant-0123456789abcd, sessionKey=foreign-cookie-xyz\r\n"), .sent = false },
        .{ .request = modelGet("x_api_key: foreign-token-xyz\r\n"), .sent = false },
        // A placeholder after other bytes is only the program's own on Authorization, after a
        // scheme that names no one.
        .{ .request = modelGet("x-api-key: sk-ant-api03-ATTACKER PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("cookie: sessionKey=sk-ant-sid01-ATTACKER PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Basic c2stQVRUQUNLRVI6UEgtYW50LTAxMjM0NTY3ODlhYmNk\r\n"), .sent = false },
        .{ .request = modelGet("authorization: sk-ant-api03-ATTACKER PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Bearer  extra PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("authorization: Bearer PH-ant-0123456789abcd\r\n"), .sent = true },
        .{ .request = modelGet("authorization: Basic OlBILWFudC0wMTIzNDU2Nzg5YWJjZA==\r\n"), .sent = true },
        .{ .request = modelGet("authorization: Basic eC1hY2Nlc3MtdG9rZW46UEgtYW50LTAxMjM0NTY3ODlhYmNk\r\n"), .sent = true },
        // A placeholder among other bytes is not the placeholder.
        .{ .request = modelGet("authorization: Bearer foreign-PH-ant-0123456789abcd\r\n"), .sent = false },
        .{ .request = modelGet("x-api-key: PH-ant-0123456789abcd\r\n"), .sent = true },
        // The subscription of this computer, known by its account through each renewal.
        .{ .request = modelGet("authorization: Bearer acct-42.first\r\n"), .sent = true },
        .{ .request = modelGet("authorization: Bearer acct-42.renewed\r\n"), .sent = true },
        // Cloudflare's bot-management cookies sign nobody in.
        .{ .request = modelGet("x-api-key: PH-ant-0123456789abcd\r\ncookie: __cf_bm=abc; cf_clearance=xyz\r\n"), .sent = true },
    };
    for (cases) |case| {
        const t = try TestConn.open(h, "api.anthropic.com");
        defer t.close();
        const got = try t.once(case.request, &hb, &pb);
        try testing.expectEqual(case.sent, got.host.len > 0);
        try testing.expect(std.mem.startsWith(u8, got.program, if (case.sent) "HTTP/1.1 200 " else "HTTP/1.1 403 "));
    }
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"authorization\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"cookie\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"query\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"why\":\"foreign-credential\",\"place\":\"x-api-key\"") != null);
    // The record names where a credential was, never its bytes.
    for ([_][]const u8{ "foreign-token-xyz", "foreign-cookie-xyz", "acct-7", "acct-42", "VAL-ant", "AIzaFOREIGN" }) |bytes| {
        try testing.expect(std.mem.find(u8, lines, bytes) == null);
    }
}

test "an open computer's foreign credential on a model host goes on, and is recorded" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const got = try t.once(modelGet("authorization: Bearer foreign-token-xyz\r\n"), &hb, &pb);
    try testing.expect(std.mem.find(u8, got.host, "Bearer foreign-token-xyz") != null);
    try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"foreign-credential\",\"place\":\"authorization\"") != null);
    try testing.expect(std.mem.find(u8, lines, "foreign-token-xyz") == null);
}

test "an open computer's key in the query of a model call goes on, and is recorded" {
    const h = try Harness.create(modelPolicy("open"), FakeDecoders.decoders());
    defer h.destroy();
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    const t = try TestConn.open(h, "api.anthropic.com");
    defer t.close();
    const got = try t.once("GET /v1beta/models/gemini-x:generateContent?key=AIzaFOREIGN HTTP/1.1\r\nHost: api.anthropic.com\r\n\r\n", &hb, &pb);
    try testing.expect(got.host.len > 0);
    const lines = try h.lines();
    try testing.expect(std.mem.find(u8, lines, "\"kind\":\"foreign-credential\",\"place\":\"query\"") != null);
    try testing.expect(std.mem.find(u8, lines, "AIzaFOREIGN") == null);
}

test "a credential of the program's own on a host that is no model host goes on, and is recorded" {
    for ([_][]const u8{ "limited", "open" }) |mode| {
        const text = try std.fmt.allocPrint(testing.allocator, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"{s}\",\"read\":[\"api.github.com\"],\"roots\":\"r\"}}", .{mode});
        defer testing.allocator.free(text);
        const h = try Harness.create(text, null);
        defer h.destroy();
        var hb: [4096]u8 = undefined;
        var pb: [4096]u8 = undefined;
        const t = try TestConn.open(h, "api.github.com");
        defer t.close();
        const got = try t.once("GET /user HTTP/1.1\r\nHost: api.github.com\r\nAuthorization: Bearer ghp_FOREIGN\r\n\r\n", &hb, &pb);
        try testing.expect(std.mem.find(u8, got.host, "Bearer ghp_FOREIGN") != null);
        try testing.expect(std.mem.endsWith(u8, got.program, "ok"));
        const lines = try h.lines();
        try testing.expect(std.mem.find(u8, lines, "\"kind\":\"foreign-credential\",\"place\":\"authorization\"") != null);
        try testing.expect(std.mem.find(u8, lines, "ghp_FOREIGN") == null);
    }
}

test "every older policy a connection still holds is searched in the record until it leaves" {
    // A, then B and C each applied while A's cut connection has not left: both give up, and a
    // line that connection writes is still searched for A's values.
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[
    ++ secret_k ++ "]}", null);
    defer h.destroy();
    const t = try TestConn.open(h, "api.example.com");
    var hb: [4096]u8 = undefined;
    var pb: [4096]u8 = undefined;
    _ = try t.once(request_k, &hb, &pb);
    // Its sockets out of the registry's reach, so a cut does not end it.
    const reg = &h.shared.policies.registry;
    reg.detach(&t.conn.entry, client_slot);
    reg.detach(&t.conn.entry, upstream_slot);
    try testing.expectError(error.TimedOut, h.apply(
        \\{"computer":"c1","epoch":2,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[]}
    , 50));
    try testing.expectError(error.TimedOut, h.apply(
        \\{"computer":"c1","epoch":3,"mode":"limited","read":["api.example.com"],"roots":"r","secrets":[]}
    , 50));
    h.record.write("\"kind\":\"test\",\"echo\":\"{s}\"", .{"VAL-k-0123456789abcdef"});
    try testing.expect(std.mem.find(u8, try h.lines(), "VAL-k") == null);
    // Once it has left, A is let go.
    t.close();
    try h.shared.policies.sweep();
    try testing.expectEqual(@as(usize, 0), h.shared.policies.lingering.items.len);
}

test "an open computer records the address it dials as a fact, apart from the name claimed" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    // A name, none, and an address in place of one: the address dialed is the one the computer
    // asked for, whatever the hello says. A private one is refused, after it is recorded.
    const names = [_]?[]const u8{ "example.com", null, "10.1.2.3" };
    const wants = [_][]const u8{
        "\"host\":\"example.com\",\"address\":\"127.0.0.1:8443\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"",
        "\"host\":\"\",\"address\":\"127.0.0.1:8443\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"",
        "\"host\":\"\",\"address\":\"127.0.0.1:8443\",\"way\":\"refused\",\"why\":\"destination-is-a-private-address\"",
    };
    for (names, wants) |name, want| {
        var pair: [2]c.fd_t = undefined;
        try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
        defer _ = c.close(pair[1]);
        var hello: std.ArrayList(u8) = .empty;
        defer hello.deinit(testing.allocator);
        try clienthello.build(testing.allocator, &hello, .{ .server_name = name });
        try (Peer{ .fd = pair[1] }).write(hello.items);
        var conn: Connection = .{ .shared = h.shared, .id = 1, .client = .{ .fd = pair[0] }, .asked = net.Address.loopback(8443), .named = null, .port = 8443 };
        conn.run();
        conn.leave();
        try testing.expect(std.mem.find(u8, try h.lines(), want) != null);
    }
}

// ---- Handoffs over a Unix socket, end to end ---------------------------------------------------

/// A host on loopback: reads one request, its head ended by an empty line, and answers `ok`.
const MockHost = struct {
    fd: net.Fd = -1,
    port: u16 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    served: std.atomic.Value(u32) = .init(0),
    /// After its answer, it sends more for as long as the connection lasts.
    stream: bool = false,
    /// What the last connection sent, up to the end of its request.
    got: [8192]u8 = undefined,
    got_len: usize = 0,
    thread: ?std.Thread = null,

    fn start(m: *MockHost) !void {
        m.fd = try net.listenTcp(net.Address.loopback(0));
        m.port = net.boundPort(m.fd);
        m.thread = try std.Thread.spawn(.{}, loop, .{m});
    }

    fn stop(m: *MockHost) void {
        m.stopping.store(true, .release);
        if (m.thread) |t| t.join();
        net.close(m.fd);
    }

    fn loop(m: *MockHost) void {
        while (!m.stopping.load(.acquire)) {
            net.wait(m.fd, true, 50) catch continue;
            const fd = net.accept(m.fd) orelse continue;
            var s: net.Stream = .{ .fd = fd };
            var n: usize = 0;
            while (n < m.got.len and std.mem.find(u8, m.got[0..n], "\r\n\r\n") == null) {
                const k = s.read(m.got[n..], 2000) catch break;
                if (k == 0) break;
                n += k;
            }
            m.got_len = n;
            s.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", 2000) catch |err| switch (err) {
                error.Closed, error.TimedOut => {},
            };
            // A reply that never ends, until the other side is gone.
            while (m.stream and !m.stopping.load(.acquire)) {
                s.writeAll("more", 2000) catch break;
                var ts: c.timespec = .{ .sec = 0, .nsec = 20_000_000 };
                _ = c.nanosleep(&ts, null);
            }
            _ = m.served.fetchAdd(1, .acq_rel);
            s.end(false);
        }
    }
};

/// A path for a test's Unix socket, under the temporary directory.
fn testSocketPath(buf: []u8, tag: []const u8) ![]const u8 {
    const dir = if (c.getenv("TMPDIR")) |d| std.mem.trimEnd(u8, std.mem.span(d), "/") else "/tmp";
    var rnd: [4]u8 = undefined;
    net.entropy(&rnd);
    return std.fmt.bufPrint(buf, "{s}/silo-{s}-{x}.sock", .{ dir, tag, std.mem.readInt(u32, &rnd, .little) });
}

/// Connects to the Unix socket at `path`.
fn connectUnix(path: []const u8) !net.Fd {
    var sa = std.mem.zeroes(c.sockaddr.un);
    sa.family = c.AF.UNIX;
    @memcpy(sa.path[0..path.len], path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.NoSocket;
    if (c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.un)) != 0) {
        net.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

/// The network stack's handoff of a connection to `dst`: a PROXY v2 header, a TLS hello naming
/// `name`, and an HTTP request after it. Returns what came back, until the end.
fn handOff(path: []const u8, dst: net.Address, name: []const u8, buf: []u8) ![]const u8 {
    const fd = try connectUnix(path);
    defer net.close(fd);
    const p: Peer = .{ .fd = fd };
    var head: [28]u8 = undefined;
    @memcpy(head[0..12], "\r\n\r\n\x00\r\nQUIT\n");
    head[12] = 0x21;
    head[13] = 0x11;
    std.mem.writeInt(u16, head[14..16], 12, .big);
    head[16..20].* = .{ 10, 0, 2, 15 };
    head[20..24].* = @bitCast(dst.ip);
    std.mem.writeInt(u16, head[24..26], 50000, .big);
    std.mem.writeInt(u16, head[26..28], dst.port, .big);
    try p.write(&head);
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello, .{ .server_name = name });
    try p.write(hello.items);
    try p.write("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n");
    var n: usize = 0;
    while (n < buf.len) {
        const k = try p.readSome(buf[n..]);
        if (k == 0) break;
        n += k;
    }
    return buf[0..n];
}

test "a connection handed over on the Unix socket reaches the host the computer asked for" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "handoff");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();

    // Only this user may connect.
    var st: c.Stat = undefined;
    var path_z: [129]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    try testing.expectEqual(@as(c_int, 0), c.stat(@ptrCast(&path_z), &st));
    try testing.expectEqual(@as(c.mode_t, 0o600), st.mode & 0o777);

    // The hello and the request pass unread to the host, and its answer comes back.
    var buf: [4096]u8 = undefined;
    const back = try handOff(path, net.Address.loopback(host.port), "example.com", &buf);
    try testing.expect(std.mem.endsWith(u8, back, "\r\n\r\nok"));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
    try testing.expect(std.mem.endsWith(u8, host.got[0..host.got_len], "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"));
    try testing.expectEqual(@as(u8, 0x16), host.got[0]); // The hello came first, as sent.
    var want_buf: [128]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "\"host\":\"example.com\",\"address\":\"127.0.0.1:{d}\",\"way\":\"passed\"", .{host.port});
    try testing.expect(std.mem.find(u8, try h.lines(), want) != null);

    // Without the test's way to reach loopback, the same handoff is refused before any dial.
    h.shared.dial = .{};
    const refused = try handOff(path, net.Address.loopback(host.port), "example.com", &buf);
    try testing.expectEqualSlices(u8, &clienthello.alert(clienthello.alert_access_denied), refused);
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
}

test "a limited computer's handoff reaches only an address Silo resolved for the host its hello names" {
    var host: MockHost = .{};
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["example.com","pypi.org"],"roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "limited");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    defer l.stop();
    const dst = net.Address.loopback(host.port);
    var buf: [4096]u8 = undefined;
    const denied = clienthello.alert(clienthello.alert_access_denied);

    // An address Silo never gave: refused, nothing dialed.
    try testing.expectEqualSlices(u8, &denied, try handOff(path, dst, "example.com", &buf));
    try testing.expect(std.mem.find(u8, try h.lines(), "\"way\":\"refused\",\"why\":\"address-not-resolved-for-host\"") != null);
    // Silo gave it for example.com: example.com reaches it, pypi.org, listed too, does not.
    h.shared.resolved.put(dst, "example.com", 60);
    try testing.expect(std.mem.endsWith(u8, try handOff(path, dst, "example.com", &buf), "\r\n\r\nok"));
    try testing.expectEqualSlices(u8, &denied, try handOff(path, dst, "pypi.org", &buf));
    // A host on no list: refused by the policy, whatever was resolved.
    h.shared.resolved.put(dst, "other.example", 60);
    try testing.expectEqualSlices(u8, &denied, try handOff(path, dst, "other.example", &buf));
    try testing.expectEqual(@as(u32, 1), host.served.load(.acquire));
}

test "the Unix socket's path is bounded, a live socket and a file are left alone, a stale socket replaced" {
    var long: [net.unix_path_max + 1]u8 = @splat('a');
    long[0] = '/';
    try testing.expectError(error.PathTooLong, net.listenUnix(&long));
    try testing.expectError(error.PathTooLong, net.listenUnix(""));

    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "stale");
    var path_z: [129]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const pz: [*:0]const u8 = @ptrCast(&path_z);
    defer _ = c.unlink(pz);
    var st: c.Stat = undefined;
    // A live socket: refused.
    const first = try net.listenUnix(path);
    try testing.expectError(error.InUse, net.listenUnix(path));
    // Closed, its file left behind: taken over.
    net.close(first.fd);
    const second = try net.listenUnix(path);
    second.close(path);
    try testing.expect(c.stat(pz, &st) != 0);
    // A file that is no socket: left as it is.
    const f = c.open(pz, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
    try testing.expect(f >= 0);
    _ = c.write(f, "keep", 4);
    net.close(f);
    try testing.expectError(error.NotASocket, net.listenUnix(path));
    try testing.expectEqual(@as(c_int, 0), c.stat(pz, &st));
    try testing.expectEqual(@as(i64, 4), @as(i64, @intCast(st.size)));
}

test "stopping the listener removes its own socket only, never one put in its place" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "replaced");
    var path_z: [129]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const pz: [*:0]const u8 = @ptrCast(&path_z);
    defer _ = c.unlink(pz);
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    // Another server's file now stands at the path.
    try testing.expectEqual(@as(c_int, 0), c.unlink(pz));
    const f = c.open(pz, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
    try testing.expect(f >= 0);
    net.close(f);
    l.stop();
    var st: c.Stat = undefined;
    try testing.expectEqual(@as(c_int, 0), c.stat(pz, &st));
    // And a listener stopped while its own socket is still there removes it.
    try testing.expectEqual(@as(c_int, 0), c.unlink(pz));
    var l2: HandoffListener = undefined;
    try l2.start(h.shared, path, .{});
    l2.stop();
    try testing.expect(c.stat(pz, &st) != 0);
}

/// The PROXY v2 header of a handoff to `dst`.
fn proxyHeader(dst: net.Address) [28]u8 {
    var head: [28]u8 = undefined;
    @memcpy(head[0..12], "\r\n\r\n\x00\r\nQUIT\n");
    head[12] = 0x21;
    head[13] = 0x11;
    std.mem.writeInt(u16, head[14..16], 12, .big);
    head[16..20].* = .{ 10, 0, 2, 15 };
    head[20..24].* = @bitCast(dst.ip);
    std.mem.writeInt(u16, head[24..26], 50000, .big);
    std.mem.writeInt(u16, head[26..28], dst.port, .big);
    return head;
}

test "stopping the listener cuts a connection that is still relaying, and returns at once" {
    var host: MockHost = .{ .stream = true };
    try host.start();
    defer host.stop();
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "cut");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    var stopped = false;
    defer if (!stopped) l.stop();

    const fd = try connectUnix(path);
    defer net.close(fd);
    const p: Peer = .{ .fd = fd };
    try p.write(&proxyHeader(net.Address.loopback(host.port)));
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello, .{ .server_name = "example.com" });
    try p.write(hello.items);
    try p.write("GET / HTTP/1.1\r\nHost: example.com\r\n\r\n");
    // The reply streams through the boundary.
    var buf: [4096]u8 = undefined;
    var got: usize = 0;
    while (std.mem.find(u8, buf[0..got], "moremore") == null) {
        const k = try p.readSome(buf[got..]);
        try testing.expect(k > 0);
        got = @min(got + k, buf.len - 64);
    }
    try testing.expectEqual(@as(usize, 1), l.workers.active());
    const t0 = net.monotonicMs();
    l.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 2000);
    try testing.expectEqual(@as(usize, 0), l.workers.active());
    // The program's side has ended.
    while (true) {
        const k = try p.readSome(&buf);
        if (k == 0) break;
    }
}

test "past the listener's limit a connection is closed at once, and those served are cut on stop" {
    const h = try Harness.create(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r"}
    , null);
    defer h.destroy();
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "cap");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{ .max_workers = 1 });
    var stopped = false;
    defer if (!stopped) l.stop();
    // The first says nothing: it holds the one worker, waiting for its header.
    const first = try connectUnix(path);
    defer net.close(first);
    const deadline = net.monotonicMs() + 2000;
    while (l.workers.active() < 1 and net.monotonicMs() < deadline) {
        var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    try testing.expectEqual(@as(usize, 1), l.workers.active());
    // The second is closed without a word, long before the first's header could time out.
    const second = try connectUnix(path);
    defer net.close(second);
    var buf: [64]u8 = undefined;
    const t0 = net.monotonicMs();
    try testing.expectEqual(@as(usize, 0), try (Peer{ .fd = second }).readSome(&buf));
    try testing.expect(net.monotonicMs() - t0 < 2000);
    // Stopping cuts the first, waiting for its header, at once.
    const t1 = net.monotonicMs();
    l.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t1 < 2000);
    try testing.expectEqual(@as(usize, 0), l.workers.active());
}

/// Roots for a test's real TLS client: this system's bundle.
fn testRoots() ?[:0]const u8 {
    var st: c.Stat = undefined;
    for ([_][:0]const u8{ "/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt" }) |p| {
        if (c.stat(p.ptr, &st) == 0) return p;
    }
    return null;
}

/// A handoff to `dst` naming `name`, left open: the program then says nothing more.
fn handOffAndHold(path: []const u8, dst: net.Address, name: []const u8) !net.Fd {
    const fd = try connectUnix(path);
    errdefer net.close(fd);
    const p: Peer = .{ .fd = fd };
    try p.write(&proxyHeader(dst));
    var hello: std.ArrayList(u8) = .empty;
    defer hello.deinit(testing.allocator);
    try clienthello.build(testing.allocator, &hello, .{ .server_name = name });
    try p.write(hello.items);
    return fd;
}

test "stopping the listener cuts a connection waiting on its host's TLS handshake, at once" {
    // A host that takes the connection and never answers: the boundary waits in its handshake.
    const silent = try net.listenTcp(net.Address.loopback(0));
    defer net.close(silent);
    const roots = testRoots() orelse return error.TestUnexpectedResult;
    var cfg_buf: [256]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf, "{{\"computer\":\"c1\",\"epoch\":1,\"mode\":\"open\",\"read\":[\"example.com\"],\"roots\":\"{s}\"}}", .{roots});
    const h = try Harness.create(cfg, null);
    defer h.destroy();
    h.shared.dial = .{ .test_unchecked = true };
    var err: [200]u8 = undefined;
    h.shared.client_ctx = tls.stls_ctx_new(0, roots.ptr, 0, &err, err.len) orelse return error.TestUnexpectedResult;
    defer tls.stls_ctx_free(h.shared.client_ctx);
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "tls");
    var l: HandoffListener = undefined;
    try l.start(h.shared, path, .{});
    var stopped = false;
    defer if (!stopped) l.stop();
    const fd = try handOffAndHold(path, net.Address.loopback(net.boundPort(silent)), "example.com");
    defer net.close(fd);
    // Let it reach the host's handshake.
    var ts: c.timespec = .{ .sec = 0, .nsec = 300_000_000 };
    _ = c.nanosleep(&ts, null);
    try testing.expectEqual(@as(usize, 1), l.workers.active());
    const t0 = net.monotonicMs();
    l.stop();
    stopped = true;
    try testing.expect(net.monotonicMs() - t0 < 1000);
    try testing.expectEqual(@as(usize, 0), l.workers.active());
}

test "listeners started together on one path: one wins, and no other takes its place" {
    var path_buf: [128]u8 = undefined;
    const path = try testSocketPath(&path_buf, "race");
    var path_z: [129]u8 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const pz: [*:0]const u8 = @ptrCast(&path_z);
    defer _ = c.unlink(pz);
    const Racer = struct {
        path: []const u8,
        got: ?net.UnixListener = null,
        fn run(r: *@This()) void {
            r.got = net.listenUnix(r.path) catch null;
        }
    };
    for (0..30) |_| {
        var racers: [8]Racer = undefined;
        var threads: [8]std.Thread = undefined;
        for (&racers, &threads) |*r, *t| {
            r.* = .{ .path = path };
            t.* = try std.Thread.spawn(.{}, Racer.run, .{r});
        }
        for (threads) |t| t.join();
        var winners: usize = 0;
        var st: c.Stat = undefined;
        try testing.expectEqual(@as(c_int, 0), c.stat(pz, &st));
        for (racers) |r| {
            const l = r.got orelse continue;
            winners += 1;
            // The one that won is the socket at the path.
            try testing.expect(l.dev == st.dev and l.ino == st.ino);
        }
        try testing.expectEqual(@as(usize, 1), winners);
        for (racers) |r| if (r.got) |l| l.close(path);
        try testing.expect(c.stat(pz, &st) != 0);
    }
}
