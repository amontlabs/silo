//! The core's state: flat tables of fixed size that refer to each other by typed ids
//! (`tigerstyle-by-place`). Growing history, such as the catalog of checkpoints and the record,
//! lives outside it, on disk.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const events = @import("events.zig");
const effects = @import("effects.zig");
const moves = @import("moves.zig");
const invariants = @import("invariants.zig");

/// A session's last request and its reply, kept to answer a repeat of it.
pub const LastCall = struct {
    number: u64,
    content_hash: [32]u8,
    reply: api.Reply,
};

/// A caller's session (`call-ids`).
pub const Session = struct {
    id: ids.SessionId,
    /// Null before the session's first request.
    last: ?LastCall,
    /// The input that last used this session; the session used longest ago is evicted first.
    last_input: u64,
};

/// A save a restore or a drop takes first: the checkpoint, and whether it is taken. Until it
/// is, the operation's effect takes it; once it is, the operation's effect does the rest.
pub const Save = struct {
    checkpoint: ids.CheckpointId,
    taken: bool,
};

/// A control under way: the state its computer goes back to if the driver fails, and the
/// generation of the helper it concerns: the one a start launches, or the one running.
pub const Controlling = struct {
    control: moves.Control,
    computer: ids.ComputerId,
    before: api.ComputerState,
    helper_gen: u32,
    /// The policy a start's helper is launched with; the computer's current one for any other.
    policy_epoch: u64,
    /// A drop's `before_drop` checkpoint; null for every other control.
    save: ?Save,
};

/// A restore under way: the state its computer is in again once the driver has answered, and
/// the `before_restore` checkpoint it takes before its disk is swapped.
pub const Restoring = struct {
    computer: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    before: api.ComputerState,
    save: Save,
    /// The generation of the helper the computer runs under until the swap runs; once the save is
    /// taken, of a computer that ran or was paused, the new one the swap launches. The computer
    /// takes it only once the swap ran.
    helper_gen: u32,
};

/// An approved link with a callback: its port is bound first, and the link is opened only once
/// the port is (`BindFirst`). A bind that fails is tried again until the link's time passes
/// (`RetryBind`). `port_finished`: the one-shot port already forwarded its one response, so it
/// closes whatever the driver answers.
pub const Binding = struct {
    link: effects.OpenLink,
    port: effects.OpenPort,
    /// When the link was asked for: a bind is tried again only before its time passes.
    requested_awake_ns: u64,
    port_finished: bool,
    /// The generation of the helper whose program asked: the browser is sent only while it runs.
    helper_gen: u32,
    retry: effects.Retry = .{},
    /// A try gave up: the port may be bound, and is closed should the bind end unwanted.
    maybe_bound: bool = false,
};

pub const OpeningPort = struct {
    port: effects.OpenPort,
    port_finished: bool,
    /// The generation of the helper the port forwards into: opened once another runs, it closes.
    helper_gen: u32,
};

/// Policy numbers from `low` to `high`.
pub const EpochRange = struct { low: u64, high: u64 };

/// What the core keeps of a computer beside its row, never shown to a client: the highest policy
/// number its helper confirmed, the highest a helper read whole when it started, the changes
/// above that one its helper failed to apply, and whether its current helper exited while an
/// operation held it, which the operation's end then takes in.
pub const ComputerMark = struct {
    id: ids.ComputerId,
    done_max: u64,
    whole: u64,
    /// Failed changes above `whole`, by number, lowest first.
    failed: api.List(u64, limits.policy_failures_kept),
    /// When more failed than `failed` holds: the lowest and highest of those let go, each above
    /// every one it holds.
    failed_beyond: ?EpochRange,
    helper_exited: bool,
    /// While a restore's swap is out: whether the helper it launches exited. A swap that runs
    /// leaves the computer under that helper.
    swap_exited: bool,
    /// The last helper generation given out for the computer: never given again, even by a swap
    /// that failed, so what a helper says is always of one generation alone.
    last_helper_gen: u32,

    pub fn init(id: ids.ComputerId) ComputerMark {
        return .{ .id = id, .done_max = 0, .whole = 0, .failed = .{}, .failed_beyond = null, .helper_exited = false, .swap_exited = false, .last_helper_gen = 0 };
    }

    /// Gives out the next helper generation.
    pub fn nextHelperGen(m: *ComputerMark) error{Overflow}!u32 {
        if (m.last_helper_gen == std.math.maxInt(u32)) return error.Overflow;
        m.last_helper_gen += 1;
        return m.last_helper_gen;
    }

    /// The helper failed to apply change `epoch`. A change a helper already read whole, at or
    /// below `whole`, is in force all the same: its failure says nothing.
    pub fn fail(m: *ComputerMark, epoch: u64) void {
        if (epoch <= m.whole) return;
        for (m.failed.constSlice()) |f| {
            if (f == epoch) return;
        }
        // At or above the failures let go: it joins them, so every one kept stays below them.
        if (m.failed_beyond) |b| if (epoch >= b.low) {
            m.letGo(epoch);
            return;
        };
        var kept = epoch;
        if (m.failed.isFull()) {
            const highest = m.failed.items[m.failed.len - 1];
            if (epoch > highest) {
                m.letGo(epoch);
                return;
            }
            m.failed.orderedRemove(m.failed.len - 1);
            m.letGo(highest);
            kept = epoch;
        }
        m.failed.appendAssumeCapacity(kept);
        // Kept lowest first: the one appended moves down to its place.
        var i: usize = m.failed.len - 1;
        while (i > 0 and m.failed.items[i - 1] > m.failed.items[i]) : (i -= 1) {
            const swap = m.failed.items[i - 1];
            m.failed.items[i - 1] = m.failed.items[i];
            m.failed.items[i] = swap;
        }
    }

    fn letGo(m: *ComputerMark, epoch: u64) void {
        m.failed_beyond = if (m.failed_beyond) |b| .{ .low = @min(b.low, epoch), .high = @max(b.high, epoch) } else .{ .low = epoch, .high = epoch };
    }

    /// A helper started with policy `epoch` read every change up to it whole: those are in force,
    /// a failed one among them, and a failure above it still counts.
    pub fn readWhole(m: *ComputerMark, epoch: u64) void {
        m.whole = @max(m.whole, epoch);
        m.done_max = @max(m.done_max, epoch);
        while (m.failed.len > 0 and m.failed.items[0] <= m.whole) m.failed.orderedRemove(0);
        if (m.failed_beyond) |b| {
            if (b.high <= m.whole) {
                m.failed_beyond = null;
            } else if (b.low <= m.whole) {
                // Which of those let go were at or below it is not known: the lowest that may
                // still count is the one just above it.
                m.failed_beyond = .{ .low = m.whole + 1, .high = b.high };
            }
        }
    }

    /// The lowest failed change that still counts, when one does.
    pub fn lowestFailed(m: *const ComputerMark) ?u64 {
        const kept: ?u64 = if (m.failed.len > 0) m.failed.items[0] else null;
        const beyond: ?u64 = if (m.failed_beyond) |b| b.low else null;
        if (kept) |k| return if (beyond) |b| @min(k, b) else k;
        return beyond;
    }

    /// The highest policy number the helper is confirmed to apply: the highest applied below the
    /// first change under way, `pending`, or failed, and at least the one read whole.
    pub fn confirmed(m: *const ComputerMark, pending: ?u64) u64 {
        var limit: u64 = std.math.maxInt(u64);
        if (m.lowestFailed()) |f| limit = f - 1;
        if (pending) |p| limit = @min(limit, p - 1);
        return @max(@min(m.done_max, limit), m.whole);
    }
};

/// A computer that may hold a secret's value: one it was attached to, until a detach of it is
/// confirmed, or the computer stops or is dropped.
pub const Holder = struct {
    secret: ids.SecretId,
    computer: ids.ComputerId,
};

pub const ClosingPort = struct {
    port: ids.PortId,
    computer: ids.ComputerId,
    port_finished: bool,
    /// The generation of the helper the port is in: a close that fails while a stop or a restore
    /// holds the computer is asked again while that helper may still be the computer's.
    helper_gen: u32,
    retry: effects.Retry = .{},
};

/// What an operation under way does, with what it needs to end. Its effect, its kind and its
/// computer are all read from this one value, so they cannot disagree.
pub const Work = union(enum(u8)) {
    setup: effects.SetupComputer = 1,
    fork: effects.ForkComputer = 2,
    control: Controlling = 3,
    restore: Restoring = 4,
    set_mode: effects.Policy(api.SetMode) = 5,
    allow_host: effects.Policy(api.HostChange) = 6,
    revoke_host: effects.Policy(api.HostChange) = 7,
    attach_secret: effects.Policy(api.Attach) = 8,
    detach_secret: effects.Policy(api.Detach) = 9,
    delete_secret: effects.DeleteSecret = 10,
    create_checkpoint: effects.CreateCheckpoint = 11,
    open_link: effects.OpenLink = 12,
    bind_callback: Binding = 13,
    open_port: OpeningPort = 14,
    close_port: ClosingPort = 15,
};

/// An operation under way, and the one effect it issued. One row holds both, so there is never
/// an operation without its effect, nor an effect without its operation.
pub const Operation = struct {
    id: ids.OperationId,
    effect: ids.EffectId,
    work: Work,

    pub fn kind(self: *const Operation) api.OperationKind {
        return switch (self.work) {
            .setup => .setup,
            .fork => .fork,
            .control => |w| switch (w.control) {
                .start => .start,
                .stop => .stop,
                .pause => .pause,
                .@"resume" => .@"resume",
                .drop => .drop,
            },
            .restore => .restore_checkpoint,
            .set_mode => .set_mode,
            .allow_host => .allow_host,
            .revoke_host => .revoke_host,
            .attach_secret => .attach_secret,
            .detach_secret => .detach_secret,
            .delete_secret => .delete_secret,
            .create_checkpoint => .create_checkpoint,
            .open_link => .open_link,
            .bind_callback, .open_port => .open_port,
            .close_port => .close_port,
        };
    }

    /// The computer the operation is about, if it is about one.
    pub fn computer(self: *const Operation) ?ids.ComputerId {
        return switch (self.work) {
            .setup => |*w| w.computer,
            .fork => |*w| w.fork,
            .control => |w| w.computer,
            .restore => |w| w.computer,
            .set_mode => |w| w.change.computer,
            .allow_host, .revoke_host => |*w| w.change.computer,
            .attach_secret => |*w| w.change.computer,
            .detach_secret => |w| w.change.computer,
            .delete_secret => null,
            .create_checkpoint => |*w| w.computer,
            .open_link => |*w| w.computer,
            .bind_callback => |*w| w.port.computer,
            .open_port => |*w| w.port.computer,
            .close_port => |w| w.computer,
        };
    }

    /// The computer the operation holds until it ends, if it holds one: no other operation that
    /// holds a computer starts on it meanwhile.
    pub fn holds(self: *const Operation) ?ids.ComputerId {
        return switch (self.work) {
            .setup => |*w| w.computer,
            .fork => |*w| w.fork,
            .control => |w| w.computer,
            .restore => |w| w.computer,
            .create_checkpoint => |*w| w.computer,
            .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => null,
            .open_link, .bind_callback, .open_port, .close_port => null,
        };
    }

    /// The checkpoint this operation is making, while it makes one: one asked for, or the save a
    /// restore or a drop takes first.
    pub fn making(self: *const Operation) ?ids.CheckpointId {
        return switch (self.work) {
            .create_checkpoint => |*w| w.checkpoint,
            .restore => |*w| if (w.save.taken) null else w.save.checkpoint,
            .control => |*w| if (w.save) |save| (if (save.taken) null else save.checkpoint) else null,
            .setup, .fork, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => null,
            .open_link, .bind_callback, .open_port, .close_port => null,
        };
    }

    /// How often this operation's effect was asked again, when its work is one asked again: a
    /// narrowing, a deletion, a bind, a close.
    pub fn retry(self: *Operation) ?*effects.Retry {
        return switch (self.work) {
            .set_mode => |*w| &w.retry,
            .revoke_host => |*w| &w.retry,
            .detach_secret => |*w| &w.retry,
            .delete_secret => |*w| &w.retry,
            .bind_callback => |*w| &w.retry,
            .close_port => |*w| &w.retry,
            .setup, .fork, .control, .restore, .allow_host, .attach_secret, .create_checkpoint => null,
            .open_link, .open_port => null,
        };
    }

    /// The awake time until which this operation's effect waits before it is asked again; null
    /// while the effect is out with its driver.
    pub fn waitingUntil(self: *const Operation) ?u64 {
        var copy = self.*;
        const r = copy.retry() orelse return null;
        return r.wait_until;
    }

    /// What a driver is asked to do for this operation.
    pub fn effectRow(self: *const Operation) effects.EffectRow {
        return .{ .id = self.effect, .op = self.id, .effect = effectOf(&self.work) };
    }
};

fn effectOf(work: *const Work) effects.Effect {
    return switch (work.*) {
        .setup => |w| .{ .setup_computer = w },
        .fork => |w| .{ .fork_computer = w },
        .control => |w| if (w.save) |save| (if (save.taken)
            controlEffect(w)
        else
            .{ .create_checkpoint = .{ .computer = w.computer, .checkpoint = save.checkpoint, .label = null, .trigger = .before_drop } }) else controlEffect(w),
        .restore => |w| if (w.save.taken)
            .{ .restore_checkpoint = .{ .computer = w.computer, .checkpoint = w.checkpoint, .save = w.save.checkpoint, .helper_gen = w.helper_gen } }
        else
            .{ .create_checkpoint = .{ .computer = w.computer, .checkpoint = w.save.checkpoint, .label = null, .trigger = .before_restore } },
        .set_mode => |w| .{ .update_network_mode = w },
        .allow_host => |w| .{ .allow_host = w },
        .revoke_host => |w| .{ .revoke_host = w },
        .attach_secret => |w| .{ .attach_secret = w },
        .detach_secret => |w| .{ .detach_secret = w },
        .delete_secret => |w| .{ .delete_secret = w },
        .create_checkpoint => |w| .{ .create_checkpoint = w },
        .open_link => |w| .{ .open_link = w },
        .bind_callback => |w| .{ .open_port = w.port },
        .open_port => |w| .{ .open_port = w.port },
        .close_port => |w| .{ .close_port = .{ .port = w.port } },
    };
}

fn controlEffect(w: Controlling) effects.Effect {
    const ref: api.ComputerRef = .{ .computer = w.computer };
    return switch (w.control) {
        .start => .{ .start_computer = .{ .computer = w.computer, .helper_gen = w.helper_gen, .policy_epoch = w.policy_epoch } },
        .stop => .{ .stop_computer = ref },
        .pause => .{ .pause_computer = ref },
        .@"resume" => .{ .resume_computer = ref },
        .drop => .{ .drop_computer = ref },
    };
}

/// Whether an operation of `kind` holds its computer until it ends. A client is told the kind
/// of an operation, and learns from it what the operation holds.
pub fn holdsComputer(kind: api.OperationKind) bool {
    return switch (kind) {
        .setup, .start, .stop, .pause, .@"resume", .drop, .create_checkpoint, .restore_checkpoint, .fork => true,
        .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => false,
        .open_link, .open_port, .close_port => false,
    };
}

/// What an operation under way works on, to refuse a call that would race with it.
pub const Touch = union(enum) {
    /// A computer's own state: its setup, a control of it.
    computer: ids.ComputerId,
    /// A fork being made, and the computer it is made from, which it reads.
    fork: struct { fork: ids.ComputerId, source: ids.ComputerId },
    network_mode: ids.ComputerId,
    host: struct { computer: ids.ComputerId, host: *const api.Host, allows: bool },
    attach: struct { computer: ids.ComputerId, secret: ids.SecretId, env_var: *const api.EnvVar },
    detach: struct { computer: ids.ComputerId, secret: ids.SecretId },
    /// A secret being deleted.
    secret: ids.SecretId,
    checkpoint_being_made: struct { computer: ids.ComputerId, checkpoint: ids.CheckpointId },
    restore: ids.ComputerId,
    link: ids.ComputerId,
    port: struct { computer: ids.ComputerId, port: ids.PortId },
};

pub fn touches(work: *const Work) Touch {
    return switch (work.*) {
        .setup => |*w| .{ .computer = w.computer },
        .fork => |*w| .{ .fork = .{ .fork = w.fork, .source = w.source } },
        .control => |w| .{ .computer = w.computer },
        .restore => |w| .{ .restore = w.computer },
        .set_mode => |w| .{ .network_mode = w.change.computer },
        .allow_host => |*w| .{ .host = .{ .computer = w.change.computer, .host = &w.change.host, .allows = true } },
        .revoke_host => |*w| .{ .host = .{ .computer = w.change.computer, .host = &w.change.host, .allows = false } },
        .attach_secret => |*w| .{ .attach = .{ .computer = w.change.computer, .secret = w.change.secret, .env_var = &w.change.env_var } },
        .detach_secret => |w| .{ .detach = .{ .computer = w.change.computer, .secret = w.change.secret } },
        .delete_secret => |w| .{ .secret = w.secret },
        .create_checkpoint => |*w| .{ .checkpoint_being_made = .{ .computer = w.computer, .checkpoint = w.checkpoint } },
        .open_link => |*w| .{ .link = w.computer },
        .bind_callback => |*w| .{ .port = .{ .computer = w.port.computer, .port = w.port.port } },
        .open_port => |*w| .{ .port = .{ .computer = w.port.computer, .port = w.port.port } },
        .close_port => |w| .{ .port = .{ .computer = w.computer, .port = w.port } },
    };
}

/// The digest of a secret's value (`api.secretValueDigest`), kept by the secret's id.
pub const SecretDigest = struct {
    id: ids.SecretId,
    value_digest: [32]u8,
};

/// The next id of each kind. Counters only grow.
pub const Counters = struct {
    session: u64 = 1,
    computer: u64 = 1,
    secret: u64 = 1,
    link: u64 = 1,
    port: u64 = 1,
    operation: u64 = 1,
    effect: u64 = 1,
    checkpoint: u64 = 1,
};

pub const State = struct {
    history: ids.HistoryId,
    /// The number of the last input that changed this state.
    last_input: u64,
    /// The awake time of the last clock input.
    awake_ns: u64,
    next: Counters,
    sessions: api.List(Session, limits.sessions),
    computers: api.List(api.ComputerRow, limits.computers),
    secrets: api.List(api.SecretRow, limits.secrets),
    attachments: api.List(api.AttachmentRow, limits.secret_attachments),
    links: api.List(api.LinkRow, limits.links),
    ports: api.List(api.PortRow, limits.ports),
    /// The operations under way, each with its effect.
    operations: api.List(Operation, limits.operations),
    /// Checkpoints whose creation failed lately, so a restore or a fork of one is refused. The
    /// catalog on disk is the authority for older ones.
    failed_checkpoints: api.List(ids.CheckpointId, limits.failed_checkpoints),
    /// The digest of each secret's value, in the order of `secrets`: the engine checks the values
    /// its store gives back at start against them. Clients never see them.
    secret_digests: api.List(SecretDigest, limits.secrets),
    /// One mark per computer, in the order of `computers`.
    computer_marks: api.List(ComputerMark, limits.computers),
    /// Every computer that may hold a secret's value.
    holders: api.List(Holder, limits.holders),
    ring: events.Ring,

    /// Sets up the state of a new history, in place: the state is too large for the stack.
    pub fn init(self: *State, history: ids.HistoryId) void {
        self.history = history;
        self.last_input = 0;
        self.awake_ns = 0;
        self.next = .{};
        self.sessions.len = 0;
        self.computers.len = 0;
        self.secrets.len = 0;
        self.attachments.len = 0;
        self.links.len = 0;
        self.ports.len = 0;
        self.operations.len = 0;
        self.failed_checkpoints.len = 0;
        self.secret_digests.len = 0;
        self.computer_marks.len = 0;
        self.holders.len = 0;
        self.ring.last = 0;
    }

    pub fn lastEvent(self: *const State) ids.EventSeq {
        return ids.make(ids.EventSeq, self.ring.last);
    }

    /// Fails unless everything that holds of a state between two inputs holds of this one
    /// (`invariants.zig`).
    pub fn check(self: *const State) invariants.InvariantError!void {
        return invariants.checkState(self);
    }
};

/// The position of the row whose id is `id`, if the table holds one.
pub fn indexOf(list: anytype, id: anytype) ?usize {
    for (list.constSlice(), 0..) |*row, i| {
        if (row.id == id) return i;
    }
    return null;
}

pub fn indexOfAttachment(state: *const State, secret: ids.SecretId, computer: ids.ComputerId) ?usize {
    for (state.attachments.constSlice(), 0..) |*row, i| {
        if (row.secret == secret and row.computer == computer) return i;
    }
    return null;
}
