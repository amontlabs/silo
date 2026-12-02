//! The one-shot callback port on the Mac (`sign-in-from-a-computer`, `SiloSignInV2`).
//!
//! A program in a computer waits for its provider's answer on a port of its own `localhost`. The
//! provider sends the browser, on the Mac, to `localhost`. This listener holds that port on the
//! Mac, takes the browser's one request to the link's callback, and passes it to the same port in
//! the computer. The code in that request is a login for a short time, so:
//!
//! - **`BothFamilies`:** a `localhost` redirect binds `127.0.0.1:P` and `[::1]:P`, the second
//!   with `IPV6_V6ONLY`, both with `SO_REUSEADDR` and neither with `SO_REUSEPORT` (which would
//!   let a later program share the port and take the callback). If either bind fails, the other
//!   is closed and the open fails. A `127.0.0.1` or `[::1]` redirect binds that address only.
//! - **`Match`:** only a `GET` or `POST` to the redirect's exact path that carries the link's
//!   `state`, and a `Host` that names this port on a loopback name, is forwarded. A favicon, a
//!   prefetch, a probe, a wrong path or a wrong `state` gets 404 and takes nothing.
//! - **`AtomicTake`:** the check that the one forward is still free and the mark that it is
//!   taken are one step, in the one thread that serves the port: two requests that arrive
//!   together are served one after the other, and the second finds it taken.
//! - **`Linger`:** after the forward the sockets stay bound and answer every request with a
//!   static 410, forwarding nothing, until `close`. A browser's retry with the same code reaches
//!   no other program, and no other program binds the port before the sign-in's time is up.
//! - **`NoCodeInRecord`:** nothing of a request is kept, logged or returned but the request
//!   passed to the forwarder, which is the forward itself. What the listener reports is
//!   `PortFinished`: the port's id and nothing else; its counters are numbers. Buffers are
//!   wiped when a connection ends.
//! - **Slow probes:** every connection has a short time to send its request, at most
//!   `conn_max` are held, and a new one evicts the oldest, so a program that opens connections
//!   and sends nothing cannot keep the browser's callback out.
//!
//! One thread calls `open`, `pump` and `close`. Nothing here allocates.

const std = @import("std");
const builtin = @import("builtin");
const url = @import("url.zig");
const c = std.c;

pub const Fd = c.fd_t;

/// Connections held at once.
pub const conn_max = 8;
/// The longest request taken whole, head and body.
pub const request_max = 8192;
/// The time a connection has to send its request, from the moment it was accepted.
pub const read_timeout_ms_default = 2000;
/// The time the writes of one answer to the browser may take.
pub const write_timeout_ms_default = 5000;

const is_darwin = switch (builtin.os.tag) {
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => true,
    else => false,
};
const is_linux = switch (builtin.os.tag) {
    .linux => true,
    else => false,
};
const nonblock_flag: c_int = if (is_darwin) 0x0004 else 0o4000;
const send_flags: u32 = c.MSG.DONTWAIT | (if (is_linux) std.os.linux.MSG.NOSIGNAL else 0);

/// What the listener reports when its one forward is done: which port, and nothing of the
/// request.
pub const PortFinished = struct {
    port_id: u32,
};

pub const ExchangeError = error{UpstreamFailed};

/// Where the guest's reply goes: the browser's connection.
pub const Reply = struct {
    ctx: *anyopaque,
    write_fn: *const fn (ctx: *anyopaque, bytes: []const u8) error{WriteFailed}!void,

    pub fn write(self: Reply, bytes: []const u8) error{WriteFailed}!void {
        return self.write_fn(self.ctx, bytes);
    }
};

/// What the listener calls out to: the transport to the computer, and the end of the port.
pub const Hooks = struct {
    ctx: *anyopaque,
    /// Sends one request, bytes as the browser sent them, to the same port in the computer, and
    /// writes the reply to `reply` as it comes. It returns when the reply is complete, in a
    /// time of its own: the listener serves nothing else meanwhile.
    exchange: *const fn (ctx: *anyopaque, request: []const u8, reply: Reply) ExchangeError!void,
    /// Called once, after the forward ended, with the port's id and nothing else.
    finished: *const fn (ctx: *anyopaque, event: PortFinished) void,
};

pub const Config = struct {
    family: url.Family,
    port: u16,
    /// The exact path a callback carries.
    path: []const u8,
    /// What the callback's `state` must be, decoded; empty when the link has none.
    state: []const u8 = "",
    port_id: u32,
    read_timeout_ms: u32 = read_timeout_ms_default,
    write_timeout_ms: u32 = write_timeout_ms_default,

    pub fn of(link: *const url.Link, port_id: u32) Config {
        return .{ .family = link.family, .port = link.port, .path = link.path(), .state = link.state(), .port_id = port_id };
    }
};

pub const OpenError = error{
    /// The port, the path or the state is one a link cannot give.
    InvalidConfig,
    SocketFailed,
    /// The port is held on one of the addresses: by another program, or by another computer's
    /// listener.
    BindFailed,
    ListenFailed,
};

pub const PumpError = error{ NotOpen, PollFailed, ClockFailed };

/// Counters of what the listener did, and not one byte of what it was sent.
pub const Stats = struct {
    forwarded: u64 = 0,
    /// Answered 400, 404, 413 or 431.
    refused: u64 = 0,
    /// Answered 410 after the forward.
    gone: u64 = 0,
    /// Closed with no answer: too slow, or sent out by a newer one.
    dropped: u64 = 0,
};

const Conn = struct {
    fd: Fd = -1,
    len: usize = 0,
    deadline_ns: u64 = 0,
    /// The order of arrival: the smallest is the oldest.
    arrived: u64 = 0,
    buf: [request_max]u8 = undefined,
};

pub const Listener = struct {
    listen_fds: [2]Fd = .{ -1, -1 },
    is_open: bool = false,
    taken: bool = false,
    family: url.Family = .both_localhost,
    port: u16 = 0,
    port_id: u32 = 0,
    read_timeout_ms: u32 = read_timeout_ms_default,
    write_timeout_ms: u32 = write_timeout_ms_default,
    path_buf: [url.path_len_max]u8 = undefined,
    path_len: u16 = 0,
    state_buf: [url.state_len_max]u8 = undefined,
    state_len: u16 = 0,
    hooks: Hooks = undefined,
    arrivals: u64 = 0,
    stats: Stats = .{},
    conns: [conn_max]Conn = @splat(.{}),

    /// Binds the port, and holds it until `close`. Nothing of the port is held when it fails.
    pub fn open(self: *Listener, config: Config, hooks: Hooks) OpenError!void {
        if (self.is_open) return error.InvalidConfig;
        if (config.port < 1024) return error.InvalidConfig;
        if (config.path.len == 0 or config.path.len > url.path_len_max or config.path[0] != '/') return error.InvalidConfig;
        if (config.state.len > url.state_len_max) return error.InvalidConfig;
        self.* = .{};
        self.family = config.family;
        self.port = config.port;
        self.port_id = config.port_id;
        self.read_timeout_ms = config.read_timeout_ms;
        self.write_timeout_ms = config.write_timeout_ms;
        self.hooks = hooks;
        @memcpy(self.path_buf[0..config.path.len], config.path);
        self.path_len = @intCast(config.path.len);
        @memcpy(self.state_buf[0..config.state.len], config.state);
        self.state_len = @intCast(config.state.len);

        errdefer {
            self.closeSockets();
            self.wipeLink();
        }
        switch (config.family) {
            .ipv4_only => self.listen_fds[0] = try bindLoopback(false, config.port),
            .ipv6_only => self.listen_fds[0] = try bindLoopback(true, config.port),
            .both_localhost => {
                self.listen_fds[0] = try bindLoopback(false, config.port);
                self.listen_fds[1] = try bindLoopback(true, config.port);
            },
        }
        self.is_open = true;
    }

    /// Unbinds every socket and ends every connection. It may be called again.
    pub fn close(self: *Listener) void {
        self.closeSockets();
        self.wipeLink();
        self.is_open = false;
    }

    /// Whether the port held is the one the link names: its address family, port, path and
    /// state, all four.
    pub fn matchesLink(self: *const Listener, link: *const url.Link) bool {
        if (!self.is_open) return false;
        if (self.family != link.family or self.port != link.port) return false;
        return std.mem.eql(u8, self.path_buf[0..self.path_len], link.path()) and
            std.mem.eql(u8, self.state_buf[0..self.state_len], link.state());
    }

    /// Forgets the link's path and state.
    fn wipeLink(self: *Listener) void {
        std.crypto.secureZero(u8, &self.path_buf);
        std.crypto.secureZero(u8, &self.state_buf);
        self.path_len = 0;
        self.state_len = 0;
    }

    /// Whether the sockets are bound.
    pub fn isOpen(self: *const Listener) bool {
        return self.is_open;
    }

    /// Whether the one forward is spent.
    pub fn isSpent(self: *const Listener) bool {
        return self.taken;
    }

    /// Waits up to `timeout_ms` for something to serve, and serves what is ready: new
    /// connections, requests, and the end of connections that took too long.
    pub fn pump(self: *Listener, timeout_ms: u32) PumpError!void {
        if (!self.is_open) return error.NotOpen;
        var fds: [2 + conn_max]c.pollfd = undefined;
        var conn_of: [2 + conn_max]usize = undefined;
        var n: usize = 0;
        const now = try nowNs();
        var wait_ms: u64 = timeout_ms;
        for (&self.conns, 0..) |*conn, i| {
            if (conn.fd < 0) continue;
            fds[n] = .{ .fd = conn.fd, .events = c.POLL.IN, .revents = 0 };
            conn_of[n] = i;
            n += 1;
            const left_ms = (conn.deadline_ns -| now) / std.time.ns_per_ms + 1;
            wait_ms = @min(wait_ms, left_ms);
        }
        // What is held is served before anything new is taken in: a request whose last bytes are
        // here must not lose its place to a connection that has not said a word.
        for (self.listen_fds) |fd| {
            if (fd < 0) continue;
            fds[n] = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
            conn_of[n] = conn_max;
            n += 1;
        }
        std.debug.assert(n <= fds.len);
        const rc = c.poll(&fds, @intCast(n), @intCast(wait_ms));
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => return,
            else => return error.PollFailed,
        };
        for (fds[0..n], conn_of[0..n]) |pfd, slot| {
            if (pfd.revents == 0) continue;
            if (slot == conn_max) {
                try self.acceptAll(pfd.fd);
            } else if (self.conns[slot].fd == pfd.fd) {
                self.readConn(slot);
            }
        }
        try self.expire();
    }

    fn closeSockets(self: *Listener) void {
        for (&self.listen_fds) |*fd| {
            if (fd.* >= 0) _ = c.close(fd.*);
            fd.* = -1;
        }
        for (0..conn_max) |i| self.dropConn(i);
    }

    fn acceptAll(self: *Listener, listen_fd: Fd) PumpError!void {
        var accepted: usize = 0;
        while (accepted < conn_max) : (accepted += 1) {
            const fd = c.accept(listen_fd, null, null);
            if (fd < 0) switch (c.errno(fd)) {
                .INTR => continue,
                // The peer left before it was taken, or no more wait: the next pump looks again.
                else => return,
            };
            if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) {
                _ = c.close(fd);
                continue;
            }
            if (is_darwin) {
                const one: c_int = 1;
                if (c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int)) != 0) {
                    _ = c.close(fd);
                    continue;
                }
            }
            const slot = self.placeConn(fd) catch |err| switch (err) {
                error.ClockFailed => {
                    _ = c.close(fd);
                    return error.ClockFailed;
                },
            };
            // The request is often there already.
            self.readConn(slot);
        }
    }

    /// Takes a free slot, or the place of the connection that has come least far toward being
    /// the callback, the oldest of those: one that has sent nothing, then one whose first bytes
    /// are not a `GET` or `POST` of the callback's path, and a request that is part way last.
    fn placeConn(self: *Listener, fd: Fd) error{ClockFailed}!usize {
        const now = try nowNs();
        var slot: usize = 0;
        var best: ?struct { u8, u64 } = null;
        for (&self.conns, 0..) |*conn, i| {
            if (conn.fd < 0) {
                slot = i;
                best = null;
                break;
            }
            const rank = .{ self.progress(conn), conn.arrived };
            if (best) |b| {
                if (rank[0] > b[0] or (rank[0] == b[0] and rank[1] >= b[1])) continue;
            }
            best = rank;
            slot = i;
        }
        if (self.conns[slot].fd >= 0) {
            self.stats.dropped += 1;
            self.dropConn(slot);
        }
        std.debug.assert(slot < conn_max);
        self.arrivals += 1;
        const conn = &self.conns[slot];
        conn.fd = fd;
        conn.len = 0;
        conn.arrived = self.arrivals;
        conn.deadline_ns = now + @as(u64, self.read_timeout_ms) * std.time.ns_per_ms;
        return slot;
    }

    /// How far a connection has come toward a request for the callback: 0 nothing sent, 1 bytes
    /// that are not the start of one, 2 the start of one.
    fn progress(self: *const Listener, conn: *const Conn) u8 {
        if (conn.len == 0) return 0;
        const data = conn.buf[0..conn.len];
        const path = self.path_buf[0..self.path_len];
        for ([_][]const u8{ "GET ", "POST " }) |method| {
            if (startsLike(data, method, path)) return 2;
        }
        return 1;
    }

    fn expire(self: *Listener) PumpError!void {
        const now = try nowNs();
        for (0..conn_max) |i| {
            const conn = &self.conns[i];
            if (conn.fd >= 0 and conn.deadline_ns <= now) {
                self.stats.dropped += 1;
                self.dropConn(i);
            }
        }
    }

    /// Ends a connection and wipes what it held.
    fn dropConn(self: *Listener, slot: usize) void {
        const conn = &self.conns[slot];
        if (conn.fd >= 0) _ = c.close(conn.fd);
        conn.fd = -1;
        std.crypto.secureZero(u8, conn.buf[0..conn.len]);
        conn.len = 0;
    }

    /// Reads what the connection has sent, and acts as soon as its request is whole.
    fn readConn(self: *Listener, slot: usize) void {
        const conn = &self.conns[slot];
        while (conn.fd >= 0) {
            if (conn.len == conn.buf.len) {
                self.respond(slot, response_431);
                return;
            }
            const rc = c.recv(conn.fd, conn.buf[conn.len..].ptr, conn.buf.len - conn.len, c.MSG.DONTWAIT);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                .AGAIN => return,
                else => {
                    self.stats.dropped += 1;
                    self.dropConn(slot);
                    return;
                },
            };
            if (rc == 0) {
                // The peer closed before its request was whole.
                self.stats.dropped += 1;
                self.dropConn(slot);
                return;
            }
            conn.len += @intCast(rc);
            if (self.serve(slot)) return;
        }
    }

    /// Acts on the request of a connection if it is whole. Returns whether the connection is
    /// done, and so its slot free.
    fn serve(self: *Listener, slot: usize) bool {
        const conn = &self.conns[slot];
        const data = conn.buf[0..conn.len];
        const head_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return false;
        // After the forward every request is answered the same, whatever it is.
        if (self.taken) {
            self.respondGone(slot);
            return true;
        }
        const head_len = head_end + 4;
        const head = parseHead(data[0..head_len]) orelse {
            self.respond(slot, response_400);
            return true;
        };
        // An HTTP/1.1 request names its host once: one without a `Host` is not a request a browser
        // makes.
        if (head.http11 and head.host == null) {
            self.respond(slot, response_400);
            return true;
        }
        if (!self.matches(head)) {
            self.respond(slot, response_404);
            return true;
        }
        if (head.chunked) {
            self.respond(slot, response_400);
            return true;
        }
        if (head_len + head.content_length > conn.buf.len) {
            self.respond(slot, response_413);
            return true;
        }
        const total = head_len + head.content_length;
        if (conn.len < total) return false;
        self.forward(slot, total);
        return true;
    }

    /// The one step that takes the forward: nothing between its check and its mark.
    fn forward(self: *Listener, slot: usize, total: usize) void {
        const conn = &self.conns[slot];
        if (self.taken) {
            self.respondGone(slot);
            return;
        }
        std.debug.assert(!self.taken);
        self.taken = true;
        self.stats.forwarded += 1;
        var sink: Sink = .{ .fd = conn.fd, .timeout_ms = self.write_timeout_ms };
        const reply: Reply = .{ .ctx = &sink, .write_fn = Sink.write };
        if (self.hooks.exchange(self.hooks.ctx, conn.buf[0..total], reply)) |_| {} else |err| switch (err) {
            error.UpstreamFailed => if (sink.written == 0) {
                sendStatic(conn.fd, response_502, self.write_timeout_ms);
            },
        }
        self.dropConn(slot);
        self.hooks.finished(self.hooks.ctx, .{ .port_id = self.port_id });
    }

    fn respond(self: *Listener, slot: usize, response: []const u8) void {
        self.stats.refused += 1;
        sendStatic(self.conns[slot].fd, response, self.write_timeout_ms);
        self.dropConn(slot);
    }

    /// The static answer to a request after the forward, whatever it asks.
    fn respondGone(self: *Listener, slot: usize) void {
        self.stats.gone += 1;
        sendStatic(self.conns[slot].fd, response_410, self.write_timeout_ms);
        self.dropConn(slot);
    }

    /// Whether a request is the callback: its method, its exact path, its `state` and its host.
    fn matches(self: *const Listener, head: Head) bool {
        if (!head.method_ok) return false;
        if (!std.mem.eql(u8, head.path, self.path_buf[0..self.path_len])) return false;
        if (!self.hostOk(head.host)) return false;
        if (self.state_len == 0) return true;
        return self.stateOk(head.query);
    }

    /// A `Host` that names this port on a loopback name; no `Host` is an HTTP/1.0 request.
    fn hostOk(self: *const Listener, host: ?[]const u8) bool {
        const value = host orelse return true;
        var buf: [32]u8 = undefined;
        const names = [_][]const u8{ "localhost", "127.0.0.1", "[::1]" };
        for (names) |name| {
            const want = std.fmt.bufPrint(&buf, "{s}:{d}", .{ name, self.port }) catch return false;
            if (std.ascii.eqlIgnoreCase(value, want)) return true;
        }
        return false;
    }

    /// Whether the query carries exactly one `state`, and it is the link's, compared in constant
    /// time.
    fn stateOk(self: *const Listener, query: []const u8) bool {
        var found: usize = 0;
        var same = false;
        var key_buf: [16]u8 = undefined;
        var value_buf: [url.state_len_max]u8 = undefined;
        defer std.crypto.secureZero(u8, &key_buf);
        defer std.crypto.secureZero(u8, &value_buf);
        var pairs = std.mem.splitScalar(u8, query, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            const key = url.decode(&key_buf, pair[0..eq]) catch continue;
            if (!std.mem.eql(u8, key, "state")) continue;
            found += 1;
            const raw = if (eq < pair.len) pair[eq + 1 ..] else pair[pair.len..];
            const value = url.decode(&value_buf, raw) catch {
                same = false;
                continue;
            };
            same = constantTimeEql(value, self.state_buf[0..self.state_len]);
        }
        return found == 1 and same;
    }
};

/// The browser's connection, as the guest's reply is written to it.
const Sink = struct {
    fd: Fd,
    timeout_ms: u32,
    /// Bytes that reached the socket, a write that failed part way counted as far as it went.
    written: usize = 0,

    fn write(ctx: *anyopaque, bytes: []const u8) error{WriteFailed}!void {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        sendAll(self.fd, bytes, self.timeout_ms, &self.written) catch |err| switch (err) {
            error.SendFailed => return error.WriteFailed,
        };
    }
};

const Head = struct {
    method_ok: bool,
    http11: bool,
    path: []const u8,
    query: []const u8,
    host: ?[]const u8,
    content_length: usize,
    chunked: bool,
};

/// A byte that may not be in a line of a head: a control, but a tab where `tab_ok`.
fn isControl(byte: u8, tab_ok: bool) bool {
    if (byte == '\t') return !tab_ok;
    return byte < 0x20 or byte == 0x7f;
}

/// A header's name: one or more of the characters of RFC 9110's `token`, and no space, tab or
/// control before the colon.
fn isToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }
    return true;
}

/// Reads a request head, or null when it is not an HTTP/1 request with its lines and the headers
/// the listener reads in their one right form: no control byte, a header name that is a token
/// and ends at its colon, one `Host`, one `Content-Length` of decimal digits, and no
/// `Transfer-Encoding` beside a length.
fn parseHead(head: []const u8) ?Head {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const line = lines.next() orelse return null;
    for (line) |byte| {
        if (isControl(byte, false)) return null;
    }
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method = parts.next() orelse return null;
    const target = parts.next() orelse return null;
    const version = parts.next() orelse return null;
    if (parts.next() != null) return null;
    const http11 = std.mem.eql(u8, version, "HTTP/1.1");
    if (!http11 and !std.mem.eql(u8, version, "HTTP/1.0")) return null;
    if (method.len == 0 or target.len == 0) return null;
    const q = std.mem.indexOfScalar(u8, target, '?');
    var out: Head = .{
        .method_ok = std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "POST"),
        .http11 = http11,
        .path = if (q) |at| target[0..at] else target,
        .query = if (q) |at| target[at + 1 ..] else target[target.len..],
        .host = null,
        .content_length = 0,
        .chunked = false,
    };
    var length_seen = false;
    var host_seen = false;
    while (lines.next()) |header| {
        if (header.len == 0) break;
        // A folded line, or a line with no name and value.
        if (header[0] == ' ' or header[0] == '\t') return null;
        const colon = std.mem.indexOfScalar(u8, header, ':') orelse return null;
        const name = header[0..colon];
        if (!isToken(name)) return null;
        for (header[colon + 1 ..]) |byte| {
            if (isControl(byte, true)) return null;
        }
        const value = std.mem.trim(u8, header[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (length_seen or value.len == 0 or value.len > 7) return null;
            for (value) |digit| {
                if (digit < '0' or digit > '9') return null;
            }
            length_seen = true;
            out.content_length = std.fmt.parseInt(usize, value, 10) catch return null;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            out.chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "host")) {
            if (host_seen) return null;
            host_seen = true;
            out.host = value;
        }
    }
    if (out.chunked and length_seen) return null;
    return out;
}

/// Whether `data` is the start of `method ++ path`, or goes on from it at a `?`, a space or a `#`.
fn startsLike(data: []const u8, method: []const u8, path: []const u8) bool {
    const want = method.len + path.len;
    for (data[0..@min(data.len, want)], 0..) |byte, i| {
        const expected = if (i < method.len) method[i] else path[i - method.len];
        if (byte != expected) return false;
    }
    if (data.len <= want) return true;
    return data[want] == '?' or data[want] == ' ' or data[want] == '#';
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

fn nowNs() error{ClockFailed}!u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return error.ClockFailed;
    const sec = std.math.cast(u64, ts.sec) orelse return error.ClockFailed;
    const nsec = std.math.cast(u64, ts.nsec) orelse return error.ClockFailed;
    return sec * std.time.ns_per_s + nsec;
}

/// `::1`.
const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

/// A socket bound to `port` on one loopback address, listening.
fn bindLoopback(v6: bool, port: u16) OpenError!Fd {
    const fd = c.socket(if (v6) c.AF.INET6 else c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.SocketFailed;
    if (c.fcntl(fd, c.F.SETFL, nonblock_flag) != 0) return error.SocketFailed;
    const one: c_int = 1;
    // `SO_REUSEADDR` lets the port be bound again while its closed connections wait; it does not
    // let a second program listen on it. `SO_REUSEPORT` would, and is never set.
    if (c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int)) != 0) return error.SocketFailed;
    if (v6) {
        if (c.setsockopt(fd, c.IPPROTO.IPV6, c.IPV6.V6ONLY, &one, @sizeOf(c_int)) != 0) return error.SocketFailed;
        var addr: c.sockaddr.in6 = .{
            .port = std.mem.nativeToBig(u16, port),
            .flowinfo = 0,
            .addr = loopback6,
            .scope_id = 0,
        };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in6)) != 0) return error.BindFailed;
    } else {
        var addr: c.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, port),
            .addr = std.mem.nativeToBig(u32, 0x7f000001),
        };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.BindFailed;
    }
    if (c.listen(fd, 16) != 0) return error.ListenFailed;
    return fd;
}

/// Writes all of `bytes` within `timeout_ms` in all, adding to `sent` each part that was taken,
/// also when a later part fails.
fn sendAll(fd: Fd, bytes: []const u8, timeout_ms: u32, sent: *usize) error{SendFailed}!void {
    const start = nowNs() catch return error.SendFailed;
    const deadline = start + @as(u64, timeout_ms) * std.time.ns_per_ms;
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = c.send(fd, bytes[done..].ptr, bytes.len - done, send_flags);
        if (rc < 0) switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => {
                const now = nowNs() catch return error.SendFailed;
                if (now >= deadline) return error.SendFailed;
                var pfd: [1]c.pollfd = .{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
                const left_ms = (deadline - now) / std.time.ns_per_ms + 1;
                _ = c.poll(&pfd, 1, @intCast(left_ms));
                continue;
            },
            else => return error.SendFailed,
        };
        if (rc == 0) return error.SendFailed;
        const part: usize = @intCast(rc);
        done += part;
        sent.* += part;
    }
}

/// A static answer, then the end of the stream: a failure to send it is not another answer.
fn sendStatic(fd: Fd, response: []const u8, timeout_ms: u32) void {
    var sent: usize = 0;
    sendAll(fd, response, timeout_ms, &sent) catch |err| switch (err) {
        error.SendFailed => return,
    };
    _ = c.shutdown(fd, c.SHUT.WR);
}

const response_400 = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
const response_404 = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
const response_413 = "HTTP/1.1 413 Content Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
const response_431 = "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
const response_502 = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
const response_410 = "HTTP/1.1 410 Gone\r\nContent-Type: text/plain\r\nContent-Length: 27\r\nConnection: close\r\n\r\nThis sign-in already ended\n";

test {
    _ = @import("listener_test.zig");
}
