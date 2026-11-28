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
const answers = @import("answers");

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

    /// Carries out a mutating call. A call that validation refuses is refused here, before it is
    /// sent, so that it takes no number of the session.
    pub fn call(self: *Client, c: *const api.Call) Error!api.Reply {
        const body = api.encodeToBuffer(api.Call, c, self.scratch) catch return error.ProtocolViolation;
        defer std.crypto.secureZero(u8, body);
        const number = self.next_number;
        if (refusedLocally(c, body, @backingInt(self.session), number)) |code| return .{ .refused = code };
        const reply = try self.send(body, number);
        self.next_number = number + 1;
        return reply;
    }

    /// Sends the call `body` with `number`, and sends it again after every drop of the
    /// connection, until its reply comes.
    pub fn send(self: *Client, body: []const u8, number: u64) Error!api.Reply {
        var attempt: u32 = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (self.conn.fd < 0) self.reconnect() catch |err| switch (err) {
                // The call's ids belong to the history it was sent in: it is never sent into
                // another one, where they may name other rows.
                error.EngineUnreachable, error.HistoryChanged => return error.OutcomeUnknown,
                error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong => |e| return e,
            };
            @memcpy(self.conn.buf[api.header_size..][0..body.len], body);
            socket.sendRaw(self.conn.fd, self.conn.buf, .request, @backingInt(self.session), number, body.len) catch {
                self.conn.close();
                continue;
            };
            std.crypto.secureZero(u8, self.conn.buf[api.header_size..][0..body.len]);
            var count: u64 = 0;
            switch (socket.readFrame(self.conn.fd, self.conn.buf, &count)) {
                .message => |msg| switch (msg.header.kind) {
                    .reply => {
                        if (msg.header.number != number) return error.ProtocolViolation;
                        var r: api.Reply = undefined;
                        socket.decodeBody(.reply, &msg, &r) catch return error.ProtocolViolation;
                        return r;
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

    /// Carries out a read; the answer's bytes are the caller's to free.
    pub fn read(self: *Client, c: *const api.Call) Error!Result([]u8) {
        var attempt: u32 = 0;
        while (attempt <= self.opts.retries) : (attempt += 1) {
            if (self.conn.fd < 0) self.reconnect() catch |err| switch (err) {
                // A read is safe to send in any history.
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

    /// A read whose answer is an encoded `T`, decoded into memory the caller frees.
    pub fn readValue(self: *Client, comptime T: type, c: *const api.Call) Error!Result(*T) {
        return switch (try self.read(c)) {
            .refused => |code| .{ .refused = code },
            .ok => |bytes| blk: {
                defer self.gpa.free(bytes);
                break :blk .{ .ok = try decodeOwned(T, self.gpa, bytes) };
            },
        };
    }
};

fn decodeOwned(comptime T: type, gpa: std.mem.Allocator, bytes: []const u8) Error!*T {
    const out = try gpa.create(T);
    errdefer gpa.destroy(out);
    api.decodeAll(T, bytes, out) catch return error.ProtocolViolation;
    return out;
}

/// The refusal the engine's validation gives `c`, found before sending it.
fn refusedLocally(c: *const api.Call, body: []const u8, session: u64, number: u64) ?api.ErrorCode {
    // The core's form of `secrets.add` leaves the value out; so does the check here.
    var stripped_buf: [api.body_size_max]u8 = undefined;
    var check_body = body;
    switch (c.*) {
        .secrets => |s| switch (s) {
            .add => |a| {
                var meta: api.Call = .{ .secrets = .{ .add = .{ .name = a.name, .allowed_hosts = a.allowed_hosts, .value = .{} } } };
                check_body = api.encodeToBuffer(api.Call, &meta, &stripped_buf) catch return .invalid_input;
            },
            .list, .attach, .detach, .delete => {},
        },
        .engine, .computers, .network, .checkpoints, .links, .ports, .record, .receipts => {},
    }
    const raw: input.Raw = .{ .frame = .{
        .origin = .host,
        .header = .{
            .version = api.version,
            .kind = .request,
            .body_size = @intCast(check_body.len),
            .body_crc = api.crc32c(check_body),
            .session = session,
            .number = number,
        },
        .body = check_body,
    } };
    _ = input.validate(&raw) catch |err| return input.refusal(err);
    return null;
}

/// Sends a read on `conn` and puts its answer together.
fn readOn(gpa: std.mem.Allocator, conn: *Conn, c: *const api.Call) Error!Result([]u8) {
    const body = api.encodeToBuffer(api.Call, c, conn.buf[api.header_size..]) catch return error.ProtocolViolation;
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
                    var r: api.Reply = undefined;
                    socket.decodeBody(.reply, &msg, &r) catch return error.ProtocolViolation;
                    out.deinit(gpa);
                    return switch (r) {
                        .refused => |code| .{ .refused = code },
                        .accepted => error.ProtocolViolation,
                    };
                },
                .state => {
                    const chunk = try gpa.create(api.StateChunk);
                    defer gpa.destroy(chunk);
                    socket.decodeBody(.state, &msg, chunk) catch return error.ProtocolViolation;
                    if (chunk.index != index) return error.ProtocolViolation;
                    if (index == 0) expected = chunk.count;
                    if (chunk.count != expected or expected == 0) return error.ProtocolViolation;
                    if (out.items.len + chunk.bytes.len > answers.answer_size_max) return error.ProtocolViolation;
                    try out.appendSlice(gpa, chunk.bytes.slice());
                    index += 1;
                    if (index == expected) return .{ .ok = try out.toOwnedSlice(gpa) };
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
        const snap: api.Call = .{ .engine = .snapshot };
        const bytes = switch (try readOn(self.gpa, &self.conn, &snap)) {
            .ok => |b| b,
            .refused => return error.ProtocolViolation,
        };
        defer self.gpa.free(bytes);
        api.decodeAll(Projection, bytes, self.projection) catch return error.ProtocolViolation;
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
