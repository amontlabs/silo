//! The core (`engine-shape`): it decides and touches nothing. `apply` takes the state and one
//! validated input, changes the state, and puts out numbered events, effects for the drivers and
//! at most one answer. It reads no clock, no file and no socket, starts no thread and allocates
//! nothing (`tigerstyle-by-place`).

const std = @import("std");
const api = @import("../protocol/api.zig");
const checked = @import("checked.zig");
const state_mod = @import("state.zig");
const sessions = @import("sessions.zig");

pub const ids = @import("ids.zig");
pub const limits = @import("limits.zig");
pub const input = @import("input.zig");
pub const events = @import("events.zig");
pub const effects = @import("effects.zig");
pub const moves = @import("moves.zig");
pub const projection = @import("projection.zig");
pub const invariants = @import("invariants.zig");
pub const codec = @import("codec.zig");
pub const planted = @import("planted.zig");
pub const meta = @import("meta.zig");

pub const State = state_mod.State;
pub const Operation = state_mod.Operation;
pub const Work = state_mod.Work;
pub const Touch = state_mod.Touch;
pub const Input = input.Input;
pub const Planted = planted.Planted;
pub const EffectRow = effects.EffectRow;
pub const Effect = effects.Effect;

/// The engine has to stop: a counter of ids or event numbers would overflow. The state is not to
/// be used after this; the engine stops and starts again from its log.
pub const Error = error{CountersExhausted};

pub const Answer = union(enum) {
    registered: ids.SessionId,
    reply: api.Reply,
};

/// The numbers of the events one input put out, from `first` to `last`.
pub const EventRange = struct { first: u64, last: u64 };

pub const Outputs = struct {
    /// Whether the input changed the state. Only such an input is written to the log.
    changed: bool = false,
    /// The events this input put out; null when it put out none.
    events: ?EventRange = null,
    effects: api.List(EffectRow, limits.effects_per_input_max) = .{},
    answer: ?Answer = null,
    /// The awake time at which the core wants the clock as an input, when it waits for one.
    deadline_awake_ns: ?u64 = null,
};

pub fn apply(state: *State, in: *const Input, out: *Outputs) Error!void {
    return applyPlanted(.none, state, in, out);
}

pub fn applyPlanted(comptime p: Planted, state: *State, in: *const Input, out: *Outputs) Error!void {
    out.* = .{};
    var ctx: Ctx = .{
        .state = state,
        .out = out,
        .input_seq = try count(state.last_input),
    };
    switch (in.body) {
        .register => |r| try register(&ctx, r),
        .request => |*r| try request(p, &ctx, r),
        .driver => |r| try driverResult(&ctx, r),
        .observation => |*o| try observation(&ctx, o),
        .clock => |c| try clock(&ctx, c),
    }
    if (out.changed) {
        state.last_input = ctx.input_seq;
        if (out.events != null) state.ring.markEnd();
    }
    out.deadline_awake_ns = deadline(state);
}

/// When the core next needs the clock: now, if links are already due, or when the next one is.
fn deadline(state: *const State) ?u64 {
    var next: ?u64 = null;
    for (state.links.constSlice()) |*link| {
        const due = checked.addClamped(link.requested_awake_ns, limits.link_ttl_ns);
        next = if (next) |n| @min(n, due) else due;
    }
    const n = next orelse return null;
    return @max(n, state.awake_ns);
}

const Ctx = struct {
    state: *State,
    out: *Outputs,
    input_seq: u64,
};

fn count(value: u64) Error!u64 {
    return checked.add(u64, value, 1) catch |err| switch (err) {
        error.Overflow => error.CountersExhausted,
    };
}

fn nextId(comptime Id: type, counter: *u64) Error!Id {
    const id = counter.*;
    counter.* = try count(id);
    return ids.make(Id, id);
}

fn emit(ctx: *Ctx, event: api.Event) Error!void {
    const seq = ctx.state.ring.append(&event) catch |err| switch (err) {
        error.Overflow => return error.CountersExhausted,
    };
    const first = if (ctx.out.events) |range| range.first else seq;
    // One input's events fit in one message (`limits.events_per_input_max`).
    std.debug.assert(seq - first < limits.events_per_input_max);
    ctx.out.events = .{ .first = first, .last = seq };
    ctx.out.changed = true;
}

fn refuse(code: api.ErrorCode) api.Reply {
    return .{ .refused = code };
}

fn accept(accepted: api.Accepted) api.Reply {
    return .{ .accepted = accepted };
}

/// The row an operation, a link or a port names. Nothing removes a row while something of the
/// state still names it, and `invariants.zig` holds every state to that: the row is there.
fn rowOf(list: anytype, id: anytype) *@TypeOf(list.*).Item {
    const index = state_mod.indexOf(list, id);
    std.debug.assert(index != null);
    return &list.items[index.?];
}

// ---------------------------------------------------------------------------------------------
// Sessions
// ---------------------------------------------------------------------------------------------

fn register(ctx: *Ctx, r: input.Register) Error!void {
    switch (r.origin) {
        .host => {},
        // A computer has no session in MVP; it is refused and nothing changes.
        .computer => {
            ctx.out.answer = .{ .reply = refuse(.not_allowed) };
            return;
        },
    }
    const state = ctx.state;
    if (state.sessions.isFull()) {
        const evicted = sessions.oldest(state);
        const id = state.sessions.items[evicted].id;
        state.sessions.orderedRemove(evicted);
        try emit(ctx, .{ .session_evicted = .{ .session = id } });
    }
    const id = try nextId(ids.SessionId, &state.next.session);
    // A row was freed above when the table was full.
    state.sessions.appendAssumeCapacity(sessions.emptyRow(id, ctx.input_seq));
    try emit(ctx, .{ .session_registered = .{ .session = id } });
    ctx.out.answer = .{ .registered = id };
}

fn request(comptime p: Planted, ctx: *Ctx, r: *const input.Request) Error!void {
    // Where a call comes from is checked first: a call from inside a computer never reads or
    // uses a session of your Mac.
    switch (r.origin) {
        .host => {},
        .computer => {
            ctx.out.answer = .{ .reply = refuse(.not_allowed) };
            return;
        },
    }
    // A session of another history is not this history's session of the same number.
    if (r.history != ctx.state.history) {
        ctx.out.answer = .{ .reply = refuse(.session_evicted) };
        return;
    }
    const index = switch (sessions.check(p, ctx.state, r)) {
        .fresh => |i| i,
        .repeat => |reply| {
            ctx.out.answer = .{ .reply = reply };
            return;
        },
        .refuse => |code| {
            ctx.out.answer = .{ .reply = refuse(code) };
            return;
        },
    };
    const reply = try execute(ctx, &r.call);
    switch (reply) {
        .accepted => {},
        .refused => |code| try emit(ctx, .{ .call_refused = .{ .session = r.session, .number = r.number, .code = code } }),
    }
    sessions.record(ctx.state, index, r, reply, ctx.input_seq);
    ctx.out.changed = true;
    ctx.out.answer = .{ .reply = reply };
}

fn execute(ctx: *Ctx, call: *const input.Call) Error!api.Reply {
    return switch (call.*) {
        .computers_setup => |*a| setup(ctx, a),
        .computers_start => |a| control(ctx, a.computer, .start),
        .computers_stop => |a| control(ctx, a.computer, .stop),
        .computers_pause => |a| control(ctx, a.computer, .pause),
        .computers_resume => |a| control(ctx, a.computer, .@"resume"),
        .computers_drop => |a| control(ctx, a.computer, .drop),
        .network_set_mode => |a| setMode(ctx, a),
        .network_allow_host => |*a| allowHost(ctx, a),
        .network_revoke_host => |*a| revokeHost(ctx, a),
        .secrets_add => |*a| addSecret(ctx, a),
        .secrets_attach => |*a| attachSecret(ctx, a),
        .secrets_detach => |a| detachSecret(ctx, a),
        .secrets_delete => |a| deleteSecret(ctx, a.secret),
        .checkpoints_create => |*a| createCheckpoint(ctx, a),
        .checkpoints_restore => |a| restoreCheckpoint(ctx, a),
        .checkpoints_fork => |*a| fork(ctx, a),
        .links_approve => |a| approveLink(ctx, a.link),
        .links_deny => |a| denyLink(ctx, a.link),
        .ports_open => |a| openPort(ctx, a),
        .ports_close => |a| closePort(ctx, a.port),
    };
}

// ---------------------------------------------------------------------------------------------
// Operations under way
// ---------------------------------------------------------------------------------------------

fn roomForOperation(ctx: *const Ctx) bool {
    return !ctx.state.operations.isFull() and !ctx.out.effects.isFull();
}

/// Starts an operation and issues its one effect. The caller checked `roomForOperation`.
fn startOperation(ctx: *Ctx, work: Work) Error!ids.OperationId {
    const state = ctx.state;
    const op: Operation = .{
        .id = try nextId(ids.OperationId, &state.next.operation),
        .effect = try nextId(ids.EffectId, &state.next.effect),
        .work = work,
    };
    state.operations.appendAssumeCapacity(op);
    ctx.out.effects.appendAssumeCapacity(op.effectRow());
    const held = op.holds();
    try emit(ctx, .{ .operation_started = .{
        .op = op.id,
        .computer = op.computer(),
        .kind = op.kind(),
        .holds_computer = held != null,
    } });
    if (held) |id| rowOf(&state.computers, id).op = op.id;
    return op.id;
}

/// Whether a checkpoint may exist: it was handed out, its creation is not under way, and it did
/// not lately fail. The catalog on disk answers for the rest.
fn knownCheckpoint(checkpoint: ids.CheckpointId, state: *const State) bool {
    const raw = ids.raw(checkpoint);
    if (raw == 0 or raw >= state.next.checkpoint) return false;
    for (state.failed_checkpoints.constSlice()) |failed| {
        if (failed == checkpoint) return false;
    }
    for (state.operations.constSlice()) |*op| {
        switch (state_mod.touches(&op.work)) {
            .checkpoint_being_made => |made| if (made.checkpoint == checkpoint) return false,
            .computer, .fork, .network_mode, .host, .attach, .detach, .secret, .restore, .link, .port => {},
        }
    }
    return true;
}

/// Operations under way on host `host` of `computer`, and how many of them allow a host.
fn pendingHost(state: *const State, computer: ids.ComputerId, host: *const api.Host) struct { same: bool, allows: usize } {
    var same = false;
    var allows: usize = 0;
    for (state.operations.constSlice()) |*op| {
        switch (state_mod.touches(&op.work)) {
            .host => |h| if (h.computer == computer) {
                if (h.allows) allows += 1;
                if (h.host.eql(host)) same = true;
            },
            .computer, .fork, .network_mode, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port => {},
        }
    }
    return .{ .same = same, .allows = allows };
}

fn pendingMode(state: *const State, computer: ids.ComputerId) bool {
    for (state.operations.constSlice()) |*op| {
        switch (state_mod.touches(&op.work)) {
            .network_mode => |id| if (id == computer) return true,
            .computer, .fork, .host, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port => {},
        }
    }
    return false;
}

/// A change of a secret or of one of its attachments that a call asks for.
const SecretChange = union(enum) {
    attach: *const api.Attach,
    detach: api.Detach,
    delete: ids.SecretId,
};

/// Whether an attachment under way, of `secret` to `computer`, as `env_var` when it attaches,
/// would race with `change`.
fn attachmentRaces(change: SecretChange, secret: ids.SecretId, computer: ids.ComputerId, env_var: ?*const api.EnvVar) bool {
    switch (change) {
        .attach => |a| {
            if (a.secret == secret and a.computer == computer) return true;
            // Two secrets are never attached to one computer under one name.
            const pending_env = env_var orelse return false;
            return a.computer == computer and a.env_var.eql(pending_env);
        },
        .detach => |d| return d.secret == secret and d.computer == computer,
        .delete => |id| return id == secret,
    }
}

/// Whether an operation under way would race with `change`, and how many attachments are under
/// way.
fn pendingSecret(state: *const State, change: SecretChange) struct { conflict: bool, attaches: usize } {
    const secret = switch (change) {
        .attach => |a| a.secret,
        .detach => |d| d.secret,
        .delete => |id| id,
    };
    var conflict = false;
    var attaches: usize = 0;
    for (state.operations.constSlice()) |*op| {
        switch (state_mod.touches(&op.work)) {
            .secret => |id| if (id == secret) {
                conflict = true;
            },
            .attach => |a| {
                attaches += 1;
                if (attachmentRaces(change, a.secret, a.computer, a.env_var)) conflict = true;
            },
            .detach => |d| if (attachmentRaces(change, d.secret, d.computer, null)) {
                conflict = true;
            },
            .computer, .fork, .network_mode, .host, .checkpoint_being_made, .restore, .link, .port => {},
        }
    }
    return .{ .conflict = conflict, .attaches = attaches };
}

/// Whether any operation under way works on `computer`: on it, on one of its ports, or reading
/// it to make a fork.
fn pendingOnComputer(state: *const State, computer: ids.ComputerId) bool {
    for (state.operations.constSlice()) |*op| {
        const on = switch (state_mod.touches(&op.work)) {
            .computer, .network_mode, .restore, .link => |id| id == computer,
            .fork => |f| f.fork == computer or f.source == computer,
            .host => |h| h.computer == computer,
            .attach => |a| a.computer == computer,
            .detach => |d| d.computer == computer,
            .checkpoint_being_made => |c| c.computer == computer,
            .port => |p| p.computer == computer,
            .secret => false,
        };
        if (on) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------------------------
// computers
// ---------------------------------------------------------------------------------------------

fn setup(ctx: *Ctx, a: *const api.Setup) Error!api.Reply {
    const state = ctx.state;
    // Every computer is a peer: any number are set up, each under a name of its own.
    for (state.computers.constSlice()) |*c| {
        if (c.name.eql(&a.name)) return refuse(.invalid_input);
    }
    if (state.computers.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const id = try nextId(ids.ComputerId, &state.next.computer);
    try addComputer(ctx, &.{
        .id = id,
        .name = a.name,
        .state = .setting_up,
        .network_mode = a.network_mode,
        .last_checkpoint = null,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .hosts = .{},
    });
    const op = try startOperation(ctx, .{ .setup = .{
        .computer = id,
        .name = a.name,
        .network_mode = a.network_mode,
    } });
    return accept(.{ .computer = .{ .op = op, .computer = id } });
}

/// Adds the row of a computer being made. The caller checked the table has room.
fn addComputer(ctx: *Ctx, row: *const api.ComputerRow) Error!void {
    // The event tells a client everything about the new row but these, which are empty.
    std.debug.assert(row.last_checkpoint == null and row.hosts.len == 0);
    ctx.state.computers.appendAssumeCapacity(row.*);
    try emit(ctx, .{ .computer_added = .{
        .computer = row.id,
        .name = row.name,
        .state = row.state,
        .network_mode = row.network_mode,
        .parent_computer = row.parent_computer,
        .parent_checkpoint = row.parent_checkpoint,
        .op = row.op,
    } });
}

fn control(ctx: *Ctx, id: ids.ComputerId, control_kind: moves.Control) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, id) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (c.op != null) return refuse(.operation_under_way);
    switch (control_kind) {
        // A computer is dropped only with nothing under way on it.
        .drop => if (pendingOnComputer(state, id)) return refuse(.operation_under_way),
        .start, .stop, .pause, .@"resume" => {},
    }
    const moving = switch (moves.step(control_kind, c.state)) {
        .moves => |m| m,
        .refused => |code| return refuse(code),
    };
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const before = c.state;
    c.state = moving.during;
    try emit(ctx, .{ .computer_state = .{ .computer = id, .state = moving.during } });
    const op = try startOperation(ctx, .{ .control = .{ .control = control_kind, .computer = id, .before = before } });
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// network
// ---------------------------------------------------------------------------------------------

fn setMode(ctx: *Ctx, a: api.SetMode) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(ctx.state.computers.items[i].state)) return refuse(.operation_under_way);
    if (pendingMode(ctx.state, a.computer)) return refuse(.operation_under_way);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, .{ .set_mode = a });
    return accept(.{ .op = op });
}

fn hostIndex(c: *const api.ComputerRow, host: *const api.Host) ?usize {
    for (c.hosts.constSlice(), 0..) |*h, i| {
        if (h.eql(host)) return i;
    }
    return null;
}

fn allowHost(ctx: *Ctx, a: *const api.HostChange) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &ctx.state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    const pending = pendingHost(ctx.state, a.computer, &a.host);
    if (pending.same) return refuse(.operation_under_way);
    if (hostIndex(c, &a.host) != null) return accept(.unchanged);
    // Hosts being allowed count against the table, so their completion always has room.
    if (c.hosts.len + pending.allows >= limits.allowed_hosts_per_computer or !roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, .{ .allow_host = a.* });
    return accept(.{ .op = op });
}

fn revokeHost(ctx: *Ctx, a: *const api.HostChange) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &ctx.state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (pendingHost(ctx.state, a.computer, &a.host).same) return refuse(.operation_under_way);
    if (hostIndex(c, &a.host) == null) return accept(.unchanged);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, .{ .revoke_host = a.* });
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// secrets
// ---------------------------------------------------------------------------------------------

fn addSecret(ctx: *Ctx, a: *const input.SecretMeta) Error!api.Reply {
    const state = ctx.state;
    for (state.secrets.constSlice()) |*s| {
        if (s.name.eql(&a.name)) return refuse(.duplicate_secret_name);
    }
    if (a.allowed_hosts.len == 0) return refuse(.empty_hosts);
    if (state.secrets.isFull()) return refuse(.table_full);
    const id = try nextId(ids.SecretId, &state.next.secret);
    state.secrets.appendAssumeCapacity(.{ .id = id, .name = a.name, .hosts = a.allowed_hosts });
    try emit(ctx, .{ .secret_added = .{ .secret = id, .name = a.name } });
    for (a.allowed_hosts.constSlice()) |*host| {
        try emit(ctx, .{ .secret_host = .{ .secret = id, .host = host.* } });
    }
    return accept(.{ .secret = .{ .secret = id, .name = a.name, .allowed_hosts = a.allowed_hosts } });
}

fn attachSecret(ctx: *Ctx, a: *const api.Attach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    const pending = pendingSecret(state, .{ .attach = a });
    if (pending.conflict) return refuse(.operation_under_way);
    for (state.attachments.constSlice()) |*row| {
        if (row.computer == a.computer and (row.secret == a.secret or row.env_var.eql(&a.env_var))) {
            return refuse(.invalid_input);
        }
    }
    // Attachments under way count against the table, so their completion always has room.
    if (state.attachments.len + pending.attaches >= limits.secret_attachments or !roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, .{ .attach_secret = a.* });
    return accept(.{ .attachment = .{
        .op = op,
        .secret = a.secret,
        .computer = a.computer,
        .placeholder = api.placeholder(a.secret),
    } });
}

fn detachSecret(ctx: *Ctx, a: api.Detach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    if (pendingSecret(state, .{ .detach = a }).conflict) return refuse(.operation_under_way);
    if (state_mod.indexOfAttachment(state, a.secret, a.computer) == null) return refuse(.invalid_input);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, .{ .detach_secret = a });
    return accept(.{ .op = op });
}

fn deleteSecret(ctx: *Ctx, secret: ids.SecretId) Error!api.Reply {
    if (state_mod.indexOf(&ctx.state.secrets, secret) == null) return refuse(.unknown_secret);
    if (pendingSecret(ctx.state, .{ .delete = secret }).conflict) return refuse(.operation_under_way);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, .{ .delete_secret = .{ .secret = secret } });
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// checkpoints
// ---------------------------------------------------------------------------------------------

fn createCheckpoint(ctx: *Ctx, a: *const api.CheckpointCreate) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state) or c.op != null) return refuse(.operation_under_way);
    if (!moves.settled(c.state)) return refuse(.invalid_state);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint);
    const op = try startOperation(ctx, .{ .create_checkpoint = .{
        .computer = a.computer,
        .checkpoint = checkpoint,
        .label = a.label,
    } });
    return accept(.{ .checkpoint = .{ .op = op, .checkpoint = checkpoint } });
}

fn restoreCheckpoint(ctx: *Ctx, a: api.Restore) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state) or c.op != null) return refuse(.operation_under_way);
    if (!knownCheckpoint(a.checkpoint, state)) return refuse(.unknown_checkpoint);
    if (!moves.settled(c.state)) return refuse(.invalid_state);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const before = c.state;
    c.state = .restoring;
    try emit(ctx, .{ .computer_state = .{ .computer = a.computer, .state = .restoring } });
    const op = try startOperation(ctx, .{ .restore = .{ .computer = a.computer, .checkpoint = a.checkpoint, .before = before } });
    return accept(.{ .op = op });
}

/// What a fork takes from the computer it is made from.
const ForkPolicy = enum {
    /// The fork has what its source has.
    inherit,
    /// The fork starts with none: no checkpoint, no allowed host. It never has more access than
    /// it is given.
    reset,
    /// The fork's own, given when it is made.
    fresh,
};

/// The policy of every field of a computer's row. A field added to the row does not compile
/// until it has its line here.
const fork_inherits: std.enums.EnumFieldStruct(std.meta.FieldEnum(api.ComputerRow), ForkPolicy, null) = .{
    .id = .fresh,
    .name = .fresh,
    .state = .fresh,
    .network_mode = .inherit,
    .last_checkpoint = .reset,
    .parent_computer = .fresh,
    .parent_checkpoint = .fresh,
    .op = .reset,
    .hosts = .reset,
};

/// What a fork does not take from its source: every field whose policy is `fresh`.
const ForkFresh = struct {
    id: ids.ComputerId,
    name: api.ComputerName,
    state: api.ComputerState,
    parent_computer: ?ids.ComputerId,
    parent_checkpoint: ?ids.CheckpointId,
};

comptime {
    for (@typeInfo(api.ComputerRow).@"struct".field_names) |name| {
        const in_event = @hasField(api.ComputerAdded, name) or std.mem.eql(u8, name, "id");
        switch (@field(fork_inherits, name)) {
            .fresh => if (!@hasField(ForkFresh, name)) @compileError("a fork is not given its own " ++ name),
            .inherit => if (@hasField(ForkFresh, name)) @compileError("a fork both inherits and is given " ++ name),
            .reset => if (@hasField(ForkFresh, name)) @compileError("a fork both resets and is given " ++ name),
        }
        // A client learns of a new computer from `computer_added`: what the event does not
        // carry, the client takes as empty, so the fork starts with it empty.
        if (!in_event) switch (@field(fork_inherits, name)) {
            .reset => {},
            .inherit, .fresh => @compileError("`computer_added` does not carry " ++ name ++ ", which a fork does not start empty"),
        };
    }
}

/// The empty value of a field a fork starts without.
fn blank(comptime T: type) T {
    return switch (@typeInfo(T)) {
        .optional => null,
        .@"struct" => if (comptime meta.isList(T)) .{} else @compileError("no empty value for " ++ @typeName(T)),
        .void, .bool, .int, .@"enum", .@"union", .array => @compileError("no empty value for " ++ @typeName(T)),
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => @compileError("no empty value for " ++ @typeName(T)),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => @compileError("no empty value for " ++ @typeName(T)),
        .enum_literal, .spirv => @compileError("no empty value for " ++ @typeName(T)),
    };
}

/// The row of a fork of `source`, field by field as `fork_inherits` says.
fn forkRow(source: *const api.ComputerRow, fresh: ForkFresh) api.ComputerRow {
    var row: api.ComputerRow = undefined;
    inline for (@typeInfo(api.ComputerRow).@"struct".field_names, @typeInfo(api.ComputerRow).@"struct".field_types) |name, F| {
        @field(row, name) = switch (comptime @field(fork_inherits, name)) {
            .inherit => @field(source, name),
            .reset => blank(F),
            .fresh => @field(fresh, name),
        };
    }
    return row;
}

fn fork(ctx: *Ctx, a: *const api.Fork) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    // A fork reads its source: never one that is being made or dropped.
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    if (!knownCheckpoint(a.checkpoint, state)) return refuse(.unknown_checkpoint);
    for (state.computers.constSlice()) |*c| {
        if (c.name.eql(&a.name)) return refuse(.invalid_input);
    }
    if (state.computers.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const id = try nextId(ids.ComputerId, &state.next.computer);
    const row = forkRow(&state.computers.items[i], .{
        .id = id,
        .name = a.name,
        .state = .setting_up,
        .parent_computer = a.computer,
        .parent_checkpoint = a.checkpoint,
    });
    try addComputer(ctx, &row);
    const op = try startOperation(ctx, .{ .fork = .{
        .source = a.computer,
        .checkpoint = a.checkpoint,
        .fork = id,
        .name = a.name,
    } });
    return accept(.{ .computer = .{ .op = op, .computer = id } });
}

// ---------------------------------------------------------------------------------------------
// links and ports
// ---------------------------------------------------------------------------------------------

fn expired(state: *const State, link: *const api.LinkRow) bool {
    return checked.subClamped(state.awake_ns, link.requested_awake_ns) >= limits.link_ttl_ns;
}

fn portBusy(state: *const State, computer: ids.ComputerId, guest_port: u16) bool {
    for (state.ports.constSlice()) |*p| {
        if (p.computer == computer and p.guest_port == guest_port) return true;
    }
    return false;
}

/// Whether any port, of any computer, holds `host_port` on your Mac.
fn hostPortTaken(state: *const State, host_port: u16) bool {
    for (state.ports.constSlice()) |*p| {
        if (p.host_port == host_port) return true;
    }
    return false;
}

/// The lowest host port no port holds. There is one while the table of ports is not full.
fn freeHostPort(state: *const State) Error!u16 {
    var candidate: u16 = limits.host_port_first;
    var tries: usize = 0;
    while (tries <= limits.ports) : (tries += 1) {
        if (!hostPortTaken(state, candidate)) return candidate;
        candidate = checked.add(u16, candidate, 1) catch |err| switch (err) {
            error.Overflow => return error.CountersExhausted,
        };
    }
    return error.CountersExhausted;
}

/// Adds the row of a port being opened. The caller checked the table has room.
fn addPort(ctx: *Ctx, computer: ids.ComputerId, guest_port: u16, host_port: u16, kind: api.PortKind) Error!effects.OpenPort {
    const state = ctx.state;
    const id = try nextId(ids.PortId, &state.next.port);
    const row: api.PortRow = .{
        .id = id,
        .computer = computer,
        .guest_port = guest_port,
        .host_port = host_port,
        .kind = kind,
        .state = .opening,
    };
    state.ports.appendAssumeCapacity(row);
    try emit(ctx, .{ .port_opening = row });
    return .{ .port = id, .computer = computer, .guest_port = guest_port, .host_port = row.host_port, .kind = kind };
}

fn approveLink(ctx: *Ctx, id: ids.LinkId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.links, id) orelse return refuse(.unknown_link);
    const link = state.links.items[i];
    if (moves.beingMadeOrDropped(rowOf(&state.computers, link.computer).state)) return refuse(.operation_under_way);
    if (expired(state, &link)) return refuse(.expired);
    // The browser on your Mac is sent back to `localhost` at the port of the `redirect_uri`, so
    // the callback port is that same port on your Mac, held by one computer at a time.
    if (link.callback_port) |port| {
        if (portBusy(state, link.computer, port) or hostPortTaken(state, port)) return refuse(.port_busy);
        if (state.ports.isFull()) return refuse(.table_full);
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    state.links.orderedRemove(i);
    try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .approved, .computer = link.computer } });
    const open: effects.OpenLink = .{ .link = id, .computer = link.computer, .url = link.url };
    if (link.callback_port) |callback| {
        const port = try addPort(ctx, link.computer, callback, callback, .oneshot_callback);
        const op = try startOperation(ctx, .{ .open_link_and_callback = .{ .link = open, .port = port, .port_finished = false } });
        return accept(.{ .link_callback = .{ .op = op, .link = id, .port = port.port, .host_port = port.host_port } });
    }
    const op = try startOperation(ctx, .{ .open_link = open });
    return accept(.{ .link = .{ .op = op, .link = id } });
}

fn denyLink(ctx: *Ctx, id: ids.LinkId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.links, id) orelse return refuse(.unknown_link);
    const computer = state.links.items[i].computer;
    if (moves.beingMadeOrDropped(rowOf(&state.computers, computer).state)) return refuse(.operation_under_way);
    state.links.orderedRemove(i);
    try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .denied, .computer = computer } });
    return accept(.{ .link_denied = id });
}

fn openPort(ctx: *Ctx, a: api.PortOpen) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    switch (a.kind) {
        .oneshot_callback => {},
        // Persistent ports wait for isolated browser previews, after MVP (`mvp-api`).
        .forward => return refuse(.not_supported_in_mvp),
    }
    if (portBusy(state, a.computer, a.guest_port)) return refuse(.port_busy);
    if (state.ports.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const port = try addPort(ctx, a.computer, a.guest_port, try freeHostPort(state), a.kind);
    const op = try startOperation(ctx, .{ .open_port = .{ .port = port, .port_finished = false } });
    return accept(.{ .port = .{ .op = op, .port = port.port, .host_port = port.host_port } });
}

fn closePort(ctx: *Ctx, id: ids.PortId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.ports, id) orelse return refuse(.unknown_port);
    const p = &state.ports.items[i];
    if (moves.beingMadeOrDropped(rowOf(&state.computers, p.computer).state)) return refuse(.operation_under_way);
    switch (p.state) {
        .open => {},
        .opening, .closing => return refuse(.operation_under_way),
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    p.state = .closing;
    const computer = p.computer;
    try emit(ctx, .{ .port_state = .{ .port = id, .state = .closing, .computer = computer } });
    const op = try startOperation(ctx, .{ .close_port = .{ .port = id, .computer = computer, .port_finished = false } });
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// Driver results
// ---------------------------------------------------------------------------------------------

/// The position of the operation whose effect is `effect`, if it is under way.
fn operationOfEffect(state: *const State, effect: ids.EffectId) ?usize {
    for (state.operations.constSlice(), 0..) |*op, i| {
        if (op.effect == effect) return i;
    }
    return null;
}

fn driverResult(ctx: *Ctx, r: effects.DriverResult) Error!void {
    const state = ctx.state;
    if (operationOfEffect(state, r.effect)) |i| {
        // A result for another operation than the one under way changes nothing.
        if (state.operations.items[i].id != r.op) return;
        const op = state.operations.items[i];
        state.operations.orderedRemove(i);
        if (op.holds()) |id| rowOf(&state.computers, id).op = null;
        const outcome: api.OperationOutcome = switch (r.outcome) {
            .ok => .done,
            .failed => |f| .{ .failed = f.code() },
        };
        try finish(ctx, &op.work, switch (r.outcome) {
            .ok => .done,
            .failed => .failed,
        });
        try emit(ctx, .{ .operation_finished = .{ .op = op.id, .outcome = outcome, .computer = op.computer() } });
    } else {
        // A result for an effect no longer under way changes nothing: a driver may answer
        // twice, or answer an engine that has since started again.
    }
}

fn setComputerState(ctx: *Ctx, id: ids.ComputerId, to: api.ComputerState) Error!void {
    rowOf(&ctx.state.computers, id).state = to;
    try emit(ctx, .{ .computer_state = .{ .computer = id, .state = to } });
}

/// Removes a computer and every row that belongs to it.
fn removeComputer(ctx: *Ctx, id: ids.ComputerId) Error!void {
    const state = ctx.state;
    const index = state_mod.indexOf(&state.computers, id);
    std.debug.assert(index != null);
    state.computers.orderedRemove(index.?);
    removeWhere(&state.attachments, id);
    removeWhere(&state.links, id);
    removeWhere(&state.ports, id);
    try emit(ctx, .{ .computer_dropped = .{ .computer = id } });
}

/// Removes every row of `list` whose computer is `computer`.
fn removeWhere(list: anytype, computer: ids.ComputerId) void {
    var i: usize = 0;
    while (i < list.len) {
        if (list.items[i].computer == computer) {
            list.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

fn removePort(ctx: *Ctx, id: ids.PortId) Error!void {
    const index = state_mod.indexOf(&ctx.state.ports, id);
    std.debug.assert(index != null);
    const computer = ctx.state.ports.items[index.?].computer;
    ctx.state.ports.orderedRemove(index.?);
    try emit(ctx, .{ .port_closed = .{ .port = id, .computer = computer } });
}

fn setPortState(ctx: *Ctx, id: ids.PortId, to: api.PortState) Error!void {
    const row = rowOf(&ctx.state.ports, id);
    row.state = to;
    try emit(ctx, .{ .port_state = .{ .port = id, .state = to, .computer = row.computer } });
}

/// How a computer reached a checkpoint: it was taken, asked for with a label or none, or the
/// computer went back to it.
const Reached = union(enum) {
    taken: ?api.Label,
    gone_back,
};

/// A computer is now at `checkpoint`: one just taken of it, or one it went back to.
fn reachCheckpoint(ctx: *Ctx, computer: ids.ComputerId, checkpoint: ids.CheckpointId, how: Reached) Error!void {
    const c = rowOf(&ctx.state.computers, computer);
    // A fork that has no checkpoint of its own yet is at the one it was made from.
    const parent = c.last_checkpoint orelse c.parent_checkpoint;
    c.last_checkpoint = checkpoint;
    const reached: api.ComputerCheckpoint = switch (how) {
        .taken => |label| .{ .computer = computer, .checkpoint = checkpoint, .parent = parent, .taken = true, .label = label },
        .gone_back => .{ .computer = computer, .checkpoint = checkpoint, .parent = parent, .taken = false, .label = null },
    };
    try emit(ctx, .{ .computer_checkpoint = reached });
}

/// Carries out what a driver's answer means for the operation that did `work`. Every row the
/// work names is there: no call starts on a computer being made or dropped, and none races
/// with an operation under way on the same host, attachment, secret or port.
fn finish(ctx: *Ctx, work: *const Work, outcome: moves.Outcome) Error!void {
    const state = ctx.state;
    switch (work.*) {
        .setup => |*w| switch (outcome) {
            .done => try setComputerState(ctx, w.computer, .stopped),
            .failed => try removeComputer(ctx, w.computer),
        },
        .fork => |*w| switch (outcome) {
            .done => try setComputerState(ctx, w.fork, .stopped),
            .failed => try removeComputer(ctx, w.fork),
        },
        .control => |w| switch (moves.end(w.control, w.before, outcome)) {
            .state => |s| try setComputerState(ctx, w.computer, s),
            .removed => try removeComputer(ctx, w.computer),
        },
        .restore => |w| {
            // Restored or not, the computer is in the state it was in.
            try setComputerState(ctx, w.computer, w.before);
            switch (outcome) {
                .done => try reachCheckpoint(ctx, w.computer, w.checkpoint, .gone_back),
                .failed => {},
            }
        },
        .set_mode => |w| switch (outcome) {
            .done => {
                rowOf(&state.computers, w.computer).network_mode = w.mode;
                try emit(ctx, .{ .network_mode = w });
            },
            .failed => {},
        },
        .allow_host => |*w| switch (outcome) {
            .done => {
                const c = rowOf(&state.computers, w.computer);
                std.debug.assert(hostIndex(c, &w.host) == null);
                // Room was kept when the call was accepted.
                c.hosts.appendAssumeCapacity(w.host);
                try emit(ctx, .{ .host_allowed = w.* });
            },
            .failed => {},
        },
        .revoke_host => |*w| switch (outcome) {
            .done => {
                const c = rowOf(&state.computers, w.computer);
                const index = hostIndex(c, &w.host);
                std.debug.assert(index != null);
                c.hosts.orderedRemove(index.?);
                try emit(ctx, .{ .host_revoked = w.* });
            },
            .failed => {},
        },
        .attach_secret => |*w| switch (outcome) {
            .done => {
                std.debug.assert(state_mod.indexOfAttachment(state, w.secret, w.computer) == null);
                // Room was kept when the call was accepted.
                state.attachments.appendAssumeCapacity(.{ .secret = w.secret, .computer = w.computer, .env_var = w.env_var });
                try emit(ctx, .{ .secret_attached = w.* });
            },
            .failed => {},
        },
        .detach_secret => |w| switch (outcome) {
            .done => {
                const index = state_mod.indexOfAttachment(state, w.secret, w.computer);
                std.debug.assert(index != null);
                state.attachments.orderedRemove(index.?);
                try emit(ctx, .{ .secret_detached = w });
            },
            .failed => {},
        },
        .delete_secret => |w| switch (outcome) {
            .done => {
                const index = state_mod.indexOf(&state.secrets, w.secret);
                std.debug.assert(index != null);
                state.secrets.orderedRemove(index.?);
                var a: usize = 0;
                while (a < state.attachments.len) {
                    if (state.attachments.items[a].secret == w.secret) {
                        state.attachments.orderedRemove(a);
                    } else {
                        a += 1;
                    }
                }
                try emit(ctx, .{ .secret_deleted = w });
            },
            .failed => {},
        },
        .create_checkpoint => |*w| switch (outcome) {
            .done => try reachCheckpoint(ctx, w.computer, w.checkpoint, .{ .taken = w.label }),
            .failed => {
                // A checkpoint that was never made is never restored or forked.
                if (state.failed_checkpoints.isFull()) state.failed_checkpoints.orderedRemove(0);
                state.failed_checkpoints.appendAssumeCapacity(w.checkpoint);
            },
        },
        .open_link => {},
        .open_link_and_callback => |*w| try portOpened(ctx, w.port.port, w.port_finished, outcome),
        .open_port => |*w| try portOpened(ctx, w.port.port, w.port_finished, outcome),
        .close_port => |w| switch (outcome) {
            .done => try removePort(ctx, w.port),
            // A port that already forwarded its one response closes all the same.
            .failed => if (w.port_finished) try removePort(ctx, w.port) else try setPortState(ctx, w.port, .open),
        },
    }
}

/// A port's opening ended. A one-shot port that already forwarded its response closes.
fn portOpened(ctx: *Ctx, port: ids.PortId, port_finished: bool, outcome: moves.Outcome) Error!void {
    switch (outcome) {
        .done => if (port_finished) try removePort(ctx, port) else try setPortState(ctx, port, .open),
        .failed => try removePort(ctx, port),
    }
}

// ---------------------------------------------------------------------------------------------
// Observations and the clock
// ---------------------------------------------------------------------------------------------

fn observation(ctx: *Ctx, o: *const input.Observation) Error!void {
    const state = ctx.state;
    switch (o.*) {
        .link_requested => |*l| if (state_mod.indexOf(&state.computers, l.computer) != null) {
            if (state.links.isFull()) {
                // The oldest pending link makes room, and says so.
                const oldest = state.links.items[0].id;
                const computer = state.links.items[0].computer;
                state.links.orderedRemove(0);
                try emit(ctx, .{ .link_resolved = .{ .link = oldest, .outcome = .expired, .computer = computer } });
            }
            const row: api.LinkRow = .{
                .id = try nextId(ids.LinkId, &state.next.link),
                .computer = l.computer,
                .url = l.url,
                .callback_port = l.callback_port,
                .requested_awake_ns = state.awake_ns,
            };
            state.links.appendAssumeCapacity(row);
            try emit(ctx, .{ .link_requested = row });
        } else {
            // What a driver saw of a computer the engine no longer holds changes nothing.
        },
        .port_finished => |ref| if (state_mod.indexOf(&state.ports, ref.port)) |index| {
            const p = &state.ports.items[index];
            switch (p.kind) {
                .oneshot_callback => {},
                .forward => return,
            }
            switch (p.state) {
                .open => try removePort(ctx, ref.port),
                // The driver's answer about the port is still to come: once it comes, the port
                // closes.
                .opening, .closing => {
                    // A port that is opening or closing has the operation that does it.
                    const found = portFinished(state, ref.port);
                    std.debug.assert(found != null);
                    const finished: *bool = found.?;
                    if (finished.*) return;
                    finished.* = true;
                    ctx.out.changed = true;
                },
            }
        } else {
            // What a driver saw of a port the engine no longer holds changes nothing.
        },
    }
}

/// Whether the port `port` already forwarded its response, as the operation under way that
/// opens or closes it holds it; null when no operation does.
fn portFinished(state: *State, port: ids.PortId) ?*bool {
    for (state.operations.slice()) |*op| {
        switch (op.work) {
            .open_link_and_callback => |*w| if (w.port.port == port) return &w.port_finished,
            .open_port => |*w| if (w.port.port == port) return &w.port_finished,
            .close_port => |*w| if (w.port == port) return &w.port_finished,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host => {},
            .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link => {},
        }
    }
    return null;
}

fn clock(ctx: *Ctx, c: input.Clock) Error!void {
    const state = ctx.state;
    if (c.awake_ns < state.awake_ns) return;
    if (c.awake_ns > state.awake_ns) {
        state.awake_ns = c.awake_ns;
        ctx.out.changed = true;
    }
    // At most `link_expiries_per_tick` links expire per tick; the deadline asks for the clock
    // again at once when more are due.
    var expired_now: usize = 0;
    var i: usize = 0;
    while (i < state.links.len and expired_now < limits.link_expiries_per_tick) {
        if (expired(state, &state.links.items[i])) {
            const id = state.links.items[i].id;
            const computer = state.links.items[i].computer;
            state.links.orderedRemove(i);
            try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .expired, .computer = computer } });
            expired_now += 1;
        } else {
            i += 1;
        }
    }
}

test {
    // The files of the core: their tests run with it.
    _ = checked;
    _ = state_mod;
    _ = sessions;
    _ = ids;
    _ = limits;
    _ = input;
    _ = events;
    _ = effects;
    _ = moves;
    _ = projection;
    _ = invariants;
    _ = codec;
    _ = planted;
    _ = meta;
}
