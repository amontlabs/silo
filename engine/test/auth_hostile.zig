//! `every-call-authenticated` (engine): every call to the engine is authenticated and carries
//! where it comes from. Through a real Unix socket:
//!
//! - a peer of another user is closed before one byte of it is read;
//! - where a call comes from is the socket's, never what the call says: a frame that claims
//!   another origin is refused, and calls on a socket of computers are refused as `not_allowed`;
//! - a malformed frame closes the connection and never reaches the core;
//! - on a Mac, a message is taken only with the nonce the engine welcomed its own process with,
//!   the process the kernel's audit token names: another real process's nonce is refused;
//! - a peer that ends its side between frames still gets every answer it is owed;
//! - a secret's value is in no file of the data directory, no snapshot, no event, no record line
//!   and no receipt export.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const loop = @import("loop");
const drivers = @import("drivers");
const client_mod = @import("client");
const support = @import("support");
const recorder = @import("recorder");

const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const json = io.json;
const testing = std.testing;
const gpa = testing.allocator;

/// The reply to a call, from a `reply` message.
fn callReply(msg: *const socket.Message) !api.Reply {
    var body: api.ReplyBody = undefined;
    try socket.decodeBody(.reply, msg, &body);
    return switch (body) {
        .call => |r| r,
        .read => error.TestUnexpectedResult,
    };
}

const Raw = struct {
    fd: sys.Fd,
    buf: *socket.FrameBuf,
    /// The nonce the engine's welcome gave: every message after it echoes it.
    nonce: [api.nonce_size]u8 = @splat(0),

    fn open(data: []const u8) !Raw {
        var pbuf: sys.PathBuf = undefined;
        const p = try loop.datadir.socketPathOf(&pbuf, data);
        const fd = try socket.connect(p);
        socket.setTimeouts(fd, 5000);
        return .{ .fd = fd, .buf = try gpa.create(socket.FrameBuf) };
    }

    fn close(self: *Raw) void {
        sys.close(self.fd);
        gpa.destroy(self.buf);
    }

    fn hello(self: *Raw) !void {
        var h: api.Hello = .{ .versions = .{}, .role = .command };
        try h.versions.append(api.version);
        try socket.sendMessage(self.fd, self.buf, .hello, 0, 0, &socket.no_nonce, &h);
        var n: u64 = 0;
        const got = socket.readFrame(self.fd, self.buf, &n);
        try testing.expectEqual(api.Kind.welcome, got.message.header.kind);
        var w: api.Welcome = undefined;
        try socket.decodeBody(.welcome, &got.message, &w);
        self.nonce = w.nonce;
    }

    /// The kind of the next message, or null when the engine closed the connection.
    fn next(self: *Raw) !?api.Kind {
        var n: u64 = 0;
        return switch (socket.readFrame(self.fd, self.buf, &n)) {
            .message => |m| m.header.kind,
            .closed, .bad => null,
            .refuse => error.TestUnexpectedResult,
        };
    }

    /// The error the engine sent before it closed, or null when it only closed.
    fn errorThenClose(self: *Raw) !?api.ErrorCode {
        var n: u64 = 0;
        switch (socket.readFrame(self.fd, self.buf, &n)) {
            .message => |m| {
                try testing.expectEqual(api.Kind.error_msg, m.header.kind);
                var e: api.ErrorMsg = undefined;
                try socket.decodeBody(.error_msg, &m, &e);
                try testing.expectEqual(@as(?api.Kind, null), try self.next());
                return e.code;
            },
            .closed, .bad => return null,
            .refuse => return error.TestUnexpectedResult,
        }
    }
};

fn refusedOne(e: *loop.Engine) bool {
    return e.stats.load(.refused_peers) == 1;
}

test "a peer of another user is closed before one byte of it is read" {
    var tmp = try support.TmpDir.make("auth-uid");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // The engine's own check, with `getpeereid` or `SO_PEERCRED`, against a user this test is not.
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .peer_auth = .{ .expected_uid = sys.geteuid() +% 1 } });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    var raw = try Raw.open(tmp.path());
    defer raw.close();
    // The peer speaks first, a whole hello, before the engine looks at it. The engine may close
    // the connection before the bytes are sent; that too is a refusal.
    var h: api.Hello = .{ .versions = .{}, .role = .command };
    try h.versions.append(api.version);
    socket.sendMessage(raw.fd, raw.buf, .hello, 0, 0, &socket.no_nonce, &h) catch |err| switch (err) {
        error.SendFailed => {},
    };
    try support.waitFor(5000, r.engine, refusedOne);
    try testing.expectEqual(@as(?api.Kind, null), try raw.next());

    stopped = true;
    const e = r.engine;
    const stats = e.stats.snapshot();
    const last_input = e.state().last_input;
    try r.stop(gpa);
    try testing.expectEqual(@as(u64, 1), stats.get(.refused_peers));
    try testing.expectEqual(@as(u64, 0), stats.get(.accepted));
    try testing.expectEqual(@as(u64, 0), stats.get(.bytes_read));
    try testing.expectEqual(@as(u64, 0), last_input);
}

test "a frame that claims another origin is refused, and a socket of computers refuses every call" {
    var tmp = try support.TmpDir.make("auth-origin");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    {
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};
        var raw = try Raw.open(tmp.path());
        defer raw.close();
        try raw.hello();
        // Where a call comes from is not a field of the frame: bytes that would say so fall in
        // the header's nonce, which is then not the one the welcome gave.
        const body = "";
        var header: [api.header_size]u8 = undefined;
        api.encodeHeader(.{ .version = api.version, .kind = .register, .body_size = 0, .body_crc = api.crc32c(body), .session = 0, .number = 0 }, &header);
        header[32] = @backingInt(api.CallerOrigin.computer);
        try socket.sendAll(raw.fd, &header);
        try testing.expectEqual(@as(?api.ErrorCode, .unauthenticated), try raw.errorThenClose());
        try testing.expectEqual(@as(u64, 0), r.engine.state().last_input);
        stopped = true;
        try r.stop(gpa);
    }
    {
        // The same engine, its socket taken as one inside a computer: MVP refuses every way in,
        // a hello, a register, a request, a read and a follow, before anything is read.
        const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .origin = .computer });
        var stopped = false;
        errdefer if (!stopped) r.stop(gpa) catch {};
        const history = r.engine.state().history;
        const before = r.engine.state().ring.last;
        for (std.enums.values(api.Kind)) |kind| {
            switch (kind) {
                .hello, .register, .request, .read, .follow => {},
                .welcome, .registered, .reply, .state, .events, .resync, .error_msg => continue,
            }
            var raw = try Raw.open(tmp.path());
            defer raw.close();
            const len: usize = switch (kind) {
                .hello => blk: {
                    var h: api.Hello = .{ .versions = .{}, .role = .command };
                    try h.versions.append(api.version);
                    break :blk (try api.encodeToBuffer(api.Hello, &h, raw.buf[api.header_size..])).len;
                },
                .request => blk: {
                    const req: api.Request = .{ .history = history, .call = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } } };
                    break :blk (try api.encodeToBuffer(api.Request, &req, raw.buf[api.header_size..])).len;
                },
                .read => blk: {
                    const req: api.Read = .{ .history = history, .call = .{ .engine = .snapshot } };
                    break :blk (try api.encodeToBuffer(api.Read, &req, raw.buf[api.header_size..])).len;
                },
                .follow => blk: {
                    const f: api.Follow = .{ .history = history, .after = @fromBackingInt(0) };
                    break :blk (try api.encodeToBuffer(api.Follow, &f, raw.buf[api.header_size..])).len;
                },
                else => 0,
            };
            socket.sendRaw(raw.fd, raw.buf, kind, if (kind == .request) 1 else 0, if (kind == .request) 1 else 0, &raw.nonce, len) catch |err| switch (err) {
                error.SendFailed => {},
            };
            try testing.expectEqual(@as(?api.ErrorCode, .not_allowed), try raw.errorThenClose());
        }
        try testing.expectEqual(before, r.engine.state().ring.last);
        try testing.expectEqual(@as(u16, 0), r.engine.state().computers.len);
        try testing.expectEqual(@as(u64, 0), r.engine.stats.load(.bytes_read));
        stopped = true;
        try r.stop(gpa);
    }
}

test "the client checks the engine's user before it sends a byte" {
    var tmp = try support.TmpDir.make("auth-client");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // A client told the engine runs as another user finds it does not, and sends it nothing.
    try testing.expectError(error.Unauthenticated, client_mod.Client.open(gpa, tmp.path(), .{ .expected_uid = sys.geteuid() +% 1 }));
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();
    try testing.expectEqual(@as(u64, 1), try lastEvent(cl));
    stopped = true;
    try r.stop(gpa);
}

// The welcome's own nonce, echoed exactly, from a peer whose audit token is another: refused by
// the token alone, as `Challenge.accepts` compares it.
test "a message is taken only from the peer the welcome was sent to: one that became another process is refused" {
    var tmp = try support.TmpDir.make("auth-challenge");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // The token the kernel gives of the peer, changed by the test between two messages: what a
    // program that `exec`s another, or exits and leaves its socket to another, shows.
    var shift: std.atomic.Value(u32) = .init(0);
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .peer_auth = .{ .test_token_shift = &shift } });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    var raw = try Raw.open(tmp.path());
    defer raw.close();
    try raw.hello();
    try socket.sendRaw(raw.fd, raw.buf, .register, 0, 0, &raw.nonce, 0);
    try testing.expectEqual(api.Kind.registered, (try raw.next()).?);
    const before = r.engine.state().last_input;
    shift.store(1, .release);
    try socket.sendRaw(raw.fd, raw.buf, .register, 0, 0, &raw.nonce, 0);
    try testing.expectEqual(@as(?api.ErrorCode, .unauthenticated), try raw.errorThenClose());
    try testing.expectEqual(before, r.engine.state().last_input);

    // A peer that echoes no nonce at all is refused the same, the token unchanged.
    shift.store(0, .release);
    var bare = try Raw.open(tmp.path());
    defer bare.close();
    try bare.hello();
    try socket.sendRaw(bare.fd, bare.buf, .register, 0, 0, &socket.no_nonce, 0);
    try testing.expectEqual(@as(?api.ErrorCode, .unauthenticated), try bare.errorThenClose());
    try testing.expectEqual(before, r.engine.state().last_input);

    stopped = true;
    try r.stop(gpa);
}

/// The next connection to `listen_fd`, a socket that never blocks, waited for at most 5 s in
/// all: a child that exited before it connected, or a connection that went away between the
/// wait and its accept, fails the test, never hangs it.
fn acceptWithin(listen_fd: sys.Fd) !sys.Fd {
    var waited_ms: i32 = 0;
    while (waited_ms < 5000) : (waited_ms += 100) {
        var fds = [_]std.c.pollfd{.{ .fd = listen_fd, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&fds, 1, 100) != 1) continue;
        if (try socket.acceptNext(listen_fd)) |fd| return fd;
    }
    return error.Timeout;
}

/// The child's side of the test below: it connects to its parent's socket `probe`, so the parent
/// reads its audit token, then to the engine; it is welcomed, hands its nonce to its parent
/// through `out`, waits for a byte on `in`, then registers echoing that nonce. It exits 0 when
/// registered. It allocates nothing: the process it was forked from has other threads.
fn registerAsChild(probe: []const u8, path: []const u8, buf: *socket.FrameBuf, in: c_int, out: c_int) u8 {
    _ = socket.connect(probe) catch return 1;
    const fd = socket.connect(path) catch return 2;
    socket.setTimeouts(fd, 5000);
    var h: api.Hello = .{ .versions = .{}, .role = .command };
    h.versions.append(api.version) catch return 2;
    socket.sendMessage(fd, buf, .hello, 0, 0, &socket.no_nonce, &h) catch return 2;
    var n: u64 = 0;
    const got = socket.readFrame(fd, buf, &n);
    const welcome = switch (got) {
        .message => |m| m,
        .closed, .bad, .refuse => return 3,
    };
    var w: api.Welcome = undefined;
    socket.decodeBody(.welcome, &welcome, &w) catch return 3;
    if (std.c.write(out, &w.nonce, w.nonce.len) != w.nonce.len) return 4;
    var go: [1]u8 = undefined;
    if (std.c.read(in, &go, 1) != 1) return 5;
    socket.sendRaw(fd, buf, .register, 0, 0, &w.nonce, 0) catch return 6;
    return switch (socket.readFrame(fd, buf, &n)) {
        .message => |m| if (m.header.kind == .registered) 0 else 7,
        .closed, .bad, .refuse => 8,
    };
}

test "on a Mac, a nonce the engine welcomed another real process with is refused, and taken from that process" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var tmp = try support.TmpDir.make("auth-real-peer");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // No test token: the engine reads each peer's audit token from the kernel.
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    var pbuf: sys.PathBuf = undefined;
    const path = try loop.datadir.socketPathOf(&pbuf, tmp.path());
    const child_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(child_buf);
    var to_child: [2]c_int = undefined;
    var to_parent: [2]c_int = undefined;
    if (std.c.pipe(&to_child) != 0 or std.c.pipe(&to_parent) != 0) return error.PipeFailed;
    // A socket of this test's own, whose peers' audit tokens it reads from the kernel.
    var probe_buf: sys.PathBuf = undefined;
    const probe = try std.fmt.bufPrint(&probe_buf, "{s}/probe.sock", .{tmp.path()});
    const probe_fd = try socket.listen(probe);
    defer sys.close(probe_fd);
    try sys.setNonBlocking(probe_fd);

    const child = std.c.fork();
    if (child < 0) return error.ForkFailed;
    if (child == 0) {
        // Each side keeps only its own ends of the pipes, so an end closed is seen as one.
        sys.close(to_child[1]);
        sys.close(to_parent[0]);
        std.c._exit(registerAsChild(probe, path, child_buf, to_child[0], to_parent[1]));
    }
    sys.close(to_child[0]);
    sys.close(to_parent[1]);
    defer sys.close(to_child[1]);
    defer sys.close(to_parent[0]);
    var child_waited = false;
    defer if (!child_waited) {
        _ = std.c.kill(child, std.c.SIG.KILL);
        var st: c_int = 0;
        _ = std.c.waitpid(child, &st, 0);
    };

    // The kernel gives each process its own audit token: the child's names the child.
    const child_peer = try acceptWithin(probe_fd);
    defer sys.close(child_peer);
    const own_fd = try socket.connect(probe);
    defer sys.close(own_fd);
    const own_peer = try acceptWithin(probe_fd);
    defer sys.close(own_peer);
    const child_token = io.peer_auth.peerToken(child_peer) orelse return error.TestUnexpectedResult;
    const own_token = io.peer_auth.peerToken(own_peer) orelse return error.TestUnexpectedResult;
    try testing.expect(!std.mem.eql(u32, &child_token, &own_token));
    try testing.expectEqual(@as(u32, @intCast(child)), child_token[5]);
    try testing.expectEqual(@as(u32, @intCast(std.c.getpid())), own_token[5]);

    var nonce: [api.nonce_size]u8 = undefined;
    try testing.expectEqual(@as(isize, nonce.len), std.c.read(to_parent[0], &nonce, nonce.len));

    // This process, welcomed with a nonce of its own, sends the child's: refused, and nothing of
    // it reaches the core.
    var raw = try Raw.open(tmp.path());
    defer raw.close();
    try raw.hello();
    try testing.expect(!std.mem.eql(u8, &raw.nonce, &nonce));
    const before = r.engine.state().last_input;
    try socket.sendRaw(raw.fd, raw.buf, .register, 0, 0, &nonce, 0);
    try testing.expectEqual(@as(?api.ErrorCode, .unauthenticated), try raw.errorThenClose());
    try testing.expectEqual(before, r.engine.state().last_input);

    // The child, the process the kernel's token names for its connection, is taken with it.
    try testing.expectEqual(@as(isize, 1), std.c.write(to_child[1], "g", 1));
    var st: c_int = 0;
    try testing.expectEqual(child, std.c.waitpid(child, &st, 0));
    child_waited = true;
    try testing.expect(std.c.W.IFEXITED(@bitCast(st)));
    try testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(@bitCast(st)));
    try testing.expect(r.engine.state().last_input > before);

    stopped = true;
    try r.stop(gpa);
}

const Malformed = enum { bad_magic, old_version, later_version, bad_crc, oversized, nonce_not_echoed, unknown_kind, short_body };

fn sendMalformed(raw: *Raw, which: Malformed) !void {
    const body = "\x02\x01";
    var header: [api.header_size]u8 = undefined;
    api.encodeHeader(.{ .version = api.version, .kind = .read, .body_size = body.len, .body_crc = api.crc32c(body), .session = 0, .number = 0 }, &header);
    var send_body: []const u8 = body;
    switch (which) {
        .bad_magic => header[0] = 'X',
        .old_version => std.mem.writeInt(u16, header[4..6], 1, .little),
        .later_version => std.mem.writeInt(u16, header[4..6], 4, .little),
        .bad_crc => header[12] ^= 0xff,
        .oversized => std.mem.writeInt(u32, header[8..12], api.body_size_max + 1, .little),
        // A nonce that is not the one the welcome gave, or a frame before any welcome.
        .nonce_not_echoed => header[63] ^= 1,
        .unknown_kind => std.mem.writeInt(u16, header[6..8], 99, .little),
        .short_body => send_body = body[0..1],
    }
    try socket.sendAll(raw.fd, &header);
    socket.sendAll(raw.fd, send_body) catch {};
    if (which == .short_body) _ = std.c.shutdown(raw.fd, std.c.SHUT.WR);
}

test "a hello that offers only another version of the protocol is refused by name" {
    var tmp = try support.TmpDir.make("auth-hello");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .io_timeout_ms = 500 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    // Version 1, of before computers were peers, and a later one.
    // Version 2, before the welcome carried its nonce, refused cleanly as the others.
    for ([_]u16{ 1, 2, 4 }) |other| {
        var raw = try Raw.open(tmp.path());
        defer raw.close();
        var h: api.Hello = .{ .versions = .{}, .role = .command };
        try h.versions.append(other);
        try socket.sendMessage(raw.fd, raw.buf, .hello, 0, 0, &socket.no_nonce, &h);
        try testing.expectEqual(@as(?api.ErrorCode, .version_unsupported), try raw.errorThenClose());
    }
    stopped = true;
    try r.stop(gpa);
}

test "a malformed frame closes the connection and never reaches the core" {
    var tmp = try support.TmpDir.make("auth-frames");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .io_timeout_ms = 500 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};

    var log_buf: sys.PathBuf = undefined;
    const log_path = try tmp.sub(&log_buf, "engine/log");
    for (std.enums.values(Malformed)) |which| {
        for ([_]bool{ false, true }) |after_hello| {
            var raw = try Raw.open(tmp.path());
            defer raw.close();
            if (after_hello) try raw.hello();
            const before_input = r.engine.state().last_input;
            const before_log = (try sys.stat(log_path)).size;
            try sendMalformed(&raw, which);
            const code = try raw.errorThenClose();
            const expected: ?api.ErrorCode = switch (which) {
                .old_version, .later_version => .version_unsupported,
                // Before a hello, any other frame is refused; after it, one that does not echo the
                // welcome's nonce is not taken as the peer's.
                .nonce_not_echoed => if (after_hello) .unauthenticated else .invalid_input,
                .bad_magic, .bad_crc, .oversized, .unknown_kind, .short_body => null,
            };
            try testing.expectEqual(expected, code);
            try testing.expectEqual(before_input, r.engine.state().last_input);
            try testing.expectEqual(before_log, (try sys.stat(log_path)).size);
        }
    }

    // A well-framed request whose body is not a call is refused by name and changes nothing.
    var raw = try Raw.open(tmp.path());
    defer raw.close();
    try raw.hello();
    try socket.sendRaw(raw.fd, raw.buf, .register, 0, 0, &raw.nonce, 0);
    try testing.expectEqual(api.Kind.registered, (try raw.next()).?);
    const before = r.engine.state().last_input;
    @memcpy(raw.buf[api.header_size..][0..3], "\xff\xff\xff");
    try socket.sendRaw(raw.fd, raw.buf, .request, 1, 1, &raw.nonce, 3);
    var n: u64 = 0;
    const got = socket.readFrame(raw.fd, raw.buf, &n);
    try testing.expectEqual(api.Reply{ .refused = .invalid_input }, try callReply(&got.message));
    try testing.expectEqual(before, r.engine.state().last_input);
    stopped = true;
    try r.stop(gpa);
}

const canary = "CANARY-7f3c9d2e41b8-silo-secret";

fn expectNoCanary(text: []const u8) !void {
    var b64: [std.base64.standard.Encoder.calcSize(canary.len)]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, canary);
    if (std.mem.indexOf(u8, text, canary) != null or std.mem.indexOf(u8, text, enc) != null) return error.CanaryFound;
}

fn expectNoCanaryInData(data: [:0]const u8) !void {
    var found: sys.PathBuf = undefined;
    if (try support.findInFiles(gpa, data, canary, &found)) |f| {
        std.debug.print("the secret's value is in {s}\n", .{f});
        return error.CanaryFound;
    }
}

fn accepted(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => |code| {
            std.debug.print("refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    };
}

test "a secret's value is in no file, snapshot, event, record line or export" {
    var tmp = try support.TmpDir.make("auth-canary");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    // Every peer is said to be the same program, so that no text of the record hangs on the
    // path this test was built at, which holds digits that change with every build.
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .peer_auth = .{ .test_identity = &io.sim_sys.sim_peer } });
    var running = true;
    errdefer if (running) r.stop(gpa) catch {};

    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();
    const fl = try client_mod.Follower.open(gpa, tmp.path(), .{});
    defer fl.close();

    const main = (try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }))).computer.computer;
    try support.waitIdle(tmp.path());
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const secret = (try accepted(try cl.call(&.{ .secrets = .{ .add = .{
        .name = try api.SecretName.init("github"),
        .allowed_hosts = hosts,
        .value = try api.SecretValue.init(canary),
    } } }))).secret.secret;
    _ = try accepted(try cl.call(&.{ .secrets = .{ .attach = .{ .secret = secret, .computer = main, .env_var = try api.EnvVar.init("GITHUB_TOKEN") } } }));
    try support.waitIdle(tmp.path());
    // Short values, such as a digit or a word of the record's own, are taken out of text from
    // outside and never out of a line's keys, numbers, words or hashes.
    for ([_][2][]const u8{ .{ "digit", "1" }, .{ "word", "fact" } }) |sv| {
        var h2: api.SecretHosts = .{};
        try h2.append(try api.Host.init("pypi.org"));
        _ = try accepted(try cl.call(&.{ .secrets = .{ .add = .{ .name = try api.SecretName.init(sv[0]), .allowed_hosts = h2, .value = try api.SecretValue.init(sv[1]) } } }));
    }
    // A program inside asks to open a link holding the canary: the URL enters the state with
    // the secret's placeholder in its place.
    // Only a computer that runs asks: it is started first, its helper of generation 1.
    _ = try accepted(try cl.call(&.{ .computers = .{ .start = .{ .computer = main } } }));
    try support.waitIdle(tmp.path());
    try mock.observe(.{ .link_requested = .{ .computer = main, .helper_gen = 1, .url = try api.Url.init("https://example.com/cb?token=" ++ canary) } });
    try support.waitIdle(tmp.path());
    const pending_links = try cl.readReply(&.{ .links = .{ .list_pending = .{ .after = null } } });
    defer gpa.destroy(pending_links);
    try testing.expectEqual(@as(u16, 1), pending_links.links_list_pending.rows.len);
    try testing.expect(std.mem.indexOf(u8, pending_links.links_list_pending.rows.items[0].url.slice(), "silo-secret-") != null);
    // A label holding the canary is refused before the core sees it, and takes no number of
    // the session: the next call is carried out.
    try testing.expectEqual(api.Reply{ .refused = .invalid_input }, try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("one " ++ canary) } } }));
    _ = try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("one") } } }));
    try support.waitIdle(tmp.path());
    const second = (try accepted(try cl.call(&.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } }))).checkpoint.checkpoint;
    try support.waitIdle(tmp.path());
    try testing.expectEqual(@as(usize, 3), r.engine.rt.vault.count());

    // Events, as the follower saw them, and the snapshot.
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(gpa);
    var tries: u32 = 0;
    while (@backingInt(fl.view().seq) < r.engine.state().ring.last and tries < 200) : (tries += 1) {
        switch (try fl.poll(50)) {
            .events, .none, .resynced => {},
        }
        for (fl.applied.items) |*rec| {
            const t = try json.alloc(gpa, api.EventRecord, rec);
            defer gpa.free(t);
            try events.appendSlice(gpa, t);
        }
    }
    try testing.expectEqual(r.engine.state().ring.last, @backingInt(fl.view().seq));
    try expectNoCanary(events.items);
    const snap = try json.alloc(gpa, client_mod.Projection, fl.view());
    defer gpa.free(snap);
    try testing.expect(std.mem.indexOf(u8, snap, "\"github\"") != null);
    try expectNoCanary(snap);

    // The record and every export of its receipt.
    const page = try cl.readReply(&.{ .record = .{ .query = .{ .computer = main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } });
    defer gpa.destroy(page);
    const q = switch (page.*) {
        .record_query => |*p| p.lines.slice(),
        else => return error.TestUnexpectedResult,
    };
    try testing.expect(std.mem.indexOf(u8, q, "secret_attached") != null);
    try expectNoCanary(q);
    // Every line still reads as JSON, and the record checks out whole.
    var lines = std.mem.splitScalar(u8, q, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        parsed.deinit();
    }
    const verified = try cl.readReply(&.{ .record = .{ .verify = .{ .computer = main } } });
    defer gpa.destroy(verified);
    try testing.expect(verified.record_verify.ok);
    const eng_verify = try recorder.verify(gpa, r.engine.rt.recording.engine_scope.dirZ(), 0);
    try testing.expectEqual(recorder.Outcome.intact, eng_verify.outcome);
    for ([_]api.ExportFormat{ .markdown, .jsonl }) |format| {
        const got = try cl.read(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(@backingInt(second)) }, .format = format, .include_record = true, .include_diffs = true, .dest_path = null } } });
        defer got.deinit(gpa);
        const out = switch (got) {
            .bytes => |b| b,
            .reply => return error.TestUnexpectedResult,
        };
        try testing.expect(out.len > 0);
        try expectNoCanary(out);
    }
    // A bundle the engine writes, here inside the data directory, which is searched below.
    // An export into the engine's own data is refused; one beside it is written.
    var inside_buf: sys.PathBuf = undefined;
    const inside = try tmp.sub(&inside_buf, "export");
    const refused_export = try cl.readReply(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(@backingInt(second)) }, .format = .bundle, .include_record = true, .include_diffs = true, .dest_path = try api.Path.init(inside) } } });
    defer gpa.destroy(refused_export);
    try testing.expectEqual(api.ErrorCode.not_allowed, refused_export.refused);
    var out_dir = try support.TmpDir.make("auth-canary-out");
    defer out_dir.remove();
    var dest_buf: sys.PathBuf = undefined;
    const dest = try out_dir.sub(&dest_buf, "export");
    const written = try cl.readReply(&.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(@backingInt(second)) }, .format = .bundle, .include_record = true, .include_diffs = true, .dest_path = try api.Path.init(dest) } } });
    defer gpa.destroy(written);
    switch (written.*) {
        .receipts_export => |e| try testing.expectEqualStrings(dest, e.written.slice()),
        else => return error.TestUnexpectedResult,
    }

    // Every file of the data directory and of the export, while the engine runs and after a
    // clean stop.
    try expectNoCanaryInData(out_dir.path());
    try expectNoCanaryInData(tmp.path());
    running = false;
    try r.stop(gpa);
    try expectNoCanaryInData(tmp.path());
}

// ---------------------------------------------------------------------------------------------
// Random peers against a model
// ---------------------------------------------------------------------------------------------

/// While false, the engine refuses every peer, before its own check of the user.
var admit_peers: std.atomic.Value(bool) = .init(true);

/// The engine's last event, as it answers.
fn lastEvent(cl: *client_mod.Client) !u64 {
    const r = try cl.readReply(&.{ .engine = .status });
    defer gpa.destroy(r);
    return switch (r.*) {
        .engine_status => |s| @backingInt(s.event_seq),
        else => error.TestUnexpectedResult,
    };
}

/// Reads the engine's answer to a frame: a reply, after which the connection stays open, or an
/// error and a close, or a close.
fn drain(raw: *Raw) !void {
    while (try raw.next()) |kind| switch (kind) {
        .registered, .reply, .state => return,
        .error_msg, .welcome => {},
        .hello, .register, .request, .read, .follow, .events, .resync => return error.TestUnexpectedResult,
    };
}

test "random peers and frames: only an authenticated, well-formed call changes the state" {
    var tmp = try support.TmpDir.make("auth-model");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    admit_peers.store(true, .release);
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .peer_auth = .{ .test_gate = &admit_peers }, .io_timeout_ms = 200, .clock_interval_ms = 3_600_000 });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();

    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const rng = prng.random();
    // The model: how many events the engine has put out. Each session opened puts out one, and
    // the client's own register is the first.
    var expected: u64 = 1;
    // Sessions open, the client's own included: when the table is full, a new one puts out a
    // second event, for the session it evicts.
    var sessions: usize = 1;
    var i: usize = 0;
    while (i < 80) : (i += 1) {
        switch (rng.uintLessThan(u8, 4)) {
            // An honest peer opens a session.
            0 => {
                var raw = try Raw.open(tmp.path());
                defer raw.close();
                try raw.hello();
                try socket.sendRaw(raw.fd, raw.buf, .register, 0, 0, &raw.nonce, 0);
                try testing.expectEqual(api.Kind.registered, (try raw.next()).?);
                if (sessions == engine.core.limits.sessions) {
                    expected += 2;
                } else {
                    expected += 1;
                    sessions += 1;
                }
            },
            // A peer of another user sends the same.
            1 => {
                admit_peers.store(false, .release);
                defer admit_peers.store(true, .release);
                var raw = try Raw.open(tmp.path());
                defer raw.close();
                var h: api.Hello = .{ .versions = .{}, .role = .command };
                try h.versions.append(api.version);
                socket.sendMessage(raw.fd, raw.buf, .hello, 0, 0, &socket.no_nonce, &h) catch |err| switch (err) {
                    error.SendFailed => {},
                };
                try testing.expectEqual(@as(?api.Kind, null), try raw.next());
            },
            // An honest peer's register with one byte of its header changed.
            2 => {
                var raw = try Raw.open(tmp.path());
                defer raw.close();
                try raw.hello();
                var header: [api.header_size]u8 = undefined;
                api.encodeHeader(.{ .version = api.version, .kind = .register, .body_size = 0, .body_crc = api.crc32c(""), .session = 0, .number = 0 }, &header);
                header[rng.uintLessThan(usize, header.len)] ^= @as(u8, 1) << rng.int(u3);
                try socket.sendAll(raw.fd, &header);
                try drain(&raw);
            },
            // Bytes that are no frame at all.
            else => {
                var raw = try Raw.open(tmp.path());
                defer raw.close();
                if (rng.boolean()) try raw.hello();
                var junk: [200]u8 = undefined;
                rng.bytes(&junk);
                socket.sendAll(raw.fd, junk[0 .. 1 + rng.uintLessThan(usize, junk.len)]) catch |err| switch (err) {
                    error.SendFailed => {},
                };
                _ = std.c.shutdown(raw.fd, std.c.SHUT.WR);
                drain(&raw) catch |err| switch (err) {
                    // Random bytes can read as a message only the engine sends; the engine
                    // closes on it all the same.
                    error.TestUnexpectedResult => {},
                };
            },
        }
        try testing.expectEqual(expected, try lastEvent(cl));
    }
    stopped = true;
    try r.stop(gpa);
}

// ---------------------------------------------------------------------------------------------
// A peer that ends its side of the connection
// ---------------------------------------------------------------------------------------------

test "W2B-4: a peer that shuts its side for writing still gets every answer the engine owes it" {
    var tmp = try support.TmpDir.make("auth-half-close");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var raw = try Raw.open(tmp.path());
    defer raw.close();
    try raw.hello();
    try socket.sendRaw(raw.fd, raw.buf, .register, 0, 0, &raw.nonce, 0);
    var n: u64 = 0;
    const session = switch (socket.readFrame(raw.fd, raw.buf, &n)) {
        .message => |m| if (m.header.kind == .registered) m.header.session else return error.TestUnexpectedResult,
        .closed, .bad, .refuse => return error.TestUnexpectedResult,
    };
    // As a script sends its frames and then ends what it writes: reads whose answers fill more
    // than a socket's buffer, and last a call, then the end of its side.
    const history = r.engine.state().history;
    const fb = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(fb);
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(gpa);
    const reads = 2000;
    const status: api.Read = .{ .history = history, .call = .{ .engine = .status } };
    for (0..reads) |i| try frames.appendSlice(gpa, socket.encodeMessage(fb, .read, 0, i + 1, &raw.nonce, &status));
    const setup: api.Request = .{ .history = history, .call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } } };
    try frames.appendSlice(gpa, socket.encodeMessage(fb, .request, session, 1, &raw.nonce, &setup));
    try socket.sendAll(raw.fd, frames.items);
    try testing.expectEqual(@as(c_int, 0), std.c.shutdown(raw.fd, std.c.SHUT.WR));

    var answered: usize = 0;
    var call_answered = false;
    while (true) {
        switch (socket.readFrame(raw.fd, raw.buf, &n)) {
            .message => |m| {
                if (m.header.kind != .reply) return error.TestUnexpectedResult;
                if (m.header.session == session) call_answered = true else answered += 1;
            },
            .closed, .bad, .refuse => break,
        }
    }
    // The engine closed the connection: it read every frame, and carried out the call.
    const computers = r.engine.state().computers.len;
    stopped = true;
    try r.stop(gpa);
    try testing.expectEqual(@as(usize, 1), computers);
    if (answered != reads or !call_answered) {
        std.debug.print("{d} of {d} reads answered, and the call carried out {s}\n", .{ answered, reads, if (call_answered) "answered" else "never answered" });
        return error.TestUnexpectedResult;
    }
}

test "W5C-1: a peer that shut its side and is still owed answers is not closed to make room while idle connections are open" {
    try owedPeerKept(.shut);
}

test "W5C-1: a peer owed answers it has not read yet is not closed to make room while idle connections are open" {
    try owedPeerKept(.open);
}

/// A script sends reads whose answers fill more than a socket's buffer, shuts its side for
/// writing or not, and reads nothing yet. Every other place is then taken by a connection that
/// said hello and is owed nothing, each active after the script's last answer left, and one more
/// caller comes: the engine closes a connection to make room for it, and it is never the
/// script's.
fn owedPeerKept(side: enum { shut, open }) !void {
    var tmp = try support.TmpDir.make("auth-owed-room");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver() });
    var stopped = false;
    errdefer if (!stopped) r.stop(gpa) catch {};
    var script = try Raw.open(tmp.path());
    defer script.close();
    try script.hello();
    const history = r.engine.state().history;
    const fb = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(fb);
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(gpa);
    const reads = 2000;
    const status: api.Read = .{ .history = history, .call = .{ .engine = .status } };
    for (0..reads) |i| try frames.appendSlice(gpa, socket.encodeMessage(fb, .read, 0, i + 1, &script.nonce, &status));
    const hello_bytes = r.engine.stats.load(.bytes_read);
    try socket.sendAll(script.fd, frames.items);
    switch (side) {
        .shut => try testing.expectEqual(@as(c_int, 0), std.c.shutdown(script.fd, std.c.SHUT.WR)),
        .open => {},
    }
    // The engine has read every frame, and the end of the script's side when it shut it.
    var waited: u32 = 0;
    while (r.engine.stats.load(.bytes_read) < hello_bytes + frames.items.len) : (waited += 5) {
        if (waited > 10_000) return error.Timeout;
        sys.sleepMs(5);
    }
    sys.sleepMs(100);
    var idle: [loop.conns_max - 1]Raw = undefined;
    var opened: usize = 0;
    defer for (idle[0..opened]) |*x| x.close();
    while (opened < idle.len) : (opened += 1) {
        idle[opened] = try Raw.open(tmp.path());
        idle[opened].hello() catch |err| {
            opened += 1;
            return err;
        };
    }
    var extra = try Raw.open(tmp.path());
    defer extra.close();
    try extra.hello();

    var answered: usize = 0;
    var n: u64 = 0;
    while (answered < reads) {
        switch (socket.readFrame(script.fd, script.buf, &n)) {
            .message => |m| {
                if (m.header.kind != .reply) return error.TestUnexpectedResult;
                answered += 1;
            },
            .closed, .bad, .refuse => break,
        }
    }
    const closed_idle = r.engine.stats.load(.closed_idle);
    stopped = true;
    try r.stop(gpa);
    try testing.expectEqual(@as(u64, 1), closed_idle);
    if (answered != reads) {
        std.debug.print("{d} of {d} reads answered: the engine closed the script ({t}) to make room, with {d} connections owed nothing open\n", .{ answered, reads, side, loop.conns_max - 1 });
        return error.TestUnexpectedResult;
    }
}

/// How many times the engine asked who a peer is.
var identities_read: std.atomic.Value(u32) = .init(0);

fn countedPeerIdentity(ctx: *anyopaque, fd: sys.Fd, out: *io.peer_auth.Identity) void {
    _ = identities_read.fetchAdd(1, .acq_rel);
    sys.real.vtable.peerIdentity(ctx, fd, out);
}

test "who a peer is, is read once it first registers or calls: never for a connection that only reads or follows" {
    var tmp = try support.TmpDir.make("auth-identify");
    defer tmp.remove();
    identities_read.store(0, .release);
    var vtable = sys.real.vtable.*;
    vtable.peerIdentity = countedPeerIdentity;
    const ops: sys.Sys = .{ .ctx = sys.real.ctx, .vtable = &vtable };
    var mock: drivers.MockDriver = .{};
    const r = try support.Running.start(gpa, .{ .data = tmp.path(), .driver = mock.driver(), .ops = &ops });
    defer r.stop(gpa) catch |err| std.debug.print("stop: {t}\n", .{err});
    {
        const reads = try client_mod.ReadClient.open(gpa, tmp.path(), .{});
        defer reads.close();
        for (0..3) |_| {
            const got = try reads.readReply(&.{ .engine = .status });
            gpa.destroy(got);
        }
        const fl = try client_mod.Follower.open(gpa, tmp.path(), .{});
        defer fl.close();
        _ = try fl.poll(10);
    }
    try testing.expectEqual(@as(u32, 0), identities_read.load(.acquire));
    const cl = try client_mod.Client.open(gpa, tmp.path(), .{});
    defer cl.close();
    _ = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }));
    _ = try accepted(try cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("other"), .network_mode = .limited } } }));
    try testing.expectEqual(@as(u32, 1), identities_read.load(.acquire));
}
