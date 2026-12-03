//! A descriptor sent over a Unix socket (`SCM_RIGHTS`). ssh runs its proxy with `ProxyUseFdpass
//! yes` in two directions of this: the proxy sends ssh the connected socket, one byte of data
//! with the descriptor, and ssh uses it as the connection; and the helper of a computer sends
//! `silo proxy` the descriptor of its connection to the computer's SSH server the same way.
//! `io.fdpass` does the passing; this names its failures as the proxy sees them.

const std = @import("std");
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

/// A write to a socket whose peer is gone is an error, not a signal.
pub fn noSigpipe(sock: Fd) void {
    io.fdpass.noSigpipe(sock);
}

/// Sends `fd` over `sock`, with one byte of data. The descriptor stays open here.
pub fn send(sock: Fd, fd: Fd) Error!void {
    io.fdpass.send(sock, fd) catch return error.Failed;
}

/// Receives one descriptor from `sock`, which is the caller's to close. A message that carries
/// none, or a second one, is refused, and any descriptor it carried is closed.
pub fn recv(sock: Fd) Error!Fd {
    return io.fdpass.recv(sock) catch |err| switch (err) {
        error.RecvFailed => error.Failed,
        error.Closed, error.Refused => error.NoDescriptor,
    };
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
