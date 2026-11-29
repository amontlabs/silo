//! The engine's loop (`engine-own-program`, `engine-inputs`): one thread that owns the state. It
//! takes calls from the socket, results and observations from drivers and ticks of the clock,
//! passes each through validation into the core, writes every input that changed the state to
//! the log and flushes it, and only then answers, streams the events and hands out the effects.
//! A read is answered from the state as of the last flushed input.
//!
//! Who may call (`who-can-call-the-engine`): a connection is checked against this user, from the
//! kernel, before a single byte of it is read; one that fails is closed. Where a call comes from
//! is the socket it came in on, never what it says. The root of the `loop` module.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const recorder = @import("recorder");
const receipts = @import("receipts");

pub const datadir = @import("datadir.zig");
pub const store_mod = @import("store.zig");
pub const secret_vault = @import("secret_vault.zig");
pub const recording = @import("recording.zig");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const socket = io.socket;
const json = io.json;

pub const conns_max = 64;

/// Decides whether a connection may call, from the kernel's word on its peer. It reads nothing
/// from the connection. By default the peer must be the user the engine runs as.
pub const PeerAuth = struct {
    /// The user a peer must be; the engine's own user when null.
    expected_uid: ?sys.Uid = null,
    /// For tests that change who may call while the engine runs: asked first, and the peer is
    /// refused when it says no. The check of the user above runs after it all the same.
    test_gate: ?*const std.atomic.Value(bool) = null,

    pub fn allows(self: PeerAuth, ops: *const sys.Sys, fd: sys.Fd) bool {
        if (self.test_gate) |gate| if (!gate.load(.acquire)) return false;
        return socket.peerIs(fd, self.expected_uid orelse ops.geteuid());
    }
};

pub const Options = struct {
    data: []const u8,
    driver: drivers.Driver,
    peer_auth: PeerAuth = .{},
    /// Where calls on this engine's socket come from. Only the host's socket exists in MVP: a
    /// socket of computers refuses every connection with `not_allowed`.
    origin: api.CallerOrigin = .host,
    clock_interval_ms: u32 = 10_000,
    save_every: u32 = 512,
    /// How long one frame may take to arrive, from its first byte.
    io_timeout_ms: u32 = 5_000,
    /// How long a connection that neither calls nor follows is kept.
    idle_timeout_ms: u32 = 10 * 60 * 1000,
    /// The most bytes waiting to be sent to one connection. A peer that lets more pile up is
    /// too slow: it is closed, and the others are never held up by it.
    out_queue_max: usize = 8 << 20,
    /// For tests: stop as a crash would, right after this many inputs were flushed, before the
    /// last one's answer leaves and before its record lines are written.
    crash_after_flushes: ?u64 = null,
    /// The machine the engine's files and clocks are on (`core-and-its-loop-simulated`): the
    /// real one, or a simulated one for a test. Sockets are always the real machine's.
    ops: *const sys.Sys = &sys.real,
};

pub const StartError = store_mod.OpenError || recorder.OpenError || error{ ListenFailed, OutOfMemory, OpenFailed, RecordAheadOfEngine };
pub const RunError = error{ WriteFailed, CountersExhausted, OutOfMemory, Crashed, WaitFailed, ClockFailed };

pub const Stats = struct {
    accepted: u64 = 0,
    refused_peers: u64 = 0,
    /// Bytes read from connections, all of them after their peer was checked.
    bytes_read: u64 = 0,
    closed_bad_frames: u64 = 0,
    closed_slow: u64 = 0,
    closed_idle: u64 = 0,
    inputs_flushed: u64 = 0,
    /// Results of effects the engine answers itself that the sink had no place for. It keeps
    /// one for every operation under way, so this stays 0.
    results_refused: u64 = 0,
    /// Connections that could not be taken: the process had no descriptor left, or `accept`
    /// failed. Each pauses taking connections for `accept_pause_ms`.
    accepts_failed: u64 = 0,
    /// Turns of the loop, each one wait: a loop that does not wait turns without end.
    turns: u64 = 0,
};

const Follow = struct { history: api.HistoryId, after: u64 };

const Conn = struct {
    fd: sys.Fd = -1,
    ready: bool = false,
    follow: ?Follow = null,
    /// The frame being read: its bytes so far, and how many it has in all once its header is in.
    in: ?*socket.FrameBuf = null,
    in_len: usize = 0,
    need: usize = api.header_size,
    /// When the frame being read began to arrive, or null between frames.
    frame_started_ns: ?u64 = null,
    last_active_ns: u64 = 0,
    /// Bytes waiting to be sent, from `out_pos`.
    out: std.ArrayList(u8) = .empty,
    out_pos: usize = 0,

    fn live(c: *const Conn) bool {
        return c.fd >= 0;
    }

    fn pending(c: *const Conn) usize {
        return c.out.items.len - c.out_pos;
    }
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    /// The machine the engine's files and clocks are on: `opts.ops`.
    ops: *const sys.Sys,
    dir: datadir.DataDir,
    store: store_mod.Store,
    vault: secret_vault.Vault,
    recording: recording.Recording,
    sink: drivers.Sink = .{},
    wake: sys.Wake,
    listen_fd: sys.Fd,
    conns: [conns_max]Conn = @splat(.{}),
    stop_requested: std.atomic.Value(bool) = .init(false),
    stats: Stats = .{},
    /// Awake time is counted from the state's last clock, across restarts and reboots.
    awake_base: u64,
    awake_at_start: u64,
    next_clock_ns: u64,
    /// While set, the listening socket is not waited on, until this awake time: a connection
    /// that could not be taken stays waiting, and would wake the loop again at once.
    accept_paused_until: ?u64 = null,
    // Buffers, made once at start.
    out_buf: *socket.FrameBuf,
    body_buf: *[api.body_size_max]u8,
    request: *api.Request,
    read_request: *api.Read,
    reply: *api.ReplyBody,
    /// The key of `api.secretValueDigest`, kept in `engine/seal.key` so that a `secrets.add`
    /// sent again after a restart is the same call.
    seal_key: [32]u8,
    outputs: *core.Outputs,
    batch: *core.events.Batch,
    chunk: *api.StateChunk,
    projection: *core.projection.Projection,

    /// Opens the data directory, loads and replays the state, and listens on the socket.
    pub fn start(gpa: std.mem.Allocator, opts: Options) StartError!*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.opts = opts;
        self.ops = opts.ops;
        self.dir = try datadir.openWithSys(opts.ops, opts.data);
        errdefer self.dir.release();
        self.seal_key = try datadir.loadSealKey(&self.dir);
        errdefer std.crypto.secureZero(u8, &self.seal_key);
        self.store = try store_mod.Store.open(gpa, &self.dir, opts.save_every);
        errdefer self.store.deinit();
        self.vault = try secret_vault.Vault.init(gpa);
        errdefer self.vault.deinit();
        self.recording = try recording.Recording.open(gpa, &self.dir, &self.vault, @backingInt(self.store.state.history));
        errdefer self.recording.close();
        self.recording.catchUp(self.store.state, self.store.last_wall_ns) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
            error.ReadFailed => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.RecordAheadOfEngine => return error.RecordAheadOfEngine,
        };
        self.wake = try sys.Wake.init();
        errdefer self.wake.deinit();
        self.sink = .{};
        self.sink.wake = &self.wake;
        opts.driver.attach(&self.sink);
        errdefer opts.driver.attach(null);
        self.conns = @splat(.{});
        self.stop_requested = .init(false);
        self.stats = .{};
        self.awake_base = self.store.state.awake_ns;
        self.awake_at_start = try self.ops.awakeNs();
        self.next_clock_ns = 0;
        self.accept_paused_until = null;

        self.out_buf = try gpa.create(socket.FrameBuf);
        errdefer gpa.destroy(self.out_buf);
        self.body_buf = try gpa.create([api.body_size_max]u8);
        errdefer gpa.destroy(self.body_buf);
        self.request = try gpa.create(api.Request);
        errdefer gpa.destroy(self.request);
        self.read_request = try gpa.create(api.Read);
        errdefer gpa.destroy(self.read_request);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        self.outputs = try gpa.create(core.Outputs);
        errdefer gpa.destroy(self.outputs);
        self.batch = try gpa.create(core.events.Batch);
        errdefer gpa.destroy(self.batch);
        self.chunk = try gpa.create(api.StateChunk);
        errdefer gpa.destroy(self.chunk);
        self.projection = try gpa.create(core.projection.Projection);
        errdefer gpa.destroy(self.projection);

        var sock_buf: sys.PathBuf = undefined;
        const sock = self.dir.socketPath(&sock_buf) catch |err| switch (err) {
            error.NameTooLong => return error.SocketPathTooLong,
        };
        self.listen_fd = socket.listen(sock) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.ListenFailed => return error.ListenFailed,
        };
        socket.setNonBlocking(self.listen_fd);
        return self;
    }

    /// Stops the engine: a clean stop saves the state; a crash, for tests, leaves the log to
    /// replay. Either way every secret value is wiped.
    pub fn deinit(self: *Engine, how: enum { clean, crash }) void {
        self.opts.driver.attach(null);
        for (&self.conns) |*c| self.closeConn(c);
        var sock_buf: sys.PathBuf = undefined;
        const sock = self.dir.socketPath(&sock_buf) catch |err| switch (err) {
            error.NameTooLong => @as(?[:0]const u8, null),
        };
        // A socket file left behind is removed by the next start; failing here loses nothing.
        if (sock) |p| socket.removeSocketFile(p) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        socket.close(self.listen_fd);
        switch (how) {
            // The log replays what a failed save leaves out.
            .clean => self.store.saveNow() catch |err| switch (err) {
                error.WriteFailed => {},
            },
            .crash => {},
        }
        std.crypto.secureZero(u8, self.out_buf);
        std.crypto.secureZero(u8, self.body_buf);
        std.crypto.secureZero(u8, std.mem.asBytes(self.request));
        std.crypto.secureZero(u8, std.mem.asBytes(self.read_request));
        std.crypto.secureZero(u8, std.mem.asBytes(self.reply));
        std.crypto.secureZero(u8, &self.seal_key);
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self.chunk);
        self.gpa.destroy(self.batch);
        self.gpa.destroy(self.outputs);
        self.gpa.destroy(self.reply);
        self.gpa.destroy(self.read_request);
        self.gpa.destroy(self.request);
        self.gpa.destroy(self.body_buf);
        self.gpa.destroy(self.out_buf);
        self.wake.deinit();
        self.recording.close();
        self.vault.deinit();
        self.store.deinit();
        self.dir.release();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Asks the loop to stop. Any thread may call it.
    pub fn requestStop(self: *Engine) void {
        self.stop_requested.store(true, .release);
        self.wake.signal();
    }

    pub fn state(self: *const Engine) *const core.State {
        return self.store.state;
    }

    /// The awake time the core counts in, at the machine's awake time `now`: from the state's
    /// last clock, across restarts and reboots.
    fn awakeOf(self: *const Engine, now: u64) u64 {
        return self.awake_base +| (now -| self.awake_at_start);
    }

    fn ms(n: u32) u64 {
        return @as(u64, n) * std.time.ns_per_ms;
    }

    /// Runs until `requestStop`, or until a write or the wait fails. Every socket is
    /// non-blocking: the loop waits only in `poll`, so no peer can hold up the others, the clock
    /// or the drivers.
    pub fn run(self: *Engine) RunError!void {
        // Effects still under way when the engine stopped are handed out again.
        for (self.store.state.operations.constSlice()) |*op| self.issue(&op.effectRow());
        self.next_clock_ns = (try self.ops.awakeNs()) + ms(self.opts.clock_interval_ms);
        var fds: [conns_max + 2]socket.PollFd = undefined;
        var owners: [conns_max + 2]?usize = undefined;
        while (!self.stop_requested.load(.acquire)) {
            self.stats.turns += 1;
            while (self.sink.take()) |pending| try self.fromDriver(pending);
            try self.tickClock();
            const now = try self.ops.awakeNs();
            self.expireConns(now);
            if (self.accept_paused_until) |until| {
                if (now >= until) self.accept_paused_until = null;
            }

            fds[0] = .{ .fd = self.wake.read_fd, .events = socket.poll_in, .revents = 0 };
            // While taking connections is paused, the listening socket is waited on for
            // nothing: its slot stays, so the connections keep theirs.
            fds[1] = .{ .fd = self.listen_fd, .events = if (self.accept_paused_until == null) socket.poll_in else 0, .revents = 0 };
            owners[0] = null;
            owners[1] = null;
            var n: usize = 2;
            var wait_ns = self.next_clock_ns -| now;
            if (self.accept_paused_until) |until| wait_ns = @min(wait_ns, until -| now);
            for (&self.conns, 0..) |*c, i| {
                if (!c.live()) continue;
                const events: i16 = if (c.pending() > 0) socket.poll_in | socket.poll_out else socket.poll_in;
                fds[n] = .{ .fd = c.fd, .events = events, .revents = 0 };
                owners[n] = i;
                n += 1;
                wait_ns = @min(wait_ns, self.deadlineOf(c) -| now);
            }
            const timeout: i32 = @intCast(@min(wait_ns / std.time.ns_per_ms + 1, 60_000));
            // A wait that fails would fail again at once, for ever: the loop stops with its name
            // instead of turning without waiting. One a signal cut short finds nothing ready.
            _ = socket.pollMany(fds[0..n], timeout) catch |err| switch (err) {
                error.PollFailed => return error.WaitFailed,
            };
            if (fds[0].revents != 0) self.wake.drain();
            if (fds[1].revents & socket.poll_in != 0) try self.acceptAll();
            for (fds[2..n], owners[2..n]) |pfd, owner| {
                if (pfd.revents == 0) continue;
                const c = &self.conns[owner.?];
                if (!c.live()) continue;
                if (pfd.revents & socket.poll_out != 0) self.flushOut(c);
                if (!c.live()) continue;
                if (pfd.revents & socket.poll_readable != 0) try self.onReadable(c);
            }
        }
    }

    /// When `c` is due to be closed for taking too long: a frame begun and not finished, or a
    /// connection that neither calls nor follows.
    fn deadlineOf(self: *const Engine, c: *const Conn) u64 {
        if (c.frame_started_ns) |t| return t + ms(self.opts.io_timeout_ms);
        if (c.follow != null) return std.math.maxInt(u64);
        return c.last_active_ns + ms(self.opts.idle_timeout_ms);
    }

    fn expireConns(self: *Engine, now: u64) void {
        for (&self.conns) |*c| {
            if (!c.live() or now < self.deadlineOf(c)) continue;
            if (c.frame_started_ns != null) self.stats.closed_bad_frames += 1 else self.stats.closed_idle += 1;
            self.closeConn(c);
        }
    }

    /// The most connections taken, and frames read from one connection, in one turn of the
    /// loop: no peer, however busy, keeps the others, the clock or the drivers waiting.
    const per_tick_max = 16;

    /// How long taking connections waits after one could not be taken.
    const accept_pause_ms = 100;

    fn acceptAll(self: *Engine) RunError!void {
        var n: usize = 0;
        while (n < per_tick_max) : (n += 1) {
            const taken = socket.acceptNext(self.listen_fd) catch |err| switch (err) {
                // The connection stays waiting, and the socket readable: taking connections
                // pauses, so the loop waits rather than turn without end. A connection closed
                // meanwhile frees a descriptor and ends the pause.
                error.TooManyOpen, error.AcceptFailed => {
                    self.stats.accepts_failed += 1;
                    self.accept_paused_until = (try self.ops.awakeNs()) + ms(accept_pause_ms);
                    return;
                },
            };
            const fd = taken orelse return;
            try self.acceptOne(fd);
        }
    }

    fn acceptOne(self: *Engine, fd: sys.Fd) RunError!void {
        // The peer is checked before anything is read from it.
        if (!self.opts.peer_auth.allows(self.ops, fd)) {
            self.stats.refused_peers += 1;
            socket.close(fd);
            return;
        }
        socket.setNonBlocking(fd);
        switch (self.opts.origin) {
            .host => {},
            // In MVP nothing inside a computer may call: not a hello, a read, a follow, a
            // register or a request. The connection is told so and closed, unread.
            .computer => {
                const body: api.ErrorMsg = .{ .code = .not_allowed };
                const bytes = socket.encodeMessage(self.out_buf, .error_msg, 0, 0, &body);
                _ = socket.sendSome(fd, bytes) catch |err| switch (err) {
                    error.SendFailed => 0,
                };
                socket.close(fd);
                return;
            },
        }
        const now = try self.ops.awakeNs();
        const slot = self.freeSlot() orelse {
            socket.close(fd);
            return;
        };
        const in = self.gpa.create(socket.FrameBuf) catch |err| switch (err) {
            // No memory for its frames: the connection is closed, and its caller tries again.
            error.OutOfMemory => {
                socket.close(fd);
                return;
            },
        };
        slot.* = .{ .fd = fd, .in = in, .last_active_ns = now };
        self.stats.accepted += 1;
    }

    /// A free connection, or the one idle longest that neither follows nor is mid-frame, closed
    /// to make room: idle connections never keep a caller out.
    fn freeSlot(self: *Engine) ?*Conn {
        var idlest: ?*Conn = null;
        for (&self.conns) |*c| {
            if (!c.live()) return c;
            if (c.follow != null or c.frame_started_ns != null) continue;
            if (idlest == null or c.last_active_ns < idlest.?.last_active_ns) idlest = c;
        }
        const c = idlest orelse return null;
        self.stats.closed_idle += 1;
        self.closeConn(c);
        return c;
    }

    fn closeConn(self: *Engine, c: *Conn) void {
        if (c.fd >= 0) {
            socket.close(c.fd);
            // A descriptor is free again: a connection waiting to be taken may be.
            self.accept_paused_until = null;
        }
        if (c.in) |b| {
            std.crypto.secureZero(u8, b);
            self.gpa.destroy(b);
        }
        std.crypto.secureZero(u8, c.out.items);
        c.out.deinit(self.gpa);
        c.* = .{};
    }

    /// Queues the bytes of one message for `c` and sends what the socket takes now. A peer that
    /// lets too much pile up is closed.
    fn queue(self: *Engine, c: *Conn, bytes: []const u8) void {
        if (!c.live()) return;
        if (c.pending() + bytes.len > self.opts.out_queue_max) {
            self.stats.closed_slow += 1;
            return self.closeConn(c);
        }
        c.out.appendSlice(self.gpa, bytes) catch {
            self.stats.closed_slow += 1;
            return self.closeConn(c);
        };
        self.flushOut(c);
    }

    fn flushOut(self: *Engine, c: *Conn) void {
        while (c.pending() > 0) {
            const sent = socket.sendSome(c.fd, c.out.items[c.out_pos..]) catch |err| switch (err) {
                error.SendFailed => return self.closeConn(c),
            };
            if (sent == 0) break;
            c.out_pos += sent;
        }
        if (c.pending() == 0) {
            c.out.clearRetainingCapacity();
            c.out_pos = 0;
        } else if (c.out_pos >= 4096 or c.out_pos * 2 >= c.out.items.len) {
            // What was sent is dropped from the front, so a follower that always has bytes
            // waiting holds only those, never everything it was ever sent.
            const rest = c.out.items.len - c.out_pos;
            std.mem.copyForwards(u8, c.out.items[0..rest], c.out.items[c.out_pos..]);
            std.crypto.secureZero(u8, c.out.items[rest..]);
            c.out.shrinkRetainingCapacity(rest);
            c.out_pos = 0;
        }
    }

    fn send(self: *Engine, c: *Conn, comptime kind: api.Kind, session: u64, number: u64, value: *const api.Body(kind)) void {
        self.queue(c, socket.encodeMessage(self.out_buf, kind, session, number, value));
    }

    /// Tells the peer why it is being closed, and closes it.
    fn closeWith(self: *Engine, c: *Conn, code: api.ErrorCode) void {
        const body: api.ErrorMsg = .{ .code = code };
        self.send(c, .error_msg, 0, 0, &body);
        if (c.live()) self.flushOut(c);
        self.closeConn(c);
    }

    /// Reads what `c` sent, without waiting, and acts on each whole frame, up to `per_tick_max`
    /// frames; the rest waits for the next turn of the loop, still in the socket.
    fn onReadable(self: *Engine, c: *Conn) RunError!void {
        var frames: usize = 0;
        while (c.live() and frames < per_tick_max) {
            const buf = c.in.?;
            const got = socket.recvSome(c.fd, buf[c.in_len..c.need]) catch |err| switch (err) {
                error.RecvFailed => {
                    self.wipeFrame(c);
                    return self.closeConn(c);
                },
            };
            const n = got orelse return;
            if (n == 0) {
                // The peer closed: between frames that is a goodbye, mid-frame a frame cut short.
                if (c.in_len > 0) self.stats.closed_bad_frames += 1;
                self.wipeFrame(c);
                return self.closeConn(c);
            }
            self.stats.bytes_read += n;
            const now = try self.ops.awakeNs();
            if (c.in_len == 0) c.frame_started_ns = now;
            c.in_len += n;
            c.last_active_ns = now;
            if (c.in_len < c.need) continue;
            if (c.need == api.header_size) {
                const header = api.decodeHeader(buf[0..api.header_size]) catch |err| {
                    self.stats.closed_bad_frames += 1;
                    self.wipeFrame(c);
                    return switch (api.headerVerdict(err)) {
                        .close => self.closeConn(c),
                        .refuse => |code| self.closeWith(c, code),
                    };
                };
                c.need = api.header_size + header.body_size;
                if (c.in_len < c.need) continue;
            }
            try self.onFrame(c);
            frames += 1;
        }
    }

    fn wipeFrame(self: *Engine, c: *Conn) void {
        _ = self;
        if (c.in) |b| std.crypto.secureZero(u8, b[0..c.in_len]);
        c.in_len = 0;
        c.need = api.header_size;
        c.frame_started_ns = null;
    }

    /// Acts on the whole frame in `c.in`, then wipes it: a frame can hold a secret's value.
    fn onFrame(self: *Engine, c: *Conn) RunError!void {
        defer if (c.live()) self.wipeFrame(c);
        const buf = c.in.?;
        const header = api.decodeHeader(buf[0..api.header_size]) catch |err| switch (api.headerVerdict(err)) {
            .close => return self.closeConn(c),
            .refuse => |code| return self.closeWith(c, code),
        };
        const msg: socket.Message = .{ .header = header, .body = buf[api.header_size..c.need] };
        api.checkFrame(header, msg.body) catch |err| {
            self.stats.closed_bad_frames += 1;
            std.crypto.secureZero(u8, buf[0..c.in_len]);
            return switch (api.frameVerdict(err)) {
                .close => self.closeConn(c),
                .refuse => |code| self.closeWith(c, code),
            };
        };
        if (!c.ready) return self.hello(c, &msg);
        switch (msg.header.kind) {
            .register, .request => try self.call(c, &msg),
            .read => try self.read(c, &msg),
            .follow => self.startFollow(c, &msg),
            .hello, .welcome, .registered, .reply, .state, .events, .resync, .error_msg => self.closeWith(c, .invalid_input),
        }
    }

    fn hello(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        var h: api.Hello = undefined;
        switch (msg.header.kind) {
            .hello => {},
            .welcome, .register, .registered, .request, .reply, .read, .state, .follow, .events, .resync, .error_msg => return self.closeWith(c, .invalid_input),
        }
        socket.decodeBody(.hello, msg, &h) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.closeWith(c, .invalid_input),
        };
        if (std.mem.indexOfScalar(u16, h.versions.constSlice(), api.version) == null) return self.closeWith(c, .version_unsupported);
        const w: api.Welcome = .{ .version = api.version, .history = self.store.state.history, .last_event = self.store.state.lastEvent() };
        self.send(c, .welcome, 0, 0, &w);
        c.ready = true;
    }

    // -----------------------------------------------------------------------------------------
    // Inputs
    // -----------------------------------------------------------------------------------------

    /// A register or a mutating request.
    fn call(self: *Engine, c: *Conn, msg: *const socket.Message) RunError!void {
        var frame: input.Frame = .{ .origin = self.opts.origin, .header = msg.header, .sealed = "" };
        // A secret's value is taken out of `secrets.add` before the core sees the call. It
        // points into the frame's body, which `onFrame` wipes after the message.
        var secret_value: ?[]const u8 = null;
        const is_request = switch (msg.header.kind) {
            .request => true,
            .register => false,
            .hello, .welcome, .registered, .reply, .read, .state, .follow, .events, .resync, .error_msg => false,
        };
        defer std.crypto.secureZero(u8, self.body_buf);
        defer std.crypto.secureZero(u8, std.mem.asBytes(self.request));
        if (is_request) {
            const sealed = api.seal(&self.seal_key, msg.header, msg.body, self.body_buf, self.request) catch |err| switch (err) {
                error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return self.callRefused(c, msg, .invalid_input),
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.callRefused(c, msg, .invalid_input),
                error.NoSpace => return self.callRefused(c, msg, .invalid_input),
            };
            frame.sealed = sealed.body;
            secret_value = sealed.secret_value;
            if (try self.guardSecrets(sealed)) |code| return self.callRefused(c, msg, code);
        }
        const raw: input.Raw = .{ .frame = frame };
        const in = input.validate(&raw) catch |err| return self.callRefused(c, msg, input.refusal(err));
        // Only refuse fresh checkpoint labels against active vault secrets: a cached session
        // replay returns its previously committed acceptance instead of breaking idempotency.
        if (is_request and self.isFreshRequest(&in) and self.labelHoldsSecret(frame.sealed)) {
            return self.callRefused(c, msg, .invalid_input);
        }
        try self.applyInput(&in, secret_value);
        const core_answer = self.outputs.answer orelse return;
        switch (core_answer) {
            .registered => |id| {
                const body: api.Registered = .{ .session = id };
                self.send(c, .registered, @backingInt(id), 0, &body);
            },
            .reply => |reply| {
                // A repeat of a `secrets.add` answered with its first reply, after a restart
                // emptied the vault: its digest, made with the same key, shows it carries the
                // same value, which goes back in the vault while the secret still exists. A
                // secret deleted since stays deleted.
                if (secret_value) |v| switch (reply) {
                    .accepted => |acc| switch (acc) {
                        .secret => |added| if (indexOf(&self.store.state.secrets, added.secret) != null and !self.vault.has(added.secret)) {
                            // A value the vault cannot keep is one the engine could not take
                            // out of what it writes: it stops rather than carry on without it.
                            self.vault.put(added.secret, v) catch |err| switch (err) {
                                error.Full, error.TooLong => return error.WriteFailed,
                            };
                        },
                        .unchanged, .op, .computer, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port => {},
                    },
                    .refused => {},
                };
                self.reply.* = .{ .call = reply };
                self.sendReply(c, msg);
            },
        }
        try self.publish();
    }

    /// Refuses a `secrets.add` whose name or hosts hold its own value, before anything of it is
    /// written: they enter the state and the log as they are. A client checks the same before it
    /// sends, so a refusal here is for a client that did not.
    fn guardSecrets(self: *Engine, sealed: api.Sealed) error{OutOfMemory}!?api.ErrorCode {
        _ = self;
        const value = sealed.secret_value orelse return null;
        if (value.len == 0) return .invalid_input;
        var req: api.SealedRequest = undefined;
        api.decodeAll(api.SealedRequest, sealed.body, &req) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .invalid_input,
        };
        switch (req.call) {
            .secrets => |s| switch (s) {
                .add => |*a| {
                    if (secret_vault.Vault.holdsValue(value, a.name.slice())) return .invalid_input;
                    for (a.allowed_hosts.constSlice()) |*h| {
                        if (secret_vault.Vault.holdsValue(value, h.slice())) return .invalid_input;
                    }
                },
                .attach, .detach, .delete => {},
            },
            .computers, .network, .checkpoints, .links, .ports => {},
        }
        return null;
    }

    /// Whether a `checkpoints.create` names a secret's value in its label. A label is text a
    /// caller chose that enters the state, the log and the events as it is, so such a call is
    /// refused before the core sees it, never changed: the same call is then refused the same
    /// way whatever the vault holds.
    fn isFreshRequest(self: *const Engine, in: *const input.Input) bool {
        const r = switch (in.body) {
            .request => |*req| req,
            .register, .driver, .clock, .observation => return false,
        };
        const idx = indexOf(&self.store.state.sessions, r.session) orelse return false;
        const last = self.store.state.sessions.items[idx].last orelse return r.number == 1;
        const next = std.math.add(u64, last.number, 1) catch |err| switch (err) {
            error.Overflow => return false,
        };
        return r.number == next;
    }

    fn labelHoldsSecret(self: *Engine, sealed: []const u8) bool {
        var req: api.SealedRequest = undefined;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&req));
        api.decodeAll(api.SealedRequest, sealed, &req) catch |err| switch (err) {
            // Validation refuses it by name.
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return false,
        };
        const label = switch (req.call) {
            .checkpoints => |*cp| switch (cp.*) {
                .create => |*cr| if (cr.label) |*l| l else return false,
                .restore, .fork => return false,
            },
            .computers, .network, .secrets, .links, .ports => return false,
        };
        const text = label.checkedSlice() orelse return false;
        return self.vault.appearsIn(text);
    }

    /// Refuses a request before the core sees it. The reply carries the number 0, not the
    /// request's: the core did not take the number, and the caller sends its next call with it.
    fn callRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        self.reply.* = .{ .call = .{ .refused = code } };
        self.send(c, .reply, msg.header.session, 0, self.reply);
    }

    /// Applies one validated input and, when it changed the state, makes it durable: its slot,
    /// then its record lines, both flushed. Nothing it produced has left the engine yet.
    /// `secret_value` is the value of a `secrets.add`: it goes into the vault before the input's
    /// record lines are written, so they are written with it known.
    fn applyInput(self: *Engine, in: *const input.Input, secret_value: ?[]const u8) RunError!void {
        core.apply(self.store.state, in, self.outputs) catch |err| switch (err) {
            error.CountersExhausted => return error.CountersExhausted,
        };
        // The core asks for the clock when a pending link is due to expire.
        if (self.outputs.deadline_awake_ns) |due| {
            const local = self.awake_at_start +| (due -| self.awake_base);
            if (local < self.next_clock_ns) self.next_clock_ns = local;
        }
        if (!self.outputs.changed) return;
        const wall_ns = try self.store.append(&in.body);
        self.stats.inputs_flushed += 1;
        if (self.opts.crash_after_flushes) |n| {
            if (self.stats.inputs_flushed >= n) return error.Crashed;
        }
        // The vault follows the secrets this input added and deleted. A value is kept only for
        // a secret this input added: a repeated `secrets.add` whose secret was deleted since
        // never brings its value back.
        const range = self.outputs.events orelse return;
        var seq = range.first;
        while (seq <= range.last) : (seq += 1) {
            const r = self.store.state.ring.get(seq) orelse continue;
            switch (r.event) {
                .secret_added => |e| if (secret_value) |v| {
                    // The vault holds as many values as the state holds secrets, and only
                    // theirs, so there is always room. Were there none, the value could not be
                    // taken out of what the engine writes: the engine stops rather than carry
                    // on without it.
                    self.vault.put(e.secret, v) catch |err| switch (err) {
                        error.Full, error.TooLong => return error.WriteFailed,
                    };
                },
                .secret_deleted => |e| self.vault.remove(e.secret),
                .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state => {},
                .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked => {},
                .secret_host, .secret_attached, .secret_detached, .link_requested => {},
                .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
            }
        }
        self.recording.record(self.store.state, range, wall_ns) catch |err| switch (err) {
            error.WriteFailed, error.Damaged, error.VersionUnsupported, error.ReadFailed, error.NameTooLong => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// Once an input is durable and its caller answered: the events to every follower, the
    /// effects to the driver, and a save when one is due.
    fn publish(self: *Engine) RunError!void {
        for (&self.conns) |*c| {
            if (c.live() and c.follow != null) self.pushEvents(c);
        }
        for (self.outputs.effects.constSlice()) |*row| {
            self.recording.noteEffect(row) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.WriteFailed => return error.WriteFailed,
            };
            self.issue(row);
        }
        try self.store.saveIfDue();
    }

    fn issue(self: *Engine, row: *const core.EffectRow) void {
        switch (row.effect) {
            // A secret whose value the engine does not hold, as after a restart before it is
            // added again, cannot be handed to a computer: attaching it fails by name.
            .attach_secret => |e| if (!self.vault.has(e.secret)) {
                self.sink.complete(row, .{ .failed = .failed }) catch |err| switch (err) {
                    // The sink keeps a place for the result of every operation under way, and
                    // this effect is answered here only: its place is free.
                    error.Full => self.stats.results_refused += 1,
                };
                return;
            },
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .detach_secret, .delete_secret => {},
            .create_checkpoint, .restore_checkpoint, .fork_computer, .open_link, .open_link_and_callback, .open_port, .close_port => {},
        }
        self.opts.driver.issue(row, &self.sink);
    }

    fn fromDriver(self: *Engine, pending: drivers.Sink.Pending) RunError!void {
        var raw: input.Raw = switch (pending) {
            .driver => |d| .{ .driver = d },
            .observation => |o| .{ .observation = o },
        };
        // A URL a program inside asked to open is text it chose: a secret's value in it is
        // replaced by the secret's placeholder before it enters the state, the log or an event.
        switch (raw) {
            .observation => |*o| switch (o.*) {
                .link_requested => |*l| if (l.url.checkedSlice()) |text| if (self.vault.appearsIn(text)) {
                    // Without memory to take the value out, the observation is dropped: the URL
                    // never enters as it is.
                    const redacted = self.vault.redact(self.gpa, text) catch |err| switch (err) {
                        error.OutOfMemory => return,
                    };
                    defer {
                        std.crypto.secureZero(u8, redacted);
                        self.gpa.free(redacted);
                    }
                    l.url = api.Url.init(redacted[0..@min(redacted.len, api.Url.capacity)]) catch |err| switch (err) {
                        error.TooLong => return,
                    };
                },
                .port_finished => {},
            },
            .frame, .driver, .clock => {},
        }
        // A driver's word that fails validation is dropped: nothing it said reaches the core.
        const in = input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return,
        };
        try self.applyInput(&in, null);
        try self.publish();
    }

    fn tickClock(self: *Engine) RunError!void {
        const now = try self.ops.awakeNs();
        if (now < self.next_clock_ns) return;
        self.next_clock_ns = now + ms(self.opts.clock_interval_ms);
        const raw: input.Raw = .{ .clock = .{ .awake_ns = self.awakeOf(now) } };
        const in = input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return,
        };
        try self.applyInput(&in, null);
        try self.publish();
    }

    // -----------------------------------------------------------------------------------------
    // Following
    // -----------------------------------------------------------------------------------------

    fn startFollow(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        var f: api.Follow = undefined;
        socket.decodeBody(.follow, msg, &f) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.closeWith(c, .invalid_input),
        };
        c.follow = .{ .history = f.history, .after = @backingInt(f.after) };
        self.pushEvents(c);
    }

    /// Sends a follower every flushed event after its number, or `resync`.
    fn pushEvents(self: *Engine, c: *Conn) void {
        const st = self.store.state;
        while (c.follow) |*f| {
            switch (core.events.read(.none, &st.ring, st.history, f.history, @fromBackingInt(f.after), self.batch)) {
                .resync => {
                    const body: api.Resync = .{ .history = st.history, .last_event = st.lastEvent() };
                    // The follower stops here: it reads the whole state, then follows again.
                    c.follow = null;
                    self.send(c, .resync, 0, 0, &body);
                    return;
                },
                .events => {
                    const records = self.batch.constSlice();
                    if (records.len == 0) return;
                    var at: usize = 0;
                    while (at < records.len) {
                        const n = @min(records.len - at, api.events_per_message_max);
                        var msg: api.Events = .{ .history = st.history, .records = .{} };
                        for (records[at..][0..n]) |r| msg.records.append(r) catch |err| switch (err) {
                            // `n` is at most the message's capacity.
                            error.Full => break,
                        };
                        self.send(c, .events, 0, 0, &msg);
                        if (!c.live()) return;
                        at += n;
                    }
                    f.after = @backingInt(records[records.len - 1].seq);
                },
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    /// How a read is answered: one `reply` holding `self.reply`, the whole state in `state`
    /// messages, or an export's text in several replies.
    const Answered = union(enum) {
        reply,
        snapshot,
        text_chunks: []u8,
    };

    fn read(self: *Engine, c: *Conn, msg: *const socket.Message) RunError!void {
        defer std.crypto.secureZero(u8, std.mem.asBytes(self.read_request));
        // A mutating call sent as a read does not decode as one: it is refused, by name.
        api.decodeAll(api.Read, msg.body, self.read_request) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.readRefused(c, msg, .invalid_input),
        };
        // A read of another history would page through rows that are not this history's.
        if (self.read_request.history != self.store.state.history) return self.readRefused(c, msg, .session_evicted);
        const call_value = &self.read_request.call;
        const how = self.answer(call_value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        switch (how) {
            .reply => self.sendReply(c, msg),
            .snapshot => {
                self.projection.fill(self.store.state);
                const bytes = try self.encodedAlloc(core.projection.Projection, self.projection);
                defer self.gpa.free(bytes);
                self.sendStateChunks(c, msg, bytes);
            },
            .text_chunks => |text| {
                defer self.gpa.free(text);
                self.sendExportChunks(c, msg, text);
            },
        }
    }

    fn sendReply(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        self.send(c, .reply, msg.header.session, msg.header.number, self.reply);
    }

    fn readRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        self.reply.* = .{ .read = .{ .refused = code } };
        self.sendReply(c, msg);
    }

    fn refuse(self: *Engine, code: api.ErrorCode) Answered {
        self.reply.* = .{ .read = .{ .refused = code } };
        return .reply;
    }

    fn encodedAlloc(self: *Engine, comptime T: type, value: *const T) error{OutOfMemory}![]u8 {
        const buf = try self.gpa.alloc(u8, comptime api.maxEncodedSize(T));
        defer self.gpa.free(buf);
        const bytes = api.encodeToBuffer(T, value, buf) catch |err| switch (err) {
            // The buffer holds the largest encoding of `T`.
            error.NoSpace => return error.OutOfMemory,
        };
        return self.gpa.dupe(u8, bytes);
    }

    fn sendStateChunks(self: *Engine, c: *Conn, msg: *const socket.Message, bytes: []const u8) void {
        const size = chunk_size;
        const count = @max(1, (bytes.len + size - 1) / size);
        if (count > std.math.maxInt(u16)) return self.readRefused(c, msg, .source_full);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const part = bytes[i * size .. @min(bytes.len, (i + 1) * size)];
            self.chunk.history = self.store.state.history;
            self.chunk.event_seq = self.store.state.lastEvent();
            self.chunk.index = @intCast(i);
            self.chunk.count = @intCast(count);
            self.chunk.bytes = api.ChunkBytes.init(part) catch |err| switch (err) {
                // A part is at most one chunk.
                error.TooLong => return self.closeConn(c),
            };
            self.send(c, .state, msg.header.session, msg.header.number, self.chunk);
            if (!c.live()) return;
        }
    }

    fn sendExportChunks(self: *Engine, c: *Conn, msg: *const socket.Message, text: []const u8) void {
        const size = chunk_size;
        const count = @max(1, (text.len + size - 1) / size);
        if (count > std.math.maxInt(u16)) return self.readRefused(c, msg, .source_full);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const part = text[i * size .. @min(text.len, (i + 1) * size)];
            self.reply.* = .{ .read = .{ .receipts_export = .{ .text = .{
                .index = @intCast(i),
                .count = @intCast(count),
                .bytes = api.ChunkBytes.init(part) catch |err| switch (err) {
                    error.TooLong => return self.closeConn(c),
                },
            } } } };
            self.sendReply(c, msg);
            if (!c.live()) return;
        }
    }

    fn answer(self: *Engine, call_value: *const api.ReadCall) error{OutOfMemory}!Answered {
        const st = self.store.state;
        switch (call_value.*) {
            .engine => |e| switch (e) {
                .status => {
                    self.reply.* = .{ .read = .{ .engine_status = .{
                        .version = api.version,
                        .history = st.history,
                        .event_seq = st.lastEvent(),
                        .recorder_acked_seq = @fromBackingInt(recording.Recording.lastEngineEvent(&self.recording.engine_scope)),
                        .recorder_state = .running,
                        .computers_count = st.computers.len,
                    } } };
                    return .reply;
                },
                .snapshot => return .snapshot,
            },
            .computers => |cc| switch (cc) {
                .list => {
                    self.reply.* = .{ .read = .{ .computers_list = .{ .rows = .{} } } };
                    const rows = &self.reply.read.computers_list.rows;
                    for (st.computers.constSlice()) |*row| rows.append(summaryOf(row)) catch |err| switch (err) {
                        // The table holds as many computers as the list.
                        error.Full => break,
                    };
                    return .reply;
                },
                .get => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return self.refuse(.unknown_computer);
                    self.reply.* = .{ .read = .{ .computers_get = summaryOf(&st.computers.items[i]) } };
                    return .reply;
                },
                .ssh_info => |r| {
                    if (indexOf(&st.computers, r.computer) == null) return self.refuse(.unknown_computer);
                    // The helper that runs the computer and its SSH lands with a later feature.
                    return self.refuse(.not_supported_in_mvp);
                },
            },
            .network => |n| switch (n) {
                .list_hosts => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return self.refuse(.unknown_computer);
                    // Hosts seen and denied are the network boundary's, which lands with a later
                    // feature: until then a computer reaches no host, and none is seen or denied.
                    self.reply.* = .{ .read = .{ .network_list_hosts = .{ .allowed = st.computers.items[i].hosts, .seen = .{}, .denied = .{} } } };
                    return .reply;
                },
            },
            .secrets => |s| switch (s) {
                .list => |q| {
                    self.reply.* = .{ .read = .{ .secrets_list = .{ .rows = .{}, .next = null } } };
                    const out = &self.reply.read.secrets_list;
                    for (st.secrets.constSlice()) |*row| {
                        if (q.after) |a| if (@backingInt(row.id) <= @backingInt(a)) continue;
                        if (out.rows.isFull()) {
                            out.next = out.rows.items[out.rows.len - 1].id;
                            break;
                        }
                        var attached: api.List(api.ComputerId, 32) = .{};
                        for (st.attachments.constSlice()) |*at| {
                            if (at.secret == row.id) attached.append(at.computer) catch |err| switch (err) {
                                // A secret is attached to at most every computer.
                                error.Full => break,
                            };
                        }
                        out.rows.append(.{ .id = row.id, .name = row.name, .allowed_hosts = row.hosts, .attached_computers = attached }) catch |err| switch (err) {
                            error.Full => break,
                        };
                    }
                    return .reply;
                },
            },
            .checkpoints => |cp| switch (cp) {
                .list => |q| return self.checkpointList(&q),
                .diff => |d| {
                    if (indexOf(&st.computers, d.computer) == null) return self.refuse(.unknown_computer);
                    const next = st.next.checkpoint;
                    for ([_]api.CheckpointId{ d.from, d.to }) |id| {
                        if (@backingInt(id) == 0 or @backingInt(id) >= next) return self.refuse(.unknown_checkpoint);
                    }
                    // Diffs come from the checkpoint driver, which lands with a later feature.
                    return self.refuse(.not_supported_in_mvp);
                },
            },
            .links => |l| switch (l) {
                .list_pending => |q| {
                    self.reply.* = .{ .read = .{ .links_list_pending = .{ .rows = .{}, .next = null } } };
                    const out = &self.reply.read.links_list_pending;
                    for (st.links.constSlice()) |row| {
                        if (q.after) |a| if (@backingInt(row.id) <= @backingInt(a)) continue;
                        if (out.rows.isFull()) {
                            out.next = out.rows.items[out.rows.len - 1].id;
                            break;
                        }
                        out.rows.append(row) catch |err| switch (err) {
                            error.Full => break,
                        };
                    }
                    return .reply;
                },
            },
            .ports => |p| switch (p) {
                .list => |f| {
                    if (f.computer) |id| if (indexOf(&st.computers, id) == null) return self.refuse(.unknown_computer);
                    self.reply.* = .{ .read = .{ .ports_list = .{ .rows = .{} } } };
                    for (st.ports.constSlice()) |row| {
                        if (f.computer) |id| if (row.computer != id) continue;
                        self.reply.read.ports_list.rows.append(row) catch |err| switch (err) {
                            // The list holds every port the table can.
                            error.Full => break,
                        };
                    }
                    return .reply;
                },
            },
            .record => |r| switch (r) {
                .query => |q| return self.recordQuery(&q),
                .head => |h| {
                    const scope = self.recording.existingScope(@backingInt(h.computer)) orelse {
                        if (indexOf(&st.computers, h.computer) == null) return self.refuse(.unknown_computer);
                        return self.refuse(.record_behind);
                    };
                    const head = scope.head() orelse return self.refuse(.record_behind);
                    // A scope with a head holds its last line, and the time that line was read
                    // or written with.
                    const time_ns = scope.last_time_ns orelse return self.refuse(.log_damaged);
                    self.reply.* = .{ .read = .{ .record_head = .{ .seq = head.seq, .hash = head.hash, .time_ns = time_ns } } };
                    return .reply;
                },
                .verify => |v| {
                    const scope = self.recording.existingScope(@backingInt(v.computer)) orelse return self.refuse(.unknown_computer);
                    // Through the scope's writer: its files must end at the line it last wrote, so
                    // a segment or a head taken away while the directory stays shows too.
                    const rep = scope.verify() catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.ReadFailed, error.NameTooLong => return self.refuse(.log_damaged),
                    };
                    const ok = switch (rep.outcome) {
                        .intact => true,
                        .damaged, .torn_tail => false,
                        .version_unsupported => return self.refuse(.version_unsupported),
                    };
                    self.reply.* = .{ .read = .{ .record_verify = .{ .ok = ok, .checked_lines = rep.lines, .first_bad_seq = if (ok) null else rep.lines + 1 } } };
                    return .reply;
                },
            },
            .receipts => |rc| switch (rc) {
                .list => |l| return self.receiptsList(&l),
                .get => |g| return self.receiptGet(&g),
                .@"export" => |e| return self.receiptExport(&e),
            },
        }
    }

    /// The stored lines of a computer's record that match `q`.
    fn scopeLines(self: *Engine, computer: api.ComputerId, q: recorder.Query) error{OutOfMemory}!union(enum) { text: []u8, page: recorder.Page, refused: api.ErrorCode } {
        const scope = self.recording.existingScope(@backingInt(computer)) orelse {
            if (indexOf(&self.store.state.computers, computer) == null) return .{ .refused = .unknown_computer };
            return .{ .text = try self.gpa.alloc(u8, 0) };
        };
        var out: std.ArrayList(u8) = .empty;
        _ = recorder.queryWithSys(self.gpa, self.ops, scope.dirZ(), scope.computer, q, &out) catch |err| {
            out.deinit(self.gpa);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Damaged, error.ReadFailed, error.NameTooLong => .{ .refused = .log_damaged },
                error.VersionUnsupported => .{ .refused = .version_unsupported },
            };
        };
        errdefer out.deinit(self.gpa);
        return .{ .text = try out.toOwnedSlice(self.gpa) };
    }

    fn vaultHolds(vault: *const secret_vault.Vault, text: []const u8) bool {
        return vault.appearsIn(text);
    }

    /// Lines that leave the engine are checked once more for a secret's value, in the text they
    /// took from outside: the record never holds one, and if a bug ever put one there it is
    /// refused here rather than handed out. The engine's own words in a line are not looked at,
    /// so a short value such as `1` never refuses a clean record.
    fn linesLeak(self: *const Engine, lines: []const receipts.Line) bool {
        return receipts.anyString(lines, &self.vault, vaultHolds);
    }

    fn textLeaks(self: *const Engine, text: []const u8) error{OutOfMemory}!bool {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const lines = receipts.parseLines(arena.allocator(), text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Lines that do not read are not handed out either.
            error.Damaged => return true,
        };
        return self.linesLeak(lines);
    }

    fn recordQuery(self: *Engine, q: *const api.RecordQuery) error{OutOfMemory}!Answered {
        const scope = self.recording.existingScope(@backingInt(q.computer)) orelse {
            if (indexOf(&self.store.state.computers, q.computer) == null) return self.refuse(.unknown_computer);
            self.reply.* = .{ .read = .{ .record_query = .{ .lines = .{}, .next_seq = null } } };
            return .reply;
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        const page = recorder.queryWithSys(self.gpa, self.ops, scope.dirZ(), scope.computer, .{
            .since_ns = q.since_ns,
            .until_ns = q.until_ns,
            .kinds = q.kinds,
            .is = switch (q.is) {
                .all => null,
                .fact => .fact,
                .report => .report,
            },
            .limit = q.limit,
            .after_seq = q.after_seq,
            .byte_budget = api.RecordText.capacity,
        }, &out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => return self.refuse(.log_damaged),
            error.VersionUnsupported => return self.refuse(.version_unsupported),
        };
        if (try self.textLeaks(out.items)) return self.refuse(.not_allowed);
        if (page.lines == 0 and page.next_seq != null) return self.refuse(.source_full);
        self.reply.* = .{
            .read = .{
                .record_query = .{
                    .lines = api.RecordText.init(out.items) catch |err| switch (err) {
                        // The query's budget is one text.
                        error.TooLong => return self.refuse(.source_full),
                    },
                    .next_seq = page.next_seq,
                },
            },
        };
        return .reply;
    }

    /// The lines and the checkpoints taken of one computer's record.
    const Parsed = struct {
        text: []u8,
        lines: []receipts.Line,
        marks: []receipts.Mark,
        name: []const u8,
    };

    fn parsedRecord(self: *Engine, arena: std.mem.Allocator, computer: api.ComputerId) error{OutOfMemory}!union(enum) { ok: Parsed, refused: api.ErrorCode } {
        const text = switch (try self.scopeLines(computer, .{})) {
            .refused => |code| return .{ .refused = code },
            .page => return .{ .refused = .log_damaged },
            .text => |t| t,
        };
        errdefer self.gpa.free(text);
        const lines = receipts.parseLines(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => {
                self.gpa.free(text);
                return .{ .refused = .log_damaged };
            },
        };
        var taken: std.ArrayList(receipts.Mark) = .empty;
        for (try receipts.marks(arena, lines)) |m| {
            if (takenMark(&lines[m.index])) try taken.append(arena, m);
        }
        var name_buf: [24]u8 = undefined;
        return .{ .ok = .{
            .text = text,
            .lines = lines,
            .marks = try taken.toOwnedSlice(arena),
            .name = try arena.dupe(u8, recorder.scopeName(&name_buf, @backingInt(computer))),
        } };
    }

    fn checkpointList(self: *Engine, q: *const api.CheckpointsQuery) error{OutOfMemory}!Answered {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const p = switch (try self.parsedRecord(arena.allocator(), q.computer)) {
            .refused => |code| return self.refuse(code),
            .ok => |p| p,
        };
        defer self.gpa.free(p.text);
        self.reply.* = .{ .read = .{ .checkpoints_list = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.checkpoints_list;
        for (p.marks, 0..) |m, i| {
            if (q.after) |a| if (m.checkpoint <= @backingInt(a)) continue;
            if (out.rows.isFull()) {
                out.next = out.rows.items[out.rows.len - 1].id;
                break;
            }
            out.rows.append(.{
                .id = @fromBackingInt(m.checkpoint),
                .created_at_ns = m.time_ns,
                .trigger = .asked,
                .label = labelOf(&p.lines[m.index]),
                .parent = switch (parentOf(&p.lines[m.index]) catch |err| switch (err) {
                    error.Damaged => return self.refuse(.log_damaged),
                }) {
                    .checkpoint => |parent| @fromBackingInt(parent),
                    .none => null,
                    // A line written before lines named their parent: the checkpoint taken
                    // before it, which is its parent unless the computer went back since.
                    .not_written => if (i == 0) null else @fromBackingInt(p.marks[i - 1].checkpoint),
                },
            }) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    fn receiptsList(self: *Engine, l: *const api.ReceiptsList) error{OutOfMemory}!Answered {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const p = switch (try self.parsedRecord(arena.allocator(), l.computer)) {
            .refused => |code| return self.refuse(code),
            .ok => |p| p,
        };
        defer self.gpa.free(p.text);
        self.reply.* = .{ .read = .{ .receipts_list = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.receipts_list;
        for (p.marks) |m| {
            if (l.after) |a| if (m.checkpoint <= @backingInt(a)) continue;
            const r = receipts.receiptEndingAt(p.name, p.lines, p.marks, m.checkpoint) catch |err| switch (err) {
                error.UnknownReceipt, error.UnknownCheckpoint => continue,
            };
            const s = summaryOfReceipt(&r, l.computer);
            if (l.since_ns) |since| if (s.ended_ns < since) continue;
            if (l.until_ns) |until| if (s.ended_ns >= until) continue;
            if (out.rows.isFull()) {
                out.next = out.rows.items[out.rows.len - 1].id;
                break;
            }
            out.rows.append(s) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    const Found = struct { parsed: Parsed, receipt: receipts.Receipt, computer: api.ComputerId };

    /// The receipt named `id`, searched for in every computer's record of this history. A record
    /// that does not read is said so by name, never taken for one without the receipt.
    fn findReceipt(self: *Engine, arena: std.mem.Allocator, id: api.ReceiptId) error{OutOfMemory}!union(enum) { ok: Found, refused: api.ErrorCode } {
        for (self.recording.computers.keys()) |computer| {
            const p = switch (try self.parsedRecord(arena, @fromBackingInt(computer))) {
                .refused => |code| return .{ .refused = code },
                .ok => |p| p,
            };
            if (receipts.receiptEndingAt(p.name, p.lines, p.marks, @backingInt(id))) |r| {
                return .{ .ok = .{ .parsed = p, .receipt = r, .computer = @fromBackingInt(computer) } };
            } else |err| switch (err) {
                error.UnknownReceipt, error.UnknownCheckpoint => self.gpa.free(p.text),
            }
        }
        return .{ .refused = .unknown_receipt };
    }

    fn receiptGet(self: *Engine, g: *const api.ReceiptGet) error{OutOfMemory}!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        switch (g.*) {
            .by_id => |id| {
                const found = switch (try self.findReceipt(arena, id)) {
                    .refused => |code| return self.refuse(code),
                    .ok => |f| f,
                };
                defer self.gpa.free(found.parsed.text);
                return self.putReceipt(arena, &found.receipt, found.computer);
            },
            .between => |b| {
                const p = switch (try self.parsedRecord(arena, b.computer)) {
                    .refused => |code| return self.refuse(code),
                    .ok => |p| p,
                };
                defer self.gpa.free(p.text);
                const r = receipts.receiptBetween(p.name, p.lines, p.marks, @backingInt(b.from), @backingInt(b.to)) catch |err| switch (err) {
                    error.UnknownCheckpoint, error.UnknownReceipt => return self.refuse(.unknown_checkpoint),
                };
                return self.putReceipt(arena, &r, b.computer);
            },
        }
    }

    /// A receipt as the protocol carries it: its facts, each as one line of text, and the
    /// agent's summary apart, unverified.
    fn putReceipt(self: *Engine, arena: std.mem.Allocator, r: *const receipts.Receipt, computer: api.ComputerId) error{OutOfMemory}!Answered {
        self.reply.* = .{ .read = .{ .receipts_get = .{ .summary = summaryOfReceipt(r, computer), .facts = .{}, .unverified_summary = null } } };
        const out = &self.reply.read.receipts_get;
        var more: usize = 0;
        for (r.lines) |*l| {
            const kind = factKind(l) orelse continue;
            if (out.facts.len + 1 >= out.facts.items.len) {
                more += 1;
                continue;
            }
            const text = try receipts.factText(arena, l);
            out.facts.append(.{ .kind = kind, .text = api.FactText.init(text[0..@min(text.len, api.FactText.capacity)]) catch |err| switch (err) {
                error.TooLong => .{},
            } }) catch |err| switch (err) {
                error.Full => more += 1,
            };
        }
        if (more > 0) {
            // A receipt says when it holds only part of the facts; the export holds them all.
            var buf: [96]u8 = undefined;
            const note = std.fmt.bufPrint(&buf, "{d} more facts: export the receipt to read them all", .{more}) catch |err| switch (err) {
                error.NoSpaceLeft => "more facts: export the receipt to read them all",
            };
            out.facts.append(.{ .kind = .gap, .text = api.FactText.init(note) catch |err| switch (err) {
                error.TooLong => .{},
            } }) catch |err| switch (err) {
                error.Full => {},
            };
        }
        if (receipts.agentSummary(r)) |s| {
            out.unverified_summary = api.AgentSummary.init(s[0..@min(s.len, api.AgentSummary.capacity)]) catch |err| switch (err) {
                error.TooLong => null,
            };
        }
        if (self.linesLeak(r.lines)) return self.refuse(.not_allowed);
        return .reply;
    }

    fn receiptExport(self: *Engine, e: *const api.ReceiptExport) error{OutOfMemory}!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const dest: ?[]const u8 = if (e.dest_path) |*d| d.checkedSlice() orelse return self.refuse(.invalid_input) else null;
        switch (e.format) {
            .bundle => if (dest == null) return self.refuse(.invalid_input),
            .markdown, .jsonl => {},
        }
        if (dest) |d| if (self.unsafeDest(d, e.format)) |code| return self.refuse(code);
        const found = switch (try self.findReceipt(arena, e.receipt)) {
            .refused => |code| return self.refuse(code),
            .ok => |f| f,
        };
        defer self.gpa.free(found.parsed.text);
        const r = &found.receipt;
        if (self.linesLeak(r.lines)) return self.refuse(.not_allowed);
        switch (e.format) {
            .markdown, .jsonl => {
                const fmt: receipts.Format = switch (e.format) {
                    .markdown => .markdown,
                    .jsonl, .bundle => .jsonl,
                };
                const text = try receipts.render(arena, r, fmt, e.include_record, e.include_diffs);
                const path = dest orelse {
                    // Text handed back must fit what one connection may hold; a longer export
                    // is written to a file.
                    if (text.len > self.opts.out_queue_max / 2) return self.refuse(.source_full);
                    return .{ .text_chunks = try self.gpa.dupe(u8, text) };
                };
                writeExportFile(self.ops, std.fs.path.dirname(path).?, std.fs.path.basename(path), text) catch |err| switch (err) {
                    error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                };
            },
            .bundle => {
                const b = try receipts.bundle(arena, r, e.include_record, e.include_diffs);
                writeBundle(self.ops, dest.?, &b) catch |err| switch (err) {
                    error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                };
            },
        }
        self.reply.* = .{ .read = .{ .receipts_export = .{ .written = e.dest_path.? } } };
        return .reply;
    }

    /// Why an export may not be written at `path`, or null when it may. The path is absolute,
    /// names no `.` or `..`, holds no zero byte, passes through no symbolic link, and is not in
    /// the engine's data: an export never writes over the engine's own files.
    fn unsafeDest(self: *const Engine, path: []const u8, format: api.ExportFormat) ?api.ErrorCode {
        if (path.len < 2 or path[0] != '/' or path[path.len - 1] == '/') return .invalid_input;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return .invalid_input;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return .invalid_input;
        }
        // The data directory, and every directory above it, by device and inode: a path that
        // differs only in case on a volume that ignores case still names the same one.
        var data_buf: [sys.path_max]u8 = undefined;
        const data = self.ops.realpath(self.dir.root[0..self.dir.root_len :0], &data_buf) catch return .not_allowed;
        var data_ids: [64]sys.Info = undefined;
        var data_depth: usize = 0;
        {
            var at: usize = 1;
            while (at <= data.len) : (at += 1) {
                if (at != data.len and data[at] != '/') continue;
                if (data_depth == data_ids.len) return .not_allowed;
                var buf: sys.PathBuf = undefined;
                const prefix = sys.pathZ(&buf, "{s}", .{data[0..at]}) catch return .not_allowed;
                data_ids[data_depth] = self.ops.stat(prefix) catch return .not_allowed;
                data_depth += 1;
            }
        }
        const data_id = data_ids[data_depth - 1];
        // Every directory on the way, and the file itself if it is there, is checked without
        // following a link, and must not be the data directory: then the export would be in it.
        var at: usize = 1;
        while (at <= path.len) : (at += 1) {
            if (at != path.len and path[at] != '/') continue;
            var buf: sys.PathBuf = undefined;
            const prefix = sys.pathZ(&buf, "{s}", .{path[0..at]}) catch return .invalid_input;
            const info = self.ops.stat(prefix) catch |err| switch (err) {
                error.NotFound => if (at == path.len) break else return .invalid_input,
                error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return .not_allowed,
            };
            if (info.sameFile(data_id)) return .not_allowed;
            switch (info.kind) {
                .symlink, .socket, .other => return .not_allowed,
                .directory => if (at == path.len) {
                    switch (format) {
                        .bundle => {},
                        .markdown, .jsonl => return .invalid_input,
                    }
                    // A bundle swapped in at a directory that holds the data would move it.
                    for (data_ids[0..data_depth]) |d| {
                        if (info.sameFile(d)) return .not_allowed;
                    }
                },
                .file => if (at != path.len) return .invalid_input else switch (format) {
                    .bundle => return .invalid_input,
                    .markdown, .jsonl => {},
                },
            }
        }
        return null;
    }
};

/// Writes one exported file, as the user who runs the engine; only that user may read it.
fn writeExportFile(ops: *const sys.Sys, dir: []const u8, name: []const u8, text: []const u8) (sys.WriteError || error{NameTooLong})!void {
    var buf: sys.PathBuf = undefined;
    try ops.writeFileAtomic(try sys.pathZ(&buf, "{s}", .{dir}), name, text);
}

/// Writes a bundle's files into a new directory beside `dest`, flushed, then puts it at `dest`
/// in one rename or swap: a reader sees the old bundle or the new, never a mix of the two.
fn writeBundle(ops: *const sys.Sys, dest: []const u8, b: *const receipts.Bundle) (sys.WriteError || error{NameTooLong})!void {
    const parent = std.fs.path.dirname(dest).?;
    var name_buf: [96]u8 = undefined;
    const staging_name = try ops.uniqueName(&name_buf, ".silo-export-");
    var staging_buf: sys.PathBuf = undefined;
    const staging = try sys.pathZ(&staging_buf, "{s}/{s}", .{ parent, staging_name });
    try ops.mkdirExclusive(staging);
    var placed = false;
    defer if (!placed) removeStaging(ops, staging);
    try ops.writeFileAtomic(staging, "receipt.md", b.receipt_md);
    if (b.record_jsonl) |t| try ops.writeFileAtomic(staging, "record.jsonl", t);
    if (b.diffs_json) |t| try ops.writeFileAtomic(staging, "diffs.json", t);
    try ops.flushDir(staging);
    var dest_buf: sys.PathBuf = undefined;
    const dz = try sys.pathZ(&dest_buf, "{s}", .{dest});
    const how = try ops.renameOrSwap(staging, dz);
    placed = true;
    var parent_buf: sys.PathBuf = undefined;
    try ops.flushDir(try sys.pathZ(&parent_buf, "{s}", .{parent}));
    switch (how) {
        .renamed => {},
        // The old bundle is now where the new one was made.
        .swapped => removeStaging(ops, staging),
    }
}

/// Removes a directory of exported files the engine made, and the files in it.
fn removeStaging(ops: *const sys.Sys, dir: [:0]const u8) void {
    for ([_][]const u8{ "receipt.md", "record.jsonl", "diffs.json" }) |name| {
        var buf: sys.PathBuf = undefined;
        const p = sys.pathZ(&buf, "{s}/{s}", .{ dir, name }) catch |err| switch (err) {
            error.NameTooLong => continue,
        };
        // A file that is not there needs no removing; one that stays is left with its directory.
        ops.unlink(p) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }
    // A directory a file stayed in stays too: it holds an export nobody reads, never data.
    ops.rmdir(dir) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

const chunk_size = @FieldType(api.StateChunk, "bytes").capacity;

fn summaryOf(row: *const api.ComputerRow) api.ComputerSummary {
    return .{
        .id = row.id,
        .name = row.name,
        .role = row.role,
        .state = row.state,
        .network_mode = row.network_mode,
        // SSH lands with the helper: until then a computer has no alias.
        .ssh_alias = .{},
        .last_checkpoint = row.last_checkpoint,
        .parent_checkpoint = row.parent_checkpoint,
        .op = row.op,
    };
}

fn summaryOfReceipt(r: *const receipts.Receipt, computer: api.ComputerId) api.ReceiptSummary {
    const ended = r.to_time_ns;
    // A receipt with no checkpoint before it starts at its first line.
    const started = if (r.from_time_ns) |t| t else if (r.lines.len > 0) r.lines[0].time_ns else ended;
    var title_buf: [128]u8 = undefined;
    const label = if (r.lines.len > 0) labelOf(&r.lines[r.lines.len - 1]) else null;
    const title = if (label) |*l|
        std.fmt.bufPrint(&title_buf, "Until checkpoint {d}, {s}", .{ r.to_checkpoint, l.slice() }) catch |err| switch (err) {
            error.NoSpaceLeft => title_buf[0..0],
        }
    else
        std.fmt.bufPrint(&title_buf, "Until checkpoint {d}", .{r.to_checkpoint}) catch |err| switch (err) {
            error.NoSpaceLeft => title_buf[0..0],
        };
    return .{
        .id = @fromBackingInt(r.id),
        .computer = computer,
        .from = if (r.from_checkpoint) |f| @fromBackingInt(f) else null,
        .to = @fromBackingInt(r.to_checkpoint),
        .started_ns = started,
        .ended_ns = ended,
        .title = api.ReceiptTitle.init(title) catch |err| switch (err) {
            error.TooLong => .{},
        },
    };
}

fn labelOf(l: *const receipts.Line) ?api.Label {
    const s = receipts.strField(l.object, "label") orelse return null;
    return api.Label.init(s) catch |err| switch (err) {
        error.TooLong => null,
    };
}

/// The parent a checkpoint's line names, when it names one.
const LineParent = union(enum) {
    /// The line was written before lines named their checkpoint's parent.
    not_written,
    /// The checkpoint has no parent: the first of a computer that is no fork.
    none,
    checkpoint: u64,
};

/// The parent a checkpoint's line names. A line with no `parent` was written before lines named
/// one; a `parent` that is there and is neither null nor a checkpoint's number is damage.
fn parentOf(l: *const receipts.Line) error{Damaged}!LineParent {
    const v = l.object.get("parent") orelse return .not_written;
    return switch (v) {
        .null => .none,
        .integer => |n| if (n > 0) .{ .checkpoint = @intCast(n) } else error.Damaged,
        .bool, .float, .number_string, .string, .array, .object => error.Damaged,
    };
}

/// The protocol's kind of a fact line, or null for a line that is not one of a receipt's facts.
fn factKind(l: *const receipts.Line) ?api.FactKind {
    if (!l.is_fact) return null;
    return switch (recorder.kindIndex(false, l.kind)) {
        .model_call => .model_call,
        .tool_call => .tool_call,
        .file_change => .file_change,
        .host_reached => .host_reached,
        .gap => .gap,
        .control, .report => null,
    };
}

/// Whether a checkpoint's line says it was taken, not restored.
fn takenMark(l: *const receipts.Line) bool {
    const v = l.object.get("taken") orelse return false;
    return switch (v) {
        .bool => |b| b,
        .null, .integer, .float, .number_string, .string, .array, .object => false,
    };
}

/// The position of the row whose id is `id`.
fn indexOf(list: anytype, id: anytype) ?usize {
    for (list.constSlice(), 0..) |*row, i| {
        if (row.id == id) return i;
    }
    return null;
}

test {
    // The files of this module that are not its root: their tests run with it.
    _ = datadir;
    _ = store_mod;
    _ = secret_vault;
    _ = recording;
}

test "a checkpoint's line names its parent, and one that does not falls back" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const lines = try receipts.parseLines(arena.allocator(),
        \\{"v":1,"seq":1,"prev":"","time":"2026-01-01T00:00:00.000000000Z","source":"engine","is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":1,"parent":null,"taken":true,"label":null}
        \\{"v":1,"seq":2,"prev":"","time":"2026-01-01T00:00:01.000000000Z","source":"engine","is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":3,"parent":1,"taken":true,"label":null}
        \\{"v":1,"seq":3,"prev":"","time":"2026-01-01T00:00:02.000000000Z","source":"engine","is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":4,"taken":true,"label":null}
        \\
    );
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqual(LineParent.none, try parentOf(&lines[0]));
    try std.testing.expectEqual(LineParent{ .checkpoint = 1 }, try parentOf(&lines[1]));
    try std.testing.expectEqual(LineParent.not_written, try parentOf(&lines[2]));
}

test "a parent that is there and does not read is damage, never a line written before parents" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bad = [_][]const u8{ "0", "-1", "\"x\"", "\"1\"", "true", "false", "1.5", "{}", "[1]" };
    for (bad) |value| {
        const text = try std.fmt.allocPrint(arena.allocator(),
            \\{{"v":1,"seq":1,"prev":"","time":"2026-01-01T00:00:00.000000000Z","source":"engine","is":"fact","kind":"computer_checkpoint","computer":1,"checkpoint":2,"parent":{s},"taken":true,"label":null}}
            \\
        , .{value});
        const lines = try receipts.parseLines(arena.allocator(), text);
        try std.testing.expectEqual(@as(usize, 1), lines.len);
        std.testing.expectError(error.Damaged, parentOf(&lines[0])) catch |err| {
            std.debug.print("parent {s}\n", .{value});
            return err;
        };
    }
}
