//! The computer's policy at the boundary, and its epochs (`network-modes-v2`,
//! `open-limited-or-closed`, `secrets-held-outside`).
//!
//! A policy is one `config.Config`: the network setting, the hosts, and the secrets attached to
//! the computer, numbered by `epoch`. `decide` says what a policy does with a connection from
//! what the program asked for. Every connection the boundary serves is in a `Registry`, with
//! what it was decided by: its ask, the decision, and a digest of each secret value it holds.
//!
//! A newer policy is applied in two steps, so that nothing it narrows outlives its
//! acknowledgement (`ConnsCut`, `NoPostRevocationTraffic`, `ValueWiped`):
//!
//! 1. `Registry.begin` installs it, so that every connection decided after reads it, and marks
//!    cut every registered connection it no longer allows, shutting its sockets down at once;
//! 2. `Registry.wait` returns once every connection marked cut has left the registry. A
//!    connection leaves only after its sockets are closed and every value it held is wiped.
//!
//! Only then may the helper confirm the epoch. Each request on a connection is also held to the
//! policy in force when it is read (`Registry.check`): a connection a newer policy no longer
//! allows is cut before its request goes on.

const std = @import("std");
const config = @import("config.zig");
const swap = @import("swap.zig");
const mint = @import("mint.zig");
const net = @import("net.zig");
const c = std.c;

const Config = config.Config;

/// What the program asked for, as the boundary read it before deciding.
pub const Ask = struct {
    /// The name the program gave, lowercase; empty when it gave none, or an address.
    host: []const u8,
    /// The program gave an address as the name, or no name at all.
    no_name: bool = false,
    /// The program gave an address where a name goes.
    name_is_address: bool = false,
    /// The program's hello carries an encrypted name (ECH).
    ech: bool = false,
};

/// What a policy does with a connection.
pub const Decision = union(enum) {
    /// Refused, and why, in the record's words.
    refuse: []const u8,
    /// Passed encrypted and unread.
    pass,
    /// The encryption ended, and the requests and replies read.
    read,

    pub fn same(a: Decision, b: Decision) bool {
        return switch (a) {
            .refuse => switch (b) {
                .refuse => true,
                .pass, .read => false,
            },
            .pass => switch (b) {
                .pass => true,
                .refuse, .read => false,
            },
            .read => switch (b) {
                .read => true,
                .refuse, .pass => false,
            },
        };
    }
};

/// The names a limited computer never reaches by name: they name a network inside, not a host
/// of the internet.
const inside_suffixes = [_][]const u8{ ".local", ".home.arpa", ".internal", ".localhost" };

/// Whether `host` names something inside: a single label, or a name under a suffix that is.
pub fn namesInside(host: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, host, ".");
    if (std.mem.findScalar(u8, trimmed, '.') == null) return true;
    for (inside_suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(trimmed, suffix)) return true;
        if (std.ascii.eqlIgnoreCase(trimmed, suffix[1..])) return true;
    }
    return false;
}

/// What `p` does with a connection that asked `ask`.
pub fn decide(p: *const Config, ask: Ask) Decision {
    switch (p.mode) {
        .closed => return .{ .refuse = "network-closed" },
        .open => {
            if (ask.no_name or ask.name_is_address) return .pass;
            // An encrypted name (ECH, or Chrome's GREASE of it) changes nothing on a host Silo
            // reads: it ends the connection itself, and a client that really encrypted its name
            // stops at the certificate (`ech_required`).
            if (p.isRead(ask.host)) return .read;
            return .pass;
        },
        .limited => {
            // A limited computer reaches hosts by name only, and only names of the internet.
            if (ask.no_name) return .{ .refuse = "no-server-name" };
            if (ask.name_is_address) return .{ .refuse = "address-as-server-name" };
            if (namesInside(ask.host)) return .{ .refuse = "name-inside" };
            // A read host's connection Silo ends itself: an encrypted name hides nothing there.
            if (p.isRead(ask.host)) return .read;
            // A connection passed unread is allowed by the name it gives, which an encrypted
            // name may not be: refused.
            if (ask.ech) return .{ .refuse = "encrypted-server-name" };
            if (Config.inList(p.allow, ask.host)) return .pass;
            return .{ .refuse = "host-not-on-the-list" };
        },
    }
}

/// What a policy does with a lookup of a name (`name-lookups`).
pub const Lookup = enum {
    /// Answered `REFUSED`: a closed computer looks nothing up.
    refuse,
    /// Answered "no such name" by Silo, and asked of no other server.
    not_found,
    /// An open computer's: asked of Silo's upstream resolver as it came.
    forward,
    /// A limited computer's host on its lists: asked of Silo's upstream resolver in one form only,
    /// its name lowercase and its type a standard one, so that nothing else a program chooses
    /// leaves the Mac in it.
    listed,
};

/// What `p` does with a lookup of `name`, lowercase and without its last dot. A limited computer
/// looks up only the hosts it may reach, so a name not on its lists never leaves the Mac.
pub fn lookupBy(p: *const Config, name: []const u8) Lookup {
    return switch (p.mode) {
        .closed => .refuse,
        .open => .forward,
        .limited => if (Config.inList(p.allow, name) or p.isRead(name)) .listed else .not_found,
    };
}

/// A secret a connection holds the value of: its name, and a digest of what it swaps by, to
/// tell whether a newer policy still gives the connection the same.
pub const Held = struct {
    name: []const u8,
    digest: [32]u8,
};

/// A digest of what a connection swaps a secret by: its value, its placeholder and the places
/// it may be swapped in. A newer policy that changes any of them, a place taken away or a
/// placeholder rotated, no longer gives a connection what it holds, and cuts it.
pub fn digestOf(s: swap.Secret) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const part = struct {
        fn f(hh: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
            var len: [8]u8 = undefined;
            std.mem.writeInt(u64, &len, bytes.len, .little);
            hh.update(&len);
            hh.update(bytes);
        }
    }.f;
    part(&h, s.value);
    part(&h, s.placeholder);
    for (s.places) |place| {
        part(&h, @tagName(place));
        part(&h, switch (place) {
            .header, .authorization, .query, .cookie => |arg| arg,
            .basic_password, .path_segment => "",
        });
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return d;
}

/// Whether `p` gives a connection to `host` the value `held` names, unchanged.
pub fn gives(p: *const Config, host: []const u8, held: Held) bool {
    for (p.secrets) |s| {
        if (!p.holds(s) or !std.mem.eql(u8, s.name, held.name)) continue;
        if (!Config.inList(s.hosts, host)) return false;
        return std.mem.eql(u8, &digestOf(s), &held.digest);
    }
    return false;
}

/// A digest of the rules `p` holds each request to `host` by, past the decision: the network
/// setting, whether the host is a model host, and the subscription sign-ins known for it. A
/// connection keeps the policy it was decided by for its requests, so one whose rules a newer
/// policy changes is cut rather than held to rules no longer in force.
pub fn rulesOf(p: *const Config, host: []const u8) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(@tagName(p.mode));
    h.update(if (Config.inList(p.model_hosts, host)) "\x01" else "\x00");
    for (p.subscriptions) |s| {
        if (!std.ascii.eqlIgnoreCase(s.host, host)) continue;
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, s.account.len, .little);
        h.update(&len);
        h.update(s.account);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return d;
}

/// Whether policy `p` still allows a connection that asked `ask`, was decided `was` under the
/// rules `rules` (`rulesOf`), and holds `held`: the same decision, the same rules, and every
/// value it holds still attached to this computer for its host, unchanged. A secret attached
/// since is no reason to cut: the connection gains nothing.
pub fn stillAllows(p: *const Config, ask: Ask, was: Decision, rules: [32]u8, held: []const Held) bool {
    if (!decide(p, ask).same(was)) return false;
    if (!std.mem.eql(u8, &rulesOf(p, ask.host), &rules)) return false;
    for (held) |h| {
        if (!gives(p, ask.host, h)) return false;
    }
    return true;
}

/// The most secrets one connection holds the values of.
pub const held_max = 32;

/// One connection, as the registry knows it.
pub const Entry = struct {
    ask: Ask = .{ .host = "" },
    host_buf: [254]u8 = undefined,
    decision: Decision = .pass,
    /// The rules it was decided under (`rulesOf`).
    rules: [32]u8 = @splat(0),
    held: [held_max]Held = undefined,
    held_names: [held_max][64]u8 = undefined,
    held_len: usize = 0,
    /// The epoch it was last checked against.
    epoch: u64 = 0,
    /// The network setting of the policy it was last checked against: a limited computer's
    /// requests to a model host are read before they are sent.
    mode: config.NetworkMode = .open,
    /// Its sockets, shut down when it is cut. -1 when it has none yet.
    fds: [2]net.Fd = .{ -1, -1 },
    /// A newer policy no longer allows it: it must end, and nothing more of it goes on.
    cut: bool = false,
    registered: bool = false,
    next: ?*Entry = null,

    pub fn heldSlice(e: *const Entry) []const Held {
        return e.held[0..e.held_len];
    }

    fn shutDown(e: *Entry) void {
        for (e.fds) |fd| {
            if (fd >= 0) _ = c.shutdown(fd, c.SHUT.RDWR);
        }
    }
};

pub const ApplyError = error{
    /// The epoch is not newer than the one in force.
    NotNewer,
    /// Connections the narrowing cut did not end in time: the helper ends the computer's
    /// network instead.
    TimedOut,
};

/// Every connection of one computer, and the policy in force.
pub const Registry = struct {
    mutex: c.pthread_mutex_t = .{},
    changed: c.pthread_cond_t = .{},
    /// The policy in force. Owned by the caller of `init` and of each `begin`, and freed by
    /// `retire` once a newer one is in force.
    policy: *const Config,
    head: ?*Entry = null,
    /// Connections marked cut that have not left yet.
    cutting: usize = 0,

    pub fn init(policy: *const Config) Registry {
        return .{ .policy = policy };
    }

    fn lock(r: *Registry) void {
        _ = c.pthread_mutex_lock(&r.mutex);
    }
    fn unlock(r: *Registry) void {
        _ = c.pthread_mutex_unlock(&r.mutex);
    }

    /// Decides a new connection by the policy in force, and registers it with what it holds:
    /// `hold` is called, under the registry's lock, with the policy it was decided by, to copy
    /// what the connection needs of it. Returns the decision.
    pub fn enter(r: *Registry, e: *Entry, ask: Ask, hold: anytype) Decision {
        r.lock();
        defer r.unlock();
        const n = @min(ask.host.len, e.host_buf.len);
        @memcpy(e.host_buf[0..n], ask.host[0..n]);
        e.ask = ask;
        e.ask.host = e.host_buf[0..n];
        e.decision = decide(r.policy, e.ask);
        e.rules = rulesOf(r.policy, e.ask.host);
        e.epoch = r.policy.epoch;
        e.fds = .{ -1, -1 };
        e.mode = r.policy.mode;
        e.held_len = 0;
        switch (e.decision) {
            .read => {
                for (r.policy.secrets) |s| {
                    if (!r.policy.holds(s) or !Config.inList(s.hosts, e.ask.host)) continue;
                    if (e.held_len == held_max or s.name.len > e.held_names[0].len) {
                        // More than a connection can follow: refused rather than held unseen.
                        e.decision = .{ .refuse = "too-many-secrets" };
                        break;
                    }
                    const name = e.held_names[e.held_len][0..s.name.len];
                    @memcpy(name, s.name);
                    e.held[e.held_len] = .{ .name = name, .digest = digestOf(s) };
                    e.held_len += 1;
                }
            },
            .refuse, .pass => {},
        }
        switch (e.decision) {
            .refuse => {},
            .pass, .read => hold.take(r.policy, e.decision),
        }
        e.cut = false;
        e.registered = true;
        e.next = r.head;
        r.head = e;
        return e.decision;
    }

    /// Gives the registry a socket of the connection, to shut down if it is cut. Returns false
    /// when it is already cut: the caller closes the socket and ends.
    pub fn attach(r: *Registry, e: *Entry, slot: u1, fd: net.Fd) bool {
        r.lock();
        defer r.unlock();
        e.fds[slot] = fd;
        if (e.cut) {
            e.fds[slot] = -1;
            return false;
        }
        return true;
    }

    /// Whether a request read now may go on: the connection is not cut, and the policy in
    /// force still allows it. One it no longer allows is cut here.
    pub fn check(r: *Registry, e: *Entry) bool {
        return r.gate(e) != null;
    }

    /// `check`, with the network setting in force when the request goes on, or null when it
    /// does not.
    pub fn gate(r: *Registry, e: *Entry) ?config.NetworkMode {
        r.lock();
        defer r.unlock();
        if (e.cut) return null;
        if (e.epoch == r.policy.epoch) return e.mode;
        if (stillAllows(r.policy, e.ask, e.decision, e.rules, e.heldSlice())) {
            e.epoch = r.policy.epoch;
            e.mode = r.policy.mode;
            return e.mode;
        }
        r.markCut(e);
        return null;
    }

    /// Takes a socket of the connection back from the registry, before the connection closes
    /// it: a number closed may be given to another connection's socket, which a cut must never
    /// shut down.
    pub fn detach(r: *Registry, e: *Entry, slot: u1) void {
        r.lock();
        defer r.unlock();
        e.fds[slot] = -1;
    }

    /// What the policy in force does with a lookup of `name` (`lookupBy`).
    pub fn lookup(r: *Registry, name: []const u8) Lookup {
        r.lock();
        defer r.unlock();
        return lookupBy(r.policy, name);
    }

    /// The network setting of the policy in force.
    pub fn mode(r: *Registry) config.NetworkMode {
        r.lock();
        defer r.unlock();
        return r.policy.mode;
    }

    fn markCut(r: *Registry, e: *Entry) void {
        if (e.cut) return;
        e.cut = true;
        r.cutting += 1;
        e.shutDown();
    }

    /// Takes the connection out. Its sockets are closed and its values wiped before.
    pub fn leave(r: *Registry, e: *Entry) void {
        r.lock();
        defer r.unlock();
        if (!e.registered) return;
        var link = &r.head;
        while (link.*) |cur| {
            if (cur == e) {
                link.* = cur.next;
                break;
            }
            link = &cur.next;
        }
        e.registered = false;
        e.fds = .{ -1, -1 };
        if (e.cut) {
            r.cutting -= 1;
            _ = c.pthread_cond_broadcast(&r.changed);
        }
    }

    /// Installs `next` and cuts every connection it no longer allows. Returns the policy it
    /// replaced, which the caller frees once `wait` returns: nothing reads it after.
    pub fn begin(r: *Registry, next: *const Config) ApplyError!*const Config {
        r.lock();
        defer r.unlock();
        if (next.epoch <= r.policy.epoch) return error.NotNewer;
        const old = r.policy;
        r.policy = next;
        var it = r.head;
        while (it) |e| : (it = e.next) {
            if (e.cut) continue;
            if (stillAllows(next, e.ask, e.decision, e.rules, e.heldSlice())) {
                e.epoch = next.epoch;
                e.mode = next.mode;
            } else r.markCut(e);
        }
        return old;
    }

    /// Waits until every connection marked cut has left, for at most `timeout_ms`.
    pub fn wait(r: *Registry, timeout_ms: i64) ApplyError!void {
        const deadline = net.nowMs() + timeout_ms;
        r.lock();
        defer r.unlock();
        while (r.cutting > 0) {
            const now = net.nowMs();
            if (now >= deadline) return error.TimedOut;
            var ts: c.timespec = undefined;
            _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
            const left_ms = @min(deadline - now, 50);
            var nsec = @as(i64, ts.nsec) + left_ms * 1_000_000;
            var sec = @as(i64, ts.sec);
            sec += @divTrunc(nsec, 1_000_000_000);
            nsec = @mod(nsec, 1_000_000_000);
            ts.sec = @intCast(sec);
            ts.nsec = @intCast(nsec);
            _ = c.pthread_cond_timedwait(&r.changed, &r.mutex, &ts);
        }
    }

    /// The epoch in force.
    pub fn epoch(r: *Registry) u64 {
        r.lock();
        defer r.unlock();
        return r.policy.epoch;
    }

    /// How many connections are registered, and how many of them are cut.
    pub fn counts(r: *Registry) struct { live: usize, cut: usize } {
        r.lock();
        defer r.unlock();
        var live: usize = 0;
        var it = r.head;
        while (it) |e| : (it = e.next) live += 1;
        return .{ .live = live, .cut = r.cutting };
    }
};

// Tests.

const testing = std.testing;

fn parsePolicy(text: []const u8) !Config {
    return config.parse(testing.allocator, text);
}

const NoHold = struct {
    pub fn take(_: NoHold, _: *const Config, _: Decision) void {}
};

test "a limited computer refuses names inside, addresses, encrypted names and hosts not listed" {
    var p = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"limited","allow":["github.com"],"read":["registry.npmjs.org"],"roots":"r"}
    );
    defer p.deinit();
    try testing.expect(decide(&p, .{ .host = "github.com" }).same(.pass));
    try testing.expect(decide(&p, .{ .host = "registry.npmjs.org" }).same(.read));
    for ([_][]const u8{ "printer.local", "router.home.arpa", "db.internal", "intranet", "x.localhost", "home.arpa" }) |host| {
        try testing.expectEqualStrings("name-inside", decide(&p, .{ .host = host }).refuse);
    }
    try testing.expectEqualStrings("address-as-server-name", decide(&p, .{ .host = "", .name_is_address = true }).refuse);
    try testing.expectEqualStrings("no-server-name", decide(&p, .{ .host = "", .no_name = true }).refuse);
    try testing.expectEqualStrings("encrypted-server-name", decide(&p, .{ .host = "github.com", .ech = true }).refuse);
    // An encrypted name is refused where the name decides a connection passed unread, and
    // changes nothing where Silo ends the connection itself.
    try testing.expect(decide(&p, .{ .host = "registry.npmjs.org", .ech = true }).same(.read));
    try testing.expectEqualStrings("host-not-on-the-list", decide(&p, .{ .host = "example.com" }).refuse);
}

test "an open computer passes addresses and reads its read hosts; a closed one refuses all" {
    var open = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"open","read":["registry.npmjs.org"],"roots":"r"}
    );
    defer open.deinit();
    try testing.expect(decide(&open, .{ .host = "", .name_is_address = true }).same(.pass));
    try testing.expect(decide(&open, .{ .host = "example.com", .ech = true }).same(.pass));
    try testing.expect(decide(&open, .{ .host = "registry.npmjs.org" }).same(.read));
    try testing.expect(decide(&open, .{ .host = "registry.npmjs.org", .ech = true }).same(.read));
    var closed = try parsePolicy(
        \\{"computer":"c1","epoch":2,"mode":"closed","roots":"r"}
    );
    defer closed.deinit();
    try testing.expectEqualStrings("network-closed", decide(&closed, .{ .host = "registry.npmjs.org" }).refuse);
}

/// The registry's model: what each connection must be after each step, said again plainly.
const Model = struct {
    fn allowed(p: *const Config, e: *const Entry) bool {
        if (!decide(p, e.ask).same(e.decision)) return false;
        if (!std.mem.eql(u8, &rulesOf(p, e.ask.host), &e.rules)) return false;
        for (e.heldSlice()) |h| {
            var found = false;
            for (p.secrets) |s| {
                if (!std.mem.eql(u8, s.name, h.name) or !p.holds(s)) continue;
                found = Config.inList(s.hosts, e.ask.host) and std.mem.eql(u8, &digestOf(s), &h.digest);
            }
            if (!found) return false;
        }
        return true;
    }
};

test "model: after every policy applied, no connection the policy in force does not allow is left, and none of them is let through" {
    // Random histories of connections opening, requests read and policies applied, each checked
    // after every step against the model: once `wait` returns, every connection still
    // registered is one the policy in force allows (`ConnsCut`), and a request on a connection
    // it does not allow never goes on (`NoPostRevocationTraffic`).
    const hosts = [_][]const u8{ "api.anthropic.com", "github.com", "example.com", "printer.local" };
    const modes = [_][]const u8{ "open", "limited", "closed" };
    const values = [_][]const u8{ "value-one-aaaaaaaaaaaa", "value-two-bbbbbbbbbbbb" };
    var prng = std.Random.DefaultPrng.init(20261202);
    const r = prng.random();

    var policies: std.ArrayList(*Config) = .empty;
    defer {
        for (policies.items) |p| {
            p.deinit();
            testing.allocator.destroy(p);
        }
        policies.deinit(testing.allocator);
    }
    var epoch: u64 = 1;
    const makePolicy = struct {
        fn f(rr: std.Random, e: u64, list: *std.ArrayList(*Config)) !*Config {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(testing.allocator);
            try text.print(testing.allocator, "{{\"computer\":\"c1\",\"epoch\":{d},\"mode\":\"{s}\",\"roots\":\"r\",\"allow\":[", .{ e, modes[rr.uintLessThan(usize, modes.len)] });
            var first = true;
            for (hosts) |h| {
                if (rr.boolean()) {
                    try text.print(testing.allocator, "{s}\"{s}\"", .{ if (first) "" else ",", h });
                    first = false;
                }
            }
            try text.appendSlice(testing.allocator, "],\"secrets\":[");
            const n = rr.uintLessThan(usize, 3);
            for (0..n) |i| {
                try text.print(testing.allocator, "{s}{{\"name\":\"s{d}\",\"computer\":\"c1\",\"placeholder\":\"placeholder-{d}\",\"value\":\"{s}\",\"hosts\":[\"{s}\"],\"places\":[\"header:x-api-key\"]}}", .{
                    if (i == 0) "" else ",", i, i, values[rr.uintLessThan(usize, values.len)], hosts[rr.uintLessThan(usize, 2)],
                });
            }
            try text.appendSlice(testing.allocator, "]}");
            const p = try testing.allocator.create(Config);
            errdefer testing.allocator.destroy(p);
            p.* = try config.parse(testing.allocator, text.items);
            try list.append(testing.allocator, p);
            return p;
        }
    }.f;

    var reg = Registry.init(try makePolicy(r, epoch, &policies));
    var entries: [8]Entry = @splat(.{});
    var forwarded_while_disallowed: usize = 0;
    var cuts: usize = 0;
    var steps: usize = 0;
    while (steps < 4000) : (steps += 1) {
        const slot = r.uintLessThan(usize, entries.len);
        const e = &entries[slot];
        switch (r.uintLessThan(u8, 4)) {
            // A connection opens, or one ends.
            0 => if (e.registered) reg.leave(e) else {
                const ask: Ask = .{ .host = hosts[r.uintLessThan(usize, hosts.len)], .ech = r.uintLessThan(u8, 8) == 0 };
                switch (reg.enter(e, ask, NoHold{})) {
                    .refuse => reg.leave(e),
                    .pass, .read => {},
                }
            },
            // A request is read on a connection: it goes on only if `check` says so.
            1 => if (e.registered) {
                const goes = reg.check(e);
                if (goes and !Model.allowed(reg.policy, e)) forwarded_while_disallowed += 1;
                // A connection told to end ends.
                if (!goes) reg.leave(e);
            },
            // A newer policy, applied: the connections it cut leave, as their threads do.
            else => {
                epoch += 1 + r.uintLessThan(u64, 2);
                const next = try makePolicy(r, epoch, &policies);
                _ = try reg.begin(next);
                for (&entries) |*x| {
                    if (x.registered and x.cut) {
                        cuts += 1;
                        reg.leave(x);
                    }
                }
                try reg.wait(1000);
                // After the acknowledgement, every connection left is one the policy allows.
                for (&entries) |*x| {
                    if (x.registered) try testing.expect(Model.allowed(reg.policy, x));
                }
                // An older epoch is refused.
                try testing.expectError(error.NotNewer, reg.begin(next));
            },
        }
        try testing.expectEqual(@as(usize, 0), forwarded_while_disallowed);
    }
    // The history narrowed often enough to cut connections.
    try testing.expect(cuts > 0);
}

test "a narrowing shuts the sockets of the connections it cuts and waits for them to leave" {
    var open = try parsePolicy(
        \\{"computer":"c1","epoch":1,"mode":"open","roots":"r","secrets":[{"name":"k","computer":"c1","placeholder":"placeholder-k","value":"value-k-0123456789","hosts":["api.example.com"],"places":["header:x-api-key"]}]}
    );
    defer open.deinit();
    var detached = try parsePolicy(
        \\{"computer":"c1","epoch":2,"mode":"open","roots":"r","secrets":[]}
    );
    defer detached.deinit();
    var reg = Registry.init(&open);
    var e: Entry = .{};
    try testing.expect(reg.enter(&e, .{ .host = "api.example.com" }, NoHold{}).same(.read));
    try testing.expectEqual(@as(usize, 1), e.held_len);
    var pair: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    try testing.expect(reg.attach(&e, 0, pair[0]));
    try testing.expect(reg.check(&e));

    // Detaching the secret cuts the connection that holds its value.
    _ = try reg.begin(&detached);
    try testing.expect(e.cut);
    // Its socket is shut down: a write on it fails, and the peer reads the end.
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), c.read(pair[1], &b, 1));
    try testing.expect(!reg.check(&e));
    // Not acknowledged while it is still there.
    try testing.expectError(error.TimedOut, reg.wait(20));
    reg.leave(&e);
    try reg.wait(20);
    try testing.expectEqual(@as(u64, 2), reg.epoch());
}
