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

/// Takes the next connection, or null when none is waiting.
pub fn accept(listen_fd: Fd) ?Fd {
    while (true) {
        const fd = c.accept(listen_fd, null, null);
        if (fd >= 0) {
            cloexec(fd);
            noSigpipe(fd);
            return fd;
        }
        switch (c.errno(fd)) {
            .INTR => continue,
            else => return null,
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

/// Whether `fd` has bytes to read within `timeout_ms` (-1 waits for ever).
pub fn waitReadable(fd: Fd, timeout_ms: i32) bool {
    var fds = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = c.poll(&fds, 1, timeout_ms);
        if (rc > 0) return true;
        if (rc == 0) return false;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return true,
        }
    }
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

/// Encodes `value` as the body of a message of `kind` and sends it, using `buf` for the frame.
pub fn sendMessage(
    fd: Fd,
    buf: *FrameBuf,
    comptime kind: api.Kind,
    session: u64,
    number: u64,
    value: *const api.Body(kind),
) SendError!void {
    const body = api.encodeToBuffer(api.Body(kind), value, buf[api.header_size..]) catch |err| switch (err) {
        // Every body fits in a frame: the protocol checks it when compiling.
        error.NoSpace => return error.SendFailed,
    };
    try sendRaw(fd, buf, kind, session, number, body.len);
}

/// Encodes a whole message of `kind` into `buf` and returns its bytes.
pub fn encodeMessage(buf: *FrameBuf, comptime kind: api.Kind, session: u64, number: u64, value: *const api.Body(kind)) []const u8 {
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
    };
    api.encodeHeader(header, buf[0..api.header_size]);
    return buf[0 .. api.header_size + body.len];
}

/// Sends the frame whose body is already in `buf` after the header.
pub fn sendRaw(fd: Fd, buf: *FrameBuf, kind: api.Kind, session: u64, number: u64, body_len: usize) SendError!void {
    const body = buf[api.header_size..][0..body_len];
    const header: api.Header = .{
        .version = api.version,
        .kind = kind,
        .body_size = @intCast(body_len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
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
    const welcome: api.Welcome = .{ .version = 1, .history = @fromBackingInt(5), .last_event = @fromBackingInt(9) };
    try sendMessage(fds[0], buf, .welcome, 0, 0, &welcome);
    var count: u64 = 0;
    const got = readFrame(fds[1], buf, &count);
    var back: api.Welcome = undefined;
    try decodeBody(.welcome, &got.message, &back);
    try std.testing.expectEqual(welcome, back);

    // A CRC that does not match closes.
    try sendMessage(fds[0], buf, .welcome, 0, 0, &welcome);
    var raw: [api.header_size + 64]u8 = undefined;
    _ = try recvFull(fds[1], raw[0..api.header_size]);
    raw[12] ^= 1;
    const body_len = std.mem.readInt(u32, raw[8..12], .little);
    _ = try recvFull(fds[1], raw[api.header_size..][0..body_len]);
    try sendAll(fds[0], raw[0 .. api.header_size + body_len]);
    try std.testing.expectEqual(Received.bad, readFrame(fds[1], buf, &count));
}
