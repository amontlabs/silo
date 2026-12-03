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
pub const inputs = @import("inputs.zig");
pub const runtime = @import("runtime.zig");
pub const receipt_index = @import("receipt_index.zig");
pub const record_server = @import("record_server.zig");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const socket = io.socket;
const json = io.json;

pub const conns_max = 64;
/// The most connections that follow at once. The others are kept for callers: followers, however
/// many and however idle, never keep a call out.
pub const followers_max = conns_max - 8;

/// Decides whether a connection may call, from the kernel's word on its peer. It reads nothing
/// from the connection. By default the peer must be the user the engine runs as.
pub const PeerAuth = struct {
    /// The user a peer must be; the engine's own user when null.
    expected_uid: ?sys.Uid = null,
    /// For tests that change who may call while the engine runs: asked first, and the peer is
    /// refused when it says no. The check of the user above runs after it all the same.
    test_gate: ?*const std.atomic.Value(bool) = null,
    /// For tests: who every peer is recorded as, in place of what the kernel and its code say,
    /// so that what a test's record holds does not hang on where its program was built.
    test_identity: ?*const io.peer_auth.Identity = null,
    /// For tests: a value mixed into every audit token read of a peer, so a test can make the
    /// peer another process between its `hello` and a later message, as an `exec` would.
    test_token_shift: ?*const std.atomic.Value(u32) = null,

    pub fn allows(self: PeerAuth, ops: *const sys.Sys, fd: sys.Fd) bool {
        if (self.test_gate) |gate| if (!gate.load(.acquire)) return false;
        return socket.peerIs(fd, self.expected_uid orelse ops.geteuid());
    }

    /// The audit token of the peer of `fd`, read now from the kernel. Off a Mac the kernel gives
    /// none: every peer has the same empty token there, and the nonce alone binds a message to
    /// the connection that was welcomed. On a Mac, a token the kernel does not give is none.
    pub fn token(self: PeerAuth, fd: sys.Fd) ?io.peer_auth.AuditToken {
        var t: io.peer_auth.AuditToken = if (comptime sys.is_darwin)
            io.peer_auth.peerToken(fd) orelse return null
        else
            @splat(0);
        if (self.test_token_shift) |shift| t[5] ^= shift.load(.acquire);
        return t;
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
    /// Where the values of secrets are kept across restarts (`secret-values-v2`): the Mac's
    /// Keychain, which only `silo-engine` gives, or, when null, a Keychain in the engine's memory
    /// that lives as long as it does. So no test ever reaches the Keychain of the Mac it runs on.
    keychain: ?*const io.keychain.Keychain = null,
};

pub const StartError = runtime.OpenError || error{ ListenFailed, OutOfMemory, OpenFailed };
pub const RunError = error{ WriteFailed, CountersExhausted, OutOfMemory, Crashed, WaitFailed, ClockFailed, DataDirectoryGone, ReadFailed };

/// The loop's counts. The loop alone writes them, and a test reads them from another thread
/// while the loop runs: each is an atomic value, so a plain read of one does not compile.
pub const Stats = struct {
    accepted: Count = .init(0),
    refused_peers: Count = .init(0),
    /// Bytes read from connections, all of them after their peer was checked.
    bytes_read: Count = .init(0),
    closed_bad_frames: Count = .init(0),
    closed_slow: Count = .init(0),
    closed_idle: Count = .init(0),
    /// Followers closed to make room for a newer one, past `followers_max`.
    closed_followers: Count = .init(0),
    /// Connections closed because the engine had no memory for them: their frames, when it took
    /// them, a read's answer, or bytes to send. Their clients connect again, send the read
    /// again, or follow again.
    closed_out_of_memory: Count = .init(0),
    /// Results of effects the engine answers itself that the sink had no place for. It keeps
    /// one for every operation under way, so this stays 0.
    results_refused: Count = .init(0),
    /// Newcomers refused with `engine_unreachable`: every place was taken by a connection
    /// owed answers, sending a frame or following, none of which is closed to make room.
    refused_full: Count = .init(0),
    /// Connections that could not be taken: the process had no descriptor left, or `accept`
    /// failed. Each pauses taking connections for `accept_pause_ms`.
    accepts_failed: Count = .init(0),
    /// Turns of the loop, each one wait: a loop that does not wait turns without end.
    turns: Count = .init(0),

    pub const Count = std.atomic.Value(u64);
    pub const Field = std.meta.FieldEnum(Stats);
    /// Every count at one time, each read atomically, as plain numbers.
    pub const Snapshot = std.EnumArray(Field, u64);

    fn add(stats: *Stats, comptime field: Field, n: u64) void {
        _ = @field(stats, @tagName(field)).fetchAdd(n, .release);
    }

    /// One count, read atomically from any thread.
    pub fn load(stats: *const Stats, comptime field: Field) u64 {
        return @field(stats, @tagName(field)).load(.acquire);
    }

    /// Every count, each read atomically from any thread.
    pub fn snapshot(stats: *const Stats) Snapshot {
        var out: Snapshot = undefined;
        inline for (comptime std.enums.values(Field)) |field| out.set(field, stats.load(field));
        return out;
    }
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
    /// When the connection last moved bytes, either way: a frame came in, or its peer took bytes
    /// sent to it.
    last_active_ns: u64 = 0,
    /// Bytes waiting to be sent, from `out_pos`.
    out: std.ArrayList(u8) = .empty,
    out_pos: usize = 0,
    /// The peer ended its side between two frames while answers were still waiting: nothing more
    /// is read, what is waiting is sent, and then the connection is closed.
    draining: bool = false,
    /// Whether the engine's record says who the peer is yet: read when it first registers or
    /// calls, never for a connection that only reads or follows.
    caller_recorded: bool = false,
    /// The nonce the connection's `welcome` gave, and the peer's audit token read before it was
    /// sent: every later message echoes the one and comes from the other.
    challenge: ?io.peer_auth.Challenge = null,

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
    /// The data, the state, the vault and the record, and the order every input goes through.
    rt: runtime.Runtime,
    sink: drivers.Sink = .{},
    wake: sys.Wake,
    listen_fd: sys.Fd,
    conns: [conns_max]Conn = @splat(.{}),
    /// `{data}/run/record.sock`, where the helpers send their computers' lines, which never
    /// reach the core.
    records: *record_server.Server,
    stop_requested: std.atomic.Value(bool) = .init(false),
    stats: Stats = .{},
    next_clock_ns: u64,
    /// The machine's awake time as the loop last read it: when a connection last moved bytes.
    now_ns: u64 = 0,
    /// While set, the listening socket is not waited on, until this awake time: a connection
    /// that could not be taken stays waiting, and would wake the loop again at once.
    accept_paused_until: ?u64 = null,
    // Buffers, made once at start.
    out_buf: *socket.FrameBuf,
    read_request: *api.Read,
    reply: *api.ReplyBody,
    batch: *core.events.Batch,
    chunk: *api.StateChunk,
    projection: *core.projection.Projection,
    /// What the engine knows of each computer's record to answer reads of its checkpoints and
    /// receipts, by computer: made at the first such read, and kept up to the record's last line.
    indexes: std.AutoHashMapUnmanaged(u64, *receipt_index.Index) = .empty,

    /// Opens the data directory, loads and replays the state, and listens on the socket.
    pub fn start(gpa: std.mem.Allocator, opts: Options) StartError!*Engine {
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.opts = opts;
        self.ops = opts.ops;
        try self.rt.open(gpa, opts.ops, .{ .data = opts.data, .save_every = opts.save_every, .crash_after_flushes = opts.crash_after_flushes, .keychain = opts.keychain });
        errdefer self.rt.close(.crash);
        self.wake = try sys.Wake.init();
        errdefer self.wake.deinit();
        self.sink = .{};
        self.sink.wake = &self.wake;
        opts.driver.attach(&self.sink);
        errdefer opts.driver.attach(null);
        // The sink keeps the exits of the computers the engine holds from the start: a driver
        // that watches helpers from the view sees one gone before the loop's first turn.
        self.tellSinkLive();
        opts.driver.setView(self.engineView());
        errdefer opts.driver.setView(null);
        self.conns = @splat(.{});
        self.stop_requested = .init(false);
        self.stats = .{};
        self.next_clock_ns = 0;
        self.now_ns = 0;
        self.accept_paused_until = null;
        self.indexes = .empty;

        self.out_buf = try gpa.create(socket.FrameBuf);
        errdefer gpa.destroy(self.out_buf);
        self.read_request = try gpa.create(api.Read);
        errdefer gpa.destroy(self.read_request);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        self.batch = try gpa.create(core.events.Batch);
        errdefer gpa.destroy(self.batch);
        self.chunk = try gpa.create(api.StateChunk);
        errdefer gpa.destroy(self.chunk);
        self.projection = try gpa.create(core.projection.Projection);
        errdefer gpa.destroy(self.projection);

        var sock_buf: sys.PathBuf = undefined;
        const sock = self.rt.dir.socketPath(&sock_buf) catch |err| switch (err) {
            error.NameTooLong => return error.SocketPathTooLong,
        };
        self.listen_fd = socket.listen(sock) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.ListenFailed => return error.ListenFailed,
        };
        // An engine that does not start leaves no socket a caller would find and be refused on.
        errdefer socket.removeSocketFile(sock) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        errdefer socket.close(self.listen_fd);
        socket.setNonBlocking(self.listen_fd) catch |err| switch (err) {
            // A listening socket that waits would hold up the loop on every caller.
            error.NonBlockingFailed => return error.ListenFailed,
        };
        var record_buf: sys.PathBuf = undefined;
        const record_sock = self.rt.dir.recordSocketPath(&record_buf) catch |err| switch (err) {
            error.NameTooLong => return error.SocketPathTooLong,
        };
        self.records = record_server.Server.open(gpa, record_sock, self.recordTarget(), opts.io_timeout_ms, opts.idle_timeout_ms) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.ListenFailed => return error.ListenFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return self;
    }

    /// Stops the engine: a clean stop saves the state; a crash, for tests, leaves the log to
    /// replay. Either way every secret value is wiped.
    pub fn deinit(self: *Engine, how: enum { clean, crash }) void {
        self.opts.driver.setView(null);
        self.opts.driver.attach(null);
        for (&self.conns) |*c| self.closeConn(c);
        var sock_buf: sys.PathBuf = undefined;
        const sock = self.rt.dir.socketPath(&sock_buf) catch |err| switch (err) {
            error.NameTooLong => @as(?[:0]const u8, null),
        };
        // A socket file left behind is removed by the next start; failing here loses nothing. It
        // is removed by path, so only while the data directory is still in place: once that was
        // moved or removed, the path may hold another engine's socket.
        if (sock) |p| if (self.rt.dir.checkInPlace()) |_| {
            socket.removeSocketFile(p) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        } else |err| switch (err) {
            error.DataDirectoryGone, error.ReadFailed => {},
        };
        socket.close(self.listen_fd);
        self.records.close();
        var record_buf: sys.PathBuf = undefined;
        const record_sock = self.rt.dir.recordSocketPath(&record_buf) catch |err| switch (err) {
            error.NameTooLong => @as(?[:0]const u8, null),
        };
        if (record_sock) |p| if (self.rt.dir.checkInPlace()) |_| {
            socket.removeSocketFile(p) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        } else |err| switch (err) {
            error.DataDirectoryGone, error.ReadFailed => {},
        };
        std.crypto.secureZero(u8, self.out_buf);
        std.crypto.secureZero(u8, std.mem.asBytes(self.read_request));
        std.crypto.secureZero(u8, std.mem.asBytes(self.reply));
        self.dropIndexes();
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self.chunk);
        self.gpa.destroy(self.batch);
        self.gpa.destroy(self.reply);
        self.gpa.destroy(self.read_request);
        self.gpa.destroy(self.out_buf);
        self.wake.deinit();
        switch (how) {
            .clean => self.rt.close(.clean),
            .crash => self.rt.close(.crash),
        }
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// What the record's server is given of the engine: each computer's counts, and the check
    /// of its peers.
    fn recordTarget(self: *Engine) record_server.Target {
        return .{ .ctx = self, .counts_fn = recordCounts, .allows_fn = recordAllows };
    }

    /// The counts of `computer`'s sources, for a computer the engine holds.
    fn recordCounts(ctx: *anyopaque, computer: u64) ?*record_server.Counts {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        const id: api.ComputerId = @fromBackingInt(computer);
        _ = indexOf(&self.rt.store.state.computers, id) orelse return null;
        const sc = self.rt.recording.countsFor(computer) catch |err| switch (err) {
            // Its record cannot be opened or read now: the source is closed, and comes again.
            else => return null,
        };
        return &sc.counts;
    }

    fn recordAllows(ctx: *anyopaque, fd: sys.Fd) bool {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        return self.opts.peer_auth.allows(self.ops, fd);
    }

    /// The awake time `now` passed for every count open: a source silent past its interval gets
    /// a silence. What it wrote is made durable and answered.
    fn tickCounts(self: *Engine, now: u64) void {
        var it = self.rt.recording.counts.iterator();
        while (it.next()) |kv| {
            kv.value_ptr.*.counts.tick(now) catch |err| switch (err) {
                // The silence is written at the next tick.
                else => continue,
            };
            self.records.flushCounts(kv.key_ptr.*, now);
        }
    }

    /// What a driver may read of the engine while it is handed an effect, on this thread.
    fn engineView(self: *Engine) drivers.EngineView {
        return .{ .ctx = self, .state_fn = viewState, .secret_value_fn = viewSecret };
    }

    fn viewState(ctx: *anyopaque) *const core.State {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        return self.rt.store.state;
    }

    /// Copies the value the vault holds of `id` into `out`, the driver's to wipe.
    fn viewSecret(ctx: *anyopaque, id: core.ids.SecretId, out: []u8) ?[]const u8 {
        const self: *Engine = @ptrCast(@alignCast(ctx));
        const value = self.rt.vault.value(id) orelse return null;
        if (value.len > out.len) return null;
        @memcpy(out[0..value.len], value);
        return out[0..value.len];
    }

    /// Frees what the engine knows of each record: a read makes it again from the record.
    fn dropIndexes(self: *Engine) void {
        var it = self.indexes.valueIterator();
        while (it.next()) |index| {
            index.*.deinit(self.gpa);
            self.gpa.destroy(index.*);
        }
        self.indexes.deinit(self.gpa);
        self.indexes = .empty;
    }

    /// Asks the loop to stop. Any thread may call it.
    pub fn requestStop(self: *Engine) void {
        self.stop_requested.store(true, .release);
        self.wake.signal();
    }

    pub fn state(self: *const Engine) *const core.State {
        return self.rt.store.state;
    }

    fn ms(n: u32) u64 {
        return @as(u64, n) * std.time.ns_per_ms;
    }

    /// Reads the machine's awake clock, and keeps what it read as the loop's time.
    fn awake(self: *Engine) sys.ClockError!u64 {
        self.now_ns = try self.ops.awakeNs();
        return self.now_ns;
    }

    /// Runs until `requestStop`, or until a write or the wait fails. Every socket is
    /// non-blocking: the loop waits only in `poll`, so no peer can hold up the others, the clock
    /// or the drivers.
    pub fn run(self: *Engine) RunError!void {
        // Effects still under way when the engine stopped are handed out again, after the sink
        // knows which computers the engine holds.
        self.tellSinkLive();
        for (self.rt.store.state.operations.constSlice()) |*op| self.issue(&op.effectRow());
        self.next_clock_ns = (try self.awake()) + ms(self.opts.clock_interval_ms);
        var fds: [conns_max + 2 + record_server.conns_max + 1]socket.PollFd = undefined;
        var owners: [conns_max + 2]?usize = undefined;
        while (!self.stop_requested.load(.acquire)) {
            self.stats.add(.turns, 1);
            while (self.sink.take()) |pending| try self.fromDriver(pending);
            try self.tickClock();
            const now = try self.awake();
            self.expireConns(now);
            self.records.expire(now);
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
                // A peer that ended its side is readable for ever: only what it is owed is sent.
                const events: i16 = if (c.draining) socket.poll_out else if (c.pending() > 0) socket.poll_in | socket.poll_out else socket.poll_in;
                fds[n] = .{ .fd = c.fd, .events = events, .revents = 0 };
                owners[n] = i;
                n += 1;
                wait_ns = @min(wait_ns, self.deadlineOf(c) -| now);
            }
            // The helpers' sockets come after the callers'.
            const callers_end = n;
            n += self.records.fillPoll(fds[n..]);
            if (self.records.deadline()) |d| wait_ns = @min(wait_ns, d -| now);
            const timeout: i32 = @intCast(@min(wait_ns / std.time.ns_per_ms + 1, 60_000));
            // A wait that fails would fail again at once, for ever: the loop stops with its name
            // instead of turning without waiting. One a signal cut short finds nothing ready.
            _ = socket.pollMany(fds[0..n], timeout) catch |err| switch (err) {
                error.PollFailed => return error.WaitFailed,
            };
            // The wait may have lasted up to a minute. Bytes sent from here on, and those for
            // what the drivers hand in at the next turn's start, are stamped with the time after it.
            _ = try self.awake();
            if (fds[0].revents != 0) self.wake.drain();
            if (fds[1].revents & socket.poll_in != 0) try self.acceptAll();
            self.records.onPoll(fds[callers_end..n], self.now_ns);
            for (fds[2..callers_end], owners[2..callers_end]) |pfd, owner| {
                if (pfd.revents == 0) continue;
                const c = &self.conns[owner.?];
                if (!c.live()) continue;
                if (pfd.revents & socket.poll_out != 0) self.flushOut(c);
                if (!c.live()) continue;
                if (c.draining) {
                    // Nothing more is read of it. A peer gone both ways, or a socket in error,
                    // takes nothing more either.
                    if (pfd.revents & (socket.poll_hup | socket.poll_err) != 0) self.closeConn(c);
                    continue;
                }
                if (pfd.revents & socket.poll_readable != 0) try self.onReadable(c);
            }
        }
    }

    /// When `c` is due to be closed for taking too long: a frame begun and not finished, or a
    /// connection that neither calls nor follows.
    fn deadlineOf(self: *const Engine, c: *const Conn) u64 {
        if (c.frame_started_ns) |t| return t + ms(self.opts.io_timeout_ms);
        // A peer that ended its side and takes nothing more of what it is owed is gone.
        if (c.draining) return c.last_active_ns + ms(self.opts.io_timeout_ms);
        if (c.follow != null) return std.math.maxInt(u64);
        return c.last_active_ns + ms(self.opts.idle_timeout_ms);
    }

    fn expireConns(self: *Engine, now: u64) void {
        for (&self.conns) |*c| {
            if (!c.live() or now < self.deadlineOf(c)) continue;
            if (c.frame_started_ns != null) self.stats.add(.closed_bad_frames, 1) else self.stats.add(.closed_idle, 1);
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
                    self.stats.add(.accepts_failed, 1);
                    self.accept_paused_until = (try self.awake()) + ms(accept_pause_ms);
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
            self.stats.add(.refused_peers, 1);
            socket.close(fd);
            return;
        }
        socket.setNonBlocking(fd) catch |err| switch (err) {
            // A connection that waits would hold up the loop: it is not taken.
            error.NonBlockingFailed => {
                self.stats.add(.accepts_failed, 1);
                socket.close(fd);
                return;
            },
        };
        switch (self.opts.origin) {
            .host => {},
            // In MVP nothing inside a computer may call: not a hello, a read, a follow, a
            // register or a request. The connection is told so and closed, unread.
            .computer => {
                const body: api.ErrorMsg = .{ .code = .not_allowed };
                const bytes = socket.encodeMessage(self.out_buf, .error_msg, 0, 0, &socket.no_nonce, &body);
                _ = socket.sendSome(fd, bytes) catch |err| switch (err) {
                    error.SendFailed => 0,
                };
                socket.close(fd);
                return;
            },
        }
        // A clock that cannot be read stops the loop: the connection it was taking goes with it.
        errdefer socket.close(fd);
        const now = try self.awake();
        // Its frames' buffer before its place: a connection the engine has no memory for closes
        // no idle one to make room.
        const in = self.gpa.create(socket.FrameBuf) catch |err| switch (err) {
            // No memory for its frames: the connection is closed, and its caller tries again.
            error.OutOfMemory => {
                self.stats.add(.closed_out_of_memory, 1);
                socket.close(fd);
                return;
            },
        };
        const slot = self.freeSlot() orelse {
            // Every place is busy: the newcomer is told the engine cannot take it, and its
            // client tries again, rather than a busy peer losing what it is owed.
            self.gpa.destroy(in);
            self.stats.add(.refused_full, 1);
            const body: api.ErrorMsg = .{ .code = .engine_unreachable };
            const bytes = socket.encodeMessage(self.out_buf, .error_msg, 0, 0, &socket.no_nonce, &body);
            _ = socket.sendSome(fd, bytes) catch |err| switch (err) {
                error.SendFailed => 0,
            };
            socket.close(fd);
            return;
        };
        slot.* = .{ .fd = fd, .in = in, .last_active_ns = now };
        self.stats.add(.accepted, 1);
    }

    /// A free connection, or one closed to make room: idle connections never keep a caller out.
    /// Only a connection that loses nothing by its close goes, the one active least recently:
    /// never a follower, one in the middle of a frame, one owed answers, or one whose peer ended
    /// its side and is owed answers (`mvp-api-v3`). With none, there is no room.
    fn freeSlot(self: *Engine) ?*Conn {
        var idlest: ?*Conn = null;
        for (&self.conns) |*c| {
            if (!c.live()) return c;
            if (c.follow != null or c.frame_started_ns != null) continue;
            if (lossOfClosing(c) > 0) continue;
            if (idlest) |best| if (c.last_active_ns >= best.last_active_ns) continue;
            idlest = c;
        }
        const c = idlest orelse return null;
        self.stats.add(.closed_idle, 1);
        self.closeConn(c);
        return c;
    }

    /// What closing `c` loses. 0: it is owed nothing and nothing from its peer waits to be read.
    /// 1: it is owed answers, or frames from its peer wait to be read: a client asks for them
    /// again. 2: its peer ended its side and is still owed answers: it cannot ask again, and a
    /// peer that stops taking them is closed by its own deadline.
    fn lossOfClosing(c: *const Conn) u2 {
        if (c.draining) return 2;
        if (c.pending() > 0 or socket.bytesWaiting(c.fd) > 0) return 1;
        return 0;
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
            self.stats.add(.closed_slow, 1);
            return self.closeConn(c);
        }
        c.out.appendSlice(self.gpa, bytes) catch |err| switch (err) {
            // Not a slow peer: the engine had no memory for its bytes.
            error.OutOfMemory => return self.closeOutOfMemory(c),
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
            // The socket's buffer took bytes: the connection is active. That is not proof its
            // peer read them, only that its buffer had room; a peer that stopped reading fills
            // it, and from then on is active no more.
            c.last_active_ns = self.now_ns;
        }
        if (c.pending() == 0) {
            c.out.clearRetainingCapacity();
            c.out_pos = 0;
            // A peer that ended its side has had all it was owed.
            if (c.draining) self.closeConn(c);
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
        self.queue(c, socket.encodeMessage(self.out_buf, kind, session, number, &socket.no_nonce, value));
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
                // The peer ended its side. Discard any partial frame and drain replies owed
                // for complete requests. The peer follows no more.
                const mid_frame = c.in_len > 0;
                if (mid_frame) self.stats.add(.closed_bad_frames, 1);
                self.wipeFrame(c);
                if (c.pending() > 0) {
                    c.draining = true;
                    c.follow = null;
                    return;
                }
                return self.closeConn(c);
            }
            self.stats.add(.bytes_read, n);
            const now = try self.awake();
            if (c.in_len == 0) c.frame_started_ns = now;
            c.in_len += n;
            c.last_active_ns = now;
            if (c.in_len < c.need) continue;
            if (c.need == api.header_size) {
                const header = api.decodeHeader(buf[0..api.header_size]) catch |err| {
                    self.stats.add(.closed_bad_frames, 1);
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
            self.stats.add(.closed_bad_frames, 1);
            std.crypto.secureZero(u8, buf[0..c.in_len]);
            return switch (api.frameVerdict(err)) {
                .close => self.closeConn(c),
                .refuse => |code| self.closeWith(c, code),
            };
        };
        if (!c.ready) return self.hello(c, &msg);
        // Every message after the welcome echoes its nonce, from the peer the welcome was sent
        // to: the token read again now is the one read before it (`who-can-call-the-engine-v2`).
        const challenge = c.challenge orelse return self.closeWith(c, .unauthenticated);
        if (!challenge.accepts(&msg.header.nonce, self.opts.peer_auth.token(c.fd))) {
            self.stats.add(.refused_peers, 1);
            return self.closeWith(c, .unauthenticated);
        }
        switch (msg.header.kind) {
            .register, .request => try self.call(c, &msg),
            .read => self.read(c, &msg),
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
        // The peer's token is read before the nonce is sent; a peer the kernel gives no token
        // of is not welcomed.
        const token = self.opts.peer_auth.token(c.fd) orelse {
            self.stats.add(.refused_peers, 1);
            return self.closeWith(c, .unauthenticated);
        };
        c.challenge = io.peer_auth.Challenge.begin(self.ops, token) catch |err| switch (err) {
            // No nonce without the system's random bytes: the peer is not welcomed.
            error.EntropyFailed => return self.closeWith(c, .engine_unreachable),
        };
        const w: api.Welcome = .{
            .version = api.version,
            .history = self.rt.store.state.history,
            .last_event = self.rt.store.state.lastEvent(),
            .nonce = if (c.challenge) |ch| ch.nonce else return,
        };
        self.send(c, .welcome, 0, 0, &w);
        c.ready = true;
    }

    // -----------------------------------------------------------------------------------------
    // Inputs
    // -----------------------------------------------------------------------------------------

    /// A register or a mutating request: the runtime seals, validates, guards and applies it,
    /// and answers the caller only once it is durable.
    fn call(self: *Engine, c: *Conn, msg: *const socket.Message) RunError!void {
        // Who calls is in the record before the first input of the connection is.
        if (!c.caller_recorded) {
            const wall = self.ops.wallNs() catch |err| switch (err) {
                error.ClockFailed => return error.ClockFailed,
            };
            var caller: io.peer_auth.Identity = undefined;
            if (self.opts.peer_auth.test_identity) |id| caller = id.* else self.ops.peerIdentity(c.fd, &caller);
            self.rt.recording.recordCaller(wall, msg.header.session, &caller) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                // No memory to write who calls: the call is not taken, and its client tries
                // again.
                error.OutOfMemory => {
                    self.stats.add(.closed_out_of_memory, 1);
                    return self.closeConn(c);
                },
            };
            c.caller_recorded = true;
        }
        try self.rt.call(self.opts.origin, msg.header, msg.body, CallSink{ .engine = self, .c = c, .msg = msg });
    }

    /// What leaves the engine for a call: its answer to the connection it came on, then its
    /// events and effects.
    const CallSink = struct {
        engine: *Engine,
        c: *Conn,
        msg: *const socket.Message,

        pub fn applied(_: CallSink, _: *const core.State) void {}

        pub fn answer(s: CallSink, a: runtime.Answer) void {
            switch (a) {
                .refused => |code| s.engine.callRefused(s.c, s.msg, code),
                .registered => |id| {
                    const body: api.Registered = .{ .session = id };
                    s.engine.send(s.c, .registered, @backingInt(id), 0, &body);
                },
                .reply => |reply| {
                    s.engine.reply.* = .{ .call = reply };
                    s.engine.sendReply(s.c, s.msg);
                },
            }
        }

        pub fn publish(s: CallSink, outputs: *const core.Outputs) void {
            s.engine.publish(outputs);
        }
    };

    /// What leaves the engine for a driver's word or a tick: its events and effects.
    const DriverSink = struct {
        engine: *Engine,

        pub fn applied(_: DriverSink, _: *const core.State) void {}

        pub fn publish(s: DriverSink, outputs: *const core.Outputs) void {
            s.engine.publish(outputs);
        }
    };

    /// Refuses a request before the core sees it. The reply carries the number 0, not the
    /// request's: the core did not take the number, and the caller sends its next call with it.
    fn callRefused(self: *Engine, c: *Conn, msg: *const socket.Message, code: api.ErrorCode) void {
        self.reply.* = .{ .call = .{ .refused = code } };
        self.send(c, .reply, msg.header.session, 0, self.reply);
    }

    /// Once an input is durable and its caller answered: the events to every follower and the
    /// effects to the driver.
    fn publish(self: *Engine, outputs: *const core.Outputs) void {
        // Only the computers the engine holds keep a place for their helpers' exits.
        self.tellSinkLive();
        for (&self.conns) |*c| {
            if (c.live() and c.follow != null) self.pushEvents(c);
        }
        for (outputs.effects.constSlice()) |*row| self.issue(row);
    }

    /// Tells the sink which computers the engine holds now.
    fn tellSinkLive(self: *Engine) void {
        var held: [core.limits.computers]core.ids.ComputerId = undefined;
        const computers = self.rt.state().computers.constSlice();
        for (computers, 0..) |*c, i| held[i] = c.id;
        self.sink.setLive(held[0..computers.len]);
    }

    fn issue(self: *Engine, row: *const core.EffectRow) void {
        switch (row.effect) {
            // A secret whose value the engine does not hold, as after a restart before it is
            // added again, cannot be handed to a computer: attaching it fails by name.
            .attach_secret => |e| if (!self.rt.vault.has(e.change.secret)) {
                self.sink.complete(row, .{ .failed = .failed }) catch |err| switch (err) {
                    // The sink keeps a place for the result of every operation under way, and
                    // this effect is answered here only: its place is free.
                    error.Full => self.stats.add(.results_refused, 1),
                };
                return;
            },
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .detach_secret, .delete_secret => {},
            .create_checkpoint, .restore_checkpoint, .fork_computer, .open_link, .open_port, .close_port => {},
        }
        self.opts.driver.issue(row, &self.sink);
    }

    fn fromDriver(self: *Engine, pending: drivers.Sink.Pending) RunError!void {
        const raw: input.Raw = switch (pending) {
            .driver => |d| .{ .driver = d },
            .observation => |o| .{ .observation = o },
        };
        try self.rt.fromDriver(raw, DriverSink{ .engine = self });
    }

    fn tickClock(self: *Engine) RunError!void {
        // The core asks for the clock when a pending link is due to expire.
        if (self.rt.takeClockDue()) |due| {
            if (due < self.next_clock_ns) self.next_clock_ns = due;
        }
        const now = try self.awake();
        if (now < self.next_clock_ns) return;
        self.next_clock_ns = now + ms(self.opts.clock_interval_ms);
        try self.rt.tick(now, DriverSink{ .engine = self });
        self.tickCounts(now);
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
        // Only a connection still following after its first events counts: one told to resync,
        // or closed as too slow, takes no follower's place.
        if (c.live() and c.follow != null) self.roomForFollower(c);
    }

    /// Keeps the followers at most `followers_max`, `kept` among them: past it, one other
    /// follower is closed. One with bytes waiting, which stopped reading, goes before one with
    /// none; among those alike, the one active least recently. Its client follows again from the
    /// whole state, on a connection of its own; one that stopped reading is gone for good.
    fn roomForFollower(self: *Engine, kept: *const Conn) void {
        var followers: usize = 0;
        var victim: ?*Conn = null;
        for (&self.conns) |*o| {
            if (!o.live() or o.follow == null) continue;
            followers += 1;
            if (o == kept) continue;
            const v = victim orelse {
                victim = o;
                continue;
            };
            const stalled = o.pending() > 0;
            const v_stalled = v.pending() > 0;
            if (stalled != v_stalled) {
                if (stalled) victim = o;
            } else if (o.last_active_ns < v.last_active_ns) victim = o;
        }
        if (followers <= followers_max) return;
        self.stats.add(.closed_followers, 1);
        self.closeConn(victim.?);
    }

    /// Sends a follower every flushed event after its number, or `resync`.
    fn pushEvents(self: *Engine, c: *Conn) void {
        const st = self.rt.store.state;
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

    fn read(self: *Engine, c: *Conn, msg: *const socket.Message) void {
        defer std.crypto.secureZero(u8, std.mem.asBytes(self.read_request));
        // A mutating call sent as a read does not decode as one: it is refused, by name.
        api.decodeAll(api.Read, msg.body, self.read_request) catch |err| switch (err) {
            error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return self.readRefused(c, msg, .invalid_input),
        };
        // A read of another history would page through rows that are not this history's.
        if (self.read_request.history != self.rt.store.state.history) return self.readRefused(c, msg, .session_evicted);
        const call_value = &self.read_request.call;
        const how = self.answer(call_value) catch |err| switch (err) {
            error.OutOfMemory => return self.closeOutOfMemory(c),
        };
        switch (how) {
            .reply => self.sendReply(c, msg),
            .snapshot => {
                self.projection.fill(self.rt.store.state);
                const bytes = self.encodedAlloc(core.projection.Projection, self.projection) catch |err| switch (err) {
                    error.OutOfMemory => return self.closeOutOfMemory(c),
                };
                defer self.gpa.free(bytes);
                self.sendStateChunks(c, msg, bytes);
            },
            .text_chunks => |text| {
                defer self.gpa.free(text);
                self.sendExportChunks(c, msg, text);
            },
        }
    }

    /// A read the engine has no memory to answer: its connection is closed, and its client sends
    /// it again, as after any drop. The engine goes on: a read changes nothing, and failing one
    /// loses nothing.
    fn closeOutOfMemory(self: *Engine, c: *Conn) void {
        self.stats.add(.closed_out_of_memory, 1);
        self.closeConn(c);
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
            self.chunk.history = self.rt.store.state.history;
            self.chunk.event_seq = self.rt.store.state.lastEvent();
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
        const st = self.rt.store.state;
        switch (call_value.*) {
            .engine => |e| switch (e) {
                .status => {
                    self.reply.* = .{ .read = .{ .engine_status = .{
                        .version = api.version,
                        .history = st.history,
                        .event_seq = st.lastEvent(),
                        .recorder_acked_seq = @fromBackingInt(recording.Recording.lastEngineEvent(&self.rt.recording.engine_scope)),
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
                    for (st.computers.constSlice()) |*row| rows.append(summaryOf(row, self.opts.driver)) catch |err| switch (err) {
                        // The table holds as many computers as the list.
                        error.Full => break,
                    };
                    return .reply;
                },
                .get => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return self.refuse(.unknown_computer);
                    self.reply.* = .{ .read = .{ .computers_get = summaryOf(&st.computers.items[i], self.opts.driver) } };
                    return .reply;
                },
                .ssh_info => |r| {
                    const i = indexOf(&st.computers, r.computer) orelse return self.refuse(.unknown_computer);
                    // A driver with no SSH, or a computer whose name is no alias ssh takes.
                    const info = sshInfoOf(&st.computers.items[i], self.opts.driver) orelse return self.refuse(.not_supported_in_mvp);
                    self.reply.* = .{ .read = .{ .computers_ssh_info = info } };
                    return .reply;
                },
            },
            .network => |n| switch (n) {
                .list_hosts => |r| return self.listHosts(r.computer),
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
                        if (core.ids.raw(id) == 0 or core.ids.raw(id) >= next) return self.refuse(.unknown_checkpoint);
                    }
                    // Without the disk tap's file changes in the record, there is nothing to
                    // compare checkpoints by.
                    if (!self.opts.driver.supports_diff) return self.refuse(.not_supported_in_mvp);
                    // The paths are text of the record (`VaultGate`).
                    if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
                    return self.checkpointDiff(&d);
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
                .query => |q| {
                    if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
                    return self.recordQuery(&q);
                },
                .head => |h| {
                    const scope = if (h.computer) |id| self.rt.recording.existingScope(@backingInt(id)) orelse {
                        if (indexOf(&st.computers, id) == null) return self.refuse(.unknown_computer);
                        return self.refuse(.record_behind);
                    } else &self.rt.recording.engine_scope;
                    const head = scope.head() orelse return self.refuse(.record_behind);
                    // A scope with a head holds its last line, and the time that line was read
                    // or written with.
                    const time_ns = scope.last_time_ns orelse return self.refuse(.log_damaged);
                    self.reply.* = .{ .read = .{ .record_head = .{ .seq = head.seq, .hash = head.hash, .time_ns = time_ns } } };
                    return .reply;
                },
                .verify => |v| {
                    const scope = if (v.computer) |id|
                        self.rt.recording.existingScope(@backingInt(id)) orelse return self.refuse(.unknown_computer)
                    else
                        &self.rt.recording.engine_scope;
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
            // While a secret of the state has no value in the vault, record text is not handed
            // out: what to take out of it is not known (`VaultGate`).
            .receipts => |rc| if (!self.rt.vaultComplete()) return self.refuse(.not_allowed) else switch (rc) {
                .list => |l| return self.receiptsList(&l),
                .get => |g| return self.receiptGet(&g),
                .@"export" => |e| return self.receiptExport(&e),
            },
        }
    }

    fn vaultHolds(vault: *const secret_vault.Vault, text: []const u8) bool {
        return vault.appearsIn(text);
    }

    /// Lines that leave the engine are checked once more for a secret's value, in the text they
    /// took from outside: the record never holds one, and if a bug ever put one there it is
    /// refused here rather than handed out. The engine's own words in a line are not looked at,
    /// so a short value such as `1` never refuses a clean record.
    fn linesLeak(self: *const Engine, lines: []const receipts.Line) bool {
        return receipts.anyString(lines, &self.rt.vault, vaultHolds);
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
        const scope = if (q.computer) |id| self.rt.recording.existingScope(@backingInt(id)) orelse {
            if (indexOf(&self.rt.store.state.computers, id) == null) return self.refuse(.unknown_computer);
            self.reply.* = .{ .read = .{ .record_query = .{ .lines = .{}, .next_seq = null } } };
            return .reply;
        } else &self.rt.recording.engine_scope;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        // From the blocks that hold the page, each checked against the hashes the scope's writer
        // holds: never the record from its first line.
        const page = scope.query(self.gpa, .{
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

    /// What the engine knows of one computer's record, to answer reads of its checkpoints and
    /// receipts: its scope, null when the computer has no record yet, and the index of it.
    const Indexed = struct {
        scope: ?*const recorder.Scope,
        index: *const receipt_index.Index,
        name: []const u8,

        fn taken(p: *const Indexed) []const receipt_index.Taken {
            return p.index.taken.items;
        }

        fn parentOfTaken(p: *const Indexed, mark: receipt_index.Taken) ?receipt_index.Taken {
            const parent = mark.parent orelse return null;
            const at = p.index.takenOf(parent) orelse return null;
            return p.taken()[at];
        }
    };

    const no_record: receipt_index.Index = .{};
    const IndexedRead = union(enum) { ok: Indexed, refused: api.ErrorCode };
    const LinesRead = union(enum) { ok: []const receipts.Line, refused: api.ErrorCode };
    const LineRead = union(enum) { ok: *const receipts.Line, refused: api.ErrorCode };

    /// The index of `computer`'s record, brought up to its last line: each line is read once,
    /// whatever the number of reads. A record that does not read is said so by name.
    fn indexed(self: *Engine, arena: std.mem.Allocator, computer: api.ComputerId) error{OutOfMemory}!IndexedRead {
        var name_buf: [24]u8 = undefined;
        const name = try arena.dupe(u8, recorder.scopeName(&name_buf, @backingInt(computer)));
        const scope = self.rt.recording.existingScope(@backingInt(computer)) orelse {
            if (indexOf(&self.rt.store.state.computers, computer) == null) return .{ .refused = .unknown_computer };
            return .{ .ok = .{ .scope = null, .index = &no_record, .name = name } };
        };
        const index = self.indexes.get(@backingInt(computer)) orelse made: {
            try self.indexes.ensureUnusedCapacity(self.gpa, 1);
            const made = try self.gpa.create(receipt_index.Index);
            made.* = .{};
            self.indexes.putAssumeCapacityNoClobber(@backingInt(computer), made);
            break :made made;
        };
        index.refresh(self.gpa, scope) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => .{ .refused = .log_damaged },
            error.VersionUnsupported => .{ .refused = .version_unsupported },
        };
        if (index.unreadable) return .{ .refused = .log_damaged };
        return .{ .ok = .{ .scope = scope, .index = index, .name = name } };
    }

    /// Lines `after + 1` to `upto` of the record of `p`, read from the blocks that hold them, their
    /// text held by `loaded`.
    fn spanOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, p: *const Indexed, after: u64, upto: u64) error{OutOfMemory}!LinesRead {
        const scope = p.scope orelse return .{ .ok = &.{} };
        if (upto <= after) return .{ .ok = &.{} };
        try loaded.texts.ensureUnusedCapacity(self.gpa, 1);
        var span: SpanText = .{ .gpa = self.gpa, .upto = upto };
        defer span.text.deinit(self.gpa);
        scope.walk(self.gpa, after + 1, .{}, &span, SpanText.take) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => .{ .refused = .log_damaged },
            error.VersionUnsupported => .{ .refused = .version_unsupported },
        };
        const text = try span.text.toOwnedSlice(self.gpa);
        loaded.texts.appendAssumeCapacity(text);
        const lines = receipts.parseLines(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return .{ .refused = .log_damaged },
        };
        return .{ .ok = lines };
    }

    /// The line `at` of the record of `p`, read again and checked against its hash, its text held
    /// by `loaded`.
    fn lineAt(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, p: *const Indexed, at: recorder.Located) error{OutOfMemory}!LineRead {
        // Only a record holds a line.
        const scope = p.scope orelse return .{ .refused = .log_damaged };
        try loaded.texts.ensureUnusedCapacity(self.gpa, 1);
        const text = scope.readLine(self.gpa, at) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => .{ .refused = .log_damaged },
            error.VersionUnsupported => .{ .refused = .version_unsupported },
        };
        loaded.texts.appendAssumeCapacity(text);
        const lines = receipts.parseLines(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return .{ .refused = .log_damaged },
        };
        if (lines.len != 1) return .{ .refused = .log_damaged };
        return .{ .ok = &lines[0] };
    }

    fn checkpointList(self: *Engine, q: *const api.CheckpointsQuery) error{OutOfMemory}!Answered {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        const p = switch (try self.indexed(arena.allocator(), q.computer)) {
            .refused => |code| return self.refuse(code),
            .ok => |p| p,
        };
        self.reply.* = .{ .read = .{ .checkpoints_list = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.checkpoints_list;
        const taken = p.taken();
        for (taken, 0..) |m, i| {
            if (q.after) |a| if (m.checkpoint <= @backingInt(a)) continue;
            if (out.rows.isFull()) {
                out.next = out.rows.items[out.rows.len - 1].id;
                break;
            }
            // Only the line of each checkpoint listed is read.
            const line = switch (try self.lineAt(arena.allocator(), &loaded, &p, m.at)) {
                .refused => |code| return self.refuse(code),
                .ok => |l| l,
            };
            // A label is text from outside, recorded as it was before any secret whose value it
            // holds was added: a page that would hand one out is refused, as a page of the
            // record is.
            if (self.linesLeak(line[0..1])) return self.refuse(.not_allowed);
            out.rows.append(.{
                .id = @fromBackingInt(m.checkpoint),
                .created_at_ns = m.time_ns,
                .trigger = .asked,
                .label = labelOf(line),
                .parent = switch (parentOf(line) catch |err| switch (err) {
                    error.Damaged => return self.refuse(.log_damaged),
                }) {
                    .checkpoint => |parent| @fromBackingInt(parent),
                    .none => null,
                    // A line written before lines named their parent: the checkpoint taken
                    // before it, which is its parent unless the computer went back since.
                    .not_written => if (i == 0) null else @fromBackingInt(taken[i - 1].checkpoint),
                },
            }) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    /// The hosts a computer may reach, and those its record shows it reached and was refused.
    fn listHosts(self: *Engine, computer: api.ComputerId) error{OutOfMemory}!Answered {
        const st = self.rt.store.state;
        const i = indexOf(&st.computers, computer) orelse return self.refuse(.unknown_computer);
        // The hosts are text of the record: while a secret has no value in the vault, nothing
        // it holds is known to be free of it (`VaultGate`).
        if (!self.rt.vaultComplete()) return self.refuse(.not_allowed);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const p = switch (try self.indexed(arena.allocator(), computer)) {
            .refused => |code| return self.refuse(code),
            .ok => |p| p,
        };
        self.reply.* = .{ .read = .{ .network_list_hosts = .{ .allowed = st.computers.items[i].hosts, .seen = .{}, .denied = .{} } } };
        const out = &self.reply.read.network_list_hosts;
        for ([_]struct { *const receipt_index.Hosts, *api.List(api.Host, 64) }{ .{ &p.index.seen, &out.seen }, .{ &p.index.denied, &out.denied } }) |pair| {
            for (pair[0].items.items) |host| {
                // A host recorded before a secret whose value it holds was added: refused, as a
                // page of the record that holds it is.
                if (vaultHolds(&self.rt.vault, host)) return self.refuse(.not_allowed);
                // A name the boundary saw that is no host the API names is left out.
                const h = api.Host.init(host) catch continue;
                pair[1].append(h) catch |err| switch (err) {
                    error.Full => break,
                };
            }
        }
        return .reply;
    }

    /// The files that changed from checkpoint `d.from` to `d.to`, as the disk tap's
    /// `file_change` facts between them say, a page from row `d.after` on. The engine reads no
    /// disk: it folds the facts of the record, read a line at a time, and keeps only what each
    /// path did.
    fn checkpointDiff(self: *Engine, d: *const api.Diff) error{OutOfMemory}!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const p = switch (try self.indexed(arena, d.computer)) {
            .refused => |code| return self.refuse(code),
            .ok => |p| p,
        };
        const taken = p.taken();
        const from = taken[p.index.takenOf(@backingInt(d.from)) orelse return self.refuse(.unknown_checkpoint)];
        const to = taken[p.index.takenOf(@backingInt(d.to)) orelse return self.refuse(.unknown_checkpoint)];
        const span_pieces = switch (try self.causalPieces(arena, &p, from, to)) {
            .refused => |code| return self.refuse(code),
            .ok => |pieces| pieces,
        };
        const before_pieces = switch (try self.causalPieces(arena, &p, null, from)) {
            .refused => |code| return self.refuse(code),
            .ok => |pieces| pieces,
        };
        var fold: DiffFolder = .{ .gpa = arena, .sizes_gpa = self.gpa };
        defer fold.deinit();
        for ([_]struct { []const Piece, bool }{ .{ before_pieces, false }, .{ span_pieces, true } }) |part| {
            var src: PieceSource = .{ .engine = self, .pieces = part[0] };
            defer src.deinit();
            while (src.next() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Damaged => return self.refuse(.log_damaged),
            }) |l| {
                if (!isFileChange(l)) continue;
                if (part[1]) {
                    // A path recorded before a secret whose value it holds was added.
                    if (self.linesLeak(@as(*const [1]receipts.Line, l))) return self.refuse(.not_allowed);
                    try fold.inSpan(l);
                } else try fold.before(l);
            }
        }
        const rows = try fold.rows();
        self.reply.* = .{ .read = .{ .checkpoints_diff = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.checkpoints_diff;
        var at: usize = if (d.after) |a| @as(usize, a) else 0;
        while (at < rows.len) : (at += 1) {
            if (out.rows.isFull()) {
                out.next = std.math.cast(u32, at) orelse return self.refuse(.invalid_input);
                break;
            }
            const row = rows[at];
            out.rows.append(.{
                .path = api.Path.init(row.path) catch continue,
                .kind = row.kind,
                .size_before = row.size_before,
                .size_after = row.size_after,
            }) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    fn receiptsList(self: *Engine, l: *const api.ReceiptsList) error{OutOfMemory}!Answered {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        const p = switch (try self.indexed(arena.allocator(), l.computer)) {
            .refused => |code| return self.refuse(code),
            .ok => |p| p,
        };
        self.reply.* = .{ .read = .{ .receipts_list = .{ .rows = .{}, .next = null } } };
        const out = &self.reply.read.receipts_list;
        const taken = p.taken();
        for (taken) |m| {
            if (l.after) |a| if (m.checkpoint <= @backingInt(a)) continue;
            // The receipt named by a checkpoint ends at its first line and starts at its parent
            // in this record, if it has one.
            const at = p.index.takenOf(m.checkpoint).?;
            const to = taken[at];
            const from: ?receipt_index.Taken = p.parentOfTaken(taken[at]);
            if (l.since_ns) |since| if (to.time_ns < since) continue;
            if (l.until_ns) |until| if (to.time_ns >= until) continue;
            if (out.rows.isFull()) {
                out.next = out.rows.items[out.rows.len - 1].id;
                break;
            }
            const line = switch (try self.lineAt(arena.allocator(), &loaded, &p, to.at)) {
                .refused => |code| return self.refuse(code),
                .ok => |line| line,
            };
            // The title holds the label: refused as `checkpointList` refuses it, and as the
            // receipt that ends at this checkpoint is.
            if (self.linesLeak(line[0..1])) return self.refuse(.not_allowed);
            out.rows.append(summaryOfSpan(.{
                .id = to.checkpoint,
                .computer = l.computer,
                .from = if (from) |f| f.checkpoint else null,
                .to = to.checkpoint,
                .started_ns = if (from) |f| f.time_ns else p.index.first_time_ns.?,
                .ended_ns = to.time_ns,
                .label = labelOf(line),
            })) catch |err| switch (err) {
                error.Full => break,
            };
        }
        return .reply;
    }

    /// The texts of the records one read loaded, freed together once it has answered: the lines
    /// of its receipt point into them.
    const Loaded = struct {
        texts: std.ArrayList([]u8) = .empty,

        fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
            for (l.texts.items) |t| gpa.free(t);
            l.texts.deinit(gpa);
        }
    };

    /// A receipt found: its summary, and its lines, or, for an export, none, with the pieces of
    /// the record that hold them.
    const Resolved = struct { receipt: receipts.Receipt, computer: api.ComputerId, pieces: []const Piece };
    /// Whether a receipt's lines are read and kept, or left in the record for a `PieceSource`.
    const LinesWanted = enum { kept, left };
    const Resolution = union(enum) { ok: Resolved, refused: api.ErrorCode };

    /// The receipt `target` names, for `receipts.get` and `receipts.export` alike: the one that
    /// ends at a checkpoint, or the span between two.
    fn resolveReceipt(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, target: api.ReceiptGet, wanted: LinesWanted) error{OutOfMemory}!Resolution {
        return switch (target) {
            .by_id => |id| self.findReceipt(arena, loaded, id, wanted),
            .between => |b| self.receiptAcross(arena, loaded, b, wanted),
        };
    }

    /// The receipt named `id`, searched for in every computer's record of this history. A record
    /// that does not read is said so by name, never taken for one without the receipt.
    fn findReceipt(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, id: api.ReceiptId, wanted: LinesWanted) error{OutOfMemory}!Resolution {
        for (self.rt.recording.computers.keys()) |computer| {
            const p = switch (try self.indexed(arena, @fromBackingInt(computer))) {
                .refused => |code| return .{ .refused = code },
                .ok => |p| p,
            };
            const at = p.index.takenOf(@backingInt(id)) orelse continue;
            const taken = p.taken();
            return self.receiptOfSpan(arena, loaded, &p, p.parentOfTaken(taken[at]), taken[at], @fromBackingInt(computer), wanted);
        }
        return .{ .refused = .unknown_receipt };
    }

    fn receiptOfSpan(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, p: *const Indexed, from: ?receipt_index.Taken, to: receipt_index.Taken, computer: api.ComputerId, wanted: LinesWanted) error{OutOfMemory}!Resolution {
        const pieces = switch (try self.causalPieces(arena, p, from, to)) {
            .refused => |code| return .{ .refused = code },
            .ok => |pieces| pieces,
        };
        return self.receiptOf(arena, loaded, p, from, p, to, computer, pieces, wanted);
    }

    /// Read the record stretches on the path from `from` to `to`. A restore begins a new
    /// stretch at the restore line, which names both the checkpoint left and the one resumed.
    /// A stretch of one computer's record a receipt holds: the lines after `after` up to `upto`;
    /// with `cut`, for a checkpoint that names cutoffs of its sources' counts, those read from
    /// `cut.look_after`, one stretch further back and never across a restore, that
    /// `receipts.inStretch` keeps, by the cutoffs the lines at `cut.end` and `cut.from` name.
    const Piece = struct {
        p: Indexed,
        after: u64,
        upto: u64,
        cut: ?struct { look_after: u64, end: recorder.Located, from: ?recorder.Located } = null,

        fn readAfter(pc: *const Piece) u64 {
            return if (pc.cut) |c| c.look_after else pc.after;
        }
    };
    const PiecesRead = union(enum) { ok: []const Piece, refused: api.ErrorCode };

    /// The stretches of `p`'s record on the path from `from` to `to`, oldest first. A restore
    /// begins a new stretch at the line that says so, which names both the checkpoint left and
    /// the one gone back to.
    fn causalPieces(self: *Engine, arena: std.mem.Allocator, p: *const Indexed, from: ?receipt_index.Taken, to: receipt_index.Taken) error{OutOfMemory}!PiecesRead {
        var pieces: std.ArrayList(Piece) = .empty;
        const start_seq = if (from) |f| f.at.seq else 0;
        var end = to;
        while (end.at.seq != start_seq) {
            if (end.at.seq < start_seq) return .{ .refused = .unknown_checkpoint };
            const previous = p.parentOfTaken(end);
            const previous_seq = if (previous) |parent| parent.at.seq else 0;
            if (previous_seq >= end.at.seq) return .{ .refused = .log_damaged };
            if (previous_seq < start_seq) return .{ .refused = .unknown_checkpoint };
            const after = @max(previous_seq, end.restored_at -| 1);
            // The cutoffs of both checkpoints, each line read once and let go: a span of many
            // checkpoints holds none of their lines.
            const end_cuts = switch (try self.cutsAt(p, end.at)) {
                .refused => |code| return .{ .refused = code },
                .ok => |cuts| cuts,
            };
            const from_cuts: receipts.Cutoffs = if (previous) |pv| switch (try self.cutsAt(p, pv.at)) {
                .refused => |code| return .{ .refused = code },
                .ok => |cuts| cuts,
            } else .{};
            const last = if (pieces.items.len > 0) &pieces.items[pieces.items.len - 1] else null;
            if (receipts.cutByNumbers(&from_cuts, &end_cuts)) {
                const before_previous = if (previous) |pv| (if (p.parentOfTaken(pv)) |pp| pp.at.seq else 0) else 0;
                try pieces.append(arena, .{ .p = p.*, .after = after, .upto = end.at.seq, .cut = .{
                    .look_after = @max(before_previous, end.restored_at -| 1),
                    .end = end.at,
                    .from = if (previous) |pv| pv.at else null,
                } });
            } else if (last != null and last.?.after == end.at.seq and last.?.cut == null) {
                // Adjacent stretches share one record read.
                last.?.after = after;
            } else {
                try pieces.append(arena, .{ .p = p.*, .after = after, .upto = end.at.seq });
            }
            end = previous orelse break;
        }
        std.mem.reverse(Piece, pieces.items);
        return .{ .ok = pieces.items };
    }

    const CutsRead = union(enum) { ok: receipts.Cutoffs, refused: api.ErrorCode };

    /// The cutoffs the checkpoint line `at` of `p`'s record names, its text read, checked and
    /// let go.
    fn cutsAt(self: *Engine, p: *const Indexed, at: recorder.Located) error{OutOfMemory}!CutsRead {
        const scope = p.scope orelse return .{ .refused = .log_damaged };
        const text = scope.readLine(self.gpa, at) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong => .{ .refused = .log_damaged },
            error.VersionUnsupported => .{ .refused = .version_unsupported },
        };
        defer self.gpa.free(text);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const lines = receipts.parseLines(scratch.allocator(), text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return .{ .refused = .log_damaged },
        };
        if (lines.len != 1) return .{ .refused = .log_damaged };
        return .{ .ok = .of(&lines[0]) };
    }

    /// Every line `pieces` hold, read and kept: for `receipts.get`, whose answer holds its first
    /// facts. An export reads them a part at a time (`PieceSource`).
    fn linesOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, pieces: []const Piece) error{OutOfMemory}!LinesRead {
        var spans: std.ArrayList([]const receipts.Line) = .empty;
        var count: usize = 0;
        for (pieces) |*pc| {
            const window = switch (try self.spanOf(arena, loaded, &pc.p, pc.readAfter(), pc.upto)) {
                .refused => |code| return .{ .refused = code },
                .ok => |lines| lines,
            };
            const lines = if (pc.cut) |c| blk: {
                if (window.len == 0) return .{ .refused = .log_damaged };
                const end_cuts: receipts.Cutoffs = .of(&window[window.len - 1]);
                var from_cuts: receipts.Cutoffs = .{};
                if (c.from) |f| for (window) |*l| if (l.seq == f.seq) {
                    from_cuts = .of(l);
                    break;
                };
                var kept: std.ArrayList(receipts.Line) = .empty;
                for (window) |*l| if (receipts.inStretch(l, pc.after, &from_cuts, &end_cuts)) try kept.append(arena, l.*);
                break :blk kept.items;
            } else window;
            if (pieces.len == 1) return .{ .ok = lines };
            try spans.append(arena, lines);
            count += lines.len;
        }
        const lines = try arena.alloc(receipts.Line, count);
        var at: usize = 0;
        for (spans.items) |span| {
            @memcpy(lines[at..][0..span.len], span);
            at += span.len;
        }
        return .{ .ok = lines };
    }

    /// The receipt from `from`, a checkpoint of `from_p`'s record, or from the start, to `to`, one
    /// of `p`'s, that holds `lines`. The times of the two checkpoints are read from their lines.
    fn receiptOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, from_p: *const Indexed, from: ?receipt_index.Taken, p: *const Indexed, to: receipt_index.Taken, computer: api.ComputerId, pieces: []const Piece, wanted: LinesWanted) error{OutOfMemory}!Resolution {
        const lines: []const receipts.Line = switch (wanted) {
            .kept => switch (try self.linesOf(arena, loaded, pieces)) {
                .refused => |code| return .{ .refused = code },
                .ok => |lines| lines,
            },
            .left => &.{},
        };
        const from_line: ?*const receipts.Line = if (from) |f| switch (try self.lineAt(arena, loaded, from_p, f.at)) {
            .refused => |code| return .{ .refused = code },
            .ok => |line| line,
        } else null;
        const to_line = switch (try self.lineAt(arena, loaded, p, to.at)) {
            .refused => |code| return .{ .refused = code },
            .ok => |line| line,
        };
        return .{ .ok = .{ .computer = computer, .pieces = pieces, .receipt = .{
            .id = to.checkpoint,
            .computer = p.name,
            .from_checkpoint = if (from) |f| f.checkpoint else null,
            .to_checkpoint = to.checkpoint,
            .from_time = if (from_line) |l| l.time else null,
            .to_time = to_line.time,
            .from_time_ns = if (from) |f| f.time_ns else null,
            .to_time_ns = to.time_ns,
            .lines = lines,
        } } };
    }

    /// The receipt from `b.from` to `b.to`, a checkpoint taken of `b.computer`. `from` is taken
    /// of `b.computer` before `to`, or of a computer it descends from by forks, at or before the
    /// checkpoint the fork on the way down was made from. A fork may be made at a checkpoint its
    /// source did not take but holds from its own source: no line of that source is then on the
    /// way, which goes on up to the computer that took the checkpoint. The receipt holds, oldest
    /// first, the lines of the computer `from` was taken of, after `from` up to the checkpoint
    /// the way down leaves it at, those of every computer below it whose lines are on the way,
    /// up to the checkpoint it was left at, and those of `b.computer` up to `to`. A checkpoint
    /// of a sibling, or one taken of an ancestor after the way down left it, is on no such way:
    /// `unknown_checkpoint`. Parents that go round are damage: `log_damaged`.
    fn receiptAcross(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, b: api.ReceiptBetween, wanted: LinesWanted) error{OutOfMemory}!Resolution {
        const target = switch (try self.indexed(arena, b.computer)) {
            .refused => |code| return .{ .refused = code },
            .ok => |p| p,
        };
        const from = @backingInt(b.from);
        const to = @backingInt(b.to);
        // No checkpoint is numbered 0.
        if (from == 0) return .{ .refused = .unknown_checkpoint };
        const to_at = target.index.takenOf(to) orelse return .{ .refused = .unknown_checkpoint };
        const to_mark = target.taken()[to_at];
        if (target.index.takenOf(from)) |from_at| {
            return self.receiptOfSpan(arena, loaded, &target, target.taken()[from_at], to_mark, b.computer, wanted);
        }
        // The lines of each computer on the way, newest first: those after a line, up to a line.
        const Part = struct { p: Indexed, from: ?receipt_index.Taken, to: receipt_index.Taken };
        var parts: std.ArrayList(Part) = .empty;
        try parts.append(arena, .{ .p = target, .from = null, .to = to_mark });
        var walked: std.ArrayList(u64) = .empty;
        try walked.append(arena, @backingInt(b.computer));
        var child_id = b.computer;
        var child = target;
        // The checkpoint the child was forked at, when its parent did not take it: the parent
        // holds it from a computer above it, which it was forked from at that checkpoint or a
        // later one, since checkpoints are numbered in the order they are taken.
        var through: ?u64 = null;
        const First = struct { p: Indexed, mark: receipt_index.Taken };
        const first: First = while (true) {
            const fork = switch (try self.originOf(arena, loaded, child_id, &child)) {
                .refused => |code| return .{ .refused = code },
                .ok => |origin| switch (origin) {
                    // The top of the lineage, and `from` was not on the way.
                    .none => return .{ .refused = .unknown_checkpoint },
                    .fork => |f| f,
                },
            };
            // The checkpoint the child holds, which this parent took or holds in turn.
            const held = if (through) |cp| blk: {
                if (cp > fork.checkpoint) return .{ .refused = .unknown_checkpoint };
                break :blk cp;
            } else fork.checkpoint;
            const parent_id: u64 = @backingInt(fork.computer);
            for (walked.items) |c| {
                if (c == parent_id) return .{ .refused = .log_damaged };
            }
            try walked.append(arena, parent_id);
            // A parent the engine holds no record of: the records do not agree.
            if (self.rt.recording.existingScope(parent_id) == null) return .{ .refused = .log_damaged };
            const parent = switch (try self.indexed(arena, fork.computer)) {
                .refused => |code| return .{ .refused = code },
                .ok => |p| p,
            };
            const from_at = parent.index.takenOf(from);
            if (parent.index.takenOf(held)) |fork_at| {
                const fork_mark = parent.taken()[fork_at];
                if (held == from) break .{ .p = parent, .mark = fork_mark };
                if (from_at) |f_at| {
                    const f = parent.taken()[f_at];
                    try parts.append(arena, .{ .p = parent, .from = f, .to = fork_mark });
                    break .{ .p = parent, .mark = f };
                }
                try parts.append(arena, .{ .p = parent, .from = null, .to = fork_mark });
                through = null;
            } else {
                // None of the parent's lines is on the way, and a checkpoint it took is after.
                if (from_at != null) return .{ .refused = .unknown_checkpoint };
                through = held;
            }
            child_id = fork.computer;
            child = parent;
        };
        // Each part's stretches, now that the way is known, oldest first.
        var pieces: std.ArrayList(Piece) = .empty;
        var i = parts.items.len;
        while (i > 0) {
            i -= 1;
            const part = &parts.items[i];
            const part_pieces = switch (try self.causalPieces(arena, &part.p, part.from, part.to)) {
                .refused => |code| return .{ .refused = code },
                .ok => |pp| pp,
            };
            try pieces.appendSlice(arena, part_pieces);
        }
        // `first` is checkpoint `from`, taken of the computer the way starts at.
        return self.receiptOf(arena, loaded, &first.p, first.mark, &target, to_mark, b.computer, pieces.items, wanted);
    }

    const Origin = union(enum) {
        /// Set up, not forked.
        none,
        fork: struct { computer: api.ComputerId, checkpoint: u64 },
    };
    const OriginRead = union(enum) { ok: Origin, refused: api.ErrorCode };

    /// Where `computer`, whose record is `p`, was forked from, as the `computer_added` line of
    /// its record says. A line written before lines named the parent computer names only the
    /// checkpoint: the parent is then the one the state names, or the computer whose record took
    /// that checkpoint. A record with neither falls back on the state. A parent named in part,
    /// one that is the computer itself, or one that is not a number is damage.
    fn originOf(self: *Engine, arena: std.mem.Allocator, loaded: *Loaded, computer: api.ComputerId, p: *const Indexed) error{OutOfMemory}!OriginRead {
        const damaged: OriginRead = .{ .refused = .log_damaged };
        const added = p.index.added orelse return self.liveOrigin(computer);
        const line = switch (try self.lineAt(arena, loaded, p, added)) {
            .refused => |code| return .{ .refused = code },
            .ok => |line| line,
        };
        const parent = idField(line, "parent_computer") catch |err| switch (err) {
            error.Damaged => return damaged,
        };
        const checkpoint = idField(line, "parent_checkpoint") catch |err| switch (err) {
            error.Damaged => return damaged,
        };
        switch (checkpoint) {
            .absent => switch (parent) {
                .absent => return self.liveOrigin(computer),
                .none, .id => return damaged,
            },
            .none => switch (parent) {
                .absent, .none => return .{ .ok = .none },
                .id => return damaged,
            },
            .id => |cp| switch (parent) {
                .none => return damaged,
                .id => |pc| {
                    const own: u64 = @backingInt(computer);
                    if (pc == own) return damaged;
                    return .{ .ok = .{ .fork = .{ .computer = @fromBackingInt(pc), .checkpoint = cp } } };
                },
                .absent => return self.legacyParent(arena, computer, cp),
            },
        }
    }

    /// Where `computer` was forked from, as its row in the state says.
    fn liveOrigin(self: *const Engine, computer: api.ComputerId) OriginRead {
        const st = self.rt.store.state;
        const i = indexOf(&st.computers, computer) orelse return .{ .refused = .log_damaged };
        const row = &st.computers.items[i];
        const pc = row.parent_computer orelse return if (row.parent_checkpoint == null) .{ .ok = .none } else .{ .refused = .log_damaged };
        const cp = row.parent_checkpoint orelse return .{ .refused = .log_damaged };
        if (pc == computer) return .{ .refused = .log_damaged };
        return .{ .ok = .{ .fork = .{ .computer = pc, .checkpoint = @backingInt(cp) } } };
    }

    /// The computer `computer` was forked from at `checkpoint`, for a record whose line names
    /// only the checkpoint: the one the state names, or else the computer whose record took it.
    /// A record that does not read is passed over; if it was the real parent, no other record
    /// took `checkpoint`, so the scan still ends with `log_damaged`.
    fn legacyParent(self: *Engine, arena: std.mem.Allocator, computer: api.ComputerId, checkpoint: u64) error{OutOfMemory}!OriginRead {
        const st = self.rt.store.state;
        if (indexOf(&st.computers, computer)) |i| {
            const row = &st.computers.items[i];
            if (row.parent_computer) |pc| if (row.parent_checkpoint) |cp| {
                const at: u64 = @backingInt(cp);
                if (at == checkpoint and pc != computer) return .{ .ok = .{ .fork = .{ .computer = pc, .checkpoint = checkpoint } } };
            };
        }
        const own: u64 = @backingInt(computer);
        for (self.rt.recording.computers.keys()) |other| {
            if (other == own) continue;
            const q = switch (try self.indexed(arena, @fromBackingInt(other))) {
                .refused => continue,
                .ok => |q| q,
            };
            if (q.index.takenOf(checkpoint) != null) return .{ .ok = .{ .fork = .{ .computer = @fromBackingInt(other), .checkpoint = checkpoint } } };
        }
        return .{ .refused = .log_damaged };
    }

    fn receiptGet(self: *Engine, g: *const api.ReceiptGet) error{OutOfMemory}!Answered {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        const found = switch (try self.resolveReceipt(arena, &loaded, g.*, .kept)) {
            .refused => |code| return self.refuse(code),
            .ok => |f| f,
        };
        return self.putReceipt(arena, &found.receipt, found.computer);
    }

    /// A receipt as the protocol carries it: its first facts, each as one line of text cut to fit
    /// where a character ends, and how many facts come after them. A gap is a fact of the record,
    /// so nothing but the count says that facts were left out.
    fn putReceipt(self: *Engine, arena: std.mem.Allocator, r: *const receipts.Receipt, computer: api.ComputerId) error{OutOfMemory}!Answered {
        // Checked before any fact is copied: a refused receipt leaves no text of it in the
        // answer, nor in `arena`.
        if (self.linesLeak(r.lines)) return self.refuse(.not_allowed);
        self.reply.* = .{ .read = .{ .receipts_get = .{ .summary = summaryOfReceipt(r, computer), .facts = .{} } } };
        const out = &self.reply.read.receipts_get;
        for (r.lines) |*l| {
            const kind = factKind(l) orelse continue;
            if (out.facts.len == out.facts.items.len) {
                out.omitted_facts +|= 1;
                continue;
            }
            const text = try receipts.factText(arena, l);
            out.facts.appendAssumeCapacity(.{
                .kind = kind,
                .text = api.FactText.init(io.printable.cut(text, api.FactText.capacity)) catch |err| switch (err) {
                    // `cut` gives at most the bound.
                    error.TooLong => unreachable,
                },
            });
        }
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
        var loaded: Loaded = .{};
        defer loaded.deinit(self.gpa);
        // The lines stay in the record: the export reads them a part at a time, once for each
        // part of what it writes, and holds a part of its span, never all of it.
        const found = switch (try self.resolveReceipt(arena, &loaded, e.target, .left)) {
            .refused => |code| return self.refuse(code),
            .ok => |f| f,
        };
        var src: PieceSource = .{ .engine = self, .pieces = found.pieces };
        defer src.deinit();
        // Checked whole before a byte of it is written.
        while (src.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => return self.refuse(.log_damaged),
        }) |l| {
            if (self.linesLeak(l[0..1])) return self.refuse(.not_allowed);
        }
        const job: ExportJob = .{ .arena = arena, .r = &found.receipt, .src = &src, .format = e.format, .include_record = e.include_record, .include_diffs = e.include_diffs };
        switch (e.format) {
            .markdown, .jsonl => {
                const path = dest orelse {
                    // Text handed back must fit what one connection may hold: it is written into
                    // a buffer of that size, and a longer export is written to a file.
                    const buf = try self.gpa.alloc(u8, self.opts.out_queue_max / 2);
                    defer self.gpa.free(buf);
                    var w: std.Io.Writer = .fixed(buf);
                    job.text(&w) catch |err| switch (err) {
                        error.WriteFailed => return self.refuse(.source_full),
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Damaged => return self.refuse(.log_damaged),
                    };
                    return .{ .text_chunks = try self.gpa.dupe(u8, w.buffered()) };
                };
                var dir_buf: sys.PathBuf = undefined;
                const dir = sys.pathZ(&dir_buf, "{s}", .{std.fs.path.dirname(path).?}) catch return self.refuse(.write_failed);
                self.ops.writeFileAtomicWith(dir, std.fs.path.basename(path), &job, ExportJob.text) catch |err| switch (err) {
                    error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Damaged => return self.refuse(.log_damaged),
                };
            },
            .bundle => writeBundleWith(self.ops, dest.?, &job) catch |err| switch (err) {
                error.WriteFailed, error.NameTooLong => return self.refuse(.write_failed),
                error.NotAllowed => return self.refuse(.not_allowed),
                error.OutOfMemory => return error.OutOfMemory,
                error.Damaged => return self.refuse(.log_damaged),
            },
        }
        self.reply.* = .{ .read = .{ .receipts_export = .{ .written = e.dest_path.? } } };
        return .reply;
    }

    /// Why an export may not be written at `path`, or null when it may. The path is absolute,
    /// names no `.` or `..`, holds no zero byte, passes through no symbolic link, and is not in
    /// the engine's data: an export never writes over the engine's own files. A bundle takes the
    /// place of an empty directory or of an earlier bundle (`takesABundle`), and never of a
    /// directory that holds anything else, which the swap would hide and whose files named as a
    /// bundle's it would remove.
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
        const data = self.ops.realpath(self.rt.dir.rootZ(), &data_buf) catch return .not_allowed;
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
                    if (!takesABundle(self.ops, prefix)) return .not_allowed;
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

/// The files a bundle may hold. Every bundle holds the first two: `.silo-bundle`, a file only
/// Silo writes, which tells a bundle apart from a directory of the user's that holds files of the
/// same names, and `receipt.md`.
const bundle_files = [_][]const u8{ bundle_marker, "receipt.md", "record.jsonl", "diffs.json" };
pub const bundle_marker = ".silo-bundle";
/// What the marker holds: what wrote the bundle, and the version of its form.
pub const bundle_marker_text = "silo receipt bundle 1\n";

/// Whether a bundle may take the place of the directory `dir`: it is empty, or it holds an
/// earlier bundle, `.silo-bundle` holding what Silo writes in it, `receipt.md` and perhaps the
/// other files a bundle holds, each a regular file and nothing else. A directory of the user's that holds `receipt.md`,
/// `record.jsonl` or `diffs.json` and no marker never may: it is not Silo's to replace. Nor may a
/// directory reached through a link, or that cannot be read. The read stops at the first entry
/// that is not a bundle's, so a large directory costs little.
fn takesABundle(ops: *const sys.Sys, dir: [:0]const u8) bool {
    comptime std.debug.assert(std.mem.eql(u8, bundle_files[0], bundle_marker) and std.mem.eql(u8, bundle_files[1], "receipt.md"));
    const held = ops.filesAmong(dir, &bundle_files) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return false,
    } orelse return false;
    if (held == 0) return true;
    if (held & 0b11 != 0b11) return false;
    // The marker holds what Silo writes in it: a file of the user's that bears its name is no
    // marker.
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, bundle_marker }) catch return false;
    const fd = ops.open(path, .read) catch return false;
    defer ops.close(fd);
    var text: [bundle_marker_text.len + 1]u8 = undefined;
    const n = ops.readFull(fd, &text) catch return false;
    return std.mem.eql(u8, text[0..n], bundle_marker_text);
}

/// Writes a bundle's files into a new directory beside `dest`, flushed, then puts it at `dest`
/// in one rename or swap: a reader sees the old bundle or the new, never a mix of the two.
///
/// What the swap took from `dest` is checked again: something else may have come there since
/// `unsafeDest` looked. Anything but an empty directory or an earlier bundle is swapped back to
/// `dest` and the new bundle removed, as `NotAllowed`. Should that swap back fail, what was at
/// `dest` stays beside it under the new directory's name and is never removed.
pub fn writeBundle(ops: *const sys.Sys, dest: []const u8, b: *const receipts.Bundle) (sys.WriteError || error{ NameTooLong, NotAllowed })!void {
    const Bytes = struct {
        b: *const receipts.Bundle,

        pub fn hasRecord(f: *const @This()) bool {
            return f.b.record_jsonl != null;
        }
        pub fn hasDiffs(f: *const @This()) bool {
            return f.b.diffs_json != null;
        }
        pub fn receiptMd(f: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(f.b.receipt_md);
        }
        pub fn recordJsonl(f: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(f.b.record_jsonl.?);
        }
        pub fn diffsJson(f: *const @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(f.b.diffs_json.?);
        }
    };
    const files: Bytes = .{ .b = b };
    return writeBundleWith(ops, dest, &files);
}

/// `writeBundle`, each file's bytes made by `files` as they are written: `receiptMd`, and
/// `recordJsonl` and `diffsJson` when `hasRecord` and `hasDiffs` say the bundle holds them.
pub fn writeBundleWith(ops: *const sys.Sys, dest: []const u8, files: anytype) !void {
    const parent = std.fs.path.dirname(dest).?;
    var name_buf: [96]u8 = undefined;
    const staging_name = ops.uniqueName(&name_buf, ".silo-export-") catch |err| switch (err) {
        error.EntropyFailed => return error.WriteFailed,
        error.NameTooLong => return error.NameTooLong,
    };
    var staging_buf: sys.PathBuf = undefined;
    const staging = try sys.pathZ(&staging_buf, "{s}/{s}", .{ parent, staging_name });
    try ops.mkdirExclusive(staging);
    var placed = false;
    defer if (!placed) removeStaging(ops, staging);
    try ops.writeFileAtomic(staging, bundle_marker, bundle_marker_text);
    const F = @TypeOf(files.*);
    try ops.writeFileAtomicWith(staging, "receipt.md", files, F.receiptMd);
    if (files.hasRecord()) try ops.writeFileAtomicWith(staging, "record.jsonl", files, F.recordJsonl);
    if (files.hasDiffs()) try ops.writeFileAtomicWith(staging, "diffs.json", files, F.diffsJson);
    try ops.flushDir(staging);
    var dest_buf: sys.PathBuf = undefined;
    const dz = try sys.pathZ(&dest_buf, "{s}", .{dest});
    var parent_buf: sys.PathBuf = undefined;
    const pz = try sys.pathZ(&parent_buf, "{s}", .{parent});
    const how = try ops.renameOrSwap(staging, dz);
    placed = true;
    switch (how) {
        .renamed => try ops.flushDir(pz),
        .swapped => {
            // What was at `dest` is now where the new bundle was made.
            if (!takesABundle(ops, staging)) {
                _ = try ops.renameOrSwap(staging, dz);
                removeStaging(ops, staging);
                try ops.flushDir(pz);
                return error.NotAllowed;
            }
            // The old bundle is removed even when the flush fails, so that nothing is left
            // beside `dest`.
            const flushed = ops.flushDir(pz);
            removeStaging(ops, staging);
            try flushed;
        },
    }
}

/// Removes a directory of exported files the engine made, and the files in it.
fn removeStaging(ops: *const sys.Sys, dir: [:0]const u8) void {
    for (bundle_files) |name| {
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

fn summaryOf(row: *const api.ComputerRow, driver: drivers.Driver) api.ComputerSummary {
    return .{
        .id = row.id,
        .name = row.name,
        .state = row.state,
        .network_mode = row.network_mode,
        // A driver with no SSH gives no alias. The alias is read from the name alone: a list of
        // computers reads no file of the user's.
        .ssh_alias = if (driver.ssh_alias_fn) |f| f(driver.ctx, row.id, row.name.slice()) orelse .{} else .{},
        .last_checkpoint = row.last_checkpoint,
        .parent_computer = row.parent_computer,
        .parent_checkpoint = row.parent_checkpoint,
        .op = row.op,
    };
}

/// How a Mac reaches the computer of `row` over SSH, as `driver` says; null with no SSH.
fn sshInfoOf(row: *const api.ComputerRow, driver: drivers.Driver) ?api.SshInfo {
    const f = driver.ssh_info_fn orelse return null;
    return f(driver.ctx, row.id, row.name.slice());
}

/// One file changed between two checkpoints, before it is a row of the answer.
const DiffFold = struct {
    path: []const u8,
    kind: api.DiffKind,
    size_before: ?u64,
    size_after: ?u64,
};

/// What a path did across the span: whether it was made there, whether it is gone at its end,
/// and its size at its end.
const PathFold = struct {
    made: bool = false,
    gone: bool = false,
    size: ?u64 = null,
};

/// Folds `file_change` facts into one row a path, sorted by path: `added` for a path made in
/// the span (created, linked, or a rename's new name), `removed` for one gone at its end,
/// `changed` for any other; a path made and gone in the span has none. The size before is the
/// last the facts before the span gave the path; a rename is its old path gone and its new one
/// made. Each path is copied in: the line it came from is let go once folded.
const DiffFolder = struct {
    /// What the rows are made in: the request's arena.
    gpa: std.mem.Allocator,
    /// What `sizes` and its paths are made in, each path freed when it goes: a path made and
    /// removed again and again before the span holds memory only while it is there.
    sizes_gpa: std.mem.Allocator,
    sizes: std.StringHashMapUnmanaged(u64) = .empty,
    folds: std.StringArrayHashMapUnmanaged(PathFold) = .empty,

    fn deinit(f: *DiffFolder) void {
        var it = f.sizes.keyIterator();
        while (it.next()) |k| f.sizes_gpa.free(k.*);
        f.sizes.deinit(f.sizes_gpa);
    }

    fn forgetSize(f: *DiffFolder, path: []const u8) void {
        if (f.sizes.fetchRemove(path)) |kv| f.sizes_gpa.free(kv.key);
    }

    /// A fact up to the span's first checkpoint.
    fn before(f: *DiffFolder, l: *const receipts.Line) error{OutOfMemory}!void {
        const path = receipts.strField(l.object, "path") orelse return;
        const op = receipts.strField(l.object, "op") orelse return;
        if (std.mem.eql(u8, op, "rename")) if (receipts.strField(l.object, "old_path")) |old| f.forgetSize(old);
        if (std.mem.eql(u8, op, "unlink")) {
            f.forgetSize(path);
            return;
        }
        const size = receipts.intField(l.object, "size") orelse return;
        const g = try f.sizes.getOrPut(f.sizes_gpa, path);
        if (!g.found_existing) {
            g.key_ptr.* = f.sizes_gpa.dupe(u8, path) catch |err| {
                f.sizes.removeByPtr(g.key_ptr);
                return err;
            };
        }
        g.value_ptr.* = size;
    }

    /// A fact of the span.
    fn inSpan(f: *DiffFolder, l: *const receipts.Line) error{OutOfMemory}!void {
        const path = receipts.strField(l.object, "path") orelse return;
        const op = receipts.strField(l.object, "op") orelse return;
        if (std.mem.eql(u8, op, "unowned")) return;
        if (std.mem.eql(u8, op, "rename")) if (receipts.strField(l.object, "old_path")) |old| {
            const g = try f.entry(old, false);
            g.gone = true;
            g.size = null;
        };
        const made = std.mem.eql(u8, op, "create") or std.mem.eql(u8, op, "link") or std.mem.eql(u8, op, "rename");
        const g = try f.entry(path, made);
        if (std.mem.eql(u8, op, "unlink")) {
            g.gone = true;
            g.size = null;
            return;
        }
        if (g.gone) {
            // Made again after it was gone in the span.
            g.gone = false;
            if (!f.sizes.contains(path)) g.made = true;
        }
        if (receipts.intField(l.object, "size")) |size| g.size = size;
    }

    fn entry(f: *DiffFolder, path: []const u8, made: bool) error{OutOfMemory}!*PathFold {
        const g = try f.folds.getOrPut(f.gpa, path);
        if (!g.found_existing) {
            g.key_ptr.* = try f.gpa.dupe(u8, path);
            g.value_ptr.* = .{ .made = made };
        }
        return g.value_ptr;
    }

    fn rows(f: *DiffFolder) error{OutOfMemory}![]const DiffFold {
        var out: std.ArrayList(DiffFold) = .empty;
        var it = f.folds.iterator();
        while (it.next()) |kv| {
            const fold = kv.value_ptr.*;
            const path = kv.key_ptr.*;
            const was = f.sizes.get(path);
            if (fold.made and fold.gone) continue;
            const kind: api.DiffKind = if (fold.made and was == null) .added else if (fold.gone) .removed else .changed;
            try out.append(f.gpa, .{
                .path = path,
                .kind = kind,
                .size_before = switch (kind) {
                    .added => null,
                    .removed, .changed => was,
                },
                .size_after = switch (kind) {
                    .removed => null,
                    .added, .changed => fold.size orelse was,
                },
            });
        }
        std.mem.sort(DiffFold, out.items, {}, struct {
            fn lessThan(_: void, a: DiffFold, b: DiffFold) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);
        return out.items;
    }
};

fn isFileChange(l: *const receipts.Line) bool {
    return l.is_fact and std.mem.eql(u8, l.kind, "file_change");
}

fn summaryOfReceipt(r: *const receipts.Receipt, computer: api.ComputerId) api.ReceiptSummary {
    const ended = r.to_time_ns;
    return summaryOfSpan(.{
        .id = r.id,
        .computer = computer,
        .from = r.from_checkpoint,
        .to = r.to_checkpoint,
        // A receipt with no checkpoint before it starts at its first line.
        .started_ns = if (r.from_time_ns) |t| t else if (r.lines.len > 0) r.lines[0].time_ns else ended,
        .ended_ns = ended,
        .label = if (r.lines.len > 0) labelOf(&r.lines[r.lines.len - 1]) else null,
    });
}

/// What a summary of a receipt is made of: its checkpoints, its times, and the label of the
/// line it ends at.
const SpanSummary = struct {
    id: u64,
    computer: api.ComputerId,
    from: ?u64,
    to: u64,
    started_ns: i64,
    ended_ns: i64,
    label: ?api.Label,
};

fn summaryOfSpan(s: SpanSummary) api.ReceiptSummary {
    var title_buf: [128]u8 = undefined;
    const title = if (s.label) |*l|
        std.fmt.bufPrint(&title_buf, "Until checkpoint {d}, {s}", .{ s.to, l.slice() }) catch |err| switch (err) {
            error.NoSpaceLeft => title_buf[0..0],
        }
    else
        std.fmt.bufPrint(&title_buf, "Until checkpoint {d}", .{s.to}) catch |err| switch (err) {
            error.NoSpaceLeft => title_buf[0..0],
        };
    return .{
        .id = @fromBackingInt(s.id),
        .computer = s.computer,
        .from = if (s.from) |f| @fromBackingInt(f) else null,
        .to = @fromBackingInt(s.to),
        .started_ns = s.started_ns,
        .ended_ns = s.ended_ns,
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

/// The text of the lines a walk hands out, one a line, up to and with line `upto`.
/// What an export writes, from a receipt's summary and a source of its lines: its text as
/// Markdown or JSON lines, or the files of a bundle.
const ExportJob = struct {
    arena: std.mem.Allocator,
    r: *const receipts.Receipt,
    src: *PieceSource,
    format: api.ExportFormat,
    include_record: bool,
    include_diffs: bool,

    fn text(job: *const ExportJob, w: *std.Io.Writer) !void {
        switch (job.format) {
            .markdown => try receipts.writeMarkdownFrom(w, job.arena, job.r, job.src, job.include_record, job.include_diffs),
            .jsonl, .bundle => try receipts.writeJsonlFrom(w, job.arena, job.r, job.src, job.include_record, job.include_diffs),
        }
    }

    pub fn hasRecord(job: *const ExportJob) bool {
        return job.include_record;
    }
    pub fn hasDiffs(job: *const ExportJob) bool {
        return job.include_diffs;
    }
    pub fn receiptMd(job: *const ExportJob, w: *std.Io.Writer) !void {
        try receipts.writeMarkdownFrom(w, job.arena, job.r, job.src, false, false);
    }
    pub fn recordJsonl(job: *const ExportJob, w: *std.Io.Writer) !void {
        try receipts.writeRecordFrom(w, job.src);
    }
    pub fn diffsJson(job: *const ExportJob, w: *std.Io.Writer) !void {
        try receipts.writeDiffsFrom(w, job.src);
    }
};

/// The lines of a receipt's pieces, read from the record a chunk at a time and handed out one
/// at a time (`receipts.SliceSource` says what a source is): it holds one chunk of text, at most
/// `chunk_max` bytes or one line, and one line read, whatever the size of the span.
const PieceSource = struct {
    engine: *Engine,
    pieces: []const Engine.Piece,
    piece: usize = 0,
    /// The next line to read of the piece, or null before the piece is begun.
    next_seq: ?u64 = null,
    chunk: std.ArrayList(u8) = .empty,
    chunk_pos: usize = 0,
    from_cuts: receipts.Cutoffs = .{},
    end_cuts: receipts.Cutoffs = .{},
    line_arena: ?std.heap.ArenaAllocator = null,
    line: receipts.Line = undefined,

    const chunk_max = 64 << 10;
    pub const Error = error{ OutOfMemory, Damaged };

    fn deinit(src: *PieceSource) void {
        src.chunk.deinit(src.engine.gpa);
        if (src.line_arena) |*a| a.deinit();
    }

    pub fn rewind(src: *PieceSource) void {
        src.piece = 0;
        src.next_seq = null;
        src.chunk.clearRetainingCapacity();
        src.chunk_pos = 0;
    }

    pub fn scratch(src: *PieceSource) std.mem.Allocator {
        return src.arena().allocator();
    }

    fn arena(src: *PieceSource) *std.heap.ArenaAllocator {
        if (src.line_arena == null) src.line_arena = .init(src.engine.gpa);
        return &src.line_arena.?;
    }

    pub fn next(src: *PieceSource) Error!?*const receipts.Line {
        while (true) {
            if (src.chunk_pos < src.chunk.items.len) {
                const text = src.chunk.items;
                const nl = std.mem.indexOfScalarPos(u8, text, src.chunk_pos, '\n') orelse return error.Damaged;
                const raw = text[src.chunk_pos..nl];
                src.chunk_pos = nl + 1;
                _ = src.arena().reset(.retain_capacity);
                const parsed = try receipts.parseLines(src.arena().allocator(), raw);
                if (parsed.len != 1) return error.Damaged;
                const pc = &src.pieces[src.piece];
                if (pc.cut != null and !receipts.inStretch(&parsed[0], pc.after, &src.from_cuts, &src.end_cuts)) continue;
                src.line = parsed[0];
                return &src.line;
            }
            if (src.piece == src.pieces.len) return null;
            const pc = &src.pieces[src.piece];
            const from = src.next_seq orelse blk: {
                try src.begin(pc);
                break :blk pc.readAfter() + 1;
            };
            if (from > pc.upto or pc.p.scope == null) {
                src.piece += 1;
                src.next_seq = null;
                continue;
            }
            src.chunk.clearRetainingCapacity();
            src.chunk_pos = 0;
            var reader: ChunkText = .{ .gpa = src.engine.gpa, .text = &src.chunk, .upto = pc.upto };
            pc.p.scope.?.walk(src.engine.gpa, from, .{}, &reader, ChunkText.take) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Damaged, error.ReadFailed, error.NameTooLong, error.VersionUnsupported => error.Damaged,
            };
            // A piece whose lines the record no longer holds is damage, never an end.
            if (reader.last == null) return error.Damaged;
            src.next_seq = reader.last.? + 1;
        }
    }

    /// The cutoffs of a piece cut by its sources' counts, read from its two checkpoints' lines.
    fn begin(src: *PieceSource, pc: *const Engine.Piece) Error!void {
        src.from_cuts = .{};
        src.end_cuts = .{};
        const c = pc.cut orelse return;
        const scope = pc.p.scope orelse return error.Damaged;
        src.end_cuts = try src.cutsAt(scope, c.end);
        if (c.from) |f| src.from_cuts = try src.cutsAt(scope, f);
    }

    fn cutsAt(src: *PieceSource, scope: *const recorder.Scope, at: recorder.Located) Error!receipts.Cutoffs {
        const gpa = src.engine.gpa;
        const text = scope.readLine(gpa, at) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Damaged, error.ReadFailed, error.NameTooLong, error.VersionUnsupported => error.Damaged,
        };
        defer gpa.free(text);
        _ = src.arena().reset(.retain_capacity);
        const parsed = try receipts.parseLines(src.arena().allocator(), text);
        if (parsed.len != 1) return error.Damaged;
        return .of(&parsed[0]);
    }
};

/// Lines of a record read into a chunk, up to `upto`, until the chunk holds `chunk_max` bytes:
/// always one line at least.
const ChunkText = struct {
    gpa: std.mem.Allocator,
    text: *std.ArrayList(u8),
    upto: u64,
    last: ?u64 = null,

    fn take(c: *ChunkText, line: *const recorder.Line) recorder.QueryError!bool {
        if (line.at.seq > c.upto) return false;
        try c.text.appendSlice(c.gpa, line.bytes);
        try c.text.append(c.gpa, '\n');
        c.last = line.at.seq;
        return line.at.seq < c.upto and c.text.items.len < PieceSource.chunk_max;
    }
};

const SpanText = struct {
    gpa: std.mem.Allocator,
    upto: u64,
    text: std.ArrayList(u8) = .empty,

    fn take(s: *SpanText, line: *const recorder.Line) recorder.QueryError!bool {
        try s.text.appendSlice(s.gpa, line.bytes);
        try s.text.append(s.gpa, '\n');
        return line.at.seq < s.upto;
    }
};

/// What a line says of a computer or a checkpoint it may name.
const IdField = union(enum) {
    /// The line was written before lines named it.
    absent,
    none,
    id: u64,
};

/// The id the field `name` of `l` names. A value that is there and is neither null nor an id is
/// damage.
fn idField(l: *const receipts.Line, name: []const u8) error{Damaged}!IdField {
    const v = l.object.get(name) orelse return .absent;
    return switch (v) {
        .null => .none,
        .integer => |n| if (n > 0) .{ .id = @intCast(n) } else error.Damaged,
        .bool, .float, .number_string, .string, .array, .object => error.Damaged,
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
    _ = inputs;
    _ = runtime;
    _ = receipt_index;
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

/// What the runtime hands out to a test that calls it without a socket: the answer to the last
/// call.
/// The driver of an engine a test builds by hand: one that issues nothing, with no SSH and no
/// diffs, as the reads it answers ask of its driver.
var test_mock: drivers.MockDriver = .{};

const TestSink = struct {
    answered: ?runtime.Answer = null,

    pub fn applied(_: *TestSink, _: *const core.State) void {}
    pub fn answer(s: *TestSink, a: runtime.Answer) void {
        s.answered = a;
    }
    pub fn publish(_: *TestSink, _: *const core.Outputs) void {}
};

/// An engine whose runtime is open on `ops`, with no socket, and computers with checkpoints
/// taken of them (each labelled with its number), forked from one another:
///
/// - `main` (1): checkpoints 1 and 2, then 5 after the forks;
/// - `fork` (2), forked from `main` at 2: checkpoint 3, and dropped since;
/// - `grand` (3), forked from `fork` at 3: checkpoint 4, and dropped since;
/// - `side` (4), forked from `main` at 1: checkpoint 6, and dropped since;
/// - `later` (5), forked from `main` at 5: checkpoint 7;
/// - `inherit` (6), forked from `later` at 2, which `later` holds from `main`: checkpoint 8.
///
/// No more than three computers are there at once, as the tiny limits allow.
/// Only what reads need is made; `gpa` is what the reads allocate with.
fn readyForReads(e: *Engine, gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    var host = try openForReads(e, gpa, ops);
    const id = struct {
        fn computer(n: u64) api.ComputerId {
            return @fromBackingInt(n);
        }
        fn checkpoint(n: u64) api.CheckpointId {
            return @fromBackingInt(n);
        }
        fn take(n: u64, label: []const u8) !api.MutationCall {
            return .{ .checkpoints = .{ .create = .{ .computer = computer(n), .label = try api.Label.init(label) } } };
        }
        fn fork(n: u64, at: u64, name: []const u8) !api.MutationCall {
            return .{ .checkpoints = .{ .fork = .{ .computer = computer(n), .checkpoint = checkpoint(at), .name = try api.ComputerName.init(name) } } };
        }
    };
    // A drop takes its checkpoint first: `fork`'s is 5, `side`'s 8 and `grand`'s 9, so `five`
    // is 6, `six` 7, `seven` 10 and `eight` 11.
    const calls = [_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
        .{ .network = .{ .allow_host = .{ .computer = id.computer(1), .host = try api.Host.init("pypi.org") } } },
        try id.take(1, "one"),
        try id.take(1, "two"),
        try id.fork(1, 2, "fork"),
        try id.take(2, "three"),
        try id.fork(2, 3, "grand"),
        try id.take(3, "four"),
        .{ .computers = .{ .drop = .{ .computer = id.computer(2) } } },
        try id.take(1, "five"),
        try id.fork(1, 1, "side"),
        try id.take(4, "six"),
        .{ .computers = .{ .drop = .{ .computer = id.computer(4) } } },
        .{ .computers = .{ .drop = .{ .computer = id.computer(3) } } },
        try id.fork(1, 6, "later"),
        try id.take(5, "seven"),
        try id.fork(5, 2, "inherit"),
        try id.take(6, "eight"),
    };
    errdefer e.rt.close(.crash);
    errdefer std.testing.allocator.destroy(e.reply);
    for (&calls) |*call| try host.run(call.*);
}

/// An engine whose runtime is open on `ops`, with no socket and nothing in it but a session of
/// the host's; `gpa` is what the reads allocate with.
fn openForReads(e: *Engine, gpa: std.mem.Allocator, ops: *const sys.Sys) !HostCalls {
    const setup_gpa = std.testing.allocator;
    e.gpa = gpa;
    e.ops = ops;
    e.now_ns = 0;
    e.accept_paused_until = null;
    e.indexes = .empty;
    e.opts = .{ .data = "/data", .driver = test_mock.driver(), .ops = ops };
    e.reply = try setup_gpa.create(api.ReplyBody);
    errdefer setup_gpa.destroy(e.reply);
    try e.rt.open(setup_gpa, ops, .{ .data = "/data", .segment_size_max = 700 });
    errdefer e.rt.close(.crash);
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.register, 0, 0, ""), "", &sink);
    return .{ .e = e, .session = @backingInt(sink.answered.?.registered) };
}

/// Calls of the host a test makes of an engine's runtime, without a socket.
const HostCalls = struct {
    e: *Engine,
    session: u64,
    number: u64 = 1,

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    /// Makes `call`, which must be accepted, and answers every effect it starts as done.
    fn run(h: *HostCalls, call: api.MutationCall) !void {
        const e = h.e;
        var sink: TestSink = .{};
        const body = try std.testing.allocator.create([api.body_size_max]u8);
        defer std.testing.allocator.destroy(body);
        const request: api.Request = .{ .history = e.rt.state().history, .call = call };
        const bytes = try api.encodeToBuffer(api.Request, &request, body);
        try e.rt.call(.host, header(.request, h.session, h.number, bytes), bytes, &sink);
        h.number += 1;
        switch (sink.answered.?) {
            .reply => |r| switch (r) {
                .accepted => {},
                .refused => |code| {
                    std.debug.print("setting up for reads: refused {t}\n", .{code});
                    return error.TestUnexpectedResult;
                },
            },
            .refused => |code| {
                std.debug.print("setting up for reads: refused {t}\n", .{code});
                return error.TestUnexpectedResult;
            },
            .registered => return error.TestUnexpectedResult,
        }
        // The driver answers every effect under way: done.
        while (e.rt.state().operations.len > 0) {
            const row = e.rt.state().operations.items[0].effectRow();
            try e.rt.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } }, &sink);
        }
    }
};

fn answerOneRead(gpa: std.mem.Allocator, e: *Engine, read_call: *const api.ReadCall) !void {
    const prev_gpa = e.gpa;
    e.gpa = gpa;
    defer {
        e.dropIndexes();
        e.gpa = prev_gpa;
    }
    switch (try e.answer(read_call)) {
        .reply, .snapshot => {},
        .text_chunks => |text| gpa.free(text),
    }
    switch (e.reply.*) {
        .read => |r| switch (r) {
            .refused => |code| {
                std.debug.print("{t} refused: {t}\n", .{ std.meta.activeTag(read_call.*), code });
                return error.TestUnexpectedResult;
            },
            else => {},
        },
        .call => return error.TestUnexpectedResult,
    }
}

test "the answers to every read and to an export, every allocation failed" {
    const setup_gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(setup_gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try setup_gpa.create(Engine);
    defer setup_gpa.destroy(e);
    try readyForReads(e, setup_gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        setup_gpa.destroy(e.reply);
    }
    // A driver whose computers' records hold file changes: `checkpoints.diff` reads them.
    e.opts.driver.supports_diff = true;
    const st = e.rt.state();
    const main = st.computers.items[0].id;
    const one: api.CheckpointId = @fromBackingInt(1);
    const two: api.CheckpointId = @fromBackingInt(2);
    // A receipt is named by the checkpoint it ends at.
    const receipt: api.ReceiptId = @fromBackingInt(2);
    const grand: api.ComputerId = @fromBackingInt(3);
    const four: api.CheckpointId = @fromBackingInt(4);
    // From `main` through `fork`, dropped, to `grand`.
    const across: api.ReceiptGet = .{ .between = .{ .computer = grand, .from = one, .to = four } };
    const reads = [_]api.ReadCall{
        .{ .engine = .status },
        .{ .engine = .snapshot },
        .{ .computers = .list },
        .{ .computers = .{ .get = .{ .computer = main } } },
        .{ .network = .{ .list_hosts = .{ .computer = main } } },
        .{ .secrets = .{ .list = .{ .after = null } } },
        .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
        .{ .checkpoints = .{ .diff = .{ .computer = main, .from = one, .to = two, .after = null } } },
        .{ .links = .{ .list_pending = .{ .after = null } } },
        .{ .ports = .{ .list = .{ .computer = null } } },
        .{ .record = .{ .query = .{ .computer = main, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
        .{ .record = .{ .head = .{ .computer = main } } },
        .{ .record = .{ .verify = .{ .computer = main } } },
        .{ .record = .{ .query = .{ .computer = null, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
        .{ .record = .{ .head = .{ .computer = null } } },
        .{ .record = .{ .verify = .{ .computer = null } } },
        .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = null } } },
        .{ .receipts = .{ .get = .{ .by_id = receipt } } },
        .{ .receipts = .{ .get = .{ .between = .{ .computer = main, .from = one, .to = two } } } },
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = receipt }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } },
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = receipt }, .format = .jsonl, .include_record = true, .include_diffs = false, .dest_path = null } } },
        .{ .receipts = .{ .get = across } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .jsonl, .include_record = true, .include_diffs = false, .dest_path = null } } },
        // A bundle written, then written again over the earlier one, which is listed first.
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = receipt }, .format = .bundle, .include_record = true, .include_diffs = true, .dest_path = try api.Path.init("/out") } } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .bundle, .include_record = true, .include_diffs = false, .dest_path = try api.Path.init("/out") } } },
    };
    for (&reads) |*read_call| {
        try std.testing.checkAllAllocationFailures(setup_gpa, answerOneRead, .{ e, read_call });
    }
}

test "a read the engine has no memory to answer closes its connection, and the engine goes on" {
    const setup_gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(setup_gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var failing: std.testing.FailingAllocator = .init(setup_gpa, .{});
    const e = try setup_gpa.create(Engine);
    defer setup_gpa.destroy(e);
    try readyForReads(e, failing.allocator(), &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        setup_gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.read_request = try setup_gpa.create(api.Read);
    defer setup_gpa.destroy(e.read_request);
    e.out_buf = try setup_gpa.create(socket.FrameBuf);
    defer setup_gpa.destroy(e.out_buf);
    e.projection = try setup_gpa.create(core.projection.Projection);
    defer setup_gpa.destroy(e.projection);
    e.chunk = try setup_gpa.create(api.StateChunk);
    defer setup_gpa.destroy(e.chunk);
    const main = e.rt.state().computers.items[0].id;
    // From `main` through `fork`, dropped, to `grand`.
    const across: api.ReceiptGet = .{ .between = .{ .computer = @fromBackingInt(3), .from = @fromBackingInt(1), .to = @fromBackingInt(4) } };
    // Reads that take memory to answer: the whole state, a list made from the record, an export
    // of one receipt and of one across forks, and the engine's whole record.
    const reads = [_]api.ReadCall{
        .{ .engine = .snapshot },
        .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
        .{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(2) }, .format = .markdown, .include_record = true, .include_diffs = false, .dest_path = null } } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } },
        .{ .record = .{ .query = .{ .computer = null, .since_ns = null, .until_ns = null, .kinds = null, .is = .all, .limit = null, .after_seq = null } } },
    };
    for (reads) |read_call| {
        // The read with its first allocation failed, then its second, and so on, until it runs
        // with every allocation it makes.
        var at: usize = 0;
        while (true) : (at += 1) {
            var fds: [2]sys.Fd = undefined;
            try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
            defer sys.close(fds[1]);
            var c: Conn = .{ .fd = fds[0], .ready = true };
            // As every connection of the engine: an answer larger than the socket holds waits in
            // the connection's queue, never in a send.
            try socket.setNonBlocking(c.fd);
            var body_buf: [256]u8 = undefined;
            const request: api.Read = .{ .history = e.rt.state().history, .call = read_call };
            const body = try api.encodeToBuffer(api.Read, &request, &body_buf);
            const msg: socket.Message = .{
                .header = .{ .version = api.version, .kind = .read, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = 0, .number = 0 },
                .body = body,
            };
            failing.fail_index = failing.alloc_index + at;
            failing.has_induced_failure = false;
            const closed = e.stats.load(.closed_out_of_memory);
            e.read(&c, &msg);
            failing.fail_index = std.math.maxInt(usize);
            const memory = !failing.has_induced_failure;
            // Without memory the read is not answered: its connection is closed, and its client
            // sends it again. With memory, the same engine answers it.
            const live = c.live();
            if (live) e.closeConn(&c);
            if (live != memory) {
                std.debug.print("{t} with allocation {d} failed {}: the connection is live {}\n", .{ std.meta.activeTag(read_call), at, !memory, live });
                return error.TestUnexpectedResult;
            }
            try std.testing.expectEqual(closed + @intFromBool(!memory), e.stats.load(.closed_out_of_memory));
            if (memory) {
                // The read was failed at each allocation it makes, at least one.
                try std.testing.expect(at > 0);
                break;
            }
        }
    }
}

test "a follower that takes its events is active, and one that stopped reading is closed first to make room" {
    const gpa = std.testing.allocator;
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    e.gpa = gpa;
    e.opts = .{ .data = "/data", .driver = test_mock.driver() };
    e.stats = .{};
    e.conns = @splat(.{});
    e.accept_paused_until = null;
    e.now_ns = 0;
    var peers: [followers_max + 1]sys.Fd = @splat(-1);
    defer for (peers) |fd| if (fd >= 0) sys.close(fd);
    defer for (&e.conns) |*c| e.closeConn(c);
    // As many followers as may follow at once, and one more, the last to follow. The first
    // followed first, and none has sent a byte since it followed.
    for (e.conns[0 .. followers_max + 1], &peers, 1..) |*c, *peer, at| {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        peer.* = fds[1];
        c.* = .{ .fd = fds[0], .ready = true, .follow = .{ .history = @fromBackingInt(1), .after = 0 }, .last_active_ns = at };
        try socket.setNonBlocking(c.fd);
    }
    const events: [4096]u8 = @splat(0xee);
    // Every follower but the first is sent events until its socket is full: it stopped reading.
    e.now_ns = 100;
    for (e.conns[1..followers_max]) |*c| {
        while (c.live() and c.pending() == 0) e.queue(c, &events);
        try std.testing.expect(c.live());
    }
    // Later, more events: the first follower takes them, and the others take none.
    e.now_ns = 200;
    for (e.conns[0..followers_max]) |*c| e.queue(c, &events);
    // One more follows: the follower closed to make room is one that stopped reading.
    e.roomForFollower(&e.conns[followers_max]);
    if (!e.conns[0].live() or e.conns[1].live()) {
        std.debug.print("closed: the follower that reads {}, the first that stopped {}\n", .{ !e.conns[0].live(), !e.conns[1].live() });
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.closed_followers));
    try std.testing.expect(e.conns[followers_max].live());
}

test "a full engine refuses a newcomer with engine_unreachable, and never closes a peer it owes answers to make room" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    e.gpa = gpa;
    e.ops = &ops;
    e.opts = .{ .data = "/data", .driver = test_mock.driver(), .ops = &ops };
    e.stats = .{};
    e.conns = @splat(.{});
    e.accept_paused_until = null;
    e.now_ns = 0;
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    var peers: [conns_max]sys.Fd = @splat(-1);
    defer for (peers) |fd| if (fd >= 0) sys.close(fd);
    defer for (&e.conns) |*c| e.closeConn(c);
    // Every place is taken by a connection owed an answer; one in three's peer ended its side.
    for (&e.conns, &peers, 1..) |*c, *peer, at| {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        peer.* = try connOf(c, fds);
        c.last_active_ns = at;
        c.draining = at % 3 == 0;
        try c.out.appendSlice(gpa, "owed");
    }
    const newcomer = blk: {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        try e.acceptOne(fds[0]);
        break :blk fds[1];
    };
    defer sys.close(newcomer);
    // The newcomer is told, then closed; every peer owed an answer is still there.
    var want_buf: socket.FrameBuf = undefined;
    const body: api.ErrorMsg = .{ .code = .engine_unreachable };
    const want = socket.encodeMessage(&want_buf, .error_msg, 0, 0, &socket.no_nonce, &body);
    var got: [256]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const k = std.c.read(newcomer, got[n..].ptr, got.len - n);
        if (k <= 0) break;
        n += @intCast(k);
    }
    try std.testing.expectEqualSlices(u8, want, got[0..n]);
    for (&e.conns) |*c| try std.testing.expect(c.live() and c.pending() == 4);
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.refused_full));
    try std.testing.expectEqual(@as(u64, 0), e.stats.load(.closed_idle));
    // A connection owed nothing is closed to make room, and the next newcomer is taken.
    e.conns[4].out.clearRetainingCapacity();
    {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        defer sys.close(fds[1]);
        try e.acceptOne(fds[0]);
    }
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.closed_idle));
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.accepted));
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.refused_full));
}

/// A follow for `c` from `f`, as it arrives from its peer.
fn followFrom(e: *Engine, c: *Conn, f: api.Follow) !void {
    var body_buf: [256]u8 = undefined;
    const body = try api.encodeToBuffer(api.Follow, &f, &body_buf);
    const msg: socket.Message = .{
        .header = .{ .version = api.version, .kind = .follow, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = 0, .number = 0 },
        .body = body,
    };
    e.startFollow(c, &msg);
}

test "a follow told to resync takes no follower's place, and one that follows takes the place of the least active" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.batch = try gpa.create(core.events.Batch);
    defer gpa.destroy(e.batch);
    var peers: [followers_max + 2]sys.Fd = @splat(-1);
    defer for (peers) |fd| if (fd >= 0) sys.close(fd);
    defer for (&e.conns) |*c| e.closeConn(c);
    const st = e.rt.state();
    // As many followers as may follow at once, each with every event: none has bytes waiting.
    // The first followed first.
    const current: Follow = .{ .history = st.history, .after = @backingInt(st.lastEvent()) };
    for (e.conns[0 .. followers_max + 2], &peers, 1..) |*c, *peer, at| {
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        peer.* = fds[1];
        c.* = .{ .fd = fds[0], .ready = true, .follow = current, .last_active_ns = at };
        try socket.setNonBlocking(c.fd);
    }
    const late = &e.conns[followers_max];
    late.follow = null;
    const later = &e.conns[followers_max + 1];
    later.follow = null;
    // One more asks to follow a history that is not this one: it is told to resync, and follows
    // nothing. Every follower keeps its place.
    try followFrom(e, late, .{ .history = @fromBackingInt(@backingInt(st.history) +% 1), .after = @fromBackingInt(0) });
    try std.testing.expect(late.live());
    try std.testing.expect(late.follow == null);
    for (e.conns[0..followers_max], 0..) |*c, i| if (!c.live()) {
        std.debug.print("a follow told to resync closed follower {d}\n", .{i});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(u64, 0), e.stats.load(.closed_followers));
    // It follows this history: it takes the place of the follower active least recently.
    try followFrom(e, late, .{ .history = st.history, .after = st.lastEvent() });
    try std.testing.expect(late.live());
    try std.testing.expect(late.follow != null);
    try std.testing.expect(!e.conns[0].live());
    for (e.conns[1..followers_max]) |*c| try std.testing.expect(c.live());
    try std.testing.expectEqual(@as(u64, 1), e.stats.load(.closed_followers));
    // A follower active more recently than every other stops reading: its bytes wait. When one
    // more follows, it is closed before the follower active least recently, which has none.
    const stalled = &e.conns[5];
    const events: [4096]u8 = @splat(0xee);
    e.now_ns = 1000;
    while (stalled.live() and stalled.pending() == 0) e.queue(stalled, &events);
    try std.testing.expect(stalled.live());
    try followFrom(e, later, .{ .history = st.history, .after = st.lastEvent() });
    try std.testing.expect(later.live());
    try std.testing.expect(!stalled.live());
    try std.testing.expect(e.conns[1].live());
    try std.testing.expectEqual(@as(u64, 2), e.stats.load(.closed_followers));
}

/// The receipt `target` names, which must be one.
fn receiptFor(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded, target: api.ReceiptGet) !receipts.Receipt {
    return switch (try e.resolveReceipt(arena, loaded, target, .kept)) {
        .ok => |found| found.receipt,
        .refused => |code| {
            std.debug.print("{any} refused: {t}\n", .{ target, code });
            return error.TestUnexpectedResult;
        },
    };
}

/// Why `target` names no receipt.
fn refusalFor(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded, target: api.ReceiptGet) !api.ErrorCode {
    return switch (try e.resolveReceipt(arena, loaded, target, .kept)) {
        .ok => {
            std.debug.print("{any} is a receipt\n", .{target});
            return error.TestUnexpectedResult;
        },
        .refused => |code| code,
    };
}

fn expectReply(a: Engine.Answered) !void {
    switch (a) {
        .reply => {},
        .snapshot => return error.TestUnexpectedResult,
        .text_chunks => |text| {
            std.testing.allocator.free(text);
            return error.TestUnexpectedResult;
        },
    }
}

fn spanOf(computer: u64, from: u64, to: u64) api.ReceiptGet {
    return .{ .between = .{ .computer = @fromBackingInt(computer), .from = @fromBackingInt(from), .to = @fromBackingInt(to) } };
}

/// The scope each line of `r` was read from, one letter run per computer: `c1 c2 c3` for lines
/// of `c1`, then of `c2`, then of `c3`.
fn scopesOf(arena: std.mem.Allocator, r: *const receipts.Receipt) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var last: []const u8 = "";
    for (r.lines) |*l| {
        const c = receipts.strField(l.object, "computer").?;
        if (std.mem.eql(u8, c, last)) continue;
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, c);
        last = c;
    }
    return out.items;
}

/// The lines of `computer`'s record after checkpoint `after`, or from its start, up to and with
/// checkpoint `upto`.
fn recordSpan(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded, computer: u64, after: ?u64, upto: u64) ![]const receipts.Line {
    const p = switch (try e.indexed(arena, @fromBackingInt(computer))) {
        .ok => |p| p,
        .refused => return error.TestUnexpectedResult,
    };
    const start = if (after) |a| p.taken()[p.index.takenOf(a).?].at.seq else 0;
    return switch (try e.spanOf(arena, loaded, &p, start, p.taken()[p.index.takenOf(upto).?].at.seq)) {
        .ok => |lines| lines,
        .refused => error.TestUnexpectedResult,
    };
}

fn expectSameLines(want: []const []const receipts.Line, got: []const receipts.Line) !void {
    var at: usize = 0;
    for (want) |part| {
        for (part) |*l| {
            try std.testing.expect(at < got.len);
            try std.testing.expectEqualStrings(l.raw, got[at].raw);
            at += 1;
        }
    }
    try std.testing.expectEqual(at, got.len);
}

test "a receipt runs from a checkpoint of an ancestor to one of a fork, through a computer dropped since" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);

    // `main` 1 → `grand` 4: what `main` did after 1 up to the fork at 2, all `fork` did up to
    // the fork at 3, and all `grand` did up to 4.
    const across = try receiptFor(e, arena, &loaded, spanOf(3, 1, 4));
    try std.testing.expectEqualStrings("c1 c2 c3", try scopesOf(arena, &across));
    try expectSameLines(&.{
        try recordSpan(e, arena, &loaded, 1, 1, 2),
        try recordSpan(e, arena, &loaded, 2, null, 3),
        try recordSpan(e, arena, &loaded, 3, null, 4),
    }, across.lines);
    try std.testing.expectEqual(@as(?u64, 1), across.from_checkpoint);
    try std.testing.expectEqual(@as(u64, 4), across.to_checkpoint);
    try std.testing.expectEqualStrings("c3", across.computer);
    const until_one = try recordSpan(e, arena, &loaded, 1, null, 1);
    try std.testing.expectEqualStrings(until_one[until_one.len - 1].time, across.from_time.?);
    try std.testing.expectEqualStrings(across.lines[across.lines.len - 1].time, across.to_time);

    // From the checkpoint a fork was made from: none of the parent's lines.
    const from_fork = try receiptFor(e, arena, &loaded, spanOf(3, 2, 4));
    try expectSameLines(&.{ try recordSpan(e, arena, &loaded, 2, null, 3), try recordSpan(e, arena, &loaded, 3, null, 4) }, from_fork.lines);
    const from_grand_fork = try receiptFor(e, arena, &loaded, spanOf(3, 3, 4));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 3, null, 4)}, from_grand_fork.lines);
    const side = try receiptFor(e, arena, &loaded, spanOf(4, 1, 7));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 4, null, 7)}, side.lines);
    // The dropped computer's own receipts still read, and one computer's span is as before.
    const of_dropped = try receiptFor(e, arena, &loaded, spanOf(2, 1, 3));
    try std.testing.expectEqualStrings("c1 c2", try scopesOf(arena, &of_dropped));
    try std.testing.expectEqual(@as(usize, 0), (try receiptFor(e, arena, &loaded, spanOf(3, 4, 4))).lines.len);
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 1, 1, 6)}, (try receiptFor(e, arena, &loaded, spanOf(1, 1, 6))).lines);

    // A fork made at a checkpoint its source holds from its own source: none of the source's
    // lines, and those of `main` up to that checkpoint.
    const inherited = try receiptFor(e, arena, &loaded, spanOf(6, 2, 11));
    try std.testing.expectEqualStrings("c6", try scopesOf(arena, &inherited));
    try expectSameLines(&.{try recordSpan(e, arena, &loaded, 6, null, 11)}, inherited.lines);
    const inherited_from_one = try receiptFor(e, arena, &loaded, spanOf(6, 1, 11));
    try expectSameLines(&.{ try recordSpan(e, arena, &loaded, 1, 1, 2), try recordSpan(e, arena, &loaded, 6, null, 11) }, inherited_from_one.lines);
    try std.testing.expectEqual(until_one[until_one.len - 1].time_ns, inherited_from_one.from_time_ns.?);

    // A checkpoint off the way down is none of the fork's past.
    const Refusal = struct { target: api.ReceiptGet, code: api.ErrorCode };
    for ([_]Refusal{
        // Taken of `main` after the fork at 2.
        .{ .target = spanOf(3, 6, 4), .code = .unknown_checkpoint },
        // A sibling's, and a cousin's.
        .{ .target = spanOf(3, 7, 4), .code = .unknown_checkpoint },
        .{ .target = spanOf(4, 3, 7), .code = .unknown_checkpoint },
        // Taken of `main` after `side` was forked from it at 1.
        .{ .target = spanOf(4, 2, 7), .code = .unknown_checkpoint },
        // Taken of `main` after 2, and taken of `later` itself: `inherit` holds neither.
        .{ .target = spanOf(6, 6, 11), .code = .unknown_checkpoint },
        .{ .target = spanOf(6, 10, 11), .code = .unknown_checkpoint },
        // The save `fork` took before its drop is none of `inherit`'s past either.
        .{ .target = spanOf(6, 5, 11), .code = .unknown_checkpoint },
        // No checkpoint is numbered 0.
        .{ .target = spanOf(6, 0, 11), .code = .unknown_checkpoint },
        // An end that is not the computer's, an end before the start, no checkpoint at all.
        .{ .target = spanOf(3, 1, 3), .code = .unknown_checkpoint },
        .{ .target = spanOf(1, 2, 1), .code = .unknown_checkpoint },
        .{ .target = spanOf(3, 99, 4), .code = .unknown_checkpoint },
        .{ .target = spanOf(99, 1, 4), .code = .unknown_computer },
    }) |case| {
        try std.testing.expectEqual(case.code, try refusalFor(e, arena, &loaded, case.target));
    }

    // A secret's value in a line of an ancestor refuses the receipt that holds that line, read
    // or exported, and not one that leaves it out.
    try e.rt.vault.put(@fromBackingInt(77), "two");
    defer e.rt.vault.remove(@fromBackingInt(77));
    const leaks = [_]api.ReadCall{
        .{ .receipts = .{ .get = spanOf(3, 1, 4) } },
        .{ .receipts = .{ .@"export" = .{ .target = spanOf(3, 1, 4), .format = .jsonl, .include_record = false, .include_diffs = false, .dest_path = null } } },
    };
    for (&leaks) |*call| {
        try expectReply(try e.answer(call));
        try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    }
    try expectReply(try e.answer(&.{ .receipts = .{ .get = spanOf(3, 2, 4) } }));
    try std.testing.expectEqual(@as(u64, 2), @backingInt(e.reply.read.receipts_get.summary.from.?));
    // `main`'s line labelled `two` is in the inherited span from 1, and not in the one from 2.
    try expectReply(try e.answer(&.{ .receipts = .{ .get = spanOf(6, 1, 11) } }));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    try expectReply(try e.answer(&.{ .receipts = .{ .get = spanOf(6, 2, 11) } }));
    try std.testing.expectEqual(@as(u64, 11), @backingInt(e.reply.read.receipts_get.summary.to.?));
}

test "a span across forks exports as the engine renders it" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    for ([_][3]u64{ .{ 6, 2, 11 }, .{ 6, 1, 11 } }) |span| {
        const call: api.ReadCall = .{ .receipts = .{ .@"export" = .{ .target = spanOf(span[0], span[1], span[2]), .format = .jsonl, .include_record = true, .include_diffs = false, .dest_path = null } } };
        const text = switch (try e.answer(&call)) {
            .text_chunks => |t| t,
            .reply, .snapshot => return error.TestUnexpectedResult,
        };
        defer gpa.free(text);
        var want: [128]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, text, try std.fmt.bufPrint(&want, "{{\"v\":2,\"kind\":\"receipt\",\"receipt\":11,\"computer\":\"c6\",\"from_checkpoint\":{d},", .{span[1]})));
        // `main`'s lines are in the span from 1 only.
        try std.testing.expectEqual(span[1] == 1, std.mem.indexOf(u8, text, "\"computer\":\"c1\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "\"computer\":\"c5\"") == null);
    }
    for ([_]u64{ 3, 6, 10 }) |from| {
        try expectReply(try e.answer(&.{ .receipts = .{ .@"export" = .{ .target = spanOf(6, from, 11), .format = .markdown, .include_record = false, .include_diffs = false, .dest_path = null } } }));
        try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, e.reply.read.refused);
    }
}

/// Fields a test writes in a line, after the line's own.
const TestFields = struct {
    fields: []const struct { []const u8, std.json.Value },

    pub fn writeFields(f: TestFields, jw: *json.Stringify) json.Error!void {
        for (f.fields) |field| {
            try jw.objectField(field[0]);
            try jw.write(field[1]);
        }
    }
};

/// A record for `computer` the engine never made: its `computer_added` line with `added`, if
/// any, then checkpoint `taken` taken of it.
fn writeRecord(e: *Engine, computer: u64, added: ?[]const struct { []const u8, std.json.Value }, taken: u64) !void {
    const scope = try e.rt.recording.scopeFor(computer);
    const time_ns: i64 = 1_800_000_000_000_000_000;
    if (added) |fields| try scope.append(time_ns, "computer_added", .{ .outside_fact = .recorder }, TestFields{ .fields = fields });
    try scope.append(time_ns, "computer_checkpoint", .{ .outside_fact = .recorder }, TestFields{ .fields = &.{
        .{ "checkpoint", .{ .integer = @intCast(taken) } },
        .{ "taken", .{ .bool = true } },
    } });
    try scope.commit();
}

/// Sets up `e` on `ops` with the lineage records the lineage tests read.
fn setupLineageEngine(e: *Engine, gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    try readyForReads(e, gpa, ops);
    errdefer {
        e.dropIndexes();
        e.rt.close(.crash);
        std.testing.allocator.destroy(e.reply);
    }
    const int = struct {
        fn of(n: i64) std.json.Value {
            return .{ .integer = n };
        }
    }.of;
    // Each computer `n` takes checkpoint `n + 50`.
    // 50 and 51 name each other as parents.
    try writeRecord(e, 50, &.{ .{ "parent_computer", int(51) }, .{ "parent_checkpoint", int(101) } }, 100);
    try writeRecord(e, 51, &.{ .{ "parent_computer", int(50) }, .{ "parent_checkpoint", int(100) } }, 101);
    // Its own parent; a parent named in part; a parent that is no number; a parent with no
    // record; no `computer_added` line and no row in the state.
    try writeRecord(e, 52, &.{ .{ "parent_computer", int(52) }, .{ "parent_checkpoint", int(1) } }, 102);
    try writeRecord(e, 53, &.{ .{ "parent_computer", int(1) }, .{ "parent_checkpoint", .null } }, 103);
    try writeRecord(e, 54, &.{ .{ "parent_computer", .{ .string = "1" } }, .{ "parent_checkpoint", int(1) } }, 104);
    try writeRecord(e, 57, &.{ .{ "parent_computer", int(77) }, .{ "parent_checkpoint", int(1) } }, 107);
    try writeRecord(e, 58, null, 108);
    // Written before lines named the parent computer: the one whose record took checkpoint 2,
    // or none.
    try writeRecord(e, 55, &.{.{ "parent_checkpoint", int(2) }}, 105);
    try writeRecord(e, 56, &.{.{ "parent_checkpoint", int(999) }}, 106);
    // Written so, beside a record that does not read: the search passes over it to the record
    // that took 114.
    {
        const scope = try e.rt.recording.scopeFor(63);
        try scope.append(1_800_000_000_000_000_000, "computer_checkpoint", .{ .outside_fact = .recorder }, TestFields{ .fields = &.{} });
        try scope.commit();
    }
    try writeRecord(e, 64, null, 114);
    try writeRecord(e, 65, &.{.{ "parent_checkpoint", int(114) }}, 115);
    // Forked from `side` at 1, which `side` was itself forked at and took no checkpoint of;
    // forked from `fork` at 1, which `fork` holds from `main`.
    try writeRecord(e, 59, &.{ .{ "parent_computer", int(4) }, .{ "parent_checkpoint", int(1) } }, 109);
    try writeRecord(e, 60, &.{ .{ "parent_computer", int(2) }, .{ "parent_checkpoint", int(1) } }, 110);
    // Forked from `fork` at 6, which `main` took after `fork` was forked at 2: `fork` does not
    // hold 6, so walking past `fork` must refuse rather than reaching `main`'s 6.
    try writeRecord(e, 62, &.{ .{ "parent_computer", int(2) }, .{ "parent_checkpoint", int(6) } }, 112);
    // Set up, not forked: no earlier checkpoint is in its past.
    try writeRecord(e, 61, &.{ .{ "parent_computer", .null }, .{ "parent_checkpoint", .null } }, 111);
}

const LineageCase = union(enum) {
    refusal: struct { computer: u64, from: u64, to: u64, code: api.ErrorCode },
    legacy,
    through,
    past_damage,
    held,
};

fn runLineageCase(gpa: std.mem.Allocator, e: *Engine, case: LineageCase) !void {
    const prev_gpa = e.gpa;
    e.gpa = gpa;
    defer {
        e.dropIndexes();
        e.gpa = prev_gpa;
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    switch (case) {
        .refusal => |r| {
            std.testing.expectEqual(r.code, try refusalFor(e, arena, &loaded, spanOf(r.computer, r.from, r.to))) catch |err| {
                std.debug.print("computer {d}\n", .{r.computer});
                return err;
            };
        },
        .legacy => {
            const legacy = try receiptFor(e, arena, &loaded, spanOf(55, 1, 105));
            try expectSameLines(&.{ try recordSpan(e, arena, &loaded, 1, 1, 2), try recordSpan(e, arena, &loaded, 55, null, 105) }, legacy.lines);
        },
        .through => {
            const through = try receiptFor(e, arena, &loaded, spanOf(59, 1, 109));
            try expectSameLines(&.{try recordSpan(e, arena, &loaded, 59, null, 109)}, through.lines);
        },
        .past_damage => {
            const past_damage = try receiptFor(e, arena, &loaded, spanOf(65, 114, 115));
            try expectSameLines(&.{try recordSpan(e, arena, &loaded, 65, null, 115)}, past_damage.lines);
        },
        .held => {
            const held = try receiptFor(e, arena, &loaded, spanOf(60, 1, 110));
            try expectSameLines(&.{try recordSpan(e, arena, &loaded, 60, null, 110)}, held.lines);
        },
    }
}

const lineage_cases = [_]LineageCase{
    .{ .refusal = .{ .computer = 50, .from = 1, .to = 100, .code = .log_damaged } },
    .{ .refusal = .{ .computer = 52, .from = 1, .to = 102, .code = .log_damaged } },
    .{ .refusal = .{ .computer = 53, .from = 1, .to = 103, .code = .log_damaged } },
    .{ .refusal = .{ .computer = 54, .from = 1, .to = 104, .code = .log_damaged } },
    .{ .refusal = .{ .computer = 57, .from = 1, .to = 107, .code = .log_damaged } },
    .{ .refusal = .{ .computer = 58, .from = 1, .to = 108, .code = .log_damaged } },
    .{ .refusal = .{ .computer = 56, .from = 1, .to = 106, .code = .log_damaged } },
    .{ .refusal = .{ .computer = 62, .from = 1, .to = 112, .code = .unknown_checkpoint } },
    .{ .refusal = .{ .computer = 60, .from = 3, .to = 110, .code = .unknown_checkpoint } },
    .{ .refusal = .{ .computer = 61, .from = 1, .to = 111, .code = .unknown_checkpoint } },
    .{ .refusal = .{ .computer = 59, .from = 7, .to = 109, .code = .unknown_checkpoint } },
    .legacy,
    .through,
    .past_damage,
    .{ .refusal = .{ .computer = 63, .from = 1, .to = 113, .code = .log_damaged } },
    .held,
};

test "a lineage whose records do not agree is damage, and one written before parents were named is followed" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try setupLineageEngine(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    for (lineage_cases) |case| switch (case) {
        .refusal => |r| {
            std.testing.expectEqual(r.code, try refusalFor(e, arena, &loaded, spanOf(r.computer, r.from, r.to))) catch |err| {
                std.debug.print("computer {d}\n", .{r.computer});
                return err;
            };
        },
        .legacy => {
            const legacy = try receiptFor(e, arena, &loaded, spanOf(55, 1, 105));
            try expectSameLines(&.{ try recordSpan(e, arena, &loaded, 1, 1, 2), try recordSpan(e, arena, &loaded, 55, null, 105) }, legacy.lines);
        },
        .through => {
            const through = try receiptFor(e, arena, &loaded, spanOf(59, 1, 109));
            try expectSameLines(&.{try recordSpan(e, arena, &loaded, 59, null, 109)}, through.lines);
        },
        .past_damage => {
            const past_damage = try receiptFor(e, arena, &loaded, spanOf(65, 114, 115));
            try expectSameLines(&.{try recordSpan(e, arena, &loaded, 65, null, 115)}, past_damage.lines);
        },
        .held => {
            const held = try receiptFor(e, arena, &loaded, spanOf(60, 1, 110));
            try expectSameLines(&.{try recordSpan(e, arena, &loaded, 60, null, 110)}, held.lines);
        },
    };
}

test "lineages read across records the test wrote, every allocation failed" {
    const setup_gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(setup_gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try setup_gpa.create(Engine);
    defer setup_gpa.destroy(e);
    try setupLineageEngine(e, setup_gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        setup_gpa.destroy(e.reply);
    }
    for (lineage_cases) |case| {
        try std.testing.checkAllAllocationFailures(setup_gpa, runLineageCase, .{ e, case });
    }
}

/// Fails unless `dir` holds exactly `want`, by name in order.
fn expectEntries(ops: *const sys.Sys, dir: [:0]const u8, want: []const []const u8) !void {
    const names = try ops.listDir(std.testing.allocator, dir);
    defer sys.freeNames(std.testing.allocator, names);
    try std.testing.expectEqual(want.len, names.len);
    for (names, want) |n, w| try std.testing.expectEqualStrings(w, n);
}

test "a bundle stays only in the place of an empty directory or of an earlier bundle, which its marker tells apart" {
    var sim: io.sim_sys.SimSys = .init(std.testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var md = "new\n".*;
    const b: receipts.Bundle = .{ .receipt_md = &md, .record_jsonl = null, .diffs_json = null };

    // What came to the path after `unsafeDest` looked is swapped back as it was, and nothing
    // staged is left beside it: a directory of the user's, one that holds a file named as a
    // bundle's but no receipt, and ones that hold every file a bundle holds but no marker.
    for ([_][]const u8{ "/a/out/notes.txt", "/b/out/record.jsonl", "/e/out/receipt.md", "/f/out/diffs.json" }) |mine| {
        if (std.mem.eql(u8, mine, "/f/out/diffs.json")) {
            sim.writeDurable("/f/out/receipt.md", "my notes\n");
            sim.writeDurable("/f/out/record.jsonl", "mine\n");
        }
        sim.writeDurable(mine, "mine\n");
        const out = std.fs.path.dirname(mine).?;
        var out_buf: sys.PathBuf = undefined;
        const out_z = try sys.pathZ(&out_buf, "{s}", .{out});
        try std.testing.expectError(error.NotAllowed, writeBundle(&ops, out, &b));
        try std.testing.expectEqualStrings("mine\n", sim.contents(mine).?);
        if (std.mem.eql(u8, mine, "/f/out/diffs.json")) {
            try std.testing.expectEqualStrings("my notes\n", sim.contents("/f/out/receipt.md").?);
            try expectEntries(&ops, out_z, &.{ "diffs.json", "receipt.md", "record.jsonl" });
        } else try expectEntries(&ops, out_z, &.{std.fs.path.basename(mine)});
        var parent_buf: sys.PathBuf = undefined;
        try expectEntries(&ops, try sys.pathZ(&parent_buf, "{s}", .{std.fs.path.dirname(out).?}), &.{"out"});
    }

    // An earlier bundle is replaced, and removed; the new one carries its marker.
    sim.writeDurable("/c/out/" ++ bundle_marker, bundle_marker_text);
    sim.writeDurable("/c/out/receipt.md", "old\n");
    sim.writeDurable("/c/out/diffs.json", "old\n");
    try writeBundle(&ops, "/c/out", &b);
    try expectEntries(&ops, "/c/out", &.{ bundle_marker, "receipt.md" });
    try std.testing.expectEqualStrings("new\n", sim.contents("/c/out/receipt.md").?);
    try std.testing.expectEqualStrings(bundle_marker_text, sim.contents("/c/out/" ++ bundle_marker).?);
    try expectEntries(&ops, "/c", &.{"out"});

    // The earlier bundle is removed even when the flush after the swap fails. The flushes of
    // this write: the marker's, the receipt's, the new directory's, then its parent's.
    sim.writeDurable("/d/out/" ++ bundle_marker, bundle_marker_text);
    sim.writeDurable("/d/out/receipt.md", "old\n");
    sim.fault = .{ .at = sim.op_calls.get(.flush_dir) + 4, .op = .flush_dir, .effect = .fail };
    try std.testing.expectError(error.WriteFailed, writeBundle(&ops, "/d/out", &b));
    try std.testing.expect(sim.struck);
    try std.testing.expectEqualStrings("new\n", sim.contents("/d/out/receipt.md").?);
    try expectEntries(&ops, "/d", &.{"out"});
    try sim.expectNoLeaks();
}

/// The receipt of `facts` lines of `kind` with `fields`, then checkpoint 1, as `receipts.get`
/// answers it.
fn putReceiptOf(e: *Engine, arena: std.mem.Allocator, facts: usize, kind: []const u8, fields: []const u8) !*const api.Receipt {
    var text: std.ArrayList(u8) = .empty;
    for (0..facts) |i| try text.print(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"outside\":\"boundary\"}},\"is\":\"fact\",\"kind\":\"{s}\"{s}}}\n", .{ i + 1, kind, fields });
    try text.print(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{{\"engine_event\":1}},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":1}}\n", .{facts + 1});
    const lines = try receipts.parseLines(arena, text.items);
    const r = try receipts.receiptEndingAt("c1", lines, try receipts.marks(arena, lines), 1);
    try expectReply(try e.putReceipt(arena, &r, @fromBackingInt(1)));
    return switch (e.reply.read) {
        .receipts_get => |*got| got,
        else => error.TestUnexpectedResult,
    };
}

test "a receipt read holds as many facts as it has room for, counts the rest, and makes up no gap" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const room: usize = @FieldType(api.Receipt, "facts").capacity;
    for ([_]usize{ 0, 1, room - 1, room, room + 1, room + 70 }) |n| {
        const got = try putReceiptOf(e, arena.allocator(), n, "host_reached", ",\"host\":\"pypi.org\"");
        // Every fact it holds is one the record holds: a host reached, never a gap it made up.
        try std.testing.expectEqual(@min(n, room), got.facts.len);
        for (got.facts.constSlice()) |*f| try std.testing.expectEqual(api.FactKind.host_reached, f.kind);
        // The rest are counted, and only counted.
        try std.testing.expectEqual(@as(u32, @intCast(n -| room)), got.omitted_facts);
    }
}

test "a fact cut to fit a receipt read ends where a character ends" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // `{"path":"` then characters of two, three and four bytes, past the bound: each lands a
    // character across it at one offset or another.
    for ([_][]const u8{ "\u{e9}", "\u{20ac}", "\u{1d11e}" }) |c| for (0..4) |shift| {
        var fields: std.ArrayList(u8) = .empty;
        try fields.appendSlice(arena.allocator(), ",\"path\":\"");
        try fields.appendNTimes(arena.allocator(), 'a', shift);
        for (0..api.FactText.capacity / c.len + 1) |_| try fields.appendSlice(arena.allocator(), c);
        try fields.appendSlice(arena.allocator(), "\"");
        const got = try putReceiptOf(e, arena.allocator(), 1, "file_change", fields.items);
        const text = got.facts.constSlice()[0].text.slice();
        try std.testing.expect(text.len > api.FactText.capacity - 4);
        if (!std.unicode.utf8ValidateSlice(text)) {
            std.debug.print("a fact cut inside a character: ...{x}\n", .{text[text.len - 4 ..]});
            return error.TestUnexpectedResult;
        }
    };
}

test "a receipt read that would hand out a secret's value is refused before any fact is copied" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try e.rt.vault.put(@fromBackingInt(77), "ghp_SECRET");
    defer e.rt.vault.remove(@fromBackingInt(77));
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"ghp_SECRET.example"}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"engine_event":1},"is":"fact","kind":"computer_checkpoint","checkpoint":1}
        \\
    ;
    const lines = try receipts.parseLines(arena.allocator(), text);
    const r = try receipts.receiptEndingAt("c1", lines, try receipts.marks(arena.allocator(), lines), 1);
    try expectReply(try e.putReceipt(arena.allocator(), &r, @fromBackingInt(1)));
    try std.testing.expectEqual(api.ErrorCode.not_allowed, e.reply.read.refused);
    // The answer's memory holds no fact of the receipt refused, not even where the refusal does
    // not reach.
    try std.testing.expect(std.mem.indexOf(u8, std.mem.asBytes(e.reply), "ghp_SECRET") == null);
}

/// The answer to `call` as the engine hands it out: its reply encoded, or the text of an export.
/// The caller frees it with the engine's allocator.
fn answerBytes(e: *Engine, call: *const api.ReadCall) ![]u8 {
    return switch (try e.answer(call)) {
        .reply => try e.encodedAlloc(api.ReplyBody, e.reply),
        .text_chunks => |text| text,
        .snapshot => error.TestUnexpectedResult,
    };
}

/// Answers `call` with what the engine kept of each record, then with what an engine started
/// now would make of them, and expects the same bytes.
fn expectKeptAsMadeAnew(e: *Engine, call: *const api.ReadCall) !void {
    const kept = try answerBytes(e, call);
    defer e.gpa.free(kept);
    const held = e.indexes;
    e.indexes = .empty;
    defer {
        e.dropIndexes();
        e.indexes = held;
    }
    const anew = try answerBytes(e, call);
    defer e.gpa.free(anew);
    std.testing.expectEqualSlices(u8, anew, kept) catch |err| {
        std.debug.print("{any}: the index kept answers otherwise than one made anew\n", .{call.*});
        return err;
    };
}

/// Every read of checkpoints and receipts of computers 1 to `computers`, and of checkpoints 1 to
/// `checkpoints` and one past them, held to `expectKeptAsMadeAnew`.
fn expectIndexesAsMadeAnew(e: *Engine, computers: u64, checkpoints: u64) !void {
    var c: u64 = 1;
    while (c <= computers) : (c += 1) {
        const id: api.ComputerId = @fromBackingInt(c);
        for ([_]?u64{ null, 1 }) |after| {
            try expectKeptAsMadeAnew(e, &.{ .checkpoints = .{ .list = .{ .computer = id, .after = if (after) |a| @fromBackingInt(a) else null } } });
            try expectKeptAsMadeAnew(e, &.{ .receipts = .{ .list = .{ .computer = id, .since_ns = null, .until_ns = null, .after = if (after) |a| @fromBackingInt(a) else null } } });
        }
        var from: u64 = 1;
        while (from <= checkpoints) : (from += 1) {
            var to: u64 = 1;
            while (to <= checkpoints + 1) : (to += 1) {
                try expectKeptAsMadeAnew(e, &.{ .receipts = .{ .get = .{ .between = .{ .computer = id, .from = @fromBackingInt(from), .to = @fromBackingInt(to) } } } });
            }
        }
    }
    var cp: u64 = 1;
    while (cp <= checkpoints + 1) : (cp += 1) {
        try expectKeptAsMadeAnew(e, &.{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(cp) } } });
        try expectKeptAsMadeAnew(e, &.{ .receipts = .{ .@"export" = .{ .target = .{ .by_id = @fromBackingInt(cp) }, .format = .jsonl, .include_record = true, .include_diffs = true, .dest_path = null } } });
    }
}

test "the index of each record, kept between reads as the record grows, answers as one made anew" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    const id = struct {
        fn computer(n: u64) api.ComputerId {
            return @fromBackingInt(n);
        }
        fn checkpoint(n: u64) api.CheckpointId {
            return @fromBackingInt(n);
        }
    };
    // Each call, then every read, with each record's index kept from the reads before it: lines
    // taken by checkpoints, restores, forks that inherit a parent's checkpoints, and drops.
    const Step = struct { call: api.MutationCall, computers: u64, checkpoints: u64 };
    const steps = [_]Step{
        .{ .call = .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } }, .computers = 1, .checkpoints = 0 },
        .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = try api.Label.init("one") } } }, .computers = 1, .checkpoints = 1 },
        .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = null } } }, .computers = 1, .checkpoints = 2 },
        .{ .call = .{ .checkpoints = .{ .restore = .{ .computer = id.computer(1), .checkpoint = id.checkpoint(1) } } }, .computers = 1, .checkpoints = 3 },
        .{ .call = .{ .checkpoints = .{ .fork = .{ .computer = id.computer(1), .checkpoint = id.checkpoint(2), .name = try api.ComputerName.init("fork") } } }, .computers = 2, .checkpoints = 3 },
        .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(2), .label = try api.Label.init("on the fork") } } }, .computers = 2, .checkpoints = 4 },
        .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = try api.Label.init("main again") } } }, .computers = 2, .checkpoints = 5 },
        .{ .call = .{ .checkpoints = .{ .fork = .{ .computer = id.computer(2), .checkpoint = id.checkpoint(1), .name = try api.ComputerName.init("grand") } } }, .computers = 3, .checkpoints = 5 },
        .{ .call = .{ .computers = .{ .drop = .{ .computer = id.computer(2) } } }, .computers = 3, .checkpoints = 6 },
        .{ .call = .{ .checkpoints = .{ .create = .{ .computer = id.computer(3), .label = try api.Label.init("grand's") } } }, .computers = 3, .checkpoints = 7 },
        .{ .call = .{ .checkpoints = .{ .restore = .{ .computer = id.computer(3), .checkpoint = id.checkpoint(1) } } }, .computers = 3, .checkpoints = 8 },
    };
    try expectIndexesAsMadeAnew(e, 1, 0);
    for (steps, 0..) |step, i| {
        try host.run(step.call);
        expectIndexesAsMadeAnew(e, step.computers, step.checkpoints + 1) catch |err| {
            std.debug.print("after step {d}\n", .{i});
            return err;
        };
    }
    // Started again: the indexes are made from the files, then kept as the record grows.
    e.dropIndexes();
    e.rt.close(.clean);
    try e.rt.open(gpa, &ops, .{ .data = "/data", .segment_size_max = 700 });
    try expectIndexesAsMadeAnew(e, 3, 9);
    var again = try openSession(e);
    try again.run(.{ .checkpoints = .{ .create = .{ .computer = id.computer(1), .label = try api.Label.init("after a start") } } });
    try expectIndexesAsMadeAnew(e, 3, 10);
}

/// A new session of the host on the engine's runtime.
fn openSession(e: *Engine) !HostCalls {
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.register, 0, 0, ""), "", &sink);
    return .{ .e = e, .session = @backingInt(sink.answered.?.registered) };
}

test "an index whose making ran out of memory part way is finished by the next read, and answers as one made whole" {
    const setup_gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(setup_gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var failing: std.testing.FailingAllocator = .init(setup_gpa, .{});
    const e = try setup_gpa.create(Engine);
    defer setup_gpa.destroy(e);
    try readyForReads(e, failing.allocator(), &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        setup_gpa.destroy(e.reply);
    }
    const main: api.ComputerId = @fromBackingInt(1);
    const across: api.ReceiptGet = .{ .between = .{ .computer = @fromBackingInt(3), .from = @fromBackingInt(1), .to = @fromBackingInt(4) } };
    const reads = [_]api.ReadCall{
        .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
        .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = null } } },
        // Found by looking through every computer's index, dropped computers' too.
        .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(11) } } },
        .{ .receipts = .{ .get = across } },
        .{ .receipts = .{ .@"export" = .{ .target = across, .format = .markdown, .include_record = true, .include_diffs = true, .dest_path = null } } },
    };
    for (&reads) |*call| {
        e.dropIndexes();
        const want = try answerBytes(e, call);
        defer e.gpa.free(want);
        // Each allocation the read makes from no index at all, failed in turn; then the same
        // engine, with whatever it kept, reads again with memory.
        var at: usize = 0;
        while (true) : (at += 1) {
            e.dropIndexes();
            failing.fail_index = failing.alloc_index + at;
            failing.has_induced_failure = false;
            const first = e.answer(call);
            failing.fail_index = std.math.maxInt(usize);
            const struck = failing.has_induced_failure;
            if (first) |a| switch (a) {
                .text_chunks => |text| e.gpa.free(text),
                .reply, .snapshot => {},
            } else |err| switch (err) {
                error.OutOfMemory => try std.testing.expect(struck),
            }
            const got = try answerBytes(e, call);
            defer e.gpa.free(got);
            std.testing.expectEqualSlices(u8, want, got) catch |err| {
                std.debug.print("{t}, allocation {d} failed: the next read answers otherwise\n", .{ std.meta.activeTag(call.*), at });
                return err;
            };
            if (!struck) break;
        }
    }
}

test "a checkpoint's label that holds a secret's value is refused by the lists, as the receipt that ends at it is" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var host = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    const value = "tok-9f3a2b7c11d04e";
    const main: api.ComputerId = @fromBackingInt(1);
    try host.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("before") } } });
    // A label written before the secret whose value it holds was added: the record holds it.
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("deploy " ++ value) } } });
    try host.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("after") } } });
    try e.rt.vault.put(@fromBackingInt(77), value);
    defer e.rt.vault.remove(@fromBackingInt(77));
    const Case = struct { call: api.ReadCall, holds: bool };
    const cases = [_]Case{
        // The receipt that ends at checkpoint 2 holds its line; the others do not.
        .{ .call = .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(2) } } }, .holds = true },
        .{ .call = .{ .receipts = .{ .get = .{ .by_id = @fromBackingInt(3) } } }, .holds = false },
        .{ .call = .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } }, .holds = true },
        .{ .call = .{ .checkpoints = .{ .list = .{ .computer = main, .after = @fromBackingInt(1) } } }, .holds = true },
        .{ .call = .{ .checkpoints = .{ .list = .{ .computer = main, .after = @fromBackingInt(2) } } }, .holds = false },
        .{ .call = .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = null } } }, .holds = true },
        .{ .call = .{ .receipts = .{ .list = .{ .computer = main, .since_ns = null, .until_ns = null, .after = @fromBackingInt(2) } } }, .holds = false },
    };
    for (&cases) |*case| {
        const bytes = try answerBytes(e, &case.call);
        defer gpa.free(bytes);
        // Neither in what is handed out, nor in the answer's memory where the refusal does not
        // reach.
        const leaked = std.mem.indexOf(u8, bytes, value) != null or std.mem.indexOf(u8, std.mem.asBytes(e.reply), value) != null;
        const refused = switch (e.reply.*) {
            .read => |r| switch (r) {
                .refused => |code| code == .not_allowed,
                else => false,
            },
            .call => false,
        };
        std.testing.expect(!leaked and refused == case.holds) catch |err| {
            std.debug.print("{any}: the value handed out {}, refused {}\n", .{ case.call, leaked, refused });
            return err;
        };
    }
}

/// The first end of a pair of local sockets as a ready connection `c`; the second, which it
/// returns, is the peer's. Neither end waits.
fn connOf(c: *Conn, fds: [2]sys.Fd) !sys.Fd {
    c.* = .{ .fd = fds[0], .ready = true };
    try socket.setNonBlocking(fds[0]);
    try socket.setNonBlocking(fds[1]);
    return fds[1];
}

/// Every byte `e` sent `c`, read on `peer`: what `c` still holds waiting is sent as the peer
/// reads, until nothing is left or the connection is closed. The caller frees it.
fn sentTo(e: *Engine, c: *Conn, peer: sys.Fd) ![]u8 {
    const gpa = std.testing.allocator;
    var got: std.ArrayList(u8) = .empty;
    errdefer got.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try socket.recvSome(peer, &buf) orelse 0;
        if (n > 0) {
            try got.appendSlice(gpa, buf[0..n]);
            continue;
        }
        if (!c.live() or c.pending() == 0) break;
        e.flushOut(c);
    }
    return got.toOwnedSlice(gpa);
}

/// What `e` sends a peer that reads `call`, as `read` gets it from the socket.
fn readFrom(e: *Engine, c: *Conn, peer: sys.Fd, call: api.ReadCall) ![]u8 {
    const body = try std.testing.allocator.create([api.body_size_max]u8);
    defer std.testing.allocator.destroy(body);
    const request: api.Read = .{ .history = e.rt.state().history, .call = call };
    const bytes = try api.encodeToBuffer(api.Read, &request, body);
    const msg: socket.Message = .{ .header = HostCalls.header(.read, 0, 1, bytes), .body = bytes };
    e.read(c, &msg);
    return sentTo(e, c, peer);
}

/// Sends `call` as request `number` of `session`, and returns what the runtime answers.
fn sendCall(e: *Engine, session: u64, number: u64, call: api.MutationCall) !runtime.Answer {
    const body = try std.testing.allocator.create([api.body_size_max]u8);
    defer std.testing.allocator.destroy(body);
    const request: api.Request = .{ .history = e.rt.state().history, .call = call };
    const bytes = try api.encodeToBuffer(api.Request, &request, body);
    var sink: TestSink = .{};
    try e.rt.call(.host, HostCalls.header(.request, session, number, bytes), bytes, &sink);
    return sink.answered.?;
}

test "no event a follower replays and no read's answer holds a value the vault holds, when text held the value before the vault did" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var adder = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.stats = .{};
    e.conns = @splat(.{});
    e.out_buf = try gpa.create(socket.FrameBuf);
    defer gpa.destroy(e.out_buf);
    e.batch = try gpa.create(core.events.Batch);
    defer gpa.destroy(e.batch);
    e.read_request = try gpa.create(api.Read);
    defer gpa.destroy(e.read_request);
    e.chunk = try gpa.create(api.StateChunk);
    defer gpa.destroy(e.chunk);
    e.projection = try gpa.create(core.projection.Projection);
    defer gpa.destroy(e.projection);
    defer for (&e.conns) |*c| e.closeConn(c);

    const value = "tok-9f3a2b7c11d04e";
    const earlier = "tok-earlier-5e0d2c";
    const main: api.ComputerId = @fromBackingInt(1);
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const addOf = struct {
        fn f(name: []const u8, v: []const u8, h: api.SecretHosts) !api.MutationCall {
            return .{ .secrets = .{ .add = .{ .name = try api.SecretName.init(name), .allowed_hosts = h, .value = try api.SecretValue.init(v) } } };
        }
    }.f;
    try adder.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const first = @backingInt(e.rt.state().lastEvent());
    // A checkpoint's label holds a value, then a secrets.add of it: refused, as text the state
    // holds, the label's event in the ring among it, already holds the value.
    try adder.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("deploy " ++ earlier) } } });
    const refused_add = try sendCall(e, adder.session, adder.number, try addOf("early", earlier, hosts));
    try std.testing.expect(refused_add == .refused and refused_add.refused == .invalid_input);
    const add = try addOf("token", value, hosts);
    const add_number = adder.number;
    try adder.run(add);
    try std.testing.expectEqual(@as(usize, 1), e.rt.vault.count());

    // The engine stops and starts again: the vault, held only in memory, starts empty, and
    // another client of the host writes the value into a checkpoint's label, a computer's name
    // and a host, which the vault holds no value to refuse.
    e.dropIndexes();
    e.rt.close(.clean);
    try e.rt.open(gpa, &ops, .{ .data = "/data", .segment_size_max = 700 });
    try std.testing.expectEqual(@as(usize, 0), e.rt.vault.count());
    var other = try openSession(e);
    try other.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("deploy " ++ value) } } });
    try other.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(value), .network_mode = .limited } } });
    try other.run(.{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init(value ++ ".example.com") } } });
    const named: api.ComputerId = for (e.rt.state().computers.constSlice()) |*row| {
        if (std.mem.eql(u8, row.name.slice(), value)) break row.id;
    } else return error.TestUnexpectedResult;
    // The first client, never answered as far as it knows, sends its secrets.add again: it gets
    // its first reply, and the value stays out of the vault, as a new secrets.add of it is
    // refused.
    const again = try sendCall(e, adder.session, add_number, add);
    try std.testing.expect(again == .reply and again.reply == .accepted);
    const fresh = try sendCall(e, other.session, other.number, try addOf("token-again", value, hosts));
    try std.testing.expect(fresh == .refused and fresh.refused == .invalid_input);

    // A follower from before both labels replays every event since, the labels' among them.
    var leaks: usize = 0;
    {
        const c = &e.conns[0];
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        const peer = try connOf(c, fds);
        defer sys.close(peer);
        defer e.closeConn(c);
        try followFrom(e, c, .{ .history = e.rt.state().history, .after = @fromBackingInt(first) });
        const sent = try sentTo(e, c, peer);
        defer gpa.free(sent);
        try std.testing.expect(c.live() and c.follow != null);
        try std.testing.expect(std.mem.indexOf(u8, sent, "deploy ") != null);
        if (e.rt.vault.appearsIn(sent)) {
            std.debug.print("a follower from event {d} is sent a value the vault holds\n", .{first});
            leaks += 1;
        }
    }
    // Every read that answers from the state's rows, or from the labels of the record.
    const reads = [_]api.ReadCall{
        .{ .engine = .snapshot },
        .{ .computers = .list },
        .{ .computers = .{ .get = .{ .computer = named } } },
        .{ .network = .{ .list_hosts = .{ .computer = main } } },
        .{ .checkpoints = .{ .list = .{ .computer = main, .after = null } } },
        .{ .secrets = .{ .list = .{ .after = null } } },
    };
    for (reads) |call| {
        const c = &e.conns[1];
        var fds: [2]sys.Fd = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
        const peer = try connOf(c, fds);
        defer sys.close(peer);
        defer e.closeConn(c);
        const sent = try readFrom(e, c, peer, call);
        defer gpa.free(sent);
        if (e.rt.vault.appearsIn(sent)) {
            std.debug.print("{any} is answered with a value the vault holds\n", .{call});
            leaks += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), leaks);
}

/// An engine whose runtime is open on `ops`, with one computer, `main` (1), that took
/// checkpoint 1, allowed `a.example`, took 2, saved 3 before going back to 1, allowed
/// `b.example`, and took 4: 4's line names 1 as its parent.
fn readyAcrossRestore(e: *Engine, gpa: std.mem.Allocator, ops: *const sys.Sys) !void {
    var host = try openForReads(e, gpa, ops);
    errdefer e.rt.close(.crash);
    errdefer std.testing.allocator.destroy(e.reply);
    const main: api.ComputerId = @fromBackingInt(1);
    const calls = [_]api.MutationCall{
        .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
        .{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("one") } } },
        .{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("a.example") } } },
        .{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("two") } } },
        .{ .checkpoints = .{ .restore = .{ .computer = main, .checkpoint = @fromBackingInt(1) } } },
        .{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("b.example") } } },
        .{ .checkpoints = .{ .create = .{ .computer = main, .label = try api.Label.init("three") } } },
    };
    for (calls) |call| try host.run(call);
}

fn withAcrossRestore(comptime body: fn (e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) anyerror!void) !void {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    try readyAcrossRestore(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    try body(e, arena_state.allocator(), &loaded);
}

test "across a restore: the receipt a click on a checkpoint opens starts at the parent its line names" {
    try withAcrossRestore(struct {
        fn run(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) !void {
            // `checkpoints.list`: 4 was taken after going back to 1.
            try expectReply(try e.answer(&.{ .checkpoints = .{ .list = .{ .computer = @fromBackingInt(1), .after = null } } }));
            const rows = e.reply.read.checkpoints_list.rows.constSlice();
            try std.testing.expectEqual(@as(?u64, 1), if (rows[3].parent) |p| @backingInt(p) else null);
            const ending = try receiptFor(e, arena, loaded, .{ .by_id = @fromBackingInt(4) });
            try std.testing.expectEqual(@as(?u64, 1), ending.from_checkpoint);
        }
    }.run);
}

test "across a restore: a receipt from 1 to 4 holds nothing of the branch the restore left" {
    try withAcrossRestore(struct {
        fn run(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) !void {
            const span = try receiptFor(e, arena, loaded, spanOf(1, 1, 4));
            var saw_restore = false;
            var left: usize = 0;
            for (span.lines) |*l| {
                const cp = receipts.intField(l.object, "checkpoint");
                const of_branch = std.mem.indexOf(u8, l.raw, "a.example") != null or
                    (std.mem.eql(u8, l.kind, "computer_checkpoint") and cp != null and (cp.? == 2 or cp.? == 3));
                if (of_branch) left += 1;
                if (std.mem.eql(u8, l.kind, "computer_checkpoint") and cp == 1 and
                    !receipt_index.takenMark(l) and receipts.intField(l.object, "parent") == 3)
                {
                    saw_restore = true;
                }
            }
            try std.testing.expect(saw_restore);
            const markdown = try receipts.render(arena, &span, .markdown, false, false);
            try std.testing.expect(std.mem.indexOf(u8, markdown, "went back to `#1` from `#3`") != null);
            try std.testing.expectEqual(@as(usize, 0), left);
        }
    }.run);
}

test "across a restore: no receipt runs to 4 from 2, which is not on its way" {
    try withAcrossRestore(struct {
        fn run(e: *Engine, arena: std.mem.Allocator, loaded: *Engine.Loaded) !void {
            switch (try e.resolveReceipt(arena, loaded, spanOf(1, 2, 4), .kept)) {
                .refused => |code| try std.testing.expectEqual(api.ErrorCode.unknown_checkpoint, code),
                .ok => {
                    return error.TestUnexpectedResult;
                },
            }
        }
    }.run);
}

test "a half-close during a frame drains replies owed for earlier requests" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    e.gpa = gpa;
    e.ops = &ops;
    e.opts = .{ .data = "/data", .driver = test_mock.driver(), .ops = &ops };
    e.stats = .{};
    e.now_ns = 0;
    e.accept_paused_until = null;

    var fds: [2]sys.Fd = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    var c: Conn = undefined;
    const peer = try connOf(&c, fds);
    defer sys.close(peer);
    defer e.closeConn(&c);
    c.in = try gpa.create(socket.FrameBuf);

    const reply: [4096]u8 = @splat(0xab);
    var queued: usize = 0;
    while (c.live() and c.pending() == 0) {
        e.queue(&c, &reply);
        queued += reply.len;
    }
    try std.testing.expect(c.live() and c.pending() > 0);
    try std.testing.expectEqual(@as(usize, 1), try socket.sendSome(peer, "x"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.shutdown(peer, std.c.SHUT.WR));
    try e.onReadable(&c);

    const received = try sentTo(e, &c, peer);
    defer gpa.free(received);
    try std.testing.expectEqual(queued, received.len);
    try std.testing.expect(std.mem.allEqual(u8, received, 0xab));
    try std.testing.expect(!c.live());
}

/// A line of a test record whose fields are written as they are: a checkpoint's, or a line a
/// source numbered.
const RawFields = struct {
    text: []const u8,

    pub fn writeFields(f: RawFields, jw: *json.Stringify) json.Error!void {
        var it = std.mem.splitScalar(u8, f.text, ';');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            try jw.objectField(pair[0..eq]);
            try jw.beginWriteRaw();
            try jw.writer.writeAll(pair[eq + 1 ..]);
            jw.endWriteRaw();
        }
    }
};

test "the engine cuts a source's lines at the numbers a checkpoint names, as the receipts module reads the whole record" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    // Line 3, the boundary's second, is written after checkpoint 702's moment and before its
    // line: 702 names 1 as the boundary's last line before it.
    const scope = try e.rt.recording.scopeFor(70);
    const t: i64 = 1_800_000_000_000_000_000;
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    const rec: recorder.Source = .{ .outside_fact = .recorder };
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=701;parent=null;taken=true;source_counts=[{\"count\":1,\"last\":0}]" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"a.example\";count={\"id\":1,\"n\":1}" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"b.example\";count={\"id\":1,\"n\":2}" });
    try scope.append(t, "tool_call", boundary, RawFields{ .text = "text=\"before 702\"" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=702;parent=701;taken=true;source_counts=[{\"count\":1,\"last\":1}]" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"c.example\";count={\"id\":1,\"n\":3}" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=703;parent=702;taken=true;source_counts=[{\"count\":1,\"last\":3}]" });
    try scope.commit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/c70", .{e.rt.recording.rootZ()});
    _ = try recorder.queryWithSys(arena, &ops, dir, 70, .{}, &out);
    const whole = try receipts.parseLines(arena, out.items);
    const all = try receipts.causalMarks(arena, whole);
    for ([_][2]?u64{ .{ null, 702 }, .{ null, 703 }, .{ 701, 703 } }) |span| {
        const want = try receipts.receiptAlong(arena, "c70", whole, all, span[0], span[1].?);
        const got = try receiptFor(e, arena, &loaded, if (span[0]) |f| spanOf(70, f, span[1].?) else .{ .by_id = @fromBackingInt(span[1].?) });
        try std.testing.expectEqual(want.lines.len, got.lines.len);
        for (want.lines, got.lines) |w, g| try std.testing.expectEqualStrings(w.raw, g.raw);
    }
    const two = try receiptFor(e, arena, &loaded, .{ .by_id = @fromBackingInt(702) });
    for (two.lines) |*l| if (receipts.strField(l.object, "host")) |h| try std.testing.expectEqualStrings("a.example", h);
}

test "the engine cuts a count that closes between two checkpoints as the receipts module does: no line falls between the receipts" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    _ = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    const scope = try e.rt.recording.scopeFor(71);
    const t: i64 = 1_800_000_000_000_000_000;
    const boundary: recorder.Source = .{ .outside_fact = .boundary };
    const rec: recorder.Source = .{ .outside_fact = .recorder };
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=711;parent=null;taken=true;source_counts=[{\"count\":1,\"last\":0}]" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"a.example\";count={\"id\":1,\"n\":1}" });
    try scope.append(t, "host_reached", boundary, RawFields{ .text = "host=\"b.example\";count={\"id\":1,\"n\":2}" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=712;parent=711;taken=true;source_counts=[{\"count\":1,\"last\":1}]" });
    try scope.append(t, "mark", rec, RawFields{ .text = "mark=\"count_end\";count={\"id\":1,\"n\":2}" });
    try scope.append(t, "computer_checkpoint", rec, RawFields{ .text = "checkpoint=713;parent=712;taken=true" });
    try scope.commit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var loaded: Engine.Loaded = .{};
    defer loaded.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    var dir_buf: sys.PathBuf = undefined;
    const dir = try sys.pathZ(&dir_buf, "{s}/c71", .{e.rt.recording.rootZ()});
    _ = try recorder.queryWithSys(arena, &ops, dir, 71, .{}, &out);
    const whole = try receipts.parseLines(arena, out.items);
    const all = try receipts.causalMarks(arena, whole);
    var hosts: usize = 0;
    for ([_][2]?u64{ .{ null, 712 }, .{ null, 713 }, .{ 711, 713 } }) |span| {
        const want = try receipts.receiptAlong(arena, "c71", whole, all, span[0], span[1].?);
        const got = try receiptFor(e, arena, &loaded, if (span[0]) |f| spanOf(71, f, span[1].?) else .{ .by_id = @fromBackingInt(span[1].?) });
        try std.testing.expectEqual(want.lines.len, got.lines.len);
        for (want.lines, got.lines) |w, g| try std.testing.expectEqualStrings(w.raw, g.raw);
        if (span[0] == null) for (got.lines) |*l| {
            hosts += @intFromBool(receipts.strField(l.object, "host") != null);
        };
    }
    // Each line a source wrote is in one receipt of the two.
    try std.testing.expectEqual(@as(usize, 2), hosts);
}

test "with a secret whose value the vault does not hold, the hosts seen and the diff of checkpoints are refused" {
    const gpa = std.testing.allocator;
    var sim: io.sim_sys.SimSys = .init(gpa, .{});
    defer sim.deinit();
    const ops = sim.ops();
    const e = try gpa.create(Engine);
    defer gpa.destroy(e);
    var h = try openForReads(e, gpa, &ops);
    defer {
        e.dropIndexes();
        e.rt.close(.crash);
        gpa.destroy(e.reply);
    }
    e.opts.driver.supports_diff = true;
    try h.run(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } });
    const main = e.rt.state().computers.items[0].id;
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    try h.run(.{ .checkpoints = .{ .create = .{ .computer = main, .label = null } } });
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    try h.run(.{ .secrets = .{ .add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value = try api.SecretValue.init("gate-value-91") } } });
    const reads = [_]api.ReadCall{
        .{ .network = .{ .list_hosts = .{ .computer = main } } },
        .{ .checkpoints = .{ .diff = .{ .computer = main, .from = @fromBackingInt(1), .to = @fromBackingInt(2), .after = null } } },
    };
    // With every value held, both are answered.
    for (&reads) |*call| {
        try expectReply(try e.answer(call));
        switch (e.reply.read) {
            .refused => return error.TestUnexpectedResult,
            else => {},
        }
    }
    const secret = e.rt.state().secrets.items[0].id;
    e.rt.vault.remove(secret);
    try std.testing.expect(!e.rt.vaultComplete());
    for (&reads) |*call| {
        try expectReply(try e.answer(call));
        switch (e.reply.read) {
            .refused => |code| try std.testing.expectEqual(api.ErrorCode.not_allowed, code),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "the sizes a diff keeps before its span hold only the paths there: a path made and removed again and again holds nothing" {
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var fold: DiffFolder = .{ .gpa = arena.allocator(), .sizes_gpa = counting.allocator() };
    defer fold.deinit();
    const made = try receipts.parseLines(arena.allocator(),
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"create","path":"/work/a-rather-long-name-for-a-temporary-file.tmp","size":3}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:00:01.000000000Z","computer":"c1","source":{"outside":"disk_tap"},"is":"fact","kind":"file_change","op":"unlink","path":"/work/a-rather-long-name-for-a-temporary-file.tmp","size":0}
        \\
    );
    try fold.before(&made[0]);
    try fold.before(&made[1]);
    const after_one = counting.allocated_bytes - counting.freed_bytes;
    for (0..1000) |_| {
        try fold.before(&made[0]);
        try fold.before(&made[1]);
    }
    try std.testing.expectEqual(@as(u32, 0), fold.sizes.count());
    try std.testing.expectEqual(after_one, counting.allocated_bytes - counting.freed_bytes);
}
