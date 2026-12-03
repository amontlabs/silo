//! The client of the engine (`engine-client`), in Zig: the app links it through its C interface
//! and the `silo` command uses it as it is. It speaks protocol 2 on the engine's socket.
//!
//! A mutating call carries its session and the next number. When the connection drops before the
//! reply, the client connects again and sends the same call with the same number: the engine,
//! which keeps sessions in its saved state, answers with the first reply and does nothing twice
//! (`call-ids`), even across a restart. A client is pinned to the history of the engine it opened
//! on: once the engine is rebuilt with another history, none of its calls or reads is carried out
//! there, and every one fails with `HistoryChanged` until it is closed. A follower holds the state
//! the engine had at one event number and applies the events after it, a whole input at a time,
//! so it never holds a state the engine never had (`numbered-events`): it is the core's own
//! follower, the one the simulator holds to that, fed from the socket. The root of the `client`
//! module.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const socket = io.socket;

pub const Projection = core.projection.Projection;

/// Reads a message's body, as `kind` expects. A body that does not read is one protocol 2
/// does not allow.
fn decode(comptime kind: api.Kind, msg: *const socket.Message, out: *api.Body(kind)) error{ProtocolViolation}!void {
    socket.decodeBody(kind, msg, out) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.ProtocolViolation,
    };
}

pub const Error = error{
    /// No engine answers on the socket.
    EngineUnreachable,
    /// The engine speaks no version this client speaks.
    VersionUnsupported,
    /// The engine sent something protocol 2 does not allow.
    ProtocolViolation,
    /// The call was sent and may or may not have been carried out: the connection dropped every
    /// time before its reply came, or the engine, when the call was sent again after a drop, had
    /// evicted its session or taken a later number of it. Its number is used for no other call:
    /// the next call goes in a new session.
    OutcomeUnknown,
    OutOfMemory,
    SocketPathTooLong,
    /// The socket's other end is not the user this client runs as: it is not this user's engine,
    /// and nothing is sent to it.
    Unauthenticated,
    /// The engine was rebuilt with a history other than the one this client opened on. Nothing
    /// of this client is carried out or read in that history, ever: the caller closes it, and a
    /// client opened again works in the new history.
    HistoryChanged,
};

/// A value, or the engine's named refusal.
pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        refused: api.ErrorCode,
    };
}

pub const Options = struct {
    role: api.ClientRole = .command,
    /// How many times a call, a read or the register of a new session is sent again after the
    /// connection drops, and how many times a connection that fails to open is tried again.
    retries: u32 = 50,
    retry_delay_ms: u32 = 100,
    io_timeout_ms: u32 = 30_000,
    /// The user the engine must run as; this client's own when null.
    expected_uid: ?sys.Uid = null,
};

/// One connection to the engine, after its handshake.
const Conn = struct {
    fd: sys.Fd = -1,
    buf: *socket.FrameBuf,
    history: api.HistoryId = @fromBackingInt(0),
    last_event: api.EventSeq = @fromBackingInt(0),
    /// The nonce the engine's welcome gave: every message after it echoes it.
    nonce: [api.nonce_size]u8 = @splat(0),
    /// Guards `fd` against `cancel` from another thread, and `cancelled`.
    fd_mutex: sys.Mutex = .{},
    cancelled: bool = false,

    fn close(c: *Conn) void {
        c.fd_mutex.lock();
        defer c.fd_mutex.unlock();
        if (c.fd >= 0) sys.close(c.fd);
        c.fd = -1;
    }

    fn isCancelled(c: *Conn) bool {
        c.fd_mutex.lock();
        defer c.fd_mutex.unlock();
        return c.cancelled;
    }

    /// Waits `ms` before the next try to connect, and less once the connection is cancelled: a
    /// client being closed waits for no engine. It sleeps in slices, and sees a cancel within one.
    fn pause(c: *Conn, ms: u32) void {
        const slice_ms = 5;
        var waited: u32 = 0;
        while (waited < ms and !c.isCancelled()) {
            const slice = @min(slice_ms, ms - waited);
            sys.sleepMs(slice);
            waited += slice;
        }
    }

    /// Wakes whatever waits on the connection, from any thread, and keeps it from opening again.
    fn cancel(c: *Conn) void {
        c.fd_mutex.lock();
        defer c.fd_mutex.unlock();
        c.cancelled = true;
        if (c.fd >= 0) _ = std.c.shutdown(c.fd, std.c.SHUT.RDWR);
    }

    fn open(c: *Conn, path: []const u8, opts: Options) Error!void {
        c.close();
        // A cancelled connection never reaches the engine again, not even to connect. A cancel
        // that comes during the connect is seen below, under the lock.
        if (c.isCancelled()) return error.EngineUnreachable;
        const fd = socket.connect(path) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.EngineUnreachable => return error.EngineUnreachable,
        };
        {
            c.fd_mutex.lock();
            defer c.fd_mutex.unlock();
            if (c.cancelled) {
                sys.close(fd);
                return error.EngineUnreachable;
            }
            c.fd = fd;
        }
        errdefer c.close();
        // The engine is checked, from the kernel, before one byte is sent to it.
        if (!socket.peerIs(c.fd, opts.expected_uid orelse sys.geteuid())) return error.Unauthenticated;
        const timeout_ms = opts.io_timeout_ms;
        socket.setTimeouts(c.fd, timeout_ms);
        var hello: api.Hello = .{ .versions = .{}, .role = opts.role };
        hello.versions.append(api.version) catch |err| switch (err) {
            error.Full => return error.ProtocolViolation,
        };
        socket.sendMessage(c.fd, c.buf, .hello, 0, 0, &socket.no_nonce, &hello) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
        var count: u64 = 0;
        switch (socket.readFrame(c.fd, c.buf, &count)) {
            .message => |msg| switch (msg.header.kind) {
                .welcome => {
                    var w: api.Welcome = undefined;
                    try decode(.welcome, &msg, &w);
                    if (w.version != api.version) return error.VersionUnsupported;
                    c.history = w.history;
                    c.last_event = w.last_event;
                    c.nonce = w.nonce;
                },
                .error_msg => {
                    var e: api.ErrorMsg = undefined;
                    try decode(.error_msg, &msg, &e);
                    // Only a version the engine does not speak is refused before the welcome.
                    if (std.meta.eql(e.code, api.ErrorCode.version_unsupported)) return error.VersionUnsupported;
                    return error.ProtocolViolation;
                },
                .hello, .register, .registered, .request, .reply, .read, .state, .follow, .events, .resync => return error.ProtocolViolation,
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => return error.ProtocolViolation,
        }
    }
};

fn dataSocketPath(buf: *sys.PathBuf, data: []const u8) Error![]const u8 {
    const p = sys.pathZ(buf, "{s}/run/engine.sock", .{std.mem.trimEnd(u8, data, "/")}) catch |err| switch (err) {
        error.NameTooLong => return error.SocketPathTooLong,
    };
    if (p.len > socket.path_len_max) return error.SocketPathTooLong;
    return p;
}

/// The reading half of a client: a connection to the engine, pinned to the history it opened on,
/// that reads and never opens a session. A read takes none of the sessions the engine holds, so
/// it evicts no caller's session and leaves no event in the engine's record. The `silo` command
/// reads through one; a `Client` holds one for its own reads and the connection of its calls.
pub const ReadClient = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    path_buf: sys.PathBuf,
    path_len: usize,
    conn: Conn,
    /// The history the client opened on: the only one it ever reads in, and the one a `Client`'s
    /// sessions belong to. Set by `connect`, never changed.
    pinned: api.HistoryId,
    /// The engine was found in another history: every read, and every call of the `Client` that
    /// holds this, fails with `HistoryChanged`.
    history_changed: bool = false,

    /// Connects to the engine whose data is at `data`, and opens no session.
    pub fn open(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*ReadClient {
        const self = try gpa.create(ReadClient);
        errdefer gpa.destroy(self);
        try self.init(gpa, data, opts);
        errdefer self.deinit();
        try self.connect();
        return self;
    }

    pub fn close(self: *ReadClient) void {
        const gpa = self.gpa;
        self.deinit();
        gpa.destroy(self);
    }

    /// Sets the client up and holds its connection's buffer, without connecting.
    fn init(self: *ReadClient, gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!void {
        self.gpa = gpa;
        self.opts = opts;
        self.history_changed = false;
        self.pinned = @fromBackingInt(0);
        self.path_len = (try dataSocketPath(&self.path_buf, data)).len;
        self.conn = .{ .buf = try gpa.create(socket.FrameBuf) };
    }

    /// Connects, and pins the client to the history the engine welcomes it with.
    fn connect(self: *ReadClient) Error!void {
        try self.conn.open(self.path(), self.opts);
        self.pinned = self.conn.history;
    }

    fn deinit(self: *ReadClient) void {
        self.conn.close();
        std.crypto.secureZero(u8, self.conn.buf);
        self.gpa.destroy(self.conn.buf);
    }

    /// Wakes a read waiting on the engine in another thread, and keeps the client from
    /// connecting again: for closing it while a read runs.
    pub fn cancel(self: *ReadClient) void {
        self.conn.cancel();
    }

    pub fn path(self: *const ReadClient) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// The history the client opened on: the only one it ever works in.
    pub fn history(self: *const ReadClient) api.HistoryId {
        return self.pinned;
    }

    /// Finds the engine in another history than the client's: the connection goes, and every
    /// later read, and call of a `Client`, fails at once.
    fn historyChanged(self: *ReadClient) Error {
        self.conn.close();
        self.history_changed = true;
        return error.HistoryChanged;
    }

    /// Opens the connection again after it dropped. An engine rebuilt since, with a history of
    /// its own, may name other rows by the same ids: the client works in it no more, and says so
    /// with `HistoryChanged`.
    fn reconnect(self: *ReadClient) Error!void {
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            if (self.conn.open(self.path(), self.opts)) |_| break else |err| switch (err) {
                // A client cancelled by a close never connects again: it stops trying at once.
                error.EngineUnreachable => if (attempt >= self.opts.retries or self.conn.isCancelled()) return error.EngineUnreachable,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
            }
            // A close on another thread ends the wait, and the client connects no more.
            self.conn.pause(self.opts.retry_delay_ms);
            if (self.conn.isCancelled()) return error.EngineUnreachable;
        }
        if (self.conn.history != self.pinned) return self.historyChanged();
    }

    /// Carries out a read. A read is sent again after a drop, but for an export the engine
    /// writes to a file: whether it was written is then unknown, and the caller decides.
    pub fn read(self: *ReadClient, c: *const api.ReadCall) Error!Answer {
        if (self.history_changed) return error.HistoryChanged;
        const writes_files = switch (c.*) {
            .receipts => |r| switch (r) {
                .@"export" => |e| e.dest_path != null,
                .list, .get => false,
            },
            .engine, .computers, .network, .secrets, .checkpoints, .links, .ports, .record => false,
        };
        var sent = false;
        var attempt: u32 = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (writes_files and sent) return error.OutcomeUnknown;
            // A read in a rebuilt engine would answer about rows of another history than the
            // one the caller's state is of: `reconnect` fails with `HistoryChanged` instead.
            if (self.conn.fd < 0) try self.reconnect();
            if (readOn(self.gpa, &self.conn, self.pinned, c, &sent)) |r| return r else |err| switch (err) {
                error.EngineUnreachable => {
                    self.conn.close();
                    continue;
                },
                // A read given up part way leaves the rest of its answer on the connection,
                // where the next read or call would take it for its own: the connection goes.
                error.OutOfMemory, error.ProtocolViolation => {
                    self.conn.close();
                    return err;
                },
                error.VersionUnsupported, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
            }
        }
        return error.EngineUnreachable;
    }

    /// A read answered with one reply, which the caller destroys.
    pub fn readReply(self: *ReadClient, c: *const api.ReadCall) Error!*api.ReadReply {
        return switch (try self.read(c)) {
            .reply => |r| r,
            .bytes => |b| {
                self.gpa.free(b);
                return error.ProtocolViolation;
            },
        };
    }

    /// The whole state the clients see, as of the engine's last flushed input.
    pub fn snapshot(self: *ReadClient) Error!Result(*Projection) {
        return snapshotOn(self.gpa, try self.read(&.{ .engine = .snapshot }));
    }
};

// A read client carries out no call: it has no session, and offers nothing that would open one
// or send a call in it. `@hasDecl` sees public declarations; the tests that count the sessions a
// read client registers, none, see the rest.
comptime {
    if (@hasField(ReadClient, "session")) @compileError("a read client carries out no call");
    for ([_][]const u8{ "call", "send", "encodeRequest", "register", "newSession" }) |name| {
        if (@hasDecl(ReadClient, name)) @compileError("a read client carries out no call");
    }
}

pub const Client = struct {
    /// The reading half: the connection, the history the client opened on, and its latch.
    reads: ReadClient,
    session: api.SessionId,
    next_number: u64,
    /// Whether the last call's outcome is unknown: its number is not used again.
    unresolved: bool = false,
    /// How many times the last call was written whole to the engine.
    last_sends: u32 = 0,
    /// Whether the engine took the last call's number: false for a refusal made before the core.
    number_taken: bool = true,
    scratch: *[api.body_size_max]u8,
    /// Where a call is sealed to be validated before it is sent: off the stack, which is only
    /// 512 KiB on a thread an app starts.
    check: *Check,
    /// Where the reply to a call is decoded. Held from the start, so a call the engine took
    /// never fails for want of memory before its reply is read.
    reply: *api.ReplyBody,

    /// Connects to the engine whose data is at `data`, and opens a session.
    pub fn open(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*Client {
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        try self.reads.init(gpa, data, opts);
        errdefer self.reads.deinit();
        self.scratch = try gpa.create([api.body_size_max]u8);
        errdefer gpa.destroy(self.scratch);
        self.check = try gpa.create(Check);
        errdefer gpa.destroy(self.check);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        self.next_number = 1;
        self.unresolved = false;
        self.last_sends = 0;
        self.number_taken = true;
        try self.reads.connect();
        try self.register();
        return self;
    }

    pub fn close(self: *Client) void {
        const gpa = self.reads.gpa;
        std.crypto.secureZero(u8, self.scratch);
        std.crypto.secureZero(u8, std.mem.asBytes(self.check));
        std.crypto.secureZero(u8, std.mem.asBytes(self.reply));
        gpa.destroy(self.reply);
        gpa.destroy(self.check);
        gpa.destroy(self.scratch);
        self.reads.deinit();
        gpa.destroy(self);
    }

    /// Wakes a call waiting on the engine in another thread, and keeps the client from
    /// connecting again: for closing it while a call runs.
    pub fn cancel(self: *Client) void {
        self.reads.cancel();
    }

    pub fn path(self: *const Client) []const u8 {
        return self.reads.path();
    }

    /// The history the client opened on: the only one it ever works in.
    pub fn history(self: *const Client) api.HistoryId {
        return self.reads.history();
    }

    /// Opens a session on the connection, which is of the history the client opened on. A
    /// connection whose register fails is closed: an answer may still come on it, and it is not
    /// used again.
    fn register(self: *Client) Error!void {
        const conn = &self.reads.conn;
        errdefer conn.close();
        if (conn.history != self.reads.pinned) return self.reads.historyChanged();
        socket.sendRaw(conn.fd, conn.buf, .register, 0, 0, &conn.nonce, 0) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
        var count: u64 = 0;
        switch (socket.readFrame(conn.fd, conn.buf, &count)) {
            .message => |msg| {
                var r: api.Registered = undefined;
                try decode(.registered, &msg, &r);
                self.session = r.session;
                self.next_number = 1;
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => return error.ProtocolViolation,
        }
    }

    /// Encodes `c` as the body of a request of this session: the call and the history the
    /// session belongs to. The engine refuses a session of another history, so a call sent
    /// again into a rebuilt engine is never carried out there.
    pub fn encodeRequest(self: *Client, c: *const api.MutationCall) Error![]u8 {
        defer scrubStack();
        return encodeRequestInto(self.scratch, self.reads.pinned, c) catch |err| switch (err) {
            // A request fits in a frame: the protocol checks it when compiling.
            error.NoSpace => return error.ProtocolViolation,
        };
    }

    /// The refusal the engine's validation gives `c`, found here without sending it and without
    /// taking a number of the session: `invalid_input` or `invalid_host`. Null when validation
    /// takes it. The encoded call, which can hold a secret's value, is wiped before it returns.
    pub fn refusedBeforeSending(self: *Client, c: *const api.MutationCall) ?api.ErrorCode {
        // Looking for the value in the name and the hosts leaves it on the stack too: the stack
        // is wiped on every way out, a refusal found there included.
        defer scrubStack();
        if (secretInMeta(c)) return .invalid_input;
        defer std.crypto.secureZero(u8, self.scratch);
        const body = encodeRequestInto(self.scratch, self.reads.pinned, c) catch |err| switch (err) {
            error.NoSpace => return .invalid_input,
        };
        // Validation reads the session and the number only to see that they are not zero.
        return refusedLocally(body, 1, 1, self.check);
    }

    /// Carries out a mutating call. A call that validation refuses is refused here, before it is
    /// sent, so that it takes no number of the session.
    pub fn call(self: *Client, c: *const api.MutationCall) Error!api.Reply {
        if (self.reads.history_changed) return error.HistoryChanged;
        if (self.refusedBeforeSending(c)) |code| return .{ .refused = code };
        // A number whose outcome is unknown is never used for another call: the next call goes
        // in a session of its own.
        if (self.unresolved) try self.newSession();
        var body = try self.encodeRequest(c);
        defer std.crypto.secureZero(u8, self.scratch);
        var reply = self.send(body, self.next_number) catch |err| {
            self.noteUnresolved(err);
            return err;
        };
        // A session the engine evicted before it read this call: the call was not carried out,
        // and is sent once in a new session. The session is dead from here: a new session that
        // fails to open leaves the next call to open one. A call that was sent before, and is
        // sent again after a drop, may have been carried out before the eviction: it is not sent
        // again.
        if (self.last_sends == 1 and refusedWith(&reply, .session_evicted)) {
            self.unresolved = true;
            try self.newSession();
            body = try self.encodeRequest(c);
            reply = self.send(body, self.next_number) catch |err| {
                self.noteUnresolved(err);
                return err;
            };
        }
        // A session the engine evicted, or of which it took a later number, is used no more,
        // and the number goes to no other call. A call sent more than once may have been carried
        // out when it was first sent, and the engine cannot give that first reply: the outcome is
        // unknown, never a refusal.
        if (refusedWith(&reply, .session_evicted) or refusedWith(&reply, .number_too_low)) {
            self.unresolved = true;
            if (self.last_sends > 1) return error.OutcomeUnknown;
            return reply;
        }
        if (self.number_taken) self.next_number += 1;
        return reply;
    }

    /// Whether `reply` is the engine's refusal `code`. Read through a pointer, so no reply is
    /// copied on the stack to be compared.
    fn refusedWith(reply: *const api.Reply, code: api.ErrorCode) bool {
        return switch (reply.*) {
            .accepted => false,
            .refused => |got| std.meta.eql(got, code),
        };
    }

    /// Opens a new session, on a new connection if the last one dropped: always in the history
    /// the client opened on. A connection that looks open may be one the engine closed while it
    /// sat idle: its register fails, and is sent again on a new connection, as a call is after a
    /// drop. A new connection to an engine of another history registers nothing, and is never
    /// tried again.
    fn newSession(self: *Client) Error!void {
        if (self.reads.history_changed) return error.HistoryChanged;
        const conn = &self.reads.conn;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const was_open = conn.fd >= 0;
            if (!was_open) try self.reads.reconnect();
            if (self.register()) |_| break else |err| switch (err) {
                // `register` closed the connection: the next turn opens a new one, unless the
                // client is being closed.
                error.EngineUnreachable => if (attempt >= self.reads.opts.retries or conn.isCancelled()) return err,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => return err,
            }
            // A connection left idle that the engine closed is opened again at once. A new one
            // that drops too is an engine that welcomes and then fails: it is waited for, as a
            // connect that fails is, and a close on another thread ends the wait.
            if (attempt > 0 or !was_open) {
                conn.pause(self.reads.opts.retry_delay_ms);
                if (conn.isCancelled()) return error.EngineUnreachable;
            }
        }
        self.unresolved = false;
    }

    /// Sends the request `body` with `number`, and sends it again after every drop of the
    /// connection, until its reply comes. With no reply, `OutcomeUnknown` once a try wrote it
    /// whole, and `EngineUnreachable` when none did.
    pub fn send(self: *Client, body: []const u8, number: u64) Error!api.Reply {
        if (self.reads.history_changed) return error.HistoryChanged;
        const conn = &self.reads.conn;
        // A send that fails may leave the rest of a frame, or a frame of no call, on the
        // connection, where the next register, call or read would take it for its own: the
        // connection goes.
        errdefer conn.close();
        var attempt: u32 = 0;
        // The frame in the connection's buffer holds the call, maybe a secret's value: it is
        // wiped however the sending ends.
        defer std.crypto.secureZero(u8, conn.buf);
        self.last_sends = 0;
        while (attempt <= self.reads.opts.retries) : (attempt += 1) {
            if (conn.fd < 0) self.reads.reconnect() catch |err| switch (err) {
                // Sent whole before, the call may have been carried out. Never sent whole, the
                // engine never read it as a request: it was not.
                error.EngineUnreachable => return if (self.last_sends > 0) error.OutcomeUnknown else error.EngineUnreachable,
                // The call is never carried out in the new history, where its ids may name other
                // rows. Sent before, it may have been carried out in the old one before the
                // rebuild: its outcome is unknown. Never sent, it was not.
                error.HistoryChanged => return if (self.last_sends > 0) error.OutcomeUnknown else error.HistoryChanged,
                // What the engine now at the socket is, another version, another user's, or one
                // that breaks the protocol, says nothing of the engine that read the call whole
                // and went away: that one may have carried it out.
                error.VersionUnsupported, error.ProtocolViolation, error.Unauthenticated => |e| return if (self.last_sends > 0) error.OutcomeUnknown else e,
                error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong => |e| return e,
            };
            @memcpy(conn.buf[api.header_size..][0..body.len], body);
            // A write that fails left at most part of the frame, which the engine never reads as
            // a request: only a whole frame written counts as sent.
            socket.sendRaw(conn.fd, conn.buf, .request, @backingInt(self.session), number, &conn.nonce, body.len) catch |err| switch (err) {
                error.SendFailed => {
                    conn.close();
                    continue;
                },
            };
            self.last_sends += 1;
            std.crypto.secureZero(u8, conn.buf[api.header_size..][0..body.len]);
            var count: u64 = 0;
            switch (socket.readFrame(conn.fd, conn.buf, &count)) {
                .message => |msg| switch (msg.header.kind) {
                    .reply => {
                        // The number 0 is a refusal made before the core: the number is not
                        // taken, and the next call uses it.
                        if (msg.header.number != number and msg.header.number != 0) return error.ProtocolViolation;
                        const r = self.reply;
                        try decode(.reply, &msg, r);
                        const reply = switch (api.tagOf(api.ReplyBody, r)) {
                            .call => api.caseOf(api.ReplyBody, "call", r).*,
                            .read => return error.ProtocolViolation,
                        };
                        self.number_taken = msg.header.number != 0;
                        switch (reply) {
                            .accepted => if (!self.number_taken) return error.ProtocolViolation,
                            .refused => {},
                        }
                        return reply;
                    },
                    .hello, .welcome, .register, .registered, .request, .read, .state, .follow, .events, .resync, .error_msg => return error.ProtocolViolation,
                },
                .closed, .bad => {
                    conn.close();
                    continue;
                },
                .refuse => return error.ProtocolViolation,
            }
        }
        // Every try ended: the call is unknown only if one of them wrote it whole.
        return if (self.last_sends > 0) error.OutcomeUnknown else error.EngineUnreachable;
    }

    /// Carries out a read, as `ReadClient.read` does, on the client's connection.
    pub fn read(self: *Client, c: *const api.ReadCall) Error!Answer {
        return self.reads.read(c);
    }

    /// A read answered with one reply, which the caller destroys.
    pub fn readReply(self: *Client, c: *const api.ReadCall) Error!*api.ReadReply {
        return self.reads.readReply(c);
    }

    /// A call whose outcome is unknown leaves its number unresolved: the next call goes in a
    /// session of its own. Whatever the failure, once the request left whole, the engine may
    /// have carried it out under that number.
    fn noteUnresolved(self: *Client, err: Error) void {
        switch (err) {
            error.OutcomeUnknown => self.unresolved = true,
            // A failure before the request left leaves the number to the next call.
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => {
                if (self.last_sends > 0) self.unresolved = true;
            },
            // The request never left (`send` says `OutcomeUnknown` for one that did), and a client
            // in another history sends nothing again.
            error.HistoryChanged => {},
        }
    }

    /// The whole state the clients see, as of the engine's last flushed input.
    pub fn snapshot(self: *Client) Error!Result(*Projection) {
        return self.reads.snapshot();
    }
};

/// What a read brings back: one reply, or the bytes of an answer sent in several messages (the
/// whole state, or an export's text), put together.
pub const Answer = union(enum) {
    reply: *api.ReadReply,
    bytes: []u8,

    pub fn deinit(self: Answer, gpa: std.mem.Allocator) void {
        switch (self) {
            .reply => |r| gpa.destroy(r),
            .bytes => |b| gpa.free(b),
        }
    }
};

fn snapshotOn(gpa: std.mem.Allocator, got: Answer) Error!Result(*Projection) {
    defer got.deinit(gpa);
    switch (got) {
        .reply => |r| return switch (api.tagOf(api.ReadReply, r)) {
            .refused => .{ .refused = api.caseOf(api.ReadReply, "refused", r).* },
            // The whole state comes in `state` messages, never as the answer to another read.
            .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts => error.ProtocolViolation,
            .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list => error.ProtocolViolation,
            .record_query, .record_head, .record_verify, .receipts_list, .receipts_get, .receipts_export => error.ProtocolViolation,
        },
        .bytes => |bytes| {
            const out = try gpa.create(Projection);
            errdefer gpa.destroy(out);
            api.decodeAll(Projection, bytes, out) catch |err| switch (err) {
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.ProtocolViolation,
            };
            // A state that does not hold together is not one the engine was ever in.
            if (!core.invariants.projectionHolds(out)) return error.ProtocolViolation;
            return .{ .ok = out };
        },
    }
}

/// Whether a `secrets.add` names its own value in its name or its hosts, or has no value: the
/// engine refuses it, before its name and hosts are written down. Never inlined, so its frame
/// lies below its caller's, where `scrubStack` writes.
noinline fn secretInMeta(c: *const api.MutationCall) bool {
    switch (c.*) {
        .secrets => |*s| switch (s.*) {
            .add => |*a| {
                const value = a.value.slice();
                if (value.len == 0) return true;
                if (std.mem.indexOf(u8, a.name.slice(), value) != null) return true;
                for (a.allowed_hosts.constSlice()) |*h| {
                    if (std.mem.indexOf(u8, h.slice(), value) != null) return true;
                }
                return false;
            },
            .attach, .detach, .delete => return false,
        },
        .computers, .network, .checkpoints, .links, .ports => return false,
    }
}

/// Encodes an `api.Request` of `history` and `c` into `buf`, as `api.encode` writes one: its
/// fields in order, each from where it is. The call, which can hold a secret's value, is never
/// copied into a `Request` to be encoded.
noinline fn encodeRequestInto(buf: []u8, history: api.HistoryId, c: *const api.MutationCall) api.EncodeError![]u8 {
    comptime {
        const fields = @typeInfo(api.Request).@"struct".field_names;
        if (fields.len != 2 or !std.mem.eql(u8, fields[0], "history") or !std.mem.eql(u8, fields[1], "call")) {
            @compileError("a request is its history, then its call");
        }
    }
    var w: api.BufferWriter = .{ .buf = buf };
    try api.encode(&w, api.HistoryId, &history);
    try api.encode(&w, api.MutationCall, c);
    return w.written();
}

/// How many bytes of the stack `scrubStack` writes over: more than encoding and validating a call
/// take.
const scrub_size = 32 * 1024;

/// Writes zeros over the stack below its caller's frame, where encoding or validating a call ran.
/// Copying a secret's value into the encoding passes it through the stack in a debug build, and
/// validating it computes its digest in frames of the standard library: both leave it there, and
/// no later frame of the call is sure to write over it.
noinline fn scrubStack() void {
    var area: [scrub_size]u8 = undefined;
    std.crypto.secureZero(u8, &area);
}

/// What validating a call before it is sent works in: its sealed body, and the call decoded.
const Check = struct {
    sealed: [api.body_size_max]u8,
    request: api.Request,
};

/// The refusal the engine's validation gives the request `body`, found before sending it.
noinline fn refusedLocally(body: []const u8, session: u64, number: u64, check: *Check) ?api.ErrorCode {
    const header: api.Header = .{
        .version = api.version,
        .kind = .request,
        .body_size = @intCast(body.len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
    };
    // Validation reads the call as the engine seals it; the key only changes the digest.
    const key: [32]u8 = @splat(0);
    // `seal` wipes the decoded request; the sealed body is wiped here.
    defer std.crypto.secureZero(u8, &check.sealed);
    const sealed = api.seal(&key, header, body, &check.sealed, &check.request) catch |err| switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return .invalid_input,
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .invalid_input,
        error.NoSpace => return .invalid_input,
    };
    const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header, .sealed = sealed.body } };
    _ = input.validate(&raw) catch |err| switch (err) {
        error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return input.refusal(err),
    };
    return null;
}

/// The most bytes an answer in several messages may hold.
const answer_size_max: usize = 64 << 20;

/// The part of an export's text a reply carries, when it carries one.
fn exportPart(reply: *const api.ReadReply) ?*const api.Chunk {
    return switch (api.tagOf(api.ReadReply, reply)) {
        .receipts_export => {
            const e = api.constCaseOf(api.ReadReply, "receipts_export", reply);
            return switch (api.tagOf(api.ExportResult, e)) {
                .text => api.constCaseOf(api.ExportResult, "text", e),
                .written => null,
            };
        },
        .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts => null,
        .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list => null,
        .record_query, .record_head, .record_verify, .receipts_list, .receipts_get, .refused => null,
    };
}

/// Sends a read of `history` on `conn` and puts its answer together. The engine refuses a read of
/// another history than its own. Sets `sent.*` once the whole request frame has been written.
fn readOn(gpa: std.mem.Allocator, conn: *Conn, history: api.HistoryId, c: *const api.ReadCall, sent: ?*bool) Error!Answer {
    const req: api.Read = .{ .history = history, .call = c.* };
    const body = api.encodeToBuffer(api.Read, &req, conn.buf[api.header_size..]) catch |err| switch (err) {
        // A read fits in a frame: the protocol checks it when compiling.
        error.NoSpace => return error.ProtocolViolation,
    };
    socket.sendRaw(conn.fd, conn.buf, .read, 0, 0, &conn.nonce, body.len) catch |err| switch (err) {
        error.SendFailed => return error.EngineUnreachable,
    };
    if (sent) |flag| flag.* = true;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var expected: u16 = 0;
    var index: u16 = 0;
    while (true) {
        var count: u64 = 0;
        switch (socket.readFrame(conn.fd, conn.buf, &count)) {
            .message => |msg| switch (msg.header.kind) {
                .reply => {
                    const r = try gpa.create(api.ReplyBody);
                    defer gpa.destroy(r);
                    try decode(.reply, &msg, r);
                    const rr = switch (api.tagOf(api.ReplyBody, r)) {
                        .read => api.caseOf(api.ReplyBody, "read", r),
                        .call => return error.ProtocolViolation,
                    };
                    // An export's text comes in parts, each a reply.
                    if (exportPart(rr)) |chunk| {
                        if (chunk.index != index) return error.ProtocolViolation;
                        if (index == 0) expected = chunk.count;
                        if (chunk.count != expected or expected == 0) return error.ProtocolViolation;
                        if (out.items.len + chunk.bytes.len > answer_size_max) return error.ProtocolViolation;
                        try out.appendSlice(gpa, chunk.bytes.slice());
                        index += 1;
                        if (index == expected) return .{ .bytes = try out.toOwnedSlice(gpa) };
                        continue;
                    }
                    if (index != 0) return error.ProtocolViolation;
                    // The reply is handed out as the `ReadReply` it holds, at the start of it.
                    const moved = try gpa.create(api.ReadReply);
                    // Copied byte for byte: an assignment would go through the stack in a debug
                    // build, and a reply is up to a frame's body.
                    @memcpy(std.mem.asBytes(moved), std.mem.asBytes(rr));
                    out.deinit(gpa);
                    return .{ .reply = moved };
                },
                .state => {
                    const chunk = try gpa.create(api.StateChunk);
                    defer gpa.destroy(chunk);
                    try decode(.state, &msg, chunk);
                    if (chunk.index != index) return error.ProtocolViolation;
                    if (index == 0) expected = chunk.count;
                    if (chunk.count != expected or expected == 0) return error.ProtocolViolation;
                    if (out.items.len + chunk.bytes.len > answer_size_max) return error.ProtocolViolation;
                    try out.appendSlice(gpa, chunk.bytes.slice());
                    index += 1;
                    if (index == expected) return .{ .bytes = try out.toOwnedSlice(gpa) };
                },
                .hello, .welcome, .register, .registered, .request, .read, .follow, .events, .resync, .error_msg => return error.ProtocolViolation,
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => return error.ProtocolViolation,
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Reads answered a page at a time
// ---------------------------------------------------------------------------------------------

/// The most pages one paged read takes. Each page is also held to be a step past the one
/// before, so the pages end; this bounds an engine that would hand out pages for ever.
pub const pages_max = 1 << 16;

/// What a reply of the kind `tag` holds.
pub fn PageOf(comptime tag: std.meta.Tag(api.ReadReply)) type {
    switch (tag) {
        .refused => @compileError("a refusal is no answer to a read"),
        .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .secrets_list => {},
        .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_head => {},
        .record_verify, .receipts_list, .receipts_get, .receipts_export => {},
    }
    return @FieldType(api.ReadReply, @tagName(tag));
}

/// A reply read as the answer `tag` names: that answer, the engine's refusal, or another answer,
/// which answers no read that asked for `tag`.
pub fn ReplyAs(comptime tag: std.meta.Tag(api.ReadReply)) type {
    return union(enum) { answer: *PageOf(tag), refused: api.ErrorCode, other };
}

/// Reads the reply `r` as the answer `tag` names. Its case is read apart (`api.tagOf`), so a
/// reply, up to a frame's body, is never copied onto the stack.
pub fn replyAs(comptime tag: std.meta.Tag(api.ReadReply), r: *api.ReadReply) ReplyAs(tag) {
    return switch (api.tagOf(api.ReadReply, r)) {
        .refused => .{ .refused = api.caseOf(api.ReadReply, "refused", r).* },
        inline .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .secrets_list => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
        inline .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_head => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
        inline .record_verify, .receipts_list, .receipts_get, .receipts_export => |got| if (comptime got == tag) .{ .answer = api.caseOf(api.ReadReply, @tagName(tag), r) } else .other,
    };
}

/// The number a page's `next` stands for, whichever kind of id or position it is.
fn positionOf(next: anytype) u64 {
    return switch (@typeInfo(@TypeOf(next))) {
        .@"enum" => @backingInt(next),
        .int => next,
        .type, .void, .bool, .noreturn, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => @compileError("a page's next is an id or a position"),
        .undefined, .null, .optional, .error_union, .error_set, .@"union", .@"fn", .@"opaque", .frame => @compileError("a page's next is an id or a position"),
        .@"anyframe", .vector, .enum_literal, .spirv => @compileError("a page's next is an id or a position"),
    };
}

/// What a page of the kind `tag` gives as the place to go on from.
fn NextOf(comptime tag: std.meta.Tag(api.ReadReply)) type {
    return @typeInfo(@FieldType(PageOf(tag), "next")).optional.child;
}

/// The field of the read `c` that says which page comes next: null for the first.
fn cursorOf(comptime tag: std.meta.Tag(api.ReadReply), c: *api.ReadCall) *?NextOf(tag) {
    return switch (tag) {
        .secrets_list => &c.secrets.list.after,
        .checkpoints_list => &c.checkpoints.list.after,
        .checkpoints_diff => &c.checkpoints.diff.after,
        .links_list_pending => &c.links.list_pending.after,
        .receipts_list => &c.receipts.list.after,
        .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .ports_list => @compileError("not a read answered a page at a time: " ++ @tagName(tag)),
        .record_query, .record_head, .record_verify, .receipts_get, .receipts_export, .refused => @compileError("not a read answered a page at a time: " ++ @tagName(tag)),
    };
}

/// Every page of a read answered a page at a time, in order: `secrets.list`, `checkpoints.list`,
/// `checkpoints.diff`, `links.list_pending` and `receipts.list`, from the first. Each page's
/// `next` goes into the read of the page after, and must be a step past the one before. The C
/// interface and the `silo` command both read pages through it, so they hand out the same rows.
pub fn Pages(comptime tag: std.meta.Tag(api.ReadReply)) type {
    return struct {
        const Self = @This();
        pub const Page = PageOf(tag);
        pub const Row = @FieldType(Page, "rows").Item;

        reads: *ReadClient,
        call: api.ReadCall,
        pages: usize = 0,
        last: ?u64 = null,
        ended: bool = false,
        /// The reply that holds the page handed out last, on the heap: a page is up to a
        /// frame's body.
        reply: ?*api.ReadReply = null,

        /// The pages of `first`, which asks for the first page: its cursor is null.
        pub fn init(reads: *ReadClient, first: api.ReadCall) Self {
            var self: Self = .{ .reads = reads, .call = first };
            std.debug.assert(cursorOf(tag, &self.call).* == null);
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.release();
        }

        fn release(self: *Self) void {
            if (self.reply) |r| self.reads.gpa.destroy(r);
            self.reply = null;
        }

        /// The next page, held until the next call or `deinit`; null after the last one. A
        /// refusal of the engine ends the pages. A reply that is not a page of this read, a page
        /// that does not move past the one before, or more than `pages_max` pages, is
        /// `ProtocolViolation`.
        pub fn next(self: *Self) Error!?Result(*const Page) {
            self.release();
            if (self.ended) return null;
            if (self.pages == pages_max) return error.ProtocolViolation;
            self.pages += 1;
            const r = try self.reads.readReply(&self.call);
            self.reply = r;
            const page = switch (replyAs(tag, r)) {
                .answer => |p| p,
                .refused => |code| {
                    self.ended = true;
                    return .{ .refused = code };
                },
                .other => return error.ProtocolViolation,
            };
            if (page.next) |n| {
                // A page that does not move past the one before would be asked for again for ever.
                const position = positionOf(n);
                if (self.last) |before| {
                    if (position <= before) return error.ProtocolViolation;
                }
                self.last = position;
                cursorOf(tag, &self.call).* = n;
            } else self.ended = true;
            return .{ .ok = page };
        }
    };
}

/// The lines of a record query, page after page, each page going on after the last line of the
/// one before, until no line is left or the query's limit is reached. Each page is the lines as
/// the engine stores them, each with its newline.
pub const RecordPages = struct {
    reads: *ReadClient,
    call: api.ReadCall,
    /// The limit the query was given: how many lines in all.
    limit: ?u32,
    lines: u64 = 0,
    pages: usize = 0,
    ended: bool = false,
    /// The reply that holds the lines handed out last, on the heap.
    reply: ?*api.ReadReply = null,

    /// The pages of `query`, from the line after its `after_seq`.
    pub fn init(reads: *ReadClient, query: api.RecordQuery) RecordPages {
        return .{ .reads = reads, .call = .{ .record = .{ .query = query } }, .limit = query.limit };
    }

    pub fn deinit(self: *RecordPages) void {
        self.release();
    }

    fn release(self: *RecordPages) void {
        if (self.reply) |r| self.reads.gpa.destroy(r);
        self.reply = null;
    }

    /// The next page's lines, held until the next call or `deinit`; null after the last page.
    /// A query of no line is still asked of the engine: it still names a computer it does not
    /// hold, or a record that does not read. A reply that is not a page of lines, a page that
    /// does not go on past the line the query went on from, or more than `pages_max` pages, is
    /// `ProtocolViolation`.
    pub fn next(self: *RecordPages) Error!?Result([]const u8) {
        self.release();
        if (self.ended) return null;
        if (self.pages == pages_max) return error.ProtocolViolation;
        self.pages += 1;
        const r = try self.reads.readReply(&self.call);
        self.reply = r;
        const page = switch (replyAs(.record_query, r)) {
            .answer => |p| p,
            .refused => |code| {
                self.ended = true;
                return .{ .refused = code };
            },
            .other => return error.ProtocolViolation,
        };
        const text = page.lines.slice();
        self.lines += std.mem.count(u8, text, "\n");
        const q = &self.call.record.query;
        const n = page.next_seq orelse {
            self.ended = true;
            return .{ .ok = text };
        };
        if (self.limit) |lim| {
            if (self.lines >= lim) {
                self.ended = true;
                return .{ .ok = text };
            }
        }
        // A page that does not move past the line the query went on from would be asked for
        // again for ever.
        if (q.after_seq) |before| {
            if (n <= before) return error.ProtocolViolation;
        }
        q.after_seq = n;
        if (self.limit) |lim| q.limit = lim - @as(u32, @intCast(self.lines));
        return .{ .ok = text };
    }
};

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

pub const Update = union(enum) {
    /// Nothing new before the time ran out.
    none,
    /// Whole inputs' events were applied; the records are in `Follower.applied`.
    events: usize,
    /// The follower started again from the whole state.
    resynced,
};

/// A client that follows the engine. What it shows is the core's follower: the state the
/// engine had at one event number, never part of an input.
pub const Follower = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    path_buf: sys.PathBuf,
    path_len: usize,
    conn: Conn,
    /// The state shown, and the events of an input not yet whole. It holds at most the events
    /// of one input: one that never ends is refused.
    following: *core.projection.Follower,
    /// The events the last `poll` applied: whole inputs, in order.
    applied: std.ArrayList(api.EventRecord) = .empty,
    /// One `events` message, decoded.
    events: *api.Events,

    /// The most records one message adds to `applied`: its own, and those staged of the input
    /// its first records end.
    const per_message_max = api.events_per_message_max + core.limits.events_per_input_max;
    /// The most events one `poll` applies. What came after waits in the socket for the next.
    pub const applied_max = 4 * per_message_max;

    pub fn open(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*Follower {
        const self = try create(gpa, data, opts);
        errdefer self.close();
        try self.connect();
        return self;
    }

    /// A follower that has not connected yet. `cancel` reaches it from here on: a cancel before
    /// or during `connect` ends it at once.
    pub fn create(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*Follower {
        const self = try gpa.create(Follower);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .opts = opts,
            .path_buf = undefined,
            .path_len = 0,
            .conn = .{ .buf = try gpa.create(socket.FrameBuf) },
            .following = undefined,
            .events = undefined,
        };
        errdefer gpa.destroy(self.conn.buf);
        self.path_len = (try dataSocketPath(&self.path_buf, data)).len;
        self.following = try gpa.create(core.projection.Follower);
        errdefer gpa.destroy(self.following);
        self.events = try gpa.create(api.Events);
        errdefer gpa.destroy(self.events);
        try self.applied.ensureTotalCapacityPrecise(gpa, applied_max);
        return self;
    }

    /// Connects, reads the whole state, and follows from its number.
    pub fn connect(self: *Follower) Error!void {
        try self.conn.open(self.path(), self.opts);
        errdefer self.conn.close();
        try self.resync();
    }

    pub fn close(self: *Follower) void {
        self.conn.close();
        self.applied.deinit(self.gpa);
        self.gpa.destroy(self.events);
        self.gpa.destroy(self.following);
        self.gpa.destroy(self.conn.buf);
        self.gpa.destroy(self);
    }

    /// Wakes a `poll` in another thread, and keeps the follower from connecting again.
    pub fn cancel(self: *Follower) void {
        self.conn.cancel();
    }

    /// The connection to wait on for the next events, or null when it dropped.
    pub fn waitFd(self: *const Follower) ?sys.Fd {
        return if (self.conn.fd >= 0) self.conn.fd else null;
    }

    /// The state the follower shows: the engine's, at one event number.
    pub fn view(self: *const Follower) *const Projection {
        return self.following.view();
    }

    fn path(self: *const Follower) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Takes the whole state again, then follows from its number. A failure drops the
    /// connection, so the next `poll` starts again; what the follower shows stays as it was.
    fn resync(self: *Follower) Error!void {
        errdefer self.conn.close();
        const snap = switch (try snapshotOn(self.gpa, try readOn(self.gpa, &self.conn, self.conn.history, &.{ .engine = .snapshot }, null))) {
            .ok => |p| p,
            .refused => return error.ProtocolViolation,
        };
        defer self.gpa.destroy(snap);
        self.following.resetTo(snap);
        const f: api.Follow = .{ .history = snap.history, .after = snap.seq };
        socket.sendMessage(self.conn.fd, self.conn.buf, .follow, 0, 0, &self.conn.nonce, &f) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
    }

    /// The engine sent what this follower cannot follow. It keeps the last whole state it
    /// showed and drops the connection: its next `poll` starts again from the whole state.
    fn lost(self: *Follower) Error {
        self.conn.close();
        return error.ProtocolViolation;
    }

    /// Waits up to `timeout_ms` for events, and applies every whole input that came. The time is
    /// never negative: a wait for ever is the caller's own, on `waitFd`.
    pub fn poll(self: *Follower, timeout_ms: u31) Error!Update {
        self.applied.clearRetainingCapacity();
        if (self.conn.fd < 0) {
            try self.conn.open(self.path(), self.opts);
            try self.resync();
            return .resynced;
        }
        var wait: i32 = timeout_ms;
        while (self.applied.capacity - self.applied.items.len >= per_message_max) {
            // A wait on a connection that cannot be waited on finds it broken, as a read would:
            // the next `poll` starts again from the engine's whole state.
            const readable = socket.pollReadable(self.conn.fd, wait) catch |err| switch (err) {
                error.PollFailed => {
                    self.conn.close();
                    break;
                },
                // A time of a `u31` is never below -1.
                error.InvalidTimeout => break,
            };
            if (!readable) break;
            // After the first message, take only what is already there.
            wait = 0;
            var count: u64 = 0;
            switch (socket.readFrame(self.conn.fd, self.conn.buf, &count)) {
                .message => |msg| switch (msg.header.kind) {
                    .events => try self.receive(&msg),
                    .resync => {
                        var rs: api.Resync = undefined;
                        decode(.resync, &msg, &rs) catch |err| switch (err) {
                            error.ProtocolViolation => return self.lost(),
                        };
                        self.conn.history = rs.history;
                        try self.resync();
                        return .resynced;
                    },
                    .hello, .welcome, .register, .registered, .request, .reply, .read, .state, .follow, .error_msg => return self.lost(),
                },
                .closed, .bad => {
                    // The engine went away: start again from its state when it is back.
                    self.conn.close();
                    break;
                },
                .refuse => return self.lost(),
            }
        }
        if (self.applied.items.len == 0) return .none;
        return .{ .events = self.applied.items.len };
    }

    /// Takes the events of one message. Each goes to the core's follower, which applies an
    /// input only once it is whole and leaves the state as it was when any of it fails.
    fn receive(self: *Follower, msg: *const socket.Message) Error!void {
        decode(.events, msg, self.events) catch |err| switch (err) {
            error.ProtocolViolation => return self.lost(),
        };
        for (self.events.records.constSlice()) |*record| {
            const staged = self.following.staged.len;
            self.following.receive(self.events.history, record) catch |err| switch (err) {
                // An event of another history, one that does not follow the last, one about a
                // row the follower does not hold, or more events than an input has.
                error.HistoryMismatch, error.Gap, error.UnknownRow, error.TableFull => return self.lost(),
            };
            // The input's events are still where they were staged, this one after them.
            if (record.ends_input) self.applied.appendSliceAssumeCapacity(self.following.staged.items[0 .. staged + 1]);
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The forms this file never uses to take a failure or a case without naming it.
const unnamed_forms = [_][]const u8{ "catch " ++ "{}", "catch " ++ "unreachable", "else " ++ "=>" };

test "every failure caught and every case read in this file is named" {
    const source = @embedFile("client.zig");
    for (unnamed_forms) |form| {
        if (std.mem.indexOf(u8, source, form)) |at| {
            std.debug.print("client.zig: `{s}` at line {d}\n", .{ form, std.mem.count(u8, source[0..at], "\n") + 1 });
            return error.TestUnexpectedResult;
        }
    }
}

/// Base directory for test sockets: `$ATELIER_TMP` when short enough to keep Unix domain socket
/// paths well under macOS's 104-byte `sun_path` limit (matching `test/support.zig`), else `/tmp`.
fn testTmpBase() []const u8 {
    if (sys.getenv("ATELIER_TMP")) |t| {
        const trimmed = std.mem.trimEnd(u8, t, "/");
        if (trimmed.len > 0 and trimmed.len < 40) return trimmed;
    }
    return "/tmp";
}

/// A socket that takes one connection and keeps the role its `hello` gives.
const HelloListener = struct {
    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,
    listen_fd: sys.Fd = -1,
    role: ?api.ClientRole = null,

    fn start(self: *HelloListener) !std.Thread {
        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const dir = try sys.pathZ(&self.dir, "{s}/silo-client-{x}", .{ testTmpBase(), std.mem.readInt(u32, &rnd, .little) });
        self.dir_len = dir.len;
        try sys.mkdirPrivate(dir);
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/run", .{dir}));
        self.listen_fd = try socket.listen(try dataSocketPath(&buf, dir));
        return std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *HelloListener) void {
        const ready = socket.pollReadable(self.listen_fd, 5000) catch return;
        if (!ready) return;
        const fd = (socket.acceptNext(self.listen_fd) catch return) orelse return;
        defer sys.close(fd);
        socket.setTimeouts(fd, 2000);
        const buf = testing.allocator.create(socket.FrameBuf) catch return;
        defer testing.allocator.destroy(buf);
        var count: u64 = 0;
        switch (socket.readFrame(fd, buf, &count)) {
            .message => |msg| {
                var hello: api.Hello = undefined;
                socket.decodeBody(.hello, &msg, &hello) catch return;
                self.role = hello.role;
            },
            .closed, .bad, .refuse => {},
        }
    }

    fn stop(self: *HelloListener) void {
        sys.close(self.listen_fd);
        const dir = self.dir[0..self.dir_len :0];
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "run/engine.sock", "run" }) |rel| {
            const p = sys.pathZ(&buf, "{s}/{s}", .{ dir, rel }) catch |err| switch (err) {
                error.NameTooLong => continue,
            };
            // Whichever of the two removes it: one is a socket, the other a directory.
            _ = std.c.unlink(p.ptr);
            _ = std.c.rmdir(p.ptr);
        }
        _ = std.c.rmdir(dir.ptr);
    }
};

test "a client says the role it was opened with" {
    for ([_]api.ClientRole{ .app, .recorder, .command }) |role| {
        var listener: HelloListener = .{};
        const thread = try listener.start();
        defer listener.stop();
        // The listener closes after the hello, so the client never gets its welcome.
        try testing.expectError(error.EngineUnreachable, Client.open(testing.allocator, listener.dir[0..listener.dir_len], .{ .role = role, .retries = 0, .io_timeout_ms = 2000 }));
        thread.join();
        if (listener.role == null or listener.role.? != role) {
            std.debug.print("opened as {s}, said hello as {?s}\n", .{ @tagName(role), if (listener.role) |r| @tagName(r) else null });
            return error.TestUnexpectedResult;
        }
    }
}

fn addCall(name: []const u8, host: []const u8, value: []const u8) !api.MutationCall {
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init(host));
    return .{ .secrets = .{ .add = .{ .name = try api.SecretName.init(name), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } };
}

test "a secret whose name or host holds its value, or that has none, is refused before it is sent" {
    try testing.expect(!secretInMeta(&try addCall("github", "api.github.com", "ghp_value")));
    try testing.expect(secretInMeta(&try addCall("ghp_value", "api.github.com", "ghp_value")));
    try testing.expect(secretInMeta(&try addCall("github", "api.github.com", "github")));
    try testing.expect(secretInMeta(&try addCall("github", "api.github.com", "")));
    const start: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };
    try testing.expect(!secretInMeta(&start));
}

/// `refusedLocally`, with what it works in.
fn refusedHere(body: []const u8, session: u64, number: u64) !?api.ErrorCode {
    const check = try testing.allocator.create(Check);
    defer testing.allocator.destroy(check);
    return refusedLocally(body, session, number, check);
}

test "a call the engine's validation refuses is refused here, and takes no number" {
    var buf: [1024]u8 = undefined;
    const history: api.HistoryId = @fromBackingInt(7);
    const local: api.Request = .{ .history = history, .call = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("127.0.0.1") } } } };
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_host), try refusedHere(try api.encodeToBuffer(api.Request, &local, &buf), 1, 1));
    const public: api.Request = .{ .history = history, .call = .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } } };
    const body = try api.encodeToBuffer(api.Request, &public, &buf);
    try testing.expectEqual(@as(?api.ErrorCode, null), try refusedHere(body, 1, 1));
    // A request with no session or no number, and bytes that are no call.
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere(body, 0, 1));
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere(body, 1, 0));
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere("\xff\xff\xff", 1, 1));
    // A read sent as a request is no call either.
    const read: api.Read = .{ .history = history, .call = .{ .computers = .list } };
    try testing.expectEqual(@as(?api.ErrorCode, .invalid_input), try refusedHere(try api.encodeToBuffer(api.Read, &read, &buf), 1, 1));
}

test "a request is encoded field by field as the codec encodes it whole" {
    const history: api.HistoryId = @fromBackingInt(0x1234_5678_9abc_def0_1122_3344_5566_7788);
    const calls = [_]api.MutationCall{
        try addCall("github", "api.github.com", "ghp_value"),
        .{ .computers = .{ .start = .{ .computer = @fromBackingInt(3) } } },
        .{ .network = .{ .allow_host = .{ .computer = @fromBackingInt(1), .host = try api.Host.init("pypi.org") } } },
    };
    const buf = try testing.allocator.alloc(u8, 2 * api.body_size_max);
    defer testing.allocator.free(buf);
    for (&calls) |*c| {
        const req: api.Request = .{ .history = history, .call = c.* };
        const whole = try api.encodeToBuffer(api.Request, &req, buf[0..api.body_size_max]);
        try testing.expectEqualSlices(u8, whole, try encodeRequestInto(buf[api.body_size_max..], history, c));
    }
}

test "a whole state that does not read, or does not hold together, is not taken" {
    const gpa = testing.allocator;
    const state = try gpa.create(core.State);
    defer gpa.destroy(state);
    core.invariants.fixture(state);
    const whole = try gpa.create(Projection);
    defer gpa.destroy(whole);
    whole.fill(state);
    const buf = try gpa.alloc(u8, comptime api.maxEncodedSize(Projection));
    defer gpa.free(buf);

    const good = try snapshotOn(gpa, .{ .bytes = try gpa.dupe(u8, try api.encodeToBuffer(Projection, whole, buf)) });
    try testing.expectEqualSlices(u8, &core.projection.digest(whole), &core.projection.digest(good.ok));
    gpa.destroy(good.ok);

    // Cut short.
    try testing.expectError(error.ProtocolViolation, snapshotOn(gpa, .{ .bytes = try gpa.dupe(u8, buf[0..40]) }));
    // Two computers under one id: it reads, and is no state the engine was in.
    whole.computers.items[2].id = whole.computers.items[1].id;
    try testing.expectError(error.ProtocolViolation, snapshotOn(gpa, .{ .bytes = try gpa.dupe(u8, try api.encodeToBuffer(Projection, whole, buf)) }));

    // The engine's refusal comes back as it is; any other reply is no answer to a snapshot.
    const refused = try gpa.create(api.ReadReply);
    refused.* = .{ .refused = .session_evicted };
    try testing.expectEqual(Result(*Projection){ .refused = .session_evicted }, try snapshotOn(gpa, .{ .reply = refused }));
    const other = try gpa.create(api.ReadReply);
    other.* = .{ .record_verify = .{ .ok = true, .checked_lines = 0, .first_bad_seq = null } };
    try testing.expectError(error.ProtocolViolation, snapshotOn(gpa, .{ .reply = other }));
}

test "a paged read's position is the number of its id, or itself" {
    try testing.expectEqual(@as(u64, 9), positionOf(@as(api.CheckpointId, @fromBackingInt(9))));
    try testing.expectEqual(@as(u64, 4), positionOf(@as(u32, 4)));
}

test "a reply is read as the answer asked for, the engine's refusal, or another answer" {
    const r = try testing.allocator.create(api.ReadReply);
    defer testing.allocator.destroy(r);
    r.* = .{ .record_verify = .{ .ok = true, .checked_lines = 3, .first_bad_seq = null } };
    switch (replyAs(.record_verify, r)) {
        .answer => |v| try testing.expectEqual(@as(u64, 3), v.checked_lines),
        .refused, .other => return error.TestUnexpectedResult,
    }
    try testing.expect(replyAs(.record_head, r) == .other);
    r.* = .{ .refused = .unknown_computer };
    switch (replyAs(.record_verify, r)) {
        .refused => |code| try testing.expectEqual(api.ErrorCode.unknown_computer, code),
        .answer, .other => return error.TestUnexpectedResult,
    }
}

test "a data directory whose socket path is too long is refused by name" {
    var buf: sys.PathBuf = undefined;
    const long: [200]u8 = @splat('d');
    try testing.expectError(error.SocketPathTooLong, dataSocketPath(&buf, &long));
    try testing.expectEqualStrings("/data/run/engine.sock", try dataSocketPath(&buf, "/data/"));
}

// ---------------------------------------------------------------------------------------------
// A client pinned to its history, against an engine a test rebuilds
// ---------------------------------------------------------------------------------------------

/// An engine for the client's tests, on a socket of its own, one connection at a time. It checks
/// sessions and the history of each request and read as the real engine does, and numbers its
/// sessions from 1 again in each history, as a rebuilt engine does: a session id of one history
/// names another session in the next. A test arms a fault for the next request or read, or one
/// for each of the next few, refuses the next registers, or drops the connection, evicts the
/// sessions or rebuilds the engine between two calls.
const RebuiltEngine = struct {
    const histories_max = 64;
    const sessions_max = 64;

    const Fault = enum {
        none,
        /// The connection drops before the request is carried out.
        drop_before,
        /// The request is carried out, and the connection drops before its reply.
        drop_after,
        /// As `drop_before`, then the engine is rebuilt.
        rebuild_before,
        /// As `drop_after`, then the engine is rebuilt.
        rebuild_after,
        /// Every session is evicted before the request is read.
        evict,
        /// The request is not carried out, and its reply's header is one the protocol refuses,
        /// sent with a whole frame as its body: a client that reads the header alone leaves that
        /// frame on the connection.
        malformed_reply,
    };

    const faults_max = 4;

    fn rebuilds(fault: Fault) bool {
        return switch (fault) {
            .rebuild_before, .rebuild_after => true,
            .none, .drop_before, .drop_after, .evict, .malformed_reply => false,
        };
    }

    const Session = struct { id: u64, last: u64, reply: api.Reply };

    /// What the engine did in each history, by history number.
    const Counts = struct {
        connections: [histories_max]u32 = @splat(0),
        registered: [histories_max]u32 = @splat(0),
        carried_out: [histories_max]u32 = @splat(0),
        answered: [histories_max]u32 = @splat(0),
        /// Connections accepted, before any hello is read.
        accepted: u32 = 0,
        /// Registers answered by closing the connection.
        registers_refused: u32 = 0,

        fn connectionsTotal(self: *const Counts) u64 {
            var n: u64 = 0;
            for (self.connections) |c| n += c;
            return n;
        }
    };

    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,
    listen_fd: sys.Fd = -1,
    thread: ?std.Thread = null,
    buf: *socket.FrameBuf = undefined,
    request: *api.Request = undefined,
    read: *api.Read = undefined,
    reply: *api.ReplyBody = undefined,
    whole: *Projection = undefined,
    chunk: *api.StateChunk = undefined,
    encoded: []u8 = &.{},

    mutex: sys.Mutex = .{},
    stopping: bool = false,
    conn_fd: sys.Fd = -1,
    /// The history the engine is in: 1, then one more at each rebuild.
    history: u64 = 1,
    sessions: [sessions_max]Session = undefined,
    sessions_len: usize = 0,
    next_session: u64 = 1,
    next_op: u64 = 1,
    /// The faults of the next requests and reads, in order.
    faults: [faults_max]Fault = @splat(.none),
    /// How many of the next registers are answered by closing the connection.
    refuse_registers: u32 = 0,
    counts: Counts = .{},

    fn historyId(n: u64) api.HistoryId {
        return @fromBackingInt(0x5110_0000_0000 + @as(u128, n));
    }

    fn start(self: *RebuiltEngine) !void {
        const gpa = testing.allocator;
        self.buf = try gpa.create(socket.FrameBuf);
        errdefer gpa.destroy(self.buf);
        self.request = try gpa.create(api.Request);
        errdefer gpa.destroy(self.request);
        self.read = try gpa.create(api.Read);
        errdefer gpa.destroy(self.read);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        self.chunk = try gpa.create(api.StateChunk);
        errdefer gpa.destroy(self.chunk);
        self.encoded = try gpa.alloc(u8, comptime api.maxEncodedSize(Projection));
        errdefer gpa.free(self.encoded);
        self.whole = try gpa.create(Projection);
        errdefer gpa.destroy(self.whole);
        // A whole state with no row: a client checks that it holds together, not what it holds.
        self.whole.history = historyId(1);
        self.whole.seq = @fromBackingInt(0);
        self.whole.computers.len = 0;
        self.whole.secrets.len = 0;
        self.whole.attachments.len = 0;
        self.whole.links.len = 0;
        self.whole.ports.len = 0;
        self.whole.operations.len = 0;

        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const dir = try sys.pathZ(&self.dir, "{s}/silo-pin-{x}", .{ testTmpBase(), std.mem.readInt(u32, &rnd, .little) });
        self.dir_len = dir.len;
        try sys.mkdirPrivate(dir);
        var buf: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&buf, "{s}/run", .{dir}));
        self.listen_fd = try socket.listen(try dataSocketPath(&buf, dir));
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *RebuiltEngine) void {
        self.mutex.lock();
        self.stopping = true;
        if (self.conn_fd >= 0) _ = std.c.shutdown(self.conn_fd, std.c.SHUT.RDWR);
        self.mutex.unlock();
        if (self.thread) |t| t.join();
        sys.close(self.listen_fd);
        const gpa = testing.allocator;
        gpa.destroy(self.whole);
        gpa.free(self.encoded);
        gpa.destroy(self.chunk);
        gpa.destroy(self.reply);
        gpa.destroy(self.read);
        gpa.destroy(self.request);
        gpa.destroy(self.buf);
        const dir = self.dir[0..self.dir_len :0];
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "run/engine.sock", "run" }) |rel| {
            const p = sys.pathZ(&buf, "{s}/{s}", .{ dir, rel }) catch |err| switch (err) {
                error.NameTooLong => continue,
            };
            // Whichever of the two removes it: one is a socket, the other a directory.
            _ = std.c.unlink(p.ptr);
            _ = std.c.rmdir(p.ptr);
        }
        _ = std.c.rmdir(dir.ptr);
    }

    fn data(self: *const RebuiltEngine) []const u8 {
        return self.dir[0..self.dir_len];
    }

    fn open(self: *const RebuiltEngine, retries: u32) Error!*Client {
        return Client.open(testing.allocator, self.data(), .{ .retries = retries, .retry_delay_ms = 1, .io_timeout_ms = 5000 });
    }

    fn openReader(self: *const RebuiltEngine, retries: u32) Error!*ReadClient {
        return ReadClient.open(testing.allocator, self.data(), .{ .retries = retries, .retry_delay_ms = 1, .io_timeout_ms = 5000 });
    }

    fn currentHistory(self: *RebuiltEngine) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.history;
    }

    fn countsNow(self: *RebuiltEngine) Counts {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.counts;
    }

    fn canRebuild(self: *RebuiltEngine) bool {
        return self.currentHistory() + 1 < histories_max;
    }

    fn arm(self: *RebuiltEngine, fault: Fault) void {
        self.armEach(&.{fault});
    }

    /// Arms `faults[i]` for the request or read `i` after this one.
    fn armEach(self: *RebuiltEngine, faults: []const Fault) void {
        std.debug.assert(faults.len <= faults_max);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.faults = @splat(.none);
        @memcpy(self.faults[0..faults.len], faults);
    }

    /// Takes the fault of this request or read. Called with the mutex held.
    fn takeFaultLocked(self: *RebuiltEngine) Fault {
        const fault = self.faults[0];
        std.mem.copyForwards(Fault, self.faults[0 .. faults_max - 1], self.faults[1..]);
        self.faults[faults_max - 1] = .none;
        return fault;
    }

    /// Answers the next `n` registers by closing the connection, as an engine that welcomes a
    /// client and then fails does.
    fn refuseRegisters(self: *RebuiltEngine, n: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.refuse_registers = n;
    }

    /// Drops the connection between two calls, as an engine that stops and starts again does.
    fn dropNow(self: *RebuiltEngine) void {
        self.mutex.lock();
        self.dropLocked();
        self.mutex.unlock();
        self.waitClosed();
    }

    /// Waits until the connection dropped is closed on the engine's side, so the client's next
    /// write finds it closed, as it finds an engine that stopped.
    fn waitClosed(self: *RebuiltEngine) void {
        while (true) {
            self.mutex.lock();
            const open_fd = self.conn_fd;
            self.mutex.unlock();
            if (open_fd < 0) return;
            sys.sleepMs(1);
        }
    }

    fn evictNow(self: *RebuiltEngine) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.sessions_len = 0;
    }

    /// Rebuilds the engine from nothing between two calls: a new history, whose sessions are
    /// numbered from 1 again.
    fn rebuildNow(self: *RebuiltEngine) void {
        self.mutex.lock();
        self.rebuildLocked();
        self.dropLocked();
        self.mutex.unlock();
        self.waitClosed();
    }

    fn dropLocked(self: *RebuiltEngine) void {
        if (self.conn_fd >= 0) _ = std.c.shutdown(self.conn_fd, std.c.SHUT.RDWR);
    }

    fn rebuildLocked(self: *RebuiltEngine) void {
        self.history += 1;
        self.sessions_len = 0;
        self.next_session = 1;
    }

    fn serve(self: *RebuiltEngine) void {
        while (true) {
            const ready = socket.pollReadable(self.listen_fd, 20) catch return;
            self.mutex.lock();
            const stopping = self.stopping;
            self.mutex.unlock();
            if (stopping) return;
            if (!ready) continue;
            const fd = (socket.acceptNext(self.listen_fd) catch return) orelse continue;
            socket.setTimeouts(fd, 5000);
            self.mutex.lock();
            self.counts.accepted += 1;
            self.conn_fd = fd;
            self.mutex.unlock();
            self.serveConn(fd);
            // Close under the lock before clearing `conn_fd`: `dropLocked` cannot `shutdown` a
            // reused descriptor, and `waitClosed` returns only once the peer sees the close.
            self.mutex.lock();
            sys.close(fd);
            self.conn_fd = -1;
            self.mutex.unlock();
        }
    }

    /// Serves one connection until it drops. Returns when the connection is to be closed.
    fn serveConn(self: *RebuiltEngine, fd: sys.Fd) void {
        var count: u64 = 0;
        switch (socket.readFrame(fd, self.buf, &count)) {
            .message => |msg| switch (msg.header.kind) {
                .hello => {},
                .welcome, .register, .registered, .request, .read, .reply, .state, .follow, .events, .resync, .error_msg => return,
            },
            .closed, .bad, .refuse => return,
        }
        self.mutex.lock();
        const h = self.history;
        self.counts.connections[h] += 1;
        self.mutex.unlock();
        const w: api.Welcome = .{ .version = api.version, .history = historyId(h), .last_event = @fromBackingInt(0), .nonce = @splat(0) };
        socket.sendMessage(fd, self.buf, .welcome, 0, 0, &socket.no_nonce, &w) catch return;
        while (true) {
            const msg = switch (socket.readFrame(fd, self.buf, &count)) {
                .message => |m| m,
                .closed, .bad, .refuse => return,
            };
            const go_on = switch (msg.header.kind) {
                .register => self.onRegister(fd),
                .request => self.onRequest(fd, &msg),
                .read => self.onRead(fd, &msg),
                .hello, .welcome, .registered, .reply, .state, .follow, .events, .resync, .error_msg => false,
            };
            if (!go_on) return;
        }
    }

    fn onRegister(self: *RebuiltEngine, fd: sys.Fd) bool {
        self.mutex.lock();
        if (self.refuse_registers > 0) {
            self.refuse_registers -= 1;
            self.counts.registers_refused += 1;
            self.mutex.unlock();
            return false;
        }
        if (self.sessions_len == sessions_max) {
            self.mutex.unlock();
            return false;
        }
        const id = self.next_session;
        self.next_session += 1;
        self.sessions[self.sessions_len] = .{ .id = id, .last = 0, .reply = .{ .refused = .invalid_input } };
        self.sessions_len += 1;
        self.counts.registered[self.history] += 1;
        self.mutex.unlock();
        const r: api.Registered = .{ .session = @fromBackingInt(id) };
        socket.sendMessage(fd, self.buf, .registered, 0, 0, &socket.no_nonce, &r) catch return false;
        return true;
    }

    /// Takes the armed fault. Returns false when the connection drops before the frame is
    /// answered. Called with the mutex held.
    fn faultBefore(self: *RebuiltEngine, fault: Fault) bool {
        switch (fault) {
            .drop_before => return false,
            .rebuild_before => {
                self.rebuildLocked();
                return false;
            },
            .evict => self.sessions_len = 0,
            .none, .drop_after, .rebuild_after, .malformed_reply => {},
        }
        return true;
    }

    fn faultAfter(self: *RebuiltEngine, fault: Fault) bool {
        switch (fault) {
            .drop_after => return false,
            .rebuild_after => {
                self.rebuildLocked();
                return false;
            },
            .none, .drop_before, .rebuild_before, .evict, .malformed_reply => {},
        }
        return true;
    }

    fn onRequest(self: *RebuiltEngine, fd: sys.Fd, msg: *const socket.Message) bool {
        socket.decodeBody(.request, msg, self.request) catch return false;
        const session = msg.header.session;
        const number = msg.header.number;
        self.mutex.lock();
        const fault = self.takeFaultLocked();
        switch (fault) {
            .malformed_reply => {
                const h = self.history;
                self.mutex.unlock();
                return self.sendMalformed(fd, historyId(h + 1));
            },
            .none, .drop_before, .drop_after, .rebuild_before, .rebuild_after, .evict => {},
        }
        if (!self.faultBefore(fault)) {
            self.mutex.unlock();
            return false;
        }
        const reply = self.carryOutLocked(self.request.history, session, number);
        const go_on = self.faultAfter(fault);
        self.mutex.unlock();
        if (!go_on) return false;
        self.reply.* = .{ .call = reply };
        socket.sendMessage(fd, self.buf, .reply, session, number, &socket.no_nonce, self.reply) catch return false;
        return true;
    }

    /// As the engine's core: a session of another history, or one it does not hold, is evicted;
    /// the last number again gets its first reply; the next one is carried out.
    fn carryOutLocked(self: *RebuiltEngine, history: api.HistoryId, session: u64, number: u64) api.Reply {
        if (history != historyId(self.history)) return .{ .refused = .session_evicted };
        const s = for (self.sessions[0..self.sessions_len]) |*s| {
            if (s.id == session) break s;
        } else return .{ .refused = .session_evicted };
        if (number == s.last) return s.reply;
        if (number != s.last + 1) return .{ .refused = .invalid_input };
        self.counts.carried_out[self.history] += 1;
        s.last = number;
        s.reply = .{ .accepted = .{ .op = @fromBackingInt(self.next_op) } };
        self.next_op += 1;
        return s.reply;
    }

    fn onRead(self: *RebuiltEngine, fd: sys.Fd, msg: *const socket.Message) bool {
        socket.decodeBody(.read, msg, self.read) catch return false;
        self.mutex.lock();
        const fault = self.takeFaultLocked();
        if (!self.faultBefore(fault) or !self.faultAfter(fault)) {
            self.mutex.unlock();
            return false;
        }
        const h = self.history;
        // As the engine: a read of another history is refused.
        const mine = self.read.history == historyId(h);
        if (mine) self.counts.answered[h] += 1;
        self.mutex.unlock();
        if (!mine) return self.sendRead(fd, .{ .refused = .session_evicted });
        return switch (self.read.call) {
            .engine => |e| switch (e) {
                .status => self.sendRead(fd, .{ .engine_status = .{
                    .version = api.version,
                    .history = historyId(h),
                    .event_seq = @fromBackingInt(0),
                    .recorder_acked_seq = @fromBackingInt(0),
                    .recorder_state = .running,
                    .computers_count = 0,
                } }),
                .snapshot => self.sendWhole(fd, historyId(h)),
            },
            .computers, .network, .secrets, .checkpoints, .links, .ports, .record, .receipts => self.sendRead(fd, .{ .refused = .not_supported_in_mvp }),
        };
    }

    /// A header the protocol refuses, its reserved bytes not zero, whose body is a whole frame:
    /// the answer to a status read, of history `h`. Read as a frame of its own, it answers the
    /// next read with a history the engine is not in.
    fn sendMalformed(self: *RebuiltEngine, fd: sys.Fd, h: api.HistoryId) bool {
        self.reply.* = .{ .read = .{ .engine_status = .{
            .version = api.version,
            .history = h,
            .event_seq = @fromBackingInt(0),
            .recorder_acked_seq = @fromBackingInt(0),
            .recorder_state = .running,
            .computers_count = 0,
        } } };
        const inner = socket.encodeMessage(self.buf, .reply, 0, 0, &socket.no_nonce, self.reply);
        const frame = self.encoded[0 .. api.header_size + inner.len];
        @memcpy(frame[api.header_size..], inner);
        api.encodeHeader(.{
            .version = api.version,
            .kind = .reply,
            .body_size = @intCast(inner.len),
            .body_crc = api.crc32c(inner),
            .session = 0,
            .number = 0,
        }, frame[0..api.header_size]);
        frame[api.header_size - 1] = 1;
        socket.sendAll(fd, frame) catch return false;
        return true;
    }

    fn sendRead(self: *RebuiltEngine, fd: sys.Fd, r: api.ReadReply) bool {
        self.reply.* = .{ .read = r };
        socket.sendMessage(fd, self.buf, .reply, 0, 0, &socket.no_nonce, self.reply) catch return false;
        return true;
    }

    /// The whole state, of history `h`, in `state` messages.
    fn sendWhole(self: *RebuiltEngine, fd: sys.Fd, h: api.HistoryId) bool {
        self.whole.history = h;
        const bytes = api.encodeToBuffer(Projection, self.whole, self.encoded) catch return false;
        const size = @FieldType(api.StateChunk, "bytes").capacity;
        const n = @max(1, (bytes.len + size - 1) / size);
        for (0..n) |i| {
            self.chunk.* = .{
                .history = h,
                .event_seq = self.whole.seq,
                .index = @intCast(i),
                .count = @intCast(n),
                .bytes = @FieldType(api.StateChunk, "bytes").init(bytes[i * size .. @min(bytes.len, (i + 1) * size)]) catch return false,
            };
            socket.sendMessage(fd, self.buf, .state, 0, 0, &socket.no_nonce, self.chunk) catch return false;
        }
        return true;
    }
};

const start_one: api.MutationCall = .{ .computers = .{ .start = .{ .computer = @fromBackingInt(1) } } };

fn expectAccepted(got: Error!api.Reply) !void {
    const reply = try got;
    switch (reply) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("refused: {s}\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        },
    }
}

/// The history an engine's status names, freed, read by a `Client` or a `ReadClient`.
fn statusHistory(c: anytype) Error!api.HistoryId {
    const r = try c.readReply(&.{ .engine = .status });
    defer testing.allocator.destroy(r);
    return switch (api.tagOf(api.ReadReply, r)) {
        .engine_status => api.caseOf(api.ReadReply, "engine_status", r).history,
        .refused, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .secrets_list => error.ProtocolViolation,
        .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_head => error.ProtocolViolation,
        .record_verify, .receipts_list, .receipts_get, .receipts_export => error.ProtocolViolation,
    };
}

/// The history the whole state names, freed, read by a `Client` or a `ReadClient`.
fn snapshotHistory(c: anytype) Error!api.HistoryId {
    return switch (try c.snapshot()) {
        .ok => |whole| {
            defer testing.allocator.destroy(whole);
            return whole.history;
        },
        .refused => error.ProtocolViolation,
    };
}

/// Every call and read of a latched client fails at once, and none reaches the engine.
fn expectLatched(fake: *RebuiltEngine, c: *Client, opened: u64) !void {
    try testing.expect(c.reads.history_changed);
    try testing.expectEqual(RebuiltEngine.historyId(opened), c.history());
    const before = fake.countsNow();
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectError(error.HistoryChanged, statusHistory(c));
    try testing.expectError(error.HistoryChanged, snapshotHistory(c));
    try testing.expectError(error.HistoryChanged, c.read(&.{ .computers = .list }));
    const after = fake.countsNow();
    try testing.expectEqual(before.connectionsTotal(), after.connectionsTotal());
    try testing.expectEqualDeep(before, after);
}

/// Nothing was registered, carried out or read in any history but `opened` since `since`.
fn expectOnlyIn(fake: *RebuiltEngine, opened: u64, since: *const RebuiltEngine.Counts) !void {
    const counts = fake.countsNow();
    for (0..RebuiltEngine.histories_max) |h| {
        if (h == opened) continue;
        const registered = counts.registered[h] - since.registered[h];
        const carried_out = counts.carried_out[h] - since.carried_out[h];
        const answered = counts.answered[h] - since.answered[h];
        if (registered + carried_out + answered != 0) {
            std.debug.print("history {d}, opened on {d}: {d} registered, {d} carried out, {d} read\n", .{ h, opened, registered, carried_out, answered });
            return error.TestUnexpectedResult;
        }
    }
}

test "a call sent before the engine was rebuilt has an unknown outcome, and nothing of the client reaches the new history" {
    for ([_]RebuiltEngine.Fault{ .rebuild_before, .rebuild_after }) |fault| {
        var fake: RebuiltEngine = .{};
        try fake.start();
        defer fake.stop();
        const c = try fake.open(3);
        defer c.close();
        try expectAccepted(c.call(&start_one));
        fake.arm(fault);
        try testing.expectError(error.OutcomeUnknown, c.call(&start_one));
        // Carried out in history 1 before the rebuild, or not at all; never in history 2, where
        // computer 1 and session 1 name other rows.
        try testing.expectEqual(@as(u32, if (fault == .rebuild_after) 2 else 1), fake.countsNow().carried_out[1]);
        try expectLatched(&fake, c, 1);
        try expectOnlyIn(&fake, 1, &.{});
    }
}

test "a call on an idle connection to an engine rebuilt since is never written, and fails with HistoryChanged" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    // The connection is open on the client's side, closed on the engine's: the write fails,
    // so the call never reached the engine.
    fake.rebuildNow();
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectEqual(@as(u32, 1), fake.countsNow().carried_out[1]);
    try expectLatched(&fake, c, 1);
    try expectOnlyIn(&fake, 1, &.{});
}

test "a call not yet sent when the engine was rebuilt fails with HistoryChanged" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    // No retry: a read that finds the connection dropped leaves it closed.
    const c = try fake.open(0);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.drop_before);
    try testing.expectError(error.EngineUnreachable, statusHistory(c));
    try testing.expect(!c.reads.history_changed);
    fake.rebuildNow();
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectEqual(@as(u32, 1), fake.countsNow().carried_out[1]);
    try expectLatched(&fake, c, 1);
    try expectOnlyIn(&fake, 1, &.{});
}

test "a new session after an unknown outcome is never opened in a rebuilt engine" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(0);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.drop_after);
    try testing.expectError(error.OutcomeUnknown, c.call(&start_one));
    try testing.expect(c.unresolved and !c.reads.history_changed);
    fake.rebuildNow();
    // The next call needs a session of its own: the engine it finds is of another history.
    try testing.expectError(error.HistoryChanged, c.call(&start_one));
    try testing.expectEqual(@as(u32, 1), fake.countsNow().registered[1]);
    try expectLatched(&fake, c, 1);
    try expectOnlyIn(&fake, 1, &.{});
}

test "a read, a reply and a whole state are never answered from a rebuilt engine" {
    const Read = enum { read, reply, snapshot };
    for ([_]Read{ .read, .reply, .snapshot }) |which| {
        var fake: RebuiltEngine = .{};
        try fake.start();
        defer fake.stop();
        const c = try fake.open(3);
        defer c.close();
        try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(c));
        try testing.expectEqual(RebuiltEngine.historyId(1), try snapshotHistory(c));
        fake.rebuildNow();
        switch (which) {
            .read => try testing.expectError(error.HistoryChanged, c.read(&.{ .engine = .status })),
            .reply => try testing.expectError(error.HistoryChanged, statusHistory(c)),
            .snapshot => try testing.expectError(error.HistoryChanged, snapshotHistory(c)),
        }
        try testing.expectEqual(RebuiltEngine.historyId(1), c.history());
        try expectLatched(&fake, c, 1);
        try expectOnlyIn(&fake, 1, &.{});
        // A client opened again works in the new history.
        const again = try fake.open(3);
        defer again.close();
        try testing.expectEqual(RebuiltEngine.historyId(2), try statusHistory(again));
        try expectAccepted(again.call(&start_one));
    }
}

/// One random history of calls, reads, drops, evictions and rebuilds against `fake`, the client
/// checked after every step against what the model says (`NoCrossHistoryMutation`,
/// `NoCrossHistoryReadCommit` of the trial `client-history-pinning`):
///
/// - nothing is registered, carried out or read in a history but the one the client opened on;
/// - a read answers only of that history, and `history()` names it;
/// - a latched client fails every call and read at once and reaches the engine no more;
/// - in an engine still of that history, every call and read succeeds, through drops and
///   evictions, but a call sent again after a drop into a session evicted since, whose outcome
///   is unknown and whose number goes to no other call; an accepted call was carried out once,
///   a failed one at most once.
/// How often each way a step can end was seen, so a run shows it reached them.
const Seen = struct { outcome_unknown: u32 = 0, history_changed: u32 = 0, resent_evicted: u32 = 0, latched: u32 = 0, reopened: u32 = 0 };

fn randomPinning(seed: u64, steps: usize, seen: *Seen) !void {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    var prng: std.Random.DefaultPrng = .init(seed);
    const rnd = prng.random();
    var c = try fake.open(3);
    defer c.close();
    var opened = fake.currentHistory();
    var since = fake.countsNow();
    const faults = [_]RebuiltEngine.Fault{ .drop_before, .drop_after, .rebuild_before, .rebuild_after, .evict };
    for (0..steps) |step| {
        errdefer std.debug.print("seed {d}, step {d}, opened on {d}, engine in {d}\n", .{ seed, step, opened, fake.currentHistory() });
        const latched = c.reads.history_changed;
        // A latched client is closed and opened again, as the app does, now and then.
        if (latched and rnd.uintLessThan(u8, 3) == 0) {
            c.close();
            c = try fake.open(3);
            opened = fake.currentHistory();
            since = fake.countsNow();
            seen.reopened += 1;
            continue;
        }
        const before = fake.countsNow();
        const Op = enum { call, status, snapshot, drop, evict, rebuild };
        const op = rnd.enumValue(Op);
        var fault: RebuiltEngine.Fault = .none;
        if (rnd.uintLessThan(u8, 3) == 0) fault = faults[rnd.uintLessThan(usize, faults.len)];
        if (RebuiltEngine.rebuilds(fault) and !fake.canRebuild()) fault = .none;
        var called = false;
        var result: Error!void = {};
        switch (op) {
            .call => {
                fake.arm(fault);
                called = true;
                result = acceptedOf(c.call(&start_one));
            },
            .status => {
                fake.arm(fault);
                if (statusHistory(c)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .snapshot => {
                fake.arm(fault);
                if (snapshotHistory(c)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .drop => fake.dropNow(),
            .evict => fake.evictNow(),
            .rebuild => if (fake.canRebuild()) fake.rebuildNow(),
        }
        fake.arm(.none);
        errdefer std.debug.print("{t} with fault {t}: {any}\n", .{ op, fault, result });
        const after = fake.countsNow();
        try testing.expectEqual(RebuiltEngine.historyId(opened), c.history());
        try expectOnlyIn(&fake, opened, &since);
        switch (op) {
            .drop, .evict, .rebuild => continue,
            .call, .status, .snapshot => {},
        }
        if (latched) {
            seen.latched += 1;
            try testing.expectError(error.HistoryChanged, result);
            try testing.expectEqualDeep(before, after);
            continue;
        }
        const carried = after.carried_out[opened] - before.carried_out[opened];
        const same_history = fake.currentHistory() == opened;
        if (result) |_| {
            try testing.expectEqual(@as(u32, if (called) 1 else 0), carried);
        } else |err| switch (err) {
            // Only a rebuild ends a call or a read of a client that retries, and latches it.
            error.HistoryChanged => {
                seen.history_changed += 1;
                try testing.expect(!same_history and c.reads.history_changed);
                try testing.expectEqual(@as(u32, 0), carried);
            },
            error.OutcomeUnknown => {
                try testing.expect(called and carried <= 1);
                if (same_history) {
                    // Sent again after a drop, the call found its session evicted: the first
                    // send may have been carried out before the eviction.
                    seen.resent_evicted += 1;
                    try testing.expect(c.unresolved and !c.reads.history_changed);
                } else {
                    seen.outcome_unknown += 1;
                    try testing.expect(c.reads.history_changed);
                }
            },
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => return err,
        }
    }
}

/// A call of the random test that the engine accepted. It never refuses one: a call sent again
/// into a session evicted since ends with `OutcomeUnknown`, never with the eviction.
fn acceptedOf(got: Error!api.Reply) Error!void {
    switch (try got) {
        .accepted => {},
        .refused => |code| {
            std.debug.print("refused: {t}\n", .{code});
            return error.ProtocolViolation;
        },
    }
}

test "a client never carries out a call or reads in a history it was not opened on, random drops, evictions and rebuilds" {
    var seed_bytes: [8]u8 = undefined;
    try sys.randomBytes(&seed_bytes);
    const random_seed = std.mem.readInt(u64, &seed_bytes, .little);
    var seen: Seen = .{};
    for ([_]u64{ 1, 2, 3, 4, 5, 6, 7, random_seed }) |seed| try randomPinning(seed, 300, &seen);
    // Every way a step ends was reached.
    inline for (@typeInfo(Seen).@"struct".field_names) |name| {
        if (@field(seen, name) == 0) {
            std.debug.print("never seen: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

/// Every read of a latched read client fails at once, and none reaches the engine.
fn expectReadLatched(fake: *RebuiltEngine, r: *ReadClient, opened: u64) !void {
    try testing.expect(r.history_changed);
    try testing.expectEqual(RebuiltEngine.historyId(opened), r.history());
    const before = fake.countsNow();
    try testing.expectError(error.HistoryChanged, statusHistory(r));
    try testing.expectError(error.HistoryChanged, snapshotHistory(r));
    try testing.expectError(error.HistoryChanged, r.read(&.{ .computers = .list }));
    try testing.expectEqualDeep(before, fake.countsNow());
}

/// No session was registered, in any history, since `since`.
fn expectNoSession(fake: *RebuiltEngine, since: *const RebuiltEngine.Counts) !void {
    const counts = fake.countsNow();
    for (0..RebuiltEngine.histories_max) |h| {
        const registered = counts.registered[h] - since.registered[h];
        if (registered != 0) {
            std.debug.print("history {d}: {d} sessions registered by reads\n", .{ h, registered });
            return error.TestUnexpectedResult;
        }
    }
}

test "a read client opens no session, and is pinned to the history it opened on" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const r = try fake.openReader(3);
    defer r.close();
    try testing.expectEqual(RebuiltEngine.historyId(1), r.history());
    try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(r));
    try testing.expectEqual(RebuiltEngine.historyId(1), try snapshotHistory(r));
    // A drop is read through, in the same history.
    fake.dropNow();
    try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(r));
    try testing.expectEqual(@as(u32, 3), fake.countsNow().answered[1]);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().connections[1]);
    fake.rebuildNow();
    try testing.expectError(error.HistoryChanged, statusHistory(r));
    try expectReadLatched(&fake, r, 1);
    try expectOnlyIn(&fake, 1, &.{});
    // A read client opened again reads in the new history.
    const again = try fake.openReader(3);
    defer again.close();
    try testing.expectEqual(RebuiltEngine.historyId(2), try statusHistory(again));
    try expectNoSession(&fake, &.{});
}

/// How often each way a read of the random test can end was seen.
const ReadSeen = struct { through_drop: u32 = 0, history_changed: u32 = 0, latched: u32 = 0, reopened: u32 = 0 };

/// One random history of reads, drops, evictions and rebuilds against `fake`, a read client
/// checked after every step: nothing is registered in any history, nothing is read in a history
/// but the one it opened on, a read in that history succeeds through drops and evictions, and a
/// latched client reads no more.
fn randomReads(seed: u64, steps: usize, seen: *ReadSeen) !void {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    var prng: std.Random.DefaultPrng = .init(seed);
    const rnd = prng.random();
    var r = try fake.openReader(3);
    defer r.close();
    var opened = fake.currentHistory();
    var since = fake.countsNow();
    const faults = [_]RebuiltEngine.Fault{ .drop_before, .drop_after, .rebuild_before, .rebuild_after, .evict };
    for (0..steps) |step| {
        errdefer std.debug.print("seed {d}, step {d}, opened on {d}, engine in {d}\n", .{ seed, step, opened, fake.currentHistory() });
        const latched = r.history_changed;
        if (latched and rnd.uintLessThan(u8, 3) == 0) {
            r.close();
            r = try fake.openReader(3);
            opened = fake.currentHistory();
            since = fake.countsNow();
            seen.reopened += 1;
            continue;
        }
        const before = fake.countsNow();
        const Op = enum { status, snapshot, drop, evict, rebuild };
        const op = rnd.enumValue(Op);
        var fault: RebuiltEngine.Fault = .none;
        if (rnd.uintLessThan(u8, 3) == 0) fault = faults[rnd.uintLessThan(usize, faults.len)];
        if (RebuiltEngine.rebuilds(fault) and !fake.canRebuild()) fault = .none;
        var result: Error!void = {};
        switch (op) {
            .status => {
                fake.arm(fault);
                if (statusHistory(r)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .snapshot => {
                fake.arm(fault);
                if (snapshotHistory(r)) |h| {
                    try testing.expectEqual(RebuiltEngine.historyId(opened), h);
                } else |err| result = err;
            },
            .drop => fake.dropNow(),
            .evict => fake.evictNow(),
            .rebuild => if (fake.canRebuild()) fake.rebuildNow(),
        }
        fake.arm(.none);
        errdefer std.debug.print("{t} with fault {t}: {any}\n", .{ op, fault, result });
        try testing.expectEqual(RebuiltEngine.historyId(opened), r.history());
        try expectOnlyIn(&fake, opened, &since);
        try expectNoSession(&fake, &.{});
        switch (op) {
            .drop, .evict, .rebuild => continue,
            .status, .snapshot => {},
        }
        if (latched) {
            seen.latched += 1;
            try testing.expectError(error.HistoryChanged, result);
            try testing.expectEqualDeep(before, fake.countsNow());
            continue;
        }
        if (result) |_| {
            switch (fault) {
                .drop_before, .drop_after => seen.through_drop += 1,
                .none, .rebuild_before, .rebuild_after, .evict, .malformed_reply => {},
            }
        } else |err| switch (err) {
            // Only a rebuild ends a read of a client that retries, and latches it.
            error.HistoryChanged => {
                seen.history_changed += 1;
                try testing.expect(fake.currentHistory() != opened and r.history_changed);
            },
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => return err,
        }
    }
}

test "a read client reads through drops, and never in a rebuilt engine, random drops and rebuilds" {
    var seed_bytes: [8]u8 = undefined;
    try sys.randomBytes(&seed_bytes);
    const random_seed = std.mem.readInt(u64, &seed_bytes, .little);
    var seen: ReadSeen = .{};
    for ([_]u64{ 1, 2, 3, 4, random_seed }) |seed| try randomReads(seed, 300, &seen);
    inline for (@typeInfo(ReadSeen).@"struct".field_names) |name| {
        if (@field(seen, name) == 0) {
            std.debug.print("never seen: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "a close ends a call that waits to connect again to an engine that is gone, at once" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    var stopped = false;
    defer if (!stopped) fake.stop();
    // Each try to connect again is followed by a long wait: a close must not sit it out.
    const c = try Client.open(testing.allocator, fake.data(), .{ .retries = 50, .retry_delay_ms = 10_000, .io_timeout_ms = 5000 });
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.stop();
    stopped = true;
    const Waiting = struct {
        fn run(cl: *Client, got: *?Error) void {
            _ = statusHistory(cl) catch |err| {
                got.* = err;
                return;
            };
        }
    };
    var got: ?Error = null;
    const t = try std.Thread.spawn(.{}, Waiting.run, .{ c, &got });
    // The read found the engine gone and waits to try again.
    sys.sleepMs(200);
    const t0 = try sys.tryAwakeNs();
    c.cancel();
    t.join();
    const ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expectEqual(@as(?Error, error.EngineUnreachable), got);
    if (ms >= 1000) {
        std.debug.print("a cancel took {d} ms to end the call\n", .{ms});
        return error.TestUnexpectedResult;
    }
}

test "a send that fails on a frame it cannot read closes the connection, and the next call or read opens a new one" {
    const Next = enum { call, read };
    for ([_]Next{ .call, .read }) |next| {
        var fake: RebuiltEngine = .{};
        try fake.start();
        defer fake.stop();
        const c = try fake.open(3);
        defer c.close();
        try expectAccepted(c.call(&start_one));
        // The header is refused, and the frame sent as its body is left unread.
        fake.arm(.malformed_reply);
        try testing.expectError(error.ProtocolViolation, c.call(&start_one));
        const closed = c.reads.conn.fd < 0;
        const before = fake.countsNow();
        switch (next) {
            .call => try expectAccepted(c.call(&start_one)),
            .read => try testing.expectEqual(RebuiltEngine.historyId(1), try statusHistory(c)),
        }
        try testing.expect(closed);
        try testing.expectEqual(before.connections[1] + 1, fake.countsNow().connections[1]);
        const carried: u32 = switch (next) {
            .call => 2,
            .read => 1,
        };
        try testing.expectEqual(carried, fake.countsNow().carried_out[1]);
    }
}

test "a call whose new session is evicted too is refused, and its number and session are not used again" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.armEach(&.{ .evict, .evict });
    const reply = try c.call(&start_one);
    try testing.expect(Client.refusedWith(&reply, .session_evicted));
    // Sent once in each session, carried out in neither.
    try testing.expectEqual(@as(u32, 1), c.last_sends);
    try testing.expect(c.unresolved);
    try testing.expectEqual(@as(u64, 1), c.next_number);
    try testing.expectEqual(@as(u32, 1), fake.countsNow().carried_out[1]);
    try expectAccepted(c.call(&start_one));
    try testing.expectEqual(@as(u32, 3), fake.countsNow().registered[1]);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().carried_out[1]);
}

test "a call sent again after a drop in the session that replaced an evicted one has an unknown outcome" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    // Evicted, sent in a new session and carried out, dropped before its reply, and sent again
    // into a session evicted since.
    fake.armEach(&.{ .evict, .drop_after, .evict });
    try testing.expectError(error.OutcomeUnknown, c.call(&start_one));
    try testing.expectEqual(@as(u32, 2), c.last_sends);
    try testing.expect(c.unresolved);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().carried_out[1]);
    try expectAccepted(c.call(&start_one));
    try testing.expectEqual(@as(u32, 3), fake.countsNow().carried_out[1]);
}

test "a call whose session was evicted and whose new session failed to open leaves the next call a session of its own" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(0);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.evict);
    fake.refuseRegisters(1);
    try testing.expectError(error.EngineUnreachable, c.call(&start_one));
    try testing.expect(c.unresolved);
    try expectAccepted(c.call(&start_one));
    try testing.expectEqual(@as(u32, 2), fake.countsNow().registered[1]);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().carried_out[1]);
}

test "a new session on an engine that drops every register stops after its retries, waiting between them" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const retries = 3;
    const delay_ms = 20;
    const c = try Client.open(testing.allocator, fake.data(), .{ .retries = retries, .retry_delay_ms = delay_ms, .io_timeout_ms = 5000 });
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.evict);
    fake.refuseRegisters(1000);
    const t0 = try sys.tryAwakeNs();
    try testing.expectError(error.EngineUnreachable, c.call(&start_one));
    const ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expectEqual(@as(u32, retries + 1), fake.countsNow().registers_refused);
    try testing.expect(c.unresolved);
    // The connection left open is tried again at once; each new one after it is waited for.
    if (ms < (retries - 1) * delay_ms) {
        std.debug.print("{d} registers sent again in {d} ms\n", .{ retries, ms });
        return error.TestUnexpectedResult;
    }
}

test "a close ends a new session that waits to register again, at once" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try Client.open(testing.allocator, fake.data(), .{ .retries = 50, .retry_delay_ms = 10_000, .io_timeout_ms = 5000 });
    defer c.close();
    try expectAccepted(c.call(&start_one));
    fake.arm(.evict);
    fake.refuseRegisters(1000);
    const Calling = struct {
        fn run(cl: *Client, got: *?Error) void {
            _ = cl.call(&start_one) catch |err| {
                got.* = err;
                return;
            };
        }
    };
    var got: ?Error = null;
    const t = try std.Thread.spawn(.{}, Calling.run, .{ c, &got });
    // The register on the open connection and the one on a new connection are dropped; the
    // next waits.
    var waited: u32 = 0;
    while (fake.countsNow().registers_refused < 2 and waited < 5000) : (waited += 1) sys.sleepMs(1);
    sys.sleepMs(50);
    const t0 = try sys.tryAwakeNs();
    c.cancel();
    t.join();
    const ms = (try sys.tryAwakeNs() - t0) / std.time.ns_per_ms;
    try testing.expectEqual(@as(?Error, error.EngineUnreachable), got);
    try testing.expectEqual(@as(u32, 2), fake.countsNow().registers_refused);
    if (ms >= 1000) {
        std.debug.print("a cancel took {d} ms to end the new session\n", .{ms});
        return error.TestUnexpectedResult;
    }
}

test "a cancelled client never connects again" {
    var fake: RebuiltEngine = .{};
    try fake.start();
    defer fake.stop();
    const c = try fake.open(3);
    defer c.close();
    try expectAccepted(c.call(&start_one));
    c.cancel();
    const before = fake.countsNow().accepted;
    try testing.expectError(error.EngineUnreachable, statusHistory(c));
    // Long enough for the engine to accept a connection the client made.
    sys.sleepMs(100);
    try testing.expectEqual(before, fake.countsNow().accepted);
}
