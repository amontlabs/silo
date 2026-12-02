//! Opens a sign-in link in the browser on the Mac, with the owner's yes already given
//! (`sign-in-from-a-computer`).
//!
//! - **`BindFirst`:** `openLink` takes the listener whose port must be bound already, and refuses
//!   when it is not: the browser is never sent before the port waits for it, so the callback
//!   cannot reach the port before Silo holds it, and a bind that fails ends the sign-in before the
//!   browser has a link.
//! - The listener must be the link's own: the link is read again (`url.parse`), and the family,
//!   port, path and `state` of its `redirect_uri` must be those the listener holds. A link whose
//!   redirect names another port is refused, so the browser is never sent to answer a port that
//!   waits for another sign-in.
//! - The link is checked again at the last moment as `url.checkOuter` does: `https`, a host
//!   written as a public one, no user, no fragment, no control byte. That is a check of syntax
//!   and of the addresses the link writes. It does not resolve the host: the browser does that
//!   itself, and what it finds is outside this check. The ask showed the host.
//! - It runs `/usr/bin/open -- <link>` as one program started with no shell, so the link is one
//!   argument and never read as anything else, and `--` so that a link cannot be read as an
//!   option. The program has no environment, `/dev/null` for its three standard streams, and no
//!   other descriptor, whatever the number: on the Mac `posix_spawn` closes every descriptor
//!   that is not named, elsewhere `fork` and `close_range`. It has a time to finish, after which
//!   it is killed and waited for.
//!
//! What runs the program is a `Runner`, so a test sees the arguments without opening a browser.

const std = @import("std");
const builtin = @import("builtin");
const url = @import("url.zig");
const listener = @import("listener.zig");
const c = std.c;

const is_darwin = switch (builtin.os.tag) {
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => true,
    else => false,
};

pub const open_path = "/usr/bin/open";

pub const RunError = error{
    /// The program could not be started, or ran and did not exit with 0.
    Failed,
    /// It did not finish in its time, and was killed.
    TimedOut,
};

/// Runs one program with its arguments, argument 0 being `path`.
pub const Runner = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, path: []const u8, args: []const []const u8) RunError!void,
};

pub const OpenError = error{
    /// The listener's port is not bound.
    NotBound,
    /// The link is not one to open.
    LinkRefused,
    /// The link is one to open, for a port other than the one the listener holds.
    LinkMismatch,
    /// The browser was not opened.
    OpenFailed,
};

/// Opens `link` in the browser, once `bound` holds its callback port.
pub fn openLink(link: []const u8, bound: *const listener.Listener, runner: Runner) OpenError!void {
    if (!bound.isOpen()) return error.NotBound;
    _ = url.checkOuter(link) catch return error.LinkRefused;
    const parsed = url.parse(link) catch return error.LinkRefused;
    if (!bound.matchesLink(&parsed)) return error.LinkMismatch;
    const args = [_][]const u8{ "--", link };
    runner.run(runner.ctx, open_path, &args) catch |err| switch (err) {
        error.Failed, error.TimedOut => return error.OpenFailed,
    };
}

extern "c" fn fork() c_int;

/// The real runner: the program started with no shell.
pub const Exec = struct {
    /// How long the program may take before it is killed.
    timeout_ms: u32 = 10_000,

    pub fn runner(self: *Exec) Runner {
        return .{ .ctx = self, .run = run };
    }

    const argv_max = 8;
    const storage_len = url.link_len_max + 256;

    fn run(ctx: *anyopaque, path: []const u8, args: []const []const u8) RunError!void {
        const self: *Exec = @ptrCast(@alignCast(ctx));
        if (args.len + 1 > argv_max) return error.Failed;
        // Every string is copied with its end before anything starts: the child of a `fork` only
        // calls what is safe to call there.
        var storage: [storage_len]u8 = undefined;
        var argv: [argv_max + 1]?[*:0]const u8 = @splat(null);
        var used: usize = 0;
        const all_len = args.len + 1;
        for (0..all_len) |i| {
            const text = if (i == 0) path else args[i - 1];
            if (std.mem.indexOfScalar(u8, text, 0) != null) return error.Failed;
            if (used + text.len + 1 > storage.len) return error.Failed;
            @memcpy(storage[used..][0..text.len], text);
            storage[used + text.len] = 0;
            argv[i] = @ptrCast(&storage[used]);
            used += text.len + 1;
        }
        const path_z: [*:0]const u8 = @ptrCast(&storage[0]);
        const envp = [_:null]?[*:0]const u8{};

        const null_fd = c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        if (null_fd < 0) return error.Failed;
        defer _ = c.close(null_fd);
        const pid = if (is_darwin) try spawnDarwin(path_z, &argv, &envp, null_fd) else try forkExec(path_z, &argv, &envp, null_fd);
        return self.wait(pid);
    }

    /// `posix_spawn` with every descriptor close-on-exec by default: only the three that the file
    /// actions make from `/dev/null` are the program's.
    fn spawnDarwin(path_z: [*:0]const u8, argv: *const [argv_max + 1]?[*:0]const u8, envp: *const [0:null]?[*:0]const u8, null_fd: c.fd_t) RunError!c.pid_t {
        var attr: c.posix_spawnattr_t = undefined;
        if (c.posix_spawnattr_init(&attr) != 0) return error.Failed;
        defer _ = c.posix_spawnattr_destroy(&attr);
        if (c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true }) != 0) return error.Failed;
        var actions: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&actions) != 0) return error.Failed;
        defer _ = c.posix_spawn_file_actions_destroy(&actions);
        for ([_]c.fd_t{ 0, 1, 2 }) |std_fd| {
            if (c.posix_spawn_file_actions_adddup2(&actions, null_fd, std_fd) != 0) return error.Failed;
        }
        var pid: c.pid_t = 0;
        if (c.posix_spawn(&pid, path_z, &actions, &attr, @ptrCast(argv), @ptrCast(envp)) != 0) return error.Failed;
        return pid;
    }

    /// `fork`, then in the child the streams on `/dev/null`, every descriptor from 3 up closed in
    /// one call of the kernel (`close_range`, or one by one up to the limit on a kernel that has
    /// none), then `execve`.
    fn forkExec(path_z: [*:0]const u8, argv: *const [argv_max + 1]?[*:0]const u8, envp: *const [0:null]?[*:0]const u8, null_fd: c.fd_t) RunError!c.pid_t {
        var limit: c.rlimit = undefined;
        if (c.getrlimit(.NOFILE, &limit) != 0) return error.Failed;
        const fd_end: c_int = @intCast(@min(limit.cur, 1 << 20));
        const pid = fork();
        if (pid < 0) return error.Failed;
        if (pid == 0) {
            _ = c.dup2(null_fd, 0);
            _ = c.dup2(null_fd, 1);
            _ = c.dup2(null_fd, 2);
            const closed = std.os.linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false });
            switch (std.os.linux.errno(closed)) {
                .SUCCESS => {},
                else => {
                    var fd: c_int = 3;
                    while (fd < fd_end) : (fd += 1) _ = c.close(fd);
                },
            }
            _ = c.execve(path_z, @ptrCast(argv), @ptrCast(envp));
            c._exit(127);
        }
        return pid;
    }

    fn wait(self: *const Exec, pid: c.pid_t) RunError!void {
        const deadline = (nowNs() catch return self.reap(pid)) + @as(u64, self.timeout_ms) * std.time.ns_per_ms;
        while (true) {
            var status: c_int = 0;
            const rc = c.waitpid(pid, &status, 1);
            if (rc == pid) {
                // Exited normally, with code 0.
                if (status == 0) return;
                return error.Failed;
            }
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                else => return error.Failed,
            };
            const now = nowNs() catch return self.reap(pid);
            if (now >= deadline) return self.reap(pid);
            const ts: c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
            _ = c.nanosleep(&ts, null);
        }
    }

    /// Kills the program and waits until it is gone, so that it leaves no zombie.
    fn reap(self: *const Exec, pid: c.pid_t) RunError!void {
        _ = self;
        _ = c.kill(pid, .KILL);
        while (true) {
            var ignored: c_int = 0;
            const rc = c.waitpid(pid, &ignored, 0);
            if (rc >= 0) break;
            switch (c.errno(rc)) {
                .INTR => continue,
                else => break,
            }
        }
        return error.TimedOut;
    }
};

fn nowNs() error{ClockFailed}!u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return error.ClockFailed;
    const sec = std.math.cast(u64, ts.sec) orelse return error.ClockFailed;
    const nsec = std.math.cast(u64, ts.nsec) orelse return error.ClockFailed;
    return sec * std.time.ns_per_s + nsec;
}

test {
    _ = @import("opener_test.zig");
}
