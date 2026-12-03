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

/// What one gvproxy may hold on the Mac (`vm/gvproxy/README.md`, "What one computer holds on the
/// Mac"). Every computer on a Mac shares its ephemeral ports and socket memory, so each bound is
/// one computer's share of a budget per Mac: the defaults are a single computer's.
pub const Budget = struct {
    /// UDP flows holding a host socket and an ephemeral port (`-max-udp-flows`).
    max_udp_flows: u32 = single.max_udp_flows,
    /// Pings waiting for a reply (`-max-pings`).
    max_pings: u32 = single.max_pings,
    /// DNS queries waiting on the upstream (`-max-dns-lookups`).
    max_dns_lookups: u32 = single.max_dns_lookups,
    /// TCP connections relayed or handed off (`-max-tcp-relays`).
    max_tcp_relays: u32 = single.max_tcp_relays,
    /// Hand-off connections with 8 MiB socket buffers (`-handoff-large-buffers`).
    handoff_large_buffers: u32 = single.handoff_large_buffers,

    const single = struct {
        const max_udp_flows = 1024;
        const max_pings = 64;
        const max_dns_lookups = 128;
        const max_tcp_relays = 1024;
        const handoff_large_buffers = 4;
    };

    /// One computer's share when `n` computers run on the Mac: each bound of the single
    /// computer's budget divided by `n`, never below 1. `n` of 0 counts as 1.
    ///
    /// 1 is the smallest share gvproxy can be given: for every one of these flags it reads 0 as
    /// "keep the default" (patch 0018's `if m.n > 0`, and 0019's `setMax`, which keeps
    /// `DefaultHandoffLargeBuffers` for 0), so a share of 0 would hand a computer the whole
    /// single-computer budget. Past 4 computers, the shares of `-handoff-large-buffers` add up
    /// to more than 4: each computer keeps one connection with 8 MiB buffers.
    pub fn forComputers(n: u32) Budget {
        const d = @max(n, 1);
        return .{
            .max_udp_flows = share(single.max_udp_flows, d),
            .max_pings = share(single.max_pings, d),
            .max_dns_lookups = share(single.max_dns_lookups, d),
            .max_tcp_relays = share(single.max_tcp_relays, d),
            .handoff_large_buffers = share(single.handoff_large_buffers, d),
        };
    }

    fn share(total: u32, n: u32) u32 {
        return @max(total / n, 1);
    }
};

/// The MTU of the computer's link: 65,520, at which a computer needs no IPv4 fragment
/// (`-sealed` drops them).
pub const mtu = "65520";
/// How long a TCP connection the stack closed first stays in TIME_WAIT: gVisor's 60 s would hold
/// a computer's relays long after their connections ended.
pub const tcp_time_wait = "1s";

/// The longest argument list `argvFor` writes, without its closing null.
pub const argv_max = 32;
pub const Argv = [argv_max:null]?[*:0]const u8;

/// The bounds' decimal text, which the argument list points into: it lives as long as the list.
pub const BudgetText = struct {
    udp: [10:0]u8 = @splat(0),
    pings: [10:0]u8 = @splat(0),
    dns: [10:0]u8 = @splat(0),
    tcp: [10:0]u8 = @splat(0),
    large: [10:0]u8 = @splat(0),
};

pub const ArgvError = error{
    /// `-sealed` without `-dns-upstream`: gvproxy refuses to start (patch 0015).
    DnsUpstreamMissing,
};

/// `v` in decimal: a u32 has at most 10 digits, which the buffer always holds.
fn decimal(buf: *[10:0]u8, v: u32) [*:0]const u8 {
    var digits: [10]u8 = undefined;
    var n: usize = 0;
    var rest = v;
    while (true) {
        digits[n] = '0' + @as(u8, @intCast(rest % 10));
        n += 1;
        rest /= 10;
        if (rest == 0) break;
    }
    for (0..n) |i| buf[i] = digits[n - 1 - i];
    buf[n] = 0;
    return buf[0..n :0].ptr;
}

/// The arguments gvproxy runs with for `policy`: `-closed` for a closed computer, `-sealed`
/// otherwise, the boundary deciding each host at the hand-off. The link is descriptor 3. A sealed
/// gvproxy asks names of `config.dns_upstream` (`-closed` implies `none`, so it gets none), takes
/// no SSH forward (`-ssh-port -1`), and holds at most `config.budget`.
pub fn argvFor(policy: *const Policy, config: *const Config, text: *BudgetText, out: *Argv) ArgvError![*:null]const ?[*:0]const u8 {
    out.* = @splat(null);
    var n: usize = 0;
    const push = struct {
        fn f(o: *Argv, i: *usize, a: [*:0]const u8) void {
            o[i.*] = a;
            i.* += 1;
        }
    }.f;
    push(out, &n, config.program);
    switch (policy.mode) {
        .closed => push(out, &n, "-closed"),
        .limited, .open => {
            const dns = config.dns_upstream orelse return error.DnsUpstreamMissing;
            push(out, &n, "-sealed");
            push(out, &n, "-dns-upstream");
            push(out, &n, dns);
        },
    }
    push(out, &n, "-listen-vfkit");
    push(out, &n, "fd://3");
    push(out, &n, "-outbound-handoff");
    push(out, &n, config.handoff);
    push(out, &n, "-mtu");
    push(out, &n, mtu);
    push(out, &n, "-ssh-port");
    push(out, &n, "-1");
    push(out, &n, "-tcp-time-wait");
    push(out, &n, tcp_time_wait);
    if (config.log_file) |f| {
        push(out, &n, "-log-file");
        push(out, &n, f);
    }
    const b = config.budget;
    push(out, &n, "-max-udp-flows");
    push(out, &n, decimal(&text.udp, b.max_udp_flows));
    push(out, &n, "-max-pings");
    push(out, &n, decimal(&text.pings, b.max_pings));
    push(out, &n, "-max-dns-lookups");
    push(out, &n, decimal(&text.dns, b.max_dns_lookups));
    push(out, &n, "-max-tcp-relays");
    push(out, &n, decimal(&text.tcp, b.max_tcp_relays));
    push(out, &n, "-handoff-large-buffers");
    push(out, &n, decimal(&text.large, b.handoff_large_buffers));
    std.debug.assert(n <= argv_max);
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
            else => {
                // A guard that cannot watch its lines ends gvproxy rather than leave it running
                // unguarded.
                try spawn.killChild(child);
                _ = try spawn.wait(child);
                return error.PollFailed;
            },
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

/// gvproxy's guard: a program of its own (the helper's, run with `flag`), started with
/// `posix_spawn` like any child, so that it holds no descriptor the helper did not give it.
pub const EngineGuard = struct {
    /// The read end of the engine's lifeline.
    engine_line: c.fd_t,
    program: [*:0]const u8,
    /// The argument that makes `program` run the guard (`--gvproxy-guard`), if it needs one.
    flag: ?[*:0]const u8 = null,
};

/// The guard's descriptors: gvproxy's link, the engine's lifeline, the helper's line, and the
/// report of gvproxy's start.
pub const guard_link: c.fd_t = 3;
pub const guard_engine_line: c.fd_t = 4;
pub const guard_helper_line: c.fd_t = 5;
pub const guard_report: c.fd_t = 6;
/// gvproxy's arguments a guard passes on, at most: the longest list `argvFor` writes after the
/// program, with room to spare.
pub const guard_argv_max = 40;

comptime {
    std.debug.assert(argv_max - 1 <= guard_argv_max);
}

/// How gvproxy's start went, as the guard reports it: a tag (0 started, 1 not found, 2 failed)
/// and gvproxy's pid, 5 bytes.
const Report = enum(u8) { started = 0, not_found = 1, failed = 2 };

fn writeReport(fd: c.fd_t, tag: Report, pid: c.pid_t) bool {
    var buf: [5]u8 = undefined;
    buf[0] = @backingInt(tag);
    std.mem.writeInt(i32, buf[1..5], pid, .little);
    var done: usize = 0;
    while (done < buf.len) {
        const n = c.write(fd, buf[done..].ptr, buf.len - done);
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            else => return false,
        };
        if (n == 0) return false;
        done += @intCast(n);
    }
    return true;
}

/// Reads the guard's report: its 5 bytes, or fewer when the guard ended first.
fn readReport(fd: c.fd_t, buf: *[5]u8) usize {
    var got: usize = 0;
    while (got < buf.len) {
        const n = c.read(fd, buf[got..].ptr, buf.len - got);
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            else => break,
        };
        if (n == 0) break;
        got += @intCast(n);
    }
    return got;
}

/// The guard program's whole work, from its arguments after any flag: gvproxy's path, then its
/// arguments. It starts gvproxy on its link, reports how that went, watches the two lines, and
/// exits with gvproxy's end (128 + the signal when it was killed).
pub fn runGuardArgs(args: []const [:0]const u8) noreturn {
    // A helper that died closes the report's read end and the helper's line: the report's
    // write fails, and the guard goes on to its lines, sees the helper's ended, and ends
    // gvproxy. It must not die of SIGPIPE on the way. gvproxy gets SIGPIPE's default back from
    // `spawn`.
    spawn.ignoreSigpipe();
    if (args.len < 2 or args.len - 1 > guard_argv_max) c._exit(2);
    var argv: [guard_argv_max:null]?[*:0]const u8 = @splat(null);
    for (args[1..], 0..) |a, i| argv[i] = a.ptr;
    const keep = [_]spawn.Keep{.{ .from = guard_link, .to = guard_link }};
    const gv = spawn.spawn(.{ .path = args[0].ptr, .argv = &argv, .env = &spawn.clean_env, .keep = &keep }) catch |err| {
        const tag: Report = switch (err) {
            error.NotFound => .not_found,
            error.Unsupported, error.SpawnFailed, error.BadSpec => .failed,
        };
        _ = writeReport(guard_report, tag, 0);
        c._exit(126);
    };
    _ = c.close(guard_link);
    // A report that cannot be written changes nothing: the helper's line says the rest.
    _ = writeReport(guard_report, .started, gv);
    _ = c.close(guard_report);
    const exit = guard(&.{ guard_engine_line, guard_helper_line }, gv, std.math.maxInt(u32), 1000) catch c._exit(125);
    const e = exit orelse c._exit(124);
    c._exit(switch (e) {
        .code => |code| code,
        .signal => |sig| @intCast(@as(u32, 128) + @min(sig, 127)),
    });
}

/// How the helper starts gvproxy.
pub const Config = struct {
    program: [*:0]const u8,
    handoff: [*:0]const u8,
    /// The computer's link: descriptor 3 in gvproxy.
    link: c.fd_t,
    /// With it, gvproxy runs under its guard, which ends it once the engine closes its lifeline:
    /// the engine's kill of gvproxy (GvKill).
    guard: ?EngineGuard = null,
    /// Arguments in place of gvproxy's, for a program that stands in for it in a test.
    argv: ?[*:null]const ?[*:0]const u8 = null,
    /// The resolver a sealed gvproxy asks (`ip:port`, or `none`): required for `limited` and
    /// `open`, since gvproxy refuses `-sealed` without it; `-closed` implies `none`.
    dns_upstream: ?[*:0]const u8 = null,
    /// Where gvproxy writes its log, if anywhere.
    log_file: ?[*:0]const u8 = null,
    /// This computer's share of the Mac's budget (`Budget.forComputers`).
    budget: Budget = .{},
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

        pub const StartError = spawn.SpawnError || ArgvError || error{AlreadyRunning};

        pub fn init(config: Config) Self {
            return .{ .config = config };
        }

        /// Starts gvproxy with the newer of `applied` and `leased`, which the helper adopts
        /// first (`adoptForStart`). Returns the policy it runs.
        pub fn start(s: *Self, applied: *Policy, leased: *const Policy) StartError!*const Policy {
            if (s.pid != null) return error.AlreadyRunning;
            const p = adoptForStart(applied, &s.conns, leased);
            var argv: Argv = @splat(null);
            var text: BudgetText = .{};
            const keep = [_]spawn.Keep{.{ .from = s.config.link, .to = 3 }};
            const spec: spawn.Spec = .{
                .path = s.config.program,
                .argv = s.config.argv orelse try argvFor(&p, &s.config, &text, &argv),
                .env = &spawn.clean_env,
                .keep = &keep,
            };
            if (s.config.guard) |g| {
                try s.startGuarded(spec, g);
            } else {
                s.pid = try spawn.spawn(spec);
            }
            s.policy = p;
            s.sockets += 1;
            s.belief.started(s.sockets);
            return &s.policy;
        }

        /// Starts gvproxy's guard, which starts gvproxy: the link at 3, the engine's lifeline at
        /// 4, the helper's own line at 5, the report at 6.
        fn startGuarded(s: *Self, spec: spawn.Spec, g: EngineGuard) StartError!void {
            var hl: [2]c.fd_t = undefined;
            if (c.pipe(&hl) != 0) return error.SpawnFailed;
            var rp: [2]c.fd_t = undefined;
            if (c.pipe(&rp) != 0) {
                _ = c.close(hl[0]);
                _ = c.close(hl[1]);
                return error.SpawnFailed;
            }
            defer _ = c.close(rp[0]);
            defer _ = c.close(hl[0]);
            var argv: [guard_argv_max + 4:null]?[*:0]const u8 = @splat(null);
            var n: usize = 0;
            argv[n] = g.program;
            n += 1;
            if (g.flag) |f| {
                argv[n] = f;
                n += 1;
            }
            argv[n] = spec.path;
            n += 1;
            var i: usize = 0;
            while (spec.argv[i]) |a| : (i += 1) {
                if (i >= guard_argv_max) {
                    _ = c.close(rp[1]);
                    _ = c.close(hl[1]);
                    return error.BadSpec;
                }
                argv[n] = a;
                n += 1;
            }
            const keep = [_]spawn.Keep{
                .{ .from = spec.keep[0].from, .to = guard_link },
                .{ .from = g.engine_line, .to = guard_engine_line },
                .{ .from = hl[0], .to = guard_helper_line },
                .{ .from = rp[1], .to = guard_report },
            };
            const pid = spawn.spawn(.{ .path = g.program, .argv = &argv, .env = &spawn.clean_env, .keep = &keep }) catch |err| {
                _ = c.close(rp[1]);
                _ = c.close(hl[1]);
                return err;
            };
            _ = c.close(rp[1]);
            var buf: [5]u8 = undefined;
            const got = readReport(rp[0], &buf);
            const tag: ?Report = if (got == buf.len) std.enums.fromInt(Report, buf[0]) else null;
            const started = if (tag) |t| switch (t) {
                .started => true,
                .not_found, .failed => false,
            } else false;
            if (!started) {
                // The guard could not start gvproxy, and has exited or will: it is reaped here.
                _ = c.close(hl[1]);
                _ = spawn.wait(pid) catch |err| switch (err) {
                    error.WaitFailed => return error.SpawnFailed,
                };
                const t = tag orelse return error.SpawnFailed;
                return switch (t) {
                    .not_found => error.NotFound,
                    .started, .failed => error.SpawnFailed,
                };
            }
            s.pid = pid;
            s.gv_pid = std.mem.readInt(i32, buf[1..5], .little);
            s.helper_line = hl[1];
        }

        /// Gives the guard of the next gvproxy started the read end of a fresh lifeline, in place
        /// of one that ended: a line the engine closed (`GvKill`), or one an engine that stopped
        /// left at its end, would end every gvproxy started on it at once. The caller keeps both
        /// read ends and closes them; the guard of a gvproxy that runs keeps the one it was given.
        pub fn setEngineLine(s: *Self, fd: c.fd_t) error{NoGuard}!void {
            const g = if (s.config.guard) |*g| g else return error.NoGuard;
            g.engine_line = fd;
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

fn argList(a: [*:null]const ?[*:0]const u8, out: *[argv_max][]const u8) []const []const u8 {
    var n: usize = 0;
    while (a[n]) |x| : (n += 1) out[n] = std.mem.span(x);
    return out[0..n];
}

fn flagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |x, i| {
        if (std.mem.eql(u8, x, flag)) return if (i + 1 < args.len) args[i + 1] else "";
    }
    return null;
}

test "gvproxy's arguments follow the policy, with every flag and this computer's budget" {
    var argv: Argv = undefined;
    var text: BudgetText = .{};
    var list: [argv_max][]const u8 = undefined;
    const closed = try mkPolicy(1, .closed, &.{});
    var config: Config = .{ .program = "/gv", .handoff = "/h.sock", .link = 3, .budget = .forComputers(4) };
    // Closed: no resolver needed, and none passed even when one is configured.
    const a = argList(try argvFor(&closed, &config, &text, &argv), &list);
    try testing.expectEqualStrings("/gv", a[0]);
    try testing.expectEqualStrings("-closed", a[1]);
    try testing.expect(flagValue(a, "-sealed") == null);
    try testing.expect(flagValue(a, "-dns-upstream") == null);
    try testing.expect(flagValue(a, "-log-file") == null);
    try testing.expectEqualStrings("fd://3", flagValue(a, "-listen-vfkit").?);
    try testing.expectEqualStrings("/h.sock", flagValue(a, "-outbound-handoff").?);
    try testing.expectEqualStrings("65520", flagValue(a, "-mtu").?);
    try testing.expectEqualStrings("-1", flagValue(a, "-ssh-port").?);
    try testing.expectEqualStrings("1s", flagValue(a, "-tcp-time-wait").?);
    try testing.expectEqualStrings("256", flagValue(a, "-max-udp-flows").?);
    try testing.expectEqualStrings("16", flagValue(a, "-max-pings").?);
    try testing.expectEqualStrings("32", flagValue(a, "-max-dns-lookups").?);
    try testing.expectEqualStrings("256", flagValue(a, "-max-tcp-relays").?);
    try testing.expectEqualStrings("1", flagValue(a, "-handoff-large-buffers").?);
    // Sealed refuses to start without a resolver: the helper refuses first.
    const limited = try mkPolicy(1, .limited, &.{"h"});
    try testing.expectError(error.DnsUpstreamMissing, argvFor(&limited, &config, &text, &argv));
    const open = try mkPolicy(1, .open, &.{});
    try testing.expectError(error.DnsUpstreamMissing, argvFor(&open, &config, &text, &argv));
    config.dns_upstream = "10.0.0.1:53";
    config.log_file = "/logs/gv.log";
    const b = argList(try argvFor(&limited, &config, &text, &argv), &list);
    try testing.expectEqualStrings("-sealed", b[1]);
    try testing.expect(flagValue(b, "-closed") == null);
    try testing.expectEqualStrings("10.0.0.1:53", flagValue(b, "-dns-upstream").?);
    try testing.expectEqualStrings("/logs/gv.log", flagValue(b, "-log-file").?);
    try testing.expectEqual(@as(usize, 26), b.len);
    try testing.expect(b.len - 1 <= guard_argv_max);
    // After the mode, every flag is followed by its value.
    try testing.expectEqual(@as(usize, 0), (b.len - 2) % 2);
    var i: usize = 2;
    while (i < b.len) : (i += 2) try testing.expect(b[i][0] == '-' and b[i].len > 1 and b[i][1] != '1');
}

test "a budget is the single computer's, divided among the computers, never below 1" {
    const one = Budget.forComputers(1);
    try testing.expectEqual(Budget{}, one);
    try testing.expectEqual(Budget{ .max_udp_flows = 1024, .max_pings = 64, .max_dns_lookups = 128, .max_tcp_relays = 1024, .handoff_large_buffers = 4 }, one);
    try testing.expectEqual(Budget.forComputers(1), Budget.forComputers(0));
    const three = Budget.forComputers(3);
    try testing.expectEqual(@as(u32, 341), three.max_udp_flows);
    try testing.expectEqual(@as(u32, 21), three.max_pings);
    try testing.expectEqual(@as(u32, 42), three.max_dns_lookups);
    try testing.expectEqual(@as(u32, 1), three.handoff_large_buffers);
    var text: BudgetText = .{};
    try testing.expectEqualStrings("4294967295", std.mem.span(decimal(&text.udp, std.math.maxInt(u32))));
    try testing.expectEqualStrings("0", std.mem.span(decimal(&text.udp, 0)));
    const many = Budget.forComputers(std.math.maxInt(u32));
    try testing.expectEqual(Budget{ .max_udp_flows = 1, .max_pings = 1, .max_dns_lookups = 1, .max_tcp_relays = 1, .handoff_large_buffers = 1 }, many);
    // The shares of n computers never exceed the single budget, and never reach 0.
    var n: u32 = 1;
    while (n < 2000) : (n += 1) {
        const s = Budget.forComputers(n);
        inline for (@typeInfo(Budget).@"struct".field_names) |name| {
            const v = @field(s, name);
            try testing.expect(v >= 1);
            try testing.expect(@as(u64, v) * n <= @max(@as(u64, @field(one, name)), n));
        }
    }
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

/// The `gvguard` program the build makes: gvproxy's guard on its own.
fn guardProgram() [*:0]const u8 {
    const path = @import("gvguard").path;
    const z = struct {
        var buf: [1024:0]u8 = @splat(0);
    };
    @memcpy(z.buf[0..path.len], path);
    return &z.buf;
}

const Pipe = struct {
    fds: [2]c.fd_t,

    fn make() !Pipe {
        var p: Pipe = .{ .fds = undefined };
        if (c.pipe(&p.fds) != 0) return error.PipeFailed;
        return p;
    }

    fn closeRead(p: *Pipe) void {
        if (p.fds[0] >= 0) _ = c.close(p.fds[0]);
        p.fds[0] = -1;
    }

    fn closeWrite(p: *Pipe) void {
        if (p.fds[1] >= 0) _ = c.close(p.fds[1]);
        p.fds[1] = -1;
    }

    fn close(p: *Pipe) void {
        p.closeRead();
        p.closeWrite();
    }
};

fn waitEnd(s: *Supervisor(4)) !spawn.Exit {
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        if (try s.poll()) |e| return e;
        @import("io").sys.sleepMs(5);
    }
    return error.TestUnexpectedResult;
}

test "closing the engine's lifeline ends gvproxy through its guard, a process of its own, and only gvproxy" {
    if (!is_darwin) return;
    var link = try Pipe.make();
    defer link.close();
    var engine_line = try Pipe.make();
    defer engine_line.close();
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link.fds[0], .guard = .{ .engine_line = engine_line.fds[0], .program = guardProgram() }, .argv = &sleep_argv });
    var applied = try mkPolicy(1, .open, &.{});
    const leased = try mkPolicy(1, .open, &.{});
    _ = try s.start(&applied, &leased);
    const gv = s.gv_pid.?;
    try testing.expect(gv != s.pid.?);
    try testing.expect(!processGone(gv));
    try testing.expectEqual(@as(?spawn.Exit, null), try s.poll());
    // The engine closes its end: the guard kills and reaps gvproxy, then ends with its end.
    engine_line.closeWrite();
    try testing.expectEqual(spawn.Exit{ .code = 128 + 9 }, try waitEnd(&s));
    try testing.expect(processGone(gv));
    try testing.expect(s.pid == null and s.helper_line == null);
}

test "a gvproxy started again after its lifeline ended runs on a fresh line, and ends with that one" {
    if (!is_darwin) return;
    var link = try Pipe.make();
    defer link.close();
    var first = try Pipe.make();
    defer first.close();
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link.fds[0], .guard = .{ .engine_line = first.fds[0], .program = guardProgram() }, .argv = &sleep_argv });
    var applied = try mkPolicy(1, .open, &.{});
    const leased = try mkPolicy(1, .open, &.{});
    _ = try s.start(&applied, &leased);
    // The engine closes the first line: gvproxy ends.
    first.closeWrite();
    try testing.expectEqual(spawn.Exit{ .code = 128 + 9 }, try waitEnd(&s));
    // Started again on the line that ended, it would end at once: the line is replaced first.
    var second = try Pipe.make();
    defer second.close();
    try s.setEngineLine(second.fds[0]);
    _ = try s.start(&applied, &leased);
    const gv = s.gv_pid.?;
    @import("io").sys.sleepMs(200);
    try testing.expectEqual(@as(?spawn.Exit, null), try s.poll());
    try testing.expect(!processGone(gv));
    // The new line holds it, and ends it once the engine closes it.
    second.closeWrite();
    try testing.expectEqual(spawn.Exit{ .code = 128 + 9 }, try waitEnd(&s));
    try testing.expect(processGone(gv));
    // A gvproxy with no guard has no line to replace.
    var plain: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link.fds[0], .argv = &sleep_argv });
    try testing.expectError(error.NoGuard, plain.setEngineLine(second.fds[0]));
}

test "the helper's own kill of a guarded gvproxy closes its line, and signals no pid" {
    if (!is_darwin) return;
    var link = try Pipe.make();
    defer link.close();
    var engine_line = try Pipe.make();
    defer engine_line.close();
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link.fds[0], .guard = .{ .engine_line = engine_line.fds[0], .program = guardProgram() }, .argv = &sleep_argv });
    var applied = try mkPolicy(1, .open, &.{});
    const leased = try mkPolicy(1, .open, &.{});
    _ = try s.start(&applied, &leased);
    const gv = s.gv_pid.?;
    try testing.expectEqual(spawn.Exit{ .code = 128 + 9 }, (try s.killNow()).?);
    try testing.expect(processGone(gv));
    // A gvproxy the guard cannot find is reported as not found, and the guard reaped.
    var bad: Supervisor(4) = .init(.{ .program = "/nonexistent/gvproxy", .handoff = "/h.sock", .link = link.fds[0], .guard = .{ .engine_line = engine_line.fds[0], .program = guardProgram() }, .argv = &sleep_argv });
    try testing.expectError(error.NotFound, bad.start(&applied, &leased));
    try testing.expect(bad.pid == null);
}

test "neither the guard nor gvproxy holds a descriptor the helper did not give it, at any number" {
    if (!is_darwin) return;
    var link = try Pipe.make();
    defer link.close();
    var engine_line = try Pipe.make();
    defer engine_line.close();
    // A pipe whose write end the helper holds at a high number, without close-on-exec.
    var leak = try Pipe.make();
    defer leak.close();
    const high = c.fcntl(leak.fds[1], c.F.DUPFD, @as(c_int, 5000));
    const at: c.fd_t = if (high >= 0) high else c.fcntl(leak.fds[1], c.F.DUPFD, @as(c_int, 200));
    try testing.expect(at >= 0);
    var s: Supervisor(4) = .init(.{ .program = "/bin/sleep", .handoff = "/h.sock", .link = link.fds[0], .guard = .{ .engine_line = engine_line.fds[0], .program = guardProgram() }, .argv = &sleep_argv });
    var applied = try mkPolicy(1, .open, &.{});
    const leased = try mkPolicy(1, .open, &.{});
    _ = try s.start(&applied, &leased);
    defer _ = s.killNow() catch |err| switch (err) {
        error.WaitFailed, error.KillFailed => null,
    };
    // Once the helper closes its copies, the read end sees the end: no other process has one.
    _ = c.close(at);
    leak.closeWrite();
    var buf: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), c.read(leak.fds[0], &buf, 1));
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

test "a guard whose helper died before its report neither dies of SIGPIPE nor leaves gvproxy" {
    if (!is_darwin) return;
    var link = try Pipe.make();
    defer link.close();
    var engine_line = try Pipe.make();
    defer engine_line.close();
    var helper_line = try Pipe.make();
    defer helper_line.close();
    var report = try Pipe.make();
    defer report.close();
    // The helper is gone: nobody reads the report, and its line is closed.
    report.closeRead();
    helper_line.closeWrite();
    const program = guardProgram();
    const argv = [_:null]?[*:0]const u8{ program, "/bin/sleep", "sleep", "30" };
    const keep = [_]spawn.Keep{
        .{ .from = link.fds[0], .to = guard_link },
        .{ .from = engine_line.fds[0], .to = guard_engine_line },
        .{ .from = helper_line.fds[0], .to = guard_helper_line },
        .{ .from = report.fds[1], .to = guard_report },
    };
    const pid = try spawn.spawn(.{ .path = program, .argv = &argv, .env = &spawn.clean_env, .keep = &keep });
    // It ends because it killed and reaped gvproxy, not by a signal of its own.
    try testing.expectEqual(spawn.Exit{ .code = 128 + 9 }, try spawn.wait(pid));
}

test "the guard passes gvproxy every argument of the longest list, across real processes" {
    if (!is_darwin) return;
    // The link is a socket pair: the stand-in for gvproxy writes each argument it got, one per
    // line, to its link (descriptor 3), and the test reads them from the other end.
    var link: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &link));
    defer _ = c.close(link[0]);
    defer _ = c.close(link[1]);
    var engine_line = try Pipe.make();
    defer engine_line.close();
    const limited = try mkPolicy(1, .limited, &.{"h"});
    const config: Config = .{ .program = "/gv", .handoff = "/h.sock", .link = link[0], .dns_upstream = "10.0.0.1:53", .log_file = "/logs/gv.log", .budget = .forComputers(2) };
    var gv_argv: Argv = undefined;
    var text: BudgetText = .{};
    var list: [argv_max][]const u8 = undefined;
    const want = argList(try argvFor(&limited, &config, &text, &gv_argv), &list);
    // `sh -c SCRIPT sh ARGS...`: the stand-in's own arguments are gvproxy's, after `$0`.
    var argv: [guard_argv_max:null]?[*:0]const u8 = @splat(null);
    argv[0] = "sh";
    argv[1] = "-c";
    argv[2] = "for a; do printf '%s\\n' \"$a\"; done >&3; exec 3>&-; exec sleep 30";
    for (want, 0..) |_, i| argv[3 + i] = gv_argv[i];
    try testing.expect(3 + want.len <= guard_argv_max);
    var s: Supervisor(4) = .init(.{ .program = "/bin/sh", .handoff = "/h.sock", .link = link[0], .guard = .{ .engine_line = engine_line.fds[0], .program = guardProgram() }, .argv = &argv });
    var applied = limited;
    _ = try s.start(&applied, &limited);
    defer _ = s.killNow() catch |err| switch (err) {
        error.WaitFailed, error.KillFailed => null,
    };
    _ = c.close(link[0]);
    link[0] = -1;
    var got: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < got.len) {
        var pfd = [1]c.pollfd{.{ .fd = link[1], .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&pfd, 1, 5000) <= 0) return error.TestUnexpectedResult;
        const n = c.read(link[1], got[len..].ptr, got.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    // `$0` is the program (`/gv`); every argument after it arrives, in order, unchanged.
    var lines = std.mem.splitScalar(u8, got[0..len], '\n');
    for (want[1..]) |w| try testing.expectEqualStrings(w, lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(lines.next() == null);
    try testing.expectEqual(@as(usize, 25), want.len - 1);
}
