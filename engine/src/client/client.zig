//! The client of the engine (`engine-client`), in Zig: the app links it through its C interface
//! and the `silo` command uses it as it is. It speaks protocol v1 on the engine's socket.
//!
//! A mutating call carries its session and the next number. When the connection drops before the
//! reply, the client connects again and sends the same call with the same number: the engine,
//! which keeps sessions in its saved state, answers with the first reply and does nothing twice
//! (`call-ids`), even across a restart. A follower holds the state the engine had at one event
//! number and applies the events after it, a whole input at a time, so it never holds a state the
//! engine never had (`numbered-events`): it is the core's own follower, the one the simulator
//! holds to that, fed from the socket. The root of the `client` module.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const socket = io.socket;

pub const Projection = core.projection.Projection;

/// Reads a message's body, as `kind` expects. A body that does not read is one protocol v1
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
    /// The engine sent something protocol v1 does not allow.
    ProtocolViolation,
    /// The call was sent and the connection dropped every time before its reply came: it may or
    /// may not have been carried out. Sending it again with the same number is safe.
    OutcomeUnknown,
    OutOfMemory,
    SocketPathTooLong,
    /// The socket's other end is not the user this client runs as: it is not this user's engine,
    /// and nothing is sent to it.
    Unauthenticated,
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
    /// How many times a call is sent again after the connection drops.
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
    /// Guards `fd` against `cancel` from another thread, and `cancelled`.
    fd_mutex: sys.Mutex = .{},
    cancelled: bool = false,

    fn close(c: *Conn) void {
        c.fd_mutex.lock();
        defer c.fd_mutex.unlock();
        if (c.fd >= 0) sys.close(c.fd);
        c.fd = -1;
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
        socket.sendMessage(c.fd, c.buf, .hello, 0, 0, &hello) catch |err| switch (err) {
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

pub const Client = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    path_buf: sys.PathBuf,
    path_len: usize,
    conn: Conn,
    session: api.SessionId,
    /// The history the session belongs to.
    session_history: api.HistoryId,
    next_number: u64,
    /// Whether the last call's outcome is unknown: its number is not used again.
    unresolved: bool = false,
    /// How many times the last call was sent.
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
        self.gpa = gpa;
        self.opts = opts;
        self.path_len = (try dataSocketPath(&self.path_buf, data)).len;
        self.conn = .{ .buf = try gpa.create(socket.FrameBuf) };
        errdefer gpa.destroy(self.conn.buf);
        self.scratch = try gpa.create([api.body_size_max]u8);
        errdefer gpa.destroy(self.scratch);
        self.check = try gpa.create(Check);
        errdefer gpa.destroy(self.check);
        self.reply = try gpa.create(api.ReplyBody);
        errdefer gpa.destroy(self.reply);
        self.next_number = 1;
        self.unresolved = false;
        self.last_sends = 0;
        try self.conn.open(self.path(), opts);
        errdefer self.conn.close();
        try self.register();
        return self;
    }

    pub fn close(self: *Client) void {
        self.conn.close();
        std.crypto.secureZero(u8, self.scratch);
        std.crypto.secureZero(u8, self.conn.buf);
        std.crypto.secureZero(u8, std.mem.asBytes(self.check));
        std.crypto.secureZero(u8, std.mem.asBytes(self.reply));
        self.gpa.destroy(self.reply);
        self.gpa.destroy(self.check);
        self.gpa.destroy(self.scratch);
        self.gpa.destroy(self.conn.buf);
        self.gpa.destroy(self);
    }

    /// Wakes a call waiting on the engine in another thread, and keeps the client from
    /// connecting again: for closing it while a call runs.
    pub fn cancel(self: *Client) void {
        self.conn.cancel();
    }

    pub fn path(self: *const Client) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn history(self: *const Client) api.HistoryId {
        return self.conn.history;
    }

    /// Opens a session on the connection.
    fn register(self: *Client) Error!void {
        socket.sendRaw(self.conn.fd, self.conn.buf, .register, 0, 0, 0) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
        var count: u64 = 0;
        switch (socket.readFrame(self.conn.fd, self.conn.buf, &count)) {
            .message => |msg| {
                var r: api.Registered = undefined;
                try decode(.registered, &msg, &r);
                self.session = r.session;
                self.session_history = self.conn.history;
                self.next_number = 1;
            },
            .closed, .bad => return error.EngineUnreachable,
            .refuse => return error.ProtocolViolation,
        }
    }

    const ReconnectError = Error || error{HistoryChanged};

    /// Opens the connection again after it dropped, keeping the session. An engine rebuilt
    /// since, with a history of its own, has no such session: the client opens a new one and
    /// says so with `HistoryChanged`.
    fn reconnect(self: *Client) ReconnectError!void {
        const before = self.conn.history;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            if (self.conn.open(self.path(), self.opts)) |_| break else |err| switch (err) {
                error.EngineUnreachable => if (attempt >= self.opts.retries) return error.EngineUnreachable,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => return err,
            }
            sys.sleepMs(self.opts.retry_delay_ms);
        }
        if (self.conn.history != before) {
            try self.register();
            return error.HistoryChanged;
        }
    }

    /// Encodes `c` as the body of a request of this session: the call and the history the
    /// session belongs to. The engine refuses a session of another history, so a call sent
    /// again into a rebuilt engine is never carried out there.
    pub fn encodeRequest(self: *Client, c: *const api.MutationCall) Error![]u8 {
        return encodeRequestInto(self.scratch, self.session_history, c);
    }

    /// Carries out a mutating call. A call that validation refuses is refused here, before it is
    /// sent, so that it takes no number of the session.
    pub fn call(self: *Client, c: *const api.MutationCall) Error!api.Reply {
        if (secretInMeta(c)) return .{ .refused = .invalid_input };
        // A number whose outcome is unknown is never used for another call: the next call goes
        // in a session of its own.
        if (self.unresolved) try self.newSession();
        var body = try self.encodeRequest(c);
        defer std.crypto.secureZero(u8, self.scratch);
        if (refusedLocally(body, @backingInt(self.session), self.next_number, self.check)) |code| return .{ .refused = code };
        var reply = self.send(body, self.next_number) catch |err| {
            self.noteUnresolved(err);
            return err;
        };
        // A session the engine evicted before it read this call: the call was not carried out,
        // and is sent once in a new session. One that was sent before, and is sent again after
        // a drop, may have been carried out before the eviction: it is not sent again.
        if (self.last_sends == 1 and std.meta.eql(reply, api.Reply{ .refused = .session_evicted })) {
            try self.newSession();
            body = try self.encodeRequest(c);
            reply = self.send(body, self.next_number) catch |err| {
                self.noteUnresolved(err);
                return err;
            };
        }
        if (self.number_taken) self.next_number += 1;
        return reply;
    }

    /// Opens a new session, on a new connection if the last one dropped.
    fn newSession(self: *Client) Error!void {
        if (self.conn.fd < 0) self.reconnect() catch |err| switch (err) {
            // A new history gets a new session from `reconnect` itself.
            error.HistoryChanged => {
                self.unresolved = false;
                return;
            },
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => |e| return e,
        };
        try self.register();
        self.unresolved = false;
    }

    /// Sends the request `body` with `number`, and sends it again after every drop of the
    /// connection, until its reply comes.
    pub fn send(self: *Client, body: []const u8, number: u64) Error!api.Reply {
        var attempt: u32 = 0;
        // The frame in the connection's buffer holds the call, maybe a secret's value: it is
        // wiped however the sending ends.
        defer std.crypto.secureZero(u8, self.conn.buf);
        self.last_sends = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (self.conn.fd < 0) self.reconnect() catch |err| switch (err) {
                // The call belongs to the history it was sent in: it is never carried out in
                // another one, where its ids may name other rows.
                error.EngineUnreachable, error.HistoryChanged => return error.OutcomeUnknown,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => |e| return e,
            };
            @memcpy(self.conn.buf[api.header_size..][0..body.len], body);
            self.last_sends += 1;
            socket.sendRaw(self.conn.fd, self.conn.buf, .request, @backingInt(self.session), number, body.len) catch |err| switch (err) {
                error.SendFailed => {
                    self.conn.close();
                    continue;
                },
            };
            std.crypto.secureZero(u8, self.conn.buf[api.header_size..][0..body.len]);
            var count: u64 = 0;
            switch (socket.readFrame(self.conn.fd, self.conn.buf, &count)) {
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
                    self.conn.close();
                    continue;
                },
                .refuse => return error.ProtocolViolation,
            }
        }
        return error.OutcomeUnknown;
    }

    /// Carries out a read. A read is sent again after a drop, but for an export the engine
    /// writes to a file: whether it was written is then unknown, and the caller decides.
    pub fn read(self: *Client, c: *const api.ReadCall) Error!Answer {
        const writes_files = switch (c.*) {
            .receipts => |r| switch (r) {
                .@"export" => |e| e.dest_path != null,
                .list, .get => false,
            },
            .engine, .computers, .network, .secrets, .checkpoints, .links, .ports, .record => false,
        };
        var attempt: u32 = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (writes_files and attempt > 0) return error.OutcomeUnknown;
            if (self.conn.fd < 0) self.reconnect() catch |err| switch (err) {
                // A read asks about the engine as it is now, whatever its history.
                error.HistoryChanged => {},
                error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => |e| return e,
            };
            if (readOn(self.gpa, &self.conn, c)) |r| return r else |err| switch (err) {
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
                error.VersionUnsupported, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated => return err,
            }
        }
        return error.EngineUnreachable;
    }

    /// A read answered with one reply, which the caller destroys.
    pub fn readReply(self: *Client, c: *const api.ReadCall) Error!*api.ReadReply {
        return switch (try self.read(c)) {
            .reply => |r| r,
            .bytes => |b| {
                self.gpa.free(b);
                return error.ProtocolViolation;
            },
        };
    }

    /// The whole state the clients see, as of the engine's last flushed input.
    /// A call whose outcome is unknown leaves its number unresolved: the next call goes in a
    /// session of its own.
    fn noteUnresolved(self: *Client, err: Error) void {
        switch (err) {
            error.OutcomeUnknown => self.unresolved = true,
            // Any other failure leaves the number as it was.
            error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated => {},
        }
    }

    pub fn snapshot(self: *Client) Error!Result(*Projection) {
        return snapshotOn(self.gpa, try self.read(&.{ .engine = .snapshot }));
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
/// engine refuses it, before its name and hosts are written down.
fn secretInMeta(c: *const api.MutationCall) bool {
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
fn encodeRequestInto(buf: []u8, history: api.HistoryId, c: *const api.MutationCall) Error![]u8 {
    comptime {
        const fields = @typeInfo(api.Request).@"struct".field_names;
        if (fields.len != 2 or !std.mem.eql(u8, fields[0], "history") or !std.mem.eql(u8, fields[1], "call")) {
            @compileError("a request is its history, then its call");
        }
    }
    var w: api.BufferWriter = .{ .buf = buf };
    api.encode(&w, api.HistoryId, &history) catch |err| switch (err) {
        // A request fits in a frame: the protocol checks it when compiling.
        error.NoSpace => return error.ProtocolViolation,
    };
    api.encode(&w, api.MutationCall, c) catch |err| switch (err) {
        error.NoSpace => return error.ProtocolViolation,
    };
    return w.written();
}

/// What validating a call before it is sent works in: its sealed body, and the call decoded.
const Check = struct {
    sealed: [api.body_size_max]u8,
    request: api.Request,
};

/// The refusal the engine's validation gives the request `body`, found before sending it.
fn refusedLocally(body: []const u8, session: u64, number: u64, check: *Check) ?api.ErrorCode {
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

/// Sends a read on `conn` and puts its answer together.
fn readOn(gpa: std.mem.Allocator, conn: *Conn, c: *const api.ReadCall) Error!Answer {
    const req: api.Read = .{ .history = conn.history, .call = c.* };
    const body = api.encodeToBuffer(api.Read, &req, conn.buf[api.header_size..]) catch |err| switch (err) {
        // A read fits in a frame: the protocol checks it when compiling.
        error.NoSpace => return error.ProtocolViolation,
    };
    socket.sendRaw(conn.fd, conn.buf, .read, 0, 0, body.len) catch |err| switch (err) {
        error.SendFailed => return error.EngineUnreachable,
    };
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
        errdefer self.applied.deinit(gpa);
        try self.conn.open(self.path(), opts);
        errdefer self.conn.close();
        try self.resync();
        return self;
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
        const snap = switch (try snapshotOn(self.gpa, try readOn(self.gpa, &self.conn, &.{ .engine = .snapshot }))) {
            .ok => |p| p,
            .refused => return error.ProtocolViolation,
        };
        defer self.gpa.destroy(snap);
        self.following.resetTo(snap);
        const f: api.Follow = .{ .history = snap.history, .after = snap.seq };
        socket.sendMessage(self.conn.fd, self.conn.buf, .follow, 0, 0, &f) catch |err| switch (err) {
            error.SendFailed => return error.EngineUnreachable,
        };
    }

    /// The engine sent what this follower cannot follow. It keeps the last whole state it
    /// showed and drops the connection: its next `poll` starts again from the whole state.
    fn lost(self: *Follower) Error {
        self.conn.close();
        return error.ProtocolViolation;
    }

    /// Waits up to `timeout_ms` for events, and applies every whole input that came.
    pub fn poll(self: *Follower, timeout_ms: i32) Error!Update {
        self.applied.clearRetainingCapacity();
        if (self.conn.fd < 0) {
            try self.conn.open(self.path(), self.opts);
            try self.resync();
            return .resynced;
        }
        var wait = timeout_ms;
        while (self.applied.capacity - self.applied.items.len >= per_message_max) {
            // A wait on a connection that cannot be waited on finds it broken, as a read would:
            // the next `poll` starts again from the engine's whole state.
            const readable = socket.pollReadable(self.conn.fd, wait) catch |err| switch (err) {
                error.PollFailed => {
                    self.conn.close();
                    break;
                },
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

/// A socket that takes one connection and keeps the role its `hello` gives.
const HelloListener = struct {
    dir: sys.PathBuf = undefined,
    dir_len: usize = 0,
    listen_fd: sys.Fd = -1,
    role: ?api.ClientRole = null,

    fn start(self: *HelloListener) !std.Thread {
        var rnd: [4]u8 = undefined;
        try sys.randomBytes(&rnd);
        const dir = try sys.pathZ(&self.dir, "/tmp/silo-client-{x}", .{std.mem.readInt(u32, &rnd, .little)});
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

test "a data directory whose socket path is too long is refused by name" {
    var buf: sys.PathBuf = undefined;
    const long: [200]u8 = @splat('d');
    try testing.expectError(error.SocketPathTooLong, dataSocketPath(&buf, &long));
    try testing.expectEqualStrings("/data/run/engine.sock", try dataSocketPath(&buf, "/data/"));
}
