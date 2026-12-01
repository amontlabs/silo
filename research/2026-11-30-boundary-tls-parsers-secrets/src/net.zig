//! Sockets, and a stream that is either plain or TLS, for the prototype's boundary.
//!
//! Everything goes through libc. Sockets do not block: a read or a write that cannot go on waits
//! in `poll`, with a limit, so no connection holds a thread for ever.

const std = @import("std");
const tls = @import("tls.zig");
const c = std.c;

pub const Fd = c.fd_t;

pub const Error = error{
    /// The other side is gone, or the socket failed.
    Closed,
    /// Nothing came, or nothing could be sent, within the limit.
    TimedOut,
};

pub fn close(fd: Fd) void {
    _ = c.close(fd);
}

pub fn setNonBlocking(fd: Fd) void {
    const flags = c.fcntl(fd, c.F.GETFL);
    _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
}

fn prepare(fd: Fd) void {
    const one: c_int = 1;
    if (@hasDecl(c.SO, "NOSIGPIPE")) _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int));
    setNonBlocking(fd);
}

pub fn ipv4(a: u8, b: u8, cc: u8, d: u8) u32 {
    return std.mem.nativeToBig(u32, (@as(u32, a) << 24) | (@as(u32, b) << 16) | (@as(u32, cc) << 8) | d);
}

pub const Address = struct {
    /// In network byte order.
    ip: u32,
    port: u16,

    pub fn loopback(port: u16) Address {
        return .{ .ip = ipv4(127, 0, 0, 1), .port = port };
    }

    fn sockaddr(a: Address) c.sockaddr.in {
        var sa = std.mem.zeroes(c.sockaddr.in);
        sa.family = c.AF.INET;
        sa.port = std.mem.nativeToBig(u16, a.port);
        sa.addr = a.ip;
        if (@hasField(c.sockaddr.in, "len")) sa.len = @sizeOf(c.sockaddr.in);
        return sa;
    }

    /// Reads `1.2.3.4:443`.
    pub fn parse(text: []const u8) ?Address {
        const colon = std.mem.findScalarLast(u8, text, ':') orelse return null;
        const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return null;
        var parts: [4]u8 = undefined;
        var it = std.mem.splitScalar(u8, text[0..colon], '.');
        var n: usize = 0;
        while (it.next()) |part| {
            if (n == 4) return null;
            parts[n] = std.fmt.parseInt(u8, part, 10) catch return null;
            n += 1;
        }
        if (n != 4) return null;
        return .{ .ip = ipv4(parts[0], parts[1], parts[2], parts[3]), .port = port };
    }

    pub fn format(a: Address, buf: []u8) []const u8 {
        const ip = std.mem.bigToNative(u32, a.ip);
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}:{d}", .{ ip >> 24, (ip >> 16) & 0xff, (ip >> 8) & 0xff, ip & 0xff, a.port }) catch "";
    }
};

pub fn listenTcp(address: Address) !Fd {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.ListenFailed;
    errdefer close(fd);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var sa = address.sockaddr();
    if (c.bind(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in)) != 0) return error.ListenFailed;
    if (c.listen(fd, 512) != 0) return error.ListenFailed;
    return fd;
}

/// The port a listening socket got, when it asked for port 0.
pub fn boundPort(fd: Fd) u16 {
    var sa: c.sockaddr.in = undefined;
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    if (c.getsockname(fd, @ptrCast(&sa), &len) != 0) return 0;
    return std.mem.bigToNative(u16, sa.port);
}

pub fn accept(listener: Fd) ?Fd {
    while (true) {
        const fd = c.accept(listener, null, null);
        if (fd >= 0) {
            prepare(fd);
            return fd;
        }
        switch (c.errno(fd)) {
            .INTR, .CONNABORTED => continue,
            else => return null,
        }
    }
}

pub fn connectTcp(address: Address, timeout_ms: i32) Error!Fd {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.Closed;
    errdefer close(fd);
    prepare(fd);
    var sa = address.sockaddr();
    const rc = c.connect(fd, @ptrCast(&sa), @sizeOf(c.sockaddr.in));
    if (rc != 0) {
        switch (c.errno(rc)) {
            .INPROGRESS, .INTR => {},
            else => return error.Closed,
        }
        try wait(fd, false, timeout_ms);
        var err: c_int = 0;
        var len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &err, &len) != 0 or err != 0) return error.Closed;
    }
    return fd;
}

/// The first IPv4 address the system's resolver gives for `host`.
pub fn resolve(host: [:0]const u8, port: u16) ?Address {
    var hints = std.mem.zeroes(c.addrinfo);
    hints.family = c.AF.INET;
    hints.socktype = c.SOCK.STREAM;
    var res: ?*c.addrinfo = null;
    if (@backingInt(c.getaddrinfo(host.ptr, null, &hints, &res)) != 0) return null;
    const first = res orelse return null;
    defer c.freeaddrinfo(first);
    const addr = first.addr orelse return null;
    const sa: *const c.sockaddr.in = @ptrCast(@alignCast(addr));
    return .{ .ip = sa.addr, .port = port };
}

/// Waits until `fd` can be read, or written.
pub fn wait(fd: Fd, for_read: bool, timeout_ms: i32) Error!void {
    var fds = [1]c.pollfd{.{ .fd = fd, .events = if (for_read) c.POLL.IN else c.POLL.OUT, .revents = 0 }};
    while (true) {
        const rc = c.poll(&fds, 1, timeout_ms);
        if (rc > 0) return;
        if (rc == 0) return error.TimedOut;
        if (c.errno(rc) != .INTR) return error.Closed;
    }
}

/// Looks at the first bytes a socket holds without taking them, until `need` says how many it
/// wants or the limit passes. Returns how many of `buf` are filled.
pub fn peek(fd: Fd, buf: []u8, timeout_ms: i32) Error!usize {
    try wait(fd, true, timeout_ms);
    const rc = c.recv(fd, buf.ptr, buf.len, c.MSG.PEEK);
    if (rc > 0) return @intCast(rc);
    if (rc == 0) return 0;
    return switch (c.errno(rc)) {
        .AGAIN, .INTR => 0,
        else => error.Closed,
    };
}

pub const Stream = struct {
    fd: Fd,
    conn: ?*tls.Conn = null,
    /// Bytes read from, and written to, the other side, as the application's bytes.
    read_total: u64 = 0,
    written_total: u64 = 0,

    /// Whether bytes are ready without waiting on the socket.
    pub fn buffered(s: *const Stream) bool {
        return if (s.conn) |conn| tls.stls_pending(conn) > 0 else false;
    }

    /// Reads at most `buf.len` bytes. 0 says the other side ended the stream.
    pub fn read(s: *Stream, buf: []u8, timeout_ms: i32) Error!usize {
        while (true) {
            if (s.conn) |conn| {
                const rc = tls.stls_read(conn, buf.ptr, @intCast(@min(buf.len, 1 << 30)));
                if (rc > 0) {
                    s.read_total += @intCast(rc);
                    return @intCast(rc);
                }
                switch (rc) {
                    tls.io_end => return 0,
                    tls.io_want_read => try wait(s.fd, true, timeout_ms),
                    tls.io_want_write => try wait(s.fd, false, timeout_ms),
                    else => {
                        // A host that closes without saying so in TLS ends the stream all the same.
                        var f: tls.Fail = undefined;
                        tls.stls_failure(conn, &f);
                        if (f.eof != 0) return 0;
                        return error.Closed;
                    },
                }
            } else {
                const rc = c.read(s.fd, buf.ptr, buf.len);
                if (rc > 0) {
                    s.read_total += @intCast(rc);
                    return @intCast(rc);
                }
                if (rc == 0) return 0;
                switch (c.errno(rc)) {
                    .AGAIN => try wait(s.fd, true, timeout_ms),
                    .INTR => {},
                    else => return error.Closed,
                }
            }
        }
    }

    pub fn writeAll(s: *Stream, bytes: []const u8, timeout_ms: i32) Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            if (s.conn) |conn| {
                const rc = tls.stls_write(conn, bytes[done..].ptr, @intCast(@min(bytes.len - done, 1 << 30)));
                if (rc > 0) {
                    done += @intCast(rc);
                    continue;
                }
                switch (rc) {
                    tls.io_want_read => try wait(s.fd, true, timeout_ms),
                    tls.io_want_write => try wait(s.fd, false, timeout_ms),
                    else => return error.Closed,
                }
            } else {
                const flags: c_int = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
                const rc = c.send(s.fd, bytes[done..].ptr, bytes.len - done, flags);
                if (rc > 0) {
                    done += @intCast(rc);
                    continue;
                }
                switch (c.errno(rc)) {
                    .AGAIN => try wait(s.fd, false, timeout_ms),
                    .INTR => {},
                    else => return error.Closed,
                }
            }
        }
        s.written_total += bytes.len;
    }

    /// Runs the TLS handshake to its end.
    pub fn handshake(s: *Stream, timeout_ms: i32) Error!void {
        const conn = s.conn.?;
        while (true) {
            switch (tls.stls_handshake(conn)) {
                tls.done => return,
                tls.want_read => try wait(s.fd, true, timeout_ms),
                tls.want_write => try wait(s.fd, false, timeout_ms),
                else => return error.Closed,
            }
        }
    }

    /// Ends the stream. `clean` says so in TLS first; without it the other side sees a cut.
    pub fn end(s: *Stream, clean: bool) void {
        if (s.conn) |conn| {
            if (clean) tls.stls_shutdown(conn);
            tls.stls_free(conn);
            s.conn = null;
        }
        close(s.fd);
        s.fd = -1;
    }
};

/// Which of two streams has bytes to read first.
pub const Ready = enum { first, second };

pub fn waitEither(a: *const Stream, b: *const Stream, timeout_ms: i32) Error!Ready {
    if (a.buffered()) return .first;
    if (b.buffered()) return .second;
    var fds = [2]c.pollfd{
        .{ .fd = a.fd, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = b.fd, .events = c.POLL.IN, .revents = 0 },
    };
    while (true) {
        const rc = c.poll(&fds, 2, timeout_ms);
        if (rc > 0) return if (fds[0].revents != 0) .first else .second;
        if (rc == 0) return error.TimedOut;
        if (c.errno(rc) != .INTR) return error.Closed;
    }
}

pub fn nowMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn monotonicNs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn entropy(buf: []u8) void {
    c.arc4random_buf(buf.ptr, buf.len);
}
