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
pub const Save = state_mod.Save;
pub const Binding = state_mod.Binding;
pub const ComputerMark = state_mod.ComputerMark;
pub const Holder = state_mod.Holder;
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

/// When the core next needs the clock: now, if something is already due, or when the next thing
/// is: a link's time, an effect's wait before it is asked again, an open one-shot port's time.
fn deadline(state: *const State) ?u64 {
    var next: ?u64 = null;
    for (state.links.constSlice()) |*link| {
        const due = checked.addClamped(link.requested_awake_ns, limits.link_ttl_ns);
        next = if (next) |n| @min(n, due) else due;
    }
    for (state.operations.constSlice()) |*op| {
        const due = op.waitingUntil() orelse continue;
        next = if (next) |n| @min(n, due) else due;
    }
    // A port whose time passed waits for room for its close: an operation's end makes it, and
    // the deadline after that end asks for the clock again.
    const room = !state.operations.isFull();
    for (state.ports.constSlice()) |*p| {
        if (!portExpires(p)) continue;
        if (!room and p.expires_awake_ns <= state.awake_ns) continue;
        next = if (next) |n| @min(n, p.expires_awake_ns) else p.expires_awake_ns;
    }
    const n = next orelse return null;
    return @max(n, state.awake_ns);
}

/// Whether `p` is an open one-shot port, which closes once its time passes.
fn portExpires(p: *const api.PortRow) bool {
    const open = switch (p.state) {
        .open => true,
        .opening, .closing => false,
    };
    return switch (p.kind) {
        .oneshot_callback => open,
        .forward => false,
    };
}

const Ctx = struct {
    state: *State,
    out: *Outputs,
    input_seq: u64,
    /// While an operation's end is carried out: whether the helper of the computer it held
    /// exited meanwhile.
    exited: bool = false,
    /// While an operation's end is carried out: the closes a run's end retires wait until that
    /// end is told (`retireCloses`).
    ending: bool = false,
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
    return &list.items[checked.present(state_mod.indexOf(list, id))];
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
        if (op.making()) |made| {
            if (made == checkpoint) return false;
        }
    }
    return true;
}

/// Gives `computer` the next policy number, for a change of its policy you just asked for, and
/// returns it.
fn nextEpoch(ctx: *Ctx, computer: ids.ComputerId) Error!u64 {
    const c = rowOf(&ctx.state.computers, computer);
    c.policy_epoch = try count(c.policy_epoch);
    try emitEpochs(ctx, c);
    return c.policy_epoch;
}

fn markOf(state: *State, computer: ids.ComputerId) *state_mod.ComputerMark {
    return rowOf(&state.computer_marks, computer);
}

/// The helper of `computer` applied policy change `epoch` (`done`), or failed to: the computer's
/// confirmed number then rises as far as no change before it is under way or failed.
fn policyAnswered(ctx: *Ctx, computer: ids.ComputerId, epoch: u64, done: bool) Error!void {
    const mark = markOf(ctx.state, computer);
    if (done) {
        mark.done_max = @max(mark.done_max, epoch);
    } else {
        mark.fail(epoch);
    }
    try confirm(ctx, computer);
}

/// Raises `computer`'s confirmed policy number to the highest one applied below which no change
/// is under way, nor failed since a helper read its policy whole; and to that one at least.
fn confirm(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var pending: ?u64 = null;
    for (state.operations.constSlice()) |*op| {
        const epoch = policyEpoch(op, computer) orelse continue;
        pending = if (pending) |p| @min(p, epoch) else epoch;
    }
    const c = rowOf(&state.computers, computer);
    const reached = markOf(state, computer).confirmed(pending);
    if (reached <= c.acked_epoch) return;
    c.acked_epoch = reached;
    try emitEpochs(ctx, c);
}

/// The number of the policy change `op` makes on `computer`, when it makes one.
fn policyEpoch(op: *const Operation, computer: ids.ComputerId) ?u64 {
    const on, const epoch = switch (op.work) {
        .set_mode => |w| .{ w.change.computer, w.epoch },
        .allow_host, .revoke_host => |*w| .{ w.change.computer, w.epoch },
        .attach_secret => |*w| .{ w.change.computer, w.epoch },
        .detach_secret => |w| .{ w.change.computer, w.epoch },
        .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint => return null,
        .open_link, .bind_callback, .open_port, .close_port => return null,
    };
    return if (on == computer) epoch else null;
}

/// A helper launched with policy `epoch` read the whole of it from the lease: every change up to
/// it is applied, a failed one among them.
fn confirmWhole(ctx: *Ctx, computer: ids.ComputerId, epoch: u64) Error!void {
    markOf(ctx.state, computer).readWhole(epoch);
    try confirm(ctx, computer);
}

/// `computer` holds no value of a secret any more: it stopped, its helper gone with them.
fn dropHolders(state: *State, computer: ids.ComputerId) void {
    removeWhere(&state.holders, computer);
    for (state.operations.slice()) |*op| switch (op.work) {
        .delete_secret => |*w| removeId(&w.holders, computer),
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    };
}

fn removeId(list: anytype, id: anytype) void {
    var i: usize = 0;
    while (i < list.len) {
        if (list.items[i] == id) list.orderedRemove(i) else i += 1;
    }
}

fn holderIndex(state: *const State, secret: ids.SecretId, computer: ids.ComputerId) ?usize {
    for (state.holders.constSlice(), 0..) |*h, i| {
        if (h.secret == secret and h.computer == computer) return i;
    }
    return null;
}

/// The helper `computer` starts is handed every secret attached to it, or being attached: each
/// is held from now on, and a deletion under way of one wipes it there too.
fn holdAttached(state: *State, computer: ids.ComputerId) void {
    for (state.attachments.constSlice()) |*a| {
        if (a.computer == computer) hold(state, a.secret, computer);
    }
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .attach_secret => |*w| if (w.change.computer == computer) hold(state, w.change.secret, computer),
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    };
}

fn hold(state: *State, secret: ids.SecretId, computer: ids.ComputerId) void {
    if (holderIndex(state, secret, computer) != null) return;
    // One row per secret and computer: the table has room for every pair.
    state.holders.appendAssumeCapacity(.{ .secret = secret, .computer = computer });
    for (state.operations.slice()) |*op| switch (op.work) {
        .delete_secret => |*w| if (w.secret == secret) {
            // At most one per computer: `holders` holds no pair twice.
            w.holders.appendAssumeCapacity(computer);
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    };
}

/// A computer stopped: it is stopped, and its run's links, ports and secrets' values went with it.
fn stopped(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    switch (rowOf(&ctx.state.computers, computer).state) {
        .stopped => {},
        .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => try setComputerState(ctx, computer, .stopped),
    }
    try endRun(ctx, computer);
    dropHolders(ctx.state, computer);
}

fn emitEpochs(ctx: *Ctx, c: *const api.ComputerRow) Error!void {
    try emit(ctx, .{ .computer_epochs = .{
        .computer = c.id,
        .helper_gen = c.helper_gen,
        .policy_epoch = c.policy_epoch,
        .acked_epoch = c.acked_epoch,
    } });
}

/// Ends what a computer's run held for programs inside it: its pending links are cancelled and
/// its open ports closed (`StopCloses`, `RestoreCloses`). A port being opened or closed is left
/// to its operation, which closes it once it ends, for the computer no longer listens.
fn endRun(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    try cancelLinks(ctx, computer);
    const state = ctx.state;
    var i: usize = 0;
    while (i < state.ports.len) {
        const p = &state.ports.items[i];
        const open = switch (p.state) {
            .open => true,
            .opening, .closing => false,
        };
        if (p.computer == computer and open) {
            try removePort(ctx, p.id);
        } else {
            i += 1;
        }
    }
    // A close waiting to be asked again whose helper the run took with it ends now; one the end
    // of an operation retires ends once that end is told.
    if (!ctx.ending) try retireCloses(ctx, computer);
}

fn cancelLinks(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var i: usize = 0;
    while (i < state.links.len) {
        if (state.links.items[i].computer == computer) {
            const id = state.links.items[i].id;
            state.links.orderedRemove(i);
            try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .cancelled, .computer = computer } });
        } else {
            i += 1;
        }
    }
}

fn countOf(list: anytype, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (list.constSlice()) |*row| {
        if (row.computer == computer) n += 1;
    }
    return n;
}

/// Whether a narrowing of the network mode: what `to` allows, `from` allows too, and more.
fn narrows(from: api.NetworkMode, to: api.NetworkMode) bool {
    return switch (from) {
        .open => switch (to) {
            .open => false,
            .limited, .closed => true,
        },
        .limited => switch (to) {
            .open, .limited => false,
            .closed => true,
        },
        .closed => false,
    };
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
        .helper_gen = 0,
        .policy_epoch = 0,
        .acked_epoch = 0,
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
    std.debug.assert(row.helper_gen == 0 and row.policy_epoch == 0 and row.acked_epoch == 0);
    ctx.state.computers.appendAssumeCapacity(row.*);
    // Both tables have `limits.computers` rows, one per computer.
    ctx.state.computer_marks.appendAssumeCapacity(.init(row.id));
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
    var save: ?state_mod.Save = null;
    switch (control_kind) {
        // Each start launches the helper of the next generation: what an older one says of the
        // computer is no longer heard.
        .start => {
            c.helper_gen = markOf(state, id).nextHelperGen() catch |err| switch (err) {
                error.Overflow => return error.CountersExhausted,
            };
            try emitEpochs(ctx, c);
            // The helper launched is handed every secret attached to the computer.
            holdAttached(state, id);
        },
        .stop => try endRun(ctx, id),
        // A drop takes a checkpoint first, so the computer's last stretch ends at one.
        .drop => save = .{ .checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint), .taken = false },
        .pause, .@"resume" => {},
    }
    const op = try startOperation(ctx, .{ .control = .{
        .control = control_kind,
        .computer = id,
        .before = before,
        .helper_gen = c.helper_gen,
        .policy_epoch = c.policy_epoch,
        .save = save,
    } });
    return accept(.{ .op = op });
}

// ---------------------------------------------------------------------------------------------
// network
// ---------------------------------------------------------------------------------------------

/// A change of policy that narrows what a computer may do is in force from your call on, and is
/// never undone by a driver that fails (`NarrowingNotRolledBack`): the helper confirms it, or
/// its network stack is ended. One that widens is in force once the helper applied it.
fn setMode(ctx: *Ctx, a: api.SetMode) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &ctx.state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (pendingMode(ctx.state, a.computer)) return refuse(.operation_under_way);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const narrowing = narrows(c.network_mode, a.mode);
    if (narrowing) {
        c.network_mode = a.mode;
        try emit(ctx, .{ .network_mode = a });
        // A closed computer opens no link.
        switch (a.mode) {
            .closed => try cancelLinks(ctx, a.computer),
            .open, .limited => {},
        }
    }
    const epoch = try nextEpoch(ctx, a.computer);
    const op = try startOperation(ctx, .{ .set_mode = .{ .change = a, .epoch = epoch, .narrowing = narrowing } });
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
    const epoch = try nextEpoch(ctx, a.computer);
    const op = try startOperation(ctx, .{ .allow_host = .{ .change = a.*, .epoch = epoch } });
    return accept(.{ .op = op });
}

fn revokeHost(ctx: *Ctx, a: *const api.HostChange) Error!api.Reply {
    const i = state_mod.indexOf(&ctx.state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &ctx.state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (pendingHost(ctx.state, a.computer, &a.host).same) return refuse(.operation_under_way);
    const at = hostIndex(c, &a.host) orelse return accept(.unchanged);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    c.hosts.orderedRemove(at);
    try emit(ctx, .{ .host_revoked = a.* });
    const epoch = try nextEpoch(ctx, a.computer);
    const op = try startOperation(ctx, .{ .revoke_host = .{ .change = a.*, .epoch = epoch, .narrowing = true } });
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
    // Both tables have `limits.secrets` rows, one per secret.
    state.secret_digests.appendAssumeCapacity(.{ .id = id, .value_digest = a.value_digest });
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
    const epoch = try nextEpoch(ctx, a.computer);
    // From now on a helper that runs in the computer may hold the value: until a detach is
    // confirmed, or it stops. One that does not run is handed it when it starts.
    if (mayRun(state, a.computer) and holderIndex(state, a.secret, a.computer) == null) state.holders.appendAssumeCapacity(.{ .secret = a.secret, .computer = a.computer });
    const op = try startOperation(ctx, .{ .attach_secret = .{ .change = a.*, .epoch = epoch } });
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
    const at = state_mod.indexOfAttachment(state, a.secret, a.computer) orelse return refuse(.invalid_input);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    state.attachments.orderedRemove(at);
    try emit(ctx, .{ .secret_detached = a });
    const epoch = try nextEpoch(ctx, a.computer);
    const op = try startOperation(ctx, .{ .detach_secret = .{ .change = a, .epoch = epoch, .narrowing = true } });
    return accept(.{ .op = op });
}

/// A secret is deleted once every helper that holds it wiped it (`DeleteConverges`). A driver
/// that fails is asked again: a deletion is never undone. From the call on the secret is
/// attached nowhere, so no helper launched while it is deleted is handed it.
fn deleteSecret(ctx: *Ctx, secret: ids.SecretId) Error!api.Reply {
    const state = ctx.state;
    if (state_mod.indexOf(&state.secrets, secret) == null) return refuse(.unknown_secret);
    if (pendingSecret(state, .{ .delete = secret }).conflict) return refuse(.operation_under_way);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    var a: usize = 0;
    while (a < state.attachments.len) {
        const row = state.attachments.items[a];
        if (row.secret == secret) {
            state.attachments.orderedRemove(a);
            try emit(ctx, .{ .secret_detached = .{ .secret = secret, .computer = row.computer } });
        } else {
            a += 1;
        }
    }
    var holders: api.List(ids.ComputerId, limits.computers) = .{};
    for (state.holders.constSlice()) |*row| {
        // A computer may hold a secret once: holders are unique by secret and computer.
        if (row.secret == secret) holders.appendAssumeCapacity(row.computer);
    }
    const op = try startOperation(ctx, .{ .delete_secret = .{ .secret = secret, .holders = holders } });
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
    if (!moves.observedAndSettled(c.state)) return refuse(.invalid_state);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint);
    const op = try startOperation(ctx, .{ .create_checkpoint = .{
        .computer = a.computer,
        .checkpoint = checkpoint,
        .label = a.label,
        .trigger = .asked,
    } });
    return accept(.{ .checkpoint = .{ .op = op, .checkpoint = checkpoint } });
}

fn restoreCheckpoint(ctx: *Ctx, a: api.Restore) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.computers, a.computer) orelse return refuse(.unknown_computer);
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state) or c.op != null) return refuse(.operation_under_way);
    if (!knownCheckpoint(a.checkpoint, state)) return refuse(.unknown_checkpoint);
    if (!moves.observedAndSettled(c.state)) return refuse(.invalid_state);
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const before = c.state;
    c.state = .restoring;
    try emit(ctx, .{ .computer_state = .{ .computer = a.computer, .state = .restoring } });
    // The run the restore ends holds nothing for programs inside it any more.
    try endRun(ctx, a.computer);
    // The restore takes a checkpoint of where the computer is first, and swaps its disk only
    // once that is taken (`PreRestoreSaveHolds`).
    const save: state_mod.Save = .{ .checkpoint = try nextId(ids.CheckpointId, &state.next.checkpoint), .taken = false };
    const op = try startOperation(ctx, .{ .restore = .{
        .computer = a.computer,
        .checkpoint = a.checkpoint,
        .before = before,
        .save = save,
        .helper_gen = c.helper_gen,
    } });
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
    // A fork has helpers of its own, and its policy numbers count from its own start.
    .helper_gen = .reset,
    .policy_epoch = .reset,
    .acked_epoch = .reset,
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
        // A number that counts from 0: a fork's helper generation and policy numbers.
        .int => 0,
        .void, .bool, .@"enum", .@"union", .array => @compileError("no empty value for " ++ @typeName(T)),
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
    // A fork reads its source: never one that is being made or dropped. A fork of a fork starts
    // only from one recorded made (`GrandchildIsolation`): a fork being made is `setting_up`.
    if (moves.beingMadeOrDropped(state.computers.items[i].state)) return refuse(.operation_under_way);
    // Nor one whose disk is being swapped, nor one a helper the engine lost sight of may write.
    switch (state.computers.items[i].state) {
        .restoring => return refuse(.operation_under_way),
        .not_observed => return refuse(.invalid_state),
        .setting_up, .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping => {},
    }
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
fn addPort(ctx: *Ctx, computer: ids.ComputerId, guest_port: u16, host_port: u16, kind: api.PortKind, expires_awake_ns: u64) Error!effects.OpenPort {
    const state = ctx.state;
    const id = try nextId(ids.PortId, &state.next.port);
    const row: api.PortRow = .{
        .id = id,
        .computer = computer,
        .guest_port = guest_port,
        .host_port = host_port,
        .kind = kind,
        .state = .opening,
        .expires_awake_ns = expires_awake_ns,
    };
    state.ports.appendAssumeCapacity(row);
    try emit(ctx, .{ .port_opening = row });
    return .{ .port = id, .computer = computer, .guest_port = guest_port, .host_port = row.host_port, .kind = kind };
}

fn approveLink(ctx: *Ctx, id: ids.LinkId) Error!api.Reply {
    const state = ctx.state;
    const i = state_mod.indexOf(&state.links, id) orelse return refuse(.unknown_link);
    const link = state.links.items[i];
    const c = rowOf(&state.computers, link.computer);
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    if (expired(state, &link)) return refuse(.expired);
    // A link whose callback port is being bound is answered already.
    if (bindingOf(state, id) != null) return refuse(.operation_under_way);
    // A pending link belongs to a computer that listens and is not closed: one that stops, is
    // restored or closed cancels its links.
    std.debug.assert(moves.listens(c.state));
    // The browser on your Mac is sent back to `localhost` at the port of the `redirect_uri`, so
    // the callback port is that same port on your Mac, held by one computer at a time.
    if (link.callback_port) |port| {
        if (portBusy(state, link.computer, port) or hostPortTaken(state, port)) return refuse(.port_busy);
        if (state.ports.isFull() or countOf(&state.ports, link.computer) >= limits.ports_per_computer) return refuse(.table_full);
    }
    if (!roomForOperation(ctx)) return refuse(.table_full);
    const open: effects.OpenLink = .{ .link = id, .computer = link.computer, .url = link.url };
    if (link.callback_port) |callback| {
        // The port is bound first; the link stays pending, and is approved and opened only once
        // the port is (`BindFirst`). The port's time is the link's.
        const due = checked.addClamped(link.requested_awake_ns, limits.link_ttl_ns);
        const port = try addPort(ctx, link.computer, callback, callback, .oneshot_callback, due);
        const op = try startOperation(ctx, .{ .bind_callback = .{
            .link = open,
            .port = port,
            .requested_awake_ns = link.requested_awake_ns,
            .port_finished = false,
            .helper_gen = c.helper_gen,
        } });
        return accept(.{ .link_callback = .{ .op = op, .link = id, .port = port.port, .host_port = port.host_port } });
    }
    state.links.orderedRemove(i);
    try emit(ctx, .{ .link_resolved = .{ .link = id, .outcome = .approved, .computer = link.computer } });
    const op = try startOperation(ctx, .{ .open_link = open });
    return accept(.{ .link = .{ .op = op, .link = id } });
}

/// The operation binding the callback port of link `link`, when one is under way.
fn bindingOf(state: *const State, link: ids.LinkId) ?usize {
    for (state.operations.constSlice(), 0..) |*op, i| switch (op.work) {
        .bind_callback => |*w| if (w.link.link == link) return i,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port => {},
    };
    return null;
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
    const c = &state.computers.items[i];
    if (moves.beingMadeOrDropped(c.state)) return refuse(.operation_under_way);
    switch (a.kind) {
        .oneshot_callback => {},
        // Persistent ports wait for isolated browser previews, after MVP (`mvp-api`).
        .forward => return refuse(.not_supported_in_mvp),
    }
    // A port forwards into the computer's run: none is opened while it does not run.
    if (!moves.listens(c.state)) return refuse(.invalid_state);
    if (portBusy(state, a.computer, a.guest_port)) return refuse(.port_busy);
    if (state.ports.isFull() or countOf(&state.ports, a.computer) >= limits.ports_per_computer or !roomForOperation(ctx)) return refuse(.table_full);
    // A one-shot port waits for its one response as long as a link does.
    const port = try addPort(ctx, a.computer, a.guest_port, try freeHostPort(state), a.kind, checked.addClamped(state.awake_ns, limits.link_ttl_ns));
    const op = try startOperation(ctx, .{ .open_port = .{ .port = port, .port_finished = false, .helper_gen = c.helper_gen } });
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
    const op = try startOperation(ctx, .{ .close_port = .{ .port = id, .computer = computer, .port_finished = false, .helper_gen = rowOf(&state.computers, computer).helper_gen } });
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
        // An effect waiting to be asked again is not out with its driver: an answer to it is to
        // an engine that handed it out before it started again, and is taken all the same.
        const outcome: moves.Outcome = switch (r.outcome) {
            .ok => .done,
            .failed => .failed,
            .gave_up => .gave_up,
        };
        // An operation of more than one step goes on with its next effect, in the same row.
        if (try advance(ctx, i, outcome)) return;
        var finished: api.OperationOutcome = switch (r.outcome) {
            .ok => .done,
            .failed => |f| .{ .failed = f.code() },
            .gave_up => .{ .failed = .outcome_unknown },
        };
        // A bind one of whose tries gave up may have bound its port, whatever its last try
        // says: it ends as one that gave up, its port closed.
        var ending = outcome;
        switch (state.operations.items[i].work) {
            .bind_callback => |*w| if (w.maybe_bound) switch (outcome) {
                .failed => {
                    ending = .gave_up;
                    finished = .{ .failed = .outcome_unknown };
                },
                .done, .gave_up => {},
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port => {},
        }
        try endOperation(ctx, i, ending, finished);
    } else {
        // A result for an effect no longer under way changes nothing: a driver may answer
        // twice, or answer an engine that has since started again.
    }
}

/// Ends the operation at `index` as `outcome` says, told as `finished`, and starts what follows
/// from it.
fn endOperation(ctx: *Ctx, index: usize, outcome: moves.Outcome, finished: api.OperationOutcome) Error!void {
    const state = ctx.state;
    {
        const i = index;
        const op = state.operations.items[i];
        state.operations.orderedRemove(i);
        if (op.holds()) |id| rowOf(&state.computers, id).op = null;
        // A helper that exited while the operation held its computer: the computer is stopped
        // once the operation ends, whatever it would have left.
        if (op.holds()) |id| {
            const mark = markOf(state, id);
            ctx.exited = mark.helper_exited;
            mark.helper_exited = false;
        }
        const outer = ctx.ending;
        ctx.ending = true;
        const follow_up = try finish(ctx, &op.work, outcome);
        ctx.ending = outer;
        ctx.exited = false;
        // What a swap kept of the helper it replaced ends with it.
        if (op.holds()) |id| if (state_mod.indexOf(&state.computer_marks, id)) |m| {
            state.computer_marks.items[m].swap_exited = false;
        };
        try emit(ctx, .{ .operation_finished = .{ .op = op.id, .outcome = finished, .computer = op.computer() } });
        // Started once the operation before it is told finished, so a client never holds more
        // operations than the table does.
        if (follow_up) |work| _ = try startOperation(ctx, work);
        if (op.holds()) |id| if (state_mod.indexOf(&state.computers, id) != null) try retireCloses(ctx, id);
    }
}

/// Ends at once every close of `computer`'s ports waiting to be asked again whose helper is no
/// longer the computer's, once the stop or the swap that held it ran: the port went with that
/// helper, and its row and operation would only hold up what is asked next. A close out with
/// its driver ends when the driver answers.
fn retireCloses(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    const state = ctx.state;
    var i: usize = 0;
    while (i < state.operations.len) {
        const op = &state.operations.items[i];
        const gone = switch (op.work) {
            .close_port => |*w| w.computer == computer and op.waitingUntil() != null and !helperMayHold(state, computer, w.helper_gen),
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => false,
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port => false,
        };
        if (gone) {
            try endOperation(ctx, i, .failed, .{ .failed = .driver_failed });
        } else {
            i += 1;
        }
    }
}

/// Where a computer whose holding operation ends lands: `to`, or stopped when its helper exited
/// meanwhile and `to` would show it running, paused or not observed.
fn landing(ctx: *const Ctx, to: api.ComputerState) api.ComputerState {
    return if (ctx.exited and showsAHelper(to)) .stopped else to;
}

/// Whether a computer in `state` is shown with a helper that runs, or may.
fn showsAHelper(state: api.ComputerState) bool {
    return switch (state) {
        .running, .paused, .not_observed => true,
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => false,
    };
}

/// After a holding operation's end put `computer` where `landing` says: when its helper exited,
/// nothing of its run stays.
fn endExited(ctx: *Ctx, computer: ids.ComputerId) Error!void {
    if (!ctx.exited) return;
    switch (rowOf(&ctx.state.computers, computer).state) {
        .stopped => {
            try endRun(ctx, computer);
            dropHolders(ctx.state, computer);
        },
        .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {},
    }
}

/// The wait before try `tries` of an effect asked again: `limits.retry_first_ns`, doubled at
/// each try, and never longer than `limits.retry_wait_max_ns`.
fn backoff(tries: u8) u64 {
    var wait: u64 = limits.retry_first_ns;
    var i: u8 = 0;
    while (i < tries and wait < limits.retry_wait_max_ns) : (i += 1) wait = checked.addClamped(wait, wait);
    return @min(wait, limits.retry_wait_max_ns);
}

/// Whether the helper of generation `gen` is, or may still be, `computer`'s.
fn helperMayHold(state: *const State, computer: ids.ComputerId, gen: u32) bool {
    const c = state.computers.items[state_mod.indexOf(&state.computers, computer) orelse return false];
    return c.helper_gen == gen and mayRun(state, computer);
}

/// Whether a helper may run in `computer`, and so must apply a narrowing of its policy. One that
/// does not run reads the whole policy when it starts.
fn mayRun(state: *const State, computer: ids.ComputerId) bool {
    const c = state.computers.items[state_mod.indexOf(&state.computers, computer) orelse return false];
    return switch (c.state) {
        .setting_up, .stopped, .dropping => false,
        .starting, .running, .stopping, .pausing, .paused, .resuming, .restoring, .not_observed => true,
    };
}

/// Whether the operation at `index`, whose effect failed or gave up, is asked again: a
/// narrowing while a helper may run in its computer, and a deletion, until they hold
/// (`NarrowingNotRolledBack`, `DeleteConverges`); a bind whose link still waits for it, up to
/// `limits.retries_max` times.
fn retried(state: *const State, op: *const Operation) bool {
    switch (op.work) {
        .set_mode => |w| if (!w.narrowing or !mayRun(state, w.change.computer)) return false,
        .revoke_host => |*w| if (!mayRun(state, w.change.computer)) return false,
        .detach_secret => |w| if (!mayRun(state, w.change.computer)) return false,
        .delete_secret => {},
        // A close while a stop or a restore holds the computer, whose helper may outlive it: the
        // port is still there should the helper stay.
        .close_port => |*w| {
            if (w.port_finished) return false;
            const c = state.computers.items[state_mod.indexOf(&state.computers, w.computer) orelse return false];
            if (c.helper_gen != w.helper_gen or moves.listens(c.state) or !mayRun(state, w.computer)) return false;
        },
        // `RetryBind`: another program may hold the port for a while; it is tried again while the
        // link waits for it, its time has not passed and the run that asked goes on.
        .bind_callback => |*w| {
            if (w.retry.tries >= limits.retries_max or w.port_finished) return false;
            if (!bindStillWanted(state, w)) return false;
        },
        .setup, .fork, .control, .restore, .allow_host, .attach_secret, .create_checkpoint => return false,
        .open_link, .open_port => return false,
    }
    return true;
}

/// Whether the browser may still be sent to a bind's link: the link waits, its time has not
/// passed, and the run that asked for it goes on, not closed.
fn bindStillWanted(state: *const State, w: *const state_mod.Binding) bool {
    const due = checked.addClamped(w.requested_awake_ns, limits.link_ttl_ns);
    if (state.awake_ns >= due) return false;
    if (state_mod.indexOf(&state.links, w.link.link) == null) return false;
    const c = state.computers.items[state_mod.indexOf(&state.computers, w.port.computer) orelse return false];
    if (c.helper_gen != w.helper_gen or !moves.listens(c.state)) return false;
    return switch (c.network_mode) {
        .closed => false,
        .open, .limited => true,
    };
}

/// Moves the operation at `index` to its next step when its driver's answer calls for one, and
/// says whether it did: the save of a restore or a drop is taken and its main effect follows; a
/// narrowing, a deletion or a bind that failed waits, and is asked again once the clock passes
/// its wait. The step gets an effect of its own, so an answer to the one before changes nothing.
fn advance(ctx: *Ctx, index: usize, outcome: moves.Outcome) Error!bool {
    const state = ctx.state;
    const op = &state.operations.items[index];
    switch (op.work) {
        .restore => |*w| if (!w.save.taken) switch (outcome) {
            .done => {
                w.save.taken = true;
                try reachCheckpoint(ctx, w.computer, w.save.checkpoint, .{ .taken = null });
                // A computer that ran comes back from the swap under a helper of its own, of a
                // generation never given before. The computer takes it once the swap ran: until
                // then the helper it ran under is the one heard (`StaleAnswerIgnored`).
                switch (w.before) {
                    .running, .paused => w.helper_gen = markOf(state, w.computer).nextHelperGen() catch |err| switch (err) {
                        error.Overflow => return error.CountersExhausted,
                    },
                    // A restore starts only from a state `observedAndSettled` takes: these leave
                    // the helper as it is.
                    .stopped, .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => {},
                }
            },
            .failed, .gave_up => return false,
        } else return false,
        .control => |*w| {
            const save = if (w.save) |*save| save else return false;
            if (save.taken) return false;
            switch (outcome) {
                .done => {
                    save.taken = true;
                    try reachCheckpoint(ctx, w.computer, save.checkpoint, .{ .taken = null });
                },
                .failed, .gave_up => return false,
            }
        },
        .set_mode, .revoke_host, .detach_secret, .delete_secret, .bind_callback, .close_port => {
            switch (outcome) {
                .done => return false,
                .failed, .gave_up => if (!retried(state, op)) return false,
            }
            switch (op.work) {
                .bind_callback => |*w| switch (outcome) {
                    .gave_up => w.maybe_bound = true,
                    .done, .failed => {},
                },
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
                .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port => {},
            }
            const r = checked.present(op.retry());
            r.wait_until = checked.addClamped(state.awake_ns, backoff(r.tries));
            // The count stops at `limits.retries_max`: past it, a bind ends and the wait of any
            // other is at its longest.
            if (r.tries < limits.retries_max) r.tries += 1;
            // The row's effect is replaced; it goes out once the clock passes its wait.
            op.effect = try nextId(ids.EffectId, &state.next.effect);
            ctx.out.changed = true;
            return true;
        },
        .setup, .fork, .allow_host, .attach_secret => return false,
        .create_checkpoint, .open_link, .open_port => return false,
    }
    // The row's effect is replaced: the answer to the step before no longer finds it.
    op.effect = try nextId(ids.EffectId, &state.next.effect);
    ctx.out.effects.appendAssumeCapacity(op.effectRow());
    ctx.out.changed = true;
    return true;
}

fn setComputerState(ctx: *Ctx, id: ids.ComputerId, to: api.ComputerState) Error!void {
    rowOf(&ctx.state.computers, id).state = to;
    try emit(ctx, .{ .computer_state = .{ .computer = id, .state = to } });
}

/// Removes a computer and every row that belongs to it.
fn removeComputer(ctx: *Ctx, id: ids.ComputerId) Error!void {
    const state = ctx.state;
    state.computers.orderedRemove(checked.present(state_mod.indexOf(&state.computers, id)));
    state.computer_marks.orderedRemove(checked.present(state_mod.indexOf(&state.computer_marks, id)));
    removeWhere(&state.attachments, id);
    removeWhere(&state.links, id);
    removeWhere(&state.ports, id);
    dropHolders(state, id);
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
    const index = checked.present(state_mod.indexOf(&ctx.state.ports, id));
    const computer = ctx.state.ports.items[index].computer;
    ctx.state.ports.orderedRemove(index);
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

/// A checkpoint that was never made is never restored or forked.
fn checkpointFailed(state: *State, checkpoint: ids.CheckpointId) void {
    if (state.failed_checkpoints.isFull()) state.failed_checkpoints.orderedRemove(0);
    state.failed_checkpoints.appendAssumeCapacity(checkpoint);
}

/// Carries out what a driver's answer means for the operation that did `work`. Every row the
/// work names is there: no call starts on a computer being made or dropped, and none races
/// with an operation under way on the same host, attachment, secret or port. A narrowing was in
/// force from the call on, and an answer never undoes it.
fn finish(ctx: *Ctx, work: *const Work, outcome: moves.Outcome) Error!?Work {
    const state = ctx.state;
    switch (work.*) {
        .setup => |*w| switch (outcome) {
            .done => try setComputerState(ctx, w.computer, .stopped),
            .failed, .gave_up => try removeComputer(ctx, w.computer),
        },
        .fork => |*w| switch (outcome) {
            .done => try setComputerState(ctx, w.fork, .stopped),
            .failed, .gave_up => try removeComputer(ctx, w.fork),
        },
        .control => |w| {
            // A drop whose save was not taken drops nothing: the computer is where it was.
            if (w.save) |save| if (!save.taken) checkpointFailed(state, save.checkpoint);
            switch (moves.end(w.control, w.before, outcome)) {
                .state => |to| {
                    const s = landing(ctx, to);
                    try setComputerState(ctx, w.computer, s);
                    try endExited(ctx, w.computer);
                    switch (w.control) {
                        // A start's helper read the whole policy it was launched with.
                        .start => switch (outcome) {
                            .done => try confirmWhole(ctx, w.computer, w.policy_epoch),
                            .failed, .gave_up => {},
                        },
                        .stop, .pause, .@"resume", .drop => {},
                    }
                    // A computer stopped, or a start that failed, holds no secret's value, and
                    // no port a close that failed while it stopped kept.
                    switch (s) {
                        .stopped => {
                            dropHolders(state, w.computer);
                            try endRun(ctx, w.computer);
                        },
                        .setting_up, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => {},
                    }
                },
                .removed => try removeComputer(ctx, w.computer),
            }
        },
        .restore => |w| {
            if (!w.save.taken) checkpointFailed(state, w.save.checkpoint);
            // A swap that ran, or may have, leaves the computer under the helper it launched:
            // that one's exit is the one that counts.
            const swapped = swapRan(&w, outcome);
            if (swapped) ctx.exited = markOf(state, w.computer).swap_exited;
            switch (outcome) {
                .done => {
                    // The swap took place once the save was taken; the computer goes back to
                    // the state it was in, at the checkpoint.
                    try setComputerState(ctx, w.computer, landing(ctx, w.before));
                    try reachCheckpoint(ctx, w.computer, w.checkpoint, .gone_back);
                },
                .failed => try setComputerState(ctx, w.computer, landing(ctx, w.before)),
                // A swap that gave up may or may not have run, and a restart may have
                // followed: where the computer is is not known.
                .gave_up => try setComputerState(ctx, w.computer, landing(ctx, if (w.save.taken) .not_observed else w.before)),
            }
            try endExited(ctx, w.computer);
            // A computer left running or not observed has, or may have, a helper handed its
            // secrets; one left stopped holds none.
            switch (rowOf(&state.computers, w.computer).state) {
                .running, .paused, .not_observed => holdAttached(state, w.computer),
                .stopped => {
                    dropHolders(state, w.computer);
                    try endRun(ctx, w.computer);
                },
                .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => {},
            }
            if (swapped) {
                const c = rowOf(&state.computers, w.computer);
                c.helper_gen = w.helper_gen;
                try emitEpochs(ctx, c);
            }
        },
        .set_mode => |w| switch (outcome) {
            .done => {
                const c = rowOf(&state.computers, w.change.computer);
                if (c.network_mode != w.change.mode) {
                    c.network_mode = w.change.mode;
                    try emit(ctx, .{ .network_mode = w.change });
                }
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        .allow_host => |*w| switch (outcome) {
            .done => {
                const c = rowOf(&state.computers, w.change.computer);
                std.debug.assert(hostIndex(c, &w.change.host) == null);
                // Room was kept when the call was accepted.
                c.hosts.appendAssumeCapacity(w.change.host);
                try emit(ctx, .{ .host_allowed = w.change });
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        // A narrowing is asked again while a helper may run: one that failed once none runs
        // holds the computer's confirmed number below it until a helper is launched with it.
        .revoke_host => |*w| try policyAnswered(ctx, w.change.computer, w.epoch, switch (outcome) {
            .done => true,
            .failed, .gave_up => false,
        }),
        .attach_secret => |*w| switch (outcome) {
            .done => {
                std.debug.assert(state_mod.indexOfAttachment(state, w.change.secret, w.change.computer) == null);
                // Room was kept when the call was accepted.
                state.attachments.appendAssumeCapacity(.{ .secret = w.change.secret, .computer = w.change.computer, .env_var = w.change.env_var });
                try emit(ctx, .{ .secret_attached = w.change });
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        .detach_secret => |w| switch (outcome) {
            // Only a confirmed detach takes the value out of the computer.
            .done => {
                if (holderIndex(state, w.change.secret, w.change.computer)) |h| state.holders.orderedRemove(h);
                try policyAnswered(ctx, w.change.computer, w.epoch, true);
            },
            .failed, .gave_up => try policyAnswered(ctx, w.change.computer, w.epoch, false),
        },
        // A deletion ends only once every helper that held the secret wiped it.
        .delete_secret => |*w| switch (outcome) {
            .done => {
                const index = checked.present(state_mod.indexOf(&state.secrets, w.secret));
                state.secrets.orderedRemove(index);
                state.secret_digests.orderedRemove(index);
                // Its attachments went with the call (`deleteSecret`).
                var h: usize = 0;
                while (h < state.holders.len) {
                    if (state.holders.items[h].secret == w.secret) state.holders.orderedRemove(h) else h += 1;
                }
                try emit(ctx, .{ .secret_deleted = .{ .secret = w.secret } });
            },
            // A deletion is asked again until it holds (`retried`): no driver's failure ends it.
            .failed, .gave_up => {},
        },
        .create_checkpoint => |*w| {
            if (ctx.exited and showsAHelper(rowOf(&state.computers, w.computer).state)) try setComputerState(ctx, w.computer, .stopped);
            switch (outcome) {
                .done => try reachCheckpoint(ctx, w.computer, w.checkpoint, .{ .taken = w.label }),
                .failed, .gave_up => checkpointFailed(state, w.checkpoint),
            }
            try endExited(ctx, w.computer);
        },
        .open_link => {},
        .bind_callback => |*w| {
            // The browser is sent to the link only once its port is bound, while the link waits,
            // its time has not passed, and the run that asked goes on, not closed. The bind's row
            // is gone, so there is room for what follows.
            const wanted = bindStillWanted(state, w);
            const link_index = state_mod.indexOf(&state.links, w.link.link);
            switch (outcome) {
                .done => if (wanted and !w.port_finished) {
                    try resolveLink(ctx, checked.present(link_index), .approved);
                    try setPortState(ctx, w.port.port, .open);
                    return .{ .open_link = w.link };
                },
                .failed, .gave_up => {},
            }
            // Bound or not, no browser is sent: a link still waiting expires with it.
            if (link_index) |i| try resolveLink(ctx, i, .expired);
            return try portUnwanted(ctx, w.port.port, w.helper_gen, w.port_finished, outcome);
        },
        .open_port => |*w| {
            const c = rowOf(&state.computers, w.port.computer);
            const same_run = c.helper_gen == w.helper_gen and moves.listens(c.state);
            switch (outcome) {
                .done => if (same_run and !w.port_finished) {
                    try setPortState(ctx, w.port.port, .open);
                    return null;
                },
                .failed, .gave_up => {},
            }
            return try portUnwanted(ctx, w.port.port, w.helper_gen, w.port_finished, outcome);
        },
        .close_port => |w| switch (outcome) {
            .done => try removePort(ctx, w.port),
            // A port that already forwarded its one response closes all the same, and so does
            // one whose helper is gone or no longer listens; one that still listens stays open.
            // While a stop or a restore holds the computer and its helper may outlive it, the
            // close is asked again (`retried`) rather than ending here.
            .failed, .gave_up => {
                const c = rowOf(&state.computers, w.computer);
                if (w.port_finished or c.helper_gen != w.helper_gen or !moves.listens(c.state))
                    try removePort(ctx, w.port)
                else
                    try setPortState(ctx, w.port, .open);
            },
        },
    }
    return null;
}

/// A port whose opening ended and that is not to stay open: one bound into the helper of
/// generation `helper_gen`, while that helper still is, or may be, the computer's, is closed by
/// an operation of its own, even while a stop or a restore holds the computer, since its helper
/// may outlive them; the row of any other goes. A one-shot port that already forwarded its
/// response is closed by the helper that forwarded it.
fn portUnwanted(ctx: *Ctx, port: ids.PortId, helper_gen: u32, port_finished: bool, outcome: moves.Outcome) Error!?Work {
    const state = ctx.state;
    const row = rowOf(&state.ports, port);
    const bound = switch (outcome) {
        .done, .gave_up => true,
        .failed => false,
    };
    const computer = row.computer;
    const c = rowOf(&state.computers, computer);
    if (bound and !port_finished and c.helper_gen == helper_gen and mayRun(state, computer)) {
        try setPortState(ctx, port, .closing);
        return .{ .close_port = .{ .port = port, .computer = computer, .port_finished = false, .helper_gen = helper_gen } };
    }
    try removePort(ctx, port);
    return null;
}

fn resolveLink(ctx: *Ctx, index: usize, outcome: api.LinkOutcome) Error!void {
    const link = ctx.state.links.items[index];
    ctx.state.links.orderedRemove(index);
    try emit(ctx, .{ .link_resolved = .{ .link = link.id, .outcome = outcome, .computer = link.computer } });
}

// ---------------------------------------------------------------------------------------------
// Observations and the clock
// ---------------------------------------------------------------------------------------------

fn observation(ctx: *Ctx, o: *const input.Observation) Error!void {
    const state = ctx.state;
    switch (o.*) {
        .link_requested => |*l| if (state_mod.indexOf(&state.computers, l.computer)) |index| {
            // What a driver saw of a helper of another generation, of a computer that does not
            // run or of one that is closed changes nothing: a closed computer opens no link.
            const c = &state.computers.items[index];
            if (l.helper_gen != c.helper_gen or !moves.listens(c.state)) return;
            switch (c.network_mode) {
                .closed => return,
                .open, .limited => {},
            }
            if (countOf(&state.links, l.computer) >= limits.links_per_computer) {
                // The computer's oldest pending link makes room, and says so.
                try expireLink(ctx, checked.present(oldestLinkOf(state, l.computer)));
            } else if (state.links.isFull()) {
                // The oldest pending link makes room, and says so.
                try expireLink(ctx, 0);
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
                    const finished: *bool = checked.present(portFinished(state, ref.port));
                    if (finished.*) return;
                    finished.* = true;
                    ctx.out.changed = true;
                },
            }
        } else {
            // What a driver saw of a port the engine no longer holds changes nothing.
        },
        .computer_exited => |e| if (state_mod.indexOf(&state.computers, e.computer)) |index| {
            const c = &state.computers.items[index];
            // An older helper's exit says nothing of the one launched since
            // (`StaleAnswerIgnored`).
            if (e.helper_gen != c.helper_gen) {
                // The helper a restore's swap launches: its exit counts once the swap ran.
                if (swapLaunches(state, e.computer, e.helper_gen)) {
                    const mark = markOf(state, e.computer);
                    if (mark.swap_exited) return;
                    mark.swap_exited = true;
                    ctx.out.changed = true;
                }
                return;
            }
            // A checkpoint being taken holds a computer that runs: its end takes the exit in.
            const exit: moves.Exit = switch (moves.exited(c.state)) {
                .stopped => if (c.op != null) .held else .stopped,
                .held, .ignored => |x| x,
            };
            switch (exit) {
                .stopped => try stopped(ctx, e.computer),
                // An operation holds the computer: it is stopped once that ends, whatever the
                // operation's driver says (`app-shows-only-real-states`).
                .held => {
                    const mark = markOf(state, e.computer);
                    if (mark.helper_exited) return;
                    mark.helper_exited = true;
                    ctx.out.changed = true;
                },
                .ignored => {},
            }
        } else {
            // The exit of a computer the engine no longer holds changes nothing.
        },
    }
}

/// Whether `w`, a restore that ended this way, had a swap that ran, or may have, in a computer
/// that ran: the computer is then under the helper the swap launched.
fn swapRan(w: *const state_mod.Restoring, outcome: moves.Outcome) bool {
    if (!w.save.taken) return false;
    switch (outcome) {
        .done, .gave_up => {},
        .failed => return false,
    }
    return switch (w.before) {
        .running, .paused => true,
        .stopped, .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => false,
    };
}

/// Whether a restore's swap of `computer` is out, launching its helper of generation `gen`.
fn swapLaunches(state: *const State, computer: ids.ComputerId, gen: u32) bool {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .restore => |w| if (w.computer == computer and w.save.taken) switch (w.before) {
            .running, .paused => return w.helper_gen == gen,
            .stopped, .setting_up, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => return false,
        },
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    };
    return false;
}

fn oldestLinkOf(state: *const State, computer: ids.ComputerId) ?usize {
    for (state.links.constSlice(), 0..) |*link, i| {
        if (link.computer == computer) return i;
    }
    return null;
}

fn expireLink(ctx: *Ctx, index: usize) Error!void {
    const link = ctx.state.links.items[index];
    ctx.state.links.orderedRemove(index);
    try emit(ctx, .{ .link_resolved = .{ .link = link.id, .outcome = .expired, .computer = link.computer } });
}

/// Whether the port `port` already forwarded its response, as the operation under way that
/// opens or closes it holds it; null when no operation does.
fn portFinished(state: *State, port: ids.PortId) ?*bool {
    for (state.operations.slice()) |*op| {
        switch (op.work) {
            .bind_callback => |*w| if (w.port.port == port) return &w.port_finished,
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
    // Effects whose wait passed go out again, and open one-shot ports whose time passed close
    // (`PortTTL`), up to what one input puts out; the deadline asks again for the rest.
    var o: usize = 0;
    var ended_now: usize = 0;
    while (o < state.operations.len) {
        if (ctx.out.effects.isFull()) break;
        const op = &state.operations.items[o];
        const wait = op.waitingUntil() orelse {
            o += 1;
            continue;
        };
        if (wait > state.awake_ns) {
            o += 1;
            continue;
        }
        // A bind whose link is no longer wanted is not asked again: it ends, its port closed
        // where its last try may have bound it. Nor is a close whose helper is gone, stopped or
        // replaced by a swap: its port went with it.
        const unwanted: ?moves.Outcome = switch (op.work) {
            .bind_callback => |*w| if (bindStillWanted(state, w)) null else if (w.maybe_bound) .gave_up else .failed,
            .close_port => |*w| if (helperMayHold(state, w.computer, w.helper_gen)) null else .failed,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => null,
            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port => null,
        };
        if (unwanted) |outcome| {
            // At most `limits.waits_ended_per_tick` end per tick: the deadline asks for the clock
            // again at once for the rest, their wait passed.
            if (ended_now == limits.waits_ended_per_tick) {
                o += 1;
                continue;
            }
            ended_now += 1;
            // It ends as its last try did: failed, or not known to have bound its port.
            const finished: api.OperationOutcome = switch (outcome) {
                .gave_up => .{ .failed = .outcome_unknown },
                .done, .failed => .{ .failed = .driver_failed },
            };
            try endOperation(ctx, o, outcome, finished);
            ctx.out.changed = true;
            continue;
        }
        checked.present(op.retry()).wait_until = null;
        ctx.out.effects.appendAssumeCapacity(op.effectRow());
        ctx.out.changed = true;
        o += 1;
    }
    var p: usize = 0;
    while (p < state.ports.len and roomForOperation(ctx)) : (p += 1) {
        const port = &state.ports.items[p];
        if (!portExpires(port) or port.expires_awake_ns > state.awake_ns) continue;
        const id = port.id;
        const computer = port.computer;
        try setPortState(ctx, id, .closing);
        _ = try startOperation(ctx, .{ .close_port = .{ .port = id, .computer = computer, .port_finished = false, .helper_gen = rowOf(&state.computers, computer).helper_gen } });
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
