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
//! - **Secrets wiped.** `attach_secret` carries a secret's value and its name and placeholder, so
//!   every byte that held a frame (the receive buffer, the parser's scratch, the client's send
//!   buffer) is wiped once the frame is handled, and on every way out: a frame refused, cut or
//!   too long included.
//! - **No signal.** A write to a peer that left is an error (`SO_NOSIGPIPE`, `MSG_NOSIGNAL`),
//!   never SIGPIPE.
//! - **SSH's way in.** `{"connect":{"port":22}}` is answered with one byte and, when the helper
//!   gives one, the descriptor of its new connection to that port of the computer, passed over the
//!   socket (`SCM_RIGHTS`); one byte with no descriptor is a refusal. That ends the connection.
//! - **The engine's lifeline.** `{"lifeline":{}}` is answered the same way, with the write end of
//!   the pipe whose read end gvproxy's guard watches: the engine holds it, and closing it ends
//!   gvproxy and never the helper (`GvKill`). The helper keeps no copy of it once sent, so a
//!   helper the engine did not launch, a launchd job, hands its lifeline over this way.
//!
//! - **Its own socket file.** A helper publishes its socket only once it listens, with mode
//!   0600, never over a helper that still listens there, and removes only the file it made
//!   (`Listener`).
//!
//! Nothing here allocates: a connection's buffers are the caller's `Session` or `Client`, and
//! frames are read and written by `control_json`, which keeps every string in them.

const std = @import("std");
const io = @import("io");
const lease = @import("lease.zig");
const secrets = @import("secrets.zig");
const json = @import("control_json.zig");

const c = std.c;
const sys = io.sys;
const socket = io.socket;

pub const Fd = sys.Fd;

/// The longest frame, its newline included.
pub const frame_max = 64 * 1024;
/// The parser's scratch for one frame: the strings it decodes and the lists it builds. A frame's
/// strings never decode longer than the frame, and each string of a list takes one slice.
pub const scratch_size = 4 * frame_max;
const Scratch = [scratch_size]u8;
/// The longest path of a helper's socket: what a Unix socket takes on macOS.
pub const socket_path_max = socket.helper_path_max;
/// The longest link a `open_port` names, and the longest directory a `fork` names.
pub const text_max = 4096;

/// The helper socket of computer `computer`: `{data_dir}/h/<hex16>.sock`, as `io.socket` builds
/// it. A path longer than a Unix socket takes is refused, never cut, and so is a directory with a
/// NUL byte.
pub fn socketPath(buf: *[socket.path_len_max + 1]u8, data_dir: []const u8, computer: u64) error{ PathTooLong, BadPath }![:0]const u8 {
    return socket.helperSocketPath(buf, data_dir, computer);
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

/// The longest `name` or `placeholder` of a secret.
pub const label_max = 64;

pub const AttachSecret = struct {
    id: u64,
    hosts: []const []const u8 = &.{},
    /// The secret's value: it lives only while the command is handled, and is wiped after.
    value: []const u8,
    /// The epoch of the policy the secret belongs to; 0 when the engine names none.
    epoch: u64 = 0,
    /// What the secret is called, for the helper's own records; plain text of at most
    /// `label_max` bytes, empty when none.
    name: []const u8 = "",
    /// The text the computer sees in place of the value; plain text of at most `label_max`
    /// bytes, empty when none.
    placeholder: []const u8 = "",
};

pub const SecretId = struct { id: u64 };

pub const DetachSecret = struct {
    id: u64,
    /// The epoch the engine detaches it in; 0 when it names none.
    epoch: u64 = 0,
};

/// What the engine asks a helper. The slices of a command point into the frame, which is wiped
/// once it is handled: a handler copies what it keeps.
pub const Command = union(enum) {
    apply_policy: ApplyPolicy,
    attach_secret: AttachSecret,
    detach_secret: DetachSecret,
    wipe_secret: SecretId,
    pause: void,
    @"resume": void,
    checkpoint: struct { id: u64 },
    restore: struct { checkpoint_id: u64 },
    /// A fork of the computer from its checkpoint `target_id`, its disk made in the fork's own
    /// folder `dest_dir`. The helper clones the checkpoint's disk, lays its deltas over it and
    /// scrubs it of logins, and only then names it `dest_dir/disk.raw`: a fork stopped part way
    /// leaves no disk there, and one asked again once made is answered `ok` and made once.
    fork: struct { target_id: u64, dest_dir: []const u8 },
    open_port: struct { port_id: u64, link_url: []const u8 },
    close_port: struct { port_id: u64 },
    stop: void,
    status: void,
    ping: void,
    /// Answered with a descriptor, not a reply (`connect_fn`).
    connect: struct { port: u16 },
    /// Answered with the write end of the engine's lifeline, not a reply (`lifeline_fn`).
    lifeline: void,

    /// Whether every field is in its bounds: hosts that are host names and not too many, a
    /// secret id, value, name and placeholder, a path and a link with no control byte.
    pub fn valid(cmd: *const Command) bool {
        return switch (cmd.*) {
            .apply_policy => |a| a.policy() != null,
            .attach_secret => |a| a.id != 0 and a.value.len <= secrets.value_max and hostsValid(a.hosts) and labelValid(a.name) and labelValid(a.placeholder),
            .detach_secret => |s| s.id != 0,
            .wipe_secret => |s| s.id != 0,
            .fork => |f| f.dest_dir.len > 0 and f.dest_dir[0] == '/' and plainText(f.dest_dir),
            .connect => |k| k.port != 0,
            .checkpoint => |k| k.id != 0,
            .restore => |r| r.checkpoint_id != 0,
            .close_port => |k| k.port_id != 0,
            .open_port => |o| o.port_id != 0 and o.link_url.len > 0 and plainText(o.link_url),
            .pause, .@"resume", .stop, .status, .ping, .lifeline => true,
        };
    }
};

fn hostsValid(hosts: []const []const u8) bool {
    if (hosts.len > lease.hosts_max) return false;
    for (hosts) |h| if (!lease.validHost(h)) return false;
    return true;
}

/// A secret's name or placeholder: plain text, short.
fn labelValid(s: []const u8) bool {
    return s.len <= label_max and plainText(s);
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
    /// The write end of the engine's lifeline, which the session sends and then closes, so the
    /// helper holds no copy of it; null refuses, as does a helper with no such function.
    lifeline_fn: ?*const fn (ctx: *anyopaque) ?Fd = null,
    /// Told of each command under `write_lock` right before its reply enters the socket, `connect`
    /// and `lifeline` aside: `write_lock` keeps any concurrent writer behind the reply, and any
    /// peer that reads the reply sees what the callback recorded.
    replied_fn: ?*const fn (ctx: *anyopaque, cmd: *const Command) void = null,
};

/// How a connection ended.
pub const End = enum {
    /// The peer closed it.
    closed,
    /// After `stop` (or `shutdown`) was answered: the helper exits.
    stop,
    /// After `connect` or `lifeline` was answered, with a descriptor or a refusal.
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
    scratch: Scratch align(json.scratch_align) = undefined,
    out: [frame_max]u8 = undefined,
    /// Held across each write to the connection, when another thread writes to it too, as a
    /// helper's events do: no line of one is ever cut by a line of the other.
    write_lock: ?*sys.Mutex = null,

    /// Serves `fd` until it ends; the caller closes `fd`. Its peer must be `uid`; each read or
    /// write waits at most `timeout_ms`.
    pub fn serve(s: *Session, fd: Fd, uid: sys.Uid, timeout_ms: u32, h: Handler) End {
        if (!socket.peerIs(fd, uid)) return .wrong_peer;
        io.fdpass.noSigpipe(fd);
        // macOS gives an accepted socket the listener's O_NONBLOCK: the waits are the timeouts'.
        if (!blocking(fd)) return .failed;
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
            s.send(fd, text) catch return .failed;
            return .stop;
        }
        const cmd = json.parse(Command, line, &s.scratch) catch {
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
                    s.sendDescriptor(fd, conn) catch return .failed;
                } else {
                    s.send(fd, "x") catch return .failed;
                }
                return .connected;
            },
            .lifeline => {
                const given = if (h.lifeline_fn) |f| f(h.ctx) else null;
                if (given) |write_end| {
                    defer sys.close(write_end);
                    s.sendDescriptor(fd, write_end) catch return .failed;
                } else {
                    s.send(fd, "x") catch return .failed;
                }
                return .connected;
            },
            else => {},
        }
        const r = h.command_fn(h.ctx, &cmd);
        s.replyCommand(fd, r, h, &cmd) catch return .failed;
        return switch (cmd) {
            .stop => .stop,
            else => null,
        };
    }

    /// Sends `r` as one line: a reply, or an event the helper sends unasked.
    pub fn reply(s: *Session, fd: Fd, r: Reply) error{ SendFailed, TooLong }!void {
        const line = json.writeLine(&s.out, r) catch return error.TooLong;
        try s.send(fd, line);
    }

    /// Sends a command's reply, invoking `h.replied_fn` under `write_lock` right before the reply
    /// bytes enter `fd` so concurrent writers cannot overtake the reply and the peer observes the
    /// callback's state as soon as it reads the reply. If writing fails, `fd` is shut down before
    /// releasing `write_lock` so no waiting concurrent writer can append an event after a missing
    /// or partial reply.
    fn replyCommand(s: *Session, fd: Fd, r: Reply, h: Handler, cmd: *const Command) error{ SendFailed, TooLong }!void {
        const line = json.writeLine(&s.out, r) catch return error.TooLong;
        if (s.write_lock) |m| m.lock();
        defer if (s.write_lock) |m| m.unlock();
        if (h.replied_fn) |f| f(h.ctx, cmd);
        socket.sendAll(fd, line) catch |err| {
            _ = c.shutdown(fd, 2);
            return err;
        };
    }

    /// Writes `bytes` whole, under the session's write lock when it has one.
    fn send(s: *Session, fd: Fd, bytes: []const u8) error{SendFailed}!void {
        if (s.write_lock) |m| m.lock();
        defer if (s.write_lock) |m| m.unlock();
        return socket.sendAll(fd, bytes);
    }

    fn sendDescriptor(s: *Session, fd: Fd, given: Fd) error{SendFailed}!void {
        if (s.write_lock) |m| m.lock();
        defer if (s.write_lock) |m| m.unlock();
        return sendFd(fd, given);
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

/// Clears O_NONBLOCK on `fd`; false when it cannot. macOS gives an accepted socket the
/// listener's O_NONBLOCK, and its send and receive timeouts hold only once it is cleared.
pub fn blocking(fd: Fd) bool {
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return false;
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (flags & nonblock == 0) return true;
    return c.fcntl(fd, c.F.SETFL, flags & ~nonblock) == 0;
}

/// The engine's end of a helper's control socket.
pub const Client = struct {
    fd: Fd,
    buf: [frame_max]u8 = undefined,
    len: usize = 0,
    scratch: Scratch align(json.scratch_align) = undefined,
    out: [frame_max]u8 = undefined,

    pub const Error = error{ Unreachable, WrongPeer, SendFailed, TooLong, BadText, Closed, RecvFailed, BadReply };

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
        const line = try json.writeLine(&cl.out, cmd);
        socket.sendAll(cl.fd, line) catch return error.SendFailed;
    }

    /// The next reply or event. Its slices lie in the scratch and hold until the next call.
    /// On any error, everything the client had read is wiped.
    pub fn next(cl: *Client) Error!Reply {
        std.crypto.secureZero(u8, &cl.scratch);
        errdefer cl.wipe();
        while (true) {
            if (std.mem.indexOfScalar(u8, cl.buf[0..cl.len], '\n')) |nl| {
                const r = json.parse(Reply, cl.buf[0..nl], &cl.scratch) catch return error.BadReply;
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

    fn wipe(cl: *Client) void {
        std.crypto.secureZero(u8, &cl.buf);
        std.crypto.secureZero(u8, &cl.scratch);
        cl.len = 0;
    }

    fn drop(cl: *Client, n: usize) void {
        const rest = cl.len - n;
        std.mem.copyForwards(u8, cl.buf[0..rest], cl.buf[n..cl.len]);
        std.crypto.secureZero(u8, cl.buf[rest..cl.len]);
        cl.len = rest;
    }

    pub fn close(cl: *Client) void {
        sys.close(cl.fd);
        cl.wipe();
    }
};

/// A helper's listening socket, published at its path only once it listens and removed only
/// while the path still names it.
///
/// It binds a sibling of the path with a random name, makes it 0600, listens, and then links the
/// path to it, which fails rather than replace a file there. A file already at the path is
/// replaced only when it is a socket nobody listens on (a helper that ended without removing
/// it); a helper that still listens keeps it, and this one gets `AddressInUse`. On `close` the
/// path is removed only while it is the same file (device and inode) this listener linked, and
/// before the socket closes, so that no client finds a path that refuses it.
pub const Listener = struct {
    fd: Fd,
    path_buf: [socket_path_max + 1]u8,
    path_len: usize,
    dev: u64,
    ino: u64,

    pub const OpenError = error{ PathTooLong, BadPath, AddressInUse, ListenFailed };

    pub fn path(l: *const Listener) [:0]const u8 {
        return l.path_buf[0..l.path_len :0];
    }

    pub fn open(at: []const u8) OpenError!Listener {
        if (at.len > socket_path_max) return error.PathTooLong;
        if (at.len == 0 or std.mem.indexOfScalar(u8, at, 0) != null) return error.BadPath;
        const dir_end = std.mem.lastIndexOfScalar(u8, at, '/') orelse return error.BadPath;
        var l: Listener = .{ .fd = -1, .path_buf = undefined, .path_len = at.len, .dev = 0, .ino = 0 };
        @memcpy(l.path_buf[0..at.len], at);
        l.path_buf[at.len] = 0;
        // The sibling: `<dir>/.t<16 hex>`.
        var tmp_buf: [socket_path_max + 1]u8 = undefined;
        const tmp_len = dir_end + 1 + 2 + 16;
        if (tmp_len > socket_path_max) return error.PathTooLong;
        var rnd: [8]u8 = undefined;
        sys.randomBytes(&rnd) catch return error.ListenFailed;
        @memcpy(tmp_buf[0 .. dir_end + 1], at[0 .. dir_end + 1]);
        @memcpy(tmp_buf[dir_end + 1 ..][0..2], ".t");
        lease.hex16(tmp_buf[dir_end + 3 ..][0..16], std.mem.readInt(u64, &rnd, .little));
        tmp_buf[tmp_len] = 0;
        const tmp = tmp_buf[0..tmp_len :0];

        var addr: c.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(addr.path[0..tmp.len], tmp);
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return error.ListenFailed;
        errdefer sys.close(fd);
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.ListenFailed;
        // The sibling goes on every way out: once linked, the path holds the socket.
        defer _ = c.unlink(tmp.ptr);
        if (c.fchmodat(c.AT.FDCWD, tmp.ptr, 0o600, 0) != 0) return error.ListenFailed;
        if (c.listen(fd, 64) != 0) return error.ListenFailed;
        // `accept` returns at once when no connection waits.
        sys.setNonBlocking(fd) catch return error.ListenFailed;
        const info = sys.stat(tmp) catch return error.ListenFailed;
        {
            // Starters and closers of the same path take turns: what one probed stays so
            // until it linked or unlinked.
            const dir = lockDir(l.path()) orelse return error.ListenFailed;
            defer sys.close(dir);
            if (!publish(tmp, l.path())) return error.AddressInUse;
        }
        l.fd = fd;
        l.dev = info.dev;
        l.ino = info.ino;
        return l;
    }

    /// Links `to` to the socket at `from`; a socket at `to` that nobody listens on is replaced,
    /// once. False when `to` is taken.
    fn publish(from: [:0]const u8, to: [:0]const u8) bool {
        if (c.link(from.ptr, to.ptr) == 0) return true;
        switch (c.errno(@as(c_int, -1))) {
            .EXIST => {},
            else => return false,
        }
        const info = sys.stat(to) catch return false;
        switch (info.kind) {
            .socket => {},
            .file, .directory, .symlink, .other => return false,
        }
        if (listening(to)) return false;
        if (c.unlink(to.ptr) != 0) return false;
        return c.link(from.ptr, to.ptr) == 0;
    }

    /// The directory of `at`, open and locked exclusively; null when it cannot be. Closing it
    /// lets the lock go.
    fn lockDir(at: [:0]const u8) ?Fd {
        const end = std.mem.lastIndexOfScalar(u8, at, '/') orelse return null;
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const len = @max(end, 1);
        @memcpy(buf[0..len], at[0..len]);
        buf[len] = 0;
        const fd = c.open(buf[0..len :0].ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
        if (fd < 0) return null;
        while (true) {
            if (c.flock(fd, c.LOCK.EX) == 0) return fd;
            switch (c.errno(@as(c_int, -1))) {
                .INTR => continue,
                else => {
                    sys.close(fd);
                    return null;
                },
            }
        }
    }

    /// Whether a process listens on the socket at `at`. Only a refused connection says no one
    /// does; any other answer counts as someone, so nothing live is ever replaced. The probe
    /// never waits: a listener whose queue is full is busy, so live.
    fn listening(at: [:0]const u8) bool {
        var addr: c.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(addr.path[0..at.len], at);
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return true;
        defer sys.close(fd);
        sys.setNonBlocking(fd) catch return true;
        while (true) {
            if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0) return true;
            switch (c.errno(@as(c_int, -1))) {
                .INTR => continue,
                .CONNREFUSED => return false,
                else => return true,
            }
        }
    }

    /// The next connection, or null when none waits.
    pub fn accept(l: *const Listener) socket.AcceptError!?Fd {
        return socket.acceptNext(l.fd);
    }

    /// Removes the path while it still names this listener's socket, then closes it. Without
    /// the directory's lock, the path is left: a starter that replaced it would lose its socket.
    pub fn close(l: *Listener) void {
        if (lockDir(l.path())) |dir| {
            defer sys.close(dir);
            if (sys.stat(l.path())) |info| {
                if (info.dev == l.dev and info.ino == l.ino) _ = c.unlink(l.path().ptr);
            } else |err| switch (err) {
                error.NotFound, error.AccessDenied, error.NameTooLong, error.OpenFailed, error.AlreadyExists => {},
            }
        }
        sys.close(l.fd);
        l.fd = -1;
    }
};

/// The request `silo proxy` sends for the computer's SSH server.
pub const connect_ssh = "{\"connect\":{\"port\":22}}\n";

/// Sends `fd` over `sock` with one byte of data, as `silo proxy` reads it. `fd` stays open here.
pub fn sendFd(sock: Fd, fd: Fd) error{SendFailed}!void {
    return io.fdpass.send(sock, fd);
}

/// Receives the descriptor a helper sent, the caller's to close, close-on-exec. One byte with
/// none is a refusal. A message with anything but exactly one descriptor, or cut short, is
/// refused, and every descriptor it carried is closed.
pub fn recvFd(sock: Fd) error{ RecvFailed, Refused }!Fd {
    return io.fdpass.recv(sock) catch |err| switch (err) {
        error.RecvFailed, error.Closed => error.RecvFailed,
        error.Refused => error.Refused,
    };
}

/// The request the engine sends for a helper's lifeline.
pub const take_lifeline = "{\"lifeline\":{}}\n";

/// Takes the write end of the engine's lifeline from the helper at `path`: the caller's to hold,
/// and to close to end gvproxy. `Refused` when the helper gives none.
pub fn takeLifeline(path: []const u8, uid: sys.Uid, timeout_ms: u32) error{ Unreachable, WrongPeer, RecvFailed, Refused }!Fd {
    const fd = socket.connect(path) catch return error.Unreachable;
    defer sys.close(fd);
    if (!socket.peerIs(fd, uid)) return error.WrongPeer;
    socket.setTimeouts(fd, timeout_ms);
    socket.sendAll(fd, take_lifeline) catch return error.Unreachable;
    return recvFd(fd);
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
    /// The metadata of the last secret attached, and the last detach.
    secret_epoch: u64 = 0,
    secret_name: [label_max]u8 = @splat(0),
    secret_name_len: usize = 0,
    secret_placeholder: [label_max]u8 = @splat(0),
    secret_placeholder_len: usize = 0,
    detached: ?DetachSecret = null,
    give: ?Fd = null,
    ports: [4]u16 = @splat(0),
    n_ports: usize = 0,
    /// The write end of a lifeline it hands over once, and whether it has a lifeline function.
    line: ?Fd = null,
    gives_lines: bool = false,

    fn handler(f: *Fake) Handler {
        return .{ .ctx = f, .command_fn = command, .connect_fn = connect, .lifeline_fn = if (f.gives_lines) lifeline else null };
    }

    fn lifeline(ctx: *anyopaque) ?Fd {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const fd = f.line orelse return null;
        f.line = null;
        return fd;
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
                f.secret_epoch = a.epoch;
                @memcpy(f.secret_name[0..a.name.len], a.name);
                f.secret_name_len = a.name.len;
                @memcpy(f.secret_placeholder[0..a.placeholder.len], a.placeholder);
                f.secret_placeholder_len = a.placeholder.len;
            },
            .detach_secret => |d| f.detached = d,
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
    var buf: [socket.path_len_max + 1]u8 = undefined;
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
const Acceptor = struct {
    listen_fd: Fd,
    fake: *Fake,
    end: End = .failed,
    thread: std.Thread = undefined,

    fn run(l: *Acceptor) void {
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
    var pbuf: [socket.path_len_max + 1]u8 = undefined;
    const path = try socketPath(&pbuf, dir.path(), 42);
    // The connection the helper gives: one end of a pair, whose other end the test keeps.
    var ssh = try Pair.make();
    defer ssh.close();
    var fake: Fake = .{ .give = ssh.fds[0] };
    {
        var listener = try Listener.open(path);
        defer listener.close();
        var l: Acceptor = .{ .listen_fd = listener.fd, .fake = &fake };
        l.thread = try std.Thread.spawn(.{}, Acceptor.run, .{&l});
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
        var listener = try Listener.open(path);
        defer listener.close();
        var l: Acceptor = .{ .listen_fd = listener.fd, .fake = &fake };
        l.thread = try std.Thread.spawn(.{}, Acceptor.run, .{&l});
        try testing.expectError(error.Refused, connectSsh(path, sys.geteuid(), 5000));
        l.thread.join();
        try testing.expectEqual(End.connected, l.end);
    }
    // No helper listening.
    try testing.expectError(error.Unreachable, connectSsh(path, sys.geteuid(), 5000));
}

test "the engine takes the lifeline's write end, the helper keeps no copy, and closing it ends the line" {
    var dir = try TestDir.make();
    defer dir.remove();
    var hbuf: sys.PathBuf = undefined;
    const hdir = try sys.pathZ(&hbuf, "{s}/h", .{dir.path()});
    try sys.mkdirExclusive(hdir);
    defer sys.rmdir(hdir) catch {};
    var pbuf: [socket.path_len_max + 1]u8 = undefined;
    const path = try socketPath(&pbuf, dir.path(), 43);
    var pipe: [2]Fd = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&pipe));
    defer sys.close(pipe[0]);
    var fake: Fake = .{ .line = pipe[1], .gives_lines = true };
    {
        var listener = try Listener.open(path);
        defer listener.close();
        var l: Acceptor = .{ .listen_fd = listener.fd, .fake = &fake };
        l.thread = try std.Thread.spawn(.{}, Acceptor.run, .{&l});
        const line = try takeLifeline(path, sys.geteuid(), 5000);
        l.thread.join();
        try testing.expectEqual(End.connected, l.end);
        try testing.expect(fake.line == null);
        // The line holds while the engine holds its end: nothing to read, no end yet.
        try testing.expect(!(try socket.pollReadable(pipe[0], 50)));
        // The engine closes it: the guard's read end sees the end at once.
        sys.close(line);
        try testing.expect(try socket.pollReadable(pipe[0], 1000));
        var b: [1]u8 = undefined;
        try testing.expectEqual(@as(isize, 0), c.read(pipe[0], &b, 1));
    }
    {
        // Asked again, the helper has no line left to give: a refusal.
        var listener = try Listener.open(path);
        defer listener.close();
        var l: Acceptor = .{ .listen_fd = listener.fd, .fake = &fake };
        l.thread = try std.Thread.spawn(.{}, Acceptor.run, .{&l});
        try testing.expectError(error.Refused, takeLifeline(path, sys.geteuid(), 5000));
        l.thread.join();
        try testing.expectEqual(End.connected, l.end);
    }
    {
        // A helper with no lifeline function refuses.
        var plain: Fake = .{};
        var listener = try Listener.open(path);
        defer listener.close();
        var l: Acceptor = .{ .listen_fd = listener.fd, .fake = &plain };
        l.thread = try std.Thread.spawn(.{}, Acceptor.run, .{&l});
        try testing.expectError(error.Refused, takeLifeline(path, sys.geteuid(), 5000));
        l.thread.join();
    }
    try testing.expectError(error.Unreachable, takeLifeline(path, sys.geteuid(), 5000));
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

/// Sends `line` to a served session and returns the raw line it answered.
fn ask(fd: Fd, line: []const u8, out: []u8) ![]const u8 {
    try socket.sendAll(fd, line);
    var n: usize = 0;
    while (n < out.len) {
        const got = try socket.recvFull(fd, out[n .. n + 1]);
        if (got == 0) break;
        n += 1;
        if (out[n - 1] == '\n') break;
    }
    return out[0..n];
}

test "fields of the wrong JSON type, zero ids, and malformed frames are refused" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    socket.setTimeouts(pair.fds[0], 5000);
    const bad = [_][]const u8{
        // A number written as a string, a path written as bytes.
        "{\"connect\":{\"port\":\"22\"}}\n",
        "{\"fork\":{\"target_id\":4,\"dest_dir\":[47,97]}}\n",
        "{\"attach_secret\":{\"id\":\"5\",\"value\":\"v\"}}\n",
        // Ids that name nothing.
        "{\"checkpoint\":{\"id\":0}}\n",
        "{\"restore\":{\"checkpoint_id\":0}}\n",
        "{\"close_port\":{\"port_id\":0}}\n",
        // Numbers that are not plain integers.
        "{\"checkpoint\":{\"id\":1.0}}\n",
        "{\"checkpoint\":{\"id\":-1}}\n",
        "{\"checkpoint\":{\"id\":01}}\n",
        "{\"checkpoint\":{\"id\":18446744073709551616}}\n",
        "{\"connect\":{\"port\":65536}}\n",
        // A key twice, a byte after the object, an unknown field.
        "{\"checkpoint\":{\"id\":1,\"id\":2}}\n",
        "{\"ping\":{}} x\n",
        "{\"ping\":{\"x\":1}}\n",
        // Text that is not UTF-8, a lone surrogate, a raw control byte.
        "{\"attach_secret\":{\"id\":5,\"value\":\"\xff\"}}\n",
        "{\"attach_secret\":{\"id\":5,\"value\":\"\\ud800\"}}\n",
        "{\"attach_secret\":{\"id\":5,\"value\":\"a\x01b\"}}\n",
    };
    var out: [256]u8 = undefined;
    for (bad) |line| {
        const r = try ask(pair.fds[0], line, &out);
        testing.expectEqualStrings("{\"err\":{\"code\":\"bad_command\"}}\n", r) catch |err| {
            std.debug.print("accepted: {s}", .{line});
            return err;
        };
    }
    try testing.expectEqual(@as(usize, 0), fake.n);
    try testing.expectEqual(@as(usize, 0), fake.n_ports);
    // A surrogate pair is one character, decoded whole.
    try testing.expectEqualStrings("{\"ok\":{}}\n", try ask(pair.fds[0], "{\"attach_secret\":{\"id\":5,\"value\":\"\\ud83d\\ude00\\u00e9\"}}\n", &out));
    try testing.expectEqualStrings("\xf0\x9f\x98\x80\xc3\xa9", fake.secret[0..fake.secret_len]);
    pair.closeOne(0);
    _ = served.join();
}

test "an escaped secret is wiped from the session after a frame refused midway" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    socket.setTimeouts(pair.fds[0], 5000);
    var out: [256]u8 = undefined;
    // Decoded, then refused at the unknown field after it.
    _ = try ask(pair.fds[0], "{\"attach_secret\":{\"id\":5,\"value\":\"\\u0053ECRETX\",\"x\":1}}\n", &out);
    _ = try ask(pair.fds[0], "{\"ping\":{}}\n", &out);
    try testing.expect(!holds(&test_session.scratch, "SECRETX"));
    try testing.expect(!holds(&test_session.buf, "ECRETX"));
    pair.closeOne(0);
    _ = served.join();
}

test "a client wipes what it read when a reply is malformed, cut short or too long" {
    var pair = try Pair.make();
    defer pair.close();
    const cl = clientOn(pair.fds[0]);
    try socket.sendAll(pair.fds[1], "{\"link_requested\":{\"url\":\"SECRETX\"}} junk\n");
    try testing.expectError(error.BadReply, cl.next());
    try testing.expect(std.mem.allEqual(u8, &cl.buf, 0));
    try testing.expect(std.mem.allEqual(u8, &cl.scratch, 0));
    // Cut short by the end of the stream.
    try socket.sendAll(pair.fds[1], "{\"link_requested\":{\"url\":\"SECRETY");
    pair.closeOne(1);
    try testing.expectError(error.Closed, cl.next());
    try testing.expect(std.mem.allEqual(u8, &cl.buf, 0));
    try testing.expect(std.mem.allEqual(u8, &cl.scratch, 0));
}

test "a client wipes a reply too long for its buffer" {
    var pair = try Pair.make();
    defer pair.close();
    const cl = clientOn(pair.fds[0]);
    const T = struct {
        fn feed(fd: Fd) void {
            var big: [frame_max + 16]u8 = @splat('S');
            socket.sendAll(fd, &big) catch {};
        }
    };
    const t = try std.Thread.spawn(.{}, T.feed, .{pair.fds[1]});
    try testing.expectError(error.TooLong, cl.next());
    t.join();
    try testing.expect(std.mem.allEqual(u8, &cl.buf, 0));
}

test "a data directory with a NUL byte is refused" {
    var buf: [socket.path_len_max + 1]u8 = undefined;
    try testing.expectError(error.BadPath, socketPath(&buf, "/data\x00/x", 1));
}

test "a connection accepted from a non-blocking listener waits for a slow client" {
    var d = try SockDir.make(43);
    defer d.remove();
    const path = d.path();
    var listener = try Listener.open(path);
    defer listener.close();
    var fake: Fake = .{};
    var l: Acceptor = .{ .listen_fd = listener.fd, .fake = &fake };
    l.thread = try std.Thread.spawn(.{}, Acceptor.run, .{&l});
    const fd = try socket.connect(path);
    defer sys.close(fd);
    socket.setTimeouts(fd, 5000);
    // The helper accepts first; the command comes 20 ms later.
    @import("io").sys.sleepMs(20);
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("{\"ok\":{}}\n", try ask(fd, "{\"ping\":{}}\n", &out));
    try testing.expectEqualStrings("{\"ok\":{}}\n", try ask(fd, "{\"stop\":{}}\n", &out));
    l.thread.join();
    try testing.expectEqual(End.stop, l.end);
}

test "a received descriptor is close-on-exec" {
    var pair = try Pair.make();
    defer pair.close();
    var other = try Pair.make();
    defer other.close();
    try sendFd(pair.fds[0], other.fds[0]);
    const got = try recvFd(pair.fds[1]);
    defer sys.close(got);
    try testing.expect(c.fcntl(got, c.F.GETFD) & c.FD_CLOEXEC != 0);
}

test "a secret's epoch, name and placeholder reach the helper, and a detach carries its epoch" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    const cl = clientOn(pair.fds[0]);
    try cl.send(.{ .attach_secret = .{ .id = 4, .value = "sk-1", .epoch = 9, .name = "OPENAI_API_KEY", .placeholder = "silo-ph-4" } });
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(@as(u64, 9), fake.secret_epoch);
    try testing.expectEqualStrings("OPENAI_API_KEY", fake.secret_name[0..fake.secret_name_len]);
    try testing.expectEqualStrings("silo-ph-4", fake.secret_placeholder[0..fake.secret_placeholder_len]);
    // The fields are optional on the wire: a frame without them is the old shape, with defaults.
    try socket.sendAll(pair.fds[0], "{\"attach_secret\":{\"id\":5,\"value\":\"sk-2\"}}\n");
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(@as(u64, 0), fake.secret_epoch);
    try testing.expectEqual(@as(usize, 0), fake.secret_name_len);
    try testing.expectEqual(@as(usize, 0), fake.secret_placeholder_len);
    // Escapes are decoded in the new fields as in any string.
    try socket.sendAll(pair.fds[0], "{\"attach_secret\":{\"id\":5,\"value\":\"v\",\"epoch\":18446744073709551615,\"name\":\"n\\u0041\",\"placeholder\":\"\\u00e9\"}}\n");
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(std.math.maxInt(u64), fake.secret_epoch);
    try testing.expectEqualStrings("nA", fake.secret_name[0..fake.secret_name_len]);
    try testing.expectEqualStrings("\xc3\xa9", fake.secret_placeholder[0..fake.secret_placeholder_len]);
    try cl.send(.{ .detach_secret = .{ .id = 4, .epoch = 11 } });
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(@as(u64, 4), fake.detached.?.id);
    try testing.expectEqual(@as(u64, 11), fake.detached.?.epoch);
    // A detach without an epoch is the old shape.
    try socket.sendAll(pair.fds[0], "{\"detach_secret\":{\"id\":6}}\n");
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(@as(u64, 0), fake.detached.?.epoch);
    // The wipe of a secret still takes the bare id.
    try socket.sendAll(pair.fds[0], "{\"wipe_secret\":{\"id\":6}}\n");
    try testing.expectEqual(Reply.ok, try cl.next());
    pair.closeOne(0);
    try testing.expectEqual(End.closed, served.join());
}

test "a command with no optional field is written as before, and one with them is read back whole" {
    var out: [512]u8 = undefined;
    var scratch: Scratch align(json.scratch_align) = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    try testing.expectEqualStrings("{\"attach_secret\":{\"id\":4,\"value\":\"v\"}}\n", try json.writeLine(&out, Command{ .attach_secret = .{ .id = 4, .value = "v" } }));
    try testing.expectEqualStrings("{\"detach_secret\":{\"id\":4}}\n", try json.writeLine(&out, Command{ .detach_secret = .{ .id = 4 } }));
    try testing.expectEqualStrings("{\"apply_policy\":{\"epoch\":3,\"mode\":\"closed\"}}\n", try json.writeLine(&out, Command{ .apply_policy = .{ .epoch = 3, .mode = .closed } }));
    const full: Command = .{ .attach_secret = .{ .id = 4, .value = "v", .epoch = 9, .name = "N", .placeholder = "P" } };
    const line = try json.writeLine(&out, full);
    const got = (try json.parse(Command, line[0 .. line.len - 1], &scratch)).attach_secret;
    try testing.expectEqual(@as(u64, 9), got.epoch);
    try testing.expectEqualStrings("N", got.name);
    try testing.expectEqualStrings("P", got.placeholder);
    const d = try json.writeLine(&out, Command{ .detach_secret = .{ .id = 4, .epoch = 2 } });
    try testing.expectEqual(@as(u64, 2), (try json.parse(Command, d[0 .. d.len - 1], &scratch)).detach_secret.epoch);
}

test "a name or placeholder past its bound or with a control byte is refused, at the bound it is not" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    const cl = clientOn(pair.fds[0]);
    var at_bound: [label_max]u8 = @splat('n');
    var past: [label_max + 1]u8 = @splat('n');
    try cl.send(.{ .attach_secret = .{ .id = 1, .value = "v", .name = &at_bound, .placeholder = &at_bound } });
    try testing.expectEqual(Reply.ok, try cl.next());
    try testing.expectEqual(@as(usize, 1), fake.n);
    const refused = [_]AttachSecret{
        .{ .id = 1, .value = "v", .name = &past },
        .{ .id = 1, .value = "v", .placeholder = &past },
        .{ .id = 1, .value = "v", .name = "a\x07b" },
        .{ .id = 1, .value = "v", .placeholder = "a\nb" },
        .{ .id = 1, .value = "v", .name = "a\x7fb" },
    };
    for (refused) |a| {
        try cl.send(.{ .attach_secret = a });
        try testing.expectEqual(ErrCode.bad_command, (try cl.next()).err.code);
    }
    // Nothing refused reached the helper, and a detach of nothing is refused as before.
    try testing.expectEqual(@as(usize, 1), fake.n);
    try socket.sendAll(pair.fds[0], "{\"detach_secret\":{\"id\":0,\"epoch\":3}}\n");
    try testing.expectEqual(ErrCode.bad_command, (try cl.next()).err.code);
    // Past the bound of a control frame is the frame's own refusal, not the field's.
    try testing.expect((Command{ .attach_secret = .{ .id = 1, .value = "v", .name = &at_bound } }).valid());
    try testing.expect(!(Command{ .attach_secret = .{ .id = 1, .value = "v", .name = &past } }).valid());
    pair.closeOne(0);
    try testing.expectEqual(End.closed, served.join());
}

test "a secret's name and placeholder are wiped from every buffer, refused or handled" {
    var pair = try Pair.make();
    defer pair.close();
    var fake: Fake = .{};
    var served: Served = .{ .session = &test_session, .fake = &fake, .fd = pair.fds[1], .uid = sys.geteuid() };
    try served.start();
    const cl = clientOn(pair.fds[0]);
    // Handled: the client's send buffer and the session's buffers hold nothing of it after.
    try cl.send(.{ .attach_secret = .{ .id = 4, .value = "sk-VALUEAA", .name = "NAMEAA", .placeholder = "PHOLDERAA" } });
    try testing.expect(!holds(&cl.out, "NAMEAA") and !holds(&cl.out, "PHOLDERAA") and !holds(&cl.out, "VALUEAA"));
    try testing.expectEqual(Reply.ok, try cl.next());
    // Refused for its name, with the value read first.
    var past: [label_max + 1]u8 = @splat('n');
    @memcpy(past[0..6], "NAMEBB");
    try cl.send(.{ .attach_secret = .{ .id = 4, .value = "sk-VALUEBB", .name = &past, .placeholder = "PHOLDERBB" } });
    try testing.expectEqual(ErrCode.bad_command, (try cl.next()).err.code);
    // Refused midway by an unknown field, with escapes decoded into the scratch.
    try socket.sendAll(pair.fds[0], "{\"attach_secret\":{\"id\":4,\"value\":\"\\u0056ALUECC\",\"name\":\"\\u004eAMECC\",\"placeholder\":\"\\u0050HOLDERCC\",\"x\":1}}\n");
    try testing.expectEqual(ErrCode.bad_command, (try cl.next()).err.code);
    try cl.send(.status);
    _ = try cl.next();
    for ([_][]const u8{ "VALUEAA", "NAMEAA", "PHOLDERAA", "VALUEBB", "NAMEBB", "PHOLDERBB", "VALUECC", "NAMECC", "PHOLDERCC", "\\u004eAMECC" }) |needle| {
        try testing.expect(!holds(&test_session.buf, needle));
        try testing.expect(!holds(&test_session.scratch, needle));
    }
    try testing.expect(!holds(&cl.out, "VALUEBB") and !holds(&cl.out, "NAMEBB"));
    // A frame the client cannot write (a name that is not UTF-8) leaves nothing in its buffer.
    try testing.expectError(error.BadText, cl.send(.{ .attach_secret = .{ .id = 4, .value = "sk-VALUEDD", .placeholder = "PHOLDERDD", .name = "\xff" } }));
    try testing.expect(std.mem.allEqual(u8, &cl.out, 0));
    // The session's exit wipes the rest.
    pair.closeOne(0);
    try testing.expectEqual(End.closed, served.join());
    try testing.expect(std.mem.allEqual(u8, &test_session.buf, 0));
    try testing.expect(std.mem.allEqual(u8, &test_session.scratch, 0));
}

/// A test directory with its `h/` folder, and the socket path of computer `id` in it.
const SockDir = struct {
    dir: TestDir,
    h_buf: sys.PathBuf = undefined,
    h_len: usize = 0,
    p_buf: [socket.path_len_max + 1]u8 = undefined,
    p_len: usize = 0,

    fn make(id: u64) !SockDir {
        var d: SockDir = .{ .dir = try TestDir.make() };
        const h = try sys.pathZ(&d.h_buf, "{s}/h", .{d.dir.path()});
        d.h_len = h.len;
        try sys.mkdirExclusive(h);
        d.p_len = (try socketPath(&d.p_buf, d.dir.path(), id)).len;
        return d;
    }

    fn path(d: *const SockDir) [:0]const u8 {
        return d.p_buf[0..d.p_len :0];
    }

    fn remove(d: *SockDir) void {
        _ = c.unlink(d.path().ptr);
        _ = c.rmdir(d.h_buf[0..d.h_len :0].ptr);
        d.dir.remove();
    }
};

test "a listener's socket is 0600, and a second one never takes a live helper's path" {
    var d = try SockDir.make(44);
    defer d.remove();
    var first = try Listener.open(d.path());
    defer first.close();
    const info = try sys.stat(d.path());
    try testing.expectEqual(sys.Info.Kind.socket, info.kind);
    try testing.expectEqual(@as(u32, 0o600), info.mode & 0o777);
    // Nothing but the socket is left in the directory: the sibling went.
    const names = try sys.listDir(testing.allocator, d.h_buf[0..d.h_len :0]);
    defer sys.freeNames(testing.allocator, names);
    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expectError(error.AddressInUse, Listener.open(d.path()));
    // The live helper's socket is untouched, and still answers.
    const again = try sys.stat(d.path());
    try testing.expectEqual(info.ino, again.ino);
    const fd = try socket.connect(d.path());
    sys.close(fd);
}

test "a socket nobody listens on is replaced, and a file of another kind never is" {
    var d = try SockDir.make(45);
    defer d.remove();
    {
        // A helper that ended without removing its socket.
        const dead = try Listener.open(d.path());
        sys.close(dead.fd);
    }
    var l = try Listener.open(d.path());
    const fd = try socket.connect(d.path());
    sys.close(fd);
    l.close();
    try testing.expectError(error.NotFound, sys.stat(d.path()));
    // A plain file at the path is not a helper's: left alone.
    const f = c.open(d.path().ptr, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(c.mode_t, 0o600));
    try testing.expect(f >= 0);
    _ = c.close(f);
    try testing.expectError(error.AddressInUse, Listener.open(d.path()));
    try testing.expectEqual(sys.Info.Kind.file, (try sys.stat(d.path())).kind);
}

test "a listener's close leaves a file that replaced its socket" {
    var d = try SockDir.make(46);
    defer d.remove();
    var l = try Listener.open(d.path());
    _ = c.unlink(d.path().ptr);
    const f = c.open(d.path().ptr, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(c.mode_t, 0o600));
    try testing.expect(f >= 0);
    _ = c.close(f);
    l.close();
    try testing.expectEqual(sys.Info.Kind.file, (try sys.stat(d.path())).kind);
}

test "a secret whose value spells a field name, and a payload spelling a command, are read as given" {
    var scratch: Scratch align(json.scratch_align) = undefined;
    for ([_][]const u8{ "hosts", "id", "value" }) |v| {
        var line: [128]u8 = undefined;
        const l = try std.fmt.bufPrint(&line, "{{\"attach_secret\":{{\"id\":1,\"value\":\"{s}\"}}}}", .{v});
        try testing.expectEqualStrings(v, (try json.parse(Command, l, &scratch)).attach_secret.value);
    }
    const f = try json.parse(Command, "{\"fork\":{\"dest_dir\":\"/x\",\"target_id\":2}}", &scratch);
    try testing.expectEqualStrings("/x", f.fork.dest_dir);
    const o = try json.parse(Command, "{\"open_port\":{\"link_url\":\"close_port\",\"port_id\":2}}", &scratch);
    try testing.expectEqualStrings("close_port", o.open_port.link_url);
}

test "a listener does not wait in accept, without any setup from its caller" {
    var d = try SockDir.make(47);
    defer d.remove();
    var l = try Listener.open(d.path());
    defer l.close();
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    try testing.expect(c.fcntl(l.fd, c.F.GETFL) & nonblock != 0);
    try testing.expectEqual(@as(?Fd, null), try l.accept());
}

const Race = struct {
    path: [:0]const u8,
    /// The read end of the start gate: each starter waits in a read until it is closed.
    gate: Fd,
    won: ?Listener = null,
    failed: bool = false,

    fn run(r: *Race) void {
        var b: [1]u8 = undefined;
        _ = c.read(r.gate, &b, 1);
        if (Listener.open(r.path)) |l| {
            r.won = l;
        } else |err| switch (err) {
            error.AddressInUse => {},
            error.PathTooLong, error.BadPath, error.ListenFailed => r.failed = true,
        }
    }
};

/// The start gate of a race: its starters block reading it, and all go once its write end
/// closes. Closing it again does nothing.
const Gate = struct {
    fds: [2]Fd,

    fn make() !Gate {
        var g: Gate = .{ .fds = undefined };
        if (c.pipe(&g.fds) != 0) return error.PipeFailed;
        return g;
    }

    fn open(g: *Gate) void {
        if (g.fds[1] >= 0) sys.close(g.fds[1]);
        g.fds[1] = -1;
    }

    fn close(g: *Gate) void {
        g.open();
        sys.close(g.fds[0]);
    }
};

test "of starters racing over a stale socket, exactly one wins and its socket stays" {
    var d = try SockDir.make(48);
    defer d.remove();
    var round: usize = 0;
    while (round < 200) : (round += 1) {
        // A helper that ended without removing its socket.
        const dead = try Listener.open(d.path());
        sys.close(dead.fd);
        var gate = try Gate.make();
        defer gate.close();
        var races: [8]Race = @splat(.{ .path = d.path(), .gate = gate.fds[0] });
        var threads: [8]std.Thread = undefined;
        var spawned: usize = 0;
        // Every starter spawned is let go and joined, on every way out, before `races` ends.
        defer {
            gate.open();
            for (threads[0..spawned]) |t| t.join();
            for (&races) |*r| if (r.won) |*l| l.close();
        }
        for (&races, &threads) |*r, *t| {
            t.* = try std.Thread.spawn(.{}, Race.run, .{r});
            spawned += 1;
        }
        gate.open();
        for (threads[0..spawned]) |t| t.join();
        spawned = 0;
        var winners: usize = 0;
        var winner: ?*Listener = null;
        for (&races) |*r| {
            try testing.expect(!r.failed);
            if (r.won) |*l| {
                winners += 1;
                winner = l;
            }
        }
        try testing.expectEqual(@as(usize, 1), winners);
        const w = winner.?;
        const info = try sys.stat(d.path());
        try testing.expectEqual(w.ino, info.ino);
        const fd = try socket.connect(d.path());
        sys.close(fd);
    }
}

/// A handler that counts what it was told was replied to.
const Replied = struct {
    told: std.atomic.Value(u32) = .init(0),
    pings: std.atomic.Value(u32) = .init(0),

    fn command(_: *anyopaque, _: *const Command) Reply {
        return .ok;
    }
    fn connect(_: *anyopaque, _: u16) ?Fd {
        return null;
    }
    fn replied(ctx: *anyopaque, cmd: *const Command) void {
        const r: *Replied = @ptrCast(@alignCast(ctx));
        _ = r.told.fetchAdd(1, .acq_rel);
        switch (cmd.*) {
            .ping => _ = r.pings.fetchAdd(1, .acq_rel),
            else => {},
        }
    }
};

var lock_session: Session = .{};

test "a session's writes wait for its write lock, and each reply is told once it is sent" {
    var p = try Pair.make();
    defer p.close();
    var lock: sys.Mutex = .{};
    var rep: Replied = .{};
    lock_session = .{ .write_lock = &lock };
    const S = struct {
        fn run(fd: Fd, r: *Replied, end: *End) void {
            end.* = lock_session.serve(fd, sys.geteuid(), 5000, .{ .ctx = r, .command_fn = Replied.command, .connect_fn = Replied.connect, .replied_fn = Replied.replied });
        }
    };
    var end: End = .failed;
    lock.lock();
    const t = try std.Thread.spawn(.{}, S.run, .{ p.fds[1], &rep, &end });
    socket.setTimeouts(p.fds[0], 5000);
    try socket.sendAll(p.fds[0], "{\"ping\":{}}\n");
    // Another writer holds the connection: the reply waits, and nothing is told replied.
    try testing.expect(!(try socket.pollReadable(p.fds[0], 100)));
    try testing.expectEqual(@as(u32, 0), rep.told.load(.acquire));
    lock.unlock();
    var buf: [64]u8 = undefined;
    const n = try socket.recvFull(p.fds[0], buf[0.."{\"ok\":{}}\n".len]);
    try testing.expectEqualStrings("{\"ok\":{}}\n", buf[0..n]);
    // A connect is answered with a descriptor or a byte, never a reply.
    try socket.sendAll(p.fds[0], "{\"connect\":{\"port\":22}}\n");
    try testing.expectError(error.Refused, recvFd(p.fds[0]));
    t.join();
    try testing.expectEqual(End.connected, end);
    try testing.expectEqual(@as(u32, 1), rep.told.load(.acquire));
    try testing.expectEqual(@as(u32, 1), rep.pings.load(.acquire));
}

test "replied_fn runs under write_lock before the reply reaches the peer" {
    var p = try Pair.make();
    defer p.close();
    var lock: sys.Mutex = .{};
    const Probe = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        told: std.atomic.Value(u32) = .init(0),

        fn command(_: *anyopaque, _: *const Command) Reply {
            return .ok;
        }
        fn connect(_: *anyopaque, _: u16) ?Fd {
            return null;
        }
        fn replied(ctx: *anyopaque, _: *const Command) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.store(true, .release);
            var waited: u32 = 0;
            while (!self.release.load(.acquire) and waited < 2000) : (waited += 1) sys.sleepMs(1);
            _ = self.told.fetchAdd(1, .acq_rel);
        }
    };
    var probe: Probe = .{};
    lock_session = .{ .write_lock = &lock };
    const S = struct {
        fn run(fd: Fd, pr: *Probe, end: *End) void {
            end.* = lock_session.serve(fd, sys.geteuid(), 5000, .{
                .ctx = pr,
                .command_fn = Probe.command,
                .connect_fn = Probe.connect,
                .replied_fn = Probe.replied,
            });
        }
    };
    var end: End = .failed;
    const t = try std.Thread.spawn(.{}, S.run, .{ p.fds[1], &probe, &end });
    defer t.join();
    defer if (p.fds[0] >= 0) {
        sys.close(p.fds[0]);
        p.fds[0] = -1;
    };
    defer probe.release.store(true, .release);
    socket.setTimeouts(p.fds[0], 5000);
    try socket.sendAll(p.fds[0], "{\"ping\":{}}\n");
    var waited: u32 = 0;
    while (!probe.entered.load(.acquire) and waited < 2000) : (waited += 1) sys.sleepMs(1);
    try testing.expect(probe.entered.load(.acquire));
    // While `replied_fn` runs, `write_lock` is held (another thread cannot take it) and no reply
    // byte has entered the peer's socket yet.
    const locked_by_other = !lock.tryLock();
    if (!locked_by_other) lock.unlock();
    try testing.expect(locked_by_other);
    try testing.expect(!(try socket.pollReadable(p.fds[0], 20)));
    probe.release.store(true, .release);
    var buf: [64]u8 = undefined;
    const n = try socket.recvFull(p.fds[0], buf[0.."{\"ok\":{}}\n".len]);
    try testing.expectEqualStrings("{\"ok\":{}}\n", buf[0..n]);
    try testing.expectEqual(@as(u32, 1), probe.told.load(.acquire));
}

test "a failed reply send shuts down the socket before releasing write_lock" {
    var p = try Pair.make();
    defer p.close();
    io.fdpass.noSigpipe(p.fds[1]);
    // Bound send waits on macOS (where MSG_DONTWAIT alone may still block on a full Unix socket)
    // and fill the send buffer down to the last byte so the `ping` reply times out on send.
    socket.setTimeouts(p.fds[1], 10);
    const junk: [1024]u8 = @splat('x');
    var filled: usize = 0;
    while (filled < 4 * 1024 * 1024) {
        const n = c.send(p.fds[1], &junk, junk.len, c.MSG.DONTWAIT);
        if (n <= 0) break;
        filled += @intCast(n);
    }
    const one = [1]u8{'x'};
    while (filled < 4 * 1024 * 1024) {
        const n = c.send(p.fds[1], &one, 1, c.MSG.DONTWAIT);
        if (n <= 0) break;
        filled += @intCast(n);
    }

    var lock: sys.Mutex = .{};
    var rep: Replied = .{};
    lock_session = .{ .write_lock = &lock };
    const S = struct {
        fn run(fd: Fd, r: *Replied, end: *End) void {
            end.* = lock_session.serve(fd, sys.geteuid(), 50, .{
                .ctx = r,
                .command_fn = Replied.command,
                .connect_fn = Replied.connect,
                .replied_fn = Replied.replied,
            });
        }
    };
    var end: End = .closed;
    socket.setTimeouts(p.fds[0], 5000);
    try socket.sendAll(p.fds[0], "{\"ping\":{}}\n");
    const t = try std.Thread.spawn(.{}, S.run, .{ p.fds[1], &rep, &end });
    t.join();
    try testing.expectEqual(End.failed, end);
    // Even after draining the peer's receive buffer, `p.fds[1]` is shut down so a concurrent
    // writer that acquires `write_lock` cannot send an event after the failed reply.
    var drain: [1024]u8 = undefined;
    while (try socket.pollReadable(p.fds[0], 0)) {
        if (c.recv(p.fds[0], &drain, drain.len, 0) <= 0) break;
    }
    const event = "{\"port_finished\":{\"port_id\":1}}\n";
    try testing.expect(c.send(p.fds[1], event.ptr, event.len, c.MSG.DONTWAIT) < 0);
}
