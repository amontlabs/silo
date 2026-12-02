//! `silo proxy <computer>`: the `ProxyCommand` of every managed SSH entry. ssh starts it for each
//! connection to a computer, and it does three things, in this order:
//!
//! 1. It checks who started it, and what for (`guard.zig`): the parent must be `ssh`, and the
//!    settings `ssh -G` prints for the parent's own arguments must forward nothing of the Mac
//!    into the computer. A connection that fails the check is refused with the reason on its
//!    standard error, which ssh shows, and no connection to the computer is made.
//! 2. It asks the computer's helper for a connection to the computer's SSH server (`reach.zig`).
//! 3. It hands the connection to ssh. With `ProxyUseFdpass yes` ssh gave it a socket as its
//!    standard output, and the connection is passed over that, as one descriptor, after which
//!    `silo proxy` has nothing more to do and ends. Without it, `silo proxy` relays bytes between
//!    its standard input and output and the connection until either side ends.
//!
//! It keeps no state: one check for each connection.

const std = @import("std");
const io = @import("io");
const guard = @import("guard.zig");
const effective = @import("effective.zig");
const fdpass = @import("fdpass.zig");
const reach_mod = @import("reach.zig");
const procargs = @import("procargs.zig");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const Writer = std.Io.Writer;

pub const Fd = sys.Fd;
pub const Reach = reach_mod.Reach;

/// The ssh whose `-G` is read: the system's, whatever program started the connection.
pub const ssh_path = "/usr/bin/ssh";

/// The ssh that started `silo proxy`, as `procargs.zig` read it.
pub const Parent = struct {
    exec_path: []const u8,
    args: []const []const u8,
};

pub const Failure = union(enum) {
    /// Not started by ssh: nothing is checked, so nothing is handed over.
    not_ssh,
    /// The arguments of the parent could not be read.
    parent_unreadable,
    /// `ssh -G` failed, or said more than fits, or too slowly.
    check_failed,
    /// The settings forward something of the Mac into the computer.
    refused: Held,
    /// No helper answers for the computer.
    unreachable_computer,
    /// The helper answered with no connection.
    refused_by_helper,
    /// The connection could not be handed to ssh.
    handoff_failed,
    /// A relay failed on the way.
    relay_failed,
    out_of_memory,
};

/// A refusal with its words kept, for the buffer they were read from is gone by the time a
/// failure is said.
pub const Held = struct {
    reason: guard.Reason,
    key: [48]u8,
    key_len: u8,
    value: [128]u8,
    value_len: u8,

    fn of(r: guard.Refusal) Held {
        var h: Held = .{ .reason = r.reason, .key = undefined, .key_len = 0, .value = undefined, .value_len = 0 };
        h.key_len = @intCast(copyInto(&h.key, r.key));
        h.value_len = @intCast(copyInto(&h.value, r.value));
        return h;
    }

    pub fn refusal(self: *const Held) guard.Refusal {
        return .{ .reason = self.reason, .key = self.key[0..self.key_len], .value = self.value[0..self.value_len] };
    }
};

fn copyInto(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

/// A sentence for a failure, as ssh shows it on the terminal.
pub fn describe(w: *Writer, f: Failure) Writer.Error!void {
    switch (f) {
        .not_ssh => try w.writeAll("silo proxy is started by ssh, as the ProxyCommand of a Silo entry; it is not run by hand."),
        .parent_unreadable => try w.writeAll("the arguments of the ssh that started this proxy could not be read, so the connection is not allowed."),
        .check_failed => try w.writeAll("ssh could not say which settings this connection uses, so the connection is not allowed."),
        .refused => |*h| {
            try w.writeAll("connection refused: ");
            try guard.describe(w, h.refusal());
        },
        .unreachable_computer => try w.writeAll("no computer answers: it is not running, or its helper is gone."),
        .refused_by_helper => try w.writeAll("the computer's helper gave no connection to its SSH server."),
        .handoff_failed => try w.writeAll("the connection could not be handed to ssh."),
        .relay_failed => try w.writeAll("the connection to the computer broke."),
        .out_of_memory => try w.writeAll("out of memory."),
    }
}

/// What the proxy reads and writes: ssh's end of the pipe or socket it gave.
pub const Streams = struct {
    stdin: Fd = c.STDIN_FILENO,
    stdout: Fd = c.STDOUT_FILENO,
};

/// Ignores SIGPIPE, so that a write to a connection or a pipe that closed is an error to read,
/// not the end of the process.
pub fn ignoreSigpipe() void {
    var act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &act, null);
}

/// What the check says: the connection goes on, with these facts, or it ends with this failure.
pub const Checked = union(enum) {
    allowed: guard.Facts,
    failed: Failure,
};

/// The check alone: whether the connection of `parent` may go on, and what it will do.
pub fn check(gpa: std.mem.Allocator, parent: Parent, policy: guard.Policy) Checked {
    if (parent.args.len == 0) return .{ .failed = .not_ssh };
    if (!std.mem.eql(u8, procargs.baseName(parent.exec_path), "ssh")) return .{ .failed = .not_ssh };
    if (!std.mem.eql(u8, procargs.baseName(parent.args[0]), "ssh")) return .{ .failed = .not_ssh };
    const text = gpa.alloc(u8, settings_max) catch return .{ .failed = .out_of_memory };
    defer gpa.free(text);
    const out = effective.run(gpa, text, ssh_path, parent.args[1..]) catch |err| switch (err) {
        error.OutOfMemory => return .{ .failed = .out_of_memory },
        error.TooManyArguments, error.SpawnFailed, error.OutputTooLarge, error.TimedOut, error.Failed => return .{ .failed = .check_failed },
    };
    return switch (guard.judge(out, policy)) {
        .allowed => |facts| .{ .allowed = facts },
        .refused => |r| .{ .failed = .{ .refused = Held.of(r) } },
    };
}

/// The most `ssh -G` may print.
pub const settings_max = 128 * 1024;

/// Checks `parent`, connects to `computer`, and hands the connection to ssh. Null when it did.
pub fn serve(gpa: std.mem.Allocator, parent: Parent, computer: u64, reach: Reach, streams: Streams, policy: guard.Policy) ?Failure {
    ignoreSigpipe();
    const facts = switch (check(gpa, parent, policy)) {
        .allowed => |f| f,
        .failed => |f| return f,
    };
    const conn = reach.connect(computer) catch |err| switch (err) {
        error.Unreachable => return .unreachable_computer,
        error.Refused => return .refused_by_helper,
    };
    defer sys.close(conn);
    if (facts.fdpass) {
        fdpass.send(streams.stdout, conn) catch |err| switch (err) {
            error.Failed, error.NoDescriptor => return .handoff_failed,
        };
        return null;
    }
    relay(streams, conn) catch |err| switch (err) {
        error.RelayFailed => return .relay_failed,
    };
    return null;
}

/// The bytes held between one end and the other.
pub const chunk = 16 * 1024;
/// The most one write of a standard stream takes: a pipe takes a write of this size whole once
/// it is writable, so a write never waits for a reader that does not read.
const write_unit = 4096;

pub const RelayError = error{RelayFailed};

const Direction = struct {
    buf: [chunk]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    /// The source ended: nothing more is read.
    closed: bool = false,

    fn empty(self: *const Direction) bool {
        return self.start == self.end;
    }

    fn room(self: *const Direction) bool {
        return !self.closed and self.end == 0;
    }
};

/// One pass of a descriptor write that never waits: the bytes taken, 0 when it would wait.
fn writeSome(fd: Fd, bytes: []const u8) RelayError!usize {
    while (true) {
        const rc = c.write(fd, bytes.ptr, @min(bytes.len, write_unit));
        if (rc >= 0) return @intCast(rc);
        switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => return error.RelayFailed,
        }
    }
}

/// Copies between ssh's pipes and the connection, each direction through a buffer of `chunk`
/// bytes, until the connection ends and what it sent is written. A pipe that closes ends it at
/// once. The end of ssh's input shuts the connection's sending side, as a close would.
pub fn relay(streams: Streams, conn: Fd) RelayError!void {
    socket.setNonBlocking(conn) catch return error.RelayFailed;
    var up: Direction = .{};
    var down: Direction = .{};
    var shut = false;
    while (true) {
        // Up: from ssh's input to the connection. Down: from the connection to ssh's output.
        if (up.closed and up.empty() and !shut) {
            _ = c.shutdown(conn, c.SHUT.WR);
            shut = true;
        }
        if (down.closed and down.empty()) return;
        var fds: [4]socket.PollFd = undefined;
        var n: usize = 0;
        var up_in: ?usize = null;
        var up_out: ?usize = null;
        var down_in: ?usize = null;
        var down_out: ?usize = null;
        if (up.room()) {
            fds[n] = .{ .fd = streams.stdin, .events = socket.poll_in, .revents = 0 };
            up_in = n;
            n += 1;
        }
        if (!up.empty()) {
            fds[n] = .{ .fd = conn, .events = socket.poll_out, .revents = 0 };
            up_out = n;
            n += 1;
        }
        if (down.room()) {
            fds[n] = .{ .fd = conn, .events = socket.poll_in, .revents = 0 };
            down_in = n;
            n += 1;
        }
        if (!down.empty()) {
            fds[n] = .{ .fd = streams.stdout, .events = socket.poll_out, .revents = 0 };
            down_out = n;
            n += 1;
        }
        if (n == 0) return;
        _ = socket.pollMany(fds[0..n], -1) catch return error.RelayFailed;
        if (up_in) |i| if (fds[i].revents & socket.poll_readable != 0) {
            const got = sys.readSome(streams.stdin, &up.buf) catch return error.RelayFailed;
            if (got == 0) up.closed = true else up.end = got;
        };
        if (down_in) |i| if (fds[i].revents & socket.poll_readable != 0) {
            const got = (socket.recvSome(conn, &down.buf) catch return error.RelayFailed) orelse 0;
            if (got == 0) {
                // A would-block with no byte reads as 0 here too: only a readable socket was
                // asked, and a readable socket that gives 0 is at its end.
                down.closed = true;
            } else down.end = got;
        };
        if (up_out) |i| if (fds[i].revents & (socket.poll_out | socket.poll_err | socket.poll_hup) != 0) {
            const sent = socket.sendSome(conn, up.buf[up.start..up.end]) catch return error.RelayFailed;
            up.start += sent;
            if (up.start == up.end) {
                up.start = 0;
                up.end = 0;
            }
        };
        if (down_out) |i| if (fds[i].revents & (socket.poll_out | socket.poll_err | socket.poll_hup) != 0) {
            const put = try writeSome(streams.stdout, down.buf[down.start..down.end]);
            down.start += put;
            if (down.start == down.end) {
                down.start = 0;
                down.end = 0;
            }
        };
    }
}

const testing = std.testing;
const testdir = @import("testdir.zig");

fn pair() ![2]Fd {
    var fds: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.TestUnexpectedResult;
    return fds;
}

fn pipeFds() ![2]Fd {
    var fds: [2]Fd = undefined;
    if (c.pipe(&fds) != 0) return error.TestUnexpectedResult;
    return fds;
}

const RelayRun = struct {
    streams: Streams,
    conn: Fd,
    result: ?RelayError = null,
    ok: bool = false,

    fn run(self: *RelayRun) void {
        if (relay(self.streams, self.conn)) |_| {
            self.ok = true;
        } else |err| self.result = err;
    }
};

test "bytes go both ways between ssh's pipes and the connection, in order, and the end of one ends the other" {
    const in = try pipeFds(); // ssh writes in[1], the proxy reads in[0]
    const out = try pipeFds(); // the proxy writes out[1], ssh reads out[0]
    const link = try pair(); // the proxy holds link[0]; the computer is link[1]
    var run: RelayRun = .{ .streams = .{ .stdin = in[0], .stdout = out[1] }, .conn = link[0] };
    const t = try std.Thread.spawn(.{}, RelayRun.run, .{&run});

    // More than a buffer goes up, in order.
    var big: [chunk * 3 + 17]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 31);
    const writer = try std.Thread.spawn(.{}, struct {
        fn go(fd: Fd, bytes: []const u8) void {
            sys.writeAll(fd, bytes) catch {};
            sys.close(fd);
        }
    }.go, .{ in[1], &big });
    var got_up: [big.len]u8 = undefined;
    try testing.expectEqual(big.len, try sys.readFull(link[1], &got_up));
    try testing.expectEqualSlices(u8, &big, &got_up);
    writer.join();
    // ssh's input ended: the computer sees the end of its input.
    var one: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try sys.readFull(link[1], &one));

    // Down, over a buffer too.
    const sender = try std.Thread.spawn(.{}, struct {
        fn go(fd: Fd, bytes: []const u8) void {
            sys.writeAll(fd, bytes) catch {};
            sys.close(fd);
        }
    }.go, .{ link[1], &big });
    var got_down: [big.len]u8 = undefined;
    try testing.expectEqual(big.len, try sys.readFull(out[0], &got_down));
    try testing.expectEqualSlices(u8, &big, &got_down);
    sender.join();
    t.join();
    try testing.expect(run.ok);
    // Nothing is left to read of ssh's side.
    sys.close(out[1]);
    try testing.expectEqual(@as(usize, 0), try sys.readFull(out[0], &one));
    sys.close(out[0]);
    sys.close(in[0]);
    sys.close(link[0]);
}

test "a pipe that closes while the computer talks is an end, not a signal" {
    ignoreSigpipe();
    const in = try pipeFds();
    const out = try pipeFds();
    const link = try pair();
    var run: RelayRun = .{ .streams = .{ .stdin = in[0], .stdout = out[1] }, .conn = link[0] };
    // ssh is gone: nobody reads what the proxy writes.
    sys.close(out[0]);
    const t = try std.Thread.spawn(.{}, RelayRun.run, .{&run});
    try sys.writeAll(link[1], "data for nobody");
    t.join();
    try testing.expectEqual(@as(?RelayError, error.RelayFailed), run.result);
    sys.close(out[1]);
    sys.close(in[0]);
    sys.close(in[1]);
    sys.close(link[0]);
    sys.close(link[1]);
}

/// The ssh that is its own parent in these tests: arguments for `-G` against a file.
fn parentOf(cfg: []const u8, args: []const []const u8, storage: *[32][]const u8) Parent {
    storage[0] = "ssh";
    storage[1] = "-F";
    storage[2] = cfg;
    for (args, 0..) |a, i| storage[3 + i] = a;
    storage[3 + args.len] = "main";
    return .{ .exec_path = "/usr/bin/ssh", .args = storage[0 .. 4 + args.len] };
}

const config_text =
    \\Host main
    \\  ForwardAgent no
    \\  ForwardX11 no
    \\  ForwardX11Trusted no
    \\  ControlMaster no
    \\  ControlPath none
    \\  Tunnel no
    \\  ProxyUseFdpass yes
    \\
    \\Host plain
    \\  ProxyUseFdpass no
    \\
    \\Host *
    \\  SendEnv LANG LC_*
    \\
;

const Setup = struct {
    td: testdir.TestDir,
    cfg: [:0]const u8,
    cfg_buf: sys.PathBuf,

    fn make(self: *Setup, text: []const u8) !void {
        self.td = try testdir.make();
        errdefer self.td.remove();
        self.cfg = try sys.pathZ(&self.cfg_buf, "{s}/config", .{self.td.path()});
        const fd = try sys.open(self.cfg, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, text);
    }
};

const FixedReach = struct {
    fd: ?Fd,
    asked: u64 = 0,
    fn reach(self: *FixedReach) Reach {
        return .{ .ctx = self, .connect_fn = connect };
    }
    fn connect(ctx: *const anyopaque, computer: u64) reach_mod.Error!Fd {
        const self: *FixedReach = @ptrCast(@alignCast(@constCast(ctx)));
        self.asked = computer;
        return self.fd orelse error.Unreachable;
    }
};

test "an allowed connection hands its socket to ssh with the descriptor passed" {
    var setup: Setup = undefined;
    try setup.make(config_text);
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    const parent = parentOf(setup.cfg, &.{ "-L", "25555:127.0.0.1:22722" }, &storage);
    // ssh's end of the socket it gave as the proxy's output, and the computer's connection.
    const ssh_side = try pair();
    const computer = try pair();
    var fixed: FixedReach = .{ .fd = computer[0] };
    try testing.expect(serve(testing.allocator, parent, 42, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) == null);
    try testing.expectEqual(@as(u64, 42), fixed.asked);
    // The proxy closed its own copy; ssh receives the descriptor.
    const got = try fdpass.recv(ssh_side[0]);
    sys.close(ssh_side[0]);
    sys.close(ssh_side[1]);
    try sys.writeAll(computer[1], "SSH-2.0-test\r\n");
    var buf: [14]u8 = undefined;
    try testing.expectEqual(@as(usize, 14), try sys.readFull(got, &buf));
    try testing.expectEqualStrings("SSH-2.0-test\r\n", &buf);
    sys.close(got);
    sys.close(computer[1]);
}

const ServeRun = struct {
    parent: Parent,
    fixed: *FixedReach,
    streams: Streams,
    failure: ?Failure = null,

    fn go(self: *ServeRun) void {
        self.failure = serve(testing.allocator, self.parent, 5, self.fixed.reach(), self.streams, .{});
    }
};

test "without ProxyUseFdpass the connection is relayed until it ends" {
    var setup: Setup = undefined;
    try setup.make(config_text);
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    var parent = parentOf(setup.cfg, &.{}, &storage);
    // The host `plain` of the file sets ProxyUseFdpass no.
    storage[3] = "plain";
    parent.args = storage[0..4];
    const in = try pipeFds();
    const out = try pipeFds();
    const computer = try pair();
    var fixed: FixedReach = .{ .fd = computer[0] };
    var run: ServeRun = .{ .parent = parent, .fixed = &fixed, .streams = .{ .stdin = in[0], .stdout = out[1] } };
    const t = try std.Thread.spawn(.{}, ServeRun.go, .{&run});
    try sys.writeAll(in[1], "hello");
    var buf: [5]u8 = undefined;
    try testing.expectEqual(@as(usize, 5), try sys.readFull(computer[1], &buf));
    try testing.expectEqualStrings("hello", &buf);
    try sys.writeAll(computer[1], "world");
    try testing.expectEqual(@as(usize, 5), try sys.readFull(out[0], &buf));
    try testing.expectEqualStrings("world", &buf);
    sys.close(computer[1]);
    t.join();
    try testing.expect(run.failure == null);
    sys.close(in[0]);
    sys.close(in[1]);
    sys.close(out[0]);
    sys.close(out[1]);
}

test "a refused connection is never connected, and says why" {
    var setup: Setup = undefined;
    try setup.make(config_text);
    defer setup.td.remove();
    const cases = [_]struct { args: []const []const u8, reason: guard.Reason }{
        .{ .args = &.{"-A"}, .reason = .forward_agent },
        .{ .args = &.{"-X"}, .reason = .forward_x11 },
        .{ .args = &.{ "-R", "1080" }, .reason = .remote_forward },
        .{ .args = &.{ "-o", "ControlMaster=yes", "-S", "/tmp/m" }, .reason = .control_master },
        .{ .args = &.{ "-o", "SendEnv=AWS_*" }, .reason = .send_env },
    };
    for (cases) |case| {
        var storage: [32][]const u8 = undefined;
        const parent = parentOf(setup.cfg, case.args, &storage);
        const computer = try pair();
        var fixed: FixedReach = .{ .fd = computer[0] };
        const ssh_side = try pair();
        const failure = serve(testing.allocator, parent, 9, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
        switch (failure) {
            .refused => |*h| {
                try testing.expectEqual(case.reason, h.reason);
                var text: [512]u8 = undefined;
                var w: Writer = .fixed(&text);
                try describe(&w, failure);
                try testing.expect(std.mem.startsWith(u8, w.buffered(), "connection refused: "));
            },
            else => return error.TestUnexpectedResult,
        }
        // No connection was asked for, and nothing was passed to ssh.
        try testing.expectEqual(@as(u64, 0), fixed.asked);
        sys.close(ssh_side[1]);
        var one: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try sys.readFull(ssh_side[0], &one));
        sys.close(ssh_side[0]);
        sys.close(computer[0]);
        sys.close(computer[1]);
    }
}

test "a parent that is not ssh, or has no readable settings, is refused before anything runs" {
    var setup: Setup = undefined;
    try setup.make(config_text);
    defer setup.td.remove();
    const computer = try pair();
    defer sys.close(computer[0]);
    defer sys.close(computer[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    const not_ssh = [_]Parent{
        .{ .exec_path = "/bin/zsh", .args = &.{ "zsh", "-c", "silo proxy 1" } },
        .{ .exec_path = "/usr/bin/ssh", .args = &.{ "evil", "main" } },
        .{ .exec_path = "/tmp/ssh-wrapper", .args = &.{ "ssh", "main" } },
        .{ .exec_path = "/usr/bin/ssh", .args = &.{} },
        .{ .exec_path = "/usr/bin/sshd", .args = &.{ "sshd", "main" } },
    };
    for (not_ssh) |p| {
        const f = serve(testing.allocator, p, 1, fixed.reach(), .{ .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
        try testing.expect(f == .not_ssh);
    }
    // ssh says nothing of its settings for these.
    var storage: [32][]const u8 = undefined;
    var parent = parentOf(setup.cfg, &.{}, &storage);
    parent.args = &.{ "ssh", "-V" };
    const quiet = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    switch (quiet) {
        .refused => |*h| try testing.expectEqual(guard.Reason.missing_setting, h.reason),
        else => return error.TestUnexpectedResult,
    }
    parent.args = &.{ "ssh", "-o", "NoSuchOption=1", "main" };
    const broken = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(broken == .check_failed);
    try testing.expectEqual(@as(u64, 0), fixed.asked);
}

test "a computer that does not answer is a failure and nothing is passed" {
    var setup: Setup = undefined;
    try setup.make(config_text);
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    const parent = parentOf(setup.cfg, &.{}, &storage);
    var fixed: FixedReach = .{ .fd = null };
    const ssh_side = try pair();
    defer sys.close(ssh_side[0]);
    defer sys.close(ssh_side[1]);
    const f = serve(testing.allocator, parent, 3, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(f == .unreachable_computer);
}
