//! The client of the engine (`engine-client`), in Zig: the app links it through its C interface
//! and the `silo` command uses it as it is. It speaks protocol v1 on the engine's socket.
//!
//! A mutating call carries its session and the next number. When the connection drops before the
//! reply, the client connects again and sends the same call with the same number: the engine,
//! which keeps sessions in its saved state, answers with the first reply and does nothing twice
//! (`call-ids`), even across a restart. A follower holds the state the engine had at one event
//! number and applies the events after it, a whole input at a time, so it never holds a state the
//! engine never had (`numbered-events`). The root of the `client` module.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const socket = io.socket;

pub const Projection = core.projection.Projection;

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
};

/// One connection to the engine, after its handshake.
const Conn = struct {
    fd: sys.Fd = -1,
    buf: *socket.FrameBuf,
    history: api.HistoryId = @fromBackingInt(0),
    last_event: api.EventSeq = @fromBackingInt(0),

    fn close(c: *Conn) void {
        if (c.fd >= 0) sys.close(c.fd);
        c.fd = -1;
    }

    fn open(c: *Conn, path: []const u8, timeout_ms: u32) Error!void {
        c.close();
        c.fd = socket.connect(path) catch |err| switch (err) {
            error.SocketPathTooLong => return error.SocketPathTooLong,
            error.EngineUnreachable => return error.EngineUnreachable,
        };
        errdefer c.close();
        socket.setTimeouts(c.fd, timeout_ms);
        var hello: api.Hello = .{ .versions = .{}, .role = .command };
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
                    socket.decodeBody(.welcome, &msg, &w) catch return error.ProtocolViolation;
                    if (w.version != api.version) return error.VersionUnsupported;
                    c.history = w.history;
                    c.last_event = w.last_event;
                },
                .error_msg => {
                    var e: api.ErrorMsg = undefined;
                    socket.decodeBody(.error_msg, &msg, &e) catch return error.ProtocolViolation;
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
    const p = sys.pathZ(buf, "{s}/run/engine.sock", .{std.mem.trimEnd(u8, data, "/")}) catch return error.SocketPathTooLong;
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
    scratch: *[api.body_size_max]u8,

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
        self.next_number = 1;
        try self.conn.open(self.path(), opts.io_timeout_ms);
        errdefer self.conn.close();
        try self.register();
        return self;
    }

    pub fn close(self: *Client) void {
        self.conn.close();
        std.crypto.secureZero(u8, self.scratch);
        std.crypto.secureZero(u8, self.conn.buf);
        self.gpa.destroy(self.scratch);
        self.gpa.destroy(self.conn.buf);
        self.gpa.destroy(self);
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
                socket.decodeBody(.registered, &msg, &r) catch return error.ProtocolViolation;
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
            if (self.conn.open(self.path(), self.opts.io_timeout_ms)) |_| break else |err| switch (err) {
                error.EngineUnreachable => if (attempt >= self.opts.retries) return error.EngineUnreachable,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong => return err,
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
    pub fn encodeRequest(self: *Client, c: *const api.Call) Error![]u8 {
        const req: api.Request = .{ .history = self.session_history, .call = c.* };
        return api.encodeToBuffer(api.Request, &req, self.scratch) catch error.ProtocolViolation;
    }

    /// Carries out a mutating call. A call that validation refuses is refused here, before it is
    /// sent, so that it takes no number of the session.
    pub fn call(self: *Client, c: *const api.Call) Error!api.Reply {
        const body = try self.encodeRequest(c);
        defer std.crypto.secureZero(u8, body);
        const number = self.next_number;
        if (refusedLocally(body, @backingInt(self.session), number)) |code| return .{ .refused = code };
        const reply = try self.send(body, number);
        self.next_number = number + 1;
        return reply;
    }

    /// Sends the request `body` with `number`, and sends it again after every drop of the
    /// connection, until its reply comes.
    pub fn send(self: *Client, body: []const u8, number: u64) Error!api.Reply {
        var attempt: u32 = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (self.conn.fd < 0) self.reconnect() catch |err| switch (err) {
                // The call belongs to the history it was sent in: it is never carried out in
                // another one, where its ids may name other rows.
                error.EngineUnreachable, error.HistoryChanged => return error.OutcomeUnknown,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong => |e| return e,
            };
            @memcpy(self.conn.buf[api.header_size..][0..body.len], body);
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
                        if (msg.header.number != number) return error.ProtocolViolation;
                        const r = try self.gpa.create(api.ReplyBody);
                        defer self.gpa.destroy(r);
                        socket.decodeBody(.reply, &msg, r) catch return error.ProtocolViolation;
                        return switch (r.*) {
                            .call => |reply| reply,
                            .read => error.ProtocolViolation,
                        };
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

    /// Carries out a read.
    pub fn read(self: *Client, c: *const api.Call) Error!Answer {
        var attempt: u32 = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (self.conn.fd < 0) self.reconnect() catch |err| switch (err) {
                // A read asks about the engine as it is now, whatever its history.
                error.HistoryChanged => {},
                error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong => |e| return e,
            };
            if (readOn(self.gpa, &self.conn, c)) |r| return r else |err| switch (err) {
                error.EngineUnreachable => {
                    self.conn.close();
                    continue;
                },
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong => return err,
            }
        }
        return error.EngineUnreachable;
    }

    /// A read answered with one reply, which the caller destroys.
    pub fn readReply(self: *Client, c: *const api.Call) Error!*api.ReadReply {
        return switch (try self.read(c)) {
            .reply => |r| r,
            .bytes => |b| {
                self.gpa.free(b);
                return error.ProtocolViolation;
            },
        };
    }

    /// The whole state the clients see, as of the engine's last flushed input.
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
        .reply => |r| return switch (r.*) {
            .refused => |code| .{ .refused = code },
            else => error.ProtocolViolation,
        },
        .bytes => |bytes| {
            const out = try gpa.create(Projection);
            errdefer gpa.destroy(out);
            api.decodeAll(Projection, bytes, out) catch return error.ProtocolViolation;
            return .{ .ok = out };
        },
    }
}

/// The refusal the engine's validation gives the request `body`, found before sending it.
fn refusedLocally(body: []const u8, session: u64, number: u64) ?api.ErrorCode {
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
    var sealed_buf: [api.body_size_max]u8 = undefined;
    var scratch: api.Request = undefined;
    defer std.crypto.secureZero(u8, &sealed_buf);
    const sealed = api.seal(&key, header, body, &sealed_buf, &scratch) catch return .invalid_input;
    const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header, .sealed = sealed.body } };
    _ = input.validate(&raw) catch |err| return input.refusal(err);
    return null;
}

/// The most bytes an answer in several messages may hold.
const answer_size_max: usize = 64 << 20;

/// Sends a read on `conn` and puts its answer together.
fn readOn(gpa: std.mem.Allocator, conn: *Conn, c: *const api.Call) Error!Answer {
    const req: api.Request = .{ .history = conn.history, .call = c.* };
    const body = api.encodeToBuffer(api.Request, &req, conn.buf[api.header_size..]) catch return error.ProtocolViolation;
    socket.sendRaw(conn.fd, conn.buf, .read, 0, 0, body.len) catch return error.EngineUnreachable;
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
                    socket.decodeBody(.reply, &msg, r) catch return error.ProtocolViolation;
                    const rr = switch (r.*) {
                        .read => |*rr| rr,
                        .call => return error.ProtocolViolation,
                    };
                    switch (rr.*) {
                        // An export's text comes in parts, each a reply.
                        .receipts_export => |*e| switch (e.*) {
                            .text => |*chunk| {
                                if (chunk.index != index) return error.ProtocolViolation;
                                if (index == 0) expected = chunk.count;
                                if (chunk.count != expected or expected == 0) return error.ProtocolViolation;
                                if (out.items.len + chunk.bytes.len > answer_size_max) return error.ProtocolViolation;
                                try out.appendSlice(gpa, chunk.bytes.slice());
                                index += 1;
                                if (index == expected) return .{ .bytes = try out.toOwnedSlice(gpa) };
                                continue;
                            },
                            .written => {},
                        },
                        else => {},
                    }
                    if (index != 0) return error.ProtocolViolation;
                    out.deinit(gpa);
                    // The reply is handed out as the `ReadReply` it holds, at the start of it.
                    const moved = try gpa.create(api.ReadReply);
                    moved.* = rr.*;
                    return .{ .reply = moved };
                },
                .state => {
                    const chunk = try gpa.create(api.StateChunk);
                    defer gpa.destroy(chunk);
                    socket.decodeBody(.state, &msg, chunk) catch return error.ProtocolViolation;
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

pub const Follower = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    path_buf: sys.PathBuf,
    path_len: usize,
    conn: Conn,
    projection: *Projection,
    /// Events of an input not yet whole.
    pending: std.ArrayList(api.EventRecord) = .empty,
    /// The events the last `poll` applied.
    applied: std.ArrayList(api.EventRecord) = .empty,
    following: bool = false,

    pub fn open(gpa: std.mem.Allocator, data: []const u8, opts: Options) Error!*Follower {
        const self = try gpa.create(Follower);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .opts = opts,
            .path_buf = undefined,
            .path_len = 0,
            .conn = .{ .buf = try gpa.create(socket.FrameBuf) },
            .projection = undefined,
        };
        errdefer gpa.destroy(self.conn.buf);
        self.path_len = (try dataSocketPath(&self.path_buf, data)).len;
        self.projection = try gpa.create(Projection);
        errdefer gpa.destroy(self.projection);
        try self.conn.open(self.path(), opts.io_timeout_ms);
        errdefer self.conn.close();
        try self.resync();
        return self;
    }

    pub fn close(self: *Follower) void {
        self.conn.close();
        self.pending.deinit(self.gpa);
        self.applied.deinit(self.gpa);
        self.gpa.destroy(self.projection);
        self.gpa.destroy(self.conn.buf);
        self.gpa.destroy(self);
    }

    fn path(self: *const Follower) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Takes the whole state again, then follows from its number.
    fn resync(self: *Follower) Error!void {
        self.following = false;
        self.pending.clearRetainingCapacity();
        const snap = switch (try snapshotOn(self.gpa, try readOn(self.gpa, &self.conn, &.{ .engine = .snapshot }))) {
            .ok => |p| p,
            .refused => return error.ProtocolViolation,
        };
        defer self.gpa.destroy(snap);
        self.projection.* = snap.*;
        const f: api.Follow = .{ .history = self.projection.history, .after = self.projection.seq };
        socket.sendMessage(self.conn.fd, self.conn.buf, .follow, 0, 0, &f) catch return error.EngineUnreachable;
        self.following = true;
    }

    /// Waits up to `timeout_ms` for events, and applies every whole input that came.
    pub fn poll(self: *Follower, timeout_ms: i32) Error!Update {
        self.applied.clearRetainingCapacity();
        if (self.conn.fd < 0) {
            try self.conn.open(self.path(), self.opts.io_timeout_ms);
            try self.resync();
            return .resynced;
        }
        var wait = timeout_ms;
        while (socket.waitReadable(self.conn.fd, wait)) {
            // After the first message, take only what is already there.
            wait = 0;
            var count: u64 = 0;
            switch (socket.readFrame(self.conn.fd, self.conn.buf, &count)) {
                .message => |msg| switch (msg.header.kind) {
                    .events => {
                        const ev = try self.gpa.create(api.Events);
                        defer self.gpa.destroy(ev);
                        socket.decodeBody(.events, &msg, ev) catch return error.ProtocolViolation;
                        if (ev.history != self.projection.history) return error.ProtocolViolation;
                        for (ev.records.constSlice()) |r| {
                            try self.pending.append(self.gpa, r);
                            if (r.ends_input) try self.applyPending();
                        }
                    },
                    .resync => {
                        var rs: api.Resync = undefined;
                        socket.decodeBody(.resync, &msg, &rs) catch return error.ProtocolViolation;
                        self.conn.history = rs.history;
                        try self.resync();
                        return .resynced;
                    },
                    .hello, .welcome, .register, .registered, .request, .reply, .read, .state, .follow, .error_msg => return error.ProtocolViolation,
                },
                .closed, .bad => {
                    // The engine went away: start again from its state when it is back.
                    self.conn.close();
                    break;
                },
                .refuse => return error.ProtocolViolation,
            }
        }
        if (self.applied.items.len == 0) return .none;
        return .{ .events = self.applied.items.len };
    }

    fn applyPending(self: *Follower) Error!void {
        for (self.pending.items) |*r| {
            self.projection.apply(r) catch return error.ProtocolViolation;
        }
        try self.applied.appendSlice(self.gpa, self.pending.items);
        self.pending.clearRetainingCapacity();
    }
};

test {
    _ = Client;
    _ = Follower;
}
