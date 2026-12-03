//! The engine's line to a computer's helper: a Unix socket of the data directory,
//! `{data}/h/<hex16>.sock`, that only the user who runs the helper may use.
//!
//! - **One frame, one line.** Each command and each reply is one JSON object on one line, at most
//!   `frame_max` bytes with its newline; its one key names it and its value holds its fields, as
//!   `{"apply_policy":{"epoch":3,"mode":"limited","hosts":["example.com"]}}` or `{"pause":{}}`.
//!   A longer frame ends the connection. The plain line `shutdown` is `stop`, answered `ok`, for
//!   the scripts that stop a helper by hand (`vm/image/prep-base.sh`).
//! - **The user's own.** A connection is served only when its peer is the helper's own user, as
//!   the kernel knows it (`getpeereid`): nothing of another user's frame is read.
//! - **Secrets wiped.** `attach_secret` carries a secret's value, so every byte that held a frame
//!   (the receive buffer, the parser's scratch, the client's send buffer) is wiped once the frame
//!   is handled, and on every way out.
//! - **No signal.** A write to a peer that left is an error (`SO_NOSIGPIPE`, `MSG_NOSIGNAL`),
//!   never SIGPIPE.
//! - **SSH's way in.** `{"connect":{"port":22}}` is answered with one byte and, when the helper
//!   gives one, the descriptor of its new connection to that port of the computer, passed over the
//!   socket (`SCM_RIGHTS`); one byte with no descriptor is a refusal. That ends the connection.
//!
//! Nothing here allocates: a connection's buffers are the caller's `Session` or `Client`.

const std = @import("std");
const io = @import("io");
const lease = @import("lease.zig");
const secrets = @import("secrets.zig");

const c = std.c;
const sys = io.sys;
const socket = io.socket;

pub const Fd = sys.Fd;

/// The longest frame, its newline included.
pub const frame_max = 64 * 1024;
/// The parser's scratch for one frame: the strings it unescapes and the lists it builds.
pub const scratch_size = 4 * frame_max;
/// The longest path a Unix socket takes on macOS: `sun_path` is 104 bytes with its NUL.
pub const socket_path_max = 103;
/// The longest link a `open_port` names, and the longest directory a `fork` names.
pub const text_max = 4096;

/// The helper socket of computer `computer`: `{data_dir}/h/<hex16>.sock`. A path longer than a
/// Unix socket takes is refused, never cut.
pub fn socketPath(buf: *[socket_path_max + 1]u8, data_dir: []const u8, computer: u64) error{PathTooLong}![:0]const u8 {
    const dir = "/h/";
    const ext = ".sock";
    const len = data_dir.len + dir.len + 16 + ext.len;
    if (len > socket_path_max) return error.PathTooLong;
    @memcpy(buf[0..data_dir.len], data_dir);
    @memcpy(buf[data_dir.len..][0..dir.len], dir);
    lease.hex16(buf[data_dir.len + dir.len ..][0..16], computer);
    @memcpy(buf[len - ext.len .. len], ext);
    buf[len] = 0;
    return buf[0..len :0];
}

pub const ApplyPolicy = struct {
    epoch: u64,
    mode: lease.Mode,
    hosts: []const []const u8 = &.{},

    /// The policy it names; null when a host is not a host name or there are too many.
    pub fn policy(a: *const ApplyPolicy) ?lease.Policy {
        var p: lease.Policy = .{ .epoch = a.epoch, .mode = a.mode };
        for (a.hosts) |h| p.hosts.add(h) catch return null;
        return p;
    }
};

pub const AttachSecret = struct {
    id: u64,
    hosts: []const []const u8 = &.{},
    /// The secret's value: it lives only while the command is handled, and is wiped after.
    value: []const u8,
};

pub const SecretId = struct { id: u64 };

/// What the engine asks a helper. The slices of a command point into the frame, which is wiped
/// once it is handled: a handler copies what it keeps.
pub const Command = union(enum) {
    apply_policy: ApplyPolicy,
    attach_secret: AttachSecret,
    detach_secret: SecretId,
    wipe_secret: SecretId,
    pause: void,
    @"resume": void,
    checkpoint: struct { id: u64 },
    restore: struct { checkpoint_id: u64 },
    fork: struct { target_id: u64, dest_dir: []const u8 },
    open_port: struct { port_id: u64, link_url: []const u8 },
    close_port: struct { port_id: u64 },
    stop: void,
    status: void,
    ping: void,
    /// Answered with a descriptor, not a reply (`connect_fn`).
    connect: struct { port: u16 },

    /// Whether every field is in its bounds: hosts that are host names and not too many, a
    /// secret id and value, a path and a link with no control byte.
    pub fn valid(cmd: *const Command) bool {
        return switch (cmd.*) {
            .apply_policy => |a| a.policy() != null,
            .attach_secret => |a| a.id != 0 and a.value.len <= secrets.value_max and hostsValid(a.hosts),
            .detach_secret, .wipe_secret => |s| s.id != 0,
            .fork => |f| f.dest_dir.len > 0 and f.dest_dir[0] == '/' and plainText(f.dest_dir),
            .open_port => |o| o.link_url.len > 0 and plainText(o.link_url),
            .connect => |k| k.port != 0,
            .pause, .@"resume", .checkpoint, .restore, .close_port, .stop, .status, .ping => true,
        };
    }
};

fn hostsValid(hosts: []const []const u8) bool {
    if (hosts.len > lease.hosts_max) return false;
    for (hosts) |h| if (!lease.validHost(h)) return false;
    return true;
}

fn plainText(s: []const u8) bool {
    if (s.len > text_max) return false;
    for (s) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}

pub const ErrCode = enum {
    /// Not one JSON command, or a field out of its bounds.
    bad_command,
    /// A frame longer than `frame_max`.
    frame_too_long,
    /// The helper refuses the command as it stands.
    refused,
    /// The helper could not do it.
    failed,
};

pub const Phase = enum { waiting, holding, booted, paused, exited };

/// What a helper writes back: a reply to each command, and the events it sends unasked.
pub const Reply = union(enum) {
    ok: void,
    err: struct { code: ErrCode },
    status: struct { generation: u64, phase: Phase, policy_epoch: u64 },
    /// A computer asked to open a sign-in link: the engine shows it.
    link_requested: struct { url: []const u8 },
    /// A sign-in's callback port is done: taken or closed.
    port_finished: struct { port_id: u64 },
};

/// What serves a helper's commands.
pub const Handler = struct {
    ctx: *anyopaque,
    /// Decides one command, `connect` aside.
    command_fn: *const fn (ctx: *anyopaque, cmd: *const Command) Reply,
    /// A new connection to `port` of the computer, which the session sends and then closes;
    /// null refuses.
    connect_fn: *const fn (ctx: *anyopaque, port: u16) ?Fd,
};

/// How a connection ended.
pub const End = enum {
    /// The peer closed it.
    closed,
    /// After `stop` (or `shutdown`) was answered: the helper exits.
    stop,
    /// After `connect` was answered, with a descriptor or a refusal.
    connected,
    /// Its peer is not the helper's user: nothing was read.
    wrong_peer,
    /// A frame longer than `frame_max`, answered `frame_too_long`.
    frame_too_long,
    /// The socket failed or a read or write timed out.
    failed,
};

/// The buffers of one connection a helper serves. Large: the caller keeps it, not the stack of
/// a small thread.
pub const Session = struct {
    buf: [frame_max]u8 = undefined,
    len: usize = 0,
    scratch: [scratch_size]u8 = undefined,
    out: [frame_max]u8 = undefined,

    /// Serves `fd` until it ends; the caller closes `fd`. Its peer must be `uid`; each read or
    /// write waits at most `timeout_ms`.
    pub fn serve(s: *Session, fd: Fd, uid: sys.Uid, timeout_ms: u32, h: Handler) End {
        if (!socket.peerIs(fd, uid)) return .wrong_peer;
        noSigpipe(fd);
        socket.setTimeouts(fd, timeout_ms);
        s.len = 0;
        defer s.wipe();
        while (true) {
            if (std.mem.indexOfScalar(u8, s.buf[0..s.len], '\n')) |nl| {
                const end = s.handle(fd, s.buf[0..nl], h);
                s.consume(nl + 1);
                if (end) |e| return e;
                continue;
            }
            if (s.len == s.buf.len) {
                s.reply(fd, .{ .err = .{ .code = .frame_too_long } }) catch return .failed;
                return .frame_too_long;
            }
            const n = socket.recvSome(fd, s.buf[s.len..]) catch return .failed;
            const got = n orelse return .failed;
            if (got == 0) return .closed;
            s.len += got;
        }
    }

    /// One frame: null to go on, or how the connection ends.
    fn handle(s: *Session, fd: Fd, line: []const u8, h: Handler) ?End {
        defer std.crypto.secureZero(u8, &s.scratch);
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), "shutdown")) {
            const stop: Command = .stop;
            const r = h.command_fn(h.ctx, &stop);
            const text: []const u8 = switch (r) {
                .ok => "ok\n",
                else => "error\n",
            };
            socket.sendAll(fd, text) catch return .failed;
            return .stop;
        }
        var fba = std.heap.FixedBufferAllocator.init(&s.scratch);
        const cmd = std.json.parseFromSliceLeaky(Command, fba.allocator(), line, .{}) catch {
            s.reply(fd, .{ .err = .{ .code = .bad_command } }) catch return .failed;
            return null;
        };
        if (!cmd.valid()) {
            s.reply(fd, .{ .err = .{ .code = .bad_command } }) catch return .failed;
            return null;
        }
        switch (cmd) {
            .connect => |k| {
                if (h.connect_fn(h.ctx, k.port)) |conn| {
                    defer sys.close(conn);
                    sendFd(fd, conn) catch return .failed;
                } else {
                    socket.sendAll(fd, "x") catch return .failed;
                }
                return .connected;
            },
            else => {},
        }
        const r = h.command_fn(h.ctx, &cmd);
        s.reply(fd, r) catch return .failed;
        return switch (cmd) {
            .stop => .stop,
            else => null,
        };
    }

    /// Sends `r` as one line: a reply, or an event the helper sends unasked.
    pub fn reply(s: *Session, fd: Fd, r: Reply) error{ SendFailed, TooLong }!void {
        const line = encodeLine(&s.out, r) catch return error.TooLong;
        socket.sendAll(fd, line) catch return error.SendFailed;
    }

    /// Drops the frame of `n` bytes at the start of the buffer, and wipes what it held.
    fn consume(s: *Session, n: usize) void {
        const rest = s.len - n;
        std.mem.copyForwards(u8, s.buf[0..rest], s.buf[n..s.len]);
        std.crypto.secureZero(u8, s.buf[rest..s.len]);
        s.len = rest;
    }

    fn wipe(s: *Session) void {
        std.crypto.secureZero(u8, &s.buf);
        std.crypto.secureZero(u8, &s.scratch);
        s.len = 0;
    }
};

/// `v` as one JSON line in `buf`.
fn encodeLine(buf: *[frame_max]u8, v: anytype) error{WriteFailed}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try std.json.Stringify.value(v, .{}, &w);
    try w.writeByte('\n');
    return w.buffered();
}

/// The engine's end of a helper's control socket.
pub const Client = struct {
    fd: Fd,
    buf: [frame_max]u8 = undefined,
    len: usize = 0,
    scratch: [frame_max]u8 = undefined,
    out: [frame_max]u8 = undefined,

    pub const Error = error{ Unreachable, WrongPeer, SendFailed, TooLong, Closed, RecvFailed, BadReply };

    /// Connects to the helper at `path`, whose peer must be `uid`. Each read or write waits at
    /// most `timeout_ms`.
    pub fn open(cl: *Client, path: []const u8, uid: sys.Uid, timeout_ms: u32) Error!void {
        const fd = socket.connect(path) catch return error.Unreachable;
        if (!socket.peerIs(fd, uid)) {
            sys.close(fd);
            return error.WrongPeer;
        }
        socket.setTimeouts(fd, timeout_ms);
        cl.* = .{ .fd = fd };
    }

    /// Sends one command. The bytes that held it, a secret's value among them, are wiped.
    pub fn send(cl: *Client, cmd: Command) Error!void {
        defer std.crypto.secureZero(u8, &cl.out);
        const line = encodeLine(&cl.out, cmd) catch return error.TooLong;
        socket.sendAll(cl.fd, line) catch return error.SendFailed;
    }

    /// The next reply or event. Its slices hold until the next call.
    pub fn next(cl: *Client) Error!Reply {
        std.crypto.secureZero(u8, &cl.scratch);
        while (true) {
            if (std.mem.indexOfScalar(u8, cl.buf[0..cl.len], '\n')) |nl| {
                var fba = std.heap.FixedBufferAllocator.init(&cl.scratch);
                const r = std.json.parseFromSliceLeaky(Reply, fba.allocator(), cl.buf[0..nl], .{ .allocate = .alloc_always }) catch {
                    cl.drop(nl + 1);
                    return error.BadReply;
                };
                cl.drop(nl + 1);
                return r;
            }
            if (cl.len == cl.buf.len) return error.TooLong;
            const n = socket.recvSome(cl.fd, cl.buf[cl.len..]) catch return error.RecvFailed;
            const got = n orelse return error.RecvFailed;
            if (got == 0) return error.Closed;
            cl.len += got;
        }
    }

    fn drop(cl: *Client, n: usize) void {
        const rest = cl.len - n;
        std.mem.copyForwards(u8, cl.buf[0..rest], cl.buf[n..cl.len]);
        std.crypto.secureZero(u8, cl.buf[rest..cl.len]);
        cl.len = rest;
    }

    pub fn close(cl: *Client) void {
        sys.close(cl.fd);
        std.crypto.secureZero(u8, &cl.buf);
        std.crypto.secureZero(u8, &cl.scratch);
        cl.len = 0;
    }
};

/// The request `silo proxy` sends for the computer's SSH server.
pub const connect_ssh = "{\"connect\":{\"port\":22}}\n";

/// A write to a socket whose peer is gone is an error, not a signal.
fn noSigpipe(fd: Fd) void {
    if (sys.is_darwin) {
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
}

fn sendFlags() u32 {
    return if (sys.is_darwin) 0 else std.os.linux.MSG.NOSIGNAL;
}

const hdr_size = @sizeOf(c.cmsghdr);
const data_off = std.mem.alignForward(usize, hdr_size, c.cmsg_align);
const cmsg_len = data_off + @sizeOf(c_int);
const cmsg_space = data_off + std.mem.alignForward(usize, @sizeOf(c_int), c.cmsg_align);
const Control = extern struct { bytes: [cmsg_space]u8 align(@alignOf(c.cmsghdr)) };
const ctrunc: u32 = if (sys.is_darwin) 0x20 else std.os.linux.MSG.CTRUNC;

/// Sends `fd` over `sock` with one byte of data, as `silo proxy` reads it. `fd` stays open here.
pub fn sendFd(sock: Fd, fd: Fd) error{SendFailed}!void {
    noSigpipe(sock);
    var byte = [1]u8{0};
    var iov = [1]c.iovec_const{.{ .base = &byte, .len = 1 }};
    var control: Control = .{ .bytes = @splat(0) };
    const hdr: *c.cmsghdr = @ptrCast(&control.bytes);
    hdr.len = @intCast(cmsg_len);
    hdr.level = c.SOL.SOCKET;
    hdr.type = c.SCM.RIGHTS;
    const number: c_int = fd;
    @memcpy(control.bytes[data_off .. data_off + @sizeOf(c_int)], std.mem.asBytes(&number));
    var msg: c.msghdr_const = std.mem.zeroes(c.msghdr_const);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &control;
    msg.controllen = @intCast(cmsg_space);
    while (true) {
        const rc = c.sendmsg(sock, &msg, sendFlags());
        if (rc == 1) return;
        if (rc >= 0) return error.SendFailed;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.SendFailed,
        }
    }
}

/// Receives the descriptor a helper sent, the caller's to close. One byte with none is a
/// refusal; any descriptor of a message that is not exactly one is closed.
pub fn recvFd(sock: Fd) error{ RecvFailed, Refused }!Fd {
    var byte: [1]u8 = undefined;
    var iov = [1]c.iovec{.{ .base = &byte, .len = 1 }};
    var control: Control = .{ .bytes = @splat(0) };
    var msg: c.msghdr = std.mem.zeroes(c.msghdr);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &control;
    msg.controllen = @intCast(cmsg_space);
    var rc: isize = 0;
    while (true) {
        rc = c.recvmsg(sock, &msg, 0);
        if (rc >= 0) break;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.RecvFailed,
        }
    }
    if (rc == 0) return error.RecvFailed;
    const hdr: *const c.cmsghdr = @ptrCast(&control.bytes);
    const have: usize = @intCast(msg.controllen);
    const rights = have >= cmsg_len and hdr.level == c.SOL.SOCKET and hdr.type == c.SCM.RIGHTS;
    if (!rights) return error.Refused;
    var number: c_int = undefined;
    @memcpy(std.mem.asBytes(&number), control.bytes[data_off .. data_off + @sizeOf(c_int)]);
    if (hdr.len != cmsg_len or msg.flags & ctrunc != 0) {
        if (number > 2) sys.close(number);
        return error.Refused;
    }
    return number;
}

/// Asks the helper at `path` for a connection to the computer's SSH server, as `silo proxy`
/// does: the descriptor, or `Refused` when the helper gives none.
pub fn connectSsh(path: []const u8, uid: sys.Uid, timeout_ms: u32) error{ Unreachable, WrongPeer, RecvFailed, Refused }!Fd {
    const fd = socket.connect(path) catch return error.Unreachable;
    defer sys.close(fd);
    if (!socket.peerIs(fd, uid)) return error.WrongPeer;
    socket.setTimeouts(fd, timeout_ms);
    socket.sendAll(fd, connect_ssh) catch return error.Unreachable;
    return recvFd(fd);
}

const testing = std.testing;
const TestDir = @import("lock.zig").TestDir;

/// A helper for the tests: it records what it was asked and answers each command.
const Fake = struct {
    got: [16]std.meta.Tag(Command) = undefined,
    n: usize = 0,
    policy: ?lease.Policy = null,
    /// A copy of the secret it was given, as a vault keeps one.
    secret: [64]u8 = @splat(0),
    secret_len: usize = 0,
    give: ?Fd = null,
    ports: [4]u16 = @splat(0),
    n_ports: usize = 0,

    fn handler(f: *Fake) Handler {
        return .{ .ctx = f, .command_fn = command, .connect_fn = connect };
    }

    fn command(ctx: *anyopaque, cmd: *const Command) Reply {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.n < f.got.len) f.got[f.n] = cmd.*;
        f.n += 1;
        switch (cmd.*) {
            .apply_policy => |a| f.policy = a.policy(),
            .attach_secret => |a| {
                if (a.value.len > f.secret.len) return .{ .err = .{ .code = .refused } };
                @memcpy(f.secret[0..a.value.len], a.value);
                f.secret_len = a.value.len;
            },
            .status => return .{ .status = .{ .generation = 7, .phase = .booted, .policy_epoch = if (f.policy) |p| p.epoch else 0 } },
            .checkpoint => return .{ .err = .{ .code = .failed } },
            else => {},
        }
        return .ok;
    }

    fn connect(ctx: *anyopaque, port: u16) ?Fd {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.n_ports < f.ports.len) f.ports[f.n_ports] = port;
        f.n_ports += 1;
        const fd = f.give orelse return null;
        return c.dup(fd);
    }
};

/// One served connection on a thread of its own, over a socket pair.
const Served = struct {
    session: *Session,
    fake: *Fake,
    fd: Fd,
    uid: sys.Uid,
    end: End = .failed,
    thread: std.Thread = undefined,

    fn run(s: *Served) void {
        s.end = s.session.serve(s.fd, s.uid, 5000, s.fake.handler());
    }

    fn start(s: *Served) !void {
        s.thread = try std.Thread.spawn(.{}, run, .{s});
    }

    fn join(s: *Served) End {
        s.thread.join();
        return s.end;
    }
};

const Pair = struct {
    fds: [2]Fd,

    fn make() !Pair {
        var p: Pair = .{ .fds = undefined };
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &p.fds) != 0) return error.SocketPairFailed;
        return p;
    }

    fn closeOne(p: *Pair, i: usize) void {
        if (p.fds[i] >= 0) sys.close(p.fds[i]);
        p.fds[i] = -1;
    }

    fn close(p: *Pair) void {
        p.closeOne(0);
        p.closeOne(1);
    }
};

/// The test sessions: too large for a test's stack.
var test_session: Session = .{};
var test_client: Client = .{ .fd = -1 };

fn clientOn(fd: Fd) *Client {
    test_client = .{ .fd = fd };
    socket.setTimeouts(fd, 5000);
    return &test_client;
}

test "a helper socket is {data}/h/<hex16>.sock, and a path a Unix socket cannot take is refused" {
    var buf: [socket_path_max + 1]u8 = undefined;
    const p = try socketPath(&buf, "/Users/u/Library/Silo", 0xabc);
    try testing.expectEqualStrings("/Users/u/Library/Silo/h/0000000000000abc.sock", p);
    try testing.expectEqual(@as(u8, 0), p.ptr[p.len]);
    // 103 bytes is the longest: 79 of directory, 3 + 16 + 5 of the rest.
    var dir: [80]u8 = @splat('d');
    dir[0] = '/';
    try testing.expectEqual(@as(usize, 103), (try socketPath(&buf, dir[0..79], std.math.maxInt(u64))).len);
    try testing.expectError(error.PathTooLong, socketPath(&buf, &dir, 1));
    try testing.expect(socket.path_len_max >= socket_path_max);
}

test "commands round-trip as one line each, and every reply comes back" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    const cl = clientOn(pair.fds[0]);
    const hosts = [_][]const u8{ "example.com", "api.example.com" };
    try cl.send(.{ .apply_policy = .{ .epoch = 3, .mode = .limited, .hosts = &hosts } });
    try testing.expectEqual(Reply.ok, try cl.next());
    try cl.send(.status);
    const st = try cl.next();
    try testing.expectEqual(@as(u64, 7), st.status.generation);
    try testing.expectEqual(Phase.booted, st.status.phase);
    try testing.expectEqual(@as(u64, 3), st.status.policy_epoch);
    try cl.send(.{ .checkpoint = .{ .id = 9 } });
    try testing.expectEqual(ErrCode.failed, (try cl.next()).err.code);
    const all = [_]Command{
        .{ .detach_secret = .{ .id = 1 } },      .{ .wipe_secret = .{ .id = 1 } },                          .pause,                                                                           .@"resume",
        .{ .restore = .{ .checkpoint_id = 9 } }, .{ .fork = .{ .target_id = 4, .dest_dir = "/data/c/4" } }, .{ .open_port = .{ .port_id = 2, .link_url = "https://example.com/login?x=1" } }, .{ .close_port = .{ .port_id = 2 } },
        .ping,
    };
    for (all) |cmd| {
        try cl.send(cmd);
        try testing.expectEqual(Reply.ok, try cl.next());
    }
    // Out of bounds, or not a command: refused, and the connection goes on.
    try socket.sendAll(pair.fds[0], "{\"apply_policy\":{\"epoch\":4,\"mode\":\"limited\",\"hosts\":[\"Not A Host\"]}}\n");
    try testing.expectEqual(ErrCode.bad_command, (try cl.next()).err.code);
    try socket.sendAll(pair.fds[0], "{\"fork\":{\"target_id\":4,\"dest_dir\":\"/a\\u0000b\"}}\n{\"launch\":{}}\nnot json\n{\"ping\":{},\"pause\":{}}\n");
    var k: usize = 0;
    while (k < 4) : (k += 1) try testing.expectEqual(ErrCode.bad_command, (try cl.next()).err.code);
    try cl.send(.stop);
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(End.stop, served.join());
    try testing.expectEqual(@as(u64, 3), fake.policy.?.epoch);
    try testing.expect(fake.policy.?.allows("api.example.com"));
    try testing.expect(!fake.policy.?.allows("other.com"));
    try testing.expectEqual(std.meta.Tag(Command).stop, fake.got[fake.n - 1]);
    // The rejected policy never reached the helper.
    try testing.expectEqual(@as(usize, 3 + all.len + 1), fake.n);
}

test "events the helper sends unasked reach the engine" {
    var pair = try Pair.make();
    defer pair.close();
    try test_session.reply(pair.fds[1], .{ .link_requested = .{ .url = "https://example.com/auth?state=\"q\"" } });
    try test_session.reply(pair.fds[1], .{ .port_finished = .{ .port_id = 5 } });
    const cl = clientOn(pair.fds[0]);
    try testing.expectEqualStrings("https://example.com/auth?state=\"q\"", (try cl.next()).link_requested.url);
    try testing.expectEqual(@as(u64, 5), (try cl.next()).port_finished.port_id);
}

fn holds(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "a secret's value is wiped from every buffer that held its frame" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    const cl = clientOn(pair.fds[0]);
    const hosts = [_][]const u8{"api.example.com"};
    try cl.send(.{ .attach_secret = .{ .id = 4, .hosts = &hosts, .value = "sk-SECRET-VALUE-1" } });
    try testing.expect(!holds(&cl.out, "SECRET"));
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqualStrings("sk-SECRET-VALUE-1", fake.secret[0..fake.secret_len]);
    // An escaped value is unescaped into the parser's scratch: wiped there too. Sent with a
    // second frame in the same write, so the first's bytes are moved in the buffer.
    try socket.sendAll(pair.fds[0], "{\"attach_secret\":{\"id\":5,\"value\":\"sk-\\u0053ECRET-TWO\"}}\n{\"ping\":{}}\n");
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqualStrings("sk-SECRET-TWO", fake.secret[0..fake.secret_len]);
    // While the session still runs, between frames: nothing of either value in its buffers.
    try cl.send(.status);
    _ = try cl.next();
    try testing.expect(!holds(&test_session.buf, "SECRET") and !holds(&test_session.buf, "\\u0053ECRET"));
    try testing.expect(!holds(&test_session.scratch, "SECRET"));
    // A value past its bound is refused before any handler sees it, and wiped all the same.
    var long: [secrets.value_max + 1]u8 = @splat('S');
    @memcpy(long[0..6], "SECRET");
    try cl.send(.{ .attach_secret = .{ .id = 6, .value = &long } });
    try testing.expectEqual(ErrCode.bad_command, (try cl.next()).err.code);
    try testing.expect(!holds(&cl.out, "SECRET"));
    pair.closeOne(0);
    try testing.expectEqual(End.closed, served.join());
    try testing.expect(!holds(&test_session.buf, "SECRET") and !holds(&test_session.scratch, "SECRET"));
    try testing.expect(std.mem.allEqual(u8, &test_session.buf, 0));
}

test "a peer that is not the helper's user, and a frame too long, are refused" {
    {
        var pair = try Pair.make();
        defer pair.close();
        var fake: Fake = .{};
        try socket.sendAll(pair.fds[0], "{\"stop\":{}}\n");
        // Another user's peer: served as `uid + 1` sees this process as a stranger.
        try testing.expectEqual(End.wrong_peer, test_session.serve(pair.fds[1], sys.geteuid() +% 1, 5000, fake.handler()));
        try testing.expectEqual(@as(usize, 0), fake.n);
    }
    {
        var pair = try Pair.make();
        defer pair.close();
        var fake: Fake = .{};
        var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
        try served.start();
        // A frame of frame_max bytes with no newline: one byte past the longest.
        var big: [frame_max]u8 = @splat('a');
        socket.sendAll(pair.fds[0], &big) catch {};
        const cl = clientOn(pair.fds[0]);
        try testing.expectEqual(ErrCode.frame_too_long, (try cl.next()).err.code);
        try testing.expectEqual(End.frame_too_long, served.join());
        try testing.expectEqual(@as(usize, 0), fake.n);
    }
    {
        // The longest frame is taken.
        var pair = try Pair.make();
        defer pair.close();
        var fake: Fake = .{};
        var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
        try served.start();
        const head = "{\"ping\":{}}";
        var frame: [frame_max]u8 = @splat(' ');
        @memcpy(frame[0..head.len], head);
        frame[frame_max - 1] = '\n';
        try socket.sendAll(pair.fds[0], &frame);
        const cl = clientOn(pair.fds[0]);
        try testing.expectEqual(Reply.ok, try cl.next());
        pair.closeOne(0);
        try testing.expectEqual(End.closed, served.join());
        try testing.expectEqual(@as(usize, 1), fake.n);
    }
}

test "the plain line shutdown stops the helper and is answered ok, as prep-base.sh sends it" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    try socket.sendAll(pair.fds[0], "shutdown\n");
    var buf: [16]u8 = undefined;
    const n = try socket.recvFull(pair.fds[0], buf[0..3]);
    try testing.expectEqualStrings("ok\n", buf[0..n]);
    try testing.expectEqual(End.stop, served.join());
    try testing.expectEqual(std.meta.Tag(Command).stop, fake.got[0]);
}

/// Accepts one connection on `listen_fd` and serves it.
const Listener = struct {
    listen_fd: Fd,
    fake: *Fake,
    end: End = .failed,
    thread: std.Thread = undefined,

    fn run(l: *Listener) void {
        var tries: usize = 0;
        const conn = while (tries < 2) : (tries += 1) {
            if (socket.acceptNext(l.listen_fd) catch return) |fd| break fd;
            _ = socket.pollReadable(l.listen_fd, 5000) catch return;
        } else return;
        defer sys.close(conn);
        l.end = test_session.serve(conn, sys.geteuid(), 5000, l.fake.handler());
    }
};

test "connect passes a descriptor of the computer's port over the helper socket, or refuses" {
    var dir = try TestDir.make();
    defer dir.remove();
    var hbuf: sys.PathBuf = undefined;
    const hdir = try sys.pathZ(&hbuf, "{s}/h", .{dir.path()});
    try sys.mkdirExclusive(hdir);
    defer sys.rmdir(hdir) catch {};
    var pbuf: [socket_path_max + 1]u8 = undefined;
    const path = try socketPath(&pbuf, dir.path(), 42);
    // The connection the helper gives: one end of a pair, whose other end the test keeps.
    var ssh = try Pair.make();
    defer ssh.close();
    var fake: Fake = .{ .give = ssh.fds[0] };
    {
        const lfd = try socket.listen(path);
        defer sys.close(lfd);
        defer socket.removeSocketFile(path) catch {};
        var l: Listener = .{ .listen_fd = lfd, .fake = &fake };
        l.thread = try std.Thread.spawn(.{}, Listener.run, .{&l});
        const got = try connectSsh(path, sys.geteuid(), 5000);
        defer sys.close(got);
        l.thread.join();
        try testing.expectEqual(End.connected, l.end);
        try testing.expectEqual(@as(u16, 22), fake.ports[0]);
        // The descriptor received is a connection to what the helper gave: bytes cross it.
        try socket.sendAll(got, "SSH-2.0-x\r\n");
        var buf: [11]u8 = undefined;
        try testing.expectEqual(@as(usize, 11), try socket.recvFull(ssh.fds[1], &buf));
        try testing.expectEqualStrings("SSH-2.0-x\r\n", &buf);
    }
    {
        // A helper that has no connection to give refuses: one byte, no descriptor.
        fake.give = null;
        const lfd = try socket.listen(path);
        defer sys.close(lfd);
        defer socket.removeSocketFile(path) catch {};
        var l: Listener = .{ .listen_fd = lfd, .fake = &fake };
        l.thread = try std.Thread.spawn(.{}, Listener.run, .{&l});
        try testing.expectError(error.Refused, connectSsh(path, sys.geteuid(), 5000));
        l.thread.join();
        try testing.expectEqual(End.connected, l.end);
    }
    // No helper listening.
    try testing.expectError(error.Unreachable, connectSsh(path, sys.geteuid(), 5000));
}

test "a descriptor is passed whole over a socket pair, and a bare byte is a refusal" {
    var pair = try Pair.make();
    defer pair.close();
    var other = try Pair.make();
    defer other.close();
    try sendFd(pair.fds[0], other.fds[0]);
    const got = try recvFd(pair.fds[1]);
    defer sys.close(got);
    try testing.expect(got != other.fds[0]);
    try socket.sendAll(got, "z");
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try socket.recvFull(other.fds[1], &b));
    try socket.sendAll(pair.fds[0], "x");
    try testing.expectError(error.Refused, recvFd(pair.fds[1]));
    // A peer that left: a send is an error, never SIGPIPE.
    sys.close(pair.fds[1]);
    pair.fds[1] = -1;
    try testing.expectError(error.SendFailed, sendFd(pair.fds[0], other.fds[0]));
}
