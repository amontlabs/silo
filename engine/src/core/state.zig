//! The core's state: flat tables of fixed size that refer to each other by typed ids
//! (`tigerstyle-by-place`). Growing history, such as the catalog of checkpoints and the record,
//! lives outside it, on disk.

const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const events = @import("events.zig");
const effects = @import("effects.zig");

/// A caller's session (`call-ids`): the number and the reply of its last request.
pub const Session = struct {
    id: ids.SessionId,
    /// 0 before the session's first request.
    last_number: u64,
    content_hash: [32]u8,
    reply: api.Reply,
    /// The input that last used this session; the session used longest ago is evicted first.
    last_input: u64,
};

pub const Operation = struct {
    id: ids.OperationId,
    computer: ?ids.ComputerId,
    kind: api.OperationKind,
    effect: ids.EffectId,
    /// The state the computer goes back to when the operation fails, for one that changes it.
    before: ?api.ComputerState,
    /// For an operation that opens or closes a one-shot port: the port already forwarded its
    /// one response, so it closes whatever the driver answers.
    port_finished: bool,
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
    operations: api.List(Operation, limits.operations),
    effects: api.List(effects.EffectRow, limits.effects),
    /// Checkpoints whose creation failed lately, so a restore or a fork of one is refused. The
    /// catalog on disk is the authority for older ones.
    failed_checkpoints: api.List(ids.CheckpointId, limits.failed_checkpoints),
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
        self.effects.len = 0;
        self.failed_checkpoints.len = 0;
        self.ring.last = 0;
    }

    pub fn lastEvent(self: *const State) ids.EventSeq {
        return ids.make(ids.EventSeq, self.ring.last);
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
