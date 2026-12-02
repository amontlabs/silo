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
const testconf = @import("testconf.zig");

const c = std.c;
const sys = io.sys;
const socket = io.socket;
const Writer = std.Io.Writer;

pub const Fd = sys.Fd;
pub const Reach = reach_mod.Reach;

/// An ssh: the program the system runs for it (`procargs.exePath`), its arguments, and the ssh
/// that started it, when one did. `-J` and `ProxyJump` run an `ssh -W` for each hop, and the ssh
/// above it is the one whose settings say what the whole connection forwards.
pub const Parent = struct {
    exe_path: []const u8,
    args: []const []const u8,
    outer: ?*const Parent = null,
};

/// The most ssh programs in a chain that are read: the one that started the proxy, and those that
/// jumped through it. A longer chain is not allowed.
pub const chain_max = 4;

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
    /// The parent is a jump hop (`-W`) and no ssh above it says what the outer connection forwards.
    stdio_without_outer,
    /// The ssh that connects is not a file of the system or the user that no one else can change.
    binary_untrusted,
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
    /// The refusal is of an ssh above the one that started the proxy.
    outer: bool = false,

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
            try w.writeAll(if (h.outer) "connection refused, in the ssh that jumped through this one: " else "connection refused: ");
            try guard.describe(w, h.refusal());
        },
        .unreachable_computer => try w.writeAll("no computer answers: it is not running, or its helper is gone."),
        .refused_by_helper => try w.writeAll("the computer's helper gave no connection to its SSH server."),
        .handoff_failed => try w.writeAll("the connection could not be handed to ssh."),
        .relay_failed => try w.writeAll("the connection to the computer broke."),
        .stdio_without_outer => try w.writeAll("this ssh only forwards its standard streams, as a jump does, and no ssh above it says what the outer connection forwards, so the connection is not allowed."),
        .binary_untrusted => try w.writeAll("the ssh that connects is not a file only the system or you can change, so its settings cannot be trusted and the connection is not allowed."),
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

/// Whether `path` names a program the settings can be asked of: given whole and absolute, a
/// regular file that is not a link, which only root or the user can write.
pub fn trustedBinary(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    var buf: sys.PathBuf = undefined;
    const z = sys.pathZ(&buf, "{s}", .{path}) catch return false;
    const info = sys.stat(z) catch return false;
    switch (info.kind) {
        .file => {},
        .directory, .socket, .symlink, .other => return false,
    }
    if (info.mode & 0o022 != 0) return false;
    return info.uid == 0 or info.uid == sys.geteuid();
}

/// The settings of one ssh of the chain, asked of that ssh itself: its own system settings file,
/// the one it was built to read, is what it prints.
fn checkOne(gpa: std.mem.Allocator, level: *const Parent, policy: guard.Policy) Checked {
    if (level.args.len == 0) return .{ .failed = .not_ssh };
    if (!std.mem.eql(u8, procargs.baseName(level.exe_path), "ssh")) return .{ .failed = .not_ssh };
    if (!std.mem.eql(u8, procargs.baseName(level.args[0]), "ssh")) return .{ .failed = .not_ssh };
    if (!trustedBinary(level.exe_path)) return .{ .failed = .binary_untrusted };
    var exe_buf: sys.PathBuf = undefined;
    const exe = sys.pathZ(&exe_buf, "{s}", .{level.exe_path}) catch return .{ .failed = .binary_untrusted };
    const text = gpa.alloc(u8, settings_max) catch return .{ .failed = .out_of_memory };
    defer gpa.free(text);
    const out = effective.run(gpa, text, exe, level.args[1..]) catch |err| switch (err) {
        error.OutOfMemory => return .{ .failed = .out_of_memory },
        error.TooManyArguments, error.SpawnFailed, error.OutputTooLarge, error.TimedOut, error.Failed => return .{ .failed = .check_failed },
    };
    return switch (guard.judge(out, policy)) {
        .allowed => |facts| .{ .allowed = facts },
        .refused => |r| .{ .failed = .{ .refused = Held.of(r) } },
    };
}

/// The check alone: whether the connection of `parent` may go on, and what it will do. The ssh
/// that started the proxy is checked against the computer asked for; every ssh above it, which
/// jumped through it, against all the rest, since what it forwards reaches the computer's own
/// `sshd` through this hop just the same. An ssh that only forwards its standard streams (`-W`)
/// with no ssh above it to say what it is for is not allowed.
pub fn check(gpa: std.mem.Allocator, parent: Parent, policy: guard.Policy) Checked {
    var facts: guard.Facts = undefined;
    var level: *const Parent = &parent;
    var depth: usize = 0;
    while (true) : (depth += 1) {
        if (depth >= chain_max) return .{ .failed = .stdio_without_outer };
        var level_policy = policy;
        if (depth > 0) level_policy.computer = null;
        switch (checkOne(gpa, level, level_policy)) {
            .allowed => |f| if (depth == 0) {
                facts = f;
            },
            .failed => |f| switch (f) {
                .refused => |held| {
                    var marked = held;
                    marked.outer = depth > 0;
                    return .{ .failed = .{ .refused = marked } };
                },
                else => return .{ .failed = f },
            },
        }
        if (level.outer) |above| {
            level = above;
            continue;
        }
        if (hasStdioForward(level.args)) return .{ .failed = .stdio_without_outer };
        return .{ .allowed = facts };
    }
}

/// The most `ssh -G` may print.
pub const settings_max = 128 * 1024;

/// Checks `parent`, connects to `computer`, and hands the connection to ssh. Null when it did.
/// The caller sets the process to ignore SIGPIPE before a relay, where a write to ssh's pipe that
/// closed is an error to read; no signal state is changed here.
pub fn serve(gpa: std.mem.Allocator, parent: Parent, computer: u64, reach: Reach, streams: Streams, policy: guard.Policy) ?Failure {
    var asked = policy;
    asked.computer = computer;
    const facts = switch (check(gpa, parent, asked)) {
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

/// The short options of ssh that take an argument.
const options_with_argument = "bBcDEeFIiJLlmOoPpQRSWw";

/// Whether the arguments of an ssh ask it to forward its standard input and output (`-W`), as
/// ssh does for each hop of a jump (`-J`, `ProxyJump`). Read as ssh reads them: options may be
/// joined (`-nNW`), their argument may follow or be joined, the first word that is no option is
/// the host, options go on after the host, and the next word that is none begins the command.
pub fn hasStdioForward(args: []const []const u8) bool {
    var host_seen = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) return false;
        if (a.len < 2 or a[0] != '-') {
            if (host_seen) return false;
            host_seen = true;
            continue;
        }
        var j: usize = 1;
        while (j < a.len) : (j += 1) {
            const ch = a[j];
            if (std.mem.indexOfScalar(u8, options_with_argument, ch) == null) continue;
            if (ch == 'W') return true;
            // The rest of the word is the argument, or else the next word is.
            if (j + 1 == a.len) i += 1;
            break;
        }
    }
    return false;
}

/// The bytes held between one end and the other.
pub const chunk = 16 * 1024;
/// The most one write of a standard stream takes. A pipe that `poll` calls writable has room for
/// `PIPE_BUF` bytes, which is as little as 512 on a Mac, and a write of that size or less is taken
/// whole, so a write never waits for a reader that does not read.
const write_unit = 512;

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
/// bytes, until the connection ends and what it sent is written. ssh's output closing ends it at
/// once. The end of ssh's input shuts the connection's sending side, as a close would; a
/// connection that stops reading ends only the way up, and the way down is written to its end.
pub fn relay(streams: Streams, conn: Fd) RelayError!void {
    socket.setNonBlocking(conn) catch return error.RelayFailed;
    // A write to a socket whose peer is gone is an error here, not a signal.
    fdpass.noSigpipe(conn);
    fdpass.noSigpipe(streams.stdout);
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
            if (socket.sendSome(conn, up.buf[up.start..up.end])) |sent| {
                up.start += sent;
                if (up.start == up.end) {
                    up.start = 0;
                    up.end = 0;
                }
            } else |err| switch (err) {
                // The computer reads no more. What it still sends is written to ssh all the
                // same, and what ssh sends after this is dropped.
                error.SendFailed => {
                    up.start = 0;
                    up.end = 0;
                    up.closed = true;
                    shut = true;
                },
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

/// SIGPIPE ignored while a test runs, and as it was after: a pipe whose reader is gone is an error
/// to read for the relay, and no signal state is left behind.
const IgnoredSigpipe = struct {
    old: std.posix.Sigaction,

    fn set() IgnoredSigpipe {
        var act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(.PIPE, &act, &old);
        return .{ .old = old };
    }

    fn restore(self: *IgnoredSigpipe) void {
        std.posix.sigaction(.PIPE, &self.old, null);
    }
};

test "a pipe that closes while the computer talks is an end, not a signal" {
    var ignored = IgnoredSigpipe.set();
    defer ignored.restore();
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

test "a computer that stops reading still has what it sent written to ssh" {
    const in = try pipeFds();
    const out = try pipeFds();
    const link = try pair();
    var run: RelayRun = .{ .streams = .{ .stdin = in[0], .stdout = out[1] }, .conn = link[0] };
    // The computer reads nothing more: what ssh sends fails to be written.
    try testing.expectEqual(@as(c_int, 0), c.shutdown(link[1], c.SHUT.RD));
    const t = try std.Thread.spawn(.{}, RelayRun.run, .{&run});
    try sys.writeAll(in[1], "dropped on the way up");
    // A reply of more than a pipe's room, which reaches ssh whole although the way up failed.
    var big: [chunk + 1000]u8 = undefined;
    for (&big, 0..) |*b, i| b.* = @truncate(i *% 7);
    const sender = try std.Thread.spawn(.{}, struct {
        fn go(fd: Fd, bytes: []const u8) void {
            sys.writeAll(fd, bytes) catch {};
            sys.close(fd);
        }
    }.go, .{ link[1], &big });
    var got: [big.len]u8 = undefined;
    try testing.expectEqual(big.len, try sys.readFull(out[0], &got));
    try testing.expectEqualSlices(u8, &big, &got);
    sender.join();
    sys.close(in[1]);
    t.join();
    try testing.expect(run.ok);
    sys.close(in[0]);
    sys.close(out[0]);
    sys.close(out[1]);
    sys.close(link[0]);
}

/// The ssh that is its own parent in these tests: arguments for `-G` against a file.
fn parentOf(cfg: []const u8, args: []const []const u8, storage: *[32][]const u8) Parent {
    storage[0] = "ssh";
    storage[1] = "-F";
    storage[2] = cfg;
    for (args, 0..) |a, i| storage[3 + i] = a;
    storage[3 + args.len] = "main";
    return .{ .exe_path = "/usr/bin/ssh", .args = storage[0 .. 4 + args.len] };
}

const Setup = struct {
    td: testdir.TestDir,
    cfg: [:0]const u8,
    cfg_buf: sys.PathBuf,

    /// The user's settings with the entry `main` of `computer`, and `after`.
    fn make(self: *Setup, computer: u64, after: []const u8) !void {
        self.td = try testdir.make();
        errdefer self.td.remove();
        self.cfg = try testconf.write(&self.td, &self.cfg_buf, computer, after);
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
    try setup.make(42, "");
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
    try setup.make(5, "");
    defer setup.td.remove();
    var storage: [32][]const u8 = undefined;
    const parent = parentOf(setup.cfg, &.{ "-o", "ProxyUseFdpass=no" }, &storage);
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
    try setup.make(9, "");
    defer setup.td.remove();
    const cases = [_]struct { args: []const []const u8, reason: guard.Reason }{
        .{ .args = &.{"-A"}, .reason = .forward_agent },
        .{ .args = &.{"-X"}, .reason = .forward_x11 },
        .{ .args = &.{ "-R", "1080" }, .reason = .remote_forward },
        .{ .args = &.{ "-o", "ControlMaster=yes", "-S", "/tmp/m" }, .reason = .control_master },
        .{ .args = &.{ "-o", "SendEnv=AWS_*" }, .reason = .send_env },
        .{ .args = &.{ "-o", "EnableEscapeCommandline=yes" }, .reason = .escape_commandline },
        .{ .args = &.{ "-o", "KbdInteractiveAuthentication=yes" }, .reason = .keyboard_login },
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
    try setup.make(1, "");
    defer setup.td.remove();
    const computer = try pair();
    defer sys.close(computer[0]);
    defer sys.close(computer[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    const not_ssh = [_]Parent{
        .{ .exe_path = "/bin/zsh", .args = &.{ "zsh", "-c", "silo proxy 1" } },
        .{ .exe_path = "/usr/bin/ssh", .args = &.{ "evil", "main" } },
        .{ .exe_path = "/tmp/ssh-wrapper", .args = &.{ "ssh", "main" } },
        .{ .exe_path = "/usr/bin/ssh", .args = &.{} },
        .{ .exe_path = "/usr/bin/sshd", .args = &.{ "sshd", "main" } },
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
    try setup.make(3, "");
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

test "the arguments that ask ssh to forward its standard streams are found as ssh reads them" {
    const yes = [_][]const []const u8{
        &.{ "ssh", "-W", "h:1", "main" },
        &.{ "ssh", "-Wh:1", "main" },
        &.{ "ssh", "-nNW", "h:1", "main" },
        &.{ "ssh", "-nNWh:1", "main" },
        &.{ "ssh", "main", "-W", "h:1" },
        &.{ "ssh", "-o", "X=y", "-W", "h:1", "main" },
        &.{ "ssh", "-F", "cfg", "-l", "u", "-W", "[::1]:22", "main" },
    };
    for (yes) |args| try testing.expect(hasStdioForward(args));
    const no = [_][]const []const u8{
        &.{ "ssh", "main" },
        &.{ "ssh", "-L", "1:h:2", "main" },
        // The word after `-o` or `-F` is that option's value.
        &.{ "ssh", "-o", "-W", "main" },
        &.{ "ssh", "-F", "-W", "main" },
        &.{ "ssh", "-oW", "main" },
        // After the host, a word that is no option begins the command.
        &.{ "ssh", "main", "echo", "-W" },
        &.{ "ssh", "--", "-W", "main" },
        &.{ "ssh", "-L1:h:2", "main" },
        &.{ "ssh", "-vvv", "main" },
    };
    for (no) |args| try testing.expect(!hasStdioForward(args));
}

test "a jump hop, which forwards standard streams, is checked with the ssh that jumped" {
    const after =
        \\Host localhost
        \\  StrictHostKeyChecking yes
        \\  PasswordAuthentication no
        \\  KbdInteractiveAuthentication no
        \\  PreferredAuthentications publickey
        \\  IdentityAgent none
        \\  GSSAPIDelegateCredentials no
        \\  EnableEscapeCommandline no
        \\
    ;
    var setup: Setup = undefined;
    try setup.make(1, after);
    defer setup.td.remove();
    const computer = try pair();
    defer sys.close(computer[1]);
    const ssh_side = try pair();
    defer sys.close(ssh_side[0]);
    defer sys.close(ssh_side[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };

    var inner_storage: [32][]const u8 = undefined;
    var inner = parentOf(setup.cfg, &.{ "-W", "localhost:22" }, &inner_storage);

    // No ssh jumped: nothing says who the outer connection forwards for.
    const alone = serve(testing.allocator, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(alone == .stdio_without_outer);
    try testing.expectEqual(@as(u64, 0), fixed.asked);

    // `ssh -J main -A -R 1080 localhost`: the outer ssh forwards the agent and a remote port to
    // the computer's own sshd, through this hop.
    const hostile_args = [_][]const u8{ "ssh", "-F", setup.cfg, "-J", "main", "-A", "-R", "1080", "localhost" };
    const hostile: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &hostile_args };
    inner.outer = &hostile;
    const refused = serve(testing.allocator, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    switch (refused) {
        .refused => |*h| {
            try testing.expect(h.outer);
            // ssh prints the remote forward and the agent in its own order.
            try testing.expect(h.reason == .forward_agent or h.reason == .remote_forward);
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 0), fixed.asked);

    // The same with only a remote forward, and with a sign-in the computer could ask for.
    const reverse_args = [_][]const u8{ "ssh", "-F", setup.cfg, "-J", "main", "-R", "1080", "localhost" };
    const reverse: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &reverse_args };
    inner.outer = &reverse;
    try testing.expect(serve(testing.allocator, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) != null);
    const weak_args = [_][]const u8{ "ssh", "-F", setup.cfg, "-J", "main", "-o", "KbdInteractiveAuthentication=yes", "localhost" };
    const weak: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &weak_args };
    inner.outer = &weak;
    try testing.expect(serve(testing.allocator, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) != null);
    // An outer that is no ssh is no one to vouch.
    const shell: Parent = .{ .exe_path = "/bin/sh", .args = &.{ "sh", "-c", "ssh -J main localhost" } };
    inner.outer = &shell;
    try testing.expect(serve(testing.allocator, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) != null);

    // An outer that forwards only what is allowed lets the hop through.
    const clean_args = [_][]const u8{ "ssh", "-F", setup.cfg, "-J", "main", "-L", "1:h:2", "localhost" };
    const clean: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &clean_args };
    inner.outer = &clean;
    try testing.expect(serve(testing.allocator, inner, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) == null);
    try testing.expectEqual(@as(u64, 1), fixed.asked);
    const got = try fdpass.recv(ssh_side[0]);
    sys.close(got);
}

test "an outer ssh above a parent that is no jump is checked too" {
    var setup: Setup = undefined;
    try setup.make(1, "");
    defer setup.td.remove();
    const computer = try pair();
    defer sys.close(computer[1]);
    const ssh_side = try pair();
    defer sys.close(ssh_side[0]);
    defer sys.close(ssh_side[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    var storage: [32][]const u8 = undefined;
    var parent = parentOf(setup.cfg, &.{}, &storage);
    const hostile_args = [_][]const u8{ "ssh", "-F", setup.cfg, "-A", "other" };
    const hostile: Parent = .{ .exe_path = "/usr/bin/ssh", .args = &hostile_args };
    parent.outer = &hostile;
    const f = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(f == .refused);
    sys.close(computer[0]);
}

/// A program named `ssh` in `dir` that prints `settings` whatever it is given.
fn fakeSsh(dir: [:0]const u8, settings: []const u8, mode: u32, out: *sys.PathBuf) ![:0]const u8 {
    const path = try sys.pathZ(out, "{s}/ssh", .{dir});
    {
        const fd = try sys.open(path, .write_create);
        defer sys.close(fd);
        try sys.writeAll(fd, "#!/bin/sh\ncat <<'END'\n");
        try sys.writeAll(fd, settings);
        try sys.writeAll(fd, "END\n");
    }
    try sys.chmod(path, @intCast(mode));
    return path;
}

const good_settings =
    \\hostname main
    \\forwardagent no
    \\forwardx11 no
    \\forwardx11trusted no
    \\tunnel false
    \\controlmaster false
    \\proxyusefdpass yes
    \\passwordauthentication no
    \\kbdinteractiveauthentication no
    \\preferredauthentications publickey
    \\stricthostkeychecking true
    \\gssapidelegatecredentials no
    \\identityagent none
    \\enableescapecommandline no
    \\proxycommand "/usr/local/bin/silo" proxy 1
    \\
;

test "the settings are asked of the ssh that connects, not of the system's" {
    var td = try testdir.make();
    defer td.remove();
    const computer = try pair();
    // The computer has hung up, and ssh's input is closed: a relay would end at once.
    sys.close(computer[1]);
    const in = try pipeFds();
    sys.close(in[1]);
    defer sys.close(in[0]);
    const ssh_side = try pair();
    defer sys.close(ssh_side[0]);
    defer sys.close(ssh_side[1]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    const args = [_][]const u8{ "ssh", "main" };

    // A program that is the user's own, and says what it forwards: that is what is read.
    var path_buf: sys.PathBuf = undefined;
    const evil = try fakeSsh(td.path(), good_settings ++ "remoteforward 1080 [socks]:0\n", 0o755, &path_buf);
    const parent: Parent = .{ .exe_path = evil, .args = &args };
    const refused = serve(testing.allocator, parent, 1, fixed.reach(), .{ .stdin = in[0], .stdout = ssh_side[1] }, .{}) orelse return error.TestUnexpectedResult;
    switch (refused) {
        .refused => |*h| try testing.expectEqual(guard.Reason.remote_forward, h.reason),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 0), fixed.asked);

    // The same program, saying nothing wrong, is allowed.
    const fine = try fakeSsh(td.path(), good_settings, 0o755, &path_buf);
    try testing.expect(serve(testing.allocator, .{ .exe_path = fine, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = ssh_side[1] }, .{}) == null);
    sys.close(try fdpass.recv(ssh_side[0]));
}

test "an ssh that cannot be trusted is not asked, and the connection is refused" {
    var td = try testdir.make();
    defer td.remove();
    const computer = try pair();
    defer sys.close(computer[0]);
    // The computer has hung up, and ssh's input is closed: a relay would end at once.
    sys.close(computer[1]);
    const in = try pipeFds();
    sys.close(in[1]);
    defer sys.close(in[0]);
    var fixed: FixedReach = .{ .fd = computer[0] };
    const args = [_][]const u8{ "ssh", "main" };
    var path_buf: sys.PathBuf = undefined;

    // Group or others can write it.
    for ([_]u32{ 0o775, 0o757, 0o777, 0o722 }) |mode| {
        const loose = try fakeSsh(td.path(), good_settings, mode, &path_buf);
        const f = serve(testing.allocator, .{ .exe_path = loose, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
        try testing.expect(f == .binary_untrusted);
    }
    // Not there, not absolute, a link, a directory.
    const absent = [_][]const u8{ "/nonexistent/dir/ssh", "ssh", "./ssh", "/usr/bin/../bin/ssh" };
    for (absent) |p| {
        const f = serve(testing.allocator, .{ .exe_path = p, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
        try testing.expect(f == .binary_untrusted);
    }
    const link = try sys.pathZ(&path_buf, "{s}/ssh", .{td.path()});
    try sys.unlink(link);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink("/usr/bin/ssh", link.ptr));
    const linked = serve(testing.allocator, .{ .exe_path = link, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(linked == .binary_untrusted);
    try sys.unlink(link);
    var dir_buf: sys.PathBuf = undefined;
    const dir_named_ssh = try sys.pathZ(&dir_buf, "{s}/ssh", .{td.path()});
    try sys.mkdirPrivate(dir_named_ssh);
    const dir_f = serve(testing.allocator, .{ .exe_path = dir_named_ssh, .args = &args }, 1, fixed.reach(), .{ .stdin = in[0], .stdout = computer[0] }, .{}) orelse return error.TestUnexpectedResult;
    try testing.expect(dir_f == .binary_untrusted);
    try testing.expectEqual(@as(u64, 0), fixed.asked);
}

/// An option of an ssh command line of the chain model, and whether the chain must be refused for it.
const Atom = struct {
    args: []const []const u8,
    refused: bool,
    /// ssh clears the forwards of a command line that has `-W`, so one there is harmless.
    cleared_by_stdio: bool = false,
};

const chain_atoms = [_]Atom{
    .{ .args = &.{ "-L", "1:h:2" }, .refused = false },
    .{ .args = &.{ "-D", "25557" }, .refused = false },
    .{ .args = &.{"-N"}, .refused = false },
    .{ .args = &.{"-v"}, .refused = false },
    .{ .args = &.{ "-o", "SendEnv=GIT_PROTOCOL" }, .refused = false },
    .{ .args = &.{"-A"}, .refused = true },
    .{ .args = &.{ "-R", "1080" }, .refused = true, .cleared_by_stdio = true },
    .{ .args = &.{"-M"}, .refused = true },
    .{ .args = &.{ "-o", "SendEnv=FOO" }, .refused = true },
    .{ .args = &.{ "-o", "KbdInteractiveAuthentication=yes" }, .refused = true },
};

test "model: a connection through jumps is allowed exactly when every ssh of the chain is, and a bare hop never is" {
    const after =
        \\Host localhost
        \\  StrictHostKeyChecking yes
        \\  PasswordAuthentication no
        \\  KbdInteractiveAuthentication no
        \\  PreferredAuthentications publickey
        \\  IdentityAgent none
        \\  GSSAPIDelegateCredentials no
        \\  EnableEscapeCommandline no
        \\
    ;
    var setup: Setup = undefined;
    try setup.make(1, after);
    defer setup.td.remove();
    var prng = std.Random.DefaultPrng.init(0xc4a1);
    const random = prng.random();
    var allowed: usize = 0;
    var refused: usize = 0;
    for (0..60) |_| {
        // The chain: the ssh that started the proxy, and 0 to 2 that jumped.
        var storages: [3][40][]const u8 = undefined;
        var parents: [3]Parent = undefined;
        var model_refused = false;
        const outers = random.uintLessThan(usize, 3);
        for (0..outers + 1) |level| {
            var n: usize = 0;
            const st = &storages[level];
            st[n] = "ssh";
            st[n + 1] = "-F";
            st[n + 2] = setup.cfg;
            n += 3;
            // Each level but the last of the chain is the hop of one above it, and forwards its
            // standard streams.
            if (level < outers) {
                st[n] = "-W";
                st[n + 1] = "localhost:22";
                n += 2;
            }
            for (0..random.uintLessThan(usize, 3)) |_| {
                const atom = chain_atoms[random.uintLessThan(usize, chain_atoms.len)];
                for (atom.args) |a| {
                    st[n] = a;
                    n += 1;
                }
                if (atom.refused and !(atom.cleared_by_stdio and level < outers)) model_refused = true;
            }
            st[n] = if (level == 0) "main" else "localhost";
            n += 1;
            parents[level] = .{ .exe_path = "/usr/bin/ssh", .args = st[0..n] };
        }
        for (0..outers) |level| parents[level].outer = &parents[level + 1];
        // The outermost ssh may also be a hop with nothing above it.
        const bare = random.boolean();
        if (bare) {
            const last = &storages[outers];
            var n = parents[outers].args.len;
            last[n] = "-W";
            last[n + 1] = "localhost:22";
            n += 2;
            // The host stays where it was: options go on after it.
            parents[outers].args = last[0..n];
            model_refused = true;
        }
        const computer = try pair();
        const ssh_side = try pair();
        var fixed: FixedReach = .{ .fd = computer[0] };
        const failure = serve(testing.allocator, parents[0], 1, fixed.reach(), .{ .stdout = ssh_side[1] }, .{});
        if ((failure != null) != model_refused) {
            for (parents[0 .. outers + 1]) |p| std.debug.print("{any}\n  ", .{p.args});
            std.debug.print("failure {any}, model refuses {}\n", .{ failure, model_refused });
            return error.TestUnexpectedResult;
        }
        if (failure == null) {
            allowed += 1;
            sys.close(try fdpass.recv(ssh_side[0]));
        } else {
            refused += 1;
            try testing.expectEqual(@as(u64, 0), fixed.asked);
        }
        sys.close(ssh_side[0]);
        sys.close(ssh_side[1]);
        sys.close(computer[1]);
        if (failure != null) sys.close(computer[0]);
    }
    try testing.expect(allowed > 5);
    try testing.expect(refused > 5);
}
