//! One step of the simulated world (`Action`), and a history of them.
//!
//! An action holds everything that step decides: who acts, what is sent, and what goes wrong
//! around it. The world applies it with no random choice of its own, so a history is replayed by
//! applying its actions again, and still means something with any of them removed. That is what
//! lets a failing history be shrunk by removal (`shrink.zig`).
//!
//! An action names rows by position, not by id: "the second computer", not "computer 7". An id
//! field of a call or an observation holds a `Pick`, which the world turns into the id of a row
//! the state holds when the action is applied, or into an id it does not hold. So an action keeps
//! its meaning when the actions before it change which ids exist.
//!
//! # The fault model (`simulator-faults`)
//!
//! Every fault the simulator makes is one of `Fault`, and each is made on purpose, by an action
//! or by a field of one. What must hold under each is a law of `laws.zig`.
//!
//! Between a caller and the engine, any message may be lost, repeated or stale:
//! - `reply_lost`: the reply never reaches the caller, which then sends its call again.
//! - `call_sent_again`, `call_sent_again_with_other_content`: a number sent twice.
//! - `old_number_sent`, `number_skipped`: a number below, or past, the session's next.
//! - `call_from_inside_a_computer`: a call whose transport says it came from a computer.
//! - `session_of_an_older_history_used`, `evicted_session_used`: a session the engine no longer
//!   holds.
//!
//! Each driver misbehaves: its answer comes late, out of order, twice, for another operation,
//! for nothing, or says it failed, and what it sees arrives at any time:
//! - `result_delayed`: an effect answered `delay_steps` steps or more after it was asked. While
//!   drivers stall, none answers at all, without bound.
//! - `results_out_of_order`: an effect answered while one asked before it is not.
//! - `result_sent_twice`, `result_for_another_operation`, `result_for_no_effect`.
//! - `result_after_a_restart`: an answer to an engine that stopped and started since it asked.
//! - every `DriverFailure`, for every effect (`Coverage.failures`, `Coverage.works`): the disk
//!   fills, the port is taken, the checkpoint is not there, the virtual machine dies.
//! - `port_finished_early`: a one-shot port forwards its response before its driver answered.
//! - `observation_of_nothing`: a driver saw something of a computer or a port that is gone.
//!
//! The engine's process stops at any point, and its disk tears the write under way:
//! - `stopped_before_a_write`, `write_torn`, `stopped_after_a_flush`, `stopped_between_inputs`.
//! - `history_rebuilt`: the engine's files are lost and it starts a new history.
//!
//! The clock jumps and reads old values:
//! - `clock_jumped`: one tick takes the clock past a link's whole time.
//! - `clock_read_backwards`: a reading older than the last one.
//!
//! A client follows late, loses its connection, and is cut inside an input:
//! - `client_left_behind`: its next event has left the ring.
//! - `client_of_an_older_history`: the engine was rebuilt since it last followed.
//! - `events_cut_inside_an_input`: it holds part of an input's events when its read ends.
//! - `client_disconnected`.
//!
//! The tables fill:
//! - `table_full`: a call is refused for room.
//! - `sessions_full`, `links_full`: a new session or link pushes the oldest out.

const std = @import("std");
const engine = @import("engine");

const api = engine.api;
const core = engine.core;
const input = core.input;

pub const Fault = enum {
    reply_lost,
    call_sent_again,
    call_sent_again_with_other_content,
    old_number_sent,
    number_skipped,
    call_from_inside_a_computer,
    session_of_an_older_history_used,
    evicted_session_used,
    result_delayed,
    results_out_of_order,
    result_sent_twice,
    result_for_another_operation,
    result_for_no_effect,
    result_after_a_restart,
    port_finished_early,
    observation_of_nothing,
    stopped_before_a_write,
    write_torn,
    stopped_after_a_flush,
    stopped_between_inputs,
    history_rebuilt,
    clock_jumped,
    clock_read_backwards,
    client_left_behind,
    client_of_an_older_history,
    events_cut_inside_an_input,
    client_disconnected,
    table_full,
    sessions_full,
    links_full,
};

/// An effect answered this many steps or more after it was asked was delayed.
pub const delay_steps: u64 = 64;

/// How the engine stops around one input.
pub const Crash = enum(u8) {
    none = 1,
    /// Before the input reaches the disk: it never happened.
    before_write = 2,
    /// Half of the input's slot reached the disk.
    torn_write = 3,
    /// The input is on disk, and its outputs never left.
    after_flush = 4,
};

/// What goes wrong around one input.
pub const Around = struct {
    crash: Crash,
    /// The clients still connected once the engine has started again, one bit each.
    reconnect: u8,
};

pub const calm: Around = .{ .crash = .none, .reconnect = 0xff };

/// The id of a row, chosen by position. The world turns it into an id when the action is applied.
pub const Pick = struct {
    /// A row the state holds, by position; when clear, any id up to the next one never given.
    held: bool,
    index: u32,

    /// The pick an id field of an action holds.
    pub fn of(id: anytype) Pick {
        const raw: u64 = @backingInt(id);
        return .{ .held = raw >> 63 == 0, .index = @truncate(raw) };
    }

    /// The id field that holds this pick.
    pub fn as(pick: Pick, comptime Id: type) Id {
        const flag: u64 = if (pick.held) 0 else 1 << 63;
        return @fromBackingInt(flag | pick.index);
    }
};

pub const CallMode = enum(u8) {
    /// The caller's next call; while one of its calls has no reply yet, that call again.
    fresh = 1,
    /// The call without a reply, again.
    again = 2,
    /// The number of the call without a reply, with other content.
    other_content = 3,
    /// A number the session is past.
    old_number = 4,
    /// A number past the session's next.
    skipped_number = 5,
};

pub const Call = struct {
    client: u8,
    mode: CallMode,
    origin: api.CallerOrigin,
    /// Its id fields hold picks.
    call: api.MutationCall,
    /// Which older number, or how far past the next.
    distance: u16,
    /// With `other_content`: the same `secrets.add` with another value, when the call is one.
    same_call_other_value: bool,
    reply_lost: bool,
    around: Around,
};

pub const Register = struct {
    client: u8,
    origin: api.CallerOrigin,
    reply_lost: bool,
    around: Around,
};

/// Registers whose sessions nobody keeps: they fill the table and push the oldest out.
pub const Registers = struct { count: u16 };

/// The pick of the effect asked last, whatever others wait for an answer.
pub const asked_last: u16 = std.math.maxInt(u16);

pub const Driver = struct {
    /// Which effect without an answer, by position among them, or `asked_last`.
    pick: u16,
    outcome: core.effects.DriverOutcome,
    around: Around,
};

pub const Stale = enum(u8) {
    /// A result the engine already took.
    sent_twice = 1,
    /// The effect of an operation under way, under another operation's number.
    another_operation = 2,
    /// An effect and an operation never given.
    no_effect = 3,
};

pub const StaleResult = struct {
    how: Stale,
    pick: u16,
    outcome: core.effects.DriverOutcome,
};

pub const Observe = struct {
    /// Its id fields hold picks, and its helper generations how many generations before the
    /// computer's current helper the one that reports is, from 0 to 2.
    observation: input.RawObservation,
    around: Around,
};

pub const Clock = struct {
    advance_ns: u64,
    /// A reading older than the last one, by `advance_ns`.
    backwards: bool,
    around: Around,
};

/// A malformed input, which validation or the transport refuses before the core.
pub const Malformed = enum(u8) {
    trailing_byte = 1,
    unknown_group = 2,
    wrong_checksum = 3,
    private_host = 4,
    result_for_effect_zero = 5,
    url_longer_than_its_bound = 6,
    read_sent_as_a_request = 7,
    url_not_http = 8,
    version_unsupported = 9,
    register_under_a_session = 10,
    request_number_zero = 11,
    callback_port_zero = 12,
    computer_name_uppercase = 13,
    variable_lowercase = 14,
    guest_port_zero = 15,
    checkpoint_zero = 16,
    secret_host_twice = 17,
    label_not_printable = 18,
    another_kind_of_message = 19,

    /// The named failure the input is refused with.
    pub fn refusedWith(kind: Malformed) api.ErrorCode {
        return switch (kind) {
            .private_host => .invalid_host,
            .version_unsupported => .version_unsupported,
            .trailing_byte, .unknown_group, .wrong_checksum, .result_for_effect_zero, .url_longer_than_its_bound => .invalid_input,
            .read_sent_as_a_request, .url_not_http, .register_under_a_session, .request_number_zero, .callback_port_zero => .invalid_input,
            .computer_name_uppercase, .variable_lowercase, .guest_port_zero, .checkpoint_zero, .secret_host_twice => .invalid_input,
            .label_not_printable, .another_kind_of_message => .invalid_input,
        };
    }
};

pub const Bad = struct { kind: Malformed, pick: u32 };

pub const Follow = struct {
    client: u8,
    /// Follows even when the client is not connected: it connects again to do so.
    wake: bool,
    /// How many events reach the client before its connection is cut; 0 for all of them.
    cut_after: u8,
};

pub const Connect = struct { client: u8 };

pub const Restart = struct { reconnect: u8 };

pub const Read = struct {
    /// Its id fields hold picks.
    call: api.ReadCall,
};

pub const Settle = struct {
    /// Whether every client also connects and reads until it holds the last event. When not,
    /// a client that follows rarely stays behind.
    clients: bool,
};

/// One step of the world. An action added here does not compile until the generator gives it a
/// weight (`gen.zig`) and the world applies it (`world.zig`).
pub const Action = union(enum(u8)) {
    call: Call = 1,
    register: Register = 2,
    registers: Registers = 3,
    driver: Driver = 4,
    stale_result: StaleResult = 5,
    observe: Observe = 6,
    clock: Clock = 7,
    malformed: Bad = 8,
    follow: Follow = 9,
    connect: Connect = 10,
    /// The engine stops between two inputs and starts again.
    restart: Restart = 11,
    /// The engine saves its state and starts its log again.
    save: void = 12,
    /// The engine's files are lost: a new history begins.
    rebuild: void = 13,
    read: Read = 14,
    /// The faults stop, and the liveness laws are checked within their numbers.
    settle: Settle = 15,
};

pub const Kind = std.meta.Tag(Action);

/// A history: actions, kept as their encodings.
pub const History = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// Where each action's encoding ends.
    ends: std.ArrayList(usize) = .empty,

    pub const size_max = api.maxEncodedSize(Action);

    pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
        h.bytes.deinit(gpa);
        h.ends.deinit(gpa);
    }

    pub fn len(h: *const History) usize {
        return h.ends.items.len;
    }

    pub fn clear(h: *History) void {
        h.bytes.clearRetainingCapacity();
        h.ends.clearRetainingCapacity();
    }

    pub fn append(h: *History, gpa: std.mem.Allocator, action: *const Action) error{OutOfMemory}!void {
        try h.bytes.ensureUnusedCapacity(gpa, size_max);
        const room = h.bytes.unusedCapacitySlice();
        const written = api.encodeToBuffer(Action, action, room) catch |err| switch (err) {
            // Room was made for the largest action.
            error.NoSpace => return error.OutOfMemory,
        };
        h.bytes.items.len += written.len;
        try h.ends.append(gpa, h.bytes.items.len);
    }

    /// The encoding of the action at `index`.
    pub fn encoded(h: *const History, index: usize) []const u8 {
        const start = if (index == 0) 0 else h.ends.items[index - 1];
        return h.bytes.items[start..h.ends.items[index]];
    }

    pub fn get(h: *const History, index: usize, out: *Action) api.DecodeError!void {
        return api.decodeAll(Action, h.encoded(index), out);
    }

    /// Adds the action at `index` of `from`.
    pub fn appendFrom(h: *History, gpa: std.mem.Allocator, from: *const History, index: usize) error{OutOfMemory}!void {
        try h.bytes.appendSlice(gpa, from.encoded(index));
        try h.ends.append(gpa, h.bytes.items.len);
    }
};

/// Prints one action, as a line of a history.
pub fn print(action: *const Action) void {
    @import("same.zig").print(Action, action);
}

const testing = std.testing;

test "an action is kept as its encoding and read back the same" {
    var h: History = .{};
    defer h.deinit(testing.allocator);
    const first: Action = .{ .call = .{
        .client = 2,
        .mode = .fresh,
        .origin = .host,
        .call = .{ .computers = .{ .start = .{ .computer = (Pick{ .held = true, .index = 1 }).as(api.ComputerId) } } },
        .distance = 0,
        .same_call_other_value = false,
        .reply_lost = true,
        .around = calm,
    } };
    const second: Action = .{ .clock = .{ .advance_ns = 5, .backwards = false, .around = .{ .crash = .torn_write, .reconnect = 3 } } };
    try h.append(testing.allocator, &first);
    try h.append(testing.allocator, &second);
    try h.append(testing.allocator, &.{ .settle = .{ .clients = true } });
    try testing.expectEqual(@as(usize, 3), h.len());
    const back = try testing.allocator.create(Action);
    defer testing.allocator.destroy(back);
    try h.get(0, back);
    try testing.expect(@import("same.zig").eql(Action, &first, back));
    try h.get(1, back);
    try testing.expect(@import("same.zig").eql(Action, &second, back));

    var kept: History = .{};
    defer kept.deinit(testing.allocator);
    try kept.appendFrom(testing.allocator, &h, 1);
    try kept.get(0, back);
    try testing.expect(@import("same.zig").eql(Action, &second, back));

    const pick = Pick.of(first.call.call.computers.start.computer);
    try testing.expect(pick.held and pick.index == 1);
    try testing.expect(!Pick.of((Pick{ .held = false, .index = 9 }).as(api.ComputerId)).held);
}
