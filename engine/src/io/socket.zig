//! The engine's Unix socket and the framing of protocol v1 on it (`mvp-api`): a header of 64
//! bytes, then a body of at most 64 KiB whose CRC-32C the header carries. A frame that fails any
//! check is never handed on: the connection is closed, after a named error when the protocol
//! says so.

const std = @import("std");
const builtin = @import("builtin");
const api = @import("engine").api;
const sys = @import("sys.zig");
const c = std.c;

pub const Fd = sys.Fd;

/// The longest socket path: `sun_path` holds it and its zero byte.
pub const path_len_max = @typeInfo(@FieldType(c.sockaddr.un, "path")).array.len - 1;

/// The longest path of a helper's socket: what a Unix socket takes on macOS (`sun_path` is 104
/// bytes with its NUL), so a path that fits there fits everywhere.
pub const helper_path_max = 103;

/// The socket of the helper of computer `computer`: `{data_dir}/h/<16 lowercase hex>.sock`, the
/// one place the engine, `silo proxy` and the helper agree on. A path longer than a Unix socket
/// takes on macOS is refused, never cut, and so is a directory with a NUL byte, which would end
/// the path early.
pub fn helperSocketPath(buf: *[path_len_max + 1]u8, data_dir: []const u8, computer: u64) error{ PathTooLong, BadPath }![:0]const u8 {
    if (std.mem.indexOfScalar(u8, data_dir, 0) != null) return error.BadPath;
    const dir = "/h/";
    const ext = ".sock";
    const len = data_dir.len + dir.len + 16 + ext.len;
    if (len > helper_path_max) return error.PathTooLong;
    @memcpy(buf[0..data_dir.len], data_dir);
    @memcpy(buf[data_dir.len..][0..dir.len], dir);
    const digits = "0123456789abcdef";
    var v = computer;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        buf[data_dir.len + dir.len + i] = digits[@as(usize, @intCast(v & 0xf))];
        v >>= 4;
    }
    @memcpy(buf[len - ext.len .. len], ext);
    buf[len] = 0;
    return buf[0..len :0];
}

pub const ListenError = error{ SocketPathTooLong, ListenFailed };
pub const ConnectError = error{ SocketPathTooLong, EngineUnreachable };
pub const SendError = error{SendFailed};
pub const RecvError = error{RecvFailed};

fn sockaddrOf(path: []const u8) error{SocketPathTooLong}!c.sockaddr.un {
    if (path.len > path_len_max) return error.SocketPathTooLong;
    var addr: c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn noSigpipe(fd: Fd) void {
    if (sys.is_darwin) {
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
}

fn cloexec(fd: Fd) void {
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

/// Listens on `path`, which only its owner may use. A socket file left there by an engine that
/// stopped is removed first: the caller holds the engine's lock.
pub fn listen(path: []const u8) ListenError!Fd {
    const addr = try sockaddrOf(path);
    var path_buf: sys.PathBuf = undefined;
    const pz = sys.pathZ(&path_buf, "{s}", .{path}) catch |err| switch (err) {
        error.NameTooLong => return error.SocketPathTooLong,
    };
    sys.unlink(pz) catch |err| switch (err) {
        error.WriteFailed => return error.ListenFailed,
    };
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.ListenFailed;
    errdefer sys.close(fd);
    cloexec(fd);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.ListenFailed;
    sys.chmod(pz, 0o600) catch |err| switch (err) {
        error.WriteFailed => return error.ListenFailed,
    };
    if (c.listen(fd, 64) != 0) return error.ListenFailed;
    return fd;
}

pub fn connect(path: []const u8) ConnectError!Fd {
    const addr = try sockaddrOf(path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.EngineUnreachable;
    errdefer sys.close(fd);
    cloexec(fd);
    noSigpipe(fd);
    while (true) {
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0) break;
        switch (c.errno(@as(c_int, -1))) {
            .INTR => continue,
            else => return error.EngineUnreachable,
        }
    }
    return fd;
}

/// A connection `connectStarted` opened: connected, or still being made.
pub const Started = struct { fd: Fd, pending: bool };

/// Starts a connection to `path` on a socket that never waits, from before its `connect`: a
/// listener whose queue is full leaves it `pending`, and the caller waits for it to be writable
/// within its own time and reads how it ended with `connectEnded`.
pub fn connectStarted(path: []const u8) ConnectError!Started {
    const addr = try sockaddrOf(path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.EngineUnreachable;
    errdefer sys.close(fd);
    cloexec(fd);
    noSigpipe(fd);
    setNonBlocking(fd) catch |err| switch (err) {
        error.NonBlockingFailed => return error.EngineUnreachable,
    };
    while (true) {
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0) return .{ .fd = fd, .pending = false };
        switch (c.errno(@as(c_int, -1))) {
            .INTR => continue,
            .INPROGRESS, .AGAIN => return .{ .fd = fd, .pending = true },
            else => return error.EngineUnreachable,
        }
    }
}

/// Whether a pending connection of `connectStarted`, now writable, was made.
pub fn connectEnded(fd: Fd) bool {
    var err: c_int = 0;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, @ptrCast(&err), &len) != 0) return false;
    return err == 0;
}

pub const AcceptError = error{
    /// The process or the system has no descriptor left. Linux keeps the connection waiting, so
    /// the socket stays readable until a descriptor is freed; macOS drops it.
    TooManyOpen,
    AcceptFailed,
};

/// Takes the next connection, or null when none is waiting. A failure is never taken for an
/// empty queue: a loop that waits for the socket to be readable would spin on it.
pub fn acceptNext(listen_fd: Fd) AcceptError!?Fd {
    while (true) {
        const fd = c.accept(listen_fd, null, null);
        if (fd >= 0) {
            cloexec(fd);
            noSigpipe(fd);
            return fd;
        }
        switch (c.errno(fd)) {
            .INTR => continue,
            // The peer went away before its connection was taken: the next one may be there.
            .CONNABORTED, .PROTO => continue,
            .AGAIN => return null,
            .MFILE, .NFILE => return error.TooManyOpen,
            else => return error.AcceptFailed,
        }
    }
}

extern "c" fn getpeereid(fd: c_int, euid: *c.uid_t, egid: *c.gid_t) c_int;

const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// Whether the peer of `fd` is the user `expected`, as the kernel knows it. It reads nothing
/// from the socket. Both the engine, of a caller, and the client, of the engine, check it before
/// one byte of a message passes.
pub fn peerIs(fd: Fd, expected: sys.Uid) bool {
    const uid = peerUid(fd) orelse return false;
    return uid == expected;
}

/// The user on the other end of a Unix socket, as the kernel knows it. It reads nothing from the
/// socket.
pub fn peerUid(fd: Fd) ?sys.Uid {
    if (sys.is_darwin) {
        var uid: c.uid_t = undefined;
        var gid: c.gid_t = undefined;
        if (getpeereid(fd, &uid, &gid) != 0) return null;
        return uid;
    } else {
        var cred: Ucred = undefined;
        var len: c.socklen_t = @sizeOf(Ucred);
        if (c.getsockopt(fd, c.SOL.SOCKET, std.os.linux.SO.PEERCRED, &cred, &len) != 0) return null;
        return cred.uid;
    }
}

/// Bounds how long one send or receive may wait, so a peer that stops mid-frame is dropped.
pub fn setTimeouts(fd: Fd, ms: u32) void {
    const tv: c.timeval = .{ .sec = @intCast(ms / 1000), .usec = @intCast((ms % 1000) * 1000) };
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &tv, @sizeOf(c.timeval));
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVTIMEO, &tv, @sizeOf(c.timeval));
}

pub fn sendAll(fd: Fd, bytes: []const u8) SendError!void {
    const flags: u32 = if (builtin.os.tag == .linux) std.os.linux.MSG.NOSIGNAL else 0;
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = c.send(fd, bytes[done..].ptr, bytes.len - done, flags);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.SendFailed,
        };
        if (rc == 0) return error.SendFailed;
        done += @intCast(rc);
    }
}

/// Reads exactly `buf.len` bytes; returns fewer only at the end of the stream.
pub fn recvFull(fd: Fd, buf: []u8) RecvError!usize {
    var count: u64 = 0;
    return recvCounted(fd, buf, &count);
}

/// As `recvFull`, adding every byte read to `count`, also the bytes of a read that then fails.
pub fn recvCounted(fd: Fd, buf: []u8, count: *u64) RecvError!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = c.read(fd, buf[done..].ptr, buf.len - done);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.RecvFailed,
        };
        if (rc == 0) break;
        done += @intCast(rc);
        count.* += @intCast(rc);
    }
    return done;
}

/// Reads what is there, up to `buf.len` bytes, without waiting: the bytes read, `0` at the end
/// of the stream, or null when nothing is there yet.
pub fn recvSome(fd: Fd, buf: []u8) RecvError!?usize {
    while (true) {
        const rc = c.read(fd, buf.ptr, buf.len);
        if (rc >= 0) return @intCast(rc);
        switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => return null,
            else => return error.RecvFailed,
        }
    }
}

/// How many bytes wait on `fd` to be read: 0 when none, or when it cannot be told.
pub fn bytesWaiting(fd: Fd) usize {
    var n: c_int = 0;
    if (ioctl(fd, fionread, &n) != 0 or n < 0) return 0;
    return @intCast(n);
}

/// `FIONREAD`, which Zig's `std` names for Linux and not for macOS, where it is
/// `_IOR('f', 127, int)`.
const fionread: c_ulong = if (sys.is_darwin) 0x4004667f else std.os.linux.T.FIONREAD;

extern "c" fn ioctl(fd: Fd, request: c_ulong, ...) c_int;

/// Sends what the socket takes now, without waiting; returns the bytes sent.
pub fn sendSome(fd: Fd, bytes: []const u8) SendError!usize {
    const flags: u32 = if (builtin.os.tag == .linux) std.os.linux.MSG.NOSIGNAL else 0;
    while (true) {
        const rc = c.send(fd, bytes.ptr, bytes.len, flags);
        if (rc >= 0) return @intCast(rc);
        switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => return error.SendFailed,
        }
    }
}

pub const PollError = error{PollFailed};
/// A wait of `pollReadable`, whose time comes from its caller, fails by name on a time no wait
/// has.
pub const WaitError = PollError || error{InvalidTimeout};

/// Whether a read of `fd` would not wait, within `timeout_ms` (-1 waits for ever): it has bytes,
/// its peer closed, or its socket holds an error, which the read then returns. A descriptor that
/// is not open, and a `poll` that fails, are `PollFailed`, never readable. An interrupted wait
/// goes on for the time left. A time below -1 is `InvalidTimeout`, and nothing is waited for: it
/// comes from the caller, and a caller's mistake never stops the process.
pub fn pollReadable(fd: Fd, timeout_ms: i32) WaitError!bool {
    if (timeout_ms < -1) return error.InvalidTimeout;
    const deadline: ?u64 = if (timeout_ms > 0)
        (sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return error.PollFailed,
        }) + @as(u64, @intCast(timeout_ms)) * std.time.ns_per_ms
    else
        null;
    var wait = timeout_ms;
    var fds = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = c.poll(&fds, 1, wait);
        if (rc > 0) {
            if (fds[0].revents & c.POLL.NVAL != 0) return error.PollFailed;
            return fds[0].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0;
        }
        if (rc == 0) return false;
        switch (c.errno(rc)) {
            .INTR => if (deadline) |d| {
                const now = sys.tryAwakeNs() catch |err| switch (err) {
                    error.ClockFailed => return error.PollFailed,
                };
                if (now >= d) return false;
                const left_ms = (d - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
                wait = @intCast(@min(left_ms, @as(u64, @intCast(timeout_ms))));
            },
            else => return error.PollFailed,
        }
    }
}

/// A descriptor `pollMany` waits on: what it waits for, and what it found.
pub const PollFd = c.pollfd;
/// Bytes can be read.
pub const poll_in: i16 = c.POLL.IN;
/// Bytes can be sent.
pub const poll_out: i16 = c.POLL.OUT;
/// A read would not wait, as `pollReadable` says: bytes, a peer that closed, or an error the
/// read returns.
pub const poll_readable: i16 = c.POLL.IN | c.POLL.HUP | c.POLL.ERR;
/// The peer takes nothing more: the connection is closed both ways.
pub const poll_hup: i16 = c.POLL.HUP;
/// The socket holds an error.
pub const poll_err: i16 = c.POLL.ERR;

/// Waits until one of `fds` is ready, or for `timeout_ms`, and returns how many are. A wait a
/// signal cut short has none ready: every `revents` is 0, and the caller waits again on its next
/// turn. A `poll` that fails for any other reason, which would fail again at once, is
/// `PollFailed`.
pub fn pollMany(fds: []PollFd, timeout_ms: i32) PollError!usize {
    std.debug.assert(timeout_ms >= -1);
    for (fds) |*f| f.revents = 0;
    const rc = c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    if (rc >= 0) return @intCast(rc);
    switch (c.errno(rc)) {
        .INTR => {
            for (fds) |*f| f.revents = 0;
            return 0;
        },
        else => return error.PollFailed,
    }
}

/// Makes reads and writes of `fd` return at once rather than wait.
pub fn setNonBlocking(fd: Fd) error{NonBlockingFailed}!void {
    return sys.setNonBlocking(fd);
}

/// Closes a socket, a listening one or a connection.
pub fn close(fd: Fd) void {
    sys.close(fd);
}

/// Removes the socket file a listener left at `path`; one that is not there needs no removing.
pub fn removeSocketFile(path: [:0]const u8) error{WriteFailed}!void {
    return sys.unlink(path);
}

// ---------------------------------------------------------------------------------------------
// Frames
// ---------------------------------------------------------------------------------------------

pub const frame_size_max = api.header_size + api.body_size_max;
pub const FrameBuf = [frame_size_max]u8;

pub const Message = struct {
    header: api.Header,
    body: []u8,
};

/// What came in on a connection.
pub const Received = union(enum) {
    message: Message,
    /// The peer closed the connection between two frames.
    closed,
    /// The frame failed a check that the protocol answers: send this error, then close.
    refuse: api.ErrorCode,
    /// The frame failed a check that is answered by closing.
    bad,
};

/// Reads one frame into `buf`. `read_count` grows by every byte read.
pub fn readFrame(fd: Fd, buf: *FrameBuf, read_count: *u64) Received {
    const head = buf[0..api.header_size];
    const got = recvCounted(fd, head, read_count) catch |err| switch (err) {
        error.RecvFailed => return .bad,
    };
    if (got == 0) return .closed;
    if (got != api.header_size) return .bad;
    const header = api.decodeHeader(head) catch |err| switch (api.headerVerdict(err)) {
        .close => return .bad,
        .refuse => |code| return .{ .refuse = code },
    };
    const body = buf[api.header_size..][0..header.body_size];
    const n = recvCounted(fd, body, read_count) catch |err| switch (err) {
        error.RecvFailed => return .bad,
    };
    if (n != body.len) return .bad;
    api.checkFrame(header, body) catch |err| switch (api.frameVerdict(err)) {
        .close => return .bad,
        .refuse => |code| return .{ .refuse = code },
    };
    return .{ .message = .{ .header = header, .body = body } };
}

/// The nonce of a message that echoes none: a `hello`, and every message the engine sends.
pub const no_nonce: [api.nonce_size]u8 = @splat(0);

/// Encodes `value` as the body of a message of `kind` and sends it, using `buf` for the frame,
/// with `nonce` in its header: the one the connection's `welcome` gave, or `no_nonce`.
pub fn sendMessage(
    fd: Fd,
    buf: *FrameBuf,
    comptime kind: api.Kind,
    session: u64,
    number: u64,
    nonce: *const [api.nonce_size]u8,
    value: *const api.Body(kind),
) SendError!void {
    const body = api.encodeToBuffer(api.Body(kind), value, buf[api.header_size..]) catch |err| switch (err) {
        // Every body fits in a frame: the protocol checks it when compiling.
        error.NoSpace => return error.SendFailed,
    };
    try sendRaw(fd, buf, kind, session, number, nonce, body.len);
}

/// Encodes a whole message of `kind` into `buf` and returns its bytes.
pub fn encodeMessage(buf: *FrameBuf, comptime kind: api.Kind, session: u64, number: u64, nonce: *const [api.nonce_size]u8, value: *const api.Body(kind)) []const u8 {
    const body = api.encodeToBuffer(api.Body(kind), value, buf[api.header_size..]) catch |err| switch (err) {
        // Every body fits in a frame: the protocol checks it when compiling.
        error.NoSpace => unreachable,
    };
    const header: api.Header = .{
        .version = api.version,
        .kind = kind,
        .body_size = @intCast(body.len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
        .nonce = nonce.*,
    };
    api.encodeHeader(header, buf[0..api.header_size]);
    return buf[0 .. api.header_size + body.len];
}

/// Sends the frame whose body is already in `buf` after the header.
pub fn sendRaw(fd: Fd, buf: *FrameBuf, kind: api.Kind, session: u64, number: u64, nonce: *const [api.nonce_size]u8, body_len: usize) SendError!void {
    const body = buf[api.header_size..][0..body_len];
    const header: api.Header = .{
        .version = api.version,
        .kind = kind,
        .body_size = @intCast(body_len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
        .nonce = nonce.*,
    };
    api.encodeHeader(header, buf[0..api.header_size]);
    try sendAll(fd, buf[0 .. api.header_size + body_len]);
}

/// Decodes a message's body as `kind` expects.
pub fn decodeBody(comptime kind: api.Kind, msg: *const Message, out: *api.Body(kind)) api.DecodeError!void {
    if (msg.header.kind != kind) return error.InvalidTag;
    try api.decodeAll(api.Body(kind), msg.body, out);
}

test "a frame goes through a socket pair, and a bad one is refused" {
    var fds: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds));
    defer sys.close(fds[0]);
    defer sys.close(fds[1]);
    try std.testing.expectEqual(sys.geteuid(), peerUid(fds[0]).?);

    const buf = try std.testing.allocator.create(FrameBuf);
    defer std.testing.allocator.destroy(buf);
    const welcome: api.Welcome = .{ .version = api.version, .history = @fromBackingInt(5), .last_event = @fromBackingInt(9), .nonce = @splat(4) };
    try sendMessage(fds[0], buf, .welcome, 0, 0, &no_nonce, &welcome);
    var count: u64 = 0;
    const got = readFrame(fds[1], buf, &count);
    var back: api.Welcome = undefined;
    try decodeBody(.welcome, &got.message, &back);
    try std.testing.expectEqual(welcome, back);

    // A CRC that does not match closes.
    try sendMessage(fds[0], buf, .welcome, 0, 0, &no_nonce, &welcome);
    var raw: [api.header_size + 64]u8 = undefined;
    _ = try recvFull(fds[1], raw[0..api.header_size]);
    raw[12] ^= 1;
    const body_len = std.mem.readInt(u32, raw[8..12], .little);
    _ = try recvFull(fds[1], raw[api.header_size..][0..body_len]);
    try sendAll(fds[0], raw[0 .. api.header_size + body_len]);
    try std.testing.expectEqual(Received.bad, readFrame(fds[1], buf, &count));
}

/// A listening socket under a fresh path, not blocking, and its path.
const TestListener = struct {
    fd: Fd,
    path_buf: sys.PathBuf,
    path_len: usize,

    fn make() !TestListener {
        var l: TestListener = .{ .fd = -1, .path_buf = undefined, .path_len = 0 };
        var rnd: [8]u8 = undefined;
        try sys.randomBytes(&rnd);
        const p = try sys.pathZ(&l.path_buf, "/tmp/silo-sock-{x}", .{std.mem.readInt(u64, &rnd, .little)});
        l.path_len = p.len;
        l.fd = try listen(p);
        try sys.setNonBlocking(l.fd);
        return l;
    }

    fn path(l: *const TestListener) [:0]const u8 {
        return l.path_buf[0..l.path_len :0];
    }

    fn deinit(l: *TestListener) void {
        sys.close(l.fd);
        sys.unlink(l.path()) catch |err| switch (err) {
            error.WriteFailed => @panic("the test socket cannot be removed"),
        };
    }
};

/// Lowers the limit on open descriptors to the lowest free one, so that the next call that
/// makes a descriptor fails with `EMFILE`; `restore` puts it back.
const FdLimit = struct {
    saved: c.rlimit,

    fn exhaust() !FdLimit {
        var saved: c.rlimit = undefined;
        if (c.getrlimit(.NOFILE, &saved) != 0) return error.TestUnexpectedResult;
        const lowest = c.dup(0);
        if (lowest < 0) return error.TestUnexpectedResult;
        sys.close(lowest);
        var low = saved;
        low.cur = @intCast(lowest);
        if (c.setrlimit(.NOFILE, &low) != 0) return error.TestUnexpectedResult;
        return .{ .saved = saved };
    }

    fn restore(self: *const FdLimit) void {
        if (c.setrlimit(.NOFILE, &self.saved) != 0) @panic("the limit on descriptors cannot be restored");
    }
};

test "an accept that fails is not a socket with nothing waiting" {
    var l = try TestListener.make();
    defer l.deinit();
    // Nothing waiting.
    try std.testing.expectEqual(@as(?Fd, null), try acceptNext(l.fd));
    const peer = try connect(l.path());
    defer sys.close(peer);
    try std.testing.expect(try pollReadable(l.fd, 1000));
    {
        // Out of descriptors. Taken for "nothing waiting", this failure makes a loop that waits
        // for the socket to be readable spin, on Linux, where the connection stays waiting.
        const limit = try FdLimit.exhaust();
        defer limit.restore();
        try std.testing.expectError(error.TooManyOpen, acceptNext(l.fd));
    }
    const again = try connect(l.path());
    defer sys.close(again);
    try std.testing.expect(try pollReadable(l.fd, 1000));
    const fd = (try acceptNext(l.fd)).?;
    defer sys.close(fd);
    try std.testing.expectEqual(sys.geteuid(), peerUid(fd).?);
    // Linux kept the first connection waiting.
    if (try acceptNext(l.fd)) |first| sys.close(first);
    try std.testing.expectEqual(@as(?Fd, null), try acceptNext(l.fd));
    // A socket that does not listen cannot accept: a failure, not an empty queue.
    try std.testing.expectError(error.AcceptFailed, acceptNext(peer));
}

test "a wait on a descriptor that is not open fails, and is never readable" {
    var fds: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds));
    defer sys.close(fds[0]);
    try std.testing.expect(!try pollReadable(fds[1], 0));
    // A time no wait has is refused by name, before anything is waited for.
    try std.testing.expectError(error.InvalidTimeout, pollReadable(fds[1], -2));
    try std.testing.expectError(error.InvalidTimeout, pollReadable(fds[1], std.math.minInt(i32)));
    try sendAll(fds[0], "x");
    try std.testing.expect(try pollReadable(fds[1], 1000));
    sys.close(fds[1]);
    try std.testing.expectError(error.PollFailed, pollReadable(fds[1], 0));
    // The peer gone: readable, and the read says the stream ended.
    var pair: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer sys.close(pair[0]);
    sys.close(pair[1]);
    try std.testing.expect(try pollReadable(pair[0], 1000));
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 0), try recvSome(pair[0], &buf));
}

test "a frame is refused at every limit, and a peer that stops mid-frame is dropped" {
    var fds: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds));
    defer sys.close(fds[1]);
    const buf = try std.testing.allocator.create(FrameBuf);
    defer std.testing.allocator.destroy(buf);
    var count: u64 = 0;
    const good: api.Header = .{ .version = api.version, .kind = .welcome, .body_size = 0, .body_crc = api.crc32c(""), .session = 0, .number = 0 };
    var head: [api.header_size]u8 = undefined;

    // A body announced past the largest closes; a version this build does not read is refused
    // by name; a magic that is not the protocol's closes.
    var big = good;
    big.body_size = api.body_size_max + 1;
    api.encodeHeader(big, &head);
    try sendAll(fds[0], &head);
    try std.testing.expectEqual(Received.bad, readFrame(fds[1], buf, &count));
    var newer = good;
    newer.version = api.version + 1;
    api.encodeHeader(newer, &head);
    try sendAll(fds[0], &head);
    try std.testing.expectEqual(Received{ .refuse = .version_unsupported }, readFrame(fds[1], buf, &count));
    api.encodeHeader(good, &head);
    head[0] = 'X';
    try sendAll(fds[0], &head);
    try std.testing.expectEqual(Received.bad, readFrame(fds[1], buf, &count));
    // The largest body passes.
    var max_body = good;
    max_body.body_size = api.body_size_max;
    const body = buf[api.header_size..][0..api.body_size_max];
    @memset(body, 0x5a);
    max_body.body_crc = api.crc32c(body);
    api.encodeHeader(max_body, &head);
    const copy = try std.testing.allocator.dupe(u8, body);
    defer std.testing.allocator.free(copy);
    // The frame is larger than the socket's buffer: it is sent while it is read.
    const sender = try std.Thread.spawn(.{}, struct {
        fn send(fd: Fd, h: *const [api.header_size]u8, b: []const u8) void {
            sendAll(fd, h) catch |err| switch (err) {
                error.SendFailed => @panic("the test frame cannot be sent"),
            };
            sendAll(fd, b) catch |err| switch (err) {
                error.SendFailed => @panic("the test frame cannot be sent"),
            };
        }
    }.send, .{ fds[0], &head, copy });
    const got = readFrame(fds[1], buf, &count);
    sender.join();
    try std.testing.expectEqual(@as(u32, api.body_size_max), got.message.header.body_size);

    // A header cut short, then a body cut short, by a peer that stops.
    api.encodeHeader(good, &head);
    try sendAll(fds[0], head[0..10]);
    sys.close(fds[0]);
    try std.testing.expectEqual(Received.bad, readFrame(fds[1], buf, &count));
    try std.testing.expectEqual(Received.closed, readFrame(fds[1], buf, &count));

    var pair: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer sys.close(pair[1]);
    var short = good;
    short.body_size = 10;
    short.body_crc = api.crc32c("0123456789");
    api.encodeHeader(short, &head);
    try sendAll(pair[0], &head);
    try sendAll(pair[0], "01234");
    sys.close(pair[0]);
    try std.testing.expectEqual(Received.bad, readFrame(pair[1], buf, &count));
    try std.testing.expectEqual(@as(u64, api.header_size * 5 + api.body_size_max + 10 + 5), count);
}

test "a wait on many descriptors finds the ready ones, and one that is not open is never ready" {
    var pair: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer sys.close(pair[0]);
    defer sys.close(pair[1]);
    var other: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &other));
    defer sys.close(other[0]);
    defer sys.close(other[1]);
    var fds = [_]PollFd{
        .{ .fd = pair[1], .events = poll_in, .revents = 0 },
        .{ .fd = other[1], .events = poll_in, .revents = 0 },
    };
    try std.testing.expectEqual(@as(usize, 0), try pollMany(&fds, 0));
    try sendAll(pair[0], "x");
    try std.testing.expectEqual(@as(usize, 1), try pollMany(&fds, 1000));
    try std.testing.expect(fds[0].revents & poll_readable != 0);
    try std.testing.expectEqual(@as(i16, 0), fds[1].revents);
    // More descriptors than the process may have open: the wait fails, by name, every time.
    var limit: c.rlimit = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.getrlimit(.NOFILE, &limit));
    const low: c.rlimit = .{ .cur = 1, .max = limit.max };
    try std.testing.expectEqual(@as(c_int, 0), c.setrlimit(.NOFILE, &low));
    const failed = pollMany(&fds, 0);
    try std.testing.expectEqual(@as(c_int, 0), c.setrlimit(.NOFILE, &limit));
    try std.testing.expectError(error.PollFailed, failed);
}

test "a helper socket is {data}/h/<hex16>.sock, and a path a Unix socket cannot take is refused" {
    var buf: [path_len_max + 1]u8 = undefined;
    const p = try helperSocketPath(&buf, "/Users/u/Library/Silo", 0xabc);
    try std.testing.expectEqualStrings("/Users/u/Library/Silo/h/0000000000000abc.sock", p);
    try std.testing.expectEqual(@as(u8, 0), p.ptr[p.len]);
    const big = try helperSocketPath(&buf, "/d", std.math.maxInt(u64));
    try std.testing.expectEqualStrings("/d/h/ffffffffffffffff.sock", big);
    // 103 bytes is the longest: 79 of directory, 3 + 16 + 5 of the rest.
    var dir: [80]u8 = @splat('d');
    dir[0] = '/';
    try std.testing.expectEqual(@as(usize, 103), (try helperSocketPath(&buf, dir[0..79], 0x0123456789abcdef)).len);
    try std.testing.expectEqualStrings("0123456789abcdef.sock", buf[103 - 21 .. 103]);
    try std.testing.expectError(error.PathTooLong, helperSocketPath(&buf, &dir, 1));
    try std.testing.expectError(error.BadPath, helperSocketPath(&buf, "/data\x00/x", 1));
    try std.testing.expect(path_len_max >= helper_path_max);
}
