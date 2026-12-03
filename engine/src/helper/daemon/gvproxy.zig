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
//! - **GvKill.** A narrowing whose deadline passed ends gvproxy, never the helper. No numeric pid
//!   is ever signalled by a process that is not gvproxy's parent: the engine holds the write end
//!   of a lifeline pipe and closes it; gvproxy's guard, its parent, sees the end of the pipe and
//!   kills and reaps its own child, whose pid nothing else can take while it is unreaped.
//!   The helper's own kill of gvproxy is the same: kill, then reap, of its unreaped child.
//! - **The helper's policy follows gvproxy's.** gvproxy itself tells `closed` from the rest; the
//!   boundary decides each host by the policy the helper applies. So whenever gvproxy starts with
//!   a policy newer than the helper's (GvLease), the helper adopts it and cuts every connection
//!   it no longer allows before it takes a hand-off; and every connection ends with gvproxy.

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

/// The policy gvproxy starts with (GvLease), adopted first by the helper: when the lease's is
/// newer than the one the helper applies, the helper applies it and cuts every connection it no
/// longer allows, before gvproxy runs and before any hand-off is taken.
pub fn adoptForStart(applied: *Policy, conns: anytype, leased: *const Policy) Policy {
    const p = restartPolicy(applied, leased).*;
    if (p.epoch > applied.epoch) {
        applied.* = p;
        var cut: [0]u64 = .{};
        _ = conns.apply(applied, &cut);
    }
    return p;
}

pub const GuardError = spawn.WaitError || error{ PollFailed, KillFailed };

/// gvproxy's guard: its parent, which watches its lines (the engine's lifeline, the helper's own
/// line). It returns how gvproxy ended: by itself, or killed and reaped by the guard once a line
/// was closed or broken. `polls` bounds how many waits of `poll_ms` it makes; null when gvproxy
/// still runs after them.
pub fn guard(lines: []const c.fd_t, child: c.pid_t, polls: u32, poll_ms: i32) GuardError!?spawn.Exit {
    var fds: [2]c.pollfd = undefined;
    const n_lines = @min(lines.len, fds.len);
    for (lines[0..n_lines], 0..) |fd, k| fds[k] = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
    var i: u32 = 0;
    while (i < polls) : (i += 1) {
        if (try spawn.reap(child)) |exit| return exit;
        const n = c.poll(&fds, @intCast(n_lines), poll_ms);
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            else => return error.PollFailed,
        };
        if (n == 0) continue;
        // Readable or hung up: a line ended. Any byte on it means the same.
        try spawn.killChild(child);
        return try spawn.wait(child);
    }
    return null;
}

/// Whether gvproxy must start again for a change from mode `from` to mode `to`: it tells only
/// `-closed` from `-sealed`, so a change across the two needs new arguments.
pub fn restartsGvproxy(from: lease.Mode, to: lease.Mode) bool {
    return sealed(from) != sealed(to);
}

fn sealed(m: lease.Mode) bool {
    return switch (m) {
        .closed => false,
        .limited, .open => true,
    };
}

/// Descriptors the guard closes, from 3 up: more than a helper holds.
const guard_fds_max: c.fd_t = 4096;

/// How the helper starts gvproxy.
pub const Config = struct {
    program: [*:0]const u8,
    handoff: [*:0]const u8,
    /// The computer's link: descriptor 3 in gvproxy.
    link: c.fd_t,
    /// The read end of the engine's lifeline. With it, gvproxy runs under its guard, which ends
    /// it once the engine closes the write end: the engine's kill of gvproxy (GvKill).
    engine_line: ?c.fd_t = null,
    /// Arguments in place of gvproxy's, for a program that stands in for it in a test.
    argv: ?[*:null]const ?[*:0]const u8 = null,
};

/// The helper's gvproxy child, and the connections it hands off.
pub fn Supervisor(comptime conns_cap: usize) type {
    return struct {
        const Self = @This();
        config: Config,
        /// The helper's child: gvproxy, or its guard when the engine gave a lifeline.
        pid: ?c.pid_t = null,
        /// gvproxy's pid under a guard, as the guard reported it: for the helper's log only.
        gv_pid: ?c.pid_t = null,
        /// The write end of the helper's own line to the guard: closing it ends gvproxy.
        helper_line: ?c.fd_t = null,
        belief: Belief = .{},
        /// The policy the running gvproxy was started with.
        policy: Policy = .{},
        /// Sockets given so far: each gvproxy gets the next.
        sockets: u64 = 0,
        conns: Conns(conns_cap) = .{},

        pub const StartError = spawn.SpawnError || error{ AlreadyRunning, ForkFailed };

        pub fn init(config: Config) Self {
            return .{ .config = config };
        }

        /// Starts gvproxy with the newer of `applied` and `leased`, which the helper adopts
        /// first (`adoptForStart`). Returns the policy it runs.
        pub fn start(s: *Self, applied: *Policy, leased: *const Policy) StartError!*const Policy {
            if (s.pid != null) return error.AlreadyRunning;
            const p = adoptForStart(applied, &s.conns, leased);
            var argv: [8:null]?[*:0]const u8 = @splat(null);
            const keep = [_]spawn.Keep{.{ .from = s.config.link, .to = 3 }};
            const spec: spawn.Spec = .{
                .path = s.config.program,
                .argv = s.config.argv orelse argvFor(&p, s.config.program, s.config.handoff, &argv),
                .env = &spawn.clean_env,
                .keep = &keep,
            };
            if (s.config.engine_line) |line| {
                try s.startGuarded(spec, line);
            } else {
                s.pid = try spawn.spawn(spec);
            }
            s.policy = p;
            s.sockets += 1;
            s.belief.started(s.sockets);
            return &s.policy;
        }

        /// Forks gvproxy's guard. The child does only what is safe after a fork: it spawns
        /// gvproxy, writes its pid, watches the two lines, and exits with gvproxy's end.
        fn startGuarded(s: *Self, spec: spawn.Spec, engine_line: c.fd_t) StartError!void {
            var hl: [2]c.fd_t = undefined;
            if (c.pipe(&hl) != 0) return error.SpawnFailed;
            var rp: [2]c.fd_t = undefined;
            if (c.pipe(&rp) != 0) {
                _ = c.close(hl[0]);
                _ = c.close(hl[1]);
                return error.SpawnFailed;
            }
            const pid = c.fork();
            if (pid < 0) {
                for ([_]c.fd_t{ hl[0], hl[1], rp[0], rp[1] }) |fd| _ = c.close(fd);
                return error.ForkFailed;
            }
            if (pid == 0) guardChild(spec, engine_line, hl, rp);
            _ = c.close(hl[0]);
            _ = c.close(rp[1]);
            defer _ = c.close(rp[0]);
            var buf: [4]u8 = undefined;
            var got: usize = 0;
            while (got < buf.len) {
                const n = c.read(rp[0], buf[got..].ptr, buf.len - got);
                if (n <= 0) break;
                got += @intCast(n);
            }
            if (got != buf.len) {
                // The guard could not start gvproxy: it has exited, and is reaped here.
                _ = c.close(hl[1]);
                _ = spawn.wait(pid) catch |err| switch (err) {
                    error.WaitFailed => return error.SpawnFailed,
                };
                return error.SpawnFailed;
            }
            s.pid = pid;
            s.gv_pid = std.mem.readInt(i32, &buf, .little);
            s.helper_line = hl[1];
        }

        fn guardChild(spec: spawn.Spec, engine_line: c.fd_t, hl: [2]c.fd_t, rp: [2]c.fd_t) noreturn {
            // The guard keeps only its lines, its report and gvproxy's link: a copy of anything
            // else the helper holds (its lock, the engine's socket, a write end of a line) would
            // outlive the helper in it.
            const link = spec.keep[0].from;
            var fd: c.fd_t = 3;
            while (fd < guard_fds_max) : (fd += 1) {
                if (fd == engine_line or fd == hl[0] or fd == rp[1] or fd == link) continue;
                _ = c.close(fd);
            }
            const gv = spawn.spawn(spec) catch c._exit(126);
            _ = c.close(link);
            var buf: [4]u8 = undefined;
            std.mem.writeInt(i32, &buf, gv, .little);
            _ = c.write(rp[1], &buf, buf.len);
            _ = c.close(rp[1]);
            const exit = guard(&.{ engine_line, hl[0] }, gv, std.math.maxInt(u32), 1000) catch c._exit(125);
            const e = exit orelse c._exit(124);
            c._exit(switch (e) {
                .code => |code| code,
                .signal => |sig| @intCast(@as(u32, 128) + @min(sig, 127)),
            });
        }

        fn ended(s: *Self) void {
            s.pid = null;
            s.gv_pid = null;
            if (s.helper_line) |fd| _ = c.close(fd);
            s.helper_line = null;
            s.belief.ended(s.belief.socket);
            s.conns.clear();
        }

        /// Whether gvproxy ended; when it did, it is reaped, what it confirmed is dropped and
        /// every connection it held ends with it.
        pub fn poll(s: *Self) spawn.WaitError!?spawn.Exit {
            const pid = s.pid orelse return null;
            const exit = try spawn.reap(pid) orelse return null;
            s.ended();
            return exit;
        }

        /// Ends gvproxy and reaps the helper's child. Under a guard, the helper closes its line
        /// and the guard kills and reaps gvproxy; without one, SIGKILL goes to the helper's own
        /// unreaped child, then the reap, in one step. No pid ever names another process when it
        /// is signalled.
        pub fn killNow(s: *Self) (spawn.WaitError || error{KillFailed})!?spawn.Exit {
            const pid = s.pid orelse return null;
            // Reaped already by itself: nothing to signal.
            if (try spawn.reap(pid)) |exit| {
                s.ended();
                return exit;
            }
            if (s.helper_line) |fd| {
                _ = c.close(fd);
                s.helper_line = null;
            } else {
                try spawn.killChild(pid);
            }
            const exit = try spawn.wait(pid);
            s.ended();
            return exit;
        }

        pub const Applied = enum { unchanged, applied, restarted };

        /// Applies a policy the engine sent, as one step: the helper's policy when it is newer,
        /// every connection it no longer allows cut, and gvproxy started again when the policy
        /// crosses `closed` and the rest, which gvproxy's arguments decide.
        pub fn applyPolicy(s: *Self, applied: *Policy, p: *const Policy) (StartError || spawn.WaitError || error{KillFailed})!Applied {
            if (p.epoch <= applied.epoch) return .unchanged;
            applied.* = p.*;
            var cut: [0]u64 = .{};
            _ = s.conns.apply(applied, &cut);
            if (s.pid != null and restartsGvproxy(s.policy.mode, p.mode)) {
                _ = try s.killNow();
                _ = try s.start(applied, p);
                return .restarted;
            }
            if (s.pid != null) s.policy = p.*;
            return .applied;
        }
    };
}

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
    var argv: [8:null]?[*:0]const u8 = @splat(null);
    const closed = try mkPolicy(1, .closed, &.{});
    const a = argvFor(&closed, "/gv", "/h.sock", &argv);
    try testing.expectEqualStrings("-closed", std.mem.span(a[1].?));
    try testing.expect(a[6] == null);
    const limited = try mkPolicy(1, .limited, &.{"h"});
    const b = argvFor(&limited, "/gv", "/h.sock", &argv);
    try testing.expectEqualStrings("-sealed", std.mem.span(b[1].?));
    try testing.expectEqualStrings("-dns-upstream", std.mem.span(b[6].?));
}

test "a restart of gvproxy brings the helper's policy and connections up to the lease first" {
    var applied = try mkPolicy(1, .open, &.{});
    var conns: Conns(4) = .{};
    try conns.open(&applied, 1, "h1");
    try conns.open(&applied, 2, "h2");
    const leased = try mkPolicy(3, .limited, &.{"h1"});
    const p = adoptForStart(&applied, &conns, &leased);
    try testing.expectEqual(@as(u64, 3), p.epoch);
    try testing.expectEqual(@as(u64, 3), applied.epoch);
    try testing.expect(conns.find(2) == null);
    try testing.expect(conns.mayForward(&applied, 1));
    // A lease behind the helper changes nothing.
    const behind = try mkPolicy(2, .open, &.{});
    try testing.expectEqual(@as(u64, 3), adoptForStart(&applied, &conns, &behind).epoch);
    try testing.expect(!applied.allows("h2"));
}

const sleep_argv = [_:null]?[*:0]const u8{ "sleep", "30" };

fn processGone(pid: c.pid_t) bool {
    return c.kill(pid, @fromBackingInt(@intCast(0))) != 0;
}

test "the supervisor kills and reaps its own child in one step, and forgets its belief and connections" {
    if (!is_darwin) return;
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = fds[0], .argv = &sleep_argv });
    var applied = try mkPolicy(1, .open, &.{});
    try s.conns.open(&applied, 1, "h1");
    const leased = try mkPolicy(4, .limited, &.{"h1"});
    const p = try s.start(&applied, &leased);
    try testing.expectEqual(@as(u64, 4), p.epoch);
    try testing.expectEqual(@as(u64, 4), applied.epoch);
    try testing.expect(s.belief.confirm(s.belief.socket, 4));
    try testing.expectError(error.AlreadyRunning, s.start(&applied, &leased));
    try testing.expectEqual(spawn.Exit{ .signal = 9 }, (try s.killNow()).?);
    try testing.expect(!s.belief.applies(4));
    try testing.expect(s.pid == null);
    try testing.expectEqual(@as(usize, 0), s.conns.len);
    try testing.expectEqual(@as(?spawn.Exit, null), try s.killNow());
}

test "closing the engine's lifeline ends gvproxy through its guard, a process of its own, and only gvproxy" {
    if (!is_darwin) return;
    var link: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&link));
    defer _ = c.close(link[0]);
    defer _ = c.close(link[1]);
    var engine_line: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&engine_line));
    defer _ = c.close(engine_line[0]);
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link[0], .engine_line = engine_line[0], .argv = &sleep_argv });
    var applied = try mkPolicy(1, .open, &.{});
    const leased = try mkPolicy(1, .open, &.{});
    _ = try s.start(&applied, &leased);
    const guard_pid = s.pid.?;
    const gv = s.gv_pid.?;
    try testing.expect(gv != guard_pid);
    try testing.expect(!processGone(gv));
    try testing.expectEqual(@as(?spawn.Exit, null), try s.poll());
    // The engine closes its end: the guard kills and reaps gvproxy, then ends with its end.
    _ = c.close(engine_line[1]);
    var tries: usize = 0;
    const exit = while (tries < 400) : (tries += 1) {
        if (try s.poll()) |e| break e;
        @import("io").sys.sleepMs(5);
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(spawn.Exit{ .code = 128 + 9 }, exit);
    try testing.expect(processGone(gv));
    try testing.expect(s.pid == null and s.helper_line == null);
}

test "the helper's own kill of a guarded gvproxy closes its line, and signals no pid" {
    if (!is_darwin) return;
    var link: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&link));
    defer _ = c.close(link[0]);
    defer _ = c.close(link[1]);
    var engine_line: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&engine_line));
    defer _ = c.close(engine_line[0]);
    defer _ = c.close(engine_line[1]);
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link[0], .engine_line = engine_line[0], .argv = &sleep_argv });
    var applied = try mkPolicy(1, .open, &.{});
    const leased = try mkPolicy(1, .open, &.{});
    _ = try s.start(&applied, &leased);
    const gv = s.gv_pid.?;
    try testing.expectEqual(spawn.Exit{ .code = 128 + 9 }, (try s.killNow()).?);
    try testing.expect(processGone(gv));
    // A guard whose gvproxy cannot start says so.
    var bad: Supervisor(4) = .init(.{ .program = "/nonexistent/gvproxy", .handoff = "/h.sock", .link = link[0], .engine_line = engine_line[0], .argv = &sleep_argv });
    try testing.expectError(error.SpawnFailed, bad.start(&applied, &leased));
    try testing.expect(bad.pid == null);
}

test "a policy across closed and the rest starts gvproxy again, and traffic goes once it is open" {
    if (!is_darwin) return;
    var link: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&link));
    defer _ = c.close(link[0]);
    defer _ = c.close(link[1]);
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link[0], .argv = &sleep_argv });
    var applied = try mkPolicy(1, .closed, &.{});
    _ = try s.start(&applied, &applied);
    try testing.expectError(error.Refused, s.conns.open(&applied, 1, "h1"));
    const socket = s.belief.socket;
    // closed to open: gvproxy runs `-sealed` now, on a new socket.
    const open = try mkPolicy(2, .open, &.{});
    try testing.expectEqual(Supervisor(4).Applied.restarted, try s.applyPolicy(&applied, &open));
    try testing.expect(s.belief.socket != socket);
    try testing.expect(s.pid != null);
    try testing.expectEqual(lease.Mode.open, s.policy.mode);
    try s.conns.open(&applied, 1, "h1");
    // open to limited: the same gvproxy, connections cut by the boundary.
    const limited = try mkPolicy(3, .limited, &.{"h2"});
    const kept = s.belief.socket;
    try testing.expectEqual(Supervisor(4).Applied.applied, try s.applyPolicy(&applied, &limited));
    try testing.expectEqual(kept, s.belief.socket);
    try testing.expect(s.conns.find(1) == null);
    try testing.expectEqual(Supervisor(4).Applied.unchanged, try s.applyPolicy(&applied, &open));
    // limited to closed: started again, `-closed`.
    const closed = try mkPolicy(4, .closed, &.{});
    try testing.expectEqual(Supervisor(4).Applied.restarted, try s.applyPolicy(&applied, &closed));
    _ = try s.killNow();
    try testing.expect(restartsGvproxy(.closed, .limited));
    try testing.expect(!restartsGvproxy(.limited, .open));
}
