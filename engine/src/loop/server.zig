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
/// from the connection.
pub const PeerAuth = struct {
    ctx: ?*anyopaque = null,
    allows_fn: ?*const fn (ctx: ?*anyopaque, fd: sys.Fd) bool = null,

    pub fn allows(self: PeerAuth, fd: sys.Fd) bool {
        if (self.allows_fn) |f| return f(self.ctx, fd);
        const uid = socket.peerUid(fd) orelse return false;
        return uid == sys.geteuid();
    }
};

pub const Options = struct {
    data: []const u8,
    driver: drivers.Driver,
    peer_auth: PeerAuth = .{},
    /// Where calls on this engine's socket come from. Only the host's socket exists in MVP.
    origin: api.CallerOrigin = .host,
    clock_interval_ms: u32 = 10_000,
    save_every: u32 = 512,
    /// How long one frame may take to arrive or leave.
    io_timeout_ms: u32 = 5_000,
    /// For tests: stop as a crash would, right after this many inputs were flushed, before the
    /// last one's answer leaves.
    crash_after_flushes: ?u64 = null,
};

pub const StartError = store_mod.OpenError || recorder.OpenError || error{ ListenFailed, OutOfMemory, OpenFailed };
pub const RunError = error{ WriteFailed, CountersExhausted, OutOfMemory, Crashed };

pub const Stats = struct {
    accepted: u64 = 0,
    refused_peers: u64 = 0,
    /// Bytes read from connections, all of them after their peer was checked.
    bytes_read: u64 = 0,
    closed_bad_frames: u64 = 0,
    inputs_flushed: u64 = 0,
};

const Follow = struct { history: api.HistoryId, after: u64 };

const Conn = struct {
    fd: sys.Fd = -1,
    ready: bool = false,
    follow: ?Follow = null,

    fn live(c: *const Conn) bool {
        return c.fd >= 0;
    }
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    opts: Options,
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
    // Buffers, made once at start.
    in_buf: *socket.FrameBuf,
    out_buf: *socket.FrameBuf,
    body_buf: *[api.body_size_max]u8,
    request: *api.Request,
    reply: *api.ReplyBody,
    /// The key of `api.secretValueDigest`, made at start and held only in memory.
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
        self.dir = try datadir.open(opts.data);
        errdefer self.dir.release();
        self.store = try store_mod.Store.open(gpa, &self.dir, opts.save_every);
        errdefer self.store.deinit();
        self.vault = try secret_vault.Vault.init(gpa);
        errdefer self.vault.deinit();
        self.recording = try recording.Recording.open(gpa, &self.dir, &self.vault);
        errdefer self.recording.close();
        self.recording.catchUp(self.store.state) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return error.Damaged,
            error.VersionUnsupported => return error.VersionUnsupported,
            error.ReadFailed => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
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
        self.awake_at_start = sys.awakeNs();
        self.next_clock_ns = 0;

        self.in_buf = try gpa.create(socket.FrameBuf);
        errdefer gpa.destroy(self.in_buf);
        self.out_buf = try gpa.create(socket.FrameBuf);
        errdefer gpa.destroy(self.out_buf);
        self.body_buf = try gpa.create([api.body_size_max]u8);
        errdefer gpa.destroy(self.body_buf);
        self.request = try gpa.create(api.Request);
        errdefer gpa.destroy(self.request);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        sys.randomBytes(&self.seal_key);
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
        if (sock) |p| sys.unlink(p) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        sys.close(self.listen_fd);
        switch (how) {
            // The log replays what a failed save leaves out.
            .clean => self.store.saveNow() catch |err| switch (err) {
                error.WriteFailed => {},
            },
            .crash => {},
        }
        std.crypto.secureZero(u8, self.in_buf);
        std.crypto.secureZero(u8, self.body_buf);
        std.crypto.secureZero(u8, std.mem.asBytes(self.request));
        std.crypto.secureZero(u8, &self.seal_key);
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self.chunk);
        self.gpa.destroy(self.batch);
        self.gpa.destroy(self.outputs);
        self.gpa.destroy(self.reply);
        self.gpa.destroy(self.request);
        self.gpa.destroy(self.body_buf);
        self.gpa.destroy(self.out_buf);
        self.gpa.destroy(self.in_buf);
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

    fn awakeNow(self: *const Engine) u64 {
        return self.awake_base +| (sys.awakeNs() -| self.awake_at_start);
    }

    /// Runs until `requestStop`, or until a write fails.
    pub fn run(self: *Engine) RunError!void {
        // Effects still under way when the engine stopped are handed out again.
        for (self.store.state.effects.constSlice()) |*row| self.issue(row);
        self.next_clock_ns = sys.awakeNs() + @as(u64, self.opts.clock_interval_ms) * std.time.ns_per_ms;
        var fds: [conns_max + 2]std.c.pollfd = undefined;
        var owners: [conns_max + 2]?usize = undefined;
        while (!self.stop_requested.load(.acquire)) {
            while (self.sink.take()) |pending| try self.fromDriver(pending);
            try self.tickClock();

            fds[0] = .{ .fd = self.wake.read_fd, .events = std.c.POLL.IN, .revents = 0 };
            fds[1] = .{ .fd = self.listen_fd, .events = std.c.POLL.IN, .revents = 0 };
            owners[0] = null;
            owners[1] = null;
            var n: usize = 2;
            for (&self.conns, 0..) |*c, i| {
                if (!c.live()) continue;
                fds[n] = .{ .fd = c.fd, .events = std.c.POLL.IN, .revents = 0 };
                owners[n] = i;
                n += 1;
            }
            const now = sys.awakeNs();
            const wait_ns = self.next_clock_ns -| now;
            const timeout: c_int = @intCast(@min(wait_ns / std.time.ns_per_ms + 1, 60_000));
            const rc = std.c.poll(&fds, @intCast(n), timeout);
            if (rc < 0) continue;
            if (fds[0].revents != 0) self.wake.drain();
            if (fds[1].revents & std.c.POLL.IN != 0) self.acceptOne();
            for (fds[2..n], owners[2..n]) |pfd, owner| {
                if (pfd.revents == 0) continue;
                const c = &self.conns[owner.?];
                if (!c.live()) continue;
                try self.serve(c);
            }
        }
    }

    fn acceptOne(self: *Engine) void {
        const fd = socket.accept(self.listen_fd) orelse return;
        // The peer is checked before anything is read from it.
        if (!self.opts.peer_auth.allows(fd)) {
            self.stats.refused_peers += 1;
            sys.close(fd);
            return;
        }
        for (&self.conns) |*c| {
            if (c.live()) continue;
            socket.setTimeouts(fd, self.opts.io_timeout_ms);
            c.* = .{ .fd = fd };
            self.stats.accepted += 1;
            return;
        }
        sys.close(fd);
    }

    fn closeConn(self: *Engine, c: *Conn) void {
        _ = self;
        if (c.fd >= 0) sys.close(c.fd);
        c.* = .{};
    }

    /// Tells the peer why it is being closed. A peer that is gone is closed all the same.
    fn sendError(self: *Engine, c: *Conn, code: api.ErrorCode) void {
        const body: api.ErrorMsg = .{ .code = code };
        socket.sendMessage(c.fd, self.out_buf, .error_msg, 0, 0, &body) catch |err| switch (err) {
            error.SendFailed => {},
        };
    }

    /// Reads one message from `c` and acts on it.
    fn serve(self: *Engine, c: *Conn) RunError!void {
        const got = socket.readFrame(c.fd, self.in_buf, &self.stats.bytes_read);
        switch (got) {
            .closed => return self.closeConn(c),
            .bad => {
                self.stats.closed_bad_frames += 1;
                return self.closeConn(c);
            },
            .refuse => |code| {
                self.stats.closed_bad_frames += 1;
                self.sendError(c, code);
                return self.closeConn(c);
            },
            .message => |msg| {
                defer std.crypto.secureZero(u8, msg.body);
                if (!c.ready) return self.hello(c, &msg);
                switch (msg.header.kind) {
                    .register, .request => try self.call(c, &msg),
                    .read => try self.read(c, &msg),
                    .follow => self.startFollow(c, &msg),
                    .hello, .welcome, .registered, .reply, .state, .events, .resync, .error_msg => {
                        self.sendError(c, .invalid_input);
                        self.closeConn(c);
                    },
                }
            },
        }
    }

    fn hello(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        var h: api.Hello = undefined;
        socket.decodeBody(.hello, msg, &h) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => {
                self.sendError(c, .invalid_input);
                return self.closeConn(c);
            },
        };
        if (std.mem.indexOfScalar(u16, h.versions.constSlice(), api.version) == null) {
            self.sendError(c, .version_unsupported);
            return self.closeConn(c);
        }
        const w: api.Welcome = .{ .version = api.version, .history = self.store.state.history, .last_event = self.store.state.lastEvent() };
        socket.sendMessage(c.fd, self.out_buf, .welcome, 0, 0, &w) catch |err| switch (err) {
            error.SendFailed => return self.closeConn(c),
        };
        c.ready = true;
    }

    // -----------------------------------------------------------------------------------------
    // Inputs
    // -----------------------------------------------------------------------------------------

    /// A register or a mutating request.
    fn call(self: *Engine, c: *Conn, msg: *const socket.Message) RunError!void {
        var frame: input.Frame = .{ .origin = self.opts.origin, .header = msg.header, .sealed = "" };
        // A secret's value is taken out of `secrets.add` before the core sees the call, and kept
        // in the vault once the core has accepted the secret. It points into the frame's body,
        // which `serve` wipes after the message.
        var secret_value: ?[]const u8 = null;
        const is_request = switch (msg.header.kind) {
            .request => true,
            .register => false,
            .hello, .welcome, .registered, .reply, .read, .state, .follow, .events, .resync, .error_msg => false,
        };
        defer std.crypto.secureZero(u8, self.body_buf);
        if (is_request) {
            const sealed = api.seal(&self.seal_key, msg.header, msg.body, self.body_buf, self.request) catch |err| switch (err) {
                error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return self.callRefused(c, msg, .invalid_input),
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.callRefused(c, msg, .invalid_input),
                error.NoSpace => return self.callRefused(c, msg, .invalid_input),
            };
            frame.sealed = sealed.body;
            secret_value = sealed.secret_value;
        }
        const raw: input.Raw = .{ .frame = frame };
        const in = input.validate(&raw) catch |err| return self.callRefused(c, msg, input.refusal(err));
        try self.applyInput(&in);
        const core_answer = self.outputs.answer orelse return;
        switch (core_answer) {
            .registered => |id| {
                const body: api.Registered = .{ .session = id };
                socket.sendMessage(c.fd, self.out_buf, .registered, @backingInt(id), 0, &body) catch |err| switch (err) {
                    error.SendFailed => self.closeConn(c),
                };
            },
            .reply => |reply| {
                if (secret_value) |value| switch (reply) {
                    .accepted => |a| if (a.secret) |id| {
                        self.vault.put(id, value) catch |err| switch (err) {
                            error.Full, error.TooLong => return self.callRefused(c, msg, .table_full),
                        };
                    },
                    .refused => {},
                };
                self.reply.* = .{ .call = reply };
                self.sendReply(c, msg);
            },
        }
        try self.publish();
    }

    fn callRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        self.reply.* = .{ .call = .{ .refused = code } };
        self.sendReply(c, msg);
    }

    /// Applies one validated input and, when it changed the state, makes it durable: its slot,
    /// then its record lines, both flushed. Nothing it produced has left the engine yet.
    fn applyInput(self: *Engine, in: *const input.Input) RunError!void {
        core.apply(self.store.state, in, self.outputs) catch |err| switch (err) {
            error.CountersExhausted => return error.CountersExhausted,
        };
        // The core asks for the clock when a pending link is due to expire.
        if (self.outputs.deadline_awake_ns) |due| {
            const local = self.awake_at_start +| (due -| self.awake_base);
            if (local < self.next_clock_ns) self.next_clock_ns = local;
        }
        if (!self.outputs.changed) return;
        try self.store.append(&in.body);
        self.stats.inputs_flushed += 1;
        if (self.opts.crash_after_flushes) |n| {
            if (self.stats.inputs_flushed >= n) return error.Crashed;
        }
        self.recording.record(self.store.state, self.outputs.first_event, self.outputs.last_event) catch |err| switch (err) {
            error.WriteFailed, error.Damaged, error.VersionUnsupported, error.ReadFailed, error.NameTooLong => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (self.outputs.first_event != 0) {
            var seq = self.outputs.first_event;
            while (seq <= self.outputs.last_event) : (seq += 1) {
                const r = self.store.state.ring.get(seq) orelse continue;
                switch (r.event) {
                    .secret_deleted => |e| self.vault.remove(e.secret),
                    .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state => {},
                    .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked => {},
                    .secret_added, .secret_host, .secret_attached, .secret_detached, .link_requested => {},
                    .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
                }
            }
        }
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
        self.opts.driver.issue(row, &self.sink);
    }

    fn fromDriver(self: *Engine, pending: drivers.Sink.Pending) RunError!void {
        const raw: input.Raw = switch (pending) {
            .driver => |d| .{ .driver = d },
            .observation => |o| .{ .observation = o },
        };
        // A driver's word that fails validation is dropped: nothing it said reaches the core.
        const in = input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return,
        };
        try self.applyInput(&in);
        try self.publish();
    }

    fn tickClock(self: *Engine) RunError!void {
        const now = sys.awakeNs();
        if (now < self.next_clock_ns) return;
        self.next_clock_ns = now + @as(u64, self.opts.clock_interval_ms) * std.time.ns_per_ms;
        const raw: input.Raw = .{ .clock = .{ .awake_ns = self.awakeNow() } };
        const in = input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return,
        };
        try self.applyInput(&in);
        try self.publish();
    }

    // -----------------------------------------------------------------------------------------
    // Following
    // -----------------------------------------------------------------------------------------

    fn startFollow(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        var f: api.Follow = undefined;
        socket.decodeBody(.follow, msg, &f) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => {
                self.sendError(c, .invalid_input);
                return self.closeConn(c);
            },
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
                    socket.sendMessage(c.fd, self.out_buf, .resync, 0, 0, &body) catch self.closeConn(c);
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
                        socket.sendMessage(c.fd, self.out_buf, .events, 0, 0, &msg) catch |err| switch (err) {
                            error.SendFailed => {
                                self.closeConn(c);
                                return;
                            },
                        };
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
        defer std.crypto.secureZero(u8, std.mem.asBytes(self.request));
        api.decodeAll(api.Request, msg.body, self.request) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.readRefused(c, msg, .invalid_input),
        };
        // A read of another history would page through rows that are not this history's.
        if (self.request.history != self.store.state.history) return self.readRefused(c, msg, .session_evicted);
        const call_value = &self.request.call;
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
        socket.sendMessage(c.fd, self.out_buf, .reply, msg.header.session, msg.header.number, self.reply) catch |err| switch (err) {
            error.SendFailed => self.closeConn(c),
        };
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
            self.chunk.bytes = api.Text(size).init(part) catch |err| switch (err) {
                // A part is at most one chunk.
                error.TooLong => return self.closeConn(c),
            };
            socket.sendMessage(c.fd, self.out_buf, .state, msg.header.session, msg.header.number, self.chunk) catch |err| switch (err) {
                error.SendFailed => return self.closeConn(c),
            };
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
                .bytes = api.Text(size).init(part) catch |err| switch (err) {
                    error.TooLong => return self.closeConn(c),
                },
            } } } };
            self.sendReply(c, msg);
            if (!c.live()) return;
        }
    }

    fn answer(self: *Engine, call_value: *const api.Call) error{OutOfMemory}!Answered {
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
                // A stream is asked for with a `follow` message.
                .follow => return self.refuse(.invalid_input),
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
                .setup, .start, .stop, .pause, .@"resume", .drop => return self.refuse(.invalid_input),
            },
            .network => |n| switch (n) {
                .list_hosts => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return self.refuse(.unknown_computer);
                    // Hosts seen and denied are the network boundary's, which lands with a later
                    // feature: until then a computer reaches no host, and none is seen or denied.
                    self.reply.* = .{ .read = .{ .network_list_hosts = .{ .allowed = st.computers.items[i].hosts, .seen = .{}, .denied = .{} } } };
                    return .reply;
                },
                .set_mode, .allow_host, .revoke_host => return self.refuse(.invalid_input),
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
                .add, .attach, .detach, .delete => return self.refuse(.invalid_input),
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
                .create, .restore, .fork => return self.refuse(.invalid_input),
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
                .approve, .deny => return self.refuse(.invalid_input),
            },
            .ports => |p| switch (p) {
                .list => |f| {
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
                .open, .close => return self.refuse(.invalid_input),
            },
            .record => |r| switch (r) {
                .query => |q| return self.recordQuery(&q),
                .head => |h| {
                    const scope = self.recording.existingScope(@backingInt(h.computer)) orelse {
                        if (indexOf(&st.computers, h.computer) == null) return self.refuse(.unknown_computer);
                        return self.refuse(.record_behind);
                    };
                    const head = scope.head() orelse return self.refuse(.record_behind);
                    self.reply.* = .{ .read = .{ .record_head = .{ .seq = head.seq, .hash = head.hash, .time_ns = lineTime(scope.last_line) } } };
                    return .reply;
                },
                .verify => |v| {
                    const scope = self.recording.existingScope(@backingInt(v.computer)) orelse return self.refuse(.unknown_computer);
                    const rep = recorder.verify(self.gpa, scope.dirZ(), scope.computer) catch |err| switch (err) {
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
        errdefer out.deinit(self.gpa);
        _ = recorder.query(self.gpa, scope.dirZ(), q, &out) catch |err| {
            out.deinit(self.gpa);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Damaged, error.ReadFailed, error.NameTooLong => .{ .refused = .log_damaged },
                error.VersionUnsupported => .{ .refused = .version_unsupported },
            };
        };
        return .{ .text = try out.toOwnedSlice(self.gpa) };
    }

    /// Text that leaves the engine is checked once more for a secret's value: the record never
    /// holds one, and if a bug ever put one there it is refused here rather than handed out.
    fn leaksSecret(self: *const Engine, text: []const u8) bool {
        return self.vault.appearsIn(text);
    }

    fn recordQuery(self: *Engine, q: *const api.RecordQuery) error{OutOfMemory}!Answered {
        const scope = self.recording.existingScope(@backingInt(q.computer)) orelse {
            if (indexOf(&self.store.state.computers, q.computer) == null) return self.refuse(.unknown_computer);
            self.reply.* = .{ .read = .{ .record_query = .{ .lines = .{}, .next_seq = null } } };
            return .reply;
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        const page = recorder.query(self.gpa, scope.dirZ(), .{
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
            .byte_budget = chunk_size,
        }, &out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => return self.refuse(.log_damaged),
            error.VersionUnsupported => return self.refuse(.version_unsupported),
        };
        if (self.leaksSecret(out.items)) return self.refuse(.not_allowed);
        if (page.lines == 0 and page.next_seq != null) return self.refuse(.source_full);
        self.reply.* = .{
            .read = .{
                .record_query = .{
                    .lines = api.Text(chunk_size).init(out.items) catch |err| switch (err) {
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
                .created_at_ns = json.parseRfc3339(m.time) orelse 0,
                .trigger = .asked,
                .label = labelOf(&p.lines[m.index]),
                .parent = if (i == 0) null else @fromBackingInt(p.marks[i - 1].checkpoint),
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

    fn findReceipt(self: *Engine, arena: std.mem.Allocator, id: api.ReceiptId) error{OutOfMemory}!?Found {
        for (self.recording.computers.keys()) |computer| {
            const p = switch (try self.parsedRecord(arena, @fromBackingInt(computer))) {
                .refused => continue,
                .ok => |p| p,
            };
            if (receipts.receiptEndingAt(p.name, p.lines, p.marks, @backingInt(id))) |r| {
                return .{ .parsed = p, .receipt = r, .computer = @fromBackingInt(computer) };
            } else |err| switch (err) {
                error.UnknownReceipt, error.UnknownCheckpoint => self.gpa.free(p.text),
            }
        }
        return null;
    }

    fn receiptGet(self: *Engine, g: *const api.ReceiptGet) error{OutOfMemory}!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        switch (g.*) {
            .by_id => |id| {
                const found = (try self.findReceipt(arena, id)) orelse return self.refuse(.unknown_receipt);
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
            out.facts.append(.{ .kind = kind, .text = api.Text(512).init(text[0..@min(text.len, 512)]) catch |err| switch (err) {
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
            out.facts.append(.{ .kind = .gap, .text = api.Text(512).init(note) catch |err| switch (err) {
                error.TooLong => .{},
            } }) catch |err| switch (err) {
                error.Full => {},
            };
        }
        if (receipts.agentSummary(r)) |s| {
            out.unverified_summary = api.Text(8192).init(s[0..@min(s.len, 8192)]) catch |err| switch (err) {
                error.TooLong => null,
            };
        }
        var check: std.Io.Writer.Allocating = .init(arena);
        var jw: json.Stringify = .{ .writer = &check.writer };
        json.write(&jw, api.Receipt, out) catch return error.OutOfMemory;
        if (self.leaksSecret(check.written())) return self.refuse(.not_allowed);
        return .reply;
    }

    fn receiptExport(self: *Engine, e: *const api.ReceiptExport) error{OutOfMemory}!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const dest: ?[]const u8 = if (e.dest_path) |*d| d.slice() else null;
        switch (e.format) {
            .bundle => if (dest == null) return self.refuse(.invalid_input),
            .markdown, .jsonl => {},
        }
        const found = (try self.findReceipt(arena, e.receipt)) orelse return self.refuse(.unknown_receipt);
        defer self.gpa.free(found.parsed.text);
        const r = &found.receipt;
        switch (e.format) {
            .markdown, .jsonl => {
                const fmt: receipts.Format = switch (e.format) {
                    .markdown => .markdown,
                    .jsonl, .bundle => .jsonl,
                };
                const text = try receipts.render(arena, r, fmt, e.include_record, e.include_diffs);
                if (self.leaksSecret(text)) return self.refuse(.not_allowed);
                const path = dest orelse return .{ .text_chunks = try self.gpa.dupe(u8, text) };
                const split = std.fs.path.dirname(path) orelse ".";
                writeExportFile(split, std.fs.path.basename(path), text) catch |err| switch (err) {
                    error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                };
            },
            .bundle => {
                const b = try receipts.bundle(arena, r);
                for ([_][]const u8{ b.receipt_md, b.record_jsonl, b.diffs_json }) |t| {
                    if (self.leaksSecret(t)) return self.refuse(.not_allowed);
                }
                const dir = dest.?;
                var dir_buf: sys.PathBuf = undefined;
                const dz = sys.pathZ(&dir_buf, "{s}", .{dir}) catch return self.refuse(.invalid_input);
                sys.mkdirPrivate(dz) catch return self.refuse(.write_failed);
                for ([_][2][]const u8{ .{ "receipt.md", b.receipt_md }, .{ "record.jsonl", b.record_jsonl }, .{ "diffs.json", b.diffs_json } }) |f| {
                    writeExportFile(dir, f[0], f[1]) catch |err| switch (err) {
                        error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                    };
                }
            },
        }
        self.reply.* = .{ .read = .{ .receipts_export = .{ .written = e.dest_path.? } } };
        return .reply;
    }
};

const chunk_size = @FieldType(api.StateChunk, "bytes").capacity;

/// Writes one exported file, as the user who runs the engine, only that user may read it.
fn writeExportFile(dir: []const u8, name: []const u8, text: []const u8) (sys.WriteError || error{NameTooLong})!void {
    var buf: sys.PathBuf = undefined;
    try sys.writeFileAtomic(try sys.pathZ(&buf, "{s}", .{dir}), name, text);
}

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
    const ended = json.parseRfc3339(r.to_time) orelse 0;
    const started = if (r.from_time) |t| json.parseRfc3339(t) orelse ended else if (r.lines.len > 0) json.parseRfc3339(r.lines[0].time) orelse ended else ended;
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
        .title = api.Text(128).init(title) catch |err| switch (err) {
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

/// The time of a record line, from its `time` field.
fn lineTime(line: ?[]const u8) i64 {
    const l = line orelse return 0;
    const needle = "\"time\":\"";
    const at = std.mem.indexOf(u8, l, needle) orelse return 0;
    const rest = l[at + needle.len ..];
    if (rest.len < 30) return 0;
    return json.parseRfc3339(rest[0..30]) orelse 0;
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
