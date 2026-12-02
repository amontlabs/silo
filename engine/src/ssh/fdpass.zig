//! A descriptor sent over a Unix socket (`SCM_RIGHTS`). ssh runs its proxy with `ProxyUseFdpass
//! yes` in two directions of this: the proxy sends ssh the connected socket, one byte of data
//! with the descriptor, and ssh uses it as the connection; and the helper of a computer sends
//! `silo proxy` the descriptor of its connection to the computer's SSH server the same way.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");

const c = std.c;
const sys = io.sys;

pub const Fd = sys.Fd;

pub const Error = error{
    /// The socket cannot send or receive.
    Failed,
    /// What arrived holds no descriptor, more than one, or a message cut short.
    NoDescriptor,
};

const hdr_size = @sizeOf(c.cmsghdr);
const data_off = std.mem.alignForward(usize, hdr_size, c.cmsg_align);
const cmsg_len = data_off + @sizeOf(c_int);
const cmsg_space = data_off + std.mem.alignForward(usize, @sizeOf(c_int), c.cmsg_align);

/// The control message of one descriptor, in a buffer aligned as the header is.
const Control = extern struct {
    bytes: [cmsg_space]u8 align(@alignOf(c.cmsghdr)),
};

/// A write to a socket whose peer is gone is an error, not a signal.
pub fn noSigpipe(sock: Fd) void {
    if (sys.is_darwin) {
        const one: c_int = 1;
        _ = c.setsockopt(sock, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
}

fn sendFlags() u32 {
    return if (builtin.os.tag == .linux) std.os.linux.MSG.NOSIGNAL else 0;
}

/// Sends `fd` over `sock`, with one byte of data. The descriptor stays open here.
pub fn send(sock: Fd, fd: Fd) Error!void {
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
        if (rc >= 0) return error.Failed;
        switch (c.errno(rc)) {
            .INTR => continue,
            else => return error.Failed,
        }
    }
}

/// Receives one descriptor from `sock`, which is the caller's to close. A message that carries
/// none, or a second one, is refused, and any descriptor it carried is closed.
pub fn recv(sock: Fd) Error!Fd {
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
            else => return error.Failed,
        }
    }
    const hdr: *const c.cmsghdr = @ptrCast(&control.bytes);
    const have: usize = @intCast(msg.controllen);
    const wanted = rc == 1 and have >= cmsg_len and hdr.level == c.SOL.SOCKET and hdr.type == c.SCM.RIGHTS and hdr.len == cmsg_len;
    if (!wanted) {
        closeCarried(&control, have);
        return error.NoDescriptor;
    }
    var number: c_int = undefined;
    @memcpy(std.mem.asBytes(&number), control.bytes[data_off .. data_off + @sizeOf(c_int)]);
    // A control message cut short loses its descriptor: the flag says so.
    if (msg.flags & ctrunc != 0) {
        sys.close(number);
        return error.NoDescriptor;
    }
    return number;
}

const ctrunc: u32 = if (builtin.os.tag == .linux) std.os.linux.MSG.CTRUNC else 0x20;

/// Closes the descriptors a message carried that nobody asked for.
fn closeCarried(control: *const Control, have: usize) void {
    if (have < cmsg_len) return;
    const hdr: *const c.cmsghdr = @ptrCast(control);
    if (hdr.level != c.SOL.SOCKET or hdr.type != c.SCM.RIGHTS) return;
    var number: c_int = undefined;
    @memcpy(std.mem.asBytes(&number), control.bytes[data_off .. data_off + @sizeOf(c_int)]);
    if (number > 2) sys.close(number);
}

const testing = std.testing;

fn pair() ![2]Fd {
    var fds: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.TestUnexpectedResult;
    return fds;
}

test "a descriptor sent over a socket is the same open file on the other side" {
    const sock = try pair();
    defer sys.close(sock[0]);
    defer sys.close(sock[1]);
    // The descriptor sent is one end of another pair.
    const data = try pair();
    defer sys.close(data[0]);
    try send(sock[0], data[1]);
    sys.close(data[1]);
    const got = try recv(sock[1]);
    defer sys.close(got);
    try sys.writeAll(data[0], "ping");
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try sys.readFull(got, &buf));
    try testing.expectEqualStrings("ping", &buf);
    try sys.writeAll(got, "pong");
    try testing.expectEqual(@as(usize, 4), try sys.readFull(data[0], &buf));
    try testing.expectEqualStrings("pong", &buf);
}

test "a message with no descriptor, a closed socket and a bad descriptor are refused" {
    const sock = try pair();
    defer sys.close(sock[0]);
    // One byte and nothing with it.
    try sys.writeAll(sock[0], "x");
    try testing.expectError(error.NoDescriptor, recv(sock[1]));
    sys.close(sock[1]);
    try testing.expectError(error.Failed, send(sock[0], -1));
    try testing.expectError(error.Failed, send(-1, 0));
    const closed = try pair();
    sys.close(closed[0]);
    try testing.expectError(error.Failed, recv(closed[0]));
    try testing.expectError(error.NoDescriptor, recv(closed[1]));
    sys.close(closed[1]);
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
