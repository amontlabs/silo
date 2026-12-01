//! Carries out each action through the Zig client (`engine-client`, as `role = .command`): it
//! builds the protocol's call from what the command line gave, reads every page of an answer
//! through the same readers as the C interface, and prints what comes back, for a person or as
//! JSON lines. A read goes through a `ReadClient`, which opens no session, and a mutating call
//! through a `Client`, which opens one: reading takes none of the sessions the engine holds.
//!
//! Most calls are built from the table (`table.zig`) by name when the command compiles: each
//! field of the call's payload takes the parameter of the same name, `X_ns` the time `X`, and a
//! page's cursor `after` starts at null. A field and its parameter that do not agree, or a
//! parameter that fills no field, does not compile. The actions whose call is more than its
//! parameters are written by hand.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const client_mod = @import("client");
const table = @import("table.zig");
const parse = @import("parse.zig");
const text = @import("text.zig");
const jsonl = @import("jsonl.zig");
const secret_input = @import("secret_input.zig");
const failure = @import("failure.zig");

const api = engine.api;
const sys = io.sys;
const Action = table.Action;
const Param = table.Param;
const Parsed = parse.Parsed;
const Failure = failure.Failure;
const Client = client_mod.Client;
const ReadClient = client_mod.ReadClient;
const Follower = client_mod.Follower;
const Projection = engine.core.projection.Projection;
const Writer = std.Io.Writer;

/// What a run of the command is given by the process it runs in, or by a test.
pub const World = struct {
    gpa: std.mem.Allocator,
    out: *Writer,
    err: *Writer,
    env: io.default_data.Env,
    darwin: bool = sys.is_darwin,
    /// Where `--value-stdin` reads, and where a secret's value is typed.
    stdin: sys.Fd = 0,
    /// The current directory, which a relative `--dest-path` is taken from.
    cwd: ?[]const u8 = null,
    /// Set when the process is asked to stop: `engine follow` ends at its next look.
    stop: ?*const std.atomic.Value(bool) = null,
    /// Set while `engine follow` runs, so that a signal asks it to stop rather than ending the
    /// process at once.
    following: ?*std.atomic.Value(bool) = null,
    /// How the client connects, and how long it tries again.
    client: client_mod.Options = .{ .role = .command },
    /// How many times `engine follow` tries again, 100 ms apart, when the engine went away.
    follow_retries: u32 = 50,
    /// The columns a row of a record line, or of a receipt, takes at most.
    width: u16 = 100,
    /// The connection `engine follow` waits on, which a signal shuts to wake it; -1 when none.
    follow_fd: ?*std.atomic.Value(sys.Fd) = null,
};

/// Every way carrying out an action can fail before it has an answer to print.
const RunError = client_mod.Error || Writer.Error || error{ Interrupted, Quit };

/// The connections of one run, each opened when the action needs it: a read client for a read,
/// a client with a session for a mutating call.
const Session = struct {
    world: *const World,
    data: []const u8,
    json: bool,
    reader: ?*ReadClient = null,
    caller: ?*Client = null,

    fn reads(self: *Session) client_mod.Error!*ReadClient {
        if (self.reader) |r| return r;
        const r = try ReadClient.open(self.world.gpa, self.data, self.world.client);
        self.reader = r;
        return r;
    }

    fn calls(self: *Session) client_mod.Error!*Client {
        if (self.caller) |c| return c;
        const c = try Client.open(self.world.gpa, self.data, self.world.client);
        self.caller = c;
        return c;
    }

    fn deinit(self: *Session) void {
        if (self.reader) |r| r.close();
        if (self.caller) |c| c.close();
    }
};

/// Carries out the action `parsed` asks for on the engine whose data is at `data`. Null when it
/// was done; else the failure, which the caller reports.
pub fn run(world: *const World, data: []const u8, parsed: *const Parsed, json: bool) error{ OutOfMemory, Interrupted, Quit }!?Failure {
    var s: Session = .{ .world = world, .data = data, .json = json };
    defer s.deinit();
    return act(&s, parsed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Interrupted => return error.Interrupted,
        error.Quit => return error.Quit,
        error.WriteFailed => return .output_failed,
        error.EngineUnreachable, error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return failure.fromClient(e),
    };
}

fn act(s: *Session, p: *const Parsed) RunError!?Failure {
    return switch (p.action) {
        .engine_snapshot => snapshot(s),
        .engine_follow => follow(s, p),
        .secrets_add => secretsAdd(s, p),
        .record_query => recordQuery(s, p),
        .receipts_get => receiptsGet(s, p),
        .receipts_export => receiptsExport(s, p),
        inline .engine_status,
        .computers_setup,
        .computers_list,
        .computers_get,
        .computers_start,
        .computers_stop,
        .computers_pause,
        .computers_resume,
        .computers_drop,
        .computers_ssh_info,
        .network_set_mode,
        .network_allow_host,
        .network_revoke_host,
        .network_list_hosts,
        .secrets_list,
        .secrets_attach,
        .secrets_detach,
        .secrets_delete,
        .checkpoints_create,
        .checkpoints_list,
        .checkpoints_restore,
        .checkpoints_fork,
        .checkpoints_diff,
        .links_list_pending,
        .links_approve,
        .links_deny,
        .ports_list,
        .ports_open,
        .ports_close,
        .record_head,
        .record_verify,
        .receipts_list,
        => |action| derived(s, action, p),
    };
}

// ---------------------------------------------------------------------------------------------
// Calls built from the table
// ---------------------------------------------------------------------------------------------

/// The type of the call of `action`: a mutating call or a read.
fn CallOf(comptime action: Action) type {
    return switch (table.halfOf(action)) {
        .mutation => api.MutationCall,
        .read => api.ReadCall,
        .follow => @compileError("engine follow is no call: it has messages of its own"),
    };
}

/// What the call of `action` carries: its case in its group.
fn PayloadOf(comptime action: Action) type {
    return @FieldType(@FieldType(CallOf(action), @tagName(table.groupOf(action))), table.nameOf(action));
}

/// The call of `action` that carries `payload`.
fn callOf(comptime action: Action, payload: *const PayloadOf(action)) CallOf(action) {
    const C = CallOf(action);
    const group = comptime @tagName(table.groupOf(action));
    const name = comptime table.nameOf(action);
    return @unionInit(C, group, @unionInit(@FieldType(C, group), name, payload.*));
}

/// The api type of each kind of id.
fn IdType(comptime id: table.Id) type {
    return switch (id) {
        .computer => api.ComputerId,
        .secret => api.SecretId,
        .checkpoint => api.CheckpointId,
        .link => api.LinkId,
        .port => api.PortId,
        .receipt => api.ReceiptId,
    };
}

/// The parameter of `action` that fills the field `field` of its payload: the one of the same
/// name, or for `X_ns` the time `X`; null for none.
fn paramFor(comptime action: Action, comptime field: []const u8) ?Param {
    for (table.specOf(action).params) |p| {
        if (std.mem.eql(u8, p.name, field)) return p;
        if (std.mem.endsWith(u8, field, "_ns") and std.mem.eql(u8, p.name, field[0 .. field.len - "_ns".len])) {
            switch (p.value) {
                .time => return p,
                .id, .text, .choice, .number, .path, .fd, .on => @compileError(field ++ " of " ++ @tagName(action) ++ " is a time, and " ++ p.name ++ " is none"),
            }
        }
    }
    return null;
}

/// Checks, when the command compiles, that the parameter `p` fills a field of type `F`: an id of
/// its kind, a text of its bound, a choice of the enum's words, a number the field holds, a flag
/// that is on or not, or a time; optional exactly when the parameter may be left out with no
/// default.
fn checkFills(comptime action: Action, comptime p: Param, comptime F: type) void {
    const where = p.name ++ " of " ++ @tagName(action);
    const optional = isOptional(F);
    const T = Unwrapped(F);
    switch (p.value) {
        .on => {},
        .id, .text, .choice, .number, .time, .path, .fd => {
            if (optional and (p.required or p.default != null)) @compileError(where ++ " is always given: its field is no optional");
            if (!optional and !p.required and p.default == null) @compileError(where ++ " may be left out: its field is an optional");
        },
    }
    if (p.most != 1) @compileError(where ++ " is a list: no field takes it by name");
    switch (p.value) {
        .id => |kind| if (T != IdType(kind)) @compileError(where ++ " is an id of a " ++ @tagName(kind) ++ ", and its field is a " ++ @typeName(T)),
        .text => |max| if (!text.isText(T) or T.capacity != max) @compileError(where ++ " is a text of another bound than its field"),
        .choice => |ws| {
            const names = std.meta.fieldNames(T);
            if (ws.len != names.len) @compileError(where ++ " is not a choice of " ++ @typeName(T));
            for (ws, names) |a, b| {
                if (!std.mem.eql(u8, a, b)) @compileError(where ++ " is not a choice of " ++ @typeName(T));
            }
        },
        .number => |r| {
            if (!isInt(T)) @compileError(where ++ " is a number, and its field is a " ++ @typeName(T));
            if (r.min < std.math.minInt(T) or r.max > std.math.maxInt(T)) @compileError(where ++ " takes numbers its field does not hold");
        },
        .time => if (T != i64) @compileError(where ++ " is a time, and its field is a " ++ @typeName(T)),
        .on => if (F != bool) @compileError(where ++ " is on or not, and its field is a " ++ @typeName(F)),
        .path, .fd => @compileError(where ++ " is filled by hand, never by name"),
    }
}

fn isOptional(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => true,
        .type, .void, .bool, .noreturn, .int, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => false,
        .undefined, .null, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => false,
    };
}

fn isInt(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => true,
        .type, .void, .bool, .noreturn, .optional, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => false,
        .undefined, .null, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => false,
    };
}

/// `T` without its optional, if it has one.
fn Unwrapped(comptime T: type) type {
    return if (isOptional(T)) @typeInfo(T).optional.child else T;
}

/// Fills `out`, the payload of `action`, from what the command line gave: each field from its
/// parameter, a page's cursor `after` with null. A field no parameter fills, or a parameter that
/// fills no field, does not compile.
fn payloadOf(comptime action: Action, p: *const Parsed, out: *PayloadOf(action)) error{TooLong}!void {
    const P = PayloadOf(action);
    const specs = comptime table.specOf(action).params;
    switch (@typeInfo(P)) {
        .void => comptime if (specs.len != 0) @compileError(@tagName(action) ++ " carries nothing, and takes parameters"),
        .@"struct" => |st| {
            comptime var filled: usize = 0;
            inline for (st.field_names, st.field_types) |field, F| {
                const param = comptime paramFor(action, field);
                if (param) |pm| {
                    comptime checkFills(action, pm, F);
                    filled += 1;
                    @field(out.*, field) = try fieldValue(action, pm, F, p);
                } else if (comptime std.mem.eql(u8, field, "after") and isOptional(F)) {
                    @field(out.*, field) = null;
                } else @compileError(field ++ " of " ++ @tagName(action) ++ " is filled by no parameter");
            }
            comptime if (filled != specs.len) @compileError("a parameter of " ++ @tagName(action) ++ " fills no field");
        },
        .type, .bool, .noreturn, .int, .float, .pointer, .array, .comptime_float, .comptime_int, .undefined, .null => @compileError("no payload is a " ++ @typeName(P)),
        .optional, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no payload is a " ++ @typeName(P)),
    }
}

/// The value of the field of type `F` the parameter `pm` fills.
fn fieldValue(comptime action: Action, comptime pm: Param, comptime F: type, p: *const Parsed) error{TooLong}!F {
    const optional = comptime isOptional(F);
    const T = Unwrapped(F);
    switch (pm.value) {
        .id => if (optional) {
            return if (p.optNumber(action, pm.name)) |n| @fromBackingInt(n) else null;
        } else return @fromBackingInt(p.number(action, pm.name)),
        .text => if (optional) {
            return if (p.optText(action, pm.name)) |t| try T.init(t) else null;
        } else return T.init(p.text(action, pm.name)),
        .choice => return p.choice(action, pm.name, T),
        .number => if (optional) {
            return if (p.optNumber(action, pm.name)) |n| @intCast(n) else null;
        } else return @intCast(p.number(action, pm.name)),
        .time => return p.optTime(action, pm.name),
        .on => return p.isOn(action, pm.name),
        .path, .fd => @compileError(pm.name ++ " is filled by hand"),
    }
}

/// An action whose call is its parameters, carried out and printed as its shape says.
fn derived(s: *Session, comptime action: Action, p: *const Parsed) RunError!?Failure {
    var payload: PayloadOf(action) = undefined;
    // The parser held each text to the bound the table gives, which `checkFills` holds to its
    // field's: a text too long is an input the engine would refuse, never sent.
    payloadOf(action, p, &payload) catch |err| switch (err) {
        error.TooLong => return notTaken(action, .invalid_input),
    };
    const c = callOf(action, &payload);
    return switch (comptime table.halfOf(action)) {
        .mutation => mutate(s, action, &c),
        .read => switch (comptime table.specOf(action).shape) {
            .one => readOne(s, action, &c),
            .rows => if (comptime @hasField(client_mod.PageOf(replyOf(action)), "next")) listPages(s, action, c) else listOne(s, action, &c),
            .accepted, .record, .follow, .export_text => @compileError(@tagName(action) ++ " is no read printed by its shape"),
        },
        .follow => @compileError("engine follow is no call"),
    };
}

/// An input the engine would refuse whatever its state, found here before anything is sent: a
/// refusal by the name the engine gives it, exit 1, as when the engine refuses it.
fn notTaken(comptime action: Action, code: api.ErrorCode) ?Failure {
    return .{ .usage = .{ .scope = .{ .group = table.groupOf(action), .action = action }, .problem = .{ .invalid = code } } };
}

/// The reply that answers an action, which the protocol names as the action.
fn replyOf(comptime action: Action) std.meta.Tag(api.ReadReply) {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        break :blk std.meta.stringToEnum(std.meta.Tag(api.ReadReply), @tagName(action)) orelse @compileError("no reply answers " ++ @tagName(action));
    };
}

/// A read answered with one value, printed whole. An action whose answer says whether a check
/// passed exits with 1 when it did not.
fn readOne(s: *Session, comptime action: Action, c: *const api.ReadCall) RunError!?Failure {
    const rc = try s.reads();
    const r = try rc.readReply(c);
    defer s.world.gpa.destroy(r);
    const v = switch (client_mod.replyAs(replyOf(action), r)) {
        .answer => |v| v,
        .refused => |code| return .{ .refused = code },
        .other => return error.ProtocolViolation,
    };
    try showOne(s, action, v);
    if (comptime table.specOf(action).passes) |field| {
        if (!@field(v.*, field)) return .check_failed;
    }
    return null;
}

fn showOne(s: *Session, comptime action: Action, v: *const table.Line(action)) RunError!void {
    const T = table.Line(action);
    if (s.json) return jsonl.line(s.world.out, T, v);
    try text.writeFields(s.world.gpa, s.world.out, T, v);
}

/// A read answered with one list, printed a row at a time.
fn listOne(s: *Session, comptime action: Action, c: *const api.ReadCall) RunError!?Failure {
    const Row = table.Line(action);
    const rc = try s.reads();
    const r = try rc.readReply(c);
    defer s.world.gpa.destroy(r);
    const list = switch (client_mod.replyAs(replyOf(action), r)) {
        .answer => |v| v,
        .refused => |code| return .{ .refused = code },
        .other => return error.ProtocolViolation,
    };
    var t: text.Table(Row) = .init(s.world.gpa);
    defer t.deinit();
    for (list.rows.constSlice()) |*row| {
        if (s.json) try jsonl.line(s.world.out, Row, row) else try t.add(row);
    }
    if (!s.json) try t.print(s.world.out, table.specOf(action).empty);
    return null;
}

/// A read answered a page at a time: every row of every page, as the C interface reads them.
fn listPages(s: *Session, comptime action: Action, first: api.ReadCall) RunError!?Failure {
    const P = client_mod.Pages(replyOf(action));
    const Row = table.Line(action);
    comptime if (P.Row != Row) @compileError("the rows of " ++ @tagName(action) ++ " are not its lines");
    var pages = P.init(try s.reads(), first);
    defer pages.deinit();
    var t: text.Table(Row) = .init(s.world.gpa);
    defer t.deinit();
    while (try pages.next()) |got| {
        const page = switch (got) {
            .ok => |pg| pg,
            .refused => |code| return .{ .refused = code },
        };
        for (page.rows.constSlice()) |*row| {
            if (s.json) try jsonl.line(s.world.out, Row, row) else try t.add(row);
        }
    }
    if (!s.json) try t.print(s.world.out, table.specOf(action).empty);
    return null;
}

/// A mutating call: what the engine accepted, or its refusal. An input its validation refuses
/// whatever its state is refused by its name before anything is sent.
fn mutate(s: *Session, comptime action: Action, c: *const api.MutationCall) RunError!?Failure {
    const cl = try s.calls();
    if (cl.refusedBeforeSending(c)) |code| return notTaken(action, code);
    const reply = try cl.call(c);
    switch (reply) {
        .refused => |code| return .{ .refused = code },
        .accepted => |*a| {
            if (s.json) try jsonl.line(s.world.out, api.Accepted, a) else try text.writeAccepted(s.world.out, a);
        },
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// Calls written by hand
// ---------------------------------------------------------------------------------------------

/// The whole state, which comes in several messages.
fn snapshot(s: *Session) RunError!?Failure {
    const got = try (try s.reads()).snapshot();
    const p = switch (got) {
        .ok => |p| p,
        .refused => |code| return .{ .refused = code },
    };
    defer s.world.gpa.destroy(p);
    try showOne(s, .engine_snapshot, p);
    return null;
}

/// `secrets add`: the value is read, sent once, and wiped, whatever happens. It is never
/// printed: what the engine accepted holds the secret's id, name and hosts. Nobody is asked for
/// a value nothing can take: the parser held the name and the hosts to the engine's rules, the
/// source is checked, and the engine is reached, before the value is asked for or read.
fn secretsAdd(s: *Session, p: *const Parsed) RunError!?Failure {
    const world = s.world;
    const name = p.text(.secrets_add, "name");
    const source: secret_input.Source = if (p.isOn(.secrets_add, "value_stdin"))
        .{ .fd = world.stdin }
    else if (p.optNumber(.secrets_add, "value_fd")) |fd|
        .{ .fd = std.math.cast(sys.Fd, fd) orelse return notTaken(.secrets_add, .invalid_input) }
    else
        .{ .prompt = world.stdin };
    // The descriptor is checked before the engine's socket is opened, which could otherwise take
    // its number.
    switch (source) {
        .prompt => |fd| if (!secret_input.isTerminal(fd)) return .not_a_terminal,
        .fd => |fd| if (!sys.isOpen(fd)) return .{ .usage = .{
            .scope = .{ .group = .secrets, .action = .secrets_add },
            .problem = if (p.optNumber(.secrets_add, "value_fd")) |n| .{ .closed_fd = n } else .closed_stdin,
        } },
    }
    const cl = try s.calls();

    var buf: secret_input.Buffer = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const value = secret_input.read(&buf, source, world.err, name) catch |err| switch (err) {
        error.Empty => return .secret_value_empty,
        error.TooLong => return .secret_value_too_long,
        error.MoreThanOneLine => return .secret_value_lines,
        error.Interrupted => return error.Interrupted,
        error.Quit => return error.Quit,
        error.NotATerminal => return .not_a_terminal,
        error.ReadFailed => return .read_failed,
        error.WriteFailed => return error.WriteFailed,
    };
    const secret_name = api.SecretName.init(name) catch |err| switch (err) {
        error.TooLong => return notTaken(.secrets_add, .invalid_input),
    };
    var payload: api.SecretAdd = .{ .name = secret_name, .allowed_hosts = .{}, .value = .{} };
    var given: [parse.most_max][]const u8 = undefined;
    for (p.texts(.secrets_add, "host", &given)) |h| {
        const allowed = api.Host.init(h) catch |err| switch (err) {
            error.TooLong => return notTaken(.secrets_add, .invalid_host),
        };
        payload.allowed_hosts.append(allowed) catch |err| switch (err) {
            // The table takes no more hosts than a secret holds.
            error.Full => return notTaken(.secrets_add, .invalid_input),
        };
    }
    var c = callOf(.secrets_add, &payload);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&c));
    // The value is copied once, into the call, which is wiped: never into a payload of its own.
    const into = &api.caseOf(api.SecretsMutation, "add", api.caseOf(api.MutationCall, "secrets", &c)).value;
    if (value.len > into.bytes.len) return .secret_value_too_long;
    @memcpy(into.bytes[0..value.len], value);
    into.len = @intCast(value.len);
    // The bytes read are wiped as soon as the call holds them, before the engine is waited on
    // (`mvp-api-v2`): the call is the one copy left, and it is wiped when this returns.
    std.crypto.secureZero(u8, &buf);
    if (cl.refusedBeforeSending(&c)) |code| return notTaken(.secrets_add, code);
    const reply = try cl.call(&c);
    switch (reply) {
        .refused => |code| return .{ .refused = code },
        .accepted => |*a| {
            if (s.json) try jsonl.line(world.out, api.Accepted, a) else try text.writeAccepted(world.out, a);
        },
    }
    return null;
}

/// `record query`: its kinds as one mask, and every page of its lines. With `--json` the lines
/// go out as the record stores them, at the record's own version.
fn recordQuery(s: *Session, p: *const Parsed) RunError!?Failure {
    var kinds: [parse.most_max]api.RecordKind = undefined;
    const chosen = p.choices(.record_query, "kind", api.RecordKind, &kinds);
    var mask: ?u64 = null;
    for (chosen) |k| mask = (mask orelse 0) | (@as(u64, 1) << @backingInt(k));
    const payload: api.RecordQuery = .{
        .computer = if (p.optNumber(.record_query, "computer")) |n| @fromBackingInt(n) else null,
        .since_ns = p.optTime(.record_query, "since"),
        .until_ns = p.optTime(.record_query, "until"),
        .kinds = mask,
        .is = p.choice(.record_query, "is", api.RecordIs),
        .limit = if (p.optNumber(.record_query, "limit")) |n| std.math.cast(u32, n) orelse return notTaken(.record_query, .invalid_input) else null,
        .after_seq = p.optNumber(.record_query, "after"),
    };
    const c = callOf(.record_query, &payload);
    var pages = client_mod.RecordPages.init(try s.reads(), c.record.query);
    defer pages.deinit();
    var printed: usize = 0;
    while (try pages.next()) |got| {
        const lines = switch (got) {
            .ok => |t| t,
            .refused => |code| return .{ .refused = code },
        };
        // With `--json`, the lines go out as the engine stores them, but for what must not
        // reach a terminal, which is escaped in their strings: the JSON means the same.
        if (s.json) {
            try io.printable.writeSafeJson(s.world.out, lines);
            continue;
        }
        var it = std.mem.splitScalar(u8, lines, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            try text.writeRecordLine(s.world.gpa, s.world.out, l, s.world.width);
            printed += 1;
        }
    }
    if (!s.json and printed == 0) try s.world.out.print("{s}\n", .{table.specOf(.record_query).empty});
    return null;
}

/// The receipt `receipts get` and `receipts export` name: by its id, or as the span between two
/// checkpoints. The parser took one form whole.
fn receiptTarget(comptime action: Action, p: *const Parsed) api.ReceiptGet {
    if (p.optNumber(action, "receipt")) |receipt| return .{ .by_id = @fromBackingInt(receipt) };
    return .{ .between = .{
        .computer = @fromBackingInt(p.optNumber(action, "computer").?),
        .from = @fromBackingInt(p.optNumber(action, "from").?),
        .to = @fromBackingInt(p.optNumber(action, "to").?),
    } };
}

/// `receipts get`: the receipt, its facts kept apart from its gaps; as text, with the note of
/// the facts it does not list, and the export that holds them, named as it was asked for.
fn receiptsGet(s: *Session, p: *const Parsed) RunError!?Failure {
    const target = receiptTarget(.receipts_get, p);
    const c = callOf(.receipts_get, &target);
    const rc = try s.reads();
    const r = try rc.readReply(&c);
    defer s.world.gpa.destroy(r);
    const v = switch (client_mod.replyAs(.receipts_get, r)) {
        .answer => |v| v,
        .refused => |code| return .{ .refused = code },
        .other => return error.ProtocolViolation,
    };
    if (s.json) try jsonl.line(s.world.out, api.Receipt, v) else try text.writeReceipt(s.world.out, v, &target, s.world.width);
    return null;
}

fn receiptsExport(s: *Session, p: *const Parsed) RunError!?Failure {
    const format = p.choice(.receipts_export, "format", api.ExportFormat);
    var path_buf: sys.PathBuf = undefined;
    const dest: ?api.Path = if (p.optText(.receipts_export, "dest_path")) |given| blk: {
        const problem: parse.Problem = switch (destPath(&path_buf, s.world.cwd, given)) {
            .ok => |path| if (api.Path.init(path)) |taken| break :blk taken else |err| switch (err) {
                error.TooLong => .path_too_long,
            },
            .no_such_dir => .{ .no_such_dir = given },
            .too_long => .path_too_long,
        };
        return .{ .usage = .{ .scope = .{ .group = .receipts, .action = .receipts_export }, .problem = problem } };
    } else null;
    switch (format) {
        // The parser held the command line to the table's needs: kept here for a caller that
        // did not.
        .bundle => if (dest == null) return .{ .usage = .{ .scope = .{ .group = .receipts, .action = .receipts_export }, .problem = .{ .needs = &table.specOf(.receipts_export).needs[0] } } },
        .markdown, .jsonl => {},
    }
    const payload: api.ReceiptExport = .{
        .target = receiptTarget(.receipts_export, p),
        .format = format,
        .include_record = p.isOn(.receipts_export, "include_record"),
        .include_diffs = p.isOn(.receipts_export, "include_diffs"),
        .dest_path = dest,
    };
    const c = callOf(.receipts_export, &payload);
    const got = try (try s.reads()).read(&c);
    defer got.deinit(s.world.gpa);
    const out = s.world.out;
    switch (got) {
        // The engine's bytes, as the C interface hands them to the app.
        .bytes => |bytes| if (s.json) try jsonl.exportText(out, bytes) else try out.writeAll(bytes),
        .reply => |r| {
            const x = switch (client_mod.replyAs(.receipts_export, r)) {
                .answer => |x| x,
                .refused => |code| return .{ .refused = code },
                .other => return error.ProtocolViolation,
            };
            const where = switch (api.tagOf(api.ExportResult, x)) {
                .written => api.caseOf(api.ExportResult, "written", x).slice(),
                // Text comes in parts, which the client puts together.
                .text => return error.ProtocolViolation,
            };
            if (s.json) try jsonl.exportWritten(out, where) else {
                try out.writeAll("The engine wrote the receipt at ");
                try text.writeEscaped(out, where);
                try out.writeAll(".\n");
            }
        },
    }
    return null;
}

/// Where an export is written, as the engine takes a path: absolute, with no `.`, `..` or
/// trailing `/`, and through no link, as `realpath` finds the directory of what `given` names,
/// from `cwd` when it is relative.
const Dest = union(enum) { ok: []const u8, no_such_dir, too_long };

fn destPath(buf: *sys.PathBuf, cwd: ?[]const u8, given: []const u8) Dest {
    var joined_buf: sys.PathBuf = undefined;
    const joined = (if (given[0] == '/')
        sys.pathZ(&joined_buf, "{s}", .{given})
    else
        sys.pathZ(&joined_buf, "{s}/{s}", .{ cwd orelse return .no_such_dir, given })) catch |err| switch (err) {
        error.NameTooLong => return .too_long,
    };
    // A trailing `/` names the directory before it.
    var path: []const u8 = joined;
    while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    const base = std.fs.path.basename(path);
    var real_buf: [sys.path_max]u8 = undefined;
    // `.` and `..` name a directory that must be there: it is found whole.
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        var whole_buf: sys.PathBuf = undefined;
        const whole = sys.pathZ(&whole_buf, "{s}", .{path}) catch |err| switch (err) {
            error.NameTooLong => return .too_long,
        };
        const real = sys.realpath(whole, &real_buf) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return .no_such_dir,
            error.NameTooLong => return .too_long,
        };
        const out = sys.pathZ(buf, "{s}", .{real}) catch |err| switch (err) {
            error.NameTooLong => return .too_long,
        };
        return .{ .ok = out };
    }
    var dir_buf: sys.PathBuf = undefined;
    const dir = sys.pathZ(&dir_buf, "{s}", .{std.fs.path.dirname(path) orelse "/"}) catch |err| switch (err) {
        error.NameTooLong => return .too_long,
    };
    const real = sys.realpath(dir, &real_buf) catch |err| switch (err) {
        error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return .no_such_dir,
        error.NameTooLong => return .too_long,
    };
    const out = sys.pathZ(buf, "{s}/{s}", .{ if (std.mem.eql(u8, real, "/")) "" else real, base }) catch |err| switch (err) {
        error.NameTooLong => return .too_long,
    };
    return .{ .ok = out };
}

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

/// The longest wait for events between two looks at whether to stop.
const look_ms: u64 = 200;

fn follow(s: *Session, p: *const Parsed) RunError!?Failure {
    const world = s.world;
    const out = world.out;
    const start = sys.tryAwakeNs() catch |err| switch (err) {
        error.ClockFailed => return .clock_failed,
    };
    const limit_ns: ?u64 = if (p.optNumber(.engine_follow, "timeout_ms")) |ms| ms * std.time.ns_per_ms else null;
    const f = try Follower.open(world.gpa, s.data, world.client);
    defer f.close();
    if (world.following) |flag| flag.store(true, .release);
    defer if (world.following) |flag| flag.store(false, .release);
    defer if (world.follow_fd) |slot| slot.store(-1, .release);
    try showState(s, f.view(), .start);
    try out.flush();
    var tries: u32 = 0;
    while (true) {
        if (world.stop) |stop| {
            if (stop.load(.acquire)) return null;
        }
        const now = sys.tryAwakeNs() catch |err| switch (err) {
            error.ClockFailed => return .clock_failed,
        };
        const elapsed = now - start;
        var wait_ms = look_ms;
        if (limit_ns) |limit| {
            if (elapsed >= limit) return null;
            wait_ms = @min(wait_ms, (limit - elapsed + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
        }
        // A signal shuts the connection waited on, so the wait ends at once.
        if (world.follow_fd) |slot| slot.store(f.waitFd() orelse -1, .release);
        const update = f.poll(@intCast(wait_ms)) catch |err| switch (err) {
            // The engine went away: it is waited for, a while, as a restart takes.
            error.EngineUnreachable => {
                tries += 1;
                if (tries > world.follow_retries) return .engine_unreachable;
                sys.sleepMs(100);
                continue;
            },
            // A follower is pinned to no history: it follows the engine into a new one, with a
            // `resync`. A failure that names one ends it all the same.
            error.VersionUnsupported, error.ProtocolViolation, error.OutcomeUnknown, error.OutOfMemory, error.SocketPathTooLong, error.Unauthenticated, error.HistoryChanged => |e| return e,
        };
        tries = 0;
        switch (update) {
            .none => continue,
            .events => for (f.applied.items) |*record| {
                if (s.json) try jsonl.followEvent(out, record) else try text.writeEvent(out, record);
            },
            .resynced => try showState(s, f.view(), .resync),
        }
        try out.flush();
    }
}

/// The whole state `engine follow` starts from: at its start, or after a `resync`.
fn showState(s: *Session, view: *const Projection, when: enum { start, resync }) RunError!void {
    const out = s.world.out;
    if (s.json) {
        switch (when) {
            .start => {},
            .resync => try jsonl.followResync(out, &.{ .history = view.history, .last_event = view.seq }),
        }
        return jsonl.followState(out, view);
    }
    switch (when) {
        .start => try text.writeFollowStart(out, view.history, view.seq),
        .resync => try text.writeResync(out, view.history, view.seq),
    }
    text.writeFields(s.world.gpa, out, Projection, view) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.OutOfMemory => return error.OutOfMemory,
    };
    try out.writeAll("\nEvents:\n");
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a destination is made absolute from the current directory, through links, with ./ ../ and /" {
    var buf: sys.PathBuf = undefined;
    var real_buf: [sys.path_max]u8 = undefined;
    const tmp = try sys.realpath("/tmp", &real_buf);
    var want_buf: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/x.md", .{tmp}), (destPath(&buf, "/", "/tmp/x.md")).ok);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/x.md", .{tmp}), (destPath(&buf, "/tmp", "./x.md")).ok);
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/out", .{tmp}), (destPath(&buf, "/tmp", "out/")).ok);
    try testing.expectEqualStrings(tmp, (destPath(&buf, "/tmp", ".")).ok);
    try testing.expectEqualStrings("/x.md", (destPath(&buf, "/tmp", "../../../x.md")).ok);
    try testing.expect(std.meta.activeTag(destPath(&buf, "/tmp", "no-such-dir-9f3/x.md")) == .no_such_dir);
    try testing.expect(std.meta.activeTag(destPath(&buf, null, "x.md")) == .no_such_dir);
    const long: [sys.path_max]u8 = @splat('d');
    try testing.expect(std.meta.activeTag(destPath(&buf, "/tmp", &long)) == .too_long);
}

test "every read the command prints whole is answered by the reply named as its action" {
    inline for (comptime std.enums.values(Action)) |action| {
        switch (comptime table.specOf(action).shape) {
            .one => switch (action) {
                .engine_snapshot => {},
                inline else => try testing.expect(client_mod.PageOf(replyOf(action)) == table.Line(action)),
            },
            .rows => try testing.expect(@FieldType(client_mod.PageOf(replyOf(action)), "rows").Item == table.Line(action)),
            .accepted, .record, .follow, .export_text => {},
        }
    }
}
