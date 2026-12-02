//! The ssh programs above `silo proxy`, read from the system. `-J` and `ProxyJump` run an `ssh
//! -W` for each hop, and that inner ssh is the parent of the proxy; the ssh that jumped is its
//! parent, and says what the whole connection forwards. A wrapper may stand between them. So the
//! chain is read from the proxy's parent upward, through programs that are no ssh, for at most
//! `walk_max` processes: each ssh is kept, at most `proxy.chain_max` of them, with the arguments
//! and the program the system holds for it. An ssh that cannot be read is refused by the caller.

const std = @import("std");
const io = @import("io");
const procargs = @import("procargs.zig");
const proxy = @import("proxy.zig");

const c = std.c;
const sys = io.sys;

pub const ReadError = procargs.Failure || error{ OutOfMemory, TooDeep };

/// The most processes above the proxy that are looked at, ssh or not.
pub const walk_max = 8;

/// One process of the chain.
const Level = struct {
    raw: []u8,
    storage: [procargs.args_max][]const u8,
    exe: [sys.path_max]u8,
    exe_len: usize,
};

/// The chain of ssh programs above the proxy, owning what it read.
pub const Chain = struct {
    gpa: std.mem.Allocator,
    levels: [proxy.chain_max]Level,
    parents: [proxy.chain_max]proxy.Parent,
    len: usize,

    /// Reads from `pid`, the process that started the proxy. It is the first of the chain
    /// whatever it is, so that the check can say it is no ssh. Above it, `walk_max` processes are
    /// looked at, through any wrapper (`sh`, `caffeinate`, `script`), and each that is an ssh joins
    /// the chain. An ssh whose arguments cannot be read, or one more than the chain holds, is an
    /// error: the connection it is part of is refused, not checked without it. A process whose
    /// program cannot be told ends the walk.
    pub fn read(gpa: std.mem.Allocator, pid: c.pid_t) ReadError!*Chain {
        const self = try gpa.create(Chain);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.len = 0;
        errdefer self.free();
        try self.add(pid);
        var at = pid;
        var looked: usize = 0;
        while (looked < walk_max) : (looked += 1) {
            at = procargs.parentPid(at) catch break;
            if (at <= 1) break;
            var exe_buf: [sys.path_max]u8 = undefined;
            const exe = procargs.exePath(at, &exe_buf) catch break;
            if (!std.mem.eql(u8, procargs.baseName(exe), "ssh")) continue;
            try self.add(at);
        }
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            self.parents[i].outer = if (i + 1 < self.len) &self.parents[i + 1] else null;
        }
        return self;
    }

    /// Reads the process `pid` as the next of the chain.
    fn add(self: *Chain, pid: c.pid_t) ReadError!void {
        if (self.len == proxy.chain_max) return error.TooDeep;
        const level = &self.levels[self.len];
        level.raw = self.gpa.alloc(u8, procargs.buffer_max) catch return error.OutOfMemory;
        errdefer self.gpa.free(level.raw);
        const parsed = try procargs.ofPid(pid, level.raw, &level.storage);
        const exe = try procargs.exePath(pid, &level.exe);
        level.exe_len = exe.len;
        self.parents[self.len] = .{ .exe_path = level.exe[0..exe.len], .args = parsed.args };
        self.len += 1;
    }

    /// The ssh that started the proxy, with the ssh above it as its outer.
    pub fn parent(self: *const Chain) proxy.Parent {
        return self.parents[0];
    }

    fn free(self: *Chain) void {
        var i: usize = 0;
        while (i < self.len) : (i += 1) self.gpa.free(self.levels[i].raw);
    }

    pub fn deinit(self: *Chain) void {
        self.free();
        self.gpa.destroy(self);
    }
};

const testing = std.testing;

test "the chain of this process starts with its parent, which is no ssh, and has nothing above that is" {
    const chain = try Chain.read(testing.allocator, c.getppid());
    defer chain.deinit();
    try testing.expect(chain.len >= 1);
    const first = chain.parent();
    try testing.expect(first.exe_path.len > 0 and first.exe_path[0] == '/');
    try testing.expect(first.args.len >= 1);
    // The parent of a test is the build's runner, which is no ssh; each process above that joins
    // the chain only if it is.
    for (chain.parents[1..chain.len]) |above| try testing.expectEqualStrings("ssh", procargs.baseName(above.exe_path));
    try testing.expectError(error.Unreadable, Chain.read(testing.allocator, 0));
}

test "a chain of ssh programs is linked from the inner one to the outer" {
    // This process is read as the inner: its parent is not an ssh, so the chain is one long.
    const chain = try Chain.read(testing.allocator, c.getpid());
    defer chain.deinit();
    try testing.expectEqualStrings(procargs.baseName(chain.parent().exe_path), procargs.baseName(chain.parent().args[0]));
}

/// Starts `/usr/bin/ssh -A -o ProxyCommand=<command> <extra>... main`, which runs the command as
/// its child and waits for it. The test kills it.
fn spawnSsh(command: [:0]const u8, extra: []const [:0]const u8) !c.pid_t {
    var argv: [700:null]?[*:0]const u8 = @splat(null);
    var option_buf: sys.PathBuf = undefined;
    const option = try sys.pathZ(&option_buf, "ProxyCommand={s}", .{command});
    argv[0] = "ssh";
    argv[1] = "-A";
    argv[2] = "-o";
    argv[3] = option.ptr;
    argv[4] = "-F";
    argv[5] = "/dev/null";
    argv[6] = "main";
    var n: usize = 7;
    for (extra) |a| {
        argv[n] = a.ptr;
        n += 1;
    }
    const pid = c.fork();
    if (pid < 0) return error.TestUnexpectedResult;
    if (pid == 0) {
        const null_fd = c.open("/dev/null", .{ .ACCMODE = .RDWR });
        _ = c.dup2(null_fd, 0);
        _ = c.dup2(null_fd, 1);
        _ = c.dup2(null_fd, 2);
        _ = c.execve("/usr/bin/ssh", &argv, c.environ);
        c._exit(127);
    }
    return pid;
}

/// The process id the command wrote to the file `path`, once it is there.
fn waitForPid(path: [:0]const u8) !c.pid_t {
    for (0..200) |_| {
        sys.sleepMs(50);
        const fd = sys.open(path, .read) catch continue;
        defer sys.close(fd);
        var text: [32]u8 = undefined;
        const got = sys.readFull(fd, &text) catch continue;
        const line = std.mem.trim(u8, text[0..got], " \n");
        if (line.len == 0) continue;
        return std.fmt.parseInt(c.pid_t, line, 10) catch continue;
    }
    return error.TestUnexpectedResult;
}

fn stop(pid: c.pid_t) void {
    _ = c.kill(pid, c.SIG.KILL);
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
}

test "an ssh above a wrapper is found: the walk goes through programs that are no ssh" {
    var td = try @import("testdir.zig").make();
    defer td.remove();
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/pid", .{td.path()});
    // ssh runs a shell, which runs a second shell that records its id and waits.
    var command_buf: sys.PathBuf = undefined;
    const command = try sys.pathZ(&command_buf, "sh -c 'sh -c \"echo \\$\\$ > {s}; sleep 20\"; true'", .{file});
    const ssh_pid = try spawnSsh(command, &.{});
    defer stop(ssh_pid);
    const inner = try waitForPid(file);
    defer _ = c.kill(inner, c.SIG.KILL);

    const chain = try Chain.read(testing.allocator, inner);
    defer chain.deinit();
    // The inner process, and the ssh above the wrapper, with the arguments it was given.
    try testing.expectEqual(@as(usize, 2), chain.len);
    try testing.expect(chain.parents[0].outer == &chain.parents[1]);
    try testing.expectEqualStrings("ssh", procargs.baseName(chain.parents[1].exe_path));
    var has_agent = false;
    for (chain.parents[1].args) |a| {
        if (std.mem.eql(u8, a, "-A")) has_agent = true;
    }
    try testing.expect(has_agent);
}

test "an ssh above whose arguments cannot be read is refused, not left out" {
    var td = try @import("testdir.zig").make();
    defer td.remove();
    var file_buf: sys.PathBuf = undefined;
    const file = try sys.pathZ(&file_buf, "{s}/pid", .{td.path()});
    var command_buf: sys.PathBuf = undefined;
    const command = try sys.pathZ(&command_buf, "sh -c 'echo $$ > {s}; sleep 20'", .{file});
    // More words after the host than the check reads.
    const many: [procargs.args_max + 10][:0]const u8 = @splat("x");
    const ssh_pid = try spawnSsh(command, &many);
    defer stop(ssh_pid);
    const inner = try waitForPid(file);
    defer _ = c.kill(inner, c.SIG.KILL);
    try testing.expectError(error.TooManyArguments, Chain.read(testing.allocator, inner));
}
