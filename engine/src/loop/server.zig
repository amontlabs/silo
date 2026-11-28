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
const answers = @import("answers");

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
    wire: *api.Call,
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
        self.wire = try gpa.create(api.Call);
        errdefer gpa.destroy(self.wire);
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
        std.crypto.secureZero(u8, std.mem.asBytes(self.wire));
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self.chunk);
        self.gpa.destroy(self.batch);
        self.gpa.destroy(self.outputs);
        self.gpa.destroy(self.wire);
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
        var frame: input.Frame = .{ .origin = self.opts.origin, .header = msg.header, .body = msg.body };
        // A secret's value is taken out of `secrets.add` before the core sees the call, and kept
        // here until the core has accepted the secret.
        var secret: api.SecretValue = .{};
        defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
        var adds_secret = false;
        const is_request = switch (msg.header.kind) {
            .request => true,
            .register => false,
            .hello, .welcome, .registered, .reply, .read, .state, .follow, .events, .resync, .error_msg => false,
        };
        if (is_request) {
            defer std.crypto.secureZero(u8, std.mem.asBytes(self.wire));
            if (api.decodeAll(api.Call, msg.body, self.wire)) |_| {
                switch (self.wire.*) {
                    .secrets => |*s| switch (s.*) {
                        .add => |*a| {
                            secret = a.value;
                            a.value = .{};
                            adds_secret = true;
                            const stripped = api.encodeToBuffer(api.Call, self.wire, self.body_buf) catch |err| switch (err) {
                                error.NoSpace => return self.replyRefused(c, msg, .invalid_input),
                            };
                            frame.body = stripped;
                            frame.header.body_size = @intCast(stripped.len);
                            frame.header.body_crc = api.crc32c(stripped);
                        },
                        .list, .attach, .detach, .delete => {},
                    },
                    .engine, .computers, .network, .checkpoints, .links, .ports, .record, .receipts => {},
                }
            } else |err| switch (err) {
                // Validation names the failure below.
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => {},
            }
        }
        defer std.crypto.secureZero(u8, self.body_buf);
        const raw: input.Raw = .{ .frame = frame };
        const in = input.validate(&raw) catch |err| return self.replyRefused(c, msg, input.refusal(err));
        try self.applyInput(&in);
        const core_answer = self.outputs.answer orelse return;
        switch (core_answer) {
            .registered => |id| {
                const body: api.Registered = .{ .session = id };
                socket.sendMessage(c.fd, self.out_buf, .registered, @backingInt(id), 0, &body) catch self.closeConn(c);
            },
            .reply => |reply| {
                if (adds_secret) switch (reply) {
                    .accepted => |a| if (a.secret) |id| {
                        self.vault.put(id, secret.slice()) catch |err| switch (err) {
                            error.Full, error.TooLong => return self.replyRefused(c, msg, .table_full),
                        };
                    },
                    .refused => {},
                };
                socket.sendMessage(c.fd, self.out_buf, .reply, msg.header.session, msg.header.number, &reply) catch self.closeConn(c);
            },
        }
        try self.publish();
    }

    fn replyRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        const reply: api.Reply = .{ .refused = code };
        socket.sendMessage(c.fd, self.out_buf, .reply, msg.header.session, msg.header.number, &reply) catch self.closeConn(c);
    }

    /// Applies one validated input and, when it changed the state, makes it durable: its slot,
    /// then its record lines, both flushed. Nothing it produced has left the engine yet.
    fn applyInput(self: *Engine, in: *const input.Input) RunError!void {
        core.apply(self.store.state, in, self.outputs) catch |err| switch (err) {
            error.CountersExhausted => return error.CountersExhausted,
        };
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

    const Answer = union(enum) {
        bytes: []u8,
        refused: api.ErrorCode,
    };

    fn read(self: *Engine, c: *Conn, msg: *const socket.Message) RunError!void {
        var call_value: api.Call = undefined;
        api.decodeAll(api.Call, msg.body, &call_value) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.replyRefused(c, msg, .invalid_input),
        };
        const got = self.answer(&call_value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        switch (got) {
            .refused => |code| self.replyRefused(c, msg, code),
            .bytes => |bytes| {
                defer self.gpa.free(bytes);
                self.sendChunks(c, msg, bytes);
            },
        }
    }

    fn sendChunks(self: *Engine, c: *Conn, msg: *const socket.Message, bytes: []const u8) void {
        const size = answers.chunk_size;
        const count = @max(1, (bytes.len + size - 1) / size);
        if (count > std.math.maxInt(u16)) return self.replyRefused(c, msg, .source_full);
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

    fn encoded(self: *Engine, comptime T: type, value: *const T) error{OutOfMemory}!Answer {
        const buf = try self.gpa.alloc(u8, comptime api.maxEncodedSize(T));
        const bytes = api.encodeToBuffer(T, value, buf) catch |err| switch (err) {
            error.NoSpace => {
                self.gpa.free(buf);
                return .{ .refused = .invalid_state };
            },
        };
        return .{ .bytes = try shrink(self.gpa, buf, bytes.len) };
    }

    fn shrink(gpa: std.mem.Allocator, buf: []u8, len: usize) error{OutOfMemory}![]u8 {
        const out = try gpa.dupe(u8, buf[0..len]);
        gpa.free(buf);
        return out;
    }

    fn answer(self: *Engine, call_value: *const api.Call) error{OutOfMemory}!Answer {
        const st = self.store.state;
        switch (call_value.*) {
            .engine => |e| switch (e) {
                .status => {
                    const s: answers.Status = .{
                        .version = api.version,
                        .history = st.history,
                        .last_event = st.lastEvent(),
                        .last_input = st.last_input,
                        .save = self.store.save,
                        .replayed = self.store.replayed,
                        .dropped_torn_tail = self.store.dropped_torn_tail,
                        .sessions = st.sessions.len,
                        .computers = st.computers.len,
                        .secrets = st.secrets.len,
                        .secret_values_held = @intCast(self.vault.count()),
                        .operations = st.operations.len,
                        .effects = st.effects.len,
                        .links = st.links.len,
                        .ports = st.ports.len,
                        .driver_unavailable = if (self.opts.driver.unavailable) |u| u.* else 0,
                    };
                    return self.encoded(answers.Status, &s);
                },
                .snapshot => {
                    self.projection.fill(st);
                    return self.encoded(answers.Snapshot, self.projection);
                },
                // A stream is asked for with a `follow` message.
                .follow => return .{ .refused = .invalid_input },
            },
            .computers => |cc| switch (cc) {
                .list => return self.encoded(answers.Computers, &st.computers),
                .get => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return .{ .refused = .unknown_computer };
                    return self.encoded(answers.Computer, &st.computers.items[i]);
                },
                .ssh_info => |r| {
                    if (indexOf(&st.computers, r.computer) == null) return .{ .refused = .unknown_computer };
                    // The helper that runs the computer and its SSH lands with a later feature.
                    return .{ .refused = .not_supported_in_mvp };
                },
                .setup, .start, .stop, .pause, .@"resume", .drop => return .{ .refused = .invalid_input },
            },
            .network => |n| switch (n) {
                .list_hosts => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return .{ .refused = .unknown_computer };
                    return self.encoded(answers.Hosts, &st.computers.items[i].hosts);
                },
                .set_mode, .allow_host, .revoke_host => return .{ .refused = .invalid_input },
            },
            .secrets => |s| switch (s) {
                .list => {
                    const out: answers.Secrets = .{ .secrets = st.secrets, .attachments = st.attachments };
                    return self.encoded(answers.Secrets, &out);
                },
                .add, .attach, .detach, .delete => return .{ .refused = .invalid_input },
            },
            .checkpoints => |cp| switch (cp) {
                .list => |r| return self.checkpointList(r.computer),
                .diff => |d| {
                    if (indexOf(&st.computers, d.computer) == null) return .{ .refused = .unknown_computer };
                    const next = st.next.checkpoint;
                    for ([_]api.CheckpointId{ d.from, d.to }) |id| {
                        if (@backingInt(id) == 0 or @backingInt(id) >= next) return .{ .refused = .unknown_checkpoint };
                    }
                    // Diffs come from the checkpoint driver, which lands with a later feature.
                    return .{ .refused = .not_supported_in_mvp };
                },
                .create, .restore, .fork => return .{ .refused = .invalid_input },
            },
            .links => |l| switch (l) {
                .list_pending => return self.encoded(answers.Links, &st.links),
                .approve, .deny => return .{ .refused = .invalid_input },
            },
            .ports => |p| switch (p) {
                .list => |f| {
                    var out: answers.Ports = .{};
                    for (st.ports.constSlice()) |row| {
                        if (f.computer) |id| if (row.computer != id) continue;
                        out.append(row) catch break;
                    }
                    return self.encoded(answers.Ports, &out);
                },
                .open, .close => return .{ .refused = .invalid_input },
            },
            .record => |r| switch (r) {
                .query => |q| return self.recordQuery(&q),
                .head => |h| {
                    const scope = self.recording.existingScope(@backingInt(h.computer)) orelse {
                        if (indexOf(&st.computers, h.computer) == null) return .{ .refused = .unknown_computer };
                        const none: answers.Head = null;
                        return self.encoded(answers.Head, &none);
                    };
                    const head: answers.Head = if (scope.head()) |hd| .{ .seq = hd.seq, .hash = hd.hash, .segment = hd.segment } else null;
                    return self.encoded(answers.Head, &head);
                },
                .verify => |v| {
                    const scope = self.recording.existingScope(@backingInt(v.computer)) orelse return .{ .refused = .unknown_computer };
                    const rep = recorder.verify(self.gpa, scope.dirZ(), scope.computer) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.ReadFailed, error.NameTooLong => return .{ .refused = .log_damaged },
                    };
                    const out: answers.Verify = .{
                        .outcome = switch (rep.outcome) {
                            .intact => .intact,
                            .damaged => .damaged,
                            .version_unsupported => .version_unsupported,
                            .torn_tail => .torn_tail,
                        },
                        .segments = rep.segments,
                        .lines = rep.lines,
                        .head = if (rep.head) |hd| .{ .seq = hd.seq, .hash = hd.hash, .segment = hd.segment } else null,
                        .bad_segment = rep.bad_segment,
                        .bad_offset = rep.bad_offset,
                    };
                    return self.encoded(answers.Verify, &out);
                },
            },
            .receipts => |rc| switch (rc) {
                .list => |l| return self.receiptsList(&l),
                .get => |g| return self.receiptGet(&g),
                .@"export" => |e| return self.receiptExport(&e),
            },
        }
    }

    /// Every stored line of a computer's record, as text. `null` for a computer the engine never had.
    fn scopeLines(self: *Engine, computer: api.ComputerId, q: recorder.Query) error{OutOfMemory}!union(enum) { text: []u8, refused: api.ErrorCode } {
        const scope = self.recording.existingScope(@backingInt(computer)) orelse {
            if (indexOf(&self.store.state.computers, computer) == null) return .{ .refused = .unknown_computer };
            return .{ .text = try self.gpa.alloc(u8, 0) };
        };
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        _ = recorder.query(self.gpa, scope.dirZ(), q, &out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => {
                out.deinit(self.gpa);
                return .{ .refused = .log_damaged };
            },
            error.VersionUnsupported => {
                out.deinit(self.gpa);
                return .{ .refused = .version_unsupported };
            },
        };
        if (out.items.len > answers.answer_size_max) {
            out.deinit(self.gpa);
            return .{ .refused = .source_full };
        }
        return .{ .text = try out.toOwnedSlice(self.gpa) };
    }

    /// Text that leaves the engine is checked once more for a secret's value: the record never
    /// holds one, and if a bug ever put one there it is refused here rather than handed out.
    fn checkedText(self: *Engine, text: []u8) Answer {
        if (self.vault.appearsIn(text)) {
            std.crypto.secureZero(u8, text);
            self.gpa.free(text);
            return .{ .refused = .not_allowed };
        }
        return .{ .bytes = text };
    }

    fn recordQuery(self: *Engine, q: *const api.RecordQuery) error{OutOfMemory}!Answer {
        return switch (try self.scopeLines(q.computer, .{ .since_ns = q.since_ns, .until_ns = q.until_ns, .limit = q.limit })) {
            .refused => |code| .{ .refused = code },
            .text => |t| self.checkedText(t),
        };
    }

    fn checkpointList(self: *Engine, computer: api.ComputerId) error{OutOfMemory}!Answer {
        const text = switch (try self.scopeLines(computer, .{})) {
            .refused => |code| return .{ .refused = code },
            .text => |t| t,
        };
        defer self.gpa.free(text);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const lines = receipts.parseLines(arena.allocator(), text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return .{ .refused = .log_damaged },
        };
        const out = try self.gpa.create(answers.Checkpoints);
        defer self.gpa.destroy(out);
        out.len = 0;
        for (lines) |*l| {
            if (!l.is_fact or !std.mem.eql(u8, l.kind, "computer_checkpoint")) continue;
            if (!takenMark(l)) continue;
            const cp = receipts.intField(l.object, "checkpoint") orelse continue;
            const label: ?api.Label = if (receipts.strField(l.object, "label")) |s| api.Label.init(s) catch |err| switch (err) {
                error.TooLong => null,
            } else null;
            out.append(.{ .checkpoint = @fromBackingInt(cp), .label = label, .time_ns = json.parseRfc3339(l.time) orelse 0 }) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return self.encoded(answers.Checkpoints, out);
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

    fn jsonAnswer(self: *Engine, arena: std.mem.Allocator, comptime f: anytype, args: anytype) error{OutOfMemory}!Answer {
        var aw: std.Io.Writer.Allocating = .init(arena);
        var jw: json.Stringify = .{ .writer = &aw.writer };
        @call(.auto, f, .{&jw} ++ args) catch |err| return switch (err) {
            else => error.OutOfMemory,
        };
        return self.checkedText(try self.gpa.dupe(u8, aw.written()));
    }

    fn receiptsList(self: *Engine, l: *const api.ReceiptsList) error{OutOfMemory}!Answer {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const p = switch (try self.parsedRecord(arena.allocator(), l.computer)) {
            .refused => |code| return .{ .refused = code },
            .ok => |p| p,
        };
        defer self.gpa.free(p.text);
        return self.jsonAnswer(arena.allocator(), receipts.writeList, .{ p.name, p.marks, l.since_ns, l.until_ns });
    }

    fn findReceipt(self: *Engine, arena: std.mem.Allocator, id: api.ReceiptId) error{OutOfMemory}!union(enum) { ok: struct { parsed: Parsed, receipt: receipts.Receipt }, refused: api.ErrorCode } {
        for (self.recording.computers.keys()) |computer| {
            const p = switch (try self.parsedRecord(arena, @fromBackingInt(computer))) {
                .refused => continue,
                .ok => |p| p,
            };
            if (receipts.receiptEndingAt(p.name, p.lines, p.marks, @backingInt(id))) |r| {
                return .{ .ok = .{ .parsed = p, .receipt = r } };
            } else |err| switch (err) {
                error.UnknownReceipt, error.UnknownCheckpoint => self.gpa.free(p.text),
            }
        }
        return .{ .refused = .unknown_receipt };
    }

    fn writeReceipt(jw: *json.Stringify, arena: std.mem.Allocator, r: *const receipts.Receipt) (json.Error || error{OutOfMemory})!void {
        try receipts.writeReceiptJson(arena, jw, r);
    }

    fn receiptGet(self: *Engine, g: *const api.ReceiptGet) error{OutOfMemory}!Answer {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        switch (g.*) {
            .by_id => |id| {
                const found = switch (try self.findReceipt(arena, id)) {
                    .refused => |code| return .{ .refused = code },
                    .ok => |f| f,
                };
                defer self.gpa.free(found.parsed.text);
                return self.jsonAnswer(arena, writeReceipt, .{ arena, &found.receipt });
            },
            .between => |b| {
                const p = switch (try self.parsedRecord(arena, b.computer)) {
                    .refused => |code| return .{ .refused = code },
                    .ok => |p| p,
                };
                defer self.gpa.free(p.text);
                const r = receipts.receiptBetween(p.name, p.lines, p.marks, @backingInt(b.from), @backingInt(b.to)) catch |err| switch (err) {
                    error.UnknownCheckpoint, error.UnknownReceipt => return .{ .refused = .unknown_checkpoint },
                };
                return self.jsonAnswer(arena, writeReceipt, .{ arena, &r });
            },
        }
    }

    fn receiptExport(self: *Engine, e: *const api.ReceiptExport) error{OutOfMemory}!Answer {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const found = switch (try self.findReceipt(arena, e.receipt)) {
            .refused => |code| return .{ .refused = code },
            .ok => |f| f,
        };
        defer self.gpa.free(found.parsed.text);
        const text: []u8 = switch (e.format) {
            .markdown => try self.gpa.dupe(u8, try receipts.render(arena, &found.receipt, .markdown, e.include_record, e.include_diffs)),
            .jsonl => try self.gpa.dupe(u8, try receipts.render(arena, &found.receipt, .jsonl, e.include_record, e.include_diffs)),
            .bundle => blk: {
                const b = try receipts.bundle(arena, &found.receipt);
                const wire: answers.Bundle = .{ .receipt_md = b.receipt_md, .record_jsonl = b.record_jsonl, .diffs_json = b.diffs_json };
                break :blk try wire.encode(self.gpa);
            },
        };
        return self.checkedText(text);
    }
};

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
