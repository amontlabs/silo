//! How the helper starts gvproxy (`computers-linux-main-on-a-mac`, "The network stack", rule 13):
//!
//! - `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT`: the child gets only the descriptors the
//!   spec names, each at the number it names, and none of the others the helper has open (its
//!   lock, its lease, the engine's socket, a secret's file);
//! - its own environment, the few variables the spec lists, never the helper's;
//! - signals back to their defaults and none blocked, so the child starts as a program expects;
//! - no `POSIX_SPAWN_SETSID` and no `POSIX_SPAWN_SETPGROUP`: the child stays in the helper's
//!   process group, and launchd, which keeps `AbandonProcessGroup` false, ends it with the helper.
//!
//! The helper itself ignores SIGPIPE: a write to a peer that went away fails, it does not end the
//! helper.
//!
//! Only macOS runs a helper; elsewhere `spawn` fails with `Unsupported`.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const is_darwin = builtin.os.tag.isDarwin();

/// What a spawn asks of `posix_spawn`, apart from its descriptors: what the tests hold the
/// helper to.
pub const Flags = struct {
    cloexec_default: bool,
    setsid: bool,
    setpgroup: bool,
    sigdef: bool,
    sigmask: bool,
};

/// The flags every spawn of the helper uses.
pub const flags: Flags = .{
    .cloexec_default = true,
    .setsid = false,
    .setpgroup = false,
    .sigdef = true,
    .sigmask = true,
};

/// A descriptor the child keeps: the helper's `from`, at `to` in the child.
pub const Keep = struct { from: c.fd_t, to: c.fd_t };

pub const Spec = struct {
    /// The program, by its full path: never looked up on a `PATH`.
    path: [*:0]const u8,
    /// The arguments, the program's name first, ended by null.
    argv: [*:null]const ?[*:0]const u8,
    /// The whole environment of the child, ended by null.
    env: [*:null]const ?[*:0]const u8,
    /// The descriptors the child keeps. 0, 1 and 2 not named here are `/dev/null`.
    keep: []const Keep = &.{},
};

/// Descriptors a spawn keeps, at most.
pub const keep_max = 8;
/// The largest descriptor number a spawn keeps: its temporaries above it still fit.
pub const fd_max: c.fd_t = std.math.maxInt(c.fd_t) - keep_max - 1;

pub const SpawnError = error{ Unsupported, SpawnFailed, NotFound, BadSpec };

/// Variables a child's environment may hold: the names gvproxy and the tools a helper starts
/// read, and nothing that carries what the helper was given.
pub const env_allowed = [_][]const u8{ "PATH", "HOME", "TMPDIR", "LANG", "TZ" };

/// Whether `entry`, `NAME=value`, may be in a child's environment.
pub fn envAllowed(entry: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return false;
    for (env_allowed) |name| {
        if (std.mem.eql(u8, entry[0..eq], name)) return true;
    }
    return false;
}

/// The environment a child gets when its spec gives no other: a fixed `PATH` and a locale.
pub const clean_env = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C" };

/// Starts the program of `spec`. The child's pid is returned; the helper reaps it.
pub fn spawn(spec: Spec) SpawnError!c.pid_t {
    var i: usize = 0;
    while (spec.env[i]) |e| : (i += 1) {
        if (!envAllowed(std.mem.span(e))) return error.BadSpec;
    }
    // Any permutation of descriptors is kept (each goes through a temporary first); two onto
    // one target is not.
    if (spec.keep.len > keep_max) return error.BadSpec;
    for (spec.keep, 0..) |k, ki| {
        // Every temporary sits above every number in play, and must be a descriptor too.
        if (k.from < 0 or k.to < 0 or k.from > fd_max or k.to > fd_max) return error.BadSpec;
        for (spec.keep[ki + 1 ..]) |later| {
            if (later.to == k.to) return error.BadSpec;
        }
    }
    if (!is_darwin) return error.Unsupported;
    return spawnDarwin(spec);
}

extern "c" fn getpgrp() c.pid_t;
extern "c" fn getpgid(pid: c.pid_t) c.pid_t;
extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;

fn spawnDarwin(spec: Spec) SpawnError!c.pid_t {
    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawnattr_destroy(&attr);
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);

    const f: c.POSIX_SPAWN = .{
        .CLOEXEC_DEFAULT = flags.cloexec_default,
        .SETSID = flags.setsid,
        .SETPGROUP = flags.setpgroup,
        .SETSIGDEF = flags.sigdef,
        .SETSIGMASK = flags.sigmask,
    };
    if (c.posix_spawnattr_setflags(&attr, f) != 0) return error.SpawnFailed;
    // Every signal the helper changed goes back to its default in the child: SIGPIPE above all.
    var defaults = std.posix.sigemptyset();
    for ([_]std.posix.SIG{ .PIPE, .TERM, .INT, .HUP, .CHLD }) |s| std.posix.sigaddset(&defaults, s);
    if (posix_spawnattr_setsigdefault(&attr, &defaults) != 0) return error.SpawnFailed;
    const none = std.posix.sigemptyset();
    if (posix_spawnattr_setsigmask(&attr, &none) != 0) return error.SpawnFailed;

    // Each kept descriptor is first copied to a temporary above every number in play, then
    // from there to its target, and the temporary closed: a target that is another's source is
    // never written before it is copied. A descriptor `dup2` made is kept across the exec even
    // with `CLOEXEC_DEFAULT`.
    var top: c.fd_t = 2;
    for (spec.keep) |k| top = @max(top, @max(k.from, k.to));
    var std_kept = [3]bool{ false, false, false };
    for (spec.keep, 0..) |k, i| {
        const temp = top + 1 + @as(c.fd_t, @intCast(i));
        if (c.posix_spawn_file_actions_adddup2(&actions, k.from, temp) != 0) return error.SpawnFailed;
    }
    for (spec.keep, 0..) |k, i| {
        const temp = top + 1 + @as(c.fd_t, @intCast(i));
        if (k.to < 3) std_kept[@intCast(k.to)] = true;
        if (c.posix_spawn_file_actions_adddup2(&actions, temp, k.to) != 0) return error.SpawnFailed;
        if (c.posix_spawn_file_actions_addclose(&actions, temp) != 0) return error.SpawnFailed;
    }
    for (std_kept, 0..) |kept, fd| {
        if (kept) continue;
        const mode: c_int = if (fd == 0) @bitCast(c.O{ .ACCMODE = .RDONLY }) else @bitCast(c.O{ .ACCMODE = .WRONLY });
        if (c.posix_spawn_file_actions_addopen(&actions, @intCast(fd), "/dev/null", mode, 0) != 0) return error.SpawnFailed;
    }
    var pid: c.pid_t = 0;
    const rc = c.posix_spawn(&pid, spec.path, &actions, &attr, spec.argv, spec.env);
    return switch (rc) {
        0 => pid,
        @backingInt(c.E.NOENT) => error.NotFound,
        else => error.SpawnFailed,
    };
}

/// Makes a write to a peer that went away fail rather than end the helper.
pub fn ignoreSigpipe() void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &act, null);
}

/// How a child ended.
pub const Exit = union(enum) {
    code: u8,
    signal: u32,
};

pub const WaitError = error{WaitFailed};

/// Whether child `pid` ended, without waiting: null while it runs. Until the helper reaps it,
/// the pid stays the child's, so a kill before then never reaches another process.
pub fn reap(pid: c.pid_t) WaitError!?Exit {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == 0) return null;
        if (rc == pid) break;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const s: u32 = @bitCast(status);
    if (c.W.IFEXITED(s)) return .{ .code = c.W.EXITSTATUS(s) };
    return .{ .signal = @backingInt(c.W.TERMSIG(s)) };
}

/// Waits for child `pid` to end.
pub fn wait(pid: c.pid_t) WaitError!Exit {
    var status: c_int = 0;
    while (true) {
        const rc = c.waitpid(pid, &status, 0);
        if (rc == pid) break;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
    const s: u32 = @bitCast(status);
    if (c.W.IFEXITED(s)) return .{ .code = c.W.EXITSTATUS(s) };
    return .{ .signal = @backingInt(c.W.TERMSIG(s)) };
}

/// Sends SIGKILL to the helper's own child `pid`, which it has not reaped.
pub fn killChild(pid: c.pid_t) error{KillFailed}!void {
    if (c.kill(pid, .KILL) != 0) return error.KillFailed;
}

const testing = std.testing;

test "a child keeps no descriptor of the helper, gets a clean environment and stays in its group" {
    try testing.expect(flags.cloexec_default);
    try testing.expect(!flags.setsid);
    try testing.expect(!flags.setpgroup);
    try testing.expect(envAllowed("PATH=/bin"));
    try testing.expect(!envAllowed("SILO_SECRET=x"));
    try testing.expect(!envAllowed("PATH"));
    const leaky = [_:null]?[*:0]const u8{"DYLD_INSERT_LIBRARIES=/x"};
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/bin/sh", .argv = &[_:null]?[*:0]const u8{"sh"}, .env = &leaky }));

    // A descriptor the helper holds without close-on-exec: the child must still not have it.
    var fds: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    var script_buf: [256]u8 = undefined;
    // The child exits 0 only when the pipe's descriptor is closed in it and its environment
    // holds nothing but `clean_env`. It reads its standard input first, so that the helper can
    // ask its process group while it runs.
    const script = try std.fmt.bufPrintSentinel(&script_buf, "read _; [ ! -e /dev/fd/{d} ] && [ -z \"$HOME\" ] && [ \"$LANG\" = C ]", .{fds[1]}, 0);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr };
    var gate: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&gate));
    defer _ = c.close(gate[1]);
    const pid = spawn(.{ .path = "/bin/sh", .argv = &argv, .env = &clean_env, .keep = &.{.{ .from = gate[0], .to = 0 }} }) catch |err| switch (err) {
        error.Unsupported => {
            try testing.expect(!is_darwin);
            return;
        },
        error.SpawnFailed, error.NotFound, error.BadSpec => return err,
    };
    _ = c.close(gate[0]);
    // The child is in the helper's process group: no `setsid`, no `setpgroup`.
    try testing.expectEqual(getpgrp(), getpgid(pid));
    try testing.expectEqual(@as(isize, 1), c.write(gate[1], "\n", 1));
    const exit = try wait(pid);
    try testing.expectEqual(Exit{ .code = 0 }, exit);
}

test "a child that runs is not reaped, and one killed is reaped once" {
    if (!is_darwin) {
        try testing.expectError(error.Unsupported, spawn(.{ .path = "/bin/sleep", .argv = &[_:null]?[*:0]const u8{ "sleep", "30" }, .env = &clean_env }));
        return;
    }
    ignoreSigpipe();
    const pid = try spawn(.{ .path = "/bin/sleep", .argv = &[_:null]?[*:0]const u8{ "sleep", "30" }, .env = &clean_env });
    try testing.expectEqual(@as(?Exit, null), try reap(pid));
    try killChild(pid);
    try testing.expectEqual(Exit{ .signal = 9 }, try wait(pid));
}

test "two descriptors onto one target are refused" {
    const argv = [_:null]?[*:0]const u8{"true"};
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/usr/bin/true", .argv = &argv, .env = &clean_env, .keep = &.{ .{ .from = 6, .to = 3 }, .{ .from = 7, .to = 3 } } }));
}

test "descriptors kept at each other's numbers reach the child swapped, not clobbered" {
    if (!is_darwin) return;
    var a: [2]c.fd_t = undefined;
    var b: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&a));
    try testing.expectEqual(@as(c_int, 0), c.pipe(&b));
    defer for ([_]c.fd_t{ a[0], b[0] }) |fd| {
        _ = c.close(fd);
    };
    _ = c.write(a[1], "a\n", 2);
    _ = c.write(b[1], "b\n", 2);
    _ = c.close(a[1]);
    _ = c.close(b[1]);
    var script_buf: [128]u8 = undefined;
    // In the child, a's number holds b's pipe and b's number holds a's.
    const script = try std.fmt.bufPrintSentinel(&script_buf, "read x <&{d}; read y <&{d}; [ \"$x\" = b ] && [ \"$y\" = a ]", .{ a[0], b[0] }, 0);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr };
    const pid = try spawn(.{ .path = "/bin/sh", .argv = &argv, .env = &clean_env, .keep = &.{ .{ .from = a[0], .to = b[0] }, .{ .from = b[0], .to = a[0] } } });
    try testing.expectEqual(Exit{ .code = 0 }, try wait(pid));
}

test "a descriptor number too large for a temporary is refused, not overflowed" {
    const argv = [_:null]?[*:0]const u8{"true"};
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/usr/bin/true", .argv = &argv, .env = &clean_env, .keep = &.{.{ .from = 0, .to = std.math.maxInt(c.fd_t) }} }));
    try testing.expectError(error.BadSpec, spawn(.{ .path = "/usr/bin/true", .argv = &argv, .env = &clean_env, .keep = &.{.{ .from = std.math.maxInt(c.fd_t) - 1, .to = 3 }} }));
}
