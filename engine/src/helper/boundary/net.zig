//! Sockets, and a stream that is either plain or TLS, for the boundary.
//!
//! Everything goes through libc. Sockets do not block: a read or a write that cannot go on waits
//! in `poll`, with a limit, so no connection holds a thread for ever.

const std = @import("std");
const builtin = @import("builtin");
const tls = @import("tls.zig");
const egress = @import("egress.zig");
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

/// Makes `fd` not block. A socket that would still block could hold a thread past every limit,
/// so the caller does not use one this fails on.
pub fn setNonBlocking(fd: Fd) error{NotNonBlocking}!void {
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return error.NotNonBlocking;
    if (c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) < 0) return error.NotNonBlocking;
}

fn prepare(fd: Fd) error{NotNonBlocking}!void {
    const one: c_int = 1;
    if (@hasDecl(c.SO, "NOSIGPIPE")) _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int));
    try setNonBlocking(fd);
}

pub fn ipv4(a: u8, b: u8, cc: u8, d: u8) u32 {
    return std.mem.nativeToBig(u32, (@as(u32, a) << 24) | (@as(u32, b) << 16) | (@as(u32, cc) << 8) | d);
}

pub const Address = struct {
    /// The IPv4 address, in network byte order, when `ip6` is null.
    ip: u32 = 0,
    /// The IPv6 address, in network byte order, when the address is one.
    ip6: ?[16]u8 = null,
    port: u16,

    /// `1.2.3.4:443`, or `[2001:db8:0:0:0:0:0:1]:443`, in `buf`.
    pub fn written(a: Address, buf: *[64]u8) []const u8 {
        if (a.ip6) |b| {
            var n: usize = 0;
            buf[0] = '[';
            n = 1;
            for (0..8) |g| {
                const word = std.mem.readInt(u16, b[2 * g ..][0..2], .big);
                const part = std.fmt.bufPrint(buf[n..], "{s}{x}", .{ if (g == 0) "" else ":", word }) catch return "";
                n += part.len;
            }
            const tail = std.fmt.bufPrint(buf[n..], "]:{d}", .{a.port}) catch return "";
            return buf[0 .. n + tail.len];
        }
        const o: [4]u8 = @bitCast(a.ip);
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}:{d}", .{ o[0], o[1], o[2], o[3], a.port }) catch "";
    }

    pub fn loopback(port: u16) Address {
        return .{ .ip = ipv4(127, 0, 0, 1), .port = port };
    }

    /// A socket address for `a`, and its length.
    const Sock = struct {
        storage: c.sockaddr.storage,
        len: c.socklen_t,
        family: c_uint,
    };

    fn sockaddr(a: Address) Sock {
        var out: Sock = .{ .storage = std.mem.zeroes(c.sockaddr.storage), .len = 0, .family = 0 };
        if (a.ip6) |bytes| {
            const sa: *c.sockaddr.in6 = @ptrCast(@alignCast(&out.storage));
            sa.family = c.AF.INET6;
            sa.port = std.mem.nativeToBig(u16, a.port);
            sa.addr = bytes;
            if (@hasField(c.sockaddr.in6, "len")) sa.len = @sizeOf(c.sockaddr.in6);
            out.len = @sizeOf(c.sockaddr.in6);
            out.family = c.AF.INET6;
        } else {
            const sa: *c.sockaddr.in = @ptrCast(@alignCast(&out.storage));
            sa.family = c.AF.INET;
            sa.port = std.mem.nativeToBig(u16, a.port);
            sa.addr = a.ip;
            if (@hasField(c.sockaddr.in, "len")) sa.len = @sizeOf(c.sockaddr.in);
            out.len = @sizeOf(c.sockaddr.in);
            out.family = c.AF.INET;
        }
        return out;
    }

    /// Reads `1.2.3.4:443` or `[2001:db8::1]:443`.
    pub fn parse(text: []const u8) ?Address {
        const colon = std.mem.findScalarLast(u8, text, ':') orelse return null;
        const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return null;
        if (text.len > 0 and text[0] == '[') {
            if (colon < 2 or text[colon - 1] != ']') return null;
            const a = std.Io.net.Ip6Address.parse(text[1 .. colon - 1], port) catch return null;
            return .{ .ip6 = a.bytes, .port = port };
        }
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

    /// The address as `parse` reads it, in `buf`; empty when `buf` is too short.
    pub fn format(a: Address, buf: []u8) []const u8 {
        if (a.ip6) |bytes| {
            var w: std.Io.Writer = .fixed(buf);
            w.writeByte('[') catch return "";
            var i: usize = 0;
            while (i < 16) : (i += 2) {
                if (i > 0) w.writeByte(':') catch return "";
                w.print("{x}", .{std.mem.readInt(u16, bytes[i..][0..2], .big)}) catch return "";
            }
            w.print("]:{d}", .{a.port}) catch return "";
            return w.buffered();
        }
        const ip = std.mem.bigToNative(u32, a.ip);
        return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}:{d}", .{ ip >> 24, (ip >> 16) & 0xff, (ip >> 8) & 0xff, ip & 0xff, a.port }) catch "";
    }
};

/// Whether a computer may reach `a` by a name it gives: not this Mac, and not a network set aside
/// for private, shared, link-local, documentation, benchmarking, multicast or future use
/// (RFC 6890 and IANA's special-purpose registry). A name whose answer is such an address does
/// not open it (`device-out-of-reach`); only a rule that names the host does.
pub fn isPublic(a: Address) bool {
    if (a.ip6) |bytes| return isPublic6(bytes);
    return isPublicV4(std.mem.bigToNative(u32, a.ip));
}

fn isPublicV4(ip: u32) bool {
    const nets = [_]struct { u32, u6 }{
        .{ 0x00000000, 8 }, // "this network"
        .{ 0x0A000000, 8 }, // private
        .{ 0x64400000, 10 }, // shared address space (carrier-grade NAT)
        .{ 0x7F000000, 8 }, // loopback
        .{ 0xA9FE0000, 16 }, // link-local, cloud metadata
        .{ 0xAC100000, 12 }, // private
        .{ 0xC0000000, 24 }, // IETF protocol assignments
        .{ 0xC0000200, 24 }, // documentation
        .{ 0xC0586300, 24 }, // 6to4 relay
        .{ 0xC0A80000, 16 }, // private
        .{ 0xC6120000, 15 }, // benchmarking
        .{ 0xC6336400, 24 }, // documentation
        .{ 0xCB007100, 24 }, // documentation
        .{ 0xE0000000, 4 }, // multicast
        .{ 0xF0000000, 4 }, // reserved, and the broadcast address
    };
    for (nets) |n| {
        if ((ip ^ n[0]) >> @intCast(32 - @as(u6, n[1])) == 0) return false;
    }
    return true;
}

/// The same rule for an IPv6 address, in network byte order. An address that carries an IPv4 one
/// (mapped, NAT64, 6to4) is refused whatever it carries: NAT64 (`64:ff9b::/96`) and 6to4
/// (`2002::/16`) reach through a translator Silo does not check, and a mapped address is the
/// IPv4 one, held to its rule.
pub fn isPublic6(a: [16]u8) bool {
    const hi = std.mem.readInt(u128, &a, .big);
    const v4: u32 = @truncate(hi);
    // ::/128, ::1/128, and ::/96 (IPv4-compatible, deprecated).
    if (hi >> 32 == 0) return false;
    // ::ffff:0:0/96, IPv4-mapped.
    if (hi >> 32 == 0xffff) return isPublicV4(v4);
    // 64:ff9b::/96, NAT64, and 2002::/16, 6to4: refused, as `network-modes-v2` says.
    if (hi >> 32 == 0x0064ff9b_00000000_00000000) return false;
    if (hi >> 112 == 0x2002) return false;
    const nets = [_]struct { u128, u7 }{
        .{ 0x0064ff9b_0001_0000_0000_0000_0000_0000, 48 }, // NAT64 for local use
        .{ 0x0100_0000_0000_0000_0000_0000_0000_0000, 64 }, // discard
        .{ 0x0100_0000_0000_0001_0000_0000_0000_0000, 64 }, // dummy prefix (RFC 9780)
        .{ 0x2001_0000_0000_0000_0000_0000_0000_0000, 23 }, // IETF protocol assignments, Teredo
        .{ 0x2001_0db8_0000_0000_0000_0000_0000_0000, 32 }, // documentation
        .{ 0x3fff_0000_0000_0000_0000_0000_0000_0000, 20 }, // documentation
        .{ 0x5f00_0000_0000_0000_0000_0000_0000_0000, 16 }, // segment routing
        .{ 0xfc00_0000_0000_0000_0000_0000_0000_0000, 7 }, // unique local
        .{ 0xfe80_0000_0000_0000_0000_0000_0000_0000, 10 }, // link-local
        .{ 0xfec0_0000_0000_0000_0000_0000_0000_0000, 10 }, // site-local, deprecated
        .{ 0xff00_0000_0000_0000_0000_0000_0000_0000, 8 }, // multicast
    };
    for (nets) |n| {
        if ((hi ^ n[0]) >> @intCast(128 - @as(u8, n[1])) == 0) return false;
    }
    return true;
}

test "addresses a name may not open" {
    const t = std.testing;
    for ([_][]const u8{ "127.0.0.1:443", "10.1.2.3:443", "100.64.0.1:443", "100.127.255.254:443", "169.254.169.254:80", "172.16.0.1:443", "172.31.255.255:443", "192.168.1.10:443", "198.18.0.1:443", "198.19.255.255:443", "0.0.0.0:443", "224.0.0.1:443", "255.255.255.255:443", "192.0.2.1:443", "203.0.113.9:443" }) |text| {
        try t.expect(!isPublic(Address.parse(text).?));
    }
    for ([_][]const u8{ "1.1.1.1:443", "100.63.255.255:443", "100.128.0.0:443", "172.32.0.1:443", "198.17.255.255:443", "198.20.0.0:443", "160.79.104.10:443" }) |text| {
        try t.expect(isPublic(Address.parse(text).?));
    }
    const v6 = struct {
        fn of(text: []const u8) [16]u8 {
            const a = std.Io.net.Ip6Address.parse(text, 0) catch unreachable;
            return a.bytes;
        }
    };
    for ([_][]const u8{ "::1", "::", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "64:ff9b::7f00:1", "64:ff9b::a9fe:a9fe", "64:ff9b:1::1", "fc00::1", "fd12:3456::1", "fe80::1", "ff02::1", "2001:db8::1", "2002:c0a8:0101::1", "2001::1" }) |text| {
        try t.expect(!isPublic6(v6.of(text)));
    }
    for ([_][]const u8{ "2606:4700::1111", "::ffff:1.1.1.1", "2a00:1450::1" }) |text| {
        try t.expect(isPublic6(v6.of(text)));
    }
    // The dummy prefix of RFC 9780, never routed.
    try t.expect(!isPublic6(v6.of("100:0:0:1::1")));
    try t.expect(!isPublic6(v6.of("100:0:0:1:ffff:ffff:ffff:ffff")));
    // NAT64 and 6to4 are refused whatever address they carry.
    for ([_][]const u8{ "64:ff9b::101:101", "2002:0101:0101::1" }) |text| {
        try t.expect(!isPublic6(v6.of(text)));
    }
    // The special IPv4 ranges `network-modes-v2` names.
    for ([_][]const u8{ "192.0.0.170:443", "192.0.0.171:443", "198.18.0.0:443" }) |text| {
        try t.expect(!isPublic(Address.parse(text).?));
    }
    // An IPv6 address reads and writes back, and is held to the IPv6 rule.
    const a6 = Address.parse("[fe80::1]:443").?;
    try t.expect(!isPublic(a6));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("[fe80:0:0:0:0:0:0:1]:443", a6.format(&buf));
    try t.expect(isPublic(Address.parse("[2606:4700::1111]:443").?));
}

pub fn listenTcp(address: Address) !Fd {
    var sa = address.sockaddr();
    const fd = c.socket(sa.family, c.SOCK.STREAM, 0);
    if (fd < 0) return error.ListenFailed;
    errdefer close(fd);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    if (c.bind(fd, @ptrCast(&sa.storage), sa.len) != 0) return error.ListenFailed;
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
            prepare(fd) catch {
                close(fd);
                return null;
            };
            return fd;
        }
        switch (c.errno(fd)) {
            .INTR, .CONNABORTED => continue,
            else => return null,
        }
    }
}

/// Why a connection the boundary opens was not opened.
pub const DialError = Error || error{
    /// The address is one no connection reaches (`egress.isDeniedIp`).
    Denied,
    /// The default route leaves by a tunnel: nothing is sent.
    TunnelDefault,
    /// There is no default route, its interface could not be read, or the socket could not be
    /// bound to it: nothing is sent.
    NoRoute,
};

/// How a connection is opened.
pub const Dial = struct {
    /// Tests only: reach a fixture on this Mac's loopback, with neither the deny list nor the
    /// binding to the default route. Outside tests it is ignored, and both always hold.
    test_unchecked: bool = false,
    /// Readable once whoever opens the connection stops: the wait for it to open ends then
    /// (`waitOr`). -1 for none.
    cancel: Fd = -1,

    pub fn checked(d: Dial) bool {
        return !(builtin.is_test and d.test_unchecked);
    }
};

/// Opens a TCP connection to `address` on a computer's behalf: refused when the address is one
/// no connection reaches, and bound to the default route's interface, which must be no tunnel.
pub fn connectTcp(address: Address, timeout_ms: i32) DialError!Fd {
    return connectTcpWith(address, timeout_ms, .{});
}

pub fn connectTcpWith(address: Address, timeout_ms: i32, dial: Dial) DialError!Fd {
    if (dial.checked() and egress.isDeniedIp(address)) return error.Denied;
    var sa = address.sockaddr();
    const fd = c.socket(sa.family, c.SOCK.STREAM, 0);
    if (fd < 0) return error.Closed;
    errdefer close(fd);
    if (dial.checked()) egress.bindToDefault(fd, address.ip6 != null) catch |err| return switch (err) {
        error.TunnelDefault => error.TunnelDefault,
        error.NoRoute, error.BindFailed => error.NoRoute,
    };
    prepare(fd) catch return error.Closed;
    const rc = c.connect(fd, @ptrCast(&sa.storage), sa.len);
    if (rc != 0) {
        switch (c.errno(rc)) {
            .INPROGRESS, .INTR => {},
            else => return error.Closed,
        }
        try waitOr(fd, false, timeout_ms, dial.cancel);
        var err: c_int = 0;
        var len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &err, &len) != 0 or err != 0) return error.Closed;
    }
    return fd;
}

/// A UDP socket for `address`'s family, held to the same rules as `connectTcpWith`, not blocking.
pub fn udpSocket(address: Address, dial: Dial) DialError!Fd {
    if (dial.checked() and egress.isDeniedIp(address)) return error.Denied;
    const sa = address.sockaddr();
    const fd = c.socket(sa.family, c.SOCK.DGRAM, 0);
    if (fd < 0) return error.Closed;
    errdefer close(fd);
    if (dial.checked()) egress.bindToDefault(fd, address.ip6 != null) catch |err| return switch (err) {
        error.TunnelDefault => error.TunnelDefault,
        error.NoRoute, error.BindFailed => error.NoRoute,
    };
    setNonBlocking(fd) catch return error.Closed;
    return fd;
}

/// Binds a UDP socket to `address`, for a server on this Mac.
pub fn listenUdp(address: Address) !Fd {
    var sa = address.sockaddr();
    const fd = c.socket(sa.family, c.SOCK.DGRAM, 0);
    if (fd < 0) return error.ListenFailed;
    errdefer close(fd);
    if (c.bind(fd, @ptrCast(&sa.storage), sa.len) != 0) return error.ListenFailed;
    return fd;
}

/// Sends one datagram to `address`.
pub fn sendTo(fd: Fd, bytes: []const u8, address: Address) Error!void {
    var sa = address.sockaddr();
    while (true) {
        const rc = c.sendto(fd, bytes.ptr, bytes.len, 0, @ptrCast(&sa.storage), sa.len);
        if (rc >= 0) return;
        switch (c.errno(rc)) {
            .INTR => {},
            else => return error.Closed,
        }
    }
}

/// Receives one datagram, waiting at most `timeout_ms`, and who sent it.
pub fn recvFrom(fd: Fd, buf: []u8, timeout_ms: i32) Error!Datagram {
    return recvFromOr(fd, buf, timeout_ms, -1);
}

pub const Datagram = struct { n: usize, from: Address };

/// `recvFrom`, ended by `cancel` as `waitOr` is.
pub fn recvFromOr(fd: Fd, buf: []u8, timeout_ms: i32, cancel: Fd) Error!Datagram {
    const deadline = deadlineIn(timeout_ms);
    while (true) {
        try waitUntil(fd, true, deadline, cancel);
        var storage = std.mem.zeroes(c.sockaddr.storage);
        var len: c.socklen_t = @sizeOf(c.sockaddr.storage);
        const rc = c.recvfrom(fd, buf.ptr, buf.len, 0, @ptrCast(&storage), &len);
        if (rc < 0) {
            switch (c.errno(rc)) {
                .INTR, .AGAIN => continue,
                else => return error.Closed,
            }
        }
        const from: Address = switch (storage.family) {
            c.AF.INET => a: {
                const sa: *const c.sockaddr.in = @ptrCast(@alignCast(&storage));
                break :a .{ .ip = sa.addr, .port = std.mem.bigToNative(u16, sa.port) };
            },
            c.AF.INET6 => a: {
                const sa: *const c.sockaddr.in6 = @ptrCast(@alignCast(&storage));
                break :a .{ .ip6 = sa.addr, .port = std.mem.bigToNative(u16, sa.port) };
            },
            else => continue,
        };
        return .{ .n = @intCast(rc), .from = from };
    }
}

/// The longest path a Unix socket's address holds, without its terminating zero: 103 on macOS.
pub const unix_path_max = @sizeOf(@FieldType(c.sockaddr.un, "path")) - 1;

pub const UnixListenError = error{ PathTooLong, InUse, NotASocket, ListenFailed };

/// A Unix socket listening at a path, and which file at that path it is.
pub const UnixListener = struct {
    fd: Fd,
    dev: c.dev_t,
    ino: c.ino_t,

    /// Removes its path if the file there is still this socket, then closes it: one a newer
    /// server put in its place stays. Removed while it still listens, so no other server takes
    /// the path for one left by a server that is gone and puts its own there first.
    pub fn close(l: UnixListener, path: []const u8) void {
        defer net_close(l.fd);
        var z: [unix_path_max + 1]u8 = undefined;
        if (path.len > unix_path_max) return;
        // Without the lock, removing the path could remove a newer server's socket: left.
        const lock = lockDirOf(path);
        if (lock < 0) return;
        defer net_close(lock);
        @memcpy(z[0..path.len], path);
        z[path.len] = 0;
        const pz: [*:0]const u8 = @ptrCast(&z);
        var st: c.Stat = undefined;
        if (c.stat(pz, &st) != 0) return;
        if (st.dev != l.dev or st.ino != l.ino) return;
        _ = c.unlink(pz);
    }
};

const net_close = close;

extern "c" fn flock(fd: Fd, operation: c_int) c_int;
const lock_ex = 2;

/// An exclusive lock on the directory of `path`, held while a socket there is looked at and put
/// in place or removed: two servers started together never both take one left by a server that
/// is gone for theirs to replace, and never remove the other's. -1 when it cannot be taken; the
/// caller then refuses to start. Released by closing it.
fn lockDirOf(path: []const u8) Fd {
    var z: [unix_path_max + 1]u8 = undefined;
    const end = if (std.mem.findScalarLast(u8, path, '/')) |i| @max(i, 1) else 0;
    const dir = if (end == 0) "." else path[0..end];
    @memcpy(z[0..dir.len], dir);
    z[dir.len] = 0;
    const fd = c.open(@ptrCast(&z), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (fd < 0) return -1;
    while (flock(fd, lock_ex) != 0) {
        switch (c.errno(-1)) {
            .INTR => continue,
            else => {
                close(fd);
                return -1;
            },
        }
    }
    return fd;
}

fn unixAddress(path: []const u8) c.sockaddr.un {
    var sa = std.mem.zeroes(c.sockaddr.un);
    sa.family = c.AF.UNIX;
    if (@hasField(c.sockaddr.un, "len")) sa.len = @sizeOf(c.sockaddr.un);
    @memcpy(sa.path[0..path.len], path);
    return sa;
}

/// Listens on a Unix socket at `path`, which only this user may connect to (0600). A socket left
/// there by a server that is gone is replaced; one that still answers, or anything that is no
/// socket, is left alone and refused.
///
/// The socket is bound at a path of its own beside `path`, made 0600 and listening there, and
/// only then linked at `path`, which a link never replaces: it is never at `path` with wider
/// rights or not yet listening, and of two servers started together one only gets the path.
pub fn listenUnix(path: []const u8) UnixListenError!UnixListener {
    if (path.len == 0 or path.len > unix_path_max) return error.PathTooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.PathTooLong;
    var sa = unixAddress(path);
    const path_z: [*:0]const u8 = @ptrCast(&sa.path);
    try checkFree(&sa, path_z);

    const dir_end = if (std.mem.findScalarLast(u8, path, '/')) |i| i + 1 else 0;
    var rnd: [4]u8 = undefined;
    entropy(&rnd);
    var temp_buf: [unix_path_max + 1]u8 = undefined;
    const temp = std.fmt.bufPrint(&temp_buf, "{s}.silo-{x:0>8}", .{ path[0..dir_end], std.mem.readInt(u32, &rnd, .little) }) catch return error.PathTooLong;
    if (temp.len > unix_path_max) return error.PathTooLong;
    var temp_sa = unixAddress(temp);
    const temp_z: [*:0]const u8 = @ptrCast(&temp_sa.path);

    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.ListenFailed;
    errdefer close(fd);
    // Not blocking: a connection that goes away between `poll` and `accept` makes `accept` fail
    // at once rather than wait for the next.
    setNonBlocking(fd) catch return error.ListenFailed;
    if (c.bind(fd, @ptrCast(&temp_sa), @sizeOf(c.sockaddr.un)) != 0) return error.ListenFailed;
    errdefer _ = c.unlink(temp_z);
    if (c.chmod(temp_z, 0o600) != 0) return error.ListenFailed;
    if (c.listen(fd, 512) != 0) return error.ListenFailed;
    var st: c.Stat = undefined;
    if (c.stat(temp_z, &st) != 0) return error.ListenFailed;
    {
        const lock = lockDirOf(path);
        if (lock < 0) return error.ListenFailed;
        defer close(lock);
        try publish(&sa, path_z, temp_z);
        // The socket is at `path` now, and at its own path still. Nothing else knows that one:
        // gone already is fine; still there, the listener is not started, and `path` is put back.
        if (c.unlink(temp_z) != 0) switch (c.errno(-1)) {
            .NOENT => {},
            else => {
                // Still under the lock: the path is ours, and is taken back. Should that fail
                // too, the socket behind it is closed on return all the same (`errdefer` above),
                // so what stays at the path is a socket no server answers on, which the next
                // start replaces.
                _ = c.unlink(path_z);
                return error.ListenFailed;
            },
        };
    }
    return .{ .fd = fd, .dev = st.dev, .ino = st.ino };
}

/// Links the socket at `temp_z` at `path_z`. Something there already: a socket no server answers
/// on is removed and the link tried once more; a live one, or one that took the path meanwhile,
/// keeps it.
fn publish(sa: *const c.sockaddr.un, path_z: [*:0]const u8, temp_z: [*:0]const u8) UnixListenError!void {
    for (0..2) |_| {
        if (c.link(temp_z, path_z) == 0) return;
        switch (c.errno(-1)) {
            .EXIST => {},
            else => return error.ListenFailed,
        }
        try checkFree(sa, path_z);
        // A socket no server answers on; under the directory's lock no other starter of Silo's
        // removes or replaces it meanwhile.
        if (c.unlink(path_z) != 0) switch (c.errno(-1)) {
            .NOENT => {},
            else => return error.ListenFailed,
        };
    }
    return error.InUse;
}

/// Whether `sa`'s path may take a new socket: nothing is there, or a socket no server answers on.
fn checkFree(sa: *const c.sockaddr.un, path_z: [*:0]const u8) UnixListenError!void {
    const probe = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (probe < 0) return error.ListenFailed;
    defer close(probe);
    // Not blocking, so a server too busy to take it cannot hold the directory's lock: busy is
    // taken as live, and so is a probe that could block.
    setNonBlocking(probe) catch return error.InUse;
    if (c.connect(probe, @ptrCast(sa), @sizeOf(c.sockaddr.un)) == 0) return error.InUse;
    switch (c.errno(-1)) {
        .NOENT => return,
        .AGAIN, .INPROGRESS => return error.InUse,
        .CONNREFUSED => {},
        .NOTSOCK => return error.NotASocket,
        else => return error.ListenFailed,
    }
    // Refused: a socket with no server, or a file that is no socket. Opening tells them apart:
    // a socket cannot be opened.
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true });
    if (fd >= 0) {
        close(fd);
        return error.NotASocket;
    }
    // macOS says EOPNOTSUPP (102), which its errno enumeration has no name for; Linux ENXIO.
    const is_socket = switch (c.errno(fd)) {
        .NXIO => true,
        else => |e| builtin.os.tag.isDarwin() and @as(c_int, @intCast(@backingInt(e))) == 102,
    };
    if (!is_socket) return error.NotASocket;
}

/// The connections a server serves at once, each on its own thread, at most `max`. Each holds a
/// copy of its socket (`dup`), so that `cancel` can shut every one down even after the thread
/// closed its own descriptor, and never a socket that took the same number since.
pub fn Workers(comptime max: usize) type {
    return struct {
        const Self = @This();
        mutex: c.pthread_mutex_t = .{},
        slots: [max]Fd = @splat(-1),
        count: usize = 0,
        cancelled: bool = false,

        /// A slot for the connection `fd`; null when `limit` are served already, or the server
        /// stops: the caller closes `fd` at once.
        pub fn take(w: *Self, fd: Fd, limit: usize) ?usize {
            _ = c.pthread_mutex_lock(&w.mutex);
            defer _ = c.pthread_mutex_unlock(&w.mutex);
            if (w.cancelled or w.count >= @min(limit, max)) return null;
            const copy = c.dup(fd);
            if (copy < 0) return null;
            for (&w.slots, 0..) |*slot, i| {
                if (slot.* >= 0) continue;
                slot.* = copy;
                w.count += 1;
                return i;
            }
            net_close(copy);
            return null;
        }

        /// The connection in `slot` has ended.
        pub fn release(w: *Self, slot: usize) void {
            _ = c.pthread_mutex_lock(&w.mutex);
            defer _ = c.pthread_mutex_unlock(&w.mutex);
            net_close(w.slots[slot]);
            w.slots[slot] = -1;
            w.count -= 1;
        }

        /// Takes no more connections, and shuts down every one served: each thread's next read
        /// or write fails, and it ends.
        pub fn cancel(w: *Self) void {
            _ = c.pthread_mutex_lock(&w.mutex);
            defer _ = c.pthread_mutex_unlock(&w.mutex);
            w.cancelled = true;
            for (w.slots) |fd| {
                if (fd >= 0) _ = c.shutdown(fd, c.SHUT.RDWR);
            }
        }

        pub fn active(w: *Self) usize {
            _ = c.pthread_mutex_lock(&w.mutex);
            defer _ = c.pthread_mutex_unlock(&w.mutex);
            return w.count;
        }

        /// Waits until every connection has ended.
        pub fn wait(w: *Self) void {
            while (w.active() > 0) {
                var ts: c.timespec = .{ .sec = 0, .nsec = 2_000_000 };
                _ = c.nanosleep(&ts, null);
            }
        }
    };
}

/// What a name resolved to (`dns.resolveHost`).
pub const Resolved = union(enum) {
    /// The first address of the answer a connection may reach, IPv4 or IPv6.
    found: Address,
    /// The name has no address.
    not_found,
    /// Every address of the answer is one no connection reaches: the name points inside.
    refused,
    /// The resolver could not be reached, or did not answer.
    no_answer,
};

/// Waits until `fd` can be read, or written.
pub fn wait(fd: Fd, for_read: bool, timeout_ms: i32) Error!void {
    return waitOr(fd, for_read, timeout_ms, -1);
}

/// `wait`, which ends with `error.Closed` as soon as `cancel` is readable: the read end of a pipe
/// whose write end the server closes when it stops, so every wait of every connection it serves
/// ends at once, whatever it waits for. -1 for none (`poll` skips it).
pub fn waitOr(fd: Fd, for_read: bool, timeout_ms: i32, cancel: Fd) Error!void {
    return waitUntil(fd, for_read, deadlineIn(timeout_ms), cancel);
}

/// The monotonic deadline `timeout_ms` from now; a negative limit is none.
pub fn deadlineIn(timeout_ms: i32) i64 {
    if (timeout_ms < 0) return std.math.maxInt(i64);
    return monotonicMs() + timeout_ms;
}

/// What `poll` is given for `deadline`: the milliseconds left, read again at every call, so that
/// neither an interrupted wait nor progress made since can stretch it.
fn pollLeft(deadline: i64) Error!i32 {
    if (deadline == std.math.maxInt(i64)) return -1;
    const left = deadline - monotonicMs();
    if (left <= 0) return error.TimedOut;
    return @intCast(@min(left, std.math.maxInt(i32)));
}

/// `waitOr`, by an absolute `deadline` on the monotonic clock.
pub fn waitUntil(fd: Fd, for_read: bool, deadline: i64, cancel: Fd) Error!void {
    var fds = [2]c.pollfd{
        .{ .fd = fd, .events = if (for_read) c.POLL.IN else c.POLL.OUT, .revents = 0 },
        .{ .fd = cancel, .events = c.POLL.IN, .revents = 0 },
    };
    while (true) {
        const rc = c.poll(&fds, 2, try pollLeft(deadline));
        if (rc > 0) {
            if (fds[1].revents != 0) return error.Closed;
            return;
        }
        if (rc == 0) return error.TimedOut;
        switch (c.errno(rc)) {
            .INTR => {},
            else => return error.Closed,
        }
    }
}

/// Looks at the first bytes a socket holds without taking them, until `need` says how many it
/// wants or the limit passes. Returns how many of `buf` are filled.
pub fn peek(fd: Fd, buf: []u8, timeout_ms: i32, cancel: Fd) Error!usize {
    try waitOr(fd, true, timeout_ms, cancel);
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
    /// Ends every wait of the stream when readable (`waitOr`); -1 for none.
    cancel: Fd = -1,
    /// Bytes read from, and written to, the other side, as the application's bytes.
    read_total: u64 = 0,
    written_total: u64 = 0,

    /// Whether bytes are ready without waiting on the socket.
    pub fn buffered(s: *const Stream) bool {
        return if (s.conn) |conn| tls.stls_pending(conn) > 0 else false;
    }

    /// Reads at most `buf.len` bytes. 0 says the other side ended the stream.
    pub fn read(s: *Stream, buf: []u8, timeout_ms: i32) Error!usize {
        const deadline = deadlineIn(timeout_ms);
        while (true) {
            if (s.conn) |conn| {
                const rc = tls.stls_read(conn, buf.ptr, @intCast(@min(buf.len, 1 << 30)));
                if (rc > 0) {
                    s.read_total += @intCast(rc);
                    return @intCast(rc);
                }
                switch (rc) {
                    tls.io_end => return 0,
                    tls.io_want_read => try waitUntil(s.fd, true, deadline, s.cancel),
                    tls.io_want_write => try waitUntil(s.fd, false, deadline, s.cancel),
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
                    .AGAIN => try waitUntil(s.fd, true, deadline, s.cancel),
                    .INTR => {},
                    else => return error.Closed,
                }
            }
        }
    }

    /// Writes all of `bytes` within `timeout_ms` in all, however much each wait lets through.
    pub fn writeAll(s: *Stream, bytes: []const u8, timeout_ms: i32) Error!void {
        const deadline = deadlineIn(timeout_ms);
        var done: usize = 0;
        while (done < bytes.len) {
            if (s.conn) |conn| {
                const rc = tls.stls_write(conn, bytes[done..].ptr, @intCast(@min(bytes.len - done, 1 << 30)));
                if (rc > 0) {
                    done += @intCast(rc);
                    continue;
                }
                switch (rc) {
                    tls.io_want_read => try waitUntil(s.fd, true, deadline, s.cancel),
                    tls.io_want_write => try waitUntil(s.fd, false, deadline, s.cancel),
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
                    .AGAIN => try waitUntil(s.fd, false, deadline, s.cancel),
                    .INTR => {},
                    else => return error.Closed,
                }
            }
        }
        s.written_total += bytes.len;
    }

    /// Runs the TLS handshake to its end.
    pub fn handshake(s: *Stream, timeout_ms: i32) Error!void {
        const deadline = deadlineIn(timeout_ms);
        const conn = s.conn orelse return error.Closed;
        while (true) {
            switch (tls.stls_handshake(conn)) {
                tls.done => return,
                tls.want_read => try waitUntil(s.fd, true, deadline, s.cancel),
                tls.want_write => try waitUntil(s.fd, false, deadline, s.cancel),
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
    var fds = [3]c.pollfd{
        .{ .fd = a.fd, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = b.fd, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = if (a.cancel >= 0) a.cancel else b.cancel, .events = c.POLL.IN, .revents = 0 },
    };
    const deadline = deadlineIn(timeout_ms);
    while (true) {
        const rc = c.poll(&fds, 3, try pollLeft(deadline));
        if (rc > 0) {
            if (fds[2].revents != 0) return error.Closed;
            return if (fds[0].revents != 0) .first else .second;
        }
        if (rc == 0) return error.TimedOut;
        switch (c.errno(rc)) {
            .INTR => {},
            else => return error.Closed,
        }
    }
}

pub fn nowMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// Milliseconds on the monotonic clock: for elapsed time and deadlines, which a change of the
/// wall clock must not move.
pub fn monotonicMs() i64 {
    return @intCast(monotonicNs() / 1_000_000);
}

pub fn monotonicNs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn entropy(buf: []u8) void {
    c.arc4random_buf(buf.ptr, buf.len);
}

test "a stream's waits end as soon as its cancel pipe is closed, whatever they wait for" {
    var pipe: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&pipe));
    defer close(pipe[0]);
    var a: [2]Fd = undefined;
    var b: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &a));
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &b));
    defer for ([_]Fd{ a[0], a[1], b[0], b[1] }) |fd| close(fd);
    try setNonBlocking(a[0]);
    var s: Stream = .{ .fd = a[0], .cancel = pipe[0] };
    const other: Stream = .{ .fd = b[0], .cancel = pipe[0] };
    // Nothing comes on either side: both waits would run for a minute.
    const Closer = struct {
        fn run(fd: Fd) void {
            var ts: c.timespec = .{ .sec = 0, .nsec = 100_000_000 };
            _ = c.nanosleep(&ts, null);
            close(fd);
        }
    };
    const t0 = monotonicMs();
    const t = try std.Thread.spawn(.{}, Closer.run, .{pipe[1]});
    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.Closed, s.read(&buf, 60_000));
    t.join();
    try std.testing.expectError(error.Closed, waitEither(&s, &other, 60_000));
    try std.testing.expectError(error.Closed, peek(a[0], &buf, 60_000, pipe[0]));
    try std.testing.expect(monotonicMs() - t0 < 1000);
}

test "a write that keeps making a little progress still ends at its limit" {
    var pair: [2]Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair));
    defer close(pair[1]);
    try setNonBlocking(pair[0]);
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        _ = c.setsockopt(pair[0], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    // The other side takes a kilobyte every 20 ms, for two seconds.
    const Reader = struct {
        fn run(fd: Fd) void {
            var buf: [1024]u8 = undefined;
            for (0..100) |_| {
                var ts: c.timespec = .{ .sec = 0, .nsec = 20_000_000 };
                _ = c.nanosleep(&ts, null);
                _ = c.read(fd, &buf, buf.len);
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Reader.run, .{pair[1]});
    defer t.join();
    var s: Stream = .{ .fd = pair[0] };
    defer close(pair[0]);
    const big = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    const t0 = monotonicMs();
    try std.testing.expectError(error.TimedOut, s.writeAll(big, 300));
    try std.testing.expect(monotonicMs() - t0 < 800);
}

test "a Unix listener does not block: accept with nothing to take fails at once" {
    var buf: [128]u8 = undefined;
    const dir = if (c.getenv("TMPDIR")) |d| std.mem.trimEnd(u8, std.mem.span(d), "/") else "/tmp";
    var rnd: [4]u8 = undefined;
    entropy(&rnd);
    const path = try std.fmt.bufPrint(&buf, "{s}/silo-nb-{x}.sock", .{ dir, std.mem.readInt(u32, &rnd, .little) });
    const l = try listenUnix(path);
    defer l.close(path);
    try std.testing.expect(c.fcntl(l.fd, c.F.GETFL) & @as(c_int, @bitCast(c.O{ .NONBLOCK = true })) != 0);
    const t0 = monotonicMs();
    try std.testing.expect(accept(l.fd) == null);
    try std.testing.expect(monotonicMs() - t0 < 100);
}
