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
    /// `{"v":2,...}`, owned by the caller; `{NULL, 0}` for the other calls.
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
    /// The engine was rebuilt with another history than the one the handle opened on. The
    /// handle stays open and fails every call but a follow or a snapshot: the caller closes it
    /// with `silo_client_close` and opens a new one, which works in the new history.
    history_changed = 1011,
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

/// How many calls hold the handle `h` now, for tests: 0 for a handle the table does not hold.
pub fn callsIn(h: SiloClient) u32 {
    g.mutex.lock();
    defer g.mutex.unlock();
    const e = g.handles.get(h) orelse return 0;
    return e.refs;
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

/// The status of a failure of the library itself, with no message: for a moment when a message
/// cannot be made, the library's lock being held or the library stopped.
fn bare(code: Code) SiloStatus {
    return .{ .code = @backingInt(code), .message = empty_buf };
}

const out_of_memory = "out_of_memory";

fn noMemory() SiloStatus {
    return failCode(.out_of_memory, out_of_memory);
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

/// Every way a call of the client fails before the engine answers it.
const CallError = client_mod.Error || error{HandleClosed};

/// The status of each failure. One the engine also names keeps the engine's number.
fn fromError(err: CallError) SiloStatus {
    return switch (err) {
        error.EngineUnreachable => refused(.engine_unreachable),
        error.VersionUnsupported => refused(.version_unsupported),
        error.Unauthenticated => refused(.unauthenticated),
        error.OutcomeUnknown => refused(.outcome_unknown),
        error.ProtocolViolation => failCode(.protocol_violation, "protocol_violation"),
        error.OutOfMemory => noMemory(),
        error.SocketPathTooLong => failCode(.socket_path_too_long, "socket_path_too_long"),
        error.HandleClosed => failCode(.handle_closed, "handle_closed"),
        error.HistoryChanged => failCode(.history_changed, "history_changed"),
    };
}

/// Takes `e`'s call lock for a call. A call that waited for it behind a close fails here, before
/// it reaches the client, whose connection the close cancelled. Unlocked by the caller.
fn lockCall(e: *Entry) error{HandleClosed}!void {
    e.call_mutex.lock();
    if (@atomicLoad(bool, &e.closed, .acquire)) {
        e.call_mutex.unlock();
        return error.HandleClosed;
    }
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
        status.* = unknownHandleLocked(h);
        return null;
    };
    e.refs += 1;
    return e;
}

/// The status for a handle the table does not hold: one the library closed, or one it never
/// issued. Called with `g.mutex` held.
fn unknownHandleLocked(h: u64) SiloStatus {
    const code: Code = if (h != 0 and h < g.next_handle) .handle_closed else .invalid_handle;
    const message = newBufLocked(@tagName(code)) catch |err| switch (err) {
        error.OutOfMemory => empty_buf,
    };
    return .{ .code = @backingInt(code), .message = message };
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
    // The buffer leaves the table only once it is known to be the one handed out: a length that
    // does not match keeps it there, whole, for the free that names it right.
    const len = g.buffers.get(@intFromPtr(p)) orelse {
        g.mutex.unlock();
        return failCode(.invalid_buffer, "invalid_buffer");
    };
    if (len != @max(b.len, 1)) {
        g.mutex.unlock();
        return failCode(.invalid_buffer, "invalid_buffer");
    }
    _ = g.buffers.remove(@intFromPtr(p));
    g.gpa.free(p[0..len]);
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

    const data_copy = gpa.dupe(u8, data) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    // The C interface is how the app links the client: its calls carry the app's role.
    const client = Client.open(gpa, data_copy, .{ .role = .app }) catch |err| {
        gpa.free(data_copy);
        return fromError(err);
    };
    const e = gpa.create(Entry) catch |err| switch (err) {
        error.OutOfMemory => {
            client.close();
            gpa.free(data_copy);
            return noMemory();
        },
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
    g.handles.put(g.gpa, h, e) catch |err| switch (err) {
        error.OutOfMemory => {
            destroyEntry(e);
            return bare(.out_of_memory);
        },
    };
    g.next_handle += 1;
    o.* = h;
    return ok();
}

pub export fn silo_client_close(h: SiloClient) SiloStatus {
    g.mutex.lock();
    defer g.mutex.unlock();
    if (!g.initialized or g.shutting_down) return .{ .code = @backingInt(Code.not_initialized), .message = empty_buf };
    const kv = g.handles.fetchRemove(h) orelse return unknownHandleLocked(h);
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

/// What an accepted call returned, as the fields of `SiloAccepted`: each absent unless the call
/// names it. `details_json` is this, written out, for the calls about a secret.
const Details = struct {
    op: ?api.OperationId = null,
    computer: ?api.ComputerId = null,
    secret: ?api.SecretId = null,
    checkpoint: ?api.CheckpointId = null,
    link: ?api.LinkId = null,
    port: ?api.PortId = null,
    host_port: ?u16 = null,
    secret_name: ?api.SecretName = null,
    allowed_hosts: ?api.SecretHosts = null,
    placeholder: ?api.Placeholder = null,
};

fn detailsOf(a: *const api.Accepted) Details {
    return switch (a.*) {
        .unchanged => .{},
        .op => |op| .{ .op = op },
        .computer => |x| .{ .op = x.op, .computer = x.computer },
        .secret => |*x| .{ .secret = x.secret, .secret_name = x.name, .allowed_hosts = x.allowed_hosts },
        .attachment => |x| .{ .op = x.op, .secret = x.secret, .computer = x.computer, .placeholder = x.placeholder },
        .checkpoint => |x| .{ .op = x.op, .checkpoint = x.checkpoint },
        .link => |x| .{ .op = x.op, .link = x.link },
        .link_callback => |x| .{ .op = x.op, .link = x.link, .port = x.port, .host_port = x.host_port },
        .link_denied => |link| .{ .link = link },
        .port => |x| .{ .op = x.op, .port = x.port, .host_port = x.host_port },
    };
}

/// Whether an accepted call is about a secret, and so says what the engine holds of it.
fn aboutSecret(a: *const api.Accepted) bool {
    return switch (a.*) {
        .secret, .attachment => true,
        .unchanged, .op, .computer, .checkpoint, .link, .link_callback, .link_denied, .port => false,
    };
}

fn acceptedOf(d: *const Details) SiloAccepted {
    return .{
        .op = optId(d.op),
        .computer = optId(d.computer),
        .secret = optId(d.secret),
        .checkpoint = optId(d.checkpoint),
        .link = optId(d.link),
        .port = optId(d.port),
        .host_port = d.host_port orelse 0,
        .details_json = empty_buf,
    };
}

fn mutate(h: SiloClient, out: ?*SiloAccepted, c: *const api.MutationCall) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = std.mem.zeroes(SiloAccepted);
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const reply = e.client.call(c) catch |err| return fromError(err);
    switch (reply) {
        .accepted => |*a| {
            const details = detailsOf(a);
            o.* = acceptedOf(&details);
            if (aboutSecret(a)) {
                o.details_json = jsonBuf(Details, &details) catch |err| switch (err) {
                    error.OutOfMemory => return noMemory(),
                };
            }
            return ok();
        },
        .refused => |code| return refused(code),
    }
}

/// The version of the form of every JSON answer: the protocol's own. The record's lines keep the
/// version of the record.
const form_version: u16 = api.version;

/// Writes a reply's value as one JSON object with its version first.
fn writeVersioned(jw: *json.Stringify, comptime T: type, v: *const T) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(form_version);
    switch (@typeInfo(T)) {
        .@"struct" => try json.writeFields(jw, T, v),
        .@"union" => try json.writeUnionFields(jw, T, v),
        .void, .bool, .int, .@"enum", .optional, .array, .pointer, .float => {
            try jw.objectField("value");
            try json.write(jw, T, v);
        },
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set => @compileError("no reply holds a " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no reply holds a " ++ @typeName(T)),
    }
    try jw.endObject();
}

fn jsonBuf(comptime T: type, v: *const T) error{OutOfMemory}!SiloBuf {
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    writeVersioned(&jw, T, v) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed => return error.OutOfMemory,
    };
    return newBuf(aw.written());
}

/// Hands `v` to the caller as JSON.
fn handOut(o: *SiloBuf, comptime T: type, v: *const T) SiloStatus {
    o.* = jsonBuf(T, v) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return ok();
}

/// Hands `text` to the caller as it is.
fn handOutText(o: *SiloBuf, text: []const u8) SiloStatus {
    o.* = newBuf(text) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    return ok();
}

/// A read answered with one reply, handed out as the JSON of the reply's value.
fn readJson(h: SiloClient, out: ?*SiloBuf, c: *const api.ReadCall) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const r = e.client.readReply(c) catch |err| return fromError(err);
    defer g.gpa.destroy(r);
    // The reply's case is read apart, so the reply is never copied onto the caller's stack.
    return switch (api.tagOf(api.ReadReply, r)) {
        .refused => refused(api.caseOf(api.ReadReply, "refused", r).*),
        inline .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .secrets_list => |tag| replyOut(o, r, tag),
        inline .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_head => |tag| replyOut(o, r, tag),
        inline .record_verify, .receipts_list, .receipts_get, .receipts_export => |tag| replyOut(o, r, tag),
    };
}

/// Hands the value of the reply `r`, of case `tag`, to the caller as JSON.
fn replyOut(o: *SiloBuf, r: *api.ReadReply, comptime tag: std.meta.Tag(api.ReadReply)) SiloStatus {
    return handOut(o, @FieldType(api.ReadReply, @tagName(tag)), api.caseOf(api.ReadReply, @tagName(tag), r));
}

/// The most pages one paged read takes. Each page is also held to be a step past the one
/// before, so the pages end; this bounds an engine that would hand out pages for ever.
const pages_max = 1 << 16;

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

/// What a paged read's reply holds: the page of the reply `tag` names, or the status that stops
/// the read.
fn Paged(comptime tag: std.meta.Tag(api.ReadReply)) type {
    return union(enum) { page: *@FieldType(api.ReadReply, @tagName(tag)), stop: SiloStatus };
}

/// The page a paged read's reply holds, when the reply is the one `tag` names. The engine's
/// refusal stops the read with its code, and any other reply with `protocol_violation`.
fn pageOf(comptime tag: std.meta.Tag(api.ReadReply), r: *api.ReadReply) Paged(tag) {
    return switch (api.tagOf(api.ReadReply, r)) {
        .refused => .{ .stop = refused(api.caseOf(api.ReadReply, "refused", r).*) },
        inline .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts, .secrets_list => |got| if (comptime got == tag) .{ .page = api.caseOf(api.ReadReply, @tagName(tag), r) } else violation(tag),
        inline .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list, .record_query, .record_head => |got| if (comptime got == tag) .{ .page = api.caseOf(api.ReadReply, @tagName(tag), r) } else violation(tag),
        inline .record_verify, .receipts_list, .receipts_get, .receipts_export => |got| if (comptime got == tag) .{ .page = api.caseOf(api.ReadReply, @tagName(tag), r) } else violation(tag),
    };
}

/// A reply that is not the one a read asked for. Its message is made only here: a page that is
/// the one asked for makes none.
fn violation(comptime tag: std.meta.Tag(api.ReadReply)) Paged(tag) {
    return .{ .stop = failCode(.protocol_violation, "protocol_violation") };
}

/// Writes every page of a paged read as `{"v":2,"rows":[...]}`. Returns the status to hand
/// back when the engine or the protocol stops the read, null once every page is written.
fn writeAllRows(client: *Client, jw: *json.Stringify, first: api.ReadCall, comptime tag: std.meta.Tag(api.ReadReply), comptime setAfter: anytype) json.Error!?SiloStatus {
    const Page = @FieldType(api.ReadReply, @tagName(tag));
    const Row = @FieldType(Page, "rows").Item;
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(form_version);
    try jw.objectField("rows");
    try jw.beginArray();
    var c = first;
    var pages: usize = 0;
    var last: ?u64 = null;
    while (true) : (pages += 1) {
        if (pages == pages_max) return failCode(.protocol_violation, "protocol_violation");
        const r = client.readReply(&c) catch |err| return fromError(err);
        defer g.gpa.destroy(r);
        const page = switch (pageOf(tag, r)) {
            .page => |p| p,
            .stop => |status| return status,
        };
        for (page.rows.constSlice()) |*row| try json.write(jw, Row, row);
        const next = page.next orelse break;
        // A page that does not move past the one before would be asked for again for ever.
        const position = positionOf(next);
        if (last) |before| {
            if (position <= before) return failCode(.protocol_violation, "protocol_violation");
        }
        last = position;
        setAfter(&c, next);
    }
    try jw.endArray();
    try jw.endObject();
    return null;
}

/// A paged read, every page of it, handed out as `{"v":2,"rows":[...]}`. `setAfter` puts the
/// page's `next` into the call for the page after.
fn readAllRows(h: SiloClient, out: ?*SiloBuf, first: api.ReadCall, comptime tag: std.meta.Tag(api.ReadReply), comptime setAfter: anytype) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    var aw: std.Io.Writer.Allocating = .init(g.gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer };
    const stopped = writeAllRows(e.client, &jw, first, tag, setAfter) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed => return noMemory(),
    };
    if (stopped) |status| return status;
    return handOutText(o, aw.written());
}

fn nameOf(s: SiloStr) ?api.ComputerName {
    return api.ComputerName.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

fn modeOf(raw: i32) ?api.NetworkMode {
    return std.enums.fromInt(api.NetworkMode, raw);
}

// engine ---------------------------------------------------------------------------------------

pub export fn silo_engine_status(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .engine = .status };
    return readJson(h, out, &c);
}

/// The follower of `e`, made at once if it has none: it reads the whole state and follows from
/// its number. Called with `e.follow_mutex` held.
fn followerOf(e: *Entry) (client_mod.Error || error{HandleClosed})!struct { f: *Follower, made: bool } {
    if (e.follower) |f| return .{ .f = f, .made = false };
    if (@atomicLoad(bool, &e.closed, .acquire)) return error.HandleClosed;
    const f = Follower.open(g.gpa, e.data, .{ .role = .app }) catch |err| {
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
/// `silo_engine_follow` then hands out is every event after it. It is always a state the engine
/// had: the follower never shows part of an input, even after one it could not apply.
pub export fn silo_engine_snapshot(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.follow_mutex.lock();
    defer e.follow_mutex.unlock();
    if (@atomicLoad(bool, &e.closed, .acquire)) return failCode(.handle_closed, "handle_closed");
    const got = followerOf(e) catch |err| return fromError(err);
    o.* = jsonBuf(client_mod.Projection, got.f.view()) catch |err| switch (err) {
        error.OutOfMemory => return noMemory(),
    };
    // The caller now holds this state: nothing it was not handed is owed. If the follower can
    // no longer follow from it, its next poll starts again and the follow says `RESYNC`.
    e.owes_resync = false;
    return ok();
}

pub export fn silo_engine_follow(h: SiloClient, timeout_ms: i32, out: ?*SiloFollow) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = .{ .kind = follow_none, .history_hi = 0, .history_lo = 0, .seq = 0, .events = 0, .events_json = empty_buf };
    // -1 waits for ever; a time below it is none a wait can have.
    if (timeout_ms < -1) return invalidArg("timeout_ms is below -1");
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    e.wait_mutex.lock();
    defer e.wait_mutex.unlock();

    // The wait for the engine runs without the follower's lock, so a snapshot, or a close on
    // another thread, is never held up by it.
    e.follow_mutex.lock();
    if (@atomicLoad(bool, &e.closed, .acquire)) {
        e.follow_mutex.unlock();
        return failCode(.handle_closed, "handle_closed");
    }
    const got = followerOf(e) catch |err| {
        e.follow_mutex.unlock();
        return fromError(err);
    };
    const fd = got.f.waitFd();
    e.follow_mutex.unlock();
    if (!got.made) {
        if (fd) |wfd| {
            // What the wait found is read below by the follower's own poll, which finds a
            // connection that cannot be waited on broken and starts again from the whole state.
            _ = io.socket.pollReadable(wfd, timeout_ms) catch |err| switch (err) {
                error.PollFailed => false,
                // Refused above: nothing is waited for.
                error.InvalidTimeout => false,
            };
        }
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
    const history: u128 = @backingInt(f.view().history);
    o.history_hi = @intCast(history >> 64);
    o.history_lo = @truncate(history);
    o.seq = @backingInt(f.view().seq);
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
            o.events_json = buf catch |err| switch (err) {
                // The events were applied and cannot be handed out: the caller is told to read
                // the whole state again, never left without them.
                error.WriteFailed, error.OutOfMemory => {
                    e.owes_resync = true;
                    o.kind = follow_resync;
                    return ok();
                },
            };
            o.kind = follow_events;
            o.events = @intCast(n);
        },
    }
    return ok();
}

/// `{"v":2,"events":[...]}`.
fn writeRecords(jw: *json.Stringify, records: []const api.EventRecord) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(form_version);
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
    const c: api.MutationCall = .{ .computers = .{ .setup = .{ .name = n, .network_mode = m } } };
    return mutate(h, out, &c);
}

pub export fn silo_computers_list(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .computers = .list };
    return readJson(h, out, &c);
}

pub export fn silo_computers_get(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .computers = .{ .get = .{ .computer = idOf(api.ComputerId, computer) } } };
    return readJson(h, out, &c);
}

fn computerCall(h: SiloClient, out: ?*SiloAccepted, comptime action: std.meta.Tag(api.ComputersMutation), computer: u64) SiloStatus {
    const c: api.MutationCall = .{ .computers = @unionInit(api.ComputersMutation, @tagName(action), .{ .computer = idOf(api.ComputerId, computer) }) };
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
    const c: api.ReadCall = .{ .computers = .{ .ssh_info = .{ .computer = idOf(api.ComputerId, computer) } } };
    return readJson(h, out, &c);
}

// network --------------------------------------------------------------------------------------

pub export fn silo_network_set_mode(h: SiloClient, computer: u64, mode: i32, out: ?*SiloAccepted) SiloStatus {
    const m = modeOf(mode) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .network = .{ .set_mode = .{ .computer = idOf(api.ComputerId, computer), .mode = m } } };
    return mutate(h, out, &c);
}

fn hostOf(s: SiloStr) ?api.Host {
    return api.Host.init(strOf(s) orelse return null) catch |err| switch (err) {
        error.TooLong => null,
    };
}

pub export fn silo_network_allow_host(h: SiloClient, computer: u64, host: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.MutationCall = .{ .network = .{ .allow_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn silo_network_revoke_host(h: SiloClient, computer: u64, host: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const hv = hostOf(host) orelse return refused(.invalid_host);
    const c: api.MutationCall = .{ .network = .{ .revoke_host = .{ .computer = idOf(api.ComputerId, computer), .host = hv } } };
    return mutate(h, out, &c);
}

pub export fn silo_network_list_hosts(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .network = .{ .list_hosts = .{ .computer = idOf(api.ComputerId, computer) } } };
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
    // The caller's copy of the value is wiped, whatever happens: as soon as it
    // has been copied into the call, or on any early return before that.
    var none: [0]u8 = .{};
    const given: []u8 = if (value) |v| v[0..value_len] else &none;
    var caller_wiped = false;
    defer if (!caller_wiped) std.crypto.secureZero(u8, given);
    if (value == null and value_len != 0) return invalidArg("value");
    if (given.len > api.SecretValue.capacity) return refused(.invalid_input);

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
    var c: api.MutationCall = .{ .secrets = .{ .add = .{ .name = n, .allowed_hosts = hosts, .value = .{} } } };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&c));
    // The value goes from the caller's bytes straight into the call, which is wiped: no other
    // copy of it is made on the way.
    const slot = &api.caseOf(api.SecretsMutation, "add", api.caseOf(api.MutationCall, "secrets", &c)).value;
    @memcpy(slot.bytes[0..given.len], given);
    slot.len = @intCast(given.len);
    std.crypto.secureZero(u8, given);
    caller_wiped = true;
    return mutate(h, out, &c);
}

pub export fn silo_secrets_list(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .secrets = .{ .list = .{ .after = null } } }, .secrets_list, struct {
        fn set(c: *api.ReadCall, next: api.SecretId) void {
            c.secrets.list.after = next;
        }
    }.set);
}

pub export fn silo_secrets_attach(h: SiloClient, secret: u64, computer: u64, env_var: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const ev = api.EnvVar.init(strOf(env_var) orelse return invalidArg("env_var")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    const c: api.MutationCall = .{ .secrets = .{ .attach = .{ .secret = idOf(api.SecretId, secret), .computer = idOf(api.ComputerId, computer), .env_var = ev } } };
    return mutate(h, out, &c);
}

pub export fn silo_secrets_detach(h: SiloClient, secret: u64, computer: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.MutationCall = .{ .secrets = .{ .detach = .{ .secret = idOf(api.SecretId, secret), .computer = idOf(api.ComputerId, computer) } } };
    return mutate(h, out, &c);
}

pub export fn silo_secrets_delete(h: SiloClient, secret: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.MutationCall = .{ .secrets = .{ .delete = .{ .secret = idOf(api.SecretId, secret) } } };
    return mutate(h, out, &c);
}

// checkpoints ----------------------------------------------------------------------------------

pub export fn silo_checkpoints_create(h: SiloClient, computer: u64, label: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const l: ?api.Label = if (label.ptr == null and label.len == 0) null else api.Label.init(strOf(label) orelse return invalidArg("label")) catch |err| switch (err) {
        error.TooLong => return refused(.invalid_input),
    };
    const c: api.MutationCall = .{ .checkpoints = .{ .create = .{ .computer = idOf(api.ComputerId, computer), .label = l } } };
    return mutate(h, out, &c);
}

pub export fn silo_checkpoints_list(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .checkpoints = .{ .list = .{ .computer = idOf(api.ComputerId, computer), .after = null } } }, .checkpoints_list, struct {
        fn set(c: *api.ReadCall, next: api.CheckpointId) void {
            c.checkpoints.list.after = next;
        }
    }.set);
}

pub export fn silo_checkpoints_restore(h: SiloClient, computer: u64, checkpoint: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.MutationCall = .{ .checkpoints = .{ .restore = .{ .computer = idOf(api.ComputerId, computer), .checkpoint = idOf(api.CheckpointId, checkpoint) } } };
    return mutate(h, out, &c);
}

pub export fn silo_checkpoints_fork(h: SiloClient, computer: u64, checkpoint: u64, name: SiloStr, out: ?*SiloAccepted) SiloStatus {
    const n = nameOf(name) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .checkpoints = .{ .fork = .{ .computer = idOf(api.ComputerId, computer), .checkpoint = idOf(api.CheckpointId, checkpoint), .name = n } } };
    return mutate(h, out, &c);
}

pub export fn silo_checkpoints_diff(h: SiloClient, computer: u64, from: u64, to: u64, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .checkpoints = .{ .diff = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to), .after = null } } }, .checkpoints_diff, struct {
        fn set(c: *api.ReadCall, next: u32) void {
            c.checkpoints.diff.after = next;
        }
    }.set);
}

// links ----------------------------------------------------------------------------------------

pub export fn silo_links_list_pending(h: SiloClient, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .links = .{ .list_pending = .{ .after = null } } }, .links_list_pending, struct {
        fn set(c: *api.ReadCall, next: api.LinkId) void {
            c.links.list_pending.after = next;
        }
    }.set);
}

pub export fn silo_links_approve(h: SiloClient, link: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.MutationCall = .{ .links = .{ .approve = .{ .link = idOf(api.LinkId, link) } } };
    return mutate(h, out, &c);
}

pub export fn silo_links_deny(h: SiloClient, link: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.MutationCall = .{ .links = .{ .deny = .{ .link = idOf(api.LinkId, link) } } };
    return mutate(h, out, &c);
}

// ports ----------------------------------------------------------------------------------------

pub export fn silo_ports_list(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const filter: ?api.ComputerId = if (computer == 0) null else idOf(api.ComputerId, computer);
    const c: api.ReadCall = .{ .ports = .{ .list = .{ .computer = filter } } };
    return readJson(h, out, &c);
}

pub export fn silo_ports_open(h: SiloClient, computer: u64, guest_port: u16, kind: i32, out: ?*SiloAccepted) SiloStatus {
    const k = std.enums.fromInt(api.PortKind, kind) orelse return refused(.invalid_input);
    const c: api.MutationCall = .{ .ports = .{ .open = .{ .computer = idOf(api.ComputerId, computer), .guest_port = guest_port, .kind = k } } };
    return mutate(h, out, &c);
}

pub export fn silo_ports_close(h: SiloClient, port: u64, out: ?*SiloAccepted) SiloStatus {
    const c: api.MutationCall = .{ .ports = .{ .close = .{ .port = idOf(api.PortId, port) } } };
    return mutate(h, out, &c);
}

// record ---------------------------------------------------------------------------------------

/// The record a call names: a computer's, or the engine's own for 0.
fn recordOf(computer: u64) ?api.ComputerId {
    return if (computer == 0) null else idOf(api.ComputerId, computer);
}

fn optI64(v: SiloOptI64) ?i64 {
    return if (v.present) v.value else null;
}

/// Every matching line, page after page, as JSON lines. A limit of 0 is asked of the engine
/// like any other: it answers with no line, and still names a computer it does not hold or a
/// record that does not read.
pub export fn silo_record_query(h: SiloClient, computer: u64, since_ns: SiloOptI64, until_ns: SiloOptI64, kinds: SiloOptU64, is: i32, limit: SiloOptU32, out: ?*SiloBuf) SiloStatus {
    const o = out orelse return invalidArg("out is NULL");
    o.* = empty_buf;
    var st: SiloStatus = undefined;
    const e = acquire(h, &st) orelse return st;
    defer release(e);
    const which = std.enums.fromInt(api.RecordIs, is) orelse return refused(.invalid_input);
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(g.gpa);
    var c: api.ReadCall = .{ .record = .{ .query = .{
        .computer = recordOf(computer),
        .since_ns = optI64(since_ns),
        .until_ns = optI64(until_ns),
        .kinds = if (kinds.present) kinds.value else null,
        .is = which,
        .limit = if (limit.present) limit.value else null,
        .after_seq = null,
    } } };
    var lines: u64 = 0;
    var pages: usize = 0;
    while (true) : (pages += 1) {
        if (pages == pages_max) return failCode(.protocol_violation, "protocol_violation");
        const r = e.client.readReply(&c) catch |err| return fromError(err);
        defer g.gpa.destroy(r);
        const page = switch (pageOf(.record_query, r)) {
            .page => |p| p,
            .stop => |status| return status,
        };
        text.appendSlice(g.gpa, page.lines.slice()) catch |err| switch (err) {
            error.OutOfMemory => return noMemory(),
        };
        lines += std.mem.count(u8, page.lines.slice(), "\n");
        const next = page.next_seq orelse break;
        if (limit.present and lines >= limit.value) break;
        // A page that does not move past the one before would be asked for again for ever.
        if (c.record.query.after_seq) |before| {
            if (next <= before) return failCode(.protocol_violation, "protocol_violation");
        }
        c.record.query.after_seq = next;
        if (limit.present) c.record.query.limit = limit.value - @as(u32, @intCast(lines));
    }
    return handOutText(o, text.items);
}

pub export fn silo_record_head(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .record = .{ .head = .{ .computer = recordOf(computer) } } };
    return readJson(h, out, &c);
}

pub export fn silo_record_verify(h: SiloClient, computer: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .record = .{ .verify = .{ .computer = recordOf(computer) } } };
    return readJson(h, out, &c);
}

// receipts -------------------------------------------------------------------------------------

pub export fn silo_receipts_list(h: SiloClient, computer: u64, since_ns: SiloOptI64, until_ns: SiloOptI64, out: ?*SiloBuf) SiloStatus {
    return readAllRows(h, out, .{ .receipts = .{ .list = .{ .computer = idOf(api.ComputerId, computer), .since_ns = optI64(since_ns), .until_ns = optI64(until_ns), .after = null } } }, .receipts_list, struct {
        fn set(c: *api.ReadCall, next: api.ReceiptId) void {
            c.receipts.list.after = next;
        }
    }.set);
}

pub export fn silo_receipts_get(h: SiloClient, receipt: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .receipts = .{ .get = .{ .by_id = idOf(api.ReceiptId, receipt) } } };
    return readJson(h, out, &c);
}

pub export fn silo_receipts_get_between(h: SiloClient, computer: u64, from: u64, to: u64, out: ?*SiloBuf) SiloStatus {
    const c: api.ReadCall = .{ .receipts = .{ .get = .{ .between = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to) } } } };
    return readJson(h, out, &c);
}

/// The receipt as the engine renders it: its text in `out`, or, given `dest_path`, written there
/// by the engine and `out` naming where.
pub export fn silo_receipts_export(h: SiloClient, receipt: u64, format: i32, include_record: bool, include_diffs: bool, dest_path: SiloStr, out: ?*SiloBuf) SiloStatus {
    return exportReceipt(h, .{ .by_id = idOf(api.ReceiptId, receipt) }, format, include_record, include_diffs, dest_path, out);
}

/// `silo_receipts_export` of the span `silo_receipts_get_between` reads.
pub export fn silo_receipts_export_between(h: SiloClient, computer: u64, from: u64, to: u64, format: i32, include_record: bool, include_diffs: bool, dest_path: SiloStr, out: ?*SiloBuf) SiloStatus {
    return exportReceipt(h, .{ .between = .{ .computer = idOf(api.ComputerId, computer), .from = idOf(api.CheckpointId, from), .to = idOf(api.CheckpointId, to) } }, format, include_record, include_diffs, dest_path, out);
}

fn exportReceipt(h: SiloClient, target: api.ReceiptGet, format: i32, include_record: bool, include_diffs: bool, dest_path: SiloStr, out: ?*SiloBuf) SiloStatus {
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
    lockCall(e) catch |err| return fromError(err);
    defer e.call_mutex.unlock();
    const c: api.ReadCall = .{ .receipts = .{ .@"export" = .{
        .target = target,
        .format = f,
        .include_record = include_record,
        .include_diffs = include_diffs,
        .dest_path = dest_text,
    } } };
    const got = e.client.read(&c) catch |err| return fromError(err);
    defer got.deinit(g.gpa);
    switch (got) {
        .bytes => |text| return handOutText(o, text),
        .reply => |r| switch (api.tagOf(api.ReadReply, r)) {
            .refused => return refused(api.caseOf(api.ReadReply, "refused", r).*),
            .receipts_export => return handOut(o, api.ExportResult, api.caseOf(api.ReadReply, "receipts_export", r)),
            // No other reply answers an export.
            .engine_status, .computers_list, .computers_get, .computers_ssh_info, .network_list_hosts => return failCode(.protocol_violation, "protocol_violation"),
            .secrets_list, .checkpoints_list, .checkpoints_diff, .links_list_pending, .ports_list => return failCode(.protocol_violation, "protocol_violation"),
            .record_query, .record_head, .record_verify, .receipts_list, .receipts_get => return failCode(.protocol_violation, "protocol_violation"),
        },
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// The forms this file never uses to take a failure or a case without naming it.
const unnamed_forms = [_][]const u8{ "catch " ++ "{}", "catch " ++ "unreachable", "else " ++ "=>" };

test "every failure caught and every case read in this file is named" {
    const source = @embedFile("c.zig");
    for (unnamed_forms) |form| {
        if (std.mem.indexOf(u8, source, form)) |at| {
            std.debug.print("c.zig: `{s}` at line {d}\n", .{ form, std.mem.count(u8, source[0..at], "\n") + 1 });
            return error.TestUnexpectedResult;
        }
    }
}

fn beginForTest() !void {
    useAllocator(testing.allocator);
    try testing.expectEqual(@as(i32, 0), silo_client_init().code);
}

fn endForTest() !void {
    try testing.expectEqual(@as(i32, 0), silo_client_deinit().code);
    useAllocator(null);
}

test "every failure of the client has its own code" {
    try beginForTest();
    const cases = [_]struct { err: CallError, code: i32 }{
        .{ .err = error.EngineUnreachable, .code = @backingInt(api.ErrorCode.engine_unreachable) },
        .{ .err = error.VersionUnsupported, .code = @backingInt(api.ErrorCode.version_unsupported) },
        .{ .err = error.Unauthenticated, .code = @backingInt(api.ErrorCode.unauthenticated) },
        .{ .err = error.OutcomeUnknown, .code = @backingInt(api.ErrorCode.outcome_unknown) },
        .{ .err = error.ProtocolViolation, .code = @backingInt(Code.protocol_violation) },
        .{ .err = error.OutOfMemory, .code = @backingInt(Code.out_of_memory) },
        .{ .err = error.SocketPathTooLong, .code = @backingInt(Code.socket_path_too_long) },
        .{ .err = error.HandleClosed, .code = @backingInt(Code.handle_closed) },
        .{ .err = error.HistoryChanged, .code = @backingInt(Code.history_changed) },
    };
    // Every failure a call can end with is one of the cases.
    try testing.expectEqual(@typeInfo(CallError).error_set.error_names.?.len, cases.len);
    for (cases) |case| {
        var st = fromError(case.err);
        defer _ = silo_buf_free(&st.message);
        if (st.code != case.code) {
            std.debug.print("{s} is reported as code {d}, not {d}\n", .{ @errorName(case.err), st.code, case.code });
            return error.TestUnexpectedResult;
        }
        // Its message is its name, as the header's `SILO_` name spells it.
        try testing.expect(st.message.len > 0);
    }
    try endForTest();
}

test "an accepted reply fills the fields its call names, and no other" {
    const id = struct {
        fn of(comptime Id: type, n: u64) Id {
            return @fromBackingInt(n);
        }
    }.of;
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const Case = struct { accepted: api.Accepted, c: SiloAccepted, about_secret: bool };
    const none: SiloAccepted = .{ .op = 0, .computer = 0, .secret = 0, .checkpoint = 0, .link = 0, .port = 0, .host_port = 0, .details_json = empty_buf };
    var with: SiloAccepted = none;
    const cases = [_]Case{
        .{ .accepted = .unchanged, .c = none, .about_secret = false },
        .{ .accepted = .{ .op = id(api.OperationId, 7) }, .c = blk: {
            with = none;
            with.op = 7;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .computer = .{ .op = id(api.OperationId, 7), .computer = id(api.ComputerId, 2) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.computer = 2;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .secret = .{ .secret = id(api.SecretId, 3), .name = try api.SecretName.init("github"), .allowed_hosts = hosts } }, .c = blk: {
            with = none;
            with.secret = 3;
            break :blk with;
        }, .about_secret = true },
        .{ .accepted = .{ .attachment = .{ .op = id(api.OperationId, 7), .secret = id(api.SecretId, 3), .computer = id(api.ComputerId, 2), .placeholder = api.placeholder(id(api.SecretId, 3)) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.secret = 3;
            with.computer = 2;
            break :blk with;
        }, .about_secret = true },
        .{ .accepted = .{ .checkpoint = .{ .op = id(api.OperationId, 7), .checkpoint = id(api.CheckpointId, 4) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.checkpoint = 4;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .link = .{ .op = id(api.OperationId, 7), .link = id(api.LinkId, 5) } }, .c = blk: {
            with = none;
            with.op = 7;
            with.link = 5;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .link_callback = .{ .op = id(api.OperationId, 7), .link = id(api.LinkId, 5), .port = id(api.PortId, 6), .host_port = 50946 } }, .c = blk: {
            with = none;
            with.op = 7;
            with.link = 5;
            with.port = 6;
            with.host_port = 50946;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .link_denied = id(api.LinkId, 5) }, .c = blk: {
            with = none;
            with.link = 5;
            break :blk with;
        }, .about_secret = false },
        .{ .accepted = .{ .port = .{ .op = id(api.OperationId, 7), .port = id(api.PortId, 6), .host_port = 49152 } }, .c = blk: {
            with = none;
            with.op = 7;
            with.port = 6;
            with.host_port = 49152;
            break :blk with;
        }, .about_secret = false },
    };
    // One case for each shape of an accepted reply.
    try testing.expectEqual(@typeInfo(api.Accepted).@"union".field_names.len, cases.len);
    for (&cases, 0..) |*case, i| {
        try testing.expectEqual(i, @as(usize, @backingInt(std.meta.activeTag(case.accepted))) - 1);
        const details = detailsOf(&case.accepted);
        try testing.expectEqualDeep(case.c, acceptedOf(&details));
        try testing.expectEqual(case.about_secret, aboutSecret(&case.accepted));
    }

    // What `details_json` says of a secret, in the form its first callers read.
    try beginForTest();
    const details = detailsOf(&cases[3].accepted);
    var buf = try jsonBuf(Details, &details);
    try testing.expectEqualStrings(
        "{\"v\":2,\"op\":null,\"computer\":null,\"secret\":3,\"checkpoint\":null,\"link\":null,\"port\":null,\"host_port\":null,\"secret_name\":\"github\",\"allowed_hosts\":[\"api.github.com\"],\"placeholder\":null}",
        buf.ptr.?[0..buf.len],
    );
    try testing.expectEqual(@as(i32, 0), silo_buf_free(&buf).code);
    try endForTest();
}

test "a buffer freed with another length stays whole, and is freed once named right" {
    try beginForTest();
    var buf = try newBuf("abc");
    var wrong: SiloBuf = .{ .ptr = buf.ptr, .len = 2 };
    var st = silo_buf_free(&wrong);
    try testing.expectEqual(@as(i32, @backingInt(Code.invalid_buffer)), st.code);
    try testing.expectEqual(@as(i32, 0), silo_buf_free(&st.message).code);
    try testing.expectEqual(@as(usize, 1), liveBuffers());
    try testing.expectEqualStrings("abc", buf.ptr.?[0..buf.len]);
    try testing.expectEqual(@as(i32, 0), silo_buf_free(&buf).code);
    try testing.expectEqual(@as(usize, 0), liveBuffers());
    try endForTest();
}

test "a paged read's position is the number of its id, or itself" {
    try testing.expectEqual(@as(u64, 9), positionOf(@as(api.CheckpointId, @fromBackingInt(9))));
    try testing.expectEqual(@as(u64, 4), positionOf(@as(u32, 4)));
}
