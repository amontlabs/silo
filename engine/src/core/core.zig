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
        if (out.first_event != 0) state.ring.markEnd();
    }
    out.deadline_awake_ns = deadline(state);
}

/// When the core next needs the clock: now, if links are already due, or when the next one is.
fn deadline(state: *const State) ?u64 {
    var next: ?u64 = null;
    for (state.links.constSlice()) |*link| {
        const due = link.requested_awake_ns +| limits.link_ttl_ns;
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
    if (ctx.out.first_event == 0) ctx.out.first_event = seq;
    ctx.out.last_event = seq;
    // One input's events fit in one message (`limits.events_per_input_max`).
    std.debug.assert(seq - ctx.out.first_event < limits.events_per_input_max);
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
    state.operations.append(.{ .id = op, .computer = computer, .kind = kind, .effect = effect_id, .before = before, .port_finished = false }) catch |err| switch (err) {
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

/// Whether a checkpoint may exist: it was handed out, its creation is not under way, and it did
/// not lately fail. The catalog on disk answers for the rest.
fn knownCheckpoint(checkpoint: ids.CheckpointId, state: *const State) bool {
    const raw = ids.raw(checkpoint);
    if (raw == 0 or raw >= state.next.checkpoint) return false;
    for (state.failed_checkpoints.constSlice()) |failed| {
        if (failed == checkpoint) return false;
    }
    for (state.effects.constSlice()) |*row| {
        if (touches(&row.effect).checkpoint_created) |created| {
            if (created == checkpoint) return false;
        }
    }
    return true;
}

/// What an effect under way works on, to refuse a call that would race with it.
const Touch = struct {
    computer: ?ids.ComputerId = null,
    secret: ?ids.SecretId = null,
    host: ?*const api.Host = null,
    env_var: ?*const api.EnvVar = null,
    port: ?ids.PortId = null,
    /// For a fork: the computer it is made from, which the fork reads while it is under way.
    source: ?ids.ComputerId = null,
    checkpoint_created: ?ids.CheckpointId = null,
    kind: enum { computer, network_mode, host, attachment, secret, checkpoint, link, port },
    /// For `host`: whether it allows; for `attachment`: whether it attaches.
    adds: bool = false,
};

fn touches(effect: *const Effect) Touch {
    return switch (effect.*) {
        .setup_computer => |*e| .{ .computer = e.computer, .kind = .computer },
        .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => |e| .{ .computer = e.computer, .kind = .computer },
        .update_network_mode => |e| .{ .computer = e.computer, .kind = .network_mode },
        .allow_host => |*e| .{ .computer = e.computer, .host = &e.host, .kind = .host, .adds = true },
        .revoke_host => |*e| .{ .computer = e.computer, .host = &e.host, .kind = .host },
        .attach_secret => |*e| .{ .computer = e.computer, .secret = e.secret, .env_var = &e.env_var, .kind = .attachment, .adds = true },
        .detach_secret => |e| .{ .computer = e.computer, .secret = e.secret, .kind = .attachment },
        .delete_secret => |e| .{ .secret = e.secret, .kind = .secret },
        .create_checkpoint => |*e| .{ .computer = e.computer, .checkpoint_created = e.checkpoint, .kind = .checkpoint },
        .restore_checkpoint => |e| .{ .computer = e.computer, .kind = .checkpoint },
        .fork_computer => |*e| .{ .computer = e.fork, .source = e.source, .kind = .computer },
        .open_link => |*e| .{ .computer = e.computer, .kind = .link },
        .open_link_and_callback => |*e| .{ .computer = e.link.computer, .port = e.port.port, .kind = .port },
        .open_port => |e| .{ .computer = e.computer, .port = e.port, .kind = .port },
        .close_port => |e| .{ .port = e.port, .kind = .port },
    };
}

fn sameComputer(a: ?ids.ComputerId, b: ids.ComputerId) bool {
    return if (a) |id| id == b else false;
}

fn sameSecret(a: ?ids.SecretId, b: ids.SecretId) bool {
    return if (a) |id| id == b else false;
}

/// Effects under way on host `host` of `computer`, and how many of them allow it.
fn pendingHost(state: *const State, computer: ids.ComputerId, host: *const api.Host) struct { same: bool, allows: usize } {
    var same = false;
    var allows: usize = 0;
    for (state.effects.constSlice()) |*row| {
        const t = touches(&row.effect);
        switch (t.kind) {
            .host => {},
            .computer, .network_mode, .attachment, .secret, .checkpoint, .link, .port => continue,
        }
        if (!sameComputer(t.computer, computer)) continue;
        if (t.adds) allows += 1;
        if (t.host.?.eql(host)) same = true;
    }
    return .{ .same = same, .allows = allows };
}

fn pendingMode(state: *const State, computer: ids.ComputerId) bool {
    for (state.effects.constSlice()) |*row| {
        const t = touches(&row.effect);
        switch (t.kind) {
            .network_mode => if (sameComputer(t.computer, computer)) return true,
            .computer, .host, .attachment, .secret, .checkpoint, .link, .port => {},
        }
    }
    return false;
}

/// Whether an effect under way changes secret `secret` (or, when `computer` is given, its
/// attachment to that computer), or attaches a secret as `env_var` on `computer`; and how many
/// attachments are under way.
fn pendingSecret(state: *const State, secret: ids.SecretId, computer: ?ids.ComputerId, env_var: ?*const api.EnvVar) struct { conflict: bool, attaches: usize } {
    var conflict = false;
    var attaches: usize = 0;
    for (state.effects.constSlice()) |*row| {
        const t = touches(&row.effect);
        switch (t.kind) {
            .secret => if (sameSecret(t.secret, secret)) {
                conflict = true;
            },
            .attachment => {
                if (t.adds) attaches += 1;
                if (sameSecret(t.secret, secret)) {
                    if (computer) |c| {
                        if (sameComputer(t.computer, c)) conflict = true;
                    } else {
                        conflict = true;
                    }
                }
                if (env_var) |env| {
                    if (t.env_var) |pending_env| {
                        if (sameComputer(t.computer, computer.?) and pending_env.eql(env)) conflict = true;
                    }
                }
            },
            .computer, .network_mode, .host, .checkpoint, .link, .port => {},
        }
    }
    return .{ .conflict = conflict, .attaches = attaches };
}

/// Whether any operation is under way on `computer`.
/// Whether any effect under way works on `computer`: on it, on one of its ports, or reading it
/// to make a fork.
fn pendingOnComputer(state: *const State, computer: ids.ComputerId) bool {
    for (state.effects.constSlice()) |*row| {
        const t = touches(&row.effect);
        if (sameComputer(t.computer, computer) or sameComputer(t.source, computer)) return true;
        if (t.port) |port| {
            if (state_mod.indexOf(&state.ports, port)) |i| {
                if (state.ports.items[i].computer == computer) return true;
            }
        }
    }
    return false;
}

/// Whether `computer` is being dropped. Nothing new starts on a computer being dropped.
fn dropPending(state: *const State, computer: ids.ComputerId) bool {
    for (state.effects.constSlice()) |*row| {
        switch (row.effect) {
            .drop_computer => |e| if (e.computer == computer) return true,
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
            .create_checkpoint, .restore_checkpoint, .fork_computer, .open_link, .open_link_and_callback, .open_port, .close_port => {},
        }
    }
    return false;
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
    switch (control_kind) {
        // A computer is dropped only with nothing under way on it.
        .drop => if (pendingOnComputer(state, id)) return refuse(.operation_under_way),
        .start, .stop, .pause, .@"resume" => {},
    }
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
    if (dropPending(ctx.state, a.computer) or pendingMode(ctx.state, a.computer)) return refuse(.operation_under_way);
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
    const pending = pendingHost(ctx.state, a.computer, &a.host);
    if (pending.same or dropPending(ctx.state, a.computer)) return refuse(.operation_under_way);
    if (hostIndex(c, &a.host) != null) return accept(.{});
    // Hosts being allowed count against the table, so their completion always has room.
    if (c.hosts.len + pending.allows >= limits.allowed_hosts_per_computer or !roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .allow_host, .{ .allow_host = a.* }, null, false);
    return accept(.{ .op = op });
}

fn revokeHost(ctx: *Ctx, a: *const api.HostChange) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    if (pendingHost(ctx.state, a.computer, &a.host).same or dropPending(ctx.state, a.computer)) return refuse(.operation_under_way);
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
    return accept(.{ .secret = id, .secret_name = a.name, .allowed_hosts = a.allowed_hosts });
}

fn attachSecret(ctx: *Ctx, a: *const api.Attach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    if (state_mod.indexOf(&state.computers, a.computer) == null) return refuse(.unknown_computer);
    const pending = pendingSecret(state, a.secret, a.computer, &a.env_var);
    if (pending.conflict or dropPending(state, a.computer)) return refuse(.operation_under_way);
    for (state.attachments.constSlice()) |*row| {
        if (row.computer == a.computer and (row.secret == a.secret or row.env_var.eql(&a.env_var))) {
            return refuse(.invalid_input);
        }
    }
    // Attachments under way count against the table, so their completion always has room.
    if (state.attachments.len + pending.attaches >= limits.secret_attachments or !roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .attach_secret, .{ .attach_secret = a.* }, null, false);
    return accept(.{ .op = op, .secret = a.secret, .computer = a.computer, .placeholder = api.placeholder(a.secret) });
}

fn detachSecret(ctx: *Ctx, a: api.Detach) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, a.secret) == null) return refuse(.unknown_secret);
    if (state_mod.indexOf(&state.computers, a.computer) == null) return refuse(.unknown_computer);
    if (pendingSecret(state, a.secret, a.computer, null).conflict or dropPending(state, a.computer)) return refuse(.operation_under_way);
    if (state_mod.indexOfAttachment(state, a.secret, a.computer) == null) return refuse(.invalid_input);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const op = try startOperation(ctx, a.computer, .detach_secret, .{ .detach_secret = a }, null, false);
    return accept(.{ .op = op });
}

fn deleteSecret(ctx: *Ctx, secret: ids.SecretId) Error!api.Reply {
    if (state_mod.indexOf(&ctx.state.secrets, secret) == null) return refuse(.unknown_secret);
    if (pendingSecret(ctx.state, secret, null, null).conflict) return refuse(.operation_under_way);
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
    if (c.op != null or dropPending(state, a.computer)) return refuse(.operation_under_way);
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
    if (c.op != null or dropPending(state, a.computer)) return refuse(.operation_under_way);
    if (!knownCheckpoint(a.checkpoint, state)) return refuse(.unknown_checkpoint);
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
    // A fork reads its source: never one being dropped.
    if (dropPending(state, a.computer)) return refuse(.operation_under_way);
    if (!knownCheckpoint(a.checkpoint, state)) return refuse(.unknown_checkpoint);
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
    if (dropPending(state, link.computer)) return refuse(.operation_under_way);
    if (expired(state, &link)) return refuse(.expired);
    // The browser on your Mac is sent back to `localhost` at the port of the `redirect_uri`, so
    // the callback port is that same port on your Mac, held by one computer at a time.
    if (link.callback_port) |port| {
        if (portBusy(state, link.computer, port) or hostPortTaken(state, port)) return refuse(.port_busy);
        if (state.ports.isFull()) return refuse(.table_full);
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    state.links.orderedRemove(i);
    try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .approved } });
    const open: effects.OpenLink = .{ .link = id, .computer = link.computer, .url = link.url };
    if (link.callback_port) |callback| {
        const port = try addPort(ctx, link.computer, callback, callback, .oneshot_callback);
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
    if (dropPending(ctx.state, ctx.state.links.items[i].computer)) return refuse(.operation_under_way);
    ctx.state.links.orderedRemove(i);
    try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .denied } });
    return accept(.{ .link = id });
}

fn openPort(ctx: *Ctx, a: api.PortOpen) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.computers, a.computer) == null) return refuse(.unknown_computer);
    if (dropPending(state, a.computer)) return refuse(.operation_under_way);
    switch (a.kind) {
        .oneshot_callback => {},
        // Persistent ports wait for isolated browser previews, after MVP (`mvp-api`).
        .forward => return refuse(.not_supported_in_mvp),
    }
    if (portBusy(state, a.computer, a.guest_port)) return refuse(.port_busy);
    if (state.ports.isFull() or !roomForOperation(ctx)) return refuse(.table_full);
    const port = try addPort(ctx, a.computer, a.guest_port, try freeHostPort(state), a.kind);
    const op = try startOperation(ctx, a.computer, .open_port, .{ .open_port = port }, null, false);
    return accept(.{ .op = op, .port = port.port, .host_port = port.host_port });
}

fn closePort(ctx: *Ctx, id: ids.PortId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.ports, id) orelse return refuse(.unknown_port);
    const p = &state.ports.items[i];
    if (dropPending(state, p.computer)) return refuse(.operation_under_way);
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
    const failure: ?api.ErrorCode = switch (r.outcome) {
        .ok => null,
        .failed => |f| f.code(),
    };
    const outcome = try finish(ctx, &row.effect, &op, failure);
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

/// Carries out what a driver's answer means, and says how the operation ended. `failure` is
/// the driver's named failure, null when the effect was carried out.
fn finish(ctx: *Ctx, effect: *const Effect, op: *const state_mod.Operation, failure: ?api.ErrorCode) Error!api.OperationOutcome {
    const state = ctx.state;
    const done = failure == null;
    const outcome: api.OperationOutcome = if (failure) |code| .{ .failed = code } else .done;
    switch (effect.*) {
        .setup_computer => |e| if (done) try setComputerState(ctx, e.computer, .stopped) else try removeComputer(ctx, e.computer),
        .fork_computer => |e| if (done) try setComputerState(ctx, e.fork, .stopped) else try removeComputer(ctx, e.fork),
        .start_computer => |e| if (done) try setComputerState(ctx, e.computer, .running) else try restoreBefore(ctx, op, e.computer),
        .stop_computer => |e| if (done) try setComputerState(ctx, e.computer, .stopped) else try restoreBefore(ctx, op, e.computer),
        .pause_computer => |e| if (done) try setComputerState(ctx, e.computer, .paused) else try restoreBefore(ctx, op, e.computer),
        .resume_computer => |e| if (done) try setComputerState(ctx, e.computer, .running) else try restoreBefore(ctx, op, e.computer),
        .drop_computer => |e| if (done) try removeComputer(ctx, e.computer) else try restoreBefore(ctx, op, e.computer),
        .update_network_mode => |e| if (done) {
            const i = state_mod.indexOf(&state.computers, e.computer) orelse return .{ .failed = .unknown_computer };
            state.computers.items[i].network_mode = e.mode;
            try emit(ctx, .{ .network_mode = e });
        },
        .allow_host => |*e| if (done) {
            const i = state_mod.indexOf(&state.computers, e.computer) orelse return .{ .failed = .unknown_computer };
            const c = &state.computers.items[i];
            if (hostIndex(c, &e.host) == null) {
                // Room was kept when the call was accepted.
                c.hosts.append(e.host) catch |err| switch (err) {
                    error.Full => return .{ .failed = .table_full },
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
            if (state_mod.indexOf(&state.secrets, e.secret) == null) return .{ .failed = .unknown_secret };
            if (state_mod.indexOf(&state.computers, e.computer) == null) return .{ .failed = .unknown_computer };
            for (state.attachments.constSlice()) |*row| {
                if (row.computer == e.computer and (row.secret == e.secret or row.env_var.eql(&e.env_var))) return .{ .failed = .invalid_input };
            }
            // Room was kept when the call was accepted.
            state.attachments.append(.{ .secret = e.secret, .computer = e.computer, .env_var = e.env_var }) catch |err| switch (err) {
                error.Full => return .{ .failed = .table_full },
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
            const i = state_mod.indexOf(&state.computers, e.computer) orelse return .{ .failed = .unknown_computer };
            state.computers.items[i].last_checkpoint = e.checkpoint;
            try emit(ctx, .{ .computer_checkpoint = .{ .computer = e.computer, .checkpoint = e.checkpoint } });
        } else {
            // A checkpoint that was never made is never restored or forked.
            if (state.failed_checkpoints.isFull()) state.failed_checkpoints.orderedRemove(0);
            state.failed_checkpoints.append(e.checkpoint) catch |err| switch (err) {
                error.Full => return error.CountersExhausted,
            };
        },
        .restore_checkpoint => |e| {
            try restoreBefore(ctx, op, e.computer);
            if (done) {
                const i = state_mod.indexOf(&state.computers, e.computer) orelse return .{ .failed = .unknown_computer };
                state.computers.items[i].last_checkpoint = e.checkpoint;
                try emit(ctx, .{ .computer_checkpoint = .{ .computer = e.computer, .checkpoint = e.checkpoint } });
            }
        },
        .open_link => {},
        .open_link_and_callback => |*e| try portOpened(ctx, op, e.port.port, done),
        .open_port => |e| try portOpened(ctx, op, e.port, done),
        .close_port => |e| if (done or op.port_finished) try removePort(ctx, e.port) else try setPortState(ctx, e.port, .open),
    }
    return outcome;
}

/// A port's opening ended. A one-shot port that already forwarded its response closes.
fn portOpened(ctx: *Ctx, op: *const state_mod.Operation, port: ids.PortId, done: bool) Error!void {
    if (done and !op.port_finished) return setPortState(ctx, port, .open);
    return removePort(ctx, port);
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
                // The driver's answer about the port is still to come: once it comes, the port
                // closes.
                .opening, .closing => {
                    const oi = portOperation(state, ref.port) orelse return;
                    if (state.operations.items[oi].port_finished) return;
                    state.operations.items[oi].port_finished = true;
                    ctx.out.changed = true;
                },
            }
        },
    }
}

/// The operation that opens or closes `port`, if one is under way.
fn portOperation(state: *const State, port: ids.PortId) ?usize {
    for (state.effects.constSlice()) |*row| {
        const t = touches(&row.effect);
        switch (t.kind) {
            .port => {},
            .computer, .network_mode, .host, .attachment, .secret, .checkpoint, .link => continue,
        }
        if (t.port.? == port) return state_mod.indexOf(&state.operations, row.op);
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
            state.links.orderedRemove(i);
            try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .expired } });
            expired_now += 1;
        } else {
            i += 1;
        }
    }
}
