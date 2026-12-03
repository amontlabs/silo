//! The way from `silo proxy` to a computer's SSH server. A computer's helper listens on a Unix
//! socket of the data directory (`run/helpers/c<id>.sock`). `silo proxy` sends it one line,
//! `{"connect":{"port":22}}`, and the helper answers with one byte and the descriptor of its
//! connection to the computer's SSH server, passed over the socket (`SCM_RIGHTS`). No port of
//! the Mac listens for SSH. What a helper answers that is not a descriptor is a refusal.

const std = @import("std");
const io = @import("io");
const fdpass = @import("fdpass.zig");

const sys = io.sys;
const socket = io.socket;

pub const Fd = sys.Fd;

/// How long `silo proxy` waits for the helper to answer: the computer may be starting.
pub const answer_ms = 30_000;

pub const Error = error{
    /// No helper answers: the computer is not running, or its helper is gone.
    Unreachable,
    /// The helper answered with no connection.
    Refused,
};

/// Something that gives a connection to the SSH server of a computer.
pub const Reach = struct {
    ctx: *const anyopaque,
    connect_fn: *const fn (ctx: *const anyopaque, computer: u64) Error!Fd,

    pub fn connect(self: Reach, computer: u64) Error!Fd {
        return self.connect_fn(self.ctx, computer);
    }
};

/// The helpers of the computers of one data directory.
pub const Helpers = struct {
    data_dir: []const u8,

    pub fn reach(self: *const Helpers) Reach {
        return .{ .ctx = self, .connect_fn = connect };
    }

    fn connect(ctx: *const anyopaque, computer: u64) Error!Fd {
        const self: *const Helpers = @ptrCast(@alignCast(ctx));
        var path_buf: [socket.path_len_max + 1]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/run/helpers/c{d}.sock", .{ self.data_dir, computer }) catch return error.Unreachable;
        const sock = socket.connect(path) catch |err| switch (err) {
            error.SocketPathTooLong, error.EngineUnreachable => return error.Unreachable,
        };
        defer sys.close(sock);
        // The helper is the user's: another user's socket is never written to.
        if (!socket.peerIs(sock, sys.geteuid())) return error.Unreachable;
        socket.sendAll(sock, request) catch |err| switch (err) {
            error.SendFailed => return error.Unreachable,
        };
        const ready = socket.pollReadable(sock, answer_ms) catch |err| switch (err) {
            error.PollFailed, error.InvalidTimeout => return error.Unreachable,
        };
        if (!ready) return error.Unreachable;
        return fdpass.recv(sock) catch |err| switch (err) {
            error.Failed => error.Unreachable,
            error.NoDescriptor => error.Refused,
        };
    }
};

/// What `silo proxy` asks.
pub const request = "{\"connect\":{\"port\":22}}\n";

const testing = std.testing;
const testdir = @import("testdir.zig");
const c = std.c;

/// A helper of one computer for a test: it answers each request with the descriptor given, or
/// with a byte and nothing else.
pub const FakeHelper = struct {
    listen_fd: Fd,
    /// What it sends: the descriptor, or none.
    give: ?Fd,
    /// The line it read.
    got: [64]u8 = undefined,
    got_len: usize = 0,
    thread: ?std.Thread = null,

    pub fn start(self: *FakeHelper, path: []const u8) !void {
        self.listen_fd = try socket.listen(path);
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *FakeHelper) void {
        const conn = (socket.acceptNext(self.listen_fd) catch return) orelse blk: {
            _ = socket.pollReadable(self.listen_fd, 5000) catch return;
            break :blk (socket.acceptNext(self.listen_fd) catch return) orelse return;
        };
        defer sys.close(conn);
        const n = sys.readSome(conn, &self.got) catch return;
        self.got_len = n;
        if (self.give) |fd| {
            fdpass.send(conn, fd) catch return;
        } else {
            sys.writeAll(conn, "x") catch return;
        }
    }

    pub fn finish(self: *FakeHelper) void {
        if (self.thread) |t| t.join();
        sys.close(self.listen_fd);
    }
};

test "a helper that passes its connection gives it, and is asked for port 22" {
    var td = try testdir.make();
    defer td.remove();
    var run_buf: sys.PathBuf = undefined;
    const run_dir = try sys.pathZ(&run_buf, "{s}/run", .{td.path()});
    try sys.mkdirPrivate(run_dir);
    var helpers_buf: sys.PathBuf = undefined;
    const helpers_dir = try sys.pathZ(&helpers_buf, "{s}/helpers", .{run_dir});
    try sys.mkdirPrivate(helpers_dir);
    var sock_buf: sys.PathBuf = undefined;
    const sock_path = try sys.pathZ(&sock_buf, "{s}/c7.sock", .{helpers_dir});

    var ends: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends));
    defer sys.close(ends[0]);
    var helper: FakeHelper = .{ .listen_fd = -1, .give = ends[1] };
    try helper.start(sock_path);
    defer helper.finish();

    const helpers: Helpers = .{ .data_dir = td.path() };
    const got = try helpers.reach().connect(7);
    defer sys.close(got);
    sys.close(ends[1]);
    try sys.writeAll(ends[0], "ssh");
    var buf: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), try sys.readFull(got, &buf));
    try testing.expectEqualStrings("ssh", &buf);
    helper.thread.?.join();
    helper.thread = null;
    try testing.expectEqualStrings(request, helper.got[0..helper.got_len]);
}

test "a helper that gives no connection, and no helper, are refused" {
    var td = try testdir.make();
    defer td.remove();
    var run_buf: sys.PathBuf = undefined;
    const run_dir = try sys.pathZ(&run_buf, "{s}/run", .{td.path()});
    try sys.mkdirPrivate(run_dir);
    var helpers_buf: sys.PathBuf = undefined;
    const helpers_dir = try sys.pathZ(&helpers_buf, "{s}/helpers", .{run_dir});
    try sys.mkdirPrivate(helpers_dir);
    var sock_buf: sys.PathBuf = undefined;
    const sock_path = try sys.pathZ(&sock_buf, "{s}/c3.sock", .{helpers_dir});
    const helpers: Helpers = .{ .data_dir = td.path() };
    try testing.expectError(error.Unreachable, helpers.reach().connect(3));
    var helper: FakeHelper = .{ .listen_fd = -1, .give = null };
    try helper.start(sock_path);
    defer helper.finish();
    try testing.expectError(error.Refused, helpers.reach().connect(3));
    try testing.expectError(error.Unreachable, helpers.reach().connect(4));
}
