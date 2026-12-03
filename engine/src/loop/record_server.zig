//! The engine's end of the lines its computers' sources send: `{data}/run/record.sock`
//! (`lines-bypass-the-core`, `sources-number-their-lines-v2`).
//!
//! A helper sends the lines of its computer's sources here: the boundary, the disk tap and Silo's
//! kernel. They go straight to the counts of the computer's scope of the record
//! (`recorder.counts`), which numbers them, writes their gaps, passes their strings through the
//! secret vault's filter and refuses them while a secret has no value (`VaultGate`). They never
//! reach the core: this file does not import it, and what it is given to find a computer's counts
//! is a function, not the core's state.
//!
//! The socket is the engine's user's alone: 0600, and each peer is checked as the kernel knows it
//! before one byte of it is read. Every socket is non-blocking and waited on in the loop's one
//! `poll`, with the callers'.
//!
//! On the link, little-endian, every frame either way starts with its length (the bytes after
//! it), the computer, and the source's origin: `0` for an outside fact and `1` for an inside
//! report, then its place in the recorder's list of such sources (`recorder.Source.Outside`,
//! `recorder.Source.Inside`). A frame from a source then holds one frame of `recorder.counts`. A
//! frame to it holds one answer: what (1 welcome, 2 ack, 3 ended, 4 stale) and three numbers
//! (welcome: the count, the last number held and the process; ack and ended: the count and the
//! last number; stale: the count).
//!
//! A peer whose frame does not read as this, names a computer the engine does not hold, or the
//! recorder itself as its source, is closed. A peer that ends its side, or is closed so, without
//! ending a count it sent frames for, is a source that died: the count ends with a gap of
//! unknown size. A line the recorder refuses for now, or cannot write, closes the peer without
//! that: its source takes the count up again from the last number held.

const std = @import("std");
const io = @import("io");
const recorder = @import("recorder");

const sys = io.sys;
const socket = io.socket;
const counts = recorder.counts;
const Source = recorder.Source;

pub const Fd = sys.Fd;
pub const Counts = counts.Counts(counts.ScopeLog);

/// The helpers connected at once: one for each computer that runs, and room for reconnects, as
/// many as the callers' connections.
pub const conns_max = 64;
/// A frame's length, computer and origin.
pub const envelope_size = 4 + 8 + 2;
/// An answer's bytes after its length.
pub const reply_body_size = 8 + 2 + 1 + 24;
pub const reply_size = 4 + reply_body_size;
/// The longest frame a source sends, after its length.
const body_max = 8 + 2 + counts.frame_size_max;
/// The answers waiting to be sent to one peer. One that lets more pile up does not read them,
/// and is closed.
const out_max = 64 * reply_size;
/// The pairs of computer and source one peer sends frames for: a helper sends its computer's
/// three.
const opened_max = 8;
/// The frames read from one peer in one turn of the loop: no peer keeps the others waiting.
const frames_per_turn = 64;

/// What the server is given of the engine.
pub const Target = struct {
    ctx: *anyopaque,
    /// The counts of `computer`'s sources; null when the engine holds no such computer, or its
    /// record cannot be opened now.
    counts_fn: *const fn (ctx: *anyopaque, computer: u64) ?*Counts,
    /// Whether the peer of `fd` may send lines, as the kernel knows it. It reads nothing.
    allows_fn: *const fn (ctx: *anyopaque, fd: Fd) bool,
};

const Opened = struct { computer: u64, origin: counts.Origin };

const Conn = struct {
    fd: Fd = -1,
    /// The frame being read, its length first; made when the peer is taken.
    in: []u8 = &.{},
    /// The memory of `in` and `out`, made as one when the peer is taken, so a server's slots of
    /// peers not connected hold no buffer.
    buf: []u8 = &.{},
    in_len: usize = 0,
    /// When the frame being read began to arrive, or null between frames.
    frame_started_ns: ?u64 = null,
    /// When a frame last came in, or the peer last took an answer.
    last_active_ns: u64 = 0,
    out: []u8 = &.{},
    out_len: usize = 0,
    out_pos: usize = 0,
    opened: [opened_max]Opened = undefined,
    opened_len: usize = 0,

    fn live(c: *const Conn) bool {
        return c.fd >= 0;
    }

    fn owns(c: *const Conn, computer: u64, origin: counts.Origin) ?usize {
        for (c.opened[0..c.opened_len], 0..) |o, i| {
            if (o.computer == computer and sameOrigin(o.origin, origin)) return i;
        }
        return null;
    }
};

fn sameOrigin(a: counts.Origin, b: counts.Origin) bool {
    return std.mem.eql(u8, &originBytes(a), &originBytes(b));
}

/// The origin a frame names; null for one the recorder does not take from a source, the recorder
/// itself among them.
pub fn originOf(kind: u8, tag: u8) ?counts.Origin {
    switch (kind) {
        0 => {
            const who = std.enums.fromInt(Source.Outside, tag) orelse return null;
            return switch (who) {
                .boundary, .disk_tap, .comparer => .{ .outside_fact = who },
                .recorder => null,
            };
        },
        1 => return .{ .inside_report = std.enums.fromInt(Source.Inside, tag) orelse return null },
        else => return null,
    }
}

fn originBytes(o: counts.Origin) [2]u8 {
    return switch (o) {
        .outside_fact => |who| .{ 0, @backingInt(who) },
        .inside_report => |who| .{ 1, @backingInt(who) },
    };
}

/// One answer as the link carries it.
pub fn encodeReply(out: *[reply_size]u8, computer: u64, r: counts.Reply) void {
    std.mem.writeInt(u32, out[0..4], reply_body_size, .little);
    std.mem.writeInt(u64, out[4..12], computer, .little);
    const origin = originBytes(r.origin);
    out[12] = origin[0];
    out[13] = origin[1];
    const what: u8, const a: u64, const b: u64, const d: u64 = switch (r.what) {
        .welcome => |w| .{ 1, w.count, w.last_held, w.process },
        .ack => |k| .{ 2, k.count, k.last, 0 },
        .ended => |e| .{ 3, e.count, e.last, 0 },
        .stale => |s| .{ 4, s.count, 0, 0 },
    };
    out[14] = what;
    std.mem.writeInt(u64, out[15..23], a, .little);
    std.mem.writeInt(u64, out[23..31], b, .little);
    std.mem.writeInt(u64, out[31..39], d, .little);
}

pub const Stats = struct {
    frames: u64 = 0,
    replies: u64 = 0,
    refused_peers: u64 = 0,
    /// Peers closed for a frame that did not read, a computer the engine does not hold, or an
    /// origin the recorder does not take.
    closed_bad: u64 = 0,
    /// Peers closed because the recorder refused or could not write a line: their source takes
    /// the count up again.
    closed_refused: u64 = 0,
    /// Counts ended because their source died.
    died: u64 = 0,
    /// Peers closed for sending nothing past the idle timeout.
    closed_idle: u64 = 0,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    target: Target,
    listen_fd: Fd,
    conns: [conns_max]Conn = @splat(.{}),
    /// Which slot of the poll each entry is, from `fillPoll` to `onPoll`: the listening socket
    /// (null) or a peer.
    polled: [conns_max + 1]?usize = @splat(null),
    polled_len: usize = 0,
    /// How long one frame may take to arrive, from its first byte.
    io_timeout_ns: u64,
    /// How long a peer that sends nothing is kept: a live source says its last number long before.
    idle_timeout_ns: u64,
    stats: Stats = .{},

    pub const OpenError = error{ ListenFailed, SocketPathTooLong, OutOfMemory };

    /// Listens on `path`, which only its owner may use.
    /// Listens on `path`, which only its owner may use. The server is made on the heap, and
    /// `close` frees it.
    pub fn open(gpa: std.mem.Allocator, path: [:0]const u8, target: Target, io_timeout_ms: u32, idle_timeout_ms: u32) OpenError!*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        const fd = socket.listen(path) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.ListenFailed => return error.ListenFailed,
        };
        // A server that does not open leaves no socket a helper would find and be refused on.
        errdefer socket.removeSocketFile(path) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        errdefer socket.close(fd);
        socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => return error.ListenFailed,
        };
        self.gpa = gpa;
        self.target = target;
        self.listen_fd = fd;
        self.conns = @splat(.{});
        self.polled = @splat(null);
        self.polled_len = 0;
        self.io_timeout_ns = @as(u64, io_timeout_ms) * std.time.ns_per_ms;
        self.idle_timeout_ns = @as(u64, idle_timeout_ms) * std.time.ns_per_ms;
        self.stats = .{};
        return self;
    }

    /// Closes every peer and the listening socket, as the engine stops, and frees the server.
    /// The counts stay open: the record holds them, and each source takes its count up again
    /// with the next engine. The socket's file is the caller's to remove.
    pub fn close(self: *Server) void {
        for (&self.conns) |*c| self.closeConn(c, .refused, 0);
        socket.close(self.listen_fd);
        self.gpa.destroy(self);
    }

    /// Puts the listening socket and every peer into `fds`; returns how many.
    pub fn fillPoll(self: *Server, fds: []socket.PollFd) usize {
        fds[0] = .{ .fd = self.listen_fd, .events = socket.poll_in, .revents = 0 };
        self.polled[0] = null;
        var n: usize = 1;
        for (&self.conns, 0..) |*c, i| {
            if (!c.live()) continue;
            const events: i16 = if (c.out_len > c.out_pos) socket.poll_in | socket.poll_out else socket.poll_in;
            fds[n] = .{ .fd = c.fd, .events = events, .revents = 0 };
            self.polled[n] = i;
            n += 1;
        }
        self.polled_len = n;
        return n;
    }

    /// When `c` is due to be closed: a frame begun and not finished, or a peer idle too long.
    fn deadlineOf(self: *const Server, c: *const Conn) u64 {
        if (c.frame_started_ns) |t| return t + self.io_timeout_ns;
        return c.last_active_ns + self.idle_timeout_ns;
    }

    /// When the next peer is due to be closed, or null when none is connected.
    pub fn deadline(self: *const Server) ?u64 {
        var d: ?u64 = null;
        for (&self.conns) |*c| {
            if (!c.live()) continue;
            const due = self.deadlineOf(c);
            d = if (d) |x| @min(x, due) else due;
        }
        return d;
    }

    /// Acts on what `poll` said of the entries `fillPoll` made, at awake time `now_ns`.
    pub fn onPoll(self: *Server, fds: []const socket.PollFd, now_ns: u64) void {
        for (fds[0..self.polled_len], self.polled[0..self.polled_len]) |pfd, owner| {
            if (pfd.revents == 0) continue;
            const i = owner orelse {
                if (pfd.revents & socket.poll_in != 0) self.acceptAll(now_ns);
                continue;
            };
            const c = &self.conns[i];
            if (!c.live()) continue;
            if (pfd.revents & socket.poll_out != 0) self.flushOut(c, now_ns);
            if (!c.live()) continue;
            if (pfd.revents & socket.poll_readable != 0) self.onReadable(c, now_ns);
        }
        self.polled_len = 0;
    }

    /// Closes every peer whose frame took too long, as a source that broke the protocol, and
    /// every peer idle too long. An idle peer's counts stay open: their silences are written, and
    /// a source still alive takes them up again.
    pub fn expire(self: *Server, now_ns: u64) void {
        for (&self.conns) |*c| {
            if (!c.live() or now_ns < self.deadlineOf(c)) continue;
            if (c.frame_started_ns != null) {
                self.stats.closed_bad += 1;
                self.closeConn(c, .died, now_ns);
            } else {
                self.stats.closed_idle += 1;
                self.closeConn(c, .refused, now_ns);
            }
        }
    }

    /// Sends each answer of `replies`, for `computer`, to the peer that sends frames for its
    /// source; an answer for a source no peer sends for is dropped: the source asks again.
    pub fn route(self: *Server, computer: u64, replies: []const counts.Reply, now_ns: u64) void {
        for (replies) |r| {
            for (&self.conns) |*c| {
                if (!c.live() or c.owns(computer, r.origin) == null) continue;
                var bytes: [reply_size]u8 = undefined;
                encodeReply(&bytes, computer, r);
                self.queue(c, &bytes, now_ns);
                self.stats.replies += 1;
                break;
            }
        }
    }

    fn acceptAll(self: *Server, now_ns: u64) void {
        var n: usize = 0;
        while (n < conns_max) : (n += 1) {
            const taken = socket.acceptNext(self.listen_fd) catch |err| switch (err) {
                // Tried again at the next turn: the socket stays readable.
                error.TooManyOpen, error.AcceptFailed => return,
            };
            const fd = taken orelse return;
            self.acceptOne(fd, now_ns);
        }
    }

    fn acceptOne(self: *Server, fd: Fd, now_ns: u64) void {
        // The peer is checked before anything is read from it.
        if (!self.target.allows_fn(self.target.ctx, fd)) {
            self.stats.refused_peers += 1;
            socket.close(fd);
            return;
        }
        const slot = for (&self.conns) |*c| {
            if (!c.live()) break c;
        } else {
            socket.close(fd);
            return;
        };
        socket.setNonBlocking(fd) catch |err| switch (err) {
            error.NonBlockingFailed => {
                socket.close(fd);
                return;
            },
        };
        const buf = self.gpa.alloc(u8, 4 + body_max + out_max) catch |err| switch (err) {
            error.OutOfMemory => {
                socket.close(fd);
                return;
            },
        };
        slot.* = .{ .fd = fd, .buf = buf, .in = buf[0 .. 4 + body_max], .out = buf[4 + body_max ..], .last_active_ns = now_ns };
    }

    const How = enum { died, refused };

    /// Closes `c`. A peer that `died` takes the counts it sent frames for with it, each ended
    /// with a gap of unknown size; one `refused` leaves them open, for its source to take up
    /// again.
    fn closeConn(self: *Server, c: *Conn, how: How, now_ns: u64) void {
        if (!c.live()) return;
        socket.close(c.fd);
        c.fd = -1;
        switch (how) {
            .died => {
                var replies_buf: [counts.replies_max]counts.Reply = undefined;
                for (c.opened[0..c.opened_len]) |o| {
                    const cs = self.target.counts_fn(self.target.ctx, o.computer) orelse continue;
                    const was_open = cs.openOf(o.origin) != null;
                    cs.died(o.origin) catch |err| switch (err) {
                        // The gap is not written now: the count stays open, and its source's
                        // next hello or silence settles it.
                        else => continue,
                    };
                    if (was_open) self.stats.died += 1;
                    var replies: counts.Replies = .initBuffer(&replies_buf);
                    cs.flush(&replies) catch |err| switch (err) {
                        else => continue,
                    };
                    self.route(o.computer, replies.items, now_ns);
                }
            },
            .refused => {},
        }
        std.crypto.secureZero(u8, c.buf);
        self.gpa.free(c.buf);
        c.* = .{};
    }

    fn queue(self: *Server, c: *Conn, bytes: []const u8, now_ns: u64) void {
        if (c.out_pos > 0) {
            std.mem.copyForwards(u8, c.out[0 .. c.out_len - c.out_pos], c.out[c.out_pos..c.out_len]);
            c.out_len -= c.out_pos;
            c.out_pos = 0;
        }
        if (out_max - c.out_len < bytes.len) {
            // A peer that does not read its answers.
            self.stats.closed_bad += 1;
            return self.closeConn(c, .died, now_ns);
        }
        @memcpy(c.out[c.out_len..][0..bytes.len], bytes);
        c.out_len += bytes.len;
        self.flushOut(c, now_ns);
    }

    fn flushOut(self: *Server, c: *Conn, now_ns: u64) void {
        while (c.out_pos < c.out_len) {
            const n = socket.sendSome(c.fd, c.out[c.out_pos..c.out_len]) catch |err| switch (err) {
                error.SendFailed => return self.closeConn(c, .died, now_ns),
            };
            if (n == 0) return;
            c.out_pos += n;
            c.last_active_ns = now_ns;
        }
    }

    fn onReadable(self: *Server, c: *Conn, now_ns: u64) void {
        // The counts written to by the frames of this turn: flushed, and answered, once.
        var touched: [opened_max]u64 = undefined;
        var touched_len: usize = 0;
        defer self.flushTouched(touched[0..touched_len], now_ns);
        var frames: usize = 0;
        while (frames < frames_per_turn and c.live()) {
            const need: usize = if (c.in_len < 4) 4 else 4 + @as(usize, std.mem.readInt(u32, c.in[0..4], .little));
            const got = socket.recvSome(c.fd, c.in[c.in_len..need]) catch |err| switch (err) {
                error.RecvFailed => return self.closeConn(c, .died, now_ns),
            };
            const n = got orelse return;
            if (n == 0) return self.closeConn(c, .died, now_ns);
            if (c.in_len == 0) c.frame_started_ns = now_ns;
            c.in_len += n;
            c.last_active_ns = now_ns;
            if (c.in_len == 4) {
                const len = std.mem.readInt(u32, c.in[0..4], .little);
                if (len < 8 + 2 + 1 or len > body_max) {
                    self.stats.closed_bad += 1;
                    return self.closeConn(c, .died, now_ns);
                }
                continue;
            }
            if (c.in_len < need) continue;
            const computer = self.frame(c, now_ns) orelse return;
            frames += 1;
            c.in_len = 0;
            c.frame_started_ns = null;
            for (touched[0..touched_len]) |t| {
                if (t == computer) break;
            } else if (touched_len < touched.len) {
                touched[touched_len] = computer;
                touched_len += 1;
            }
        }
    }

    /// Hands the frame in `c.in` to its computer's counts; the computer, or null when `c` was
    /// closed for it.
    fn frame(self: *Server, c: *Conn, now_ns: u64) ?u64 {
        const body = c.in[4..c.in_len];
        const computer = std.mem.readInt(u64, body[0..8], .little);
        const origin = originOf(body[8], body[9]) orelse {
            self.stats.closed_bad += 1;
            self.closeConn(c, .died, now_ns);
            return null;
        };
        const cs = self.target.counts_fn(self.target.ctx, computer) orelse {
            self.stats.closed_bad += 1;
            self.closeConn(c, .died, now_ns);
            return null;
        };
        if (!self.own(c, computer, origin)) {
            self.stats.closed_bad += 1;
            self.closeConn(c, .died, now_ns);
            return null;
        }
        self.stats.frames += 1;
        cs.frame(origin, body[10..], now_ns) catch |err| switch (err) {
            // Refused for now, or not written: nothing of it is answered, and the source sends
            // it again once it takes the count up again.
            else => {
                self.stats.closed_refused += 1;
                self.closeConn(c, .refused, now_ns);
                return null;
            },
        };
        return computer;
    }

    /// Makes `c` the peer of `computer`'s source `origin`: a reconnect takes it from the peer
    /// before it, which then no longer ends its counts when it goes. False when `c` sends for
    /// more sources than a helper has.
    fn own(self: *Server, c: *Conn, computer: u64, origin: counts.Origin) bool {
        if (c.owns(computer, origin) != null) return true;
        for (&self.conns) |*other| {
            if (other == c or !other.live()) continue;
            const i = other.owns(computer, origin) orelse continue;
            other.opened[i] = other.opened[other.opened_len - 1];
            other.opened_len -= 1;
        }
        if (c.opened_len == opened_max) return false;
        c.opened[c.opened_len] = .{ .computer = computer, .origin = origin };
        c.opened_len += 1;
        return true;
    }

    fn flushTouched(self: *Server, computers: []const u64, now_ns: u64) void {
        for (computers) |computer| self.flushCounts(computer, now_ns);
    }

    /// Makes what `computer`'s counts wrote durable, and answers it.
    pub fn flushCounts(self: *Server, computer: u64, now_ns: u64) void {
        const cs = self.target.counts_fn(self.target.ctx, computer) orelse return;
        var replies_buf: [counts.replies_max]counts.Reply = undefined;
        var replies: counts.Replies = .initBuffer(&replies_buf);
        cs.flush(&replies) catch |err| switch (err) {
            // Nothing is answered: the next flush answers what it then makes durable.
            else => return,
        };
        self.route(computer, replies.items, now_ns);
    }
};
