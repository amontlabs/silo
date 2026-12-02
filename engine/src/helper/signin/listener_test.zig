//! The one-shot callback port, live on loopback: real sockets on both addresses of `localhost`,
//! a browser's requests as bytes, a rival program that binds the port, and a guest that is a
//! function. Each test is named for the rule of `SiloSignInV2` it proves.

const std = @import("std");
const listener = @import("listener.zig");
const url = @import("url.zig");
const c = std.c;
const testing = std.testing;
const Listener = listener.Listener;

const canary = "CANARY-3f9a7c1d-code-0b44";
const ok_reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";

/// The computer behind the port: what it was sent, and what it answers.
pub const Guest = struct {
    forwards: usize = 0,
    finished: usize = 0,
    last_port_id: u32 = 0,
    event: [@sizeOf(listener.PortFinished)]u8 = undefined,
    request: [listener.request_max]u8 = undefined,
    request_len: usize = 0,
    reply: []const u8 = ok_reply,
    /// Fails after writing this many bytes of the reply, or not at all.
    fail_after: ?usize = null,
    /// Time the guest takes to answer.
    delay_ms: u32 = 0,

    pub fn hooks(self: *Guest) listener.Hooks {
        return .{ .ctx = self, .exchange = exchange, .finished = finished_fn };
    }

    fn exchange(ctx: *anyopaque, request: []const u8, reply: listener.Reply) listener.ExchangeError!void {
        const self: *Guest = @ptrCast(@alignCast(ctx));
        self.forwards += 1;
        @memcpy(self.request[0..request.len], request);
        self.request_len = request.len;
        if (self.delay_ms > 0) {
            const ts: c.timespec = .{ .sec = 0, .nsec = @as(isize, self.delay_ms) * std.time.ns_per_ms };
            _ = c.nanosleep(&ts, null);
        }
        if (self.fail_after) |count| {
            reply.write(self.reply[0..count]) catch return error.UpstreamFailed;
            return error.UpstreamFailed;
        }
        reply.write(self.reply) catch return error.UpstreamFailed;
    }

    fn finished_fn(ctx: *anyopaque, event: listener.PortFinished) void {
        const self: *Guest = @ptrCast(@alignCast(ctx));
        self.finished += 1;
        self.last_port_id = event.port_id;
        self.event = std.mem.toBytes(event);
    }
};

// ---- sockets of the test ----

const ClientError = error{ ConnectFailed, SendFailed, NoStatus };

const is_darwin = switch (@import("builtin").os.tag) {
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => true,
    else => false,
};

pub fn clientSocket(v6: bool, port: u16) ClientError!c.fd_t {
    const fd = c.socket(if (v6) c.AF.INET6 else c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.ConnectFailed;
    errdefer _ = c.close(fd);
    const tv: c.timeval = .{ .sec = 3, .usec = 0 };
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVTIMEO, &tv, @sizeOf(c.timeval));
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDTIMEO, &tv, @sizeOf(c.timeval));
    if (is_darwin) {
        const one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    if (v6) {
        var addr: c.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = loopback6, .scope_id = 0 };
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in6)) != 0) return error.ConnectFailed;
    } else {
        var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) return error.ConnectFailed;
    }
    return fd;
}

const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

pub fn sendAllFd(fd: c.fd_t, bytes: []const u8) ClientError!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (rc <= 0) return error.SendFailed;
        done += @intCast(rc);
    }
}

/// Reads until the end of the stream or the timeout.
pub fn readAllFd(fd: c.fd_t, buf: []u8) usize {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = c.read(fd, buf[n..].ptr, buf.len - n);
        if (rc <= 0) break;
        n += @intCast(rc);
    }
    return n;
}

pub fn readable(fd: c.fd_t) bool {
    var pfd: [1]c.pollfd = .{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
    return c.poll(&pfd, 1, 0) > 0;
}

pub fn statusOf(response: []const u8) ClientError!u16 {
    const head = "HTTP/1.1 ";
    if (response.len < head.len + 3 or !std.mem.startsWith(u8, response, head)) return error.NoStatus;
    return std.fmt.parseInt(u16, response[head.len..][0..3], 10) catch return error.NoStatus;
}

/// Serves until every descriptor has something to read, or the time of the test is out.
fn driveUntilReadable(l: *Listener, fds: []const c.fd_t) !void {
    var round: usize = 0;
    while (round < 100) : (round += 1) {
        try l.pump(20);
        var all = true;
        for (fds) |fd| {
            if (!readable(fd)) all = false;
        }
        if (all) return;
    }
    return error.TestUnexpectedResult;
}

/// One request on one connection, answered: the status and what came back.
const Answer = struct {
    status: u16,
    bytes: [2048]u8 = undefined,
    len: usize = 0,

    fn text(self: *const Answer) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn roundTrip(l: *Listener, v6: bool, port: u16, request: []const u8) !Answer {
    const fd = try clientSocket(v6, port);
    defer _ = c.close(fd);
    try sendAllFd(fd, request);
    try driveUntilReadable(l, &.{fd});
    var answer: Answer = .{ .status = 0 };
    answer.len = readAllFd(fd, &answer.bytes);
    answer.status = try statusOf(answer.text());
    return answer;
}

/// A port free on both addresses of `localhost`.
pub fn freePort() !u16 {
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        const v4 = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (v4 < 0) return error.TestUnexpectedResult;
        defer _ = c.close(v4);
        var addr: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        if (c.bind(v4, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) continue;
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.getsockname(v4, @ptrCast(&addr), &len) != 0) continue;
        const port = std.mem.bigToNative(u16, addr.port);
        if (port < 1024) continue;
        const rival = rivalBind(true, port, true, false) orelse continue;
        _ = c.close(rival);
        return port;
    }
    return error.TestUnexpectedResult;
}

/// Another program on the Mac that binds the port, as an OAuth library does, or as an attacker
/// would. Null when the system refuses.
pub fn rivalBind(v6: bool, port: u16, reuse_addr: bool, reuse_port: bool) ?c.fd_t {
    const fd = c.socket(if (v6) c.AF.INET6 else c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return null;
    const one: c_int = 1;
    if (reuse_addr) _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    if (reuse_port) _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEPORT, &one, @sizeOf(c_int));
    if (v6) {
        _ = c.setsockopt(fd, c.IPPROTO.IPV6, c.IPV6.V6ONLY, &one, @sizeOf(c_int));
        var addr: c.sockaddr.in6 = .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = loopback6, .scope_id = 0 };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in6)) != 0) {
            _ = c.close(fd);
            return null;
        }
    } else {
        var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) {
            _ = c.close(fd);
            return null;
        }
    }
    if (c.listen(fd, 4) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

/// Whether a program of the Mac, whatever options it sets, can listen on `port` on either address.
pub fn rivalCanBind(port: u16) bool {
    const flags = [_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true }, .{ true, true } };
    var any = false;
    for ([_]bool{ false, true }) |v6| {
        for (flags) |flag| {
            if (rivalBind(v6, port, flag[0], flag[1])) |fd| {
                _ = c.close(fd);
                any = true;
            }
        }
    }
    return any;
}

pub fn rivalCanBindAfterClose(port: u16) bool {
    // Closed connections wait on the port: a program that listens sets `SO_REUSEADDR`, as every
    // server does.
    for ([_]bool{ false, true }) |v6| {
        const fd = rivalBind(v6, port, true, false) orelse return false;
        _ = c.close(fd);
    }
    return true;
}

pub fn openFree(l: *Listener, g: *Guest, family: url.Family, path: []const u8, state: []const u8) !u16 {
    return openFreeWith(l, g, .{ .family = family, .port = 0, .path = path, .state = state, .port_id = 7 });
}

pub fn openFreeWith(l: *Listener, g: *Guest, config: listener.Config) !u16 {
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        var with_port = config;
        with_port.port = try freePort();
        l.open(with_port, g.hooks()) catch |err| switch (err) {
            error.BindFailed => continue,
            else => return err,
        };
        return with_port.port;
    }
    return error.TestUnexpectedResult;
}

fn callback(buf: []u8, port: u16, path: []const u8, query: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "GET {s}?{s} HTTP/1.1\r\nHost: localhost:{d}\r\nUser-Agent: test\r\nAccept: */*\r\n\r\n", .{ path, query, port }) catch "";
}

fn nowMs() i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

// ---- the rules ----

test "a callback is forwarded whole, its reply streamed back, and the port reported bare" {
    var l: Listener = .{};
    var g: Guest = .{};
    g.reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 12\r\nConnection: close\r\n\r\nSigned in :)";
    const port = try openFree(&l, &g, .both_localhost, "/callback", "xyz123");
    defer l.close();
    var buf: [512]u8 = undefined;
    const request = callback(&buf, port, "/callback", "code=abc&state=xyz123");
    const answer = try roundTrip(&l, false, port, request);
    try testing.expectEqual(@as(u16, 200), answer.status);
    try testing.expectEqualStrings(g.reply, answer.text());
    try testing.expectEqual(@as(usize, 1), g.forwards);
    try testing.expectEqualStrings(request, g.request[0..g.request_len]);
    try testing.expectEqual(@as(usize, 1), g.finished);
    try testing.expectEqual(@as(u32, 7), g.last_port_id);
    try testing.expect(l.isSpent());
}

test "the callback reaches the port on either address of localhost" {
    for ([_]bool{ false, true }) |v6| {
        var l: Listener = .{};
        var g: Guest = .{};
        const port = try openFree(&l, &g, .both_localhost, "/cb", "s");
        defer l.close();
        var buf: [512]u8 = undefined;
        const answer = try roundTrip(&l, v6, port, callback(&buf, port, "/cb", "code=1&state=s"));
        try testing.expectEqual(@as(u16, 200), answer.status);
        try testing.expectEqual(@as(usize, 1), g.forwards);
    }
}

test "a link with no state is matched by its path alone" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .ipv4_only, "/auth/callback", "");
    defer l.close();
    var buf: [512]u8 = undefined;
    try testing.expectEqual(@as(u16, 404), (try roundTrip(&l, false, port, callback(&buf, port, "/other", "code=1"))).status);
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, false, port, callback(&buf, port, "/auth/callback", "code=1"))).status);
    try testing.expectEqual(@as(usize, 1), g.forwards);
}

test "OneShotMeansAtMostOne: requests accepted together forward one" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st");
    defer l.close();
    var buf: [512]u8 = undefined;
    const request = callback(&buf, port, "/callback", "code=1&state=st");
    // Eight connections, on both addresses, each with its request sent before the listener has
    // taken any of them.
    var fds: [8]c.fd_t = undefined;
    for (&fds, 0..) |*fd, i| {
        fd.* = try clientSocket(i % 2 == 1, port);
        try sendAllFd(fd.*, request);
    }
    defer {
        for (fds) |fd| _ = c.close(fd);
    }
    try driveUntilReadable(&l, &fds);
    var ok: usize = 0;
    var gone: usize = 0;
    for (fds) |fd| {
        var bytes: [1024]u8 = undefined;
        const n = readAllFd(fd, &bytes);
        switch (try statusOf(bytes[0..n])) {
            200 => ok += 1,
            410 => gone += 1,
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(@as(usize, 1), ok);
    try testing.expectEqual(@as(usize, 7), gone);
    try testing.expectEqual(@as(usize, 1), g.forwards);
    try testing.expectEqual(@as(usize, 1), g.finished);
    try testing.expectEqual(@as(u64, 7), l.stats.gone);
}

const Racer = struct {
    port: u16,
    v6: bool,
    request: []const u8,
    status: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),

    fn run(self: *Racer) void {
        const fd = clientSocket(self.v6, self.port) catch return;
        defer _ = c.close(fd);
        sendAllFd(fd, self.request) catch return;
        var bytes: [1024]u8 = undefined;
        const n = readAllFd(fd, &bytes);
        const status = statusOf(bytes[0..n]) catch return;
        self.status.store(status, .release);
    }
};

test "OneShotMeansAtMostOne: requests from threads race while the guest is slow" {
    var l: Listener = .{};
    var g: Guest = .{ .delay_ms = 60 };
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st");
    defer l.close();
    var buf: [512]u8 = undefined;
    const request = callback(&buf, port, "/callback", "code=1&state=st");
    var racers: [8]Racer = undefined;
    var threads: [8]std.Thread = undefined;
    for (&racers, &threads, 0..) |*racer, *thread, i| {
        racer.* = .{ .port = port, .v6 = i % 2 == 1, .request = request };
        thread.* = try std.Thread.spawn(.{}, Racer.run, .{racer});
    }
    var round: usize = 0;
    while (round < 300) : (round += 1) {
        try l.pump(10);
        var done = true;
        for (&racers) |*racer| {
            if (racer.status.load(.acquire) == 0) done = false;
        }
        if (done) break;
    }
    for (threads) |thread| thread.join();
    var ok: usize = 0;
    var gone: usize = 0;
    for (&racers) |*racer| switch (racer.status.load(.acquire)) {
        200 => ok += 1,
        410 => gone += 1,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 1), ok);
    try testing.expectEqual(@as(usize, 7), gone);
    try testing.expectEqual(@as(usize, 1), g.forwards);
}

test "OneShotTakesTheCallback: a favicon, a probe, a wrong path or a wrong state take nothing" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "xyz123");
    defer l.close();
    var buf: [1024]u8 = undefined;
    var host_buf: [160]u8 = undefined;
    // Callbacks that are not the callback: a path and a query each.
    const pairs = [_][2][]const u8{
        .{ "/favicon.ico", "" },
        .{ "/", "state=xyz123" },
        .{ "/callback/", "code=1&state=xyz123" },
        .{ "/callbac", "code=1&state=xyz123" },
        .{ "/Callback", "code=1&state=xyz123" },
        .{ "/callback/../callback", "code=1&state=xyz123" },
        .{ "//callback", "code=1&state=xyz123" },
        .{ "/callback", "code=1" },
        .{ "/callback", "" },
        .{ "/callback", "state=" },
        .{ "/callback", "code=1&state=xyz124" },
        .{ "/callback", "code=1&state=xyz12" },
        .{ "/callback", "code=1&state=xyz1234" },
        .{ "/callback", "code=1&state=XYZ123" },
        .{ "/callback", "code=1&Xstate=xyz123" },
        .{ "/callback", "code=1&statex=xyz123" },
        .{ "/callback", "code=1&state=xyz123&state=xyz123" },
        .{ "/callback", "state=other&code=1&state=xyz123" },
        .{ "/callback", "state=xyz123&state=other" },
        .{ "/callback", "code=xyz123&state=%00" },
        .{ "/callback", "state=xyz12%" },
        // The right state as the value of another name.
        .{ "/callback", "code=state=xyz123" },
    };
    for (pairs) |pair| {
        const answer = try roundTrip(&l, false, port, callback(&buf, port, pair[0], pair[1]));
        try testing.expectEqual(@as(u16, 404), answer.status);
    }
    const raw = [_][]const u8{
        "HEAD /callback?state=xyz123 HTTP/1.1\r\nHost: localhost\r\n\r\n",
        "PUT /callback?state=xyz123 HTTP/1.0\r\nContent-Length: 0\r\n\r\n",
        "DELETE /callback?state=xyz123 HTTP/1.0\r\n\r\n",
        "OPTIONS * HTTP/1.0\r\n\r\n",
        "GET http://evil.example/callback?state=xyz123 HTTP/1.0\r\n\r\n",
        "GET callback?state=xyz123 HTTP/1.0\r\n\r\n",
        "get /callback?state=xyz123 HTTP/1.0\r\n\r\n",
    };
    for (raw) |request| {
        try testing.expectEqual(@as(u16, 404), (try roundTrip(&l, false, port, request)).status);
    }
    // A request for another site that the browser was led to send: DNS rebinding.
    for ([_][]const u8{ "evil.example", "evil.example:80", "localhost", "localhost.evil.example:1", "127.0.0.1:1", "[::2]:1" }) |host| {
        const request = std.fmt.bufPrint(&host_buf, "GET /callback?state=xyz123 HTTP/1.1\r\nHost: {s}\r\n\r\n", .{host}) catch "";
        try testing.expectEqual(@as(u16, 404), (try roundTrip(&l, false, port, request)).status);
    }
    try testing.expectEqual(@as(usize, 0), g.forwards);
    try testing.expectEqual(@as(usize, 0), g.finished);
    try testing.expect(!l.isSpent());
    try testing.expectEqual(@as(u64, pairs.len + raw.len + 6), l.stats.refused);
    // Then the real callback is still the one forward.
    const answer = try roundTrip(&l, true, port, callback(&buf, port, "/callback", "code=1&state=xyz123"));
    try testing.expectEqual(@as(u16, 200), answer.status);
    try testing.expectEqual(@as(usize, 1), g.forwards);
    try testing.expectEqual(@as(usize, 1), g.finished);
}

test "a request in another form of the same state is the same state" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .ipv4_only, "/cb", "a b+c/d");
    defer l.close();
    var buf: [512]u8 = undefined;
    const answer = try roundTrip(&l, false, port, callback(&buf, port, "/cb", "state=a%20b%2Bc%2Fd&code=1"));
    try testing.expectEqual(@as(u16, 200), answer.status);
}

test "a request that is not whole HTTP is answered 400 and takes nothing" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st");
    defer l.close();
    const bad = [_][]const u8{
        "GARBAGE\r\n\r\n",
        "GET /callback?state=st\r\n\r\n",
        "GET /callback?state=st HTTP/2.0\r\n\r\n",
        "GET /callback?state=st HTTP/1.1 extra\r\n\r\n",
        "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n",
        "GET /callback?state=st HTTP/1.1\r\n folded: header\r\n\r\n",
        "GET /callback?state=st HTTP/1.1\r\nNoColonHere\r\n\r\n",
        "GET /callback?state=st HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
        "GET /callback?state=st HTTP/1.1\r\nContent-Length: abc\r\n\r\n",
        "GET /callback?state=st HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
        "GET /callback?state=st HTTP/1.1\r\nHost: localhost\r\nHost: localhost\r\n\r\n",
        "\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03\r\n\r\n",
    };
    for (bad) |request| {
        try testing.expectEqual(@as(u16, 400), (try roundTrip(&l, false, port, request)).status);
    }
    try testing.expectEqual(@as(usize, 0), g.forwards);
    try testing.expect(!l.isSpent());
}

test "a POST is forwarded with its body, and a body too long is refused without taking" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/cb", "st");
    defer l.close();
    var buf: [1024]u8 = undefined;
    // A body too long for the one request taken whole.
    const too_long = std.fmt.bufPrint(&buf, "POST /cb?state=st HTTP/1.1\r\nHost: localhost:{d}\r\nContent-Length: 9000\r\n\r\n", .{port}) catch "";
    try testing.expectEqual(@as(u16, 413), (try roundTrip(&l, false, port, too_long)).status);
    const chunked = std.fmt.bufPrint(&buf, "POST /cb?state=st HTTP/1.1\r\nHost: localhost:{d}\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .{port}) catch "";
    try testing.expectEqual(@as(u16, 400), (try roundTrip(&l, false, port, chunked)).status);
    try testing.expect(!l.isSpent());
    const post = std.fmt.bufPrint(&buf, "POST /cb?state=st HTTP/1.1\r\nHost: localhost:{d}\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 17\r\n\r\ncode=abc&extra=12", .{port}) catch "";
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, false, port, post)).status);
    try testing.expectEqualStrings(post, g.request[0..g.request_len]);
}

test "a POST whose body comes later waits for it, and a body that never comes takes nothing" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .ipv4_only, .port = 0, .path = "/cb", .state = "st", .port_id = 7, .read_timeout_ms = 300 });
    defer l.close();
    var head_buf: [128]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buf, "POST /cb?state=st HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Length: 10\r\n\r\n", .{port}) catch "";
    // Half the body, then the rest.
    const fd = try clientSocket(false, port);
    defer _ = c.close(fd);
    try sendAllFd(fd, head);
    try sendAllFd(fd, "01234");
    try l.pump(20);
    try testing.expectEqual(@as(usize, 0), g.forwards);
    try sendAllFd(fd, "56789");
    try driveUntilReadable(&l, &.{fd});
    var bytes: [256]u8 = undefined;
    try testing.expectEqual(@as(u16, 200), try statusOf(bytes[0..readAllFd(fd, &bytes)]));
    try testing.expectEqualStrings(head, g.request[0..head.len]);
    try testing.expectEqualStrings("0123456789", g.request[head.len..g.request_len]);
}

test "CodeStaysInItsComputer: another link's state is refused, and the callback goes to its own" {
    var a: Listener = .{};
    var guest_a: Guest = .{};
    var b: Listener = .{};
    var guest_b: Guest = .{};
    const port_a = try openFree(&a, &guest_a, .both_localhost, "/callback", "state-of-a");
    defer a.close();
    const port_b = try openFree(&b, &guest_b, .both_localhost, "/callback", "state-of-b");
    defer b.close();
    var buf: [512]u8 = undefined;
    // The browser of b's sign-in reaches a's port, which is the port the program asked for.
    const stray = try roundTrip(&a, false, port_a, callback(&buf, port_a, "/callback", "code=for-b&state=state-of-b"));
    try testing.expectEqual(@as(u16, 404), stray.status);
    try testing.expectEqual(@as(usize, 0), guest_a.forwards);
    const own = try roundTrip(&b, false, port_b, callback(&buf, port_b, "/callback", "code=for-b&state=state-of-b"));
    try testing.expectEqual(@as(u16, 200), own.status);
    try testing.expectEqual(@as(usize, 1), guest_b.forwards);
    try testing.expectEqual(@as(usize, 0), guest_a.forwards);
    try testing.expect(!a.isSpent());
}

test "two computers on one port: the second open fails, and the first keeps its port" {
    var a: Listener = .{};
    var guest_a: Guest = .{};
    const port = try openFree(&a, &guest_a, .both_localhost, "/callback", "state-of-a");
    defer a.close();
    var b: Listener = .{};
    var guest_b: Guest = .{};
    for ([_]url.Family{ .both_localhost, .ipv4_only, .ipv6_only }) |family| {
        try testing.expectError(error.BindFailed, b.open(.{ .family = family, .port = port, .path = "/callback", .state = "state-of-b", .port_id = 2 }, guest_b.hooks()));
        try testing.expect(!b.isOpen());
    }
    var buf: [512]u8 = undefined;
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&a, false, port, callback(&buf, port, "/callback", "code=1&state=state-of-a"))).status);
}

test "CodeOnlyToGuest: a program on the other address makes the open fail, and nothing stays bound" {
    var l: Listener = .{};
    var g: Guest = .{};
    for ([_]bool{ false, true }) |rival_v6| {
        for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ true, true } }) |flags| {
            const port = try freePort();
            const rival = rivalBind(rival_v6, port, flags[0], flags[1]) orelse return error.TestUnexpectedResult;
            try testing.expectError(error.BindFailed, l.open(.{ .family = .both_localhost, .port = port, .path = "/cb", .state = "s", .port_id = 1 }, g.hooks()));
            try testing.expect(!l.isOpen());
            // The address that was free is free again: the open left nothing behind.
            const other = rivalBind(!rival_v6, port, true, false) orelse return error.TestUnexpectedResult;
            _ = c.close(other);
            _ = c.close(rival);
        }
    }
}

test "CodeOnlyToGuest: while the port is open no program binds either address, whatever its options" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st");
    defer l.close();
    try testing.expect(!rivalCanBind(port));
}

test "a redirect on one address holds that address and no other" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port4 = try openFree(&l, &g, .ipv4_only, "/cb", "s");
    try testing.expectError(error.ConnectFailed, clientSocket(true, port4));
    const rival6 = rivalBind(true, port4, true, false) orelse return error.TestUnexpectedResult;
    _ = c.close(rival6);
    try testing.expect(rivalBind(false, port4, true, true) == null);
    l.close();
    const port6 = try openFree(&l, &g, .ipv6_only, "/cb", "s");
    defer l.close();
    try testing.expectError(error.ConnectFailed, clientSocket(false, port6));
    const rival4 = rivalBind(false, port6, true, false) orelse return error.TestUnexpectedResult;
    _ = c.close(rival4);
    try testing.expect(rivalBind(true, port6, true, true) == null);
}

test "Linger: after the forward the port stays held and every request is gone" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st");
    var buf: [512]u8 = undefined;
    const request = callback(&buf, port, "/callback", "code=1&state=st");
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, false, port, request)).status);
    try testing.expect(l.isOpen());
    try testing.expect(!rivalCanBind(port));
    // The browser's retry with the same code, on either address, and anything else.
    for ([_]bool{ false, true, false }) |v6| {
        const retry = try roundTrip(&l, v6, port, request);
        try testing.expectEqual(@as(u16, 410), retry.status);
        try testing.expect(contains(retry.text(), "Gone"));
    }
    var other: [512]u8 = undefined;
    try testing.expectEqual(@as(u16, 410), (try roundTrip(&l, true, port, callback(&other, port, "/favicon.ico", ""))).status);
    try testing.expectEqual(@as(u16, 410), (try roundTrip(&l, false, port, "garbage\r\n\r\n")).status);
    try testing.expectEqual(@as(usize, 1), g.forwards);
    try testing.expectEqual(@as(usize, 1), g.finished);
    try testing.expect(!rivalCanBind(port));
    // Until it ends: the time limit, the computer's stop or its restore.
    l.close();
    try testing.expect(!l.isOpen());
    try testing.expect(rivalCanBindAfterClose(port));
    try testing.expectError(error.NotOpen, l.pump(0));
}

test "a closed port can be bound again at once, by the listener itself" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st");
    var buf: [512]u8 = undefined;
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, false, port, callback(&buf, port, "/callback", "code=1&state=st"))).status);
    l.close();
    // The connections it answered wait on the port: it still binds, as the next sign-in on the
    // same port needs.
    var again: Listener = .{};
    var g2: Guest = .{};
    try again.open(.{ .family = .both_localhost, .port = port, .path = "/callback", .state = "st2", .port_id = 9 }, g2.hooks());
    defer again.close();
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&again, true, port, callback(&buf, port, "/callback", "code=2&state=st2"))).status);
    try testing.expectEqual(@as(usize, 1), g2.forwards);
}

test "an open that ends before any callback frees the port" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st");
    try l.pump(5);
    l.close();
    l.close();
    try testing.expectError(error.ConnectFailed, clientSocket(false, port));
    try testing.expectError(error.ConnectFailed, clientSocket(true, port));
    try testing.expect(rivalCanBindAfterClose(port));
    try testing.expectEqual(@as(usize, 0), g.finished);
}

test "NoCodeInRecord: no byte of a request is in what the listener reports, answers or keeps" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "st-fixed");
    defer l.close();
    var buf: [1024]u8 = undefined;
    var reports: [2048]u8 = undefined;
    var reports_len: usize = 0;

    // The probes carry the code too, in the path, the query and a header.
    const probe_a = std.fmt.bufPrint(&buf, "GET /{s}?code={s}&state=wrong HTTP/1.1\r\nHost: localhost:{d}\r\nX-Code: {s}\r\n\r\n", .{ canary, canary, port, canary }) catch "";
    const probe = try roundTrip(&l, false, port, probe_a);
    try testing.expectEqual(@as(u16, 404), probe.status);
    try testing.expect(!contains(probe.text(), canary));
    const real = std.fmt.bufPrint(&buf, "GET /callback?code={s}&state=st-fixed HTTP/1.1\r\nHost: localhost:{d}\r\nCookie: c={s}\r\n\r\n", .{ canary, port, canary }) catch "";
    const answer = try roundTrip(&l, true, port, real);
    try testing.expectEqual(@as(u16, 200), answer.status);
    try testing.expect(!contains(answer.text(), canary));
    // The guest was sent it: that is the forward.
    try testing.expect(contains(g.request[0..g.request_len], canary));
    const retry = try roundTrip(&l, false, port, real);
    try testing.expectEqual(@as(u16, 410), retry.status);
    try testing.expect(!contains(retry.text(), canary));

    // What the listener reports: the event and the counters, and the listener's own memory once
    // its connections are over. Its errors are names, and carry no data.
    @memcpy(reports[reports_len..][0..g.event.len], &g.event);
    reports_len += g.event.len;
    const stats = std.mem.toBytes(l.stats);
    @memcpy(reports[reports_len..][0..stats.len], &stats);
    reports_len += stats.len;
    try testing.expect(!contains(reports[0..reports_len], canary));
    try testing.expect(!contains(std.mem.asBytes(&l), canary));
    // The event is the port's id and nothing else.
    try testing.expectEqual(@as(usize, 1), @typeInfo(listener.PortFinished).@"struct".field_names.len);
    try testing.expectEqual(@as(usize, 4), @sizeOf(listener.PortFinished));
    const event = std.mem.toBytes(listener.PortFinished{ .port_id = 7 });
    try testing.expectEqualSlices(u8, &event, &g.event);
}

test "NoCodeInRecord: a request that was never whole leaves nothing in the listener" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .ipv4_only, .port = 0, .path = "/callback", .state = "st", .port_id = 7, .read_timeout_ms = 200 });
    defer l.close();
    const fd = try clientSocket(false, port);
    defer _ = c.close(fd);
    try sendAllFd(fd, "GET /callback?code=" ++ canary ++ "&sta");
    try l.pump(20);
    var round: usize = 0;
    while (round < 20 and l.stats.dropped == 0) : (round += 1) try l.pump(50);
    try testing.expectEqual(@as(u64, 1), l.stats.dropped);
    try testing.expect(!contains(std.mem.asBytes(&l), canary));
}

test "slow connections do not keep the browser's callback out" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .both_localhost, .port = 0, .path = "/callback", .state = "st", .port_id = 7, .read_timeout_ms = 400 });
    defer l.close();
    // More slow connections than the listener holds: some say nothing, some are half a request.
    var slow: [3 * listener.conn_max]c.fd_t = undefined;
    for (&slow, 0..) |*fd, i| {
        fd.* = try clientSocket(i % 2 == 0, port);
        if (i % 3 == 1) try sendAllFd(fd.*, "GET /callback?stat");
        if (i % 3 == 2) {
            var post: [128]u8 = undefined;
            const text = std.fmt.bufPrint(&post, "POST /callback?state=st HTTP/1.1\r\nHost: localhost:{d}\r\nContent-Length: 50\r\n\r\nx", .{port}) catch "";
            try sendAllFd(fd.*, text);
        }
        try l.pump(0);
    }
    defer {
        for (slow) |fd| _ = c.close(fd);
    }
    try l.pump(20);
    var buf: [512]u8 = undefined;
    const request = callback(&buf, port, "/callback", "code=1&state=st");
    const start_ms = nowMs();
    const answer = try roundTrip(&l, false, port, request);
    const elapsed_ms = nowMs() - start_ms;
    try testing.expectEqual(@as(u16, 200), answer.status);
    try testing.expectEqual(@as(usize, 1), g.forwards);
    // Well before the slow ones' time was up.
    try testing.expect(elapsed_ms < 300);
    try testing.expect(l.stats.dropped >= slow.len - listener.conn_max);
}

test "a connection that sends nothing is let go when its time is up, and the next one is served" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .ipv4_only, .port = 0, .path = "/cb", .state = "st", .port_id = 7, .read_timeout_ms = 150 });
    defer l.close();
    const idle = try clientSocket(false, port);
    defer _ = c.close(idle);
    var round: usize = 0;
    while (round < 40 and l.stats.dropped == 0) : (round += 1) try l.pump(25);
    try testing.expectEqual(@as(u64, 1), l.stats.dropped);
    var bytes: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), readAllFd(idle, &bytes));
    var buf: [512]u8 = undefined;
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, false, port, callback(&buf, port, "/cb", "state=st"))).status);
}

test "a guest that fails answers the browser 502, and the one forward is still spent" {
    var l: Listener = .{};
    var g: Guest = .{ .fail_after = 0 };
    const port = try openFree(&l, &g, .both_localhost, "/cb", "st");
    defer l.close();
    var buf: [512]u8 = undefined;
    const request = callback(&buf, port, "/cb", "code=1&state=st");
    try testing.expectEqual(@as(u16, 502), (try roundTrip(&l, false, port, request)).status);
    try testing.expectEqual(@as(usize, 1), g.finished);
    try testing.expect(l.isSpent());
    try testing.expectEqual(@as(u16, 410), (try roundTrip(&l, false, port, request)).status);
    try testing.expectEqual(@as(usize, 1), g.forwards);
}

test "a guest that fails after part of its reply sends no answer of ours behind it" {
    var l: Listener = .{};
    var g: Guest = .{ .fail_after = 20 };
    const port = try openFree(&l, &g, .ipv4_only, "/cb", "st");
    defer l.close();
    var buf: [512]u8 = undefined;
    const fd = try clientSocket(false, port);
    defer _ = c.close(fd);
    try sendAllFd(fd, callback(&buf, port, "/cb", "code=1&state=st"));
    try driveUntilReadable(&l, &.{fd});
    var bytes: [256]u8 = undefined;
    const n = readAllFd(fd, &bytes);
    try testing.expectEqualStrings(ok_reply[0..20], bytes[0..n]);
    try testing.expectEqual(@as(usize, 1), g.finished);
}

test "a listener that is not open refuses what it cannot serve" {
    var l: Listener = .{};
    var g: Guest = .{};
    try testing.expectError(error.NotOpen, l.pump(0));
    const config: listener.Config = .{ .family = .both_localhost, .port = 5000, .path = "/cb", .port_id = 1 };
    var low = config;
    low.port = 1023;
    try testing.expectError(error.InvalidConfig, l.open(low, g.hooks()));
    var zero = config;
    zero.port = 0;
    try testing.expectError(error.InvalidConfig, l.open(zero, g.hooks()));
    var no_path = config;
    no_path.path = "";
    try testing.expectError(error.InvalidConfig, l.open(no_path, g.hooks()));
    var relative = config;
    relative.path = "cb";
    try testing.expectError(error.InvalidConfig, l.open(relative, g.hooks()));
    var long_state = config;
    var state: [url.state_len_max + 1]u8 = undefined;
    @memset(&state, 's');
    long_state.state = &state;
    try testing.expectError(error.InvalidConfig, l.open(long_state, g.hooks()));
    const port = try openFree(&l, &g, .both_localhost, "/cb", "s");
    _ = port;
    defer l.close();
    // An open one is not opened again.
    try testing.expectError(error.InvalidConfig, l.open(config, g.hooks()));
}

test "the config of a parsed link" {
    const link = try url.parse("https://auth.example.com/a?redirect_uri=http%3A%2F%2F127.0.0.1%3A41234%2Fcb%2Fid&state=s%201");
    const config = listener.Config.of(&link, 12);
    try testing.expectEqual(url.Family.ipv4_only, config.family);
    try testing.expectEqual(@as(u16, 41234), config.port);
    try testing.expectEqualStrings("/cb/id", config.path);
    try testing.expectEqualStrings("s 1", config.state);
    try testing.expectEqual(@as(u32, 12), config.port_id);
}

test "every sequence of callbacks, probes, retries and rivals follows the model" {
    var prng = std.Random.DefaultPrng.init(0x0511);
    const random = prng.random();
    var sequence: usize = 0;
    while (sequence < 60) : (sequence += 1) {
        var l: Listener = .{};
        var g: Guest = .{};
        var state_buf: [32]u8 = undefined;
        const state = std.fmt.bufPrint(&state_buf, "state-{d}-{d}", .{ sequence, random.int(u16) }) catch "";
        const port = try openFree(&l, &g, .both_localhost, "/callback", state);
        // The model: the one forward is free until a matching request is whole.
        var taken = false;
        var step: usize = 0;
        while (step < 10) : (step += 1) {
            var buf: [512]u8 = undefined;
            var query_buf: [128]u8 = undefined;
            const v6 = random.boolean();
            const matching = std.fmt.bufPrint(&query_buf, "code=c{d}&state={s}", .{ step, state }) catch "";
            switch (random.intRangeAtMost(u8, 0, 6)) {
                0 => {
                    const answer = try roundTrip(&l, v6, port, callback(&buf, port, "/callback", matching));
                    try testing.expectEqual(@as(u16, if (taken) 410 else 200), answer.status);
                    taken = true;
                },
                1 => {
                    const answer = try roundTrip(&l, v6, port, callback(&buf, port, "/favicon.ico", ""));
                    try testing.expectEqual(@as(u16, if (taken) 410 else 404), answer.status);
                },
                2 => {
                    const answer = try roundTrip(&l, v6, port, callback(&buf, port, "/callback", "code=1&state=nope"));
                    try testing.expectEqual(@as(u16, if (taken) 410 else 404), answer.status);
                },
                3 => {
                    const answer = try roundTrip(&l, v6, port, callback(&buf, port, "/callbackx", matching));
                    try testing.expectEqual(@as(u16, if (taken) 410 else 404), answer.status);
                },
                4 => {
                    // Two matching requests, one on each address, sent before either is taken.
                    const request = callback(&buf, port, "/callback", matching);
                    const first = try clientSocket(false, port);
                    defer _ = c.close(first);
                    const second = try clientSocket(true, port);
                    defer _ = c.close(second);
                    try sendAllFd(first, request);
                    try sendAllFd(second, request);
                    try driveUntilReadable(&l, &.{ first, second });
                    var a: [256]u8 = undefined;
                    var b: [256]u8 = undefined;
                    const sa = try statusOf(a[0..readAllFd(first, &a)]);
                    const sb = try statusOf(b[0..readAllFd(second, &b)]);
                    const ok_count = @as(usize, if (sa == 200) 1 else 0) + @as(usize, if (sb == 200) 1 else 0);
                    try testing.expectEqual(@as(usize, if (taken) 0 else 1), ok_count);
                    taken = true;
                },
                5 => try testing.expect(!rivalCanBind(port)),
                else => {
                    // A slow connection that never finishes: it takes nothing.
                    const fd = try clientSocket(v6, port);
                    defer _ = c.close(fd);
                    try sendAllFd(fd, "GET /callback?stat");
                    try l.pump(5);
                },
            }
            try testing.expectEqual(@as(usize, if (taken) 1 else 0), g.forwards);
            try testing.expectEqual(g.forwards, g.finished);
            try testing.expectEqual(taken, l.isSpent());
            try testing.expect(l.isOpen());
        }
        try testing.expect(!rivalCanBind(port));
        l.close();
        try testing.expect(rivalCanBindAfterClose(port));
    }
}

fn socketOption(fd: c.fd_t, level: i32, name: u32) !c_int {
    var value: c_int = -1;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, level, name, &value, &len) != 0) return error.TestUnexpectedResult;
    return value;
}

test "BothFamilies: each socket carries the options the audit measured, and never SO_REUSEPORT" {
    var l: Listener = .{};
    var g: Guest = .{};
    _ = try openFree(&l, &g, .both_localhost, "/callback", "st");
    defer l.close();
    const v4 = l.listen_fds[0];
    const v6 = l.listen_fds[1];
    try testing.expect(v4 >= 0 and v6 >= 0 and v4 != v6);
    for ([_]c.fd_t{ v4, v6 }) |fd| {
        try testing.expect(try socketOption(fd, c.SOL.SOCKET, c.SO.REUSEADDR) != 0);
        try testing.expectEqual(@as(c_int, 0), try socketOption(fd, c.SOL.SOCKET, c.SO.REUSEPORT));
        try testing.expect(c.fcntl(fd, c.F.GETFD) & c.FD_CLOEXEC != 0);
    }
    // The second address answers `::1` alone: an IPv4 client never reaches it.
    try testing.expectEqual(@as(c_int, 1), try socketOption(v6, c.IPPROTO.IPV6, c.IPV6.V6ONLY));
}

// ---- the second review's findings ----

fn expectRequests(l: *Listener, port: u16, expected: u16, requests: []const []const u8) !void {
    for (requests) |request| {
        const answer = try roundTrip(l, false, port, request);
        if (answer.status != expected) {
            try testing.expectEqualStrings(request, "the request that was answered otherwise");
        }
    }
}

test "HTTP/1.1 needs exactly one Host that names this port; HTTP/1.0 may have none" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .both_localhost, .port = 0, .path = "/callback", .state = "st", .port_id = 7, .read_timeout_ms = 300 });
    defer l.close();
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    var d: [256]u8 = undefined;
    var e: [256]u8 = undefined;
    const no_host = "GET /callback?code=1&state=st HTTP/1.1\r\nUser-Agent: x\r\n\r\n";
    const two_hosts = std.fmt.bufPrint(&a, "GET /callback?code=1&state=st HTTP/1.1\r\nHost: localhost:{d}\r\nHost: localhost:{d}\r\n\r\n", .{ port, port }) catch "";
    const two_mixed = std.fmt.bufPrint(&b, "GET /callback?code=1&state=st HTTP/1.1\r\nHost: evil.example\r\nHost: localhost:{d}\r\n\r\n", .{port}) catch "";
    const old_two = std.fmt.bufPrint(&d, "GET /callback?code=1&state=st HTTP/1.0\r\nHost: localhost:{d}\r\nHost: localhost:{d}\r\n\r\n", .{ port, port }) catch "";
    try expectRequests(&l, port, 400, &.{ no_host, two_hosts, two_mixed, old_two });
    // A Host that names another site is a different refusal: the request was whole.
    const evil_11 = std.fmt.bufPrint(&e, "GET /callback?code=1&state=st HTTP/1.1\r\nHost: evil.example\r\n\r\n", .{}) catch "";
    const evil_10 = "GET /callback?code=1&state=st HTTP/1.0\r\nHost: evil.example\r\n\r\n";
    try expectRequests(&l, port, 404, &.{ evil_11, evil_10 });
    try testing.expectEqual(@as(usize, 0), g.forwards);
    try testing.expect(!l.isSpent());
    // An HTTP/1.0 request has no need of a Host.
    const old = "GET /callback?code=1&state=st HTTP/1.0\r\n\r\n";
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, false, port, old)).status);
    try testing.expectEqual(@as(usize, 1), g.forwards);
}

test "header lines and lengths are read strictly, and nothing malformed spends the one forward" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .ipv4_only, .port = 0, .path = "/callback", .state = "st", .port_id = 7, .read_timeout_ms = 300 });
    defer l.close();
    const extras = [_][]const u8{
        // A space before the colon, as a proxy that ignores the line would not see it.
        "Host : localhost:PORT\r\nX-A: b",
        "X-A : b",
        "X A: b",
        ": b",
        "X-A\t: b",
        "X(A): b",
        "X-A: b\x01c",
        "X-A: b\x7fc",
        "X-A: b\rc",
        "X-A: b\nc",
        // A length that is not decimal digits.
        "Content-Length: +10",
        "Content-Length: -0",
        "Content-Length: 1_0",
        "Content-Length: 0x10",
        "Content-Length: 1 0",
        "Content-Length: 1e1",
        "Content-Length: ",
        "Content-Length: 99999999",
        "Content-Length: 5\r\nContent-Length: 5",
        "Content-Length: 5\r\ncontent-length: 5",
        "Content-Length: 0\r\nTransfer-Encoding: chunked",
    };
    var buf: [512]u8 = undefined;
    for (extras) |extra| {
        var line: [160]u8 = undefined;
        const fixed = if (std.mem.indexOf(u8, extra, "PORT")) |at|
            std.fmt.bufPrint(&line, "{s}{d}{s}", .{ extra[0..at], port, extra[at + 4 ..] }) catch ""
        else
            extra;
        const request = std.fmt.bufPrint(&buf, "GET /callback?code=1&state=st HTTP/1.1\r\nHost: localhost:{d}\r\n{s}\r\n\r\n", .{ port, fixed }) catch "";
        const answer = try roundTrip(&l, false, port, request);
        if (answer.status != 400) try testing.expectEqualStrings(extra, "was not answered 400");
    }
    // The request line is read as strictly.
    try expectRequests(&l, port, 400, &.{
        "GET /callback?state=st HTTP/1.1\x01\r\nHost: x\r\n\r\n",
        "GET  /callback?state=st HTTP/1.1\r\nHost: x\r\n\r\n",
        "GET /callback?state=st\x00 HTTP/1.1\r\nHost: x\r\n\r\n",
    });
    try testing.expectEqual(@as(usize, 0), g.forwards);
    try testing.expect(!l.isSpent());
    // And the same request, well formed, is the callback.
    var ok: [256]u8 = undefined;
    const good = std.fmt.bufPrint(&ok, "GET /callback?code=1&state=st HTTP/1.1\r\nHost: localhost:{d}\r\nX-Fine_header.1: v\tw\r\nContent-Length: 0\r\n\r\n", .{port}) catch "";
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, false, port, good)).status);
}

test "a callback with two states is refused without spending the forward" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback", "GOOD");
    defer l.close();
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "state=GOOD&state=EVIL", "state=EVIL&state=GOOD", "state=GOOD&code=1&sta%74e=GOOD", "state=GOOD&state=GOOD" }) |query| {
        try testing.expectEqual(@as(u16, 404), (try roundTrip(&l, false, port, callback(&buf, port, "/callback", query))).status);
    }
    try testing.expect(!l.isSpent());
    try testing.expectEqual(@as(u16, 200), (try roundTrip(&l, true, port, callback(&buf, port, "/callback", "code=1&state=GOOD"))).status);
}

/// A listener whose slots are all held: the first is the half of a callback, the rest say nothing.
fn fillSlots(l: *Listener, port: u16, partial: []const u8, idle: *[listener.conn_max - 1]c.fd_t) !c.fd_t {
    const first = try clientSocket(false, port);
    try sendAllFd(first, partial);
    try l.pump(20);
    for (idle) |*fd| {
        fd.* = try clientSocket(false, port);
        try l.pump(20);
    }
    return first;
}

test "a partial callback whose end is ready is served before a new accept can take its slot" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .ipv4_only, .port = 0, .path = "/callback", .state = "st", .port_id = 7, .read_timeout_ms = 5000 });
    defer l.close();
    var request_buf: [256]u8 = undefined;
    const request = callback(&request_buf, port, "/callback", "code=1&state=st");
    const half = request.len / 2;
    var idle: [listener.conn_max - 1]c.fd_t = undefined;
    const first = try fillSlots(&l, port, request[0..half], &idle);
    defer _ = c.close(first);
    defer for (idle) |fd| {
        _ = c.close(fd);
    };
    // The rest of the callback, and a new connection, are both there when the listener looks.
    try sendAllFd(first, request[half..]);
    const newcomer = try clientSocket(false, port);
    defer _ = c.close(newcomer);
    try l.pump(50);

    var bytes: [512]u8 = undefined;
    try testing.expectEqual(@as(u16, 200), try statusOf(bytes[0..readAllFd(first, &bytes)]));
    try testing.expectEqual(@as(usize, 1), g.forwards);
}

test "connections that say nothing are sent out before a callback that is part way" {
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFreeWith(&l, &g, .{ .family = .ipv4_only, .port = 0, .path = "/callback", .state = "st", .port_id = 7, .read_timeout_ms = 5000 });
    defer l.close();
    var request_buf: [256]u8 = undefined;
    const request = callback(&request_buf, port, "/callback", "code=1&state=st");
    const half = request.len / 2;
    var idle: [listener.conn_max - 1]c.fd_t = undefined;
    const first = try fillSlots(&l, port, request[0..half], &idle);
    defer _ = c.close(first);
    defer for (idle) |fd| {
        _ = c.close(fd);
    };
    // More silent connections than there are slots arrive: each takes the place of a silent one.
    var more: [2 * listener.conn_max]c.fd_t = undefined;
    for (&more) |*fd| {
        fd.* = try clientSocket(false, port);
        try l.pump(20);
    }
    defer for (more) |fd| {
        _ = c.close(fd);
    };
    // Junk that is not the start of a callback does not outrank it either.
    var junk: [listener.conn_max]c.fd_t = undefined;
    for (&junk) |*fd| {
        fd.* = try clientSocket(false, port);
        try sendAllFd(fd.*, "GET /favicon.i");
        try l.pump(20);
    }
    defer for (junk) |fd| {
        _ = c.close(fd);
    };
    try sendAllFd(first, request[half..]);
    try driveUntilReadable(&l, &.{first});
    var bytes: [512]u8 = undefined;
    try testing.expectEqual(@as(u16, 200), try statusOf(bytes[0..readAllFd(first, &bytes)]));
    try testing.expectEqual(@as(usize, 1), g.forwards);
}

test "what the listener kept of its link is wiped when it closes, and when its open fails" {
    const marker = "STATE-MARKER-9d41c2e7";
    var l: Listener = .{};
    var g: Guest = .{};
    const port = try openFree(&l, &g, .both_localhost, "/callback-PATHMARK", marker);
    try testing.expect(contains(std.mem.asBytes(&l), marker));
    l.close();
    try testing.expect(!contains(std.mem.asBytes(&l), marker));
    try testing.expect(!contains(std.mem.asBytes(&l), "PATHMARK"));
    // An open that fails keeps nothing either.
    const rival = rivalBind(true, port, true, false) orelse return error.TestUnexpectedResult;
    defer _ = c.close(rival);
    try testing.expectError(error.BindFailed, l.open(.{ .family = .both_localhost, .port = port, .path = "/callback-PATHMARK", .state = marker, .port_id = 1 }, g.hooks()));
    try testing.expect(!contains(std.mem.asBytes(&l), marker));
}

/// A reply of megabytes in one write, and a browser that reads late.
var big_reply: [8 << 20]u8 = undefined;

const SlowReader = struct {
    port: u16,
    request: []const u8,
    delay_ms: u32,
    total: usize = 0,
    saw_502: bool = false,

    fn run(self: *SlowReader) void {
        const fd = clientSocket(false, self.port) catch return;
        defer _ = c.close(fd);
        sendAllFd(fd, self.request) catch return;
        const ts: c.timespec = .{ .sec = @intCast(self.delay_ms / 1000), .nsec = @as(isize, self.delay_ms % 1000) * std.time.ns_per_ms };
        _ = c.nanosleep(&ts, null);
        var chunk: [65536 + 16]u8 = undefined;
        var carry: usize = 0;
        while (true) {
            const rc = c.read(fd, chunk[carry..].ptr, 65536);
            if (rc <= 0) break;
            const n: usize = @intCast(rc);
            self.total += n;
            if (std.mem.indexOf(u8, chunk[0 .. carry + n], "HTTP/1.1 502") != null) self.saw_502 = true;
            const have = carry + n;
            const keep = @min(12, have);
            std.mem.copyForwards(u8, chunk[0..keep], chunk[have - keep .. have]);
            carry = keep;
        }
    }
};

test "a reply that was cut part way is not followed by a status line of ours" {
    const head = "HTTP/1.1 200 OK\r\nContent-Length: 8388608\r\nConnection: close\r\n\r\n";
    @memcpy(big_reply[0..head.len], head);
    @memset(big_reply[head.len..], 'x');
    var l: Listener = .{};
    var g: Guest = .{ .reply = &big_reply };
    const port = try openFreeWith(&l, &g, .{ .family = .ipv4_only, .port = 0, .path = "/cb", .state = "st", .port_id = 7, .write_timeout_ms = 300 });
    defer l.close();
    var buf: [256]u8 = undefined;
    var reader: SlowReader = .{ .port = port, .request = callback(&buf, port, "/cb", "code=1&state=st"), .delay_ms = 450 };
    const thread = try std.Thread.spawn(.{}, SlowReader.run, .{&reader});
    var round: usize = 0;
    while (round < 100 and g.finished == 0) : (round += 1) try l.pump(50);
    thread.join();
    try testing.expectEqual(@as(usize, 1), g.finished);
    // Some of the reply reached the browser, and no more than the reply.
    try testing.expect(reader.total > 0 and reader.total < big_reply.len);
    try testing.expect(!reader.saw_502);
    try testing.expect(l.isSpent());
}
