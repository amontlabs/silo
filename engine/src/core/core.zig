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
pub const projection = @import("projection.zig");
pub const codec = @import("codec.zig");
pub const planted = @import("planted.zig");

pub const State = state_mod.State;
pub const Input = input.Input;
pub const Planted = planted.Planted;
pub const EffectRow = effects.EffectRow;
pub const Effect = effects.Effect;

/// The engine has to stop: a counter of ids or event numbers would overflow. The state is not to
/// be used after this; the engine stops and starts again from its log.
pub const Error = error{CountersExhausted};

/// Whether `T` holds a `Needle` anywhere in its fields.
fn holds(comptime T: type, comptime Needle: type) bool {
    @setEvalBranchQuota(1_000_000);
    if (T == Needle) return true;
    return switch (@typeInfo(T)) {
        .@"struct" => |s| for (s.field_types) |F| {
            if (holds(F, Needle)) break true;
        } else false,
        .@"union" => |u| for (u.field_types) |F| {
            if (holds(F, Needle)) break true;
        } else false,
        .optional => |o| holds(o.child, Needle),
        .array => |a| holds(a.child, Needle),
        .void, .bool, .int, .@"enum" => false,
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => true,
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => true,
        .enum_literal, .spirv => true,
    };
}

comptime {
    // A secret's value never enters the core: no input, state, event or effect can hold one
    // (`mvp-api`). Pointers are refused too, so nothing can point at one.
    for ([_]type{ Input, State, api.Event, Effect, api.Reply }) |T| {
        if (holds(T, api.SecretValue)) @compileError("a secret's value could enter the core through " ++ @typeName(T));
        if (holds(T, api.SecretAdd)) @compileError("a secret's value could enter the core through " ++ @typeName(T));
    }
}

pub const Answer = union(enum) {
    registered: ids.SessionId,
    reply: api.Reply,
};

pub const Outputs = struct {
    /// Whether the input changed the state. Only such an input is written to the log.
    changed: bool = false,
    /// The numbers of the events this input put out, when `first_event` is not 0.
    first_event: u64 = 0,
    last_event: u64 = 0,
    effects: api.List(EffectRow, limits.effects_per_input_max) = .{},
    answer: ?Answer = null,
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
        if (out.first_event != 0) state.ring.markEnd();
    }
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
    if (ctx.out.first_event == 0) ctx.out.first_event = seq;
    ctx.out.last_event = seq;
    ctx.out.changed = true;
}

fn refuse(code: api.ErrorCode) api.Reply {
    return .{ .refused = code };
}

fn accept(accepted: api.Accepted) api.Reply {
    return .{ .accepted = accepted };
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
    state.sessions.append(sessions.emptyRow(id, ctx.input_seq)) catch |err| switch (err) {
        // A row was freed above when the table was full.
        error.Full => return error.CountersExhausted,
    };
    try emit(ctx, .{ .session_registered = .{ .session = id } });
    ctx.out.answer = .{ .registered = id };
}

fn request(comptime p: Planted, ctx: *Ctx, r: *const input.Request) Error!void {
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
    const reply: api.Reply = switch (r.origin) {
        .host => try execute(ctx, &r.call),
        .computer => refuse(.not_allowed),
    };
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
// Operations and effects
// ---------------------------------------------------------------------------------------------

fn roomForOperation(ctx: *const Ctx) bool {
    return !ctx.state.operations.isFull() and !ctx.state.effects.isFull() and !ctx.out.effects.isFull();
}

/// Starts an operation and issues its one effect. The caller checked `roomForOperation`.
fn startOperation(
    ctx: *Ctx,
    computer: ?ids.ComputerId,
    kind: api.OperationKind,
    effect: Effect,
    before: ?api.ComputerState,
    holds_computer: bool,
) Error!ids.OperationId {
    const state = ctx.state;
    const op = try nextId(ids.OperationId, &state.next.operation);
    const effect_id = try nextId(ids.EffectId, &state.next.effect);
    const row: EffectRow = .{ .id = effect_id, .op = op, .effect = effect };
    state.operations.append(.{ .id = op, .computer = computer, .kind = kind, .effect = effect_id, .before = before }) catch |err| switch (err) {
        error.Full => return error.CountersExhausted,
    };
    state.effects.append(row) catch |err| switch (err) {
        error.Full => return error.CountersExhausted,
    };
    ctx.out.effects.append(row) catch |err| switch (err) {
        error.Full => return error.CountersExhausted,
    };
    try emit(ctx, .{ .operation_started = .{ .op = op, .computer = computer, .kind = kind, .holds_computer = holds_computer } });
    if (holds_computer) {
        if (computer) |id| {
            if (state_mod.indexOf(&state.computers, id)) |i| state.computers.items[i].op = op;
        }
    }
    return op;
}

fn issued(checkpoint: ids.CheckpointId, state: *const State) bool {
    const raw = ids.raw(checkpoint);
    return raw != 0 and raw < state.next.checkpoint;
}

// ---------------------------------------------------------------------------------------------
// computers
// ---------------------------------------------------------------------------------------------

fn setup(ctx: *Ctx, a: *const api.Setup) Error!api.Reply {
    const state = ctx.state;
    for (state.computers.constSlice()) |*c| {
        switch (c.role) {
            .main => return refuse(.already_set_up),
            .fork => if (c.name.eql(&a.name)) return refuse(.invalid_input),
        }
    }
    if (state.computers.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const id = try nextId(ids.ComputerId, &state.next.computer);
    try addComputer(ctx, id, a.name, .main, a.network_mode, null);
    const op = try startOperation(ctx, id, .setup, .{ .setup_computer = .{
        .computer = id,
        .name = a.name,
        .network_mode = a.network_mode,
    } }, null, true);
    return accept(.{ .op = op, .computer = id });
}

fn addComputer(
    ctx: *Ctx,
    id: ids.ComputerId,
    name: api.Name,
    role: api.Role,
    mode: api.NetworkMode,
    parent: ?ids.CheckpointId,
) Error!void {
    ctx.state.computers.append(.{
        .id = id,
        .name = name,
        .role = role,
        .state = .setting_up,
        .network_mode = mode,
        .last_checkpoint = null,
        .parent_checkpoint = parent,
        .op = null,
        .hosts = .{},
    }) catch |err| switch (err) {
        error.Full => return error.CountersExhausted,
    };
    try emit(ctx, .{ .computer_added = .{
        .computer = id,
        .name = name,
        .role = role,
        .state = .setting_up,
        .network_mode = mode,
        .parent_checkpoint = parent,
        .op = null,
    } });
}

const Control = enum { start, stop, pause, @"resume", drop };

const Target = union(enum) {
    to: api.ComputerState,
    refused: api.ErrorCode,
};

/// The state a computer moves to when `control_kind` starts on it, or the refusal.
fn controlTarget(control_kind: Control, role: api.Role, current: api.ComputerState) Target {
    return switch (control_kind) {
        .start => switch (current) {
            .stopped => .{ .to = .starting },
            .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring => .{ .refused = .invalid_state },
        },
        .stop => switch (current) {
            .running, .paused => .{ .to = .stopping },
            .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => .{ .refused = .invalid_state },
        },
        .pause => switch (current) {
            .running => .{ .to = .pausing },
            .setting_up, .stopped, .starting, .stopping, .pausing, .paused, .resuming, .dropping, .restoring => .{ .refused = .invalid_state },
        },
        .@"resume" => switch (current) {
            .paused => .{ .to = .resuming },
            .setting_up, .stopped, .starting, .running, .stopping, .pausing, .resuming, .dropping, .restoring => .{ .refused = .invalid_state },
        },
        .drop => switch (role) {
            .main => .{ .refused = .cannot_drop_main },
            .fork => switch (current) {
                .stopped => .{ .to = .dropping },
                .running, .paused => .{ .refused = .computer_running },
                .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => .{ .refused = .invalid_state },
            },
        },
    };
}

fn control(ctx: *Ctx, id: ids.ComputerId, control_kind: Control) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, id) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    switch (control_kind) {
        .drop => switch (c.role) {
            .main => return refuse(.cannot_drop_main),
            .fork => {},
        },
        .start, .stop, .pause, .@"resume" => {},
    }
    if (c.op != null) return refuse(.operation_under_way);
    const target = switch (controlTarget(control_kind, c.role, c.state)) {
        .to => |s| s,
        .refused => |code| return refuse(code),
    };
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const before = c.state;
    c.state = target;
    try emit(ctx, .{ .computer_state = .{ .computer = id, .state = target } });
    const ref: api.ComputerRef = .{ .computer = id };
    const kind: api.OperationKind, const effect: Effect = switch (control_kind) {
        .start => .{ .start, .{ .start_computer = ref } },
        .stop => .{ .stop, .{ .stop_computer = ref } },
        .pause => .{ .pause, .{ .pause_computer = ref } },
        .@"resume" => .{ .@"resume", .{ .resume_computer = ref } },
        .drop => .{ .drop, .{ .drop_computer = ref } },
    };
    const op = try startOperation(ctx, id, kind, effect, before, true);
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// network
// ---------------------------------------------------------------------------------------------

fn setMode(ctx: *Ctx, a: api.SetMode) Error!api.Reply {
    if (state_mod.indexOf(&ctx.state.computers, a.computer) == null) return refuse(.unknown_computer);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .set_mode, .{ .update_network_mode = a }, null, false);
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
    if (hostIndex(c, &a.host) != null) return accept(.{});
    if (c.hosts.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .allow_host, .{ .allow_host = a.* }, null, false);
    return accept(.{ .op = op });
}

fn revokeHost(ctx: *Ctx, a: *const api.HostChange) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (hostIndex(&ctx.state.computers.items[i], &a.host) == null) return accept(.{});
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .revoke_host, .{ .revoke_host = a.* }, null, false);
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
    state.secrets.append(.{ .id = id, .name = a.name, .hosts = a.allowed_hosts }) catch |err| switch (err) {
        error.Full => return error.CountersExhausted,
    };
    try emit(ctx, .{ .secret_added = .{ .secret = id, .name = a.name } });
    for (a.allowed_hosts.constSlice()) |*host| {
        try emit(ctx, .{ .secret_host = .{ .secret = id, .host = host.* } });
    }
    return accept(.{ .secret = id });
}

fn attachSecret(ctx: *Ctx, a: *const api.Attach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    if (state_mod.indexOf(&state.computers, a.computer) == null) return refuse(.unknown_computer);
    for (state.attachments.constSlice()) |*row| {
        if (row.computer == a.computer and (row.secret == a.secret or row.env_var.eql(&a.env_var))) {
            return refuse(.invalid_input);
        }
    }
    if (state.attachments.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .attach_secret, .{ .attach_secret = a.* }, null, false);
    return accept(.{ .op = op, .secret = a.secret, .computer = a.computer });
}

fn detachSecret(ctx: *Ctx, a: api.Detach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    if (state_mod.indexOf(&state.computers, a.computer) == null) return refuse(.unknown_computer);
    if (state_mod.indexOfAttachment(state, a.secret, a.computer) == null) return refuse(.invalid_input);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .detach_secret, .{ .detach_secret = a }, null, false);
    return accept(.{ .op = op });
}

fn deleteSecret(ctx: *Ctx, secret: ids.SecretId) Error!api.Reply {
    if (state_mod.indexOf(&ctx.state.secrets, secret) == null) return refuse(.unknown_secret);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, null, .delete_secret, .{ .delete_secret = .{ .secret = secret } }, null, false);
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// checkpoints
// ---------------------------------------------------------------------------------------------

/// Whether a computer is in a state an operation on its disk may start from.
fn settled(s: api.ComputerState) bool {
    return switch (s) {
        .stopped, .running, .paused => true,
        .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => false,
    };
}

fn createCheckpoint(ctx: *Ctx, a: *const api.CheckpointCreate) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (c.op != null) return refuse(.operation_under_way);
    if (!settled(c.state)) return refuse(.invalid_state);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint);
    const op = try startOperation(ctx, a.computer, .create_checkpoint, .{ .create_checkpoint = .{
        .computer = a.computer,
        .checkpoint = checkpoint,
        .label = a.label,
    } }, null, true);
    return accept(.{ .op = op, .checkpoint = checkpoint });
}

fn restoreCheckpoint(ctx: *Ctx, a: api.Restore) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (c.op != null) return refuse(.operation_under_way);
    if (!issued(a.checkpoint, state)) return refuse(.unknown_checkpoint);
    if (!settled(c.state)) return refuse(.invalid_state);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const before = c.state;
    c.state = .restoring;
    try emit(ctx, .{ .computer_state = .{ .computer = a.computer, .state = .restoring } });
    const op = try startOperation(ctx, a.computer, .restore_checkpoint, .{ .restore_checkpoint = a }, before, true);
    return accept(.{ .op = op });
}

fn fork(ctx: *Ctx, a: *const api.Fork) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (!issued(a.checkpoint, state)) return refuse(.unknown_checkpoint);
    for (state.computers.constSlice()) |*c| {
        if (c.name.eql(&a.name)) return refuse(.invalid_input);
    }
    if (state.computers.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    // A fork keeps its source's network mode and starts with no allowed host: it never has more
    // access than it is given.
    const mode = state.computers.items[i].network_mode;
    const id = try nextId(ids.ComputerId, &state.next.computer);
    try addComputer(ctx, id, a.name, .fork, mode, a.checkpoint);
    const op = try startOperation(ctx, id, .fork, .{ .fork_computer = .{
        .source = a.computer,
        .checkpoint = a.checkpoint,
        .fork = id,
        .name = a.name,
    } }, null, true);
    return accept(.{ .op = op, .computer = id });
}

// ---------------------------------------------------------------------------------------------
// links and ports
// ---------------------------------------------------------------------------------------------

fn expired(state: *const State, link: *const api.LinkRow) bool {
    return state.awake_ns -| link.requested_awake_ns >= limits.link_ttl_ns;
}

fn portBusy(state: *const State, computer: ids.ComputerId, guest_port: u16) bool {
    for (state.ports.constSlice()) |*p| {
        if (p.computer == computer and p.guest_port == guest_port) return true;
    }
    return false;
}

/// The lowest host port no port holds. There is one while the table of ports is not full.
fn freeHostPort(state: *const State) Error!u16 {
    var candidate: u16 = limits.host_port_first;
    var tries: usize = 0;
    while (tries <= limits.ports) : (tries += 1) {
        var taken = false;
        for (state.ports.constSlice()) |*p| {
            if (p.host_port == candidate) taken = true;
        }
        if (!taken) return candidate;
        candidate = checked.add(u16, candidate, 1) catch |err| switch (err) {
            error.Overflow => return error.CountersExhausted,
        };
    }
    return error.CountersExhausted;
}

fn addPort(ctx: *Ctx, computer: ids.ComputerId, guest_port: u16, kind: api.PortKind) Error!effects.OpenPort {
    const state = ctx.state;
    const id = try nextId(ids.PortId, &state.next.port);
    const row: api.PortRow = .{
        .id = id,
        .computer = computer,
        .guest_port = guest_port,
        .host_port = try freeHostPort(state),
        .kind = kind,
        .state = .opening,
    };
    state.ports.append(row) catch |err| switch (err) {
        error.Full => return error.CountersExhausted,
    };
    try emit(ctx, .{ .port_opening = row });
    return .{ .port = id, .computer = computer, .guest_port = guest_port, .host_port = row.host_port, .kind = kind };
}

fn approveLink(ctx: *Ctx, id: ids.LinkId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.links, id) orelse return refuse(.unknown_link);
    const link = state.links.items[i];
    if (expired(state, &link)) return refuse(.expired);
    if (link.callback_port) |guest_port| {
        if (portBusy(state, link.computer, guest_port)) return refuse(.port_busy);
        if (state.ports.isFull()) return refuse(.table_full);
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    state.links.orderedRemove(i);
    try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .approved } });
    const open: effects.OpenLink = .{ .link = id, .computer = link.computer, .url = link.url };
    if (link.callback_port) |guest_port| {
        const port = try addPort(ctx, link.computer, guest_port, .oneshot_callback);
        const op = try startOperation(ctx, link.computer, .open_link, .{ .open_link_and_callback = .{
            .link = open,
            .port = port,
        } }, null, false);
        return accept(.{ .op = op, .link = id, .port = port.port, .host_port = port.host_port });
    }
    const op = try startOperation(ctx, link.computer, .open_link, .{ .open_link = open }, null, false);
    return accept(.{ .op = op, .link = id });
}

fn denyLink(ctx: *Ctx, id: ids.LinkId) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.links, id) orelse return refuse(.unknown_link);
    ctx.state.links.orderedRemove(i);
    try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .denied } });
    return accept(.{ .link = id });
}

fn openPort(ctx: *Ctx, a: api.PortOpen) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.computers, a.computer) == null) return refuse(.unknown_computer);
    switch (a.kind) {
        .oneshot_callback => {},
        // Persistent ports wait for isolated browser previews, after MVP (`mvp-api`).
        .forward => return refuse(.not_supported_in_mvp),
    }
    if (portBusy(state, a.computer, a.guest_port)) return refuse(.port_busy);
    if (state.ports.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const port = try addPort(ctx, a.computer, a.guest_port, a.kind);
    const op = try startOperation(ctx, a.computer, .open_port, .{ .open_port = port }, null, false);
    return accept(.{ .op = op, .port = port.port, .host_port = port.host_port });
}

fn closePort(ctx: *Ctx, id: ids.PortId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.ports, id) orelse return refuse(.unknown_port);
    const p = &state.ports.items[i];
    switch (p.state) {
        .open => {},
        .opening, .closing => return refuse(.operation_under_way),
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    p.state = .closing;
    const computer = p.computer;
    try emit(ctx, .{ .port_state = .{ .port = id, .state = .closing } });
    const op = try startOperation(ctx, computer, .close_port, .{ .close_port = .{ .port = id } }, null, false);
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// Driver results
// ---------------------------------------------------------------------------------------------

fn driverResult(ctx: *Ctx, r: effects.DriverResult) Error!void {
    const state = ctx.state;
    // A result for an effect no longer under way, or for another operation, changes nothing.
    const ei = state_mod.indexOf(&state.effects, r.effect) orelse return;
    const row = state.effects.items[ei];
    if (row.op != r.op) return;
    const oi = state_mod.indexOf(&state.operations, row.op) orelse return;
    const op = state.operations.items[oi];
    state.effects.orderedRemove(ei);
    state.operations.orderedRemove(oi);
    if (op.computer) |id| {
        if (state_mod.indexOf(&state.computers, id)) |ci| {
            if (state.computers.items[ci].op) |held| {
                if (held == op.id) state.computers.items[ci].op = null;
            }
        }
    }
    const done = switch (r.outcome) {
        .ok => true,
        .failed => false,
    };
    const outcome = try finish(ctx, &row.effect, &op, done);
    try emit(ctx, .{ .operation_finished = .{ .op = op.id, .outcome = outcome } });
}

fn setComputerState(ctx: *Ctx, id: ids.ComputerId, to: api.ComputerState) Error!void {
    const i = state_mod.indexOf(&ctx.state.computers, id) orelse return;
    ctx.state.computers.items[i].state = to;
    try emit(ctx, .{ .computer_state = .{ .computer = id, .state = to } });
}

/// Removes a computer and every row that belongs to it.
fn removeComputer(ctx: *Ctx, id: ids.ComputerId) Error!void {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, id) orelse return;
    state.computers.orderedRemove(i);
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
    const i = state_mod.indexOf(&ctx.state.ports, id) orelse return;
    ctx.state.ports.orderedRemove(i);
    try emit(ctx, .{ .port_closed = .{ .port = id } });
}

fn setPortState(ctx: *Ctx, id: ids.PortId, to: api.PortState) Error!void {
    const i = state_mod.indexOf(&ctx.state.ports, id) orelse return;
    ctx.state.ports.items[i].state = to;
    try emit(ctx, .{ .port_state = .{ .port = id, .state = to } });
}

fn restoreBefore(ctx: *Ctx, op: *const state_mod.Operation, id: ids.ComputerId) Error!void {
    if (op.before) |before| try setComputerState(ctx, id, before);
}

/// Carries out what a driver's answer means, and says how the operation ended.
fn finish(ctx: *Ctx, effect: *const Effect, op: *const state_mod.Operation, done: bool) Error!api.OperationOutcome {
    const state = ctx.state;
    const outcome: api.OperationOutcome = if (done) .done else .failed;
    switch (effect.*) {
        .setup_computer => |e| if (done) try setComputerState(ctx, e.computer, .stopped) else try removeComputer(ctx, e.computer),
        .fork_computer => |e| if (done) try setComputerState(ctx, e.fork, .stopped) else try removeComputer(ctx, e.fork),
        .start_computer => |e| if (done) try setComputerState(ctx, e.computer, .running) else try restoreBefore(ctx, op, e.computer),
        .stop_computer => |e| if (done) try setComputerState(ctx, e.computer, .stopped) else try restoreBefore(ctx, op, e.computer),
        .pause_computer => |e| if (done) try setComputerState(ctx, e.computer, .paused) else try restoreBefore(ctx, op, e.computer),
        .resume_computer => |e| if (done) try setComputerState(ctx, e.computer, .running) else try restoreBefore(ctx, op, e.computer),
        .drop_computer => |e| if (done) try removeComputer(ctx, e.computer) else try restoreBefore(ctx, op, e.computer),
        .update_network_mode => |e| if (done) {
            const i = state_mod.indexOf(&state.computers, e.computer) orelse return .failed;
            state.computers.items[i].network_mode = e.mode;
            try emit(ctx, .{ .network_mode = e });
        },
        .allow_host => |*e| if (done) {
            const i = state_mod.indexOf(&state.computers, e.computer) orelse return .failed;
            const c = &state.computers.items[i];
            if (hostIndex(c, &e.host) == null) {
                c.hosts.append(e.host) catch |err| switch (err) {
                    error.Full => return .failed,
                };
                try emit(ctx, .{ .host_allowed = e.* });
            }
        },
        .revoke_host => |*e| if (done) {
            const i = state_mod.indexOf(&state.computers, e.computer) orelse return outcome;
            const c = &state.computers.items[i];
            if (hostIndex(c, &e.host)) |h| {
                c.hosts.orderedRemove(h);
                try emit(ctx, .{ .host_revoked = e.* });
            }
        },
        .attach_secret => |*e| if (done) {
            if (state_mod.indexOf(&state.secrets, e.secret) == null) return .failed;
            if (state_mod.indexOf(&state.computers, e.computer) == null) return .failed;
            for (state.attachments.constSlice()) |*row| {
                if (row.computer == e.computer and (row.secret == e.secret or row.env_var.eql(&e.env_var))) return .failed;
            }
            state.attachments.append(.{ .secret = e.secret, .computer = e.computer, .env_var = e.env_var }) catch |err| switch (err) {
                error.Full => return .failed,
            };
            try emit(ctx, .{ .secret_attached = e.* });
        },
        .detach_secret => |e| if (done) {
            if (state_mod.indexOfAttachment(state, e.secret, e.computer)) |i| {
                state.attachments.orderedRemove(i);
                try emit(ctx, .{ .secret_detached = e });
            }
        },
        .delete_secret => |e| if (done) {
            const i = state_mod.indexOf(&state.secrets, e.secret) orelse return outcome;
            state.secrets.orderedRemove(i);
            var a: usize = 0;
            while (a < state.attachments.len) {
                if (state.attachments.items[a].secret == e.secret) {
                    state.attachments.orderedRemove(a);
                } else {
                    a += 1;
                }
            }
            try emit(ctx, .{ .secret_deleted = e });
        },
        .create_checkpoint => |e| if (done) {
            const i = state_mod.indexOf(&state.computers, e.computer) orelse return .failed;
            state.computers.items[i].last_checkpoint = e.checkpoint;
            try emit(ctx, .{ .computer_checkpoint = .{ .computer = e.computer, .checkpoint = e.checkpoint } });
        },
        .restore_checkpoint => |e| {
            try restoreBefore(ctx, op, e.computer);
            if (done) {
                const i = state_mod.indexOf(&state.computers, e.computer) orelse return .failed;
                state.computers.items[i].last_checkpoint = e.checkpoint;
                try emit(ctx, .{ .computer_checkpoint = .{ .computer = e.computer, .checkpoint = e.checkpoint } });
            }
        },
        .open_link => {},
        .open_link_and_callback => |*e| if (done) try setPortState(ctx, e.port.port, .open) else try removePort(ctx, e.port.port),
        .open_port => |e| if (done) try setPortState(ctx, e.port, .open) else try removePort(ctx, e.port),
        .close_port => |e| if (done) try removePort(ctx, e.port) else try setPortState(ctx, e.port, .open),
    }
    return outcome;
}

// ---------------------------------------------------------------------------------------------
// Observations and the clock
// ---------------------------------------------------------------------------------------------

fn observation(ctx: *Ctx, o: *const input.Observation) Error!void {
    const state = ctx.state;
    switch (o.*) {
        .link_requested => |*l| {
            if (state_mod.indexOf(&state.computers, l.computer) == null) return;
            if (state.links.isFull()) {
                // The oldest pending link makes room, and says so.
                const oldest = state.links.items[0].id;
                state.links.orderedRemove(0);
                try emit(ctx, .{ .link_resolved = .{ .link = oldest, .outcome = .expired } });
            }
            const row: api.LinkRow = .{
                .id = try nextId(ids.LinkId, &state.next.link),
                .computer = l.computer,
                .url = l.url,
                .callback_port = l.callback_port,
                .requested_awake_ns = state.awake_ns,
            };
            state.links.append(row) catch |err| switch (err) {
                error.Full => return error.CountersExhausted,
            };
            try emit(ctx, .{ .link_requested = row });
        },
        .port_finished => |ref| {
            const i = state_mod.indexOf(&state.ports, ref.port) orelse return;
            const p = &state.ports.items[i];
            switch (p.kind) {
                .oneshot_callback => {},
                .forward => return,
            }
            switch (p.state) {
                .open => try removePort(ctx, ref.port),
                .opening, .closing => {},
            }
        },
    }
}

fn clock(ctx: *Ctx, c: input.Clock) Error!void {
    const state = ctx.state;
    if (c.awake_ns <= state.awake_ns) return;
    state.awake_ns = c.awake_ns;
    ctx.out.changed = true;
    var i: usize = 0;
    while (i < state.links.len) {
        if (expired(state, &state.links.items[i])) {
            const id = state.links.items[i].id;
            state.links.orderedRemove(i);
            try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .expired } });
        } else {
            i += 1;
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

const Harness = struct {
    state: *State,
    view: *projection.Projection,
    out: Outputs = .{},
    buf: [8192]u8 = undefined,

    fn init() !Harness {
        const state = try testing.allocator.create(State);
        state.init(ids.make(ids.HistoryId, 7));
        const view = try testing.allocator.create(projection.Projection);
        view.fill(state);
        return .{ .state = state, .view = view };
    }

    fn deinit(h: *Harness) void {
        testing.allocator.destroy(h.state);
        testing.allocator.destroy(h.view);
    }

    fn run(h: *Harness, raw: input.Raw) !void {
        const in = try input.validate(&raw);
        try apply(h.state, &in, &h.out);
    }

    fn register(h: *Harness) !ids.SessionId {
        try h.run(.{ .frame = .{ .origin = .host, .header = try header(.register, 0, 0, ""), .body = "" } });
        return switch (h.out.answer.?) {
            .registered => |id| id,
            .reply => error.TestUnexpectedResult,
        };
    }

    fn call(h: *Harness, session: ids.SessionId, number: u64, c: api.Call) !api.Reply {
        const body = try api.encodeToBuffer(api.Call, &c, &h.buf);
        try h.run(.{ .frame = .{ .origin = .host, .header = try header(.request, ids.raw(session), number, body), .body = body } });
        return switch (h.out.answer.?) {
            .reply => |r| r,
            .registered => error.TestUnexpectedResult,
        };
    }

    fn driverOk(h: *Harness) !void {
        const row = h.out.effects.constSlice()[0];
        try h.run(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = .ok } });
    }

    /// Brings the client view up to date and checks it equals the engine's state.
    fn follow(h: *Harness) !void {
        var batch: events.Batch = undefined;
        switch (events.read(.none, &h.state.ring, h.state.history, h.view.history, h.view.seq, &batch)) {
            .events => for (batch.constSlice()) |*record| try h.view.apply(record),
            .resync => h.view.fill(h.state),
        }
        const fresh = try testing.allocator.create(projection.Projection);
        defer testing.allocator.destroy(fresh);
        fresh.fill(h.state);
        try testing.expectEqualSlices(u8, &projection.digest(fresh), &projection.digest(h.view));
    }
};

fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) checked.Overflow!api.Header {
    return .{
        .version = api.version,
        .kind = kind,
        .body_size = try checked.narrow(u32, body.len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
    };
}

fn acceptedOf(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => error.TestUnexpectedResult,
    };
}

test "a call runs once, its repeat changes nothing, and a client follows every change" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    try h.follow();

    const setup_call: api.Call = .{ .computers = .{ .setup = .{ .name = try api.Name.init("main"), .network_mode = .limited } } };
    const first = try acceptedOf(try h.call(s, 1, setup_call));
    const main = first.computer.?;
    try testing.expectEqual(@as(u16, 1), h.out.effects.len);
    try h.follow();

    // The reply is lost; the caller repeats the call while the operation is still under way.
    const before_seq = h.state.ring.last;
    const before = api.digest(State, h.state);
    const again = try h.call(s, 1, setup_call);
    try testing.expectEqualDeep(api.Reply{ .accepted = first }, again);
    try testing.expect(!h.out.changed);
    try testing.expectEqual(@as(u16, 0), h.out.effects.len);
    try testing.expectEqual(before_seq, h.state.ring.last);
    try testing.expectEqualSlices(u8, &before, &api.digest(State, h.state));

    // The same number with other content, and an older number, are refused and change nothing.
    const other: api.Call = .{ .computers = .{ .setup = .{ .name = try api.Name.init("other"), .network_mode = .open } } };
    try testing.expectEqual(api.Reply{ .refused = .content_differs }, try h.call(s, 1, other));
    try testing.expectEqual(api.Reply{ .refused = .invalid_input }, try h.call(s, 3, other));
    try testing.expectEqualSlices(u8, &before, &api.digest(State, h.state));

    // The driver finishes the setup; main starts.
    _ = try h.call(s, 1, setup_call);
    try h.run(.{ .driver = .{ .effect = ids.make(ids.EffectId, 1), .op = first.op.?, .outcome = .ok } });
    try h.follow();
    const start: api.Call = .{ .computers = .{ .start = .{ .computer = main } } };
    _ = try acceptedOf(try h.call(s, 2, start));
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(api.Reply{ .refused = .number_too_low }, try h.call(s, 1, setup_call));
    try testing.expectEqual(api.ComputerState.running, h.state.computers.items[0].state);

    // A refused call is answered, numbered, and kept for its repeat.
    try testing.expectEqual(api.Reply{ .refused = .invalid_state }, try h.call(s, 3, start));
    try testing.expectEqual(api.Reply{ .refused = .invalid_state }, try h.call(s, 3, start));
    try h.follow();

    // A stale driver result changes nothing.
    try h.run(.{ .driver = .{ .effect = ids.make(ids.EffectId, 1), .op = first.op.?, .outcome = .ok } });
    try testing.expect(!h.out.changed);

    // A call from inside a computer is refused in MVP.
    const body = try api.encodeToBuffer(api.Call, &start, &h.buf);
    try h.run(.{ .frame = .{ .origin = .computer, .header = try header(.request, ids.raw(s), 4, body), .body = body } });
    try testing.expectEqual(api.Reply{ .refused = .not_allowed }, h.out.answer.?.reply);
}

test "links, callback ports, secrets and hosts follow their events" {
    var h = try Harness.init();
    defer h.deinit();
    const s = try h.register();
    const main = (try acceptedOf(try h.call(s, 1, .{ .computers = .{ .setup = .{ .name = try api.Name.init("main"), .network_mode = .limited } } }))).computer.?;
    try h.driverOk();

    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const added = try acceptedOf(try h.call(s, 2, .{ .secrets = .{ .add = .{
        .name = try api.SecretName.init("github"),
        .allowed_hosts = hosts,
        .value = try api.SecretValue.init("ghp_secret_value"),
    } } }));
    _ = try acceptedOf(try h.call(s, 3, .{ .secrets = .{ .attach = .{
        .secret = added.secret.?,
        .computer = main,
        .env_var = try api.EnvVar.init("GITHUB_TOKEN"),
    } } }));
    try h.driverOk();
    _ = try acceptedOf(try h.call(s, 4, .{ .network = .{ .allow_host = .{ .computer = main, .host = try api.Host.init("pypi.org") } } }));
    try h.driverOk();
    try h.follow();
    try testing.expectEqual(@as(u16, 1), h.state.attachments.len);
    try testing.expectEqual(@as(u16, 1), h.state.computers.items[0].hosts.len);

    try h.run(.{ .observation = .{ .link_requested = .{
        .computer = main,
        .url = try api.Url.init("https://accounts.example.com/auth?redirect_uri=http://127.0.0.1:8085/cb"),
        .callback_port = 8085,
    } } });
    const link = h.state.links.items[0].id;
    const approved = try acceptedOf(try h.call(s, 5, .{ .links = .{ .approve = .{ .link = link } } }));
    try testing.expectEqual(limits.host_port_first, approved.host_port.?);
    try h.driverOk();
    try h.follow();
    try h.run(.{ .observation = .{ .port_finished = .{ .port = approved.port.? } } });
    try testing.expectEqual(@as(u16, 0), h.state.ports.len);
    try testing.expectEqual(api.Reply{ .refused = .not_supported_in_mvp }, try h.call(s, 6, .{ .ports = .{ .open = .{ .computer = main, .guest_port = 3000, .kind = .forward } } }));

    // A link left unanswered expires with the clock.
    try h.run(.{ .observation = .{ .link_requested = .{ .computer = main, .url = try api.Url.init("https://example.com"), .callback_port = null } } });
    try h.run(.{ .clock = .{ .awake_ns = limits.link_ttl_ns + 1 } });
    try testing.expectEqual(@as(u16, 0), h.state.links.len);
    try h.follow();

    // The secret's value is in no saved byte of the core.
    const saved = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved);
    const bytes = try codec.encodeState(h.state, 1, saved);
    try testing.expect(std.mem.indexOf(u8, bytes, "ghp_secret_value") == null);
}

test "a saved state and its log replay to the same state, and a torn tail is dropped" {
    var h = try Harness.init();
    defer h.deinit();
    const saved = try testing.allocator.alloc(u8, codec.state_size_max);
    defer testing.allocator.free(saved);
    const saved_bytes = try codec.encodeState(h.state, 1, saved);

    var slots: [4][limits.log_slot_size]u8 = undefined;
    var written: [4][]const u8 = undefined;
    const s = try h.register();
    const calls = [_]api.Call{
        .{ .computers = .{ .setup = .{ .name = try api.Name.init("main"), .network_mode = .closed } } },
        .{ .computers = .{ .start = .{ .computer = ids.make(ids.ComputerId, 9) } } },
    };
    // Slot 0 holds the register; replay it from the raw input again.
    {
        const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = try header(.register, 0, 0, ""), .body = "" } };
        const in = try input.validate(&raw);
        written[0] = try codec.encodeSlot(.{ .input = 1, .save = 1, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &in.body, &slots[0]);
    }
    for (calls, 0..) |c, i| {
        const body = try api.encodeToBuffer(api.Call, &c, &h.buf);
        const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = try header(.request, ids.raw(s), i + 1, body), .body = body } };
        const in = try input.validate(&raw);
        try apply(h.state, &in, &h.out);
        written[i + 1] = try codec.encodeSlot(.{ .input = h.state.last_input, .save = 1, .history = h.state.history, .wall_ns = 0, .awake_ns = 0 }, &in.body, &slots[i + 1]);
    }
    const expected = api.digest(State, h.state);

    const back = try testing.allocator.create(State);
    defer testing.allocator.destroy(back);
    const replayed = try codec.replay(.none, back, saved_bytes, written[0..3]);
    try testing.expectEqual(@as(usize, 3), replayed.applied);
    try testing.expectEqualSlices(u8, &expected, &api.digest(State, back));

    // A torn last write is dropped; a damaged slot before a good one is refused.
    var torn = slots[3];
    torn[100] ^= 0xff;
    written[3] = torn[0..written[2].len];
    const with_tail = try codec.replay(.none, back, saved_bytes, written[0..4]);
    try testing.expect(with_tail.dropped_torn_tail);
    try testing.expectEqualSlices(u8, &expected, &api.digest(State, back));
    var damaged = slots[1];
    damaged[60] ^= 0xff;
    const middle = [_][]const u8{ written[0], damaged[0..written[1].len], written[2] };
    try testing.expectError(error.LogDamaged, codec.replay(.none, back, saved_bytes, &middle));

    // Unknown formats are refused by name.
    var newer: [limits.log_slot_size]u8 = slots[1];
    std.mem.writeInt(u16, newer[32..34], 2, .little);
    var body: input.Body = undefined;
    try testing.expectError(error.LogDamaged, codec.decodeSlot(newer[0..written[1].len], &body));
    const newer_state = try testing.allocator.dupe(u8, saved_bytes);
    defer testing.allocator.free(newer_state);
    std.mem.writeInt(u16, newer_state[8..10], 2, .little);
    try testing.expectError(error.VersionUnsupported, codec.decodeState(newer_state, back));
    newer_state[8] = 1;
    newer_state[200] ^= 1;
    try testing.expectError(error.StateDamaged, codec.decodeState(newer_state, back));
}

test "a read of the ring never hands out a hole" {
    var h = try Harness.init();
    defer h.deinit();
    // Fill the ring past its size with refused calls, one event each.
    const s = try h.register();
    var number: u64 = 1;
    while (h.state.ring.last < limits.events + 10) : (number += 1) {
        _ = try h.call(s, number, .{ .computers = .{ .start = .{ .computer = ids.make(ids.ComputerId, 99) } } });
    }
    var batch: events.Batch = undefined;
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, h.state.history, h.state.history, ids.make(ids.EventSeq, 1), &batch));
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, h.state.history, ids.make(ids.HistoryId, 8), h.state.lastEvent(), &batch));
    try testing.expectEqual(events.Read.resync, events.read(.none, &h.state.ring, h.state.history, h.state.history, ids.make(ids.EventSeq, h.state.ring.last + 1), &batch));
    const oldest = h.state.ring.oldest();
    try testing.expectEqual(events.Read.events, events.read(.none, &h.state.ring, h.state.history, h.state.history, ids.make(ids.EventSeq, oldest - 1), &batch));
    try testing.expectEqual(oldest, ids.raw(batch.items[0].seq));
}
