//! The settings ssh would use for a command line, as `ssh -G` prints them. The settings of a
//! connection come from the managed entry, the user's own files, the system's file, and every
//! option on the command line, and only ssh knows how they add up (the first value of an option
//! wins, `SendEnv` adds up, `-o` beats a file). So the check asks it, with the same arguments.
//!
//! The program runs by its path, with its arguments as an array: no shell reads them. Its input
//! is `/dev/null` and its error output is thrown away, so that nothing it says can reach the
//! connection `silo proxy` is part of. Its output is read to a buffer of a size given, and a
//! program that says more, or takes longer than `wait_ms`, is stopped and refused.

const std = @import("std");
const io = @import("io");

const c = std.c;
const sys = io.sys;
const socket = io.socket;

/// How long `ssh -G` may take. It reads files and runs no connection: an instant.
pub const wait_ms = 10_000;
/// The most arguments and the most bytes of them taken.
pub const args_max = 600;
pub const args_bytes_max = 192 * 1024;

pub const Error = error{
    /// More arguments than `args_max`, or more bytes than `args_bytes_max`.
    TooManyArguments,
    SpawnFailed,
    /// ssh printed more than the buffer holds.
    OutputTooLarge,
    TimedOut,
    /// ssh ended with a failure, or by a signal: its output is no settings.
    Failed,
    OutOfMemory,
};

/// Runs `ssh_path -G args...` and returns what it printed, in `out`.
pub fn run(gpa: std.mem.Allocator, out: []u8, ssh_path: [:0]const u8, args: []const []const u8) Error![]const u8 {
    if (args.len > args_max) return error.TooManyArguments;
    var bytes: usize = 0;
    for (args) |a| bytes += a.len + 1;
    if (bytes > args_bytes_max) return error.TooManyArguments;

    // argv: the program's name, `-G`, then every argument, each ended by a zero byte.
    const argv = try gpa.alloc(?[*:0]const u8, args.len + 3);
    defer gpa.free(argv);
    const text = try gpa.alloc(u8, bytes + 1);
    defer gpa.free(text);
    argv[0] = ssh_path.ptr;
    argv[1] = "-G";
    var at: usize = 0;
    for (args, 0..) |a, i| {
        @memcpy(text[at .. at + a.len], a);
        text[at + a.len] = 0;
        argv[i + 2] = @ptrCast(text[at..].ptr);
        at += a.len + 1;
    }
    argv[args.len + 2] = null;

    var pipe_fds: [2]c.fd_t = undefined;
    if (c.pipe(&pipe_fds) != 0) return error.SpawnFailed;
    const read_end = pipe_fds[0];
    const write_end = pipe_fds[1];
    // Neither end is kept by a program started meanwhile by another thread: a copy of the write
    // end held there would keep the read from ending.
    for (pipe_fds) |end| {
        if (c.fcntl(end, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
            sys.close(read_end);
            sys.close(write_end);
            return error.SpawnFailed;
        }
    }
    const pid = c.fork();
    if (pid < 0) {
        sys.close(read_end);
        sys.close(write_end);
        return error.SpawnFailed;
    }
    if (pid == 0) child(read_end, write_end, ssh_path, @ptrCast(argv.ptr));
    sys.close(write_end);
    defer sys.close(read_end);

    var filled: usize = 0;
    const result = collect(read_end, out, &filled);
    if (result) |_| {} else |_| {
        _ = c.kill(pid, c.SIG.KILL);
    }
    var status: c_int = 0;
    while (c.waitpid(pid, &status, 0) < 0) {
        switch (c.errno(@as(c_int, -1))) {
            .INTR => continue,
            else => return error.Failed,
        }
    }
    try result;
    const st: u32 = @bitCast(status);
    if (!c.W.IFEXITED(st) or c.W.EXITSTATUS(st) != 0) return error.Failed;
    return out[0..filled];
}

/// In the child: input from `/dev/null`, output to the pipe, errors to `/dev/null`, no other
/// descriptor, then the program. Only calls that are safe between `fork` and `exec`.
fn child(read_end: c.fd_t, write_end: c.fd_t, path: [:0]const u8, argv: [*:null]const ?[*:0]const u8) noreturn {
    const null_in = c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    const null_out = c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    if (null_in < 0 or null_out < 0) c._exit(126);
    if (c.dup2(null_in, 0) < 0 or c.dup2(write_end, 1) < 0 or c.dup2(null_out, 2) < 0) c._exit(126);
    _ = read_end;
    var fd: c.fd_t = 3;
    while (fd < 1024) : (fd += 1) _ = c.close(fd);
    _ = c.execve(path.ptr, argv, c.environ);
    c._exit(127);
}

/// Reads the pipe to its end into `out`, within `wait_ms` in all.
fn collect(fd: c.fd_t, out: []u8, filled: *usize) Error!void {
    const start = sys.tryAwakeNs() catch return error.SpawnFailed;
    while (true) {
        const now = sys.tryAwakeNs() catch return error.SpawnFailed;
        const spent_ms = (now - start) / std.time.ns_per_ms;
        if (spent_ms >= wait_ms) return error.TimedOut;
        var fds = [1]socket.PollFd{.{ .fd = fd, .events = socket.poll_in, .revents = 0 }};
        const ready = socket.pollMany(&fds, @intCast(wait_ms - spent_ms)) catch return error.SpawnFailed;
        if (ready == 0) continue;
        // One more byte than the buffer holds shows that it was too small.
        if (filled.* == out.len) {
            var one: [1]u8 = undefined;
            const n = sys.readSome(fd, &one) catch return error.SpawnFailed;
            return if (n == 0) {} else error.OutputTooLarge;
        }
        const n = sys.readSome(fd, out[filled.*..]) catch return error.SpawnFailed;
        if (n == 0) return;
        filled.* += n;
    }
}

const testing = std.testing;

test "the settings of a command line are what ssh prints with -G" {
    var out: [16384]u8 = undefined;
    const got = try run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", "/dev/null", "-o", "ForwardAgent=yes", "main" });
    try testing.expect(std.mem.indexOf(u8, got, "\nforwardagent yes\n") != null);
    try testing.expect(std.mem.startsWith(u8, got, "host main\n"));
    // Its error output is not part of what it says.
    try testing.expect(std.mem.indexOf(u8, got, "Pseudo-terminal") == null);
}

test "a program that fails, says too much, or cannot be run is refused" {
    var out: [16384]u8 = undefined;
    // An option ssh refuses: the failure, with nothing of the output taken.
    try testing.expectError(error.Failed, run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-o", "NoSuchOption=1", "main" }));
    // `-V` prints the version on the error output and exits at once: no setting at all, which
    // the check then refuses for the settings it misses.
    try testing.expectEqual(@as(usize, 0), (try run(testing.allocator, &out, "/usr/bin/ssh", &.{"-V"})).len);
    var small: [64]u8 = undefined;
    try testing.expectError(error.OutputTooLarge, run(testing.allocator, &small, "/usr/bin/ssh", &.{ "-F", "/dev/null", "main" }));
    try testing.expectError(error.Failed, run(testing.allocator, &out, "/nonexistent/ssh", &.{"main"}));
}

test "no shell reads an argument: a command in it is only text" {
    var out: [16384]u8 = undefined;
    const got = try run(testing.allocator, &out, "/usr/bin/ssh", &.{ "-F", "/dev/null", "-o", "SetEnv=A=$(id);|&`touch/tmp/silo-ssh-injected`", "main" });
    try testing.expect(std.mem.indexOf(u8, got, "setenv A=$(id);|&`touch/tmp/silo-ssh-injected`") != null);
    try testing.expect(std.c.access("/tmp/silo-ssh-injected", 0) != 0);
}

test "too many arguments, or too many bytes of them, are refused before anything runs" {
    var out: [64]u8 = undefined;
    const too_many = args_max + 1;
    const many: [too_many][]const u8 = @splat("x");
    try testing.expectError(error.TooManyArguments, run(testing.allocator, &out, "/usr/bin/ssh", &many));
    const big = try testing.allocator.alloc(u8, args_bytes_max);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    try testing.expectError(error.TooManyArguments, run(testing.allocator, &out, "/usr/bin/ssh", &.{big}));
}
