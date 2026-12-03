//! The guest's SSH host key, pinned at the first SSH connection to a computer that has none
//! pinned: a fork makes its own host keys at its first boot, and the managed SSH entry checks
//! them strictly (`StrictHostKeyChecking yes`) against `{computer}/ssh/known_hosts`.
//!
//! Before the first connection is handed over, the helper connects to the guest's SSH itself and
//! runs the start of an SSH-2 key exchange (RFC 4253, with `curve25519-sha256` of RFC 8731 and
//! `ssh-ed25519` of RFC 8709) as far as the server's `SSH_MSG_KEX_ECDH_REPLY`, whose first field
//! is the server's host key. That key is written as `silo-<computer> ssh-ed25519 <base64>`, the
//! alias the managed entry names as `HostKeyAlias`, and the connection is dropped. Everything the
//! guest sends is bounded: `peek_timeout_ms` in all, `packet_max` bytes a packet, a few lines
//! before its version and a few messages passed over. When anything fails nothing is written,
//! and the connection goes ahead as it would have.

const std = @import("std");
const io = @import("io");

const sys = io.sys;
const Fd = sys.Fd;

/// The whole peek, from connect to the server's host key.
pub const peek_timeout_ms: u32 = 1500;
/// The longest packet read from the server: RFC 4253 asks every implementation to take 35000.
pub const packet_max: usize = 32 * 1024;
/// Lines the server may send before its version line (RFC 4253, 4.2).
const banner_lines_max = 16;
/// The longest such line, its CR LF in.
const line_max = 255;
/// `SSH_MSG_IGNORE` and `SSH_MSG_DEBUG` passed over before the message waited for.
const skipped_max = 8;

const msg_disconnect = 1;
const msg_ignore = 2;
const msg_debug = 4;
const msg_kexinit = 20;
const msg_kex_ecdh_init = 30;
const msg_kex_ecdh_reply = 31;

const client_version = "SSH-2.0-SiloPin";

/// An `ssh-ed25519` public key blob: its type and its 32 bytes, each as an SSH string.
pub const key_prefix = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
pub const key_len = key_prefix.len + 32;
pub const Key = [key_len]u8;

pub const Error = error{
    /// The server could not be reached, or the connection failed or closed.
    Unreachable,
    TimedOut,
    /// The server said something an SSH server does not say, or too much of it.
    Protocol,
    /// The server offers no `curve25519-sha256` exchange or no `ssh-ed25519` host key.
    NoCommonAlgorithm,
    /// The host key the server sent is not one `ssh-ed25519` key.
    BadKey,
};

/// Pins the host key of the SSH server at `sock` in `{dir}/ssh/known_hosts` for computer
/// `computer`, unless that file is already there: a pinned key is never replaced. The check
/// first only spares the exchange; the write itself creates the file or leaves the one another
/// writer put there meanwhile.
pub fn ensureKnownHosts(dir: [:0]const u8, computer: u64, sock: [:0]const u8) void {
    var kh_buf: sys.PathBuf = undefined;
    const kh = sys.pathZ(&kh_buf, "{s}/ssh/known_hosts", .{dir}) catch return;
    if (sys.stat(kh)) |_| return else |err| switch (err) {
        error.NotFound => {},
        else => return,
    }
    var key: Key = undefined;
    peekHostKey(sock, peek_timeout_ms, &key) catch return;
    var line: [line_max_len]u8 = undefined;
    const text = knownHostsLine(&line, computer, &key) orelse return;
    var ssh_buf: sys.PathBuf = undefined;
    const ssh_dir = sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}) catch return;
    sys.mkdirPrivate(ssh_dir) catch return;
    _ = sys.writeFileNew(ssh_dir, "known_hosts", text) catch return;
}

const b64_len = std.base64.standard.Encoder.calcSize(key_len);
/// The longest line `knownHostsLine` writes: the largest computer number, 20 digits.
pub const line_max_len = "silo-".len + 20 + " ssh-ed25519 ".len + b64_len + 1;

/// `silo-<computer> ssh-ed25519 <base64 of key>` and its end of line; null when `out` is short.
pub fn knownHostsLine(out: []u8, computer: u64, key: *const Key) ?[]const u8 {
    var b64: [b64_len]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, key);
    return std.fmt.bufPrint(out, "silo-{d} ssh-ed25519 {s}\n", .{ computer, enc }) catch null;
}

/// Connects to the SSH server at `sock` and reads its `ssh-ed25519` host key into `out`, within
/// `timeout_ms` in all.
pub fn peekHostKey(sock: [:0]const u8, timeout_ms: u32, out: *Key) Error!void {
    const now = sys.tryAwakeNs() catch return error.TimedOut;
    // One time for all of it: the connection itself, which a listener that takes none would
    // keep waiting, every write and every read.
    const started = io.socket.connectStarted(sock) catch return error.Unreachable;
    var c: Conn = .{ .fd = started.fd, .until = now + @as(u64, timeout_ms) * std.time.ns_per_ms };
    defer sys.close(c.fd);
    if (started.pending) {
        try c.wait(io.socket.poll_out);
        if (!io.socket.connectEnded(c.fd)) return error.Unreachable;
    }
    try c.sendAll(client_version ++ "\r\n");
    try c.readVersion();
    const server_init = try c.readMessage(msg_kexinit);
    try offersCurveAndEd25519(server_init);
    try c.sendPacket(&client_kexinit);
    var seed: [32]u8 = undefined;
    sys.randomBytes(&seed) catch return error.Unreachable;
    const pair = std.crypto.dh.X25519.KeyPair.generateDeterministic(seed);
    var init: [1 + 4 + 32]u8 = undefined;
    init[0] = msg_kex_ecdh_init;
    std.mem.writeInt(u32, init[1..5], 32, .big);
    @memcpy(init[5..], &pair.public_key);
    try c.sendPacket(&init);
    const reply = try c.readMessage(msg_kex_ecdh_reply);
    // byte 31, then the host key as a string.
    if (reply.len < 5) return error.Protocol;
    const n = std.mem.readInt(u32, reply[1..5], .big);
    if (n != key_len or reply.len < 5 + key_len) return error.BadKey;
    const blob = reply[5..][0..key_len];
    if (!std.mem.eql(u8, blob[0..key_prefix.len], key_prefix)) return error.BadKey;
    out.* = blob.*;
}

/// The client's `SSH_MSG_KEXINIT`: one key exchange and one host key type, and ciphers and MACs
/// any OpenSSH takes, though no packet is ever sent with them.
const client_kexinit = blk: {
    const lists = [_][]const u8{
        "curve25519-sha256,curve25519-sha256@libssh.org",
        "ssh-ed25519",
        "chacha20-poly1305@openssh.com,aes128-ctr,aes256-gcm@openssh.com",
        "chacha20-poly1305@openssh.com,aes128-ctr,aes256-gcm@openssh.com",
        "hmac-sha2-256-etm@openssh.com,hmac-sha2-256",
        "hmac-sha2-256-etm@openssh.com,hmac-sha2-256",
        "none",
        "none",
        "",
        "",
    };
    var len: usize = 1 + 16 + 1 + 4;
    for (lists) |l| len += 4 + l.len;
    var b: [len]u8 = @splat(0);
    b[0] = msg_kexinit;
    // The cookie stays zero: this exchange never makes keys.
    var at: usize = 17;
    for (lists) |l| {
        std.mem.writeInt(u32, b[at..][0..4], l.len, .big);
        @memcpy(b[at + 4 ..][0..l.len], l);
        at += 4 + l.len;
    }
    // first_kex_packet_follows, then the reserved u32: all zero.
    break :blk b;
};

/// Whether the server's KEXINIT offers `curve25519-sha256` and `ssh-ed25519`.
fn offersCurveAndEd25519(payload: []const u8) Error!void {
    if (payload.len < 17) return error.Protocol;
    var at: usize = 17;
    const kex = try nameList(payload, &at);
    const hostkey = try nameList(payload, &at);
    if (!has(kex, "curve25519-sha256") and !has(kex, "curve25519-sha256@libssh.org")) return error.NoCommonAlgorithm;
    if (!has(hostkey, "ssh-ed25519")) return error.NoCommonAlgorithm;
}

fn nameList(payload: []const u8, at: *usize) Error![]const u8 {
    if (payload.len - at.* < 4) return error.Protocol;
    const n = std.mem.readInt(u32, payload[at.*..][0..4], .big);
    if (n > payload.len - at.* - 4) return error.Protocol;
    const list = payload[at.* + 4 ..][0..n];
    at.* += 4 + n;
    return list;
}

fn has(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// One connection to the server, its unread bytes and the time it ends.
const Conn = struct {
    fd: Fd,
    until: u64,
    buf: [packet_max + 4]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    /// Waits until the socket is ready for `events`, or has ended, within the peek's time.
    fn wait(c: *Conn, events: i16) Error!void {
        while (true) {
            const now = sys.tryAwakeNs() catch return error.TimedOut;
            if (now >= c.until) return error.TimedOut;
            const ms: i32 = @intCast(@min((c.until - now) / std.time.ns_per_ms + 1, 1000));
            var fds = [_]io.socket.PollFd{.{ .fd = c.fd, .events = events, .revents = 0 }};
            _ = io.socket.pollMany(&fds, ms) catch return error.Unreachable;
            if (fds[0].revents != 0) return;
        }
    }

    fn sendAll(c: *Conn, bytes: []const u8) Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = io.socket.sendSome(c.fd, bytes[done..]) catch return error.Unreachable;
            done += n;
            if (n == 0) try c.wait(io.socket.poll_out);
        }
    }

    /// Sends `payload` as an unencrypted binary packet: its length, its padding's, the payload
    /// and at least 4 bytes of padding, to a multiple of 8.
    fn sendPacket(c: *Conn, payload: []const u8) Error!void {
        var pkt: [1024]u8 = @splat(0);
        var pad: usize = 8 - (5 + payload.len) % 8;
        if (pad < 4) pad += 8;
        const len = 1 + payload.len + pad;
        if (4 + len > pkt.len) return error.Protocol;
        std.mem.writeInt(u32, pkt[0..4], @intCast(len), .big);
        pkt[4] = @intCast(pad);
        @memcpy(pkt[5..][0..payload.len], payload);
        try c.sendAll(pkt[0 .. 4 + len]);
    }

    /// Reads until `n` bytes are held from `start`; the bytes move to the front first.
    fn fill(c: *Conn, n: usize) Error!void {
        if (n > c.buf.len) return error.Protocol;
        if (c.start + n > c.buf.len) {
            std.mem.copyForwards(u8, c.buf[0 .. c.end - c.start], c.buf[c.start..c.end]);
            c.end -= c.start;
            c.start = 0;
        }
        while (c.end - c.start < n) {
            const got = io.socket.recvSome(c.fd, c.buf[c.end..]) catch return error.Unreachable;
            const k = got orelse {
                try c.wait(io.socket.poll_in);
                continue;
            };
            if (k == 0) return error.Unreachable;
            c.end += k;
        }
    }

    /// Reads the server's version line, past the lines it may send first.
    fn readVersion(c: *Conn) Error!void {
        for (0..banner_lines_max + 1) |_| {
            var len: usize = 0;
            while (true) {
                if (len == line_max) return error.Protocol;
                try c.fill(len + 1);
                len += 1;
                if (c.buf[c.start + len - 1] == '\n') break;
            }
            const line = c.buf[c.start..][0..len];
            c.start += len;
            if (std.mem.startsWith(u8, line, "SSH-2.0-")) return;
            if (std.mem.startsWith(u8, line, "SSH-")) return error.Protocol;
        }
        return error.Protocol;
    }

    /// The payload of the next message of type `want`, past those the server may send at any
    /// time; any other message fails the peek.
    fn readMessage(c: *Conn, want: u8) Error![]const u8 {
        for (0..skipped_max + 1) |_| {
            try c.fill(4);
            const len = std.mem.readInt(u32, c.buf[c.start..][0..4], .big);
            if (len < 5 or len > packet_max) return error.Protocol;
            try c.fill(4 + len);
            const pkt = c.buf[c.start + 4 ..][0..len];
            c.start += 4 + len;
            // RFC 4253, 6: at least 4 bytes of padding, and the length, the padding's length, the
            // payload and the padding a multiple of 8.
            const pad = pkt[0];
            if (pad < 4 or pad >= len - 1 or (4 + len) % 8 != 0) return error.Protocol;
            const payload = pkt[1 .. len - pad];
            switch (payload[0]) {
                msg_ignore, msg_debug => continue,
                msg_disconnect => return error.Unreachable,
                else => {},
            }
            if (payload[0] != want) return error.Protocol;
            return payload;
        }
        return error.Protocol;
    }
};

// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const daemon = @import("helper_daemon");

/// What the stand-in server sends.
const Script = struct {
    banner: []const u8 = "SSH-2.0-OpenSSH_9.9\r\n",
    kex: []const u8 = "curve25519-sha256,sntrup761x25519-sha512",
    hostkey: []const u8 = "rsa-sha2-512,ssh-ed25519",
    /// The host key blob in the reply.
    key: []const u8 = &test_key,
    /// A packet length the server claims for its KEXINIT instead of the real one.
    forged_len: ?u32 = null,
    /// The padding of the server's KEXINIT instead of the one that aligns it with 4 or more, and
    /// whether the packet is still made a multiple of 8, with bytes after the KEXINIT's fields.
    pad: ?struct { len: usize, aligned: bool } = null,
    /// Sends nothing after its banner.
    stall: bool = false,
    /// A known_hosts another pin writes while the exchange runs, before the server's reply.
    pinned_meanwhile: ?[]const u8 = null,
};

const test_key: Key = key_prefix.* ++ @as([32]u8, @splat(0x5a));

fn packetOf(gpa: std.mem.Allocator, payload: []const u8) ![]u8 {
    var pad: usize = 8 - (5 + payload.len) % 8;
    if (pad < 4) pad += 8;
    return packetPadded(gpa, payload, pad);
}

fn packetPadded(gpa: std.mem.Allocator, payload: []const u8, pad: usize) ![]u8 {
    const len = 1 + payload.len + pad;
    const pkt = try gpa.alloc(u8, 4 + len);
    @memset(pkt, 0);
    std.mem.writeInt(u32, pkt[0..4], @intCast(len), .big);
    pkt[4] = @intCast(pad);
    @memcpy(pkt[5..][0..payload.len], payload);
    return pkt;
}

/// A stand-in SSH server on a socket of its own, serving one connection as `script` says.
const Server = struct {
    path_buf: sys.PathBuf = undefined,
    path: [:0]const u8 = undefined,
    listener: Fd = -1,
    dir: [:0]const u8 = undefined,
    script: Script,
    thread: std.Thread = undefined,
    /// How the server's one connection ended: a client that gives up ends it early.
    ended: anyerror!void = {},

    fn start(s: *Server, dir: [:0]const u8) !void {
        s.dir = dir;
        s.path = try sys.pathZ(&s.path_buf, "{s}/ssh.sock", .{dir});
        s.listener = try io.socket.listen(s.path);
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
    }

    fn join(s: *Server) void {
        s.thread.join();
        sys.close(s.listener);
    }

    fn serve(s: *Server) void {
        s.ended = s.serveOne();
    }

    fn serveOne(s: *Server) !void {
        const gpa = std.heap.page_allocator;
        const fd = while (true) {
            if (try io.socket.acceptNext(s.listener)) |a| break a;
            if (!try io.socket.pollReadable(s.listener, 3000)) return error.TimedOut;
        };
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 3000);
        try io.socket.sendAll(fd, "a line before the version\r\n");
        try io.socket.sendAll(fd, s.script.banner);
        if (s.script.stall) {
            var one: [256]u8 = undefined;
            while ((io.socket.recvFull(fd, &one) catch 0) > 0) {}
            return;
        }
        // An ignored message, then KEXINIT.
        const ignore = try packetOf(gpa, "\x02\x00\x00\x00\x00");
        defer gpa.free(ignore);
        try io.socket.sendAll(fd, ignore);
        var kexinit: std.ArrayList(u8) = .empty;
        defer kexinit.deinit(gpa);
        try kexinit.append(gpa, msg_kexinit);
        try kexinit.appendNTimes(gpa, 0x11, 16);
        for ([_][]const u8{ s.script.kex, s.script.hostkey, "aes128-ctr", "aes128-ctr", "hmac-sha2-256", "hmac-sha2-256", "none", "none", "", "" }) |l| {
            var n: [4]u8 = undefined;
            std.mem.writeInt(u32, &n, @intCast(l.len), .big);
            try kexinit.appendSlice(gpa, &n);
            try kexinit.appendSlice(gpa, l);
        }
        try kexinit.appendNTimes(gpa, 0, 5);
        if (s.script.pad) |p| {
            const want: usize = if (p.aligned) 0 else 1;
            while ((5 + kexinit.items.len + p.len) % 8 != want) try kexinit.append(gpa, 0);
        }
        const kpkt = if (s.script.pad) |p| try packetPadded(gpa, kexinit.items, p.len) else try packetOf(gpa, kexinit.items);
        defer gpa.free(kpkt);
        if (s.script.forged_len) |l| std.mem.writeInt(u32, kpkt[0..4], l, .big);
        try io.socket.sendAll(fd, kpkt);
        if (s.script.forged_len != null) return;
        // The client's version line, KEXINIT and ECDH_INIT are read and not checked here.
        if (s.script.pinned_meanwhile) |text| {
            var b: sys.PathBuf = undefined;
            const ssh_dir = try sys.pathZ(&b, "{s}/ssh", .{s.dir});
            try sys.mkdirPrivate(ssh_dir);
            try sys.writeFileAtomic(ssh_dir, "known_hosts", text);
        }
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(gpa);
        try reply.append(gpa, msg_kex_ecdh_reply);
        var n: [4]u8 = undefined;
        std.mem.writeInt(u32, &n, @intCast(s.script.key.len), .big);
        try reply.appendSlice(gpa, &n);
        try reply.appendSlice(gpa, s.script.key);
        try reply.appendNTimes(gpa, 0x22, 4 + 32 + 4 + 83);
        const rpkt = try packetOf(gpa, reply.items);
        defer gpa.free(rpkt);
        try io.socket.sendAll(fd, rpkt);
        var rest: [4096]u8 = undefined;
        _ = io.socket.recvFull(fd, &rest) catch 0;
    }
};

const Dir = struct {
    root: daemon.lock.TestDir = undefined,
    path: [:0]const u8 = undefined,

    fn make(d: *Dir) !void {
        d.root = try daemon.lock.TestDir.make();
        d.path = d.root.path();
    }

    fn remove(d: *Dir) void {
        var b: sys.PathBuf = undefined;
        for ([_][]const u8{ "ssh/known_hosts", "ssh.sock" }) |n| {
            const p = sys.pathZ(&b, "{s}/{s}", .{ d.path, n }) catch continue;
            sys.unlink(p) catch |err| switch (err) {
                // Left behind: the next test's folder has a name of its own.
                error.WriteFailed => {},
            };
        }
        if (sys.pathZ(&b, "{s}/ssh", .{d.path})) |p| {
            sys.rmdir(p) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        } else |err| switch (err) {
            error.NameTooLong => {},
        }
        d.root.remove();
    }

    fn knownHosts(d: *const Dir, out: []u8) !?[]const u8 {
        var b: sys.PathBuf = undefined;
        const p = try sys.pathZ(&b, "{s}/ssh/known_hosts", .{d.path});
        const fd = sys.open(p, .read) catch |err| switch (err) {
            error.NotFound => return null,
            else => return err,
        };
        defer sys.close(fd);
        try testing.expectEqual(@as(u32, 0o600), (try sys.stat(p)).mode & 0o777);
        return out[0..try sys.readFull(fd, out)];
    }
};

/// What a pin against a stand-in server left: its folder and the known_hosts written, if any.
const Pinned = struct {
    dir: Dir = .{},
    buf: [256]u8 = undefined,
    len: ?usize = null,

    fn text(p: *const Pinned) ?[]const u8 {
        return if (p.len) |n| p.buf[0..n] else null;
    }
};

fn pinWith(p: *Pinned, script: Script) !void {
    p.* = .{};
    try p.dir.make();
    errdefer p.dir.remove();
    var s: Server = .{ .script = script };
    try s.start(p.dir.path);
    ensureKnownHosts(p.dir.path, 42, s.path);
    s.join();
    if (try p.dir.knownHosts(&p.buf)) |t| p.len = t.len;
}

test "the host key of the guest's SSH is pinned for silo-<computer>, private to the user" {
    var r: Pinned = undefined;
    try pinWith(&r, .{});
    defer r.dir.remove();
    var want: [line_max_len]u8 = undefined;
    try testing.expectEqualStrings(knownHostsLine(&want, 42, &test_key).?, r.text() orelse return error.TestUnexpectedResult);
    var widest: [line_max_len]u8 = undefined;
    try testing.expect(knownHostsLine(&widest, std.math.maxInt(u64), &test_key) != null);
    try testing.expect(std.mem.startsWith(u8, r.text().?, "silo-42 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI"));
}

test "a server that offers no ed25519 key, sends another type, a malformed or an oversized packet, has nothing pinned" {
    const scripts = [_]Script{
        .{ .hostkey = "rsa-sha2-512" },
        .{ .kex = "diffie-hellman-group14-sha256" },
        .{ .key = "\x00\x00\x00\x07ssh-rsa\x00\x00\x00\x03\x01\x00\x01" },
        .{ .key = key_prefix ++ "short" },
        .{ .banner = "SSH-1.5-old\r\n" },
        .{ .forged_len = packet_max + 1 },
        .{ .forged_len = 3 },
        // RFC 4253, 6: padding under 4 bytes, and a packet not a multiple of 8.
        .{ .pad = .{ .len = 2, .aligned = true } },
        .{ .pad = .{ .len = 4, .aligned = false } },
    };
    for (scripts) |sc| {
        var r: Pinned = undefined;
        try pinWith(&r, sc);
        defer r.dir.remove();
        try testing.expectEqual(@as(?[]const u8, null), r.text());
    }
}

test "a server's KEXINIT with more padding than it needs is read" {
    var r: Pinned = undefined;
    try pinWith(&r, .{ .pad = .{ .len = 12, .aligned = true } });
    defer r.dir.remove();
    try testing.expect(r.text() != null);
}

test "a known_hosts already there is never replaced, and no connection is made for it" {
    var d: Dir = .{};
    try d.make();
    defer d.remove();
    var b: sys.PathBuf = undefined;
    try sys.mkdirPrivate(try sys.pathZ(&b, "{s}/ssh", .{d.path}));
    try sys.writeFileAtomic(try sys.pathZ(&b, "{s}/ssh", .{d.path}), "known_hosts", "silo-42 ssh-ed25519 KEPT\n");
    // No server listens: a connection would fail, and nothing changes either way.
    var sb: sys.PathBuf = undefined;
    ensureKnownHosts(d.path, 42, try sys.pathZ(&sb, "{s}/ssh.sock", .{d.path}));
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("silo-42 ssh-ed25519 KEPT\n", (try d.knownHosts(&out)).?);
}

test "a server that stalls after its version is left at the peek's time in all, and nothing is pinned" {
    const start = try sys.tryAwakeNs();
    var r: Pinned = undefined;
    try pinWith(&r, .{ .stall = true });
    defer r.dir.remove();
    const took = (try sys.tryAwakeNs()) - start;
    try testing.expectEqual(@as(?[]const u8, null), r.text());
    try testing.expect(took >= (peek_timeout_ms - 100) * std.time.ns_per_ms);
    try testing.expect(took < (peek_timeout_ms + 1000) * std.time.ns_per_ms);
}

test "a known_hosts another pin writes while the exchange runs is kept, never replaced" {
    var r: Pinned = undefined;
    try pinWith(&r, .{ .pinned_meanwhile = "silo-42 ssh-ed25519 FIRST\n" });
    defer r.dir.remove();
    try testing.expectEqualStrings("silo-42 ssh-ed25519 FIRST\n", r.text() orelse return error.TestUnexpectedResult);
}

test "a listener whose queue is full holds the peek no longer than its time in all" {
    var d: Dir = .{};
    try d.make();
    defer d.remove();
    var b: sys.PathBuf = undefined;
    const path = try sys.pathZ(&b, "{s}/ssh.sock", .{d.path});
    const listener = try io.socket.listen(path);
    defer sys.close(listener);
    // Connections nobody takes, until the queue refuses or holds the next one.
    var held: [256]Fd = undefined;
    var n: usize = 0;
    defer for (held[0..n]) |fd| sys.close(fd);
    while (n < held.len) {
        const s = io.socket.connectStarted(path) catch break;
        held[n] = s.fd;
        n += 1;
        if (s.pending) break;
    }
    const start = try sys.tryAwakeNs();
    var key: Key = undefined;
    if (peekHostKey(path, 300, &key)) |_| return error.TestUnexpectedResult else |err| switch (err) {
        error.Unreachable, error.TimedOut => {},
        error.Protocol, error.NoCommonAlgorithm, error.BadKey => return error.TestUnexpectedResult,
    }
    try testing.expect((try sys.tryAwakeNs()) - start < 1300 * std.time.ns_per_ms);
}
