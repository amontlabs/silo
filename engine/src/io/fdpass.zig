//! A descriptor passed over a Unix socket (`SCM_RIGHTS`), the one implementation the engine, the
//! helper and `silo proxy` share.
//!
//! - **One byte, one descriptor.** A message is one byte of data with exactly one descriptor.
//!   A byte with none is a refusal, and so is a message with a second descriptor or a control
//!   message cut short (`MSG_CTRUNC`).
//! - **Nothing leaks.** Every descriptor a refused message carried is closed here, whichever
//!   control message it came in; the buffer holds as many as the kernel passes in one message
//!   (`fds_max`).
//! - **Close-on-exec.** A received descriptor never reaches a program the receiver runs
//!   (on Linux `MSG_CMSG_CLOEXEC` sets it as the descriptor arrives; macOS has no such flag, so
//!   `FD_CLOEXEC` is set with `fcntl` right after `recvmsg`, and a descriptor is never left open
//!   without it by the time `recv` returns).
//! - **No signal.** A write to a socket whose peer left is an error, never SIGPIPE
//!   (`SO_NOSIGPIPE` on macOS, `MSG_NOSIGNAL` on Linux).

const std = @import("std");
const sys = @import("sys.zig");
const socket = @import("socket.zig");
const c = std.c;

pub const Fd = sys.Fd;

pub const SendError = error{SendFailed};
pub const RecvError = error{
    /// The socket cannot receive.
    RecvFailed,
    /// The peer left before it sent anything.
    Closed,
    /// What arrived holds no descriptor, more than one, or a message cut short.
    Refused,
};

/// The room for descriptors in one message: more than the kernel passes at once (Linux's
/// `SCM_MAX_FD` is 253, macOS takes 254, one 2048-byte cluster). The buffer holds them all, since
/// macOS installs every descriptor of a message in the receiver before it cuts the control
/// message to the buffer, and a buffer too small to name them would leave the others open where
/// nothing can close them.
pub const fds_max = 512;

const hdr_size = @sizeOf(c.cmsghdr);
const data_off = std.mem.alignForward(usize, hdr_size, c.cmsg_align);
const cmsg_len = data_off + @sizeOf(c_int);
const cmsg_space = data_off + std.mem.alignForward(usize, @sizeOf(c_int), c.cmsg_align);
const SendControl = extern struct { bytes: [cmsg_space]u8 align(@alignOf(c.cmsghdr)) };
const RecvControl = extern struct {
    bytes: [data_off + std.mem.alignForward(usize, fds_max * @sizeOf(c_int), c.cmsg_align)]u8 align(@alignOf(c.cmsghdr)),
};
const ctrunc: u32 = if (sys.is_darwin) 0x20 else std.os.linux.MSG.CTRUNC;
const cmsg_cloexec: u32 = if (sys.is_darwin) 0 else std.os.linux.MSG.CMSG_CLOEXEC;
const nosignal: u32 = if (sys.is_darwin) 0 else std.os.linux.MSG.NOSIGNAL;

/// A write to a socket whose peer is gone is an error, not a signal.
pub fn noSigpipe(sock: Fd) void {
    if (sys.is_darwin) {
        const one: c_int = 1;
        _ = c.setsockopt(sock, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
}

/// Sends `fd` over `sock` with one byte of data. `fd` stays open here.
pub fn send(sock: Fd, fd: Fd) SendError!void {
    noSigpipe(sock);
    var byte = [1]u8{0};
    var iov = [1]c.iovec_const{.{ .base = &byte, .len = 1 }};
    var control: SendControl = .{ .bytes = @splat(0) };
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
        const rc = c.sendmsg(sock, &msg, nosignal);
        if (rc == 1) return;
        if (rc >= 0) return error.SendFailed;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.SendFailed,
        }
    }
}

/// Receives the descriptor sent over `sock`, the caller's to close, close-on-exec. One byte with
/// none is `Refused`, and so is a message with anything but exactly one descriptor or one cut
/// short: every descriptor it carried is closed.
pub fn recv(sock: Fd) RecvError!Fd {
    var byte: [1]u8 = undefined;
    var iov = [1]c.iovec{.{ .base = &byte, .len = 1 }};
    var control: RecvControl = .{ .bytes = @splat(0) };
    var msg: c.msghdr = std.mem.zeroes(c.msghdr);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &control;
    msg.controllen = @intCast(control.bytes.len);
    var rc: isize = 0;
    while (true) {
        rc = c.recvmsg(sock, &msg, cmsg_cloexec);
        if (rc >= 0) break;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.RecvFailed,
        }
    }
    const have: usize = @min(@as(usize, @intCast(msg.controllen)), control.bytes.len);
    var got: ?Fd = null;
    var count: usize = 0;
    var off: usize = 0;
    // Every descriptor of every control message: the first kept, the others closed.
    while (off + hdr_size <= have) {
        const hdr: *const c.cmsghdr = @ptrCast(@alignCast(&control.bytes[off]));
        // A message cut short may claim more than it holds: the descriptors it holds are closed.
        const len: usize = @min(@as(usize, @intCast(hdr.len)), have - off);
        if (len < hdr_size) break;
        if (hdr.level == c.SOL.SOCKET and hdr.type == c.SCM.RIGHTS and len >= data_off) {
            var at = off + data_off;
            while (at + @sizeOf(c_int) <= off + len) : (at += @sizeOf(c_int)) {
                var number: c_int = undefined;
                @memcpy(std.mem.asBytes(&number), control.bytes[at..][0..@sizeOf(c_int)]);
                if (number < 0) continue;
                count += 1;
                if (got == null) got = number else sys.close(number);
            }
        }
        off += std.mem.alignForward(usize, len, c.cmsg_align);
    }
    const one = rc == 1 and count == 1 and msg.flags & ctrunc == 0;
    const fd = got orelse return if (rc == 0) error.Closed else error.Refused;
    if (!one or c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
        sys.close(fd);
        return error.Refused;
    }
    return fd;
}

const testing = std.testing;

fn pair() ![2]Fd {
    var fds: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.TestUnexpectedResult;
    return fds;
}

/// Sends `fds` in one `SCM_RIGHTS` message, with `data` as its bytes.
fn sendMany(sock: Fd, data: []const u8, fds: []const c_int) !void {
    var iov = [1]c.iovec_const{.{ .base = data.ptr, .len = data.len }};
    const off = std.mem.alignForward(usize, @sizeOf(c.cmsghdr), c.cmsg_align);
    var control: extern struct { bytes: [2112]u8 align(@alignOf(c.cmsghdr)) } = .{ .bytes = @splat(0) };
    const hdr: *c.cmsghdr = @ptrCast(&control.bytes);
    const len = off + fds.len * @sizeOf(c_int);
    hdr.len = @intCast(len);
    hdr.level = c.SOL.SOCKET;
    hdr.type = c.SCM.RIGHTS;
    @memcpy(control.bytes[off..len], std.mem.sliceAsBytes(fds));
    var msg: c.msghdr_const = std.mem.zeroes(c.msghdr_const);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &control;
    msg.controllen = @intCast(std.mem.alignForward(usize, len, c.cmsg_align));
    if (c.sendmsg(sock, &msg, 0) != @as(isize, @intCast(data.len))) return error.TestUnexpectedResult;
}

/// `n` pipes: their read ends, set non-blocking, and their write ends.
const Pipes = struct {
    read: [24]Fd = undefined,
    write: [24]Fd = undefined,
    n: usize,

    fn make(n: usize) !Pipes {
        var p: Pipes = .{ .n = 0 };
        for (0..n) |i| {
            var ends: [2]c.fd_t = undefined;
            if (c.pipe(&ends) != 0) return error.TestUnexpectedResult;
            p.read[i] = ends[0];
            p.write[i] = ends[1];
            p.n += 1;
            try socket.setNonBlocking(ends[0]);
        }
        return p;
    }

    fn closeWrites(p: *Pipes) void {
        for (p.write[0..p.n]) |w| sys.close(w);
    }

    fn deinit(p: *Pipes) void {
        for (p.read[0..p.n]) |r| sys.close(r);
    }

    /// Whether every write end is closed everywhere: each read end sees the end of the stream.
    fn allEnded(p: *const Pipes) bool {
        var b: [1]u8 = undefined;
        for (p.read[0..p.n]) |r| if (c.read(r, &b, 1) != 0) return false;
        return true;
    }
};

test "a descriptor sent over a socket is the same open file on the other side, close-on-exec" {
    const sock = try pair();
    defer sys.close(sock[0]);
    defer sys.close(sock[1]);
    const data = try pair();
    defer sys.close(data[0]);
    try send(sock[0], data[1]);
    sys.close(data[1]);
    const got = try recv(sock[1]);
    defer sys.close(got);
    try testing.expect(c.fcntl(got, c.F.GETFD) & c.FD_CLOEXEC != 0);
    try sys.writeAll(data[0], "ping");
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try sys.readFull(got, &buf));
    try testing.expectEqualStrings("ping", &buf);
    try sys.writeAll(got, "pong");
    try testing.expectEqual(@as(usize, 4), try sys.readFull(data[0], &buf));
    try testing.expectEqualStrings("pong", &buf);
}

test "the descriptor is open in the receiver after the sender closes its own" {
    const sock = try pair();
    defer sys.close(sock[0]);
    defer sys.close(sock[1]);
    const data = try pair();
    try send(sock[0], data[1]);
    sys.close(data[1]);
    sys.close(data[0]);
    const got = try recv(sock[1]);
    defer sys.close(got);
    // The other end is closed: a read sees the end of the stream.
    var buf: [1]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try sys.readFull(got, &buf));
}

test "a byte with no descriptor is refused, a socket that left is closed, a bad one fails" {
    const sock = try pair();
    defer sys.close(sock[0]);
    try sys.writeAll(sock[0], "x");
    try testing.expectError(error.Refused, recv(sock[1]));
    // The peer left with nothing sent.
    sys.close(sock[1]);
    try testing.expectError(error.Closed, recv(sock[0]));
    // A send to a peer that left is an error, never SIGPIPE.
    const data = try pair();
    defer sys.close(data[0]);
    defer sys.close(data[1]);
    try testing.expectError(error.SendFailed, send(sock[0], data[0]));
    try testing.expectError(error.SendFailed, send(sock[0], -1));
    try testing.expectError(error.SendFailed, send(-1, 0));
    try testing.expectError(error.RecvFailed, recv(-1));
}

test "a message with several descriptors, up to a full one, is refused and none of them leaks" {
    const sock = try pair();
    defer sys.close(sock[0]);
    defer sys.close(sock[1]);
    for ([_]usize{ 2, 3, 12, 24 }) |n| {
        var p = try Pipes.make(n);
        defer p.deinit();
        var fds: [24]c_int = undefined;
        for (0..n) |i| fds[i] = p.write[i];
        try sendMany(sock[0], "x", fds[0..n]);
        p.closeWrites();
        try testing.expectError(error.Refused, recv(sock[1]));
        try testing.expect(p.allEnded());
    }
}

test "a message with the most descriptors the kernel passes is refused and not one of them leaks" {
    // The same pipe's write end, once for every slot: the receiver gets that many descriptors.
    const n: usize = if (sys.is_darwin) 254 else 253;
    var limit: c.rlimit = undefined;
    try testing.expectEqual(@as(c_int, 0), c.getrlimit(.NOFILE, &limit));
    const raised: c.rlimit = .{ .cur = @min(limit.max, 4096), .max = limit.max };
    if (raised.cur > limit.cur) try testing.expectEqual(@as(c_int, 0), c.setrlimit(.NOFILE, &raised));
    defer _ = c.setrlimit(.NOFILE, &limit);
    const sock = try pair();
    defer sys.close(sock[0]);
    defer sys.close(sock[1]);
    var p = try Pipes.make(1);
    defer p.deinit();
    var fds: [254]c_int = undefined;
    for (fds[0..n]) |*f| f.* = p.write[0];
    try sendMany(sock[0], "x", fds[0..n]);
    p.closeWrites();
    try testing.expectError(error.Refused, recv(sock[1]));
    try testing.expect(p.allEnded());
}
