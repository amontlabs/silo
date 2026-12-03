//! The helper's gvproxy child and the connections it hands off (`open-limited-or-closed`,
//! `computers-linux-main-on-a-mac` rule 6):
//!
//! - **GvLease.** A helper that starts gvproxy again gives it the newer of the policy it applies
//!   and its lease file's, read from the file at that moment: a gvproxy restarted with its first
//!   arguments, or with a policy the engine has since narrowed, would reopen the computer.
//! - **GvBeliefSound.** The helper believes gvproxy applies an epoch only on a confirmation that
//!   names that epoch and comes on the socket of the gvproxy running now. A confirmation from a
//!   gvproxy that ended is dropped with its socket.
//! - **ConnsCut.** A policy applied cuts every connection it no longer allows, before the helper
//!   says it applies it; a request on a connection is decided by the policy applied when it is
//!   read, never by the one the connection opened under.
//! - **GvKill.** A narrowing whose deadline passed ends gvproxy, never the helper: the engine's
//!   kill names gvproxy by its pid and the time it started, and a pid given to another process
//!   since is never killed.

const std = @import("std");
const builtin = @import("builtin");
const lease = @import("lease.zig");
const spawn = @import("spawn.zig");

const Policy = lease.Policy;
const c = std.c;
const is_darwin = builtin.os.tag.isDarwin();

/// The policy a helper starts gvproxy with: the newer of what it applies and what its lease
/// file holds now (GvLease).
pub fn restartPolicy(applied: *const Policy, leased: *const Policy) *const Policy {
    return lease.newer(applied, leased);
}

/// What the helper believes gvproxy applies (GvBeliefSound).
pub const Belief = struct {
    /// The socket of the gvproxy running now; 0 while none runs. Each start gets a new one.
    socket: u64 = 0,
    /// The epoch gvproxy confirmed on that socket; null until it confirms one.
    epoch: ?u64 = null,

    /// A new gvproxy, on a new socket: nothing it confirmed yet.
    pub fn started(b: *Belief, socket: u64) void {
        b.socket = socket;
        b.epoch = null;
    }

    /// A confirmation of `epoch` on `socket`. Taken only from the gvproxy running now, and never
    /// one older than an epoch already confirmed.
    pub fn confirm(b: *Belief, socket: u64, epoch: u64) bool {
        if (socket == 0 or socket != b.socket) return false;
        if (b.epoch) |e| {
            if (epoch < e) return false;
        }
        b.epoch = epoch;
        return true;
    }

    /// The gvproxy of `socket` ended: whatever it confirmed goes with it.
    pub fn ended(b: *Belief, socket: u64) void {
        if (socket != b.socket) return;
        b.socket = 0;
        b.epoch = null;
    }

    /// Whether gvproxy is known to apply `epoch` or a newer one.
    pub fn applies(b: *const Belief, epoch: u64) bool {
        const e = b.epoch orelse return false;
        return e >= epoch;
    }
};

pub const Conn = struct {
    id: u64,
    host_len: u8,
    host: [lease.host_len_max]u8,

    pub fn hostName(k: *const Conn) []const u8 {
        return k.host[0..k.host_len];
    }
};

/// The connections a helper hands off for one computer, at most `cap` at once.
pub fn Conns(comptime cap: usize) type {
    return struct {
        const Self = @This();
        len: usize = 0,
        items: [cap]Conn = undefined,

        pub const OpenError = error{ TooManyConnections, BadHost, Refused };

        /// Opens a connection to `host` when `policy` allows it.
        pub fn open(s: *Self, policy: *const Policy, id: u64, host: []const u8) OpenError!void {
            if (!lease.validHost(host)) return error.BadHost;
            if (!policy.allows(host)) return error.Refused;
            if (s.len >= cap) return error.TooManyConnections;
            s.items[s.len] = .{ .id = id, .host_len = @intCast(host.len), .host = undefined };
            @memcpy(s.items[s.len].host[0..host.len], host);
            s.len += 1;
        }

        pub fn find(s: *const Self, id: u64) ?*const Conn {
            for (s.items[0..s.len]) |*k| {
                if (k.id == id) return k;
            }
            return null;
        }

        pub fn close(s: *Self, id: u64) bool {
            for (s.items[0..s.len], 0..) |k, i| {
                if (k.id != id) continue;
                s.items[i] = s.items[s.len - 1];
                s.len -= 1;
                return true;
            }
            return false;
        }

        /// Cuts every connection `policy` does not allow (ConnsCut); the ids cut go to `cut`,
        /// as many as it holds, and their count is returned.
        pub fn apply(s: *Self, policy: *const Policy, cut: []u64) usize {
            var n: usize = 0;
            var i: usize = 0;
            while (i < s.len) {
                if (policy.allows(s.items[i].hostName())) {
                    i += 1;
                    continue;
                }
                if (n < cut.len) cut[n] = s.items[i].id;
                n += 1;
                s.items[i] = s.items[s.len - 1];
                s.len -= 1;
            }
            return n;
        }

        /// Whether a request on connection `id` may go out now: the connection is open and the
        /// policy applied now allows its host.
        pub fn mayForward(s: *const Self, policy: *const Policy, id: u64) bool {
            const k = s.find(id) orelse return false;
            return policy.allows(k.hostName());
        }

        /// Every connection ends with gvproxy's TCP state.
        pub fn clear(s: *Self) void {
            s.len = 0;
        }
    };
}

/// The arguments gvproxy runs with for `policy`: `-closed` for a closed computer, `-sealed`
/// otherwise, the boundary deciding each host at the hand-off. The link is descriptor 3.
pub fn argvFor(policy: *const Policy, program: [*:0]const u8, handoff: [*:0]const u8, out: *[8:null]?[*:0]const u8) [*:null]const ?[*:0]const u8 {
    out[0] = program;
    out[1] = switch (policy.mode) {
        .closed => "-closed",
        .limited, .open => "-sealed",
    };
    out[2] = "-listen-vfkit";
    out[3] = "fd://3";
    out[4] = "-outbound-handoff";
    out[5] = handoff;
    out[6] = switch (policy.mode) {
        .closed => null,
        .limited, .open => "-dns-upstream",
    };
    out[7] = switch (policy.mode) {
        .closed => null,
        .limited, .open => "none",
    };
    return out;
}

/// gvproxy as one process: its pid and when it started. A pid alone names whatever process has
/// it now.
pub const Identity = struct {
    pid: c.pid_t,
    start_us: u64,
};

pub const IdentityError = error{ Unsupported, NoProcess };

const ProcBsdInfo = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    uid: u32,
    gid: u32,
    ruid: u32,
    rgid: u32,
    svuid: u32,
    svgid: u32,
    rfu_1: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    pjobc: u32,
    e_tdev: u32,
    e_tpgid: u32,
    nice: i32,
    start_tvsec: u64,
    start_tvusec: u64,
};
const proc_pidtbsdinfo = 3;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;

/// The identity of the process that has `pid` now.
pub fn identityOf(pid: c.pid_t) IdentityError!Identity {
    if (!is_darwin) return error.Unsupported;
    var info: ProcBsdInfo = undefined;
    const n = proc_pidinfo(pid, proc_pidtbsdinfo, 0, &info, @sizeOf(ProcBsdInfo));
    if (n != @sizeOf(ProcBsdInfo) or info.pid != @as(u32, @intCast(pid))) return error.NoProcess;
    return .{ .pid = pid, .start_us = info.start_tvsec * 1_000_000 + info.start_tvusec };
}

pub const KillError = IdentityError || error{ NotThatProcess, KillFailed };

/// The engine's kill of gvproxy on a passed narrowing deadline (GvKill): SIGKILL to `who` only
/// while its pid still names the process that started then. Never the helper.
pub fn killIfSame(who: Identity) KillError!void {
    const now = try identityOf(who.pid);
    if (now.start_us != who.start_us) return error.NotThatProcess;
    if (c.kill(who.pid, .KILL) != 0) return error.KillFailed;
}

/// The helper's gvproxy child.
pub const Supervisor = struct {
    pid: ?c.pid_t = null,
    belief: Belief = .{},
    /// The policy the running gvproxy was started with.
    policy: Policy = .{},
    /// Sockets given so far: each gvproxy gets the next.
    sockets: u64 = 0,

    pub const StartError = spawn.SpawnError || error{AlreadyRunning};

    /// Starts gvproxy with the newer of `applied` and `leased` (GvLease), keeping descriptor 3,
    /// its link. Returns the policy it runs.
    pub fn start(s: *Supervisor, applied: *const Policy, leased: *const Policy, program: [*:0]const u8, handoff: [*:0]const u8, link: c.fd_t) StartError!*const Policy {
        if (s.pid != null) return error.AlreadyRunning;
        const p = restartPolicy(applied, leased);
        var argv: [8:null]?[*:0]const u8 = undefined;
        const keep = [_]spawn.Keep{.{ .from = link, .to = 3 }};
        const pid = try spawn.spawn(.{ .path = program, .argv = argvFor(p, program, handoff, &argv), .env = &spawn.clean_env, .keep = &keep });
        s.pid = pid;
        s.policy = p.*;
        s.sockets += 1;
        s.belief.started(s.sockets);
        return &s.policy;
    }

    /// Whether gvproxy ended; when it did, it is reaped and what it confirmed is dropped. Every
    /// connection it held ends with it.
    pub fn poll(s: *Supervisor) spawn.WaitError!?spawn.Exit {
        const pid = s.pid orelse return null;
        const exit = try spawn.reap(pid) orelse return null;
        s.pid = null;
        s.belief.ended(s.belief.socket);
        return exit;
    }

    /// Ends gvproxy, the helper's own child, and reaps it.
    pub fn stop(s: *Supervisor) (spawn.WaitError || error{KillFailed})!void {
        const pid = s.pid orelse return;
        try spawn.killChild(pid);
        _ = try spawn.wait(pid);
        s.pid = null;
        s.belief.ended(s.belief.socket);
    }
};

const testing = std.testing;

fn mkPolicy(epoch: u64, mode: lease.Mode, hosts: []const []const u8) !Policy {
    var p: Policy = .{ .epoch = epoch, .mode = mode };
    for (hosts) |h| try p.hosts.add(h);
    return p;
}

test "gvproxy started again takes the lease's newer policy, never the helper's older one" {
    const applied = try mkPolicy(1, .limited, &.{ "h1", "h2" });
    const leased = try mkPolicy(2, .closed, &.{});
    const p = restartPolicy(&applied, &leased);
    try testing.expectEqual(@as(u64, 2), p.epoch);
    try testing.expect(!p.allows("h1"));
    // A lease behind the helper changes nothing.
    const behind = try mkPolicy(0, .open, &.{});
    try testing.expectEqual(@as(u64, 1), restartPolicy(&applied, &behind).epoch);
}

test "a confirmation counts only from the gvproxy running now, and goes with its socket" {
    var b: Belief = .{};
    try testing.expect(!b.confirm(0, 1));
    b.started(1);
    try testing.expect(b.confirm(1, 3));
    try testing.expect(b.applies(3));
    try testing.expect(!b.applies(4));
    try testing.expect(!b.confirm(1, 2));
    b.ended(1);
    try testing.expect(!b.applies(3));
    b.started(2);
    // The ended gvproxy's late confirmation is not this one's.
    try testing.expect(!b.confirm(1, 5));
    try testing.expect(!b.applies(1));
    // An end of an older gvproxy changes nothing of the new one.
    try testing.expect(b.confirm(2, 5));
    b.ended(1);
    try testing.expect(b.applies(5));
}

test "a narrowing cuts every connection it no longer allows, and a request is decided now" {
    var conns: Conns(4) = .{};
    const open = try mkPolicy(1, .open, &.{});
    try conns.open(&open, 1, "h1");
    try conns.open(&open, 2, "h2");
    try conns.open(&open, 3, "h2");
    try testing.expectError(error.BadHost, conns.open(&open, 9, "H2"));
    const narrowed = try mkPolicy(2, .limited, &.{"h1"});
    try testing.expect(conns.mayForward(&narrowed, 1));
    try testing.expect(!conns.mayForward(&narrowed, 2));
    var cut: [4]u64 = undefined;
    try testing.expectEqual(@as(usize, 2), conns.apply(&narrowed, &cut));
    try testing.expectEqual(@as(usize, 1), conns.len);
    try testing.expect(conns.find(2) == null and conns.find(3) == null);
    try testing.expectError(error.Refused, conns.open(&narrowed, 4, "h2"));
    const closed = try mkPolicy(3, .closed, &.{});
    try testing.expectEqual(@as(usize, 1), conns.apply(&closed, &cut));
    try testing.expectEqual(@as(usize, 0), conns.len);
}

/// A model of the connection table: the hosts of each open id.
fn modelAllows(p: *const Policy, host: u8) bool {
    var name = [1]u8{'a' + host};
    return p.allows(&name);
}

test "model: after any sequence of opens, closes and policies, no connection outlives its policy" {
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    var conns: Conns(16) = .{};
    var model: [64]?u8 = @splat(null);
    var current = try mkPolicy(0, .open, &.{});
    var next_id: u64 = 0;
    var step: usize = 0;
    while (step < 20_000) : (step += 1) {
        switch (r.uintLessThan(u8, 3)) {
            0 => {
                const host = r.uintLessThan(u8, 4);
                const name = [1]u8{'a' + host};
                const id = next_id % 64;
                if (model[id] != null) continue;
                next_id += 1;
                if (conns.open(&current, id, &name)) |_| {
                    model[id] = host;
                } else |err| switch (err) {
                    error.Refused => try testing.expect(!modelAllows(&current, host)),
                    error.TooManyConnections => try testing.expectEqual(@as(usize, 16), conns.len),
                    error.BadHost => return err,
                }
            },
            1 => {
                const id = r.uintLessThan(u64, 64);
                try testing.expectEqual(model[id] != null, conns.close(id));
                model[id] = null;
            },
            else => {
                var p: Policy = .{ .epoch = current.epoch + 1, .mode = switch (r.uintLessThan(u8, 3)) {
                    0 => .closed,
                    1 => .limited,
                    else => .open,
                } };
                var h: u8 = 0;
                while (h < 4) : (h += 1) {
                    if (r.boolean()) try p.hosts.add(&[1]u8{'a' + h});
                }
                var cut: [16]u64 = undefined;
                _ = conns.apply(&p, &cut);
                current = p;
                for (&model) |*m| {
                    if (m.*) |host| {
                        if (!modelAllows(&current, host)) m.* = null;
                    }
                }
            },
        }
        var open_count: usize = 0;
        for (model, 0..) |m, id| {
            const host = m orelse continue;
            open_count += 1;
            try testing.expect(modelAllows(&current, host));
            try testing.expect(conns.mayForward(&current, id));
        }
        try testing.expectEqual(open_count, conns.len);
    }
}

test "gvproxy's arguments follow the policy, and its kill spares a pid given to another process" {
    var argv: [8:null]?[*:0]const u8 = undefined;
    const closed = try mkPolicy(1, .closed, &.{});
    const a = argvFor(&closed, "/gv", "/h.sock", &argv);
    try testing.expectEqualStrings("-closed", std.mem.span(a[1].?));
    try testing.expect(a[6] == null);
    const limited = try mkPolicy(1, .limited, &.{"h"});
    const b = argvFor(&limited, "/gv", "/h.sock", &argv);
    try testing.expectEqualStrings("-sealed", std.mem.span(b[1].?));
    try testing.expectEqualStrings("-dns-upstream", std.mem.span(b[6].?));

    if (!is_darwin) {
        try testing.expectError(error.Unsupported, identityOf(c.getpid()));
        return;
    }
    const me = try identityOf(c.getpid());
    try testing.expectError(error.NotThatProcess, killIfSame(.{ .pid = me.pid, .start_us = me.start_us + 1 }));
    // A child, killed by its identity, and its pid then names nothing.
    const pid = try spawn.spawn(.{ .path = "/bin/sleep", .argv = &[_:null]?[*:0]const u8{ "sleep", "30" }, .env = &spawn.clean_env });
    const who = try identityOf(pid);
    try killIfSame(who);
    _ = try spawn.wait(pid);
    try testing.expectError(error.NoProcess, killIfSame(who));
}

test "the supervisor starts gvproxy with the lease's policy, and forgets its belief when it ends" {
    if (!is_darwin) return;
    var s: Supervisor = .{};
    const applied = try mkPolicy(1, .open, &.{});
    const leased = try mkPolicy(4, .closed, &.{});
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    // `/bin/sleep` stands in for gvproxy: it takes the arguments and runs until killed.
    const p = s.start(&applied, &leased, "/bin/sleep", "/h.sock", fds[0]) catch |err| switch (err) {
        // `sleep` refuses gvproxy's arguments and exits, which is enough here.
        error.Unsupported, error.SpawnFailed, error.NotFound, error.BadSpec, error.AlreadyRunning => return err,
    };
    try testing.expectEqual(@as(u64, 4), p.epoch);
    try testing.expect(s.belief.confirm(s.belief.socket, 4));
    try testing.expectError(error.AlreadyRunning, s.start(&applied, &leased, "/bin/sleep", "/h.sock", fds[0]));
    try s.stop();
    try testing.expect(!s.belief.applies(4));
    try testing.expect(s.pid == null);
}
