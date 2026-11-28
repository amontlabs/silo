//! The C interface of the client (`engine-client`, `mvp-api`), as `include/silo_client.h`
//! declares it: handles are ids checked on every call, never pointers; every buffer handed out
//! is an owned copy, registered here and freed once with `silo_buf_free`; every call returns its
//! own status. The root of `libsilo_client`.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const client_mod = @import("client");

const api = engine.api;
const sys = io.sys;
const json = io.json;
const Client = client_mod.Client;
const Follower = client_mod.Follower;

pub const SiloStr = extern struct { ptr: ?[*]const u8, len: usize };
pub const SiloBuf = extern struct { ptr: ?[*]u8, len: usize };
pub const SiloStatus = extern struct { code: i32, message: SiloBuf };
pub const SiloAccepted = extern struct {
    op: u64,
    computer: u64,
    secret: u64,
    checkpoint: u64,
    link: u64,
    port: u64,
    host_port: u16,
    /// For `secrets.add` and `secrets.attach`: what the engine holds of the secret, as
    /// `{"v":1,...}`, owned by the caller; `{NULL, 0}` for the other calls.
    details_json: SiloBuf,
};
pub const SiloClient = u64;
pub const SiloOptI64 = extern struct { present: bool, value: i64 };
pub const SiloOptU32 = extern struct { present: bool, value: u32 };
pub const SiloOptU64 = extern struct { present: bool, value: u64 };
pub const SiloFollow = extern struct {
    kind: i32,
    history_hi: u64,
    history_lo: u64,
    seq: u64,
    events: u32,
    events_json: SiloBuf,
};

/// The client's own failures, after the engine's (`api.ErrorCode`), which keep their numbers.
pub const Code = enum(i32) {
    ok = 0,
    invalid_handle = 1001,
    handle_closed = 1002,
    invalid_argument = 1003,
    out_of_memory = 1004,
    not_initialized = 1005,
    already_initialized = 1006,
    left_open = 1007,
    protocol_violation = 1008,
    invalid_buffer = 1009,
    socket_path_too_long = 1010,
};

pub const follow_none: i32 = 0;
pub const follow_events: i32 = 1;
pub const follow_resync: i32 = 2;

const Entry = struct {
    refs: u32 = 0,
    closed: bool = false,
    call_mutex: sys.Mutex = .{},
    /// Guards `follower` and its state; never held while waiting for the engine.
    follow_mutex: sys.Mutex = .{},
    /// Lets one `silo_engine_follow` at a time wait on the follower's connection.
    wait_mutex: sys.Mutex = .{},
    data: []u8,
    client: *Client,
    follower: ?*Follower = null,
    /// Events were applied that the caller was not handed: the next follow says `RESYNC`.
    owes_resync: bool = false,
};

const Global = struct {
    mutex: sys.Mutex = .{},
    initialized: bool = false,
    /// `silo_client_deinit` is under way: no handle is opened or used.
    shutting_down: bool = false,
    gpa: std.mem.Allocator = undefined,
    /// Handles are never issued twice, across every `init` and `deinit`.
    next_handle: u64 = 1,
    /// Moves on at every `init` and `deinit`: an `open` that began before either never puts its
    /// handle in the table after it.
    epoch: u64 = 0,
    handles: std.AutoHashMapUnmanaged(u64, *Entry) = .empty,
    /// Entries closed whose last call has not returned yet.
    draining: u32 = 0,
    buffers: std.AutoHashMapUnmanaged(usize, usize) = .empty,
};

var g: Global = .{};
var allocator_override: ?std.mem.Allocator = null;

/// Makes the next `silo_client_init` use `a`, for tests that check every byte is freed.
pub fn useAllocator(a: ?std.mem.Allocator) void {
    allocator_override = a;
}

/// Buffers handed out and not yet freed, for tests.
pub fn liveBuffers() usize {
    g.mutex.lock();
    defer g.mutex.unlock();
    return g.buffers.count();
}

// ---------------------------------------------------------------------------------------------
// Statuses and buffers
// ---------------------------------------------------------------------------------------------

const empty_buf: SiloBuf = .{ .ptr = null, .len = 0 };

fn ok() SiloStatus {
    return .{ .code = 0, .message = empty_buf };
}

/// Copies `bytes` into a buffer the caller owns.
fn newBuf(bytes: []const u8) error{OutOfMemory}!SiloBuf {
    g.mutex.lock();
    defer g.mutex.unlock();
    return newBufLocked(bytes);
}

fn newBufLocked(bytes: []const u8) error{OutOfMemory}!SiloBuf {
    if (!g.initialized) return error.OutOfMemory;
    // A buffer of length 0 still gets one byte, so that every buffer has its own address.
    const mem = try g.gpa.alloc(u8, @max(bytes.len, 1));
    errdefer g.gpa.free(mem);
    @memcpy(mem[0..bytes.len], bytes);
    try g.buffers.put(g.gpa, @intFromPtr(mem.ptr), mem.len);
    return .{ .ptr = mem.ptr, .len = bytes.len };
}

/// Hands `owned`, allocated with the library's allocator, to the caller.
fn adoptBuf(owned: []u8) error{OutOfMemory}!SiloBuf {
    defer g.gpa.free(owned);
    return newBuf(owned);
}

fn fail(code: i32, text: []const u8) SiloStatus {
    const message = newBuf(text) catch |err| switch (err) {
        error.OutOfMemory => empty_buf,
    };
    return .{ .code = code, .message = message };
}

fn failCode(code: Code, text: []const u8) SiloStatus {
    return fail(@backingInt(code), text);
}

fn refused(code: api.ErrorCode) SiloStatus {
    return fail(@intCast(@backingInt(code)), @tagName(code));
}

fn fromError(err: anyerror) SiloStatus {
    return switch (err) {
        error.EngineUnreachable => refused(.engine_unreachable),
        error.VersionUnsupported => refused(.version_unsupported),
        error.OutcomeUnknown => refused(.outcome_unknown),
        error.OutOfMemory => failCode(.out_of_memory, "out_of_memory"),
        error.SocketPathTooLong => failCode(.socket_path_too_long, "socket_path_too_long"),
        error.WriteFailed => refused(.write_failed),
        error.HandleClosed => failCode(.handle_closed, "handle_closed"),
        else => failCode(.protocol_violation, @errorName(err)),
    };
}

fn invalidArg(text: []const u8) SiloStatus {
    return failCode(.invalid_argument, text);
}

/// The text of a borrowed string, or null when it points nowhere but says it has bytes.
fn strOf(s: SiloStr) ?[]const u8 {
    const p = s.ptr orelse return if (s.len == 0) "" else null;
    return p[0..s.len];
}

// ---------------------------------------------------------------------------------------------
// Handles
// ---------------------------------------------------------------------------------------------

fn acquire(h: u64, status: *SiloStatus) ?*Entry {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) {
        status.* = .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
        return null;
    }
    const e = g.handles.get(h) orelse {
        const code: Code = if (h != 0 and h < g.next_handle) .handle_closed else .invalid_handle;
        status.* = .{ .code = @backingInt(code), .message = newBufLocked(@tagName(code)) catch empty_buf };
        return null;
    };
    e.refs += 1;
    return e;
}

fn release(e: *Entry) void {
    g.mutex.lock();
    defer g.mutex.unlock();
    e.refs -= 1;
    if (e.closed and e.refs == 0) {
        destroyEntry(e);
        g.draining -= 1;
    }
}

/// Wakes every call waiting on the engine for `e`, from any thread. Called with `g.mutex` held.
fn interrupt(e: *Entry) void {
    e.client.cancel();
    // Read without the follower's lock, which a call may hold while it reads: the follower is
    // set once, and freed only with the entry.
    if (@atomicLoad(?*Follower, &e.follower, .acquire)) |f| f.cancel();
}

/// Closes `e`, taken out of the table: freed now if no call holds it, else when the last one
/// returns. Called with `g.mutex` held.
fn closeEntry(e: *Entry) void {
    @atomicStore(bool, &e.closed, true, .release);
    if (e.refs == 0) {
        destroyEntry(e);
    } else {
        g.draining += 1;
        interrupt(e);
    }
}

fn destroyEntry(e: *Entry) void {
    if (e.follower) |f| f.close();
    e.client.close();
    g.gpa.free(e.data);
    g.gpa.destroy(e);
}

// ---------------------------------------------------------------------------------------------
// Start, stop, buffers and handles
// ---------------------------------------------------------------------------------------------

pub export fn silo_client_init() SiloStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (g.initialized) return .{ .code = @backingInt(Code.already_initialized), .message = empty_buf };
    g.gpa = allocator_override orelse std.heap.c_allocator;
    g.epoch += 1;
    g.initialized = true;
    g.shutting_down = false;
    g.handles = .empty;
    g.buffers = .empty;
    g.draining = 0;
    return ok();
}

pub export fn silo_client_deinit() SiloStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    g.shutting_down = true;
    g.epoch += 1;
    const left = g.handles.count() + g.buffers.count();
    var it = g.handles.valueIterator();
    while (it.next()) |e| closeEntry(e.*);
    g.handles.deinit(g.gpa);
    g.handles = .empty;
    // A call still running on another thread holds its entry: it was woken above, and the
    // library waits for it to return before it frees anything.
    while (g.draining > 0) {
        g.mutex.unlock();
        sys.sleepMs(1);
        g.mutex.lock();
    }
    var bit = g.buffers.iterator();
    while (bit.next()) |b| {
        const p: [*]u8 = @ptrFromInt(b.key_ptr.*);
        g.gpa.free(p[0..b.value_ptr.*]);
    }
    g.buffers.deinit(g.gpa);
    g.initialized = false;
    g.shutting_down = false;
    // The library is stopped: a message could not be freed, so this status has none.
    if (left != 0) return .{ .code = @backingInt(Code.left_open), .message = empty_buf };
    return ok();
}

pub export fn silo_buf_free(buf: ?*SiloBuf) SiloStatus {
    const b = buf orelse return invalidArg("buf is NULL");
    const p = b.ptr orelse {
        if (b.len == 0) return ok();
        return failCode(.invalid_buffer, "invalid_buffer");
    };
    g.mutex.lock();
    if (!g.initialized) {
        g.mutex.unlock();
        return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    }
    const kv = g.buffers.fetchRemove(@intFromPtr(p)) orelse {
        g.mutex.unlock();
        return failCode(.invalid_buffer, "invalid_buffer");
    };
    if (kv.value != @max(b.len, 1)) {
        // The length does not match the buffer handed out: keep it, and say so.
        g.buffers.put(g.gpa, kv.key, kv.value) catch {};
        g.mutex.unlock();
        return failCode(.invalid_buffer, "invalid_buffer");
    }
    g.gpa.free(p[0..kv.value]);
    g.mutex.unlock();
    b.* = empty_buf;
    return ok();
}

pub export fn silo_client_open(data_dir: SiloStr, out: ?*SiloClient) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = 0;
    const data = strOf(data_dir) orelse return invalidArg("data_dir");
    if (data.len == 0) return invalidArg("data_dir is empty");
    g.mutex.lock();
    const usable = g.initialized and !g.shutting_down;
    const gpa = g.gpa;
    const epoch = g.epoch;
    g.mutex.unlock();
    if (!usable) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };

    const data_copy = gpa.dupe(u8, data) catch return failCode(.out_of_memory, "out_of_memory");
    const client = Client.open(gpa, data_copy, .{}) catch |err| {
        gpa.free(data_copy);
        return fromError(err);
    };
    const e = gpa.create(Entry) catch {
        client.close();
        gpa.free(data_copy);
        return failCode(.out_of_memory, "out_of_memory");
    };
    e.* = .{ .data = data_copy, .client = client };
    g.mutex.lock();
    defer g.mutex.unlock();
    // A stop, or a stop and a start, that came while the client connected gets no handle from
    // it: the handle would outlive the library it was opened in.
    if (!g.initialized or g.shutting_down or g.epoch != epoch) {
        destroyEntry(e);
        return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    }
    const h = g.next_handle;
    g.handles.put(g.gpa, h, e) catch {
        destroyEntry(e);
        return .{ .code = @backingInt(Code.out_of_memory), .message = empty_buf };
    };
    g.next_handle += 1;
    o.* = h;
    return ok();
}

pub export fn silo_client_close(h: SiloClient) SiloStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    const kv = g.handles.fetchRemove(h) orelse {
        const code: Code = if (h != 0 and h < g.next_handle) .handle_closed else .invalid_handle;
        return .{ .code = @backingInt(code), .message = newBufLocked(@tagName(code)) catch empty_buf };
    };
    closeEntry(kv.value);
    return ok();
}

// ---------------------------------------------------------------------------------------------
// Calls
// ---------------------------------------------------------------------------------------------

fn idOf(comptime Id: type, raw: u64) Id {
    return @fromBackingInt(raw);
}

fn optId(raw: anytype) u64 {
    return if (raw) |id| @backingInt(id) else 0;
}

fn mutate(h: SiloClient, out: ?*SiloAccepted, c: *const api.Call) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = std.mem.zeroes(SiloAccepted);
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.call_mutex.lock();
    defer e.call_mutex.unlock();
    const reply = e.client.call(c) catch |err| return fromError(err);
    switch (reply) {
        .accepted => |a| {
            o.* = .{
                .op = optId(a.op),
                .computer = optId(a.computer),
                .secret = optId(a.secret),
                .checkpoint = optId(a.checkpoint),
                .link = optId(a.link),
                .port = optId(a.port),
                .host_port = a.host_port orelse 0,
                .details_json = empty_buf,
            };
            if (a.secret_name != null or a.allowed_hosts != null or a.placeholder != null) {
                o.details_json = jsonBuf(api.Accepted, &a) catch return failCode(.out_of_memory, "out_of_memory");
            }
            return ok();
        },
        .refused => |code| return refused(code),
    }
}

/// Writes a reply's value as one JSON object with its version first.
fn writeVersioned(jw: *json.Stringify, comptime T: type, v: *const T) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(@as(u16, 1));
    switch (@typeInfo(T)) {
        .@"struct" => try json.writeFields(jw, T, v),
        .@"union" => try json.writeUnionFields(jw, T, v),
        else => {
            try jw.objectField("value");
            try json.write(jw, T, v);
        },
    }
    try jw.endObject();
}

fn jsonBuf(comptime T: type, v: *const T) error{OutOfMemory}!SiloBuf {
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeVersioned(&jw, T, v) catch return error.OutOfMemory;
    return newBuf(aw.written());
}

/// A read answered with one reply, handed out as the JSON of the reply's value.
fn readJson(h: SiloClient, out: ?*SiloBuf, c: *const api.Call) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.call_mutex.lock();
    defer e.call_mutex.unlock();
    const r = e.client.readReply(c) catch |err| return fromError(err);
    defer g.gpa.destroy(r);
    switch (r.*) {
        .refused => |code| return refused(code),
        inline else => |*payload| {
            o.* = jsonBuf(@TypeOf(payload.*), payload) catch return failCode(.out_of_memory, "out_of_memory");
            return ok();
        },
    }
}

/// A paged read, every page of it, handed out as `{"v":1,"rows":[...]}`. `setAfter` puts the
/// page's `next` into the call for the page after.
fn readAllRows(h: SiloClient, out: ?*SiloBuf, first: api.Call, comptime tag: std.meta.Tag(api.ReadReply), comptime setAfter: anytype) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.call_mutex.lock();
    defer e.call_mutex.unlock();
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    const Page = @FieldType(api.ReadReply, @tagName(tag));
    const Row = @FieldType(Page, "rows").Item;
    jw.beginObject() catch return failCode(.out_of_memory, "out_of_memory");
    jw.objectField("v") catch return failCode(.out_of_memory, "out_of_memory");
    jw.write(@as(u16, 1)) catch return failCode(.out_of_memory, "out_of_memory");
    jw.objectField("rows") catch return failCode(.out_of_memory, "out_of_memory");
    jw.beginArray() catch return failCode(.out_of_memory, "out_of_memory");
    var c = first;
    var pages: usize = 0;
    while (true) : (pages += 1) {
        // Every page is a step forward, so the pages end: a bound guards against an engine that
        // would page for ever.
        if (pages > 1 << 16) return failCode(.protocol_violation, "protocol_violation");
        const r = e.client.readReply(&c) catch |err| return fromError(err);
        defer g.gpa.destroy(r);
        const page = switch (r.*) {
            .refused => |code| return refused(code),
            tag => |*p| p,
            else => return failCode(.protocol_violation, "protocol_violation"),
        };
        for (page.rows.constSlice()) |*row| json.write(&jw, Row, row) catch return failCode(.out_of_memory, "out_of_memory");
        const next = page.next orelse break;
        setAfter(&c, next);
    }
    jw.endArray() catch return failCode(.out_of_memory, "out_of_memory");
    jw.endObject() catch return failCode(.out_of_memory, "out_of_memory");
    o.* = newBuf(aw.written()) catch return failCode(.out_of_memory, "out_of_memory");
    return ok();
}

fn nameOf(s: SiloStr) ?api.Name {
    return api.Name.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

fn modeOf(raw: i32) ?api.NetworkMode {
    return std.enums.fromInt(api.NetworkMode, raw);
}

// engine ---------------------------------------------------------------------------------------

pub export fn silo_engine_status(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .engine = .status };
    return readJson(h, out, &c);
}

/// The follower of `e`, made at once if it has none: it reads the whole state and follows from
/// its number. Called with `e.follow_mutex` held.
fn followerOf(e: *Entry) (client_mod.Error || error{HandleClosed})!struct { f: *Follower, made: bool } {
    if (e.follower) |f| return .{ .f = f, .made = false };
    if (@atomicLoad(bool, &e.closed, .acquire)) return error.HandleClosed;
    const f = Follower.open(g.gpa, e.data, .{}) catch |err| {
        if (@atomicLoad(bool, &e.closed, .acquire)) return error.HandleClosed;
        return err;
    };
    // A close while the follower connected could not wake it: it is closed here instead.
    g.mutex.lock();
    defer g.mutex.unlock();
    if (@atomicLoad(bool, &e.closed, .acquire)) {
        f.close();
        return error.HandleClosed;
    }
    @atomicStore(?*Follower, &e.follower, f, .release);
    return .{ .f = f, .made = true };
}

/// The whole state the client holds, at the history and number its follower is at: what
/// `silo_engine_follow` then hands out is every event after it.
pub export fn silo_engine_snapshot(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.follow_mutex.lock();
    defer e.follow_mutex.unlock();
    const got = followerOf(e) catch |err| return fromError(err);
    o.* = jsonBuf(client_mod.Projection, got.f.projection) catch return failCode(.out_of_memory, "out_of_memory");
    // The caller now holds this state: nothing it was not handed is owed.
    e.owes_resync = false;
    return ok();
}

pub export fn silo_engine_follow(h: SiloClient, timeout_ms: i32, out: ?*SiloFollow) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = .{ .kind = follow_none, .history_hi = 0, .history_lo = 0, .seq = 0, .events = 0, .events_json = empty_buf };
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.wait_mutex.lock();
    defer e.wait_mutex.unlock();

    // The wait for the engine runs without the follower's lock, so a snapshot, or a close on
    // another thread, is never held up by it.
    e.follow_mutex.lock();
    const got = followerOf(e) catch |err| {
        e.follow_mutex.unlock();
        return fromError(err);
    };
    const fd = got.f.waitFd();
    e.follow_mutex.unlock();
    if (!got.made) {
        if (fd) |wfd| _ = io.socket.waitReadable(wfd, timeout_ms);
    }

    // A close on another thread woke the wait: the call ends with it.
    if (@atomicLoad(bool, &e.closed, .acquire)) return failCode(.handle_closed, "handle_closed");
    e.follow_mutex.lock();
    defer e.follow_mutex.unlock();
    const f = got.f;
    const update = f.poll(0) catch |err| {
        e.owes_resync = true;
        return fromError(err);
    };
    const history: u128 = @backingInt(f.projection.history);
    o.history_hi = @intCast(history >> 64);
    o.history_lo = @truncate(history);
    o.seq = @backingInt(f.projection.seq);
    // A follower just made, or events the caller was not handed, mean the caller does not hold
    // this state: it reads it again with `silo_engine_snapshot`.
    if (got.made or e.owes_resync) {
        o.kind = follow_resync;
        e.owes_resync = true;
        return ok();
    }
    switch (update) {
        .none => o.kind = follow_none,
        .resynced => {
            o.kind = follow_resync;
            e.owes_resync = true;
        },
        .events => |n| {
            var aw: std.Io.Writer.Allocating = .init(g.gpa);
            defer aw.deinit();
            var jw: json.Stringify = .{ .writer = &aw.writer };
            const buf = if (writeRecords(&jw, f.applied.items)) |_| newBuf(aw.written()) else |werr| werr;
            o.events_json = buf catch {
                // The events were applied and cannot be handed out: the caller is told to read
                // the whole state again, never left without them.
                e.owes_resync = true;
                o.kind = follow_resync;
                return ok();
            };
            o.kind = follow_events;
            o.events = @intCast(n);
        },
    }
    return ok();
}

/// `{"v":1,"events":[...]}`.
fn writeRecords(jw: *json.Stringify, records: []const api.EventRecord) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(@as(u16, 1));
    try jw.objectField("events");
    try jw.beginArray();
    for (records) |*r| try json.write(jw, api.EventRecord, r);
    try jw.endArray();
    try jw.endObject();
}

// computers ------------------------------------------------------------------------------------

pub export fn silo_computers_setup(h: SiloClient, name: SiloStr, mode: i32, out: ?*SiloAccepted) SiloStatus {
    const n = nameOf(name) orelse return refused(.invalid_input);
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const c: api.Call = .{ .computers = .{ .setup = .{ .name = n, .network_mode = m } } };
    return mutate(h, out, &c);
}

pub export fn silo_computers_list(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .computers = .list };
    return readJson(h, out, &c);
}

pub export fn silo_computers_get(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .computers = .{ .get = .{ .computer = idOf(api.ComputerId, computer) } } };
    return readJson(h, out, &c);
}

fn computerCall(h: SiloClient, out: ?*SiloAccepted, comptime action: std.meta.Tag(api.ComputersCall), computer: u64) SiloStatus {
    const c: api.Call = .{ .computers = @unionInit(api.ComputersCall, @tagName(action), .{ .computer = idOf(api.ComputerId, computer) }) };
    return mutate(h, out, &c);
}

pub export fn silo_computers_start(h: SiloClient, computer: u64, out: ?*SiloAccepted) SiloStatus {
    return computerCall(h, out, .start, computer);
}
pub export fn silo_computers_stop(h: SiloClient, computer: u64, out: ?*SiloAccepted) SiloStatus {
    return computerCall(h, out, .stop, computer);
}
pub export fn silo_computers_pause(h: SiloClient, computer: u64, out: ?*SiloAccepted) SiloStatus {
    return computerCall(h, out, .pause, computer);
}
pub export fn silo_computers_resume(h: SiloClient, computer: u64, out: ?*SiloAccepted) SiloStatus {
    return computerCall(h, out, .@"resume", computer);
}
pub export fn silo_computers_drop(h: SiloClient, computer: u64, out: ?*SiloAccepted) SiloStatus {
    return computerCall(h, out, .drop, computer);
}

pub export fn silo_computers_ssh_info(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .computers = .{ .ssh_info = .{ .computer = idOf(api.ComputerId, computer) } } };
    return readJson(h, out, &c);
}

// network --------------------------------------------------------------------------------------

pub export fn silo_network_set_mode(h: SiloClient, computer: u64, mode: i32, out: ?*SiloAccepted) SiloStatus {
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const c: api.Call = .{ .network = .{ .set_mode = .{ .computer = idOf(api.ComputerId, computer), .mode = m } } };
    return mutate(h, out, &c);
}

fn hostOf(s: SiloStr) ?api.Host {
    return api.Host.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

pub export fn silo_network_allow_host(h: SiloClient, computer: u64, host: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.Call = .{ .network = .{ .allow_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn silo_network_revoke_host(h: SiloClient, computer: u64, host: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.Call = .{ .network = .{ .revoke_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn silo_network_list_hosts(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .network = .{ .list_hosts = .{ .computer = idOf(api.ComputerId, computer) } } };
    return readJson(h, out, &c);
}

// secrets --------------------------------------------------------------------------------------

pub export fn silo_secrets_add(
    h: SiloClient,
    name: SiloStr,
    allowed_hosts: ?[*]const SiloStr,
    allowed_hosts_len: usize,
    value: ?[*]u8,
    value_len: usize,
    out: ?*SiloAccepted,
) SiloStatus {
    // The caller's copy of the value is wiped first, whatever happens next.
    var secret: api.SecretValue = .{};
    defer std.crypto.secureZero(u8, std.mem.asBytes(&secret));
    if (value) |v| {
        const bytes = v[0..value_len];
        defer std.crypto.secureZero(u8, bytes);
        secret = api.SecretValue.init(bytes) catch |err| switch (err) {
            error.TooLong => return refused(.invalid_input),
        };
    } else if (value_len != 0) return invalidArg("value");

    const n = api.SecretName.init(strOf(name) orelse return invalidArg("name")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    if (allowed_hosts_len > api.secret_hosts_max) return refused(.invalid_input);
    var hosts: api.SecretHosts = .{};
    if (allowed_hosts_len > 0) {
        const list = (allowed_hosts orelse return invalidArg("allowed_hosts"))[0..allowed_hosts_len];
        for (list) |s| {
            const hv = hostOf(s) orelse return refused(.invalid_host);
            hosts.append(hv) catch |err| switch (err) {
                error.Full => return refused(.invalid_input),
            };
        }
    }
    var c: api.Call = .{ .secrets = .{ .add = .{ .name = n, .allowed_hosts = hosts, .value = secret } } };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&c));
    return mutate(h, out, &c);
}

pub export fn silo_secrets_list(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .secrets = .{ .list = .{ .after = null } } }, .secrets_list, struct {
        fn set(c: *api.Call, next: api.SecretId) void {
            c.secrets.list.after = next;
        }
    }.set);
}

pub export fn silo_secrets_attach(h: SiloClient, secret: u64, computer: u64, env_var: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const ev = api.EnvVar.init(strOf(env_var) orelse return invalidArg("env_var")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    const c: api.Call = .{ .secrets = .{ .attach = .{ .secret = idOf(api.SecretId, secret), .computer = idOf(api.ComputerId, computer), .env_var = ev } } };
    return mutate(h, out, &c);
}

pub export fn silo_secrets_detach(h: SiloClient, secret: u64, computer: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.Call = .{ .secrets = .{ .detach = .{ .secret = idOf(api.SecretId, secret), .computer = idOf(api.ComputerId, computer) } } };
    return mutate(h, out, &c);
}

pub export fn silo_secrets_delete(h: SiloClient, secret: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.Call = .{ .secrets = .{ .delete = .{ .secret = idOf(api.SecretId, secret) } } };
    return mutate(h, out, &c);
}

// checkpoints ----------------------------------------------------------------------------------

pub export fn silo_checkpoints_create(h: SiloClient, computer: u64, label: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const l: ?api.Label = if (label.ptr == null and label.len == 0) null else api.Label.init(strOf(label) orelse return invalidArg("label")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    const c: api.Call = .{ .checkpoints = .{ .create = .{ .computer = idOf(api.ComputerId, computer), .label = l } } };
    return mutate(h, out, &c);
}

pub export fn silo_checkpoints_list(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .checkpoints = .{ .list = .{ .computer = idOf(api.ComputerId, computer), .after = null } } }, .checkpoints_list, struct {
        fn set(c: *api.Call, next: api.CheckpointId) void {
            c.checkpoints.list.after = next;
        }
    }.set);
}

pub export fn silo_checkpoints_restore(h: SiloClient, computer: u64, checkpoint: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.Call = .{ .checkpoints = .{ .restore = .{ .computer = idOf(api.ComputerId, computer), .checkpoint = idOf(api.CheckpointId, checkpoint) } } };
    return mutate(h, out, &c);
}

pub export fn silo_checkpoints_fork(h: SiloClient, computer: u64, checkpoint: u64, name: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const n = nameOf(name) orelse return refused(.invalid_input);
    const c: api.Call = .{ .checkpoints = .{ .fork = .{ .computer = idOf(api.ComputerId, computer), .checkpoint = idOf(api.CheckpointId, checkpoint), .name = n } } };
    return mutate(h, out, &c);
}

pub export fn silo_checkpoints_diff(h: SiloClient, computer: u64, from: u64, to: u64, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .checkpoints = .{ .diff = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to), .after = null } } }, .checkpoints_diff, struct {
        fn set(c: *api.Call, next: u32) void {
            c.checkpoints.diff.after = next;
        }
    }.set);
}

// links ----------------------------------------------------------------------------------------

pub export fn silo_links_list_pending(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .links = .{ .list_pending = .{ .after = null } } }, .links_list_pending, struct {
        fn set(c: *api.Call, next: api.LinkId) void {
            c.links.list_pending.after = next;
        }
    }.set);
}

pub export fn silo_links_approve(h: SiloClient, link: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.Call = .{ .links = .{ .approve = .{ .link = idOf(api.LinkId, link) } } };
    return mutate(h, out, &c);
}

pub export fn silo_links_deny(h: SiloClient, link: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.Call = .{ .links = .{ .deny = .{ .link = idOf(api.LinkId, link) } } };
    return mutate(h, out, &c);
}

// ports ----------------------------------------------------------------------------------------

pub export fn silo_ports_list(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const filter: ?api.ComputerId = if (computer == 0) null else idOf(api.ComputerId, computer);
    const c: api.Call = .{ .ports = .{ .list = .{ .computer = filter } } };
    return readJson(h, out, &c);
}

pub export fn silo_ports_open(h: SiloClient, computer: u64, guest_port: u16, kind: i32, out: ?*SiloAccepted) SiloStatus {
    const k = std.enums.fromInt(api.PortKind, kind) orelse return refused(.invalid_input);
    const c: api.Call = .{ .ports = .{ .open = .{ .computer = idOf(api.ComputerId, computer), .guest_port = guest_port, .kind = k } } };
    return mutate(h, out, &c);
}

pub export fn silo_ports_close(h: SiloClient, port: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.Call = .{ .ports = .{ .close = .{ .port = idOf(api.PortId, port) } } };
    return mutate(h, out, &c);
}

// record ---------------------------------------------------------------------------------------

fn optI64(v: SiloOptI64) ?i64 {
    return if (v.present) v.value else null;
}

/// Every matching line, page after page, as JSON lines.
pub export fn silo_record_query(h: SiloClient, computer: u64, since_ns: SiloOptI64, until_ns: SiloOptI64, kinds: SiloOptU64, is: i32, limit: SiloOptU32, out: ?*SiloBuf) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    const which = std.enums.fromInt(api.RecordIs, is) orelse return refused(.invalid_input);
    if (limit.present and limit.value == 0) {
        o.* = newBuf("") catch return failCode(.out_of_memory, "out_of_memory");
        return ok();
    }
    e.call_mutex.lock();
    defer e.call_mutex.unlock();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(g.gpa);
    var c: api.Call = .{ .record = .{ .query = .{
        .computer = idOf(api.ComputerId, computer),
        .since_ns = optI64(since_ns),
        .until_ns = optI64(until_ns),
        .kinds = if (kinds.present) kinds.value else null,
        .is = which,
        .limit = if (limit.present) limit.value else null,
        .after_seq = null,
    } } };
    var lines: u64 = 0;
    while (true) {
        const r = e.client.readReply(&c) catch |err| return fromError(err);
        defer g.gpa.destroy(r);
        const page = switch (r.*) {
            .refused => |code| return refused(code),
            .record_query => |*p| p,
            else => return failCode(.protocol_violation, "protocol_violation"),
        };
        text.appendSlice(g.gpa, page.lines.slice()) catch return failCode(.out_of_memory, "out_of_memory");
        lines += std.mem.count(u8, page.lines.slice(), "\n");
        const next = page.next_seq orelse break;
        if (limit.present and lines >= limit.value) break;
        c.record.query.after_seq = next;
        if (limit.present) c.record.query.limit = limit.value - @as(u32, @intCast(lines));
    }
    o.* = newBuf(text.items) catch return failCode(.out_of_memory, "out_of_memory");
    return ok();
}

pub export fn silo_record_head(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .record = .{ .head = .{ .computer = idOf(api.ComputerId, computer) } } };
    return readJson(h, out, &c);
}

pub export fn silo_record_verify(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .record = .{ .verify = .{ .computer = idOf(api.ComputerId, computer) } } };
    return readJson(h, out, &c);
}

// receipts -------------------------------------------------------------------------------------

pub export fn silo_receipts_list(h: SiloClient, computer: u64, since_ns: SiloOptI64, until_ns: SiloOptI64, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .receipts = .{ .list = .{ .computer = idOf(api.ComputerId, computer), .since_ns = optI64(since_ns), .until_ns = optI64(until_ns), .after = null } } }, .receipts_list, struct {
        fn set(c: *api.Call, next: api.ReceiptId) void {
            c.receipts.list.after = next;
        }
    }.set);
}

pub export fn silo_receipts_get(h: SiloClient, receipt: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .receipts = .{ .get = .{ .by_id = idOf(api.ReceiptId, receipt) } } };
    return readJson(h, out, &c);
}

pub export fn silo_receipts_get_between(h: SiloClient, computer: u64, from: u64, to: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.Call = .{ .receipts = .{ .get = .{ .between = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to) } } } };
    return readJson(h, out, &c);
}

/// The receipt as the engine renders it: its text in `out`, or, given `dest_path`, written there
/// by the engine and `out` naming where.
pub export fn silo_receipts_export(h: SiloClient, receipt: u64, format: i32, include_record: bool, include_diffs: bool, dest_path: SiloStr, out: ?*SiloBuf) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    const f = std.enums.fromInt(api.ExportFormat, format) orelse return refused(.invalid_input);
    const dest = strOf(dest_path) orelse return invalidArg("dest_path");
    const dest_text: ?api.Path = if (dest.len == 0) null else api.Path.init(dest) catch |err| switch (err) {
        error.TooLong => return invalidArg("dest_path is too long"),
    };
    switch (f) {
        .bundle => if (dest_text == null) return invalidArg("a bundle needs dest_path"),
        .markdown, .jsonl => {},
    }
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.call_mutex.lock();
    defer e.call_mutex.unlock();
    const c: api.Call = .{ .receipts = .{ .@"export" = .{
        .receipt = idOf(api.ReceiptId, receipt),
        .format = f,
        .include_record = include_record,
        .include_diffs = include_diffs,
        .dest_path = dest_text,
    } } };
    const got = e.client.read(&c) catch |err| return fromError(err);
    defer got.deinit(g.gpa);
    switch (got) {
        .bytes => |text| {
            o.* = newBuf(text) catch return failCode(.out_of_memory, "out_of_memory");
            return ok();
        },
        .reply => |r| switch (r.*) {
            .refused => |code| return refused(code),
            .receipts_export => |*x| {
                o.* = jsonBuf(api.ExportResult, x) catch return failCode(.out_of_memory, "out_of_memory");
                return ok();
            },
            else => return failCode(.protocol_violation, "protocol_violation"),
        },
    }
}
