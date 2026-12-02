//! Opens a sign-in link in the browser on the Mac, with the owner's yes already given
//! (`sign-in-from-a-computer`).
//!
//! - **`BindFirst`:** `openLink` takes the listener whose port must be bound already, and refuses
//!   when it is not: the browser is never sent before the port waits for it, so the callback
//!   cannot reach the port before Silo holds it, and a bind that fails ends the sign-in before the
//!   browser has a link.
//! - The link is read again (`url.checkOuter`) at the last moment: `https` to a public host.
//! - It runs `/usr/bin/open -- <link>`: one `fork` and one `execve` of that path, no shell, so
//!   the link is one argument and never read as anything else, and `--` so that a link cannot be
//!   read as an option. The program has no environment, `/dev/null` for its three standard
//!   streams, no other descriptor, and a time to finish after which it is killed.
//!
//! What runs the program is a `Runner`, so a test sees the arguments without opening a browser.

const std = @import("std");
const url = @import("url.zig");
const listener = @import("listener.zig");
const c = std.c;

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
    /// The browser was not opened.
    OpenFailed,
};

/// Opens `link` in the browser, once `bound` holds its callback port.
pub fn openLink(link: []const u8, bound: *const listener.Listener, runner: Runner) OpenError!void {
    if (!bound.isOpen()) return error.NotBound;
    _ = url.checkOuter(link) catch return error.LinkRefused;
    const args = [_][]const u8{ "--", link };
    runner.run(runner.ctx, open_path, &args) catch |err| switch (err) {
        error.Failed, error.TimedOut => return error.OpenFailed,
    };
}

extern "c" fn fork() c_int;

/// The real runner: `fork` and `execve`.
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
        // Every string is copied with its end, before the fork: the child only calls what is safe
        // to call there.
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
        var limit: c.rlimit = undefined;
        if (c.getrlimit(.NOFILE, &limit) != 0) return error.Failed;
        const fd_end: c_int = @intCast(@min(limit.cur, 65536));

        const pid = fork();
        if (pid < 0) return error.Failed;
        if (pid == 0) {
            // The child: standard streams on /dev/null, every other descriptor closed, then the
            // program, or out.
            _ = c.dup2(null_fd, 0);
            _ = c.dup2(null_fd, 1);
            _ = c.dup2(null_fd, 2);
            var fd: c_int = 3;
            while (fd < fd_end) : (fd += 1) _ = c.close(fd);
            _ = c.execve(path_z, @ptrCast(&argv), &envp);
            c._exit(127);
        }
        return self.wait(pid);
    }

    fn wait(self: *const Exec, pid: c.pid_t) RunError!void {
        const step_ms = 5;
        var waited_ms: u32 = 0;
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
            if (waited_ms >= self.timeout_ms) {
                _ = c.kill(pid, .KILL);
                var ignored: c_int = 0;
                _ = c.waitpid(pid, &ignored, 0);
                return error.TimedOut;
            }
            const ts: c.timespec = .{ .sec = 0, .nsec = step_ms * std.time.ns_per_ms };
            _ = c.nanosleep(&ts, null);
            waited_ms += step_ms;
        }
    }
};

test {
    _ = @import("opener_test.zig");
}
