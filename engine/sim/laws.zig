//! The laws the simulator holds the core to: one named list (`Law`), each law said in one
//! sentence (`says`).
//!
//! A safety law holds after every step. Most are read from one transition of the core: the state
//! before an input, the input, what the core put out and the state after (`transition_laws`).
//! They are pure, so the random histories and the exhaustive search both check the same ones. The
//! others need what only the loop around the core has (its log, its clients), and the simulator's
//! world checks them where it holds those.
//!
//! A liveness law holds once the faults stop, within its number (`liveness-has-a-number`):
//! `bounds` holds each number.
//!
//! Every law has a fault planted for it (`Planted`), and no law compiles without one
//! (`check-must-catch-a-fault`).

const std = @import("std");
const engine = @import("engine");
const same = @import("same.zig");

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const limits = core.limits;
const moves = core.moves;
const State = core.State;
const Operation = core.Operation;
const Projection = core.projection.Projection;
const Follower = core.projection.Follower;

pub const Kind = enum {
    /// Holds after every step.
    safety,
    /// Holds once the faults stop, within its number.
    liveness,
};

pub const Law = enum {
    state_holds_its_invariants,
    events_are_numbered_in_order,
    unchanged_input_leaves_no_trace,
    every_input_gets_its_answer,
    repeated_call_does_nothing_twice,
    sessions_evict_the_one_used_longest_ago,
    refused_call_changes_only_its_session,
    operations_start_and_finish_once,
    computers_move_by_the_table,
    main_is_one_and_never_dropped,
    checkpoints_keep_their_lineage,
    ports_are_unique_and_none_leaks,
    secrets_and_attachments_hold_together,
    links_resolve_once,
    rows_keep_their_identity,
    failures_are_the_ones_classed,
    client_follows_every_event,
    app_shows_only_real_states,
    saved_state_round_trips,
    restart_rebuilds_the_same_state,
    refused_input_never_reaches_the_core,
    read_agrees_with_state,
    operations_end_once_drivers_answer,
    links_resolve_once_their_time_passed,
    clients_catch_up,
};

pub const Entry = struct {
    kind: Kind,
    says: []const u8,
};

/// What each law says. A law added to `Law` does not compile until it is said here.
pub const registry: std.EnumArray(Law, Entry) = .init(.{
    .state_holds_its_invariants = .{ .kind = .safety, .says = "Every state between two inputs holds `State.check()`, what a client would be sent of it holds `Projection.check()`, and no counter, clock or number went back." },
    .events_are_numbered_in_order = .{ .kind = .safety, .says = "The events of an input take the next numbers, one by one, and only the last one ends the input." },
    .unchanged_input_leaves_no_trace = .{ .kind = .safety, .says = "An input the core says changed nothing changed no byte of the state, and put out no event and no effect." },
    .every_input_gets_its_answer = .{ .kind = .safety, .says = "A request gets a reply, a register a session or a refusal, and nothing else gets an answer." },
    .repeated_call_does_nothing_twice = .{ .kind = .safety, .says = "A session's last number sent again with the same content gets its first reply and changes nothing; with other content, an older number or a skipped one it is refused and changes nothing." },
    .sessions_evict_the_one_used_longest_ago = .{ .kind = .safety, .says = "A register gives the next session, and a full table first evicts the session used longest ago and no other." },
    .refused_call_changes_only_its_session = .{ .kind = .safety, .says = "A refused call changes only what its session remembers of it, and puts out only `call_refused`." },
    .operations_start_and_finish_once = .{ .kind = .safety, .says = "An operation is under way from its `operation_started`, with its one effect, to its one `operation_finished`, which only its driver's result brings; any other result changes nothing." },
    .computers_move_by_the_table = .{ .kind = .safety, .says = "A control is refused or moves its computer as `moves.table` says, and the computer ends where the table says for what its driver answered." },
    .main_is_one_and_never_dropped = .{ .kind = .safety, .says = "There is at most one main, and once it is set up nothing removes it." },
    .checkpoints_keep_their_lineage = .{ .kind = .safety, .says = "A computer is at the checkpoint last taken of it or last restored, each such step names the checkpoint it came from, a fork starts from the one it was made from, and a checkpoint that failed is never restored or forked." },
    .ports_are_unique_and_none_leaks = .{ .kind = .safety, .says = "No two ports hold one port of your Mac, a new one takes the lowest free or its callback's, and nothing of a removed computer stays." },
    .secrets_and_attachments_hold_together = .{ .kind = .safety, .says = "Every attachment names a secret and a computer the state holds, once per computer and per variable, and a deleted secret leaves none." },
    .links_resolve_once = .{ .kind = .safety, .says = "A link is resolved once, by the answer, the clock or the full table that its resolution names, and never approved once its time has passed." },
    .rows_keep_their_identity = .{ .kind = .safety, .says = "What makes a row itself never changes: a computer's name, role and parent, a secret's name and hosts, a port's numbers, a link." },
    .failures_are_the_ones_classed = .{ .kind = .safety, .says = "The core gives only the named failures `reach` says it gives." },
    .client_follows_every_event = .{ .kind = .safety, .says = "A client that applies every event shows the engine's state after each input, and the state before it until the input's last event." },
    .app_shows_only_real_states = .{ .kind = .safety, .says = "A client that follows late, is left behind or is cut inside an input shows only a state the engine had." },
    .saved_state_round_trips = .{ .kind = .safety, .says = "A saved state reads back as the same state and is written again as the same bytes." },
    .restart_rebuilds_the_same_state = .{ .kind = .safety, .says = "The saved state and the log rebuild the state the engine was in, and each logged input puts out the same when applied again." },
    .refused_input_never_reaches_the_core = .{ .kind = .safety, .says = "An input validation refuses changes neither the state nor the log, and a valid input is never refused." },
    .read_agrees_with_state = .{ .kind = .safety, .says = "A read answered from what a client holds is the read answered from the engine's state." },
    .operations_end_once_drivers_answer = .{ .kind = .liveness, .says = "Once every driver answers, within one answer per operation under way no operation is under way, no computer is between two states and no port is opening or closing." },
    .links_resolve_once_their_time_passed = .{ .kind = .liveness, .says = "Once a link's time has passed, within `bounds.expiry_ticks` ticks of the clock the core asked for, no link is pending." },
    .clients_catch_up = .{ .kind = .liveness, .says = "A connected client that keeps reading holds the engine's last event within `bounds.follow_reads` reads." },
});

/// The number of each liveness law.
pub const bounds = struct {
    /// Driver answers until no operation is under way: each ends one, and none starts.
    pub const drain_answers: usize = limits.operations;
    /// Ticks of the clock until no link is pending: the jump past the links' time, then one per
    /// `link_expiries_per_tick` links still due.
    pub const expiry_ticks: usize = (limits.links + limits.link_expiries_per_tick - 1) / limits.link_expiries_per_tick + 1;
    /// Reads of the ring until a client holds the last event: a start from the whole state, then
    /// reads that each hand out at least one whole input.
    pub const follow_reads: usize = limits.events / (limits.read_events_max - limits.events_per_input_max + 1) + 2;
};

pub const Violation = struct {
    law: Law,
    detail: []const u8,
};

/// How many times each law was checked.
pub const Counts = std.EnumArray(Law, u64);

// ---------------------------------------------------------------------------------------------
// One transition of the core
// ---------------------------------------------------------------------------------------------

/// The state before an input: every table of it, and the number of its last event. The events
/// themselves are not kept.
pub const Before = struct {
    history: @FieldType(State, "history"),
    last_input: @FieldType(State, "last_input"),
    awake_ns: @FieldType(State, "awake_ns"),
    next: @FieldType(State, "next"),
    sessions: @FieldType(State, "sessions"),
    computers: @FieldType(State, "computers"),
    secrets: @FieldType(State, "secrets"),
    attachments: @FieldType(State, "attachments"),
    links: @FieldType(State, "links"),
    ports: @FieldType(State, "ports"),
    operations: @FieldType(State, "operations"),
    failed_checkpoints: @FieldType(State, "failed_checkpoints"),
    last_event: u64,
};

comptime {
    // A field added to the state is kept here too, or no law would see it change.
    for (@typeInfo(State).@"struct".field_names, @typeInfo(State).@"struct".field_types) |name, F| {
        if (F == core.events.Ring) continue;
        if (!@hasField(Before, name)) @compileError("the state before an input does not keep `" ++ name ++ "`");
    }
    if (@typeInfo(Before).@"struct".field_names.len != @typeInfo(State).@"struct".field_names.len) {
        @compileError("the state before an input keeps a field the state does not have");
    }
}

/// Keeps `state` as the state before the next input.
pub fn snapshot(before: *Before, state: *const State) void {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == core.events.Ring) {
            before.last_event = @field(state, name).last;
        } else if (comptime core.meta.isList(F)) {
            same.copyTable(&@field(before, name), &@field(state, name));
        } else {
            @field(before, name) = @field(state, name);
        }
    }
}

pub const Transition = struct {
    before: *const Before,
    after: *const State,
    input: *const input.Body,
    out: *const core.Outputs,
};

/// The events an input put out, in order.
pub const Events = struct {
    ring: *const core.events.Ring,
    seq: u64,
    last: u64,

    pub fn next(self: *Events) ?*const api.EventRecord {
        if (self.seq > self.last) return null;
        const record = self.ring.get(self.seq) orelse {
            self.seq = self.last + 1;
            return null;
        };
        self.seq += 1;
        return record;
    }
};

pub fn eventsOf(t: *const Transition) Events {
    const range = t.out.events orelse return .{ .ring = &t.after.ring, .seq = 1, .last = 0 };
    return .{ .ring = &t.after.ring, .seq = range.first, .last = range.last };
}

/// The row of `list` whose id is `id`.
pub fn rowOf(list: anytype, id: anytype) ?*const @TypeOf(list.*).Item {
    for (list.constSlice()) |*row| {
        if (row.id == id) return row;
    }
    return null;
}

/// The reply to the input, when it got one.
pub fn replyOf(t: *const Transition) ?*const api.Reply {
    if (t.out.answer) |*answer| {
        switch (answer.*) {
            .reply => |*reply| return reply,
            .registered => return null,
        }
    }
    return null;
}

/// The request the input is, when it is one.
pub fn requestOf(t: *const Transition) ?*const input.Request {
    return switch (t.input.*) {
        .request => |*r| r,
        .register, .driver, .observation, .clock => null,
    };
}

/// The request the input is, when it is one the core carried out: its session took it as its
/// next number.
pub fn carriedOut(t: *const Transition) ?*const input.Request {
    const r = requestOf(t) orelse return null;
    return if (t.out.changed) r else null;
}

/// The code a reply refuses with, when it refuses.
pub fn refusalOf(reply: *const api.Reply) ?api.ErrorCode {
    return switch (reply.*) {
        .refused => |code| code,
        .accepted => null,
    };
}

/// The driver's result the input is, when it is one.
pub fn resultOf(t: *const Transition) ?core.effects.DriverResult {
    return switch (t.input.*) {
        .driver => |d| d,
        .register, .request, .observation, .clock => null,
    };
}

/// The operation under way that the input ends, when it is the result of its driver.
pub fn endedOperation(t: *const Transition) ?*const Operation {
    const result = resultOf(t) orelse return null;
    for (t.before.operations.constSlice()) |*op| {
        if (op.effect == result.effect and op.id == result.op) return op;
    }
    return null;
}

fn outcomeOf(result: core.effects.DriverResult) moves.Outcome {
    return switch (result.outcome) {
        .ok => .done,
        .failed => .failed,
    };
}

/// Whether the reply is a refusal with one of `codes`.
pub fn refusedWith(reply: *const api.Reply, codes: []const api.ErrorCode) bool {
    const code = refusalOf(reply) orelse return false;
    return std.mem.indexOfScalar(api.ErrorCode, codes, code) != null;
}

/// Whether every field of the state but `skip` is what it was before the input.
fn sameBut(t: *const Transition, comptime skip: []const []const u8) bool {
    comptime for (skip) |name| {
        if (!@hasField(Before, name)) @compileError("the state before an input has no `" ++ name ++ "`");
    };
    const info = @typeInfo(Before).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const skipped = comptime for (skip) |s| {
            if (std.mem.eql(u8, s, name)) break true;
        } else false;
        if (!skipped) {
            if (comptime std.mem.eql(u8, name, "last_event")) {
                if (t.before.last_event != t.after.ring.last) return false;
            } else {
                if (!same.eql(F, &@field(t.before, name), &@field(t.after, name))) return false;
            }
        }
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// The named failures the core gives
// ---------------------------------------------------------------------------------------------

/// Who gives a named failure.
pub const Reach = struct {
    /// The core refuses a call with it.
    reply: bool = false,
    /// An operation ends with it, as its driver said.
    operation: bool = false,
    /// Validation refuses an input with it, before the core.
    validation: bool = false,
    /// Who gives it, when neither the core nor validation does.
    outside: ?[]const u8 = null,
};

/// Every named failure of the protocol, and who gives it. A failure added to the protocol does
/// not compile until it is classed here.
pub const reach: std.EnumArray(api.ErrorCode, Reach) = .init(.{
    .engine_unreachable = .{ .outside = "the client, when no engine answers" },
    .version_unsupported = .{ .validation = true },
    .unauthenticated = .{ .outside = "the transport, before a message is read" },
    .invalid_input = .{ .reply = true, .validation = true },
    .session_evicted = .{ .reply = true },
    .number_too_low = .{ .reply = true },
    .content_differs = .{ .reply = true },
    .source_full = .{ .outside = "the loop, when an answer is too large to send" },
    .table_full = .{ .reply = true },
    .record_behind = .{ .outside = "the loop, of the record" },
    .outcome_unknown = .{ .outside = "the client, when a reply never came" },
    .not_allowed = .{ .reply = true },
    .already_set_up = .{ .reply = true },
    .disk_too_small = .{ .operation = true },
    .unknown_computer = .{ .reply = true },
    .invalid_state = .{ .reply = true },
    .operation_under_way = .{ .reply = true },
    .cannot_drop_main = .{ .reply = true },
    .computer_running = .{ .reply = true },
    .invalid_host = .{ .validation = true },
    .duplicate_secret_name = .{ .reply = true },
    .empty_hosts = .{ .reply = true },
    .unknown_secret = .{ .reply = true },
    .unknown_checkpoint = .{ .reply = true, .operation = true },
    .unknown_link = .{ .reply = true },
    .port_busy = .{ .reply = true, .operation = true },
    .expired = .{ .reply = true },
    .unknown_port = .{ .reply = true },
    .not_supported_in_mvp = .{ .reply = true },
    .unknown_receipt = .{ .outside = "the loop, of the receipts" },
    .write_failed = .{ .outside = "the loop, when the disk refuses a write" },
    .state_damaged = .{ .outside = "the loop, when the saved state does not read" },
    .log_damaged = .{ .outside = "the loop, when the log does not read" },
    .driver_failed = .{ .operation = true },
});

comptime {
    @setEvalBranchQuota(100_000);
    for (std.enums.values(api.ErrorCode)) |code| {
        const r = reach.get(code);
        const inside = r.reply or r.operation or r.validation;
        if (inside == (r.outside != null)) @compileError("`" ++ @tagName(code) ++ "` is given by the core or by something else, not both and not neither");
    }
    // An operation ends with exactly the failures a driver may report.
    for (std.enums.values(api.ErrorCode)) |code| {
        var reported = false;
        for (std.enums.values(core.effects.DriverFailure)) |failure| {
            if (failure.code() == code) reported = true;
        }
        if (reported != reach.get(code).operation) @compileError("`" ++ @tagName(code) ++ "` is classed against what a driver may report");
    }
    // Validation refuses with exactly the failures its errors name.
    for (std.enums.values(api.ErrorCode)) |code| {
        var named = false;
        for (@typeInfo(input.ValidationError).error_set.error_names.?) |name| {
            const err: input.ValidationError = @errorCast(@field(anyerror, name));
            if (input.refusal(err) == code) named = true;
        }
        if (named != reach.get(code).validation) @compileError("`" ++ @tagName(code) ++ "` is classed against what validation refuses with");
    }
}

// ---------------------------------------------------------------------------------------------
// Safety laws read from one transition
// ---------------------------------------------------------------------------------------------

const TransitionLaw = struct {
    law: Law,
    holds: *const fn (*const Transition) ?[]const u8,
};

/// The laws read from one transition, in the order they are checked. Each gives what is wrong
/// with the transition, or null when it holds.
pub const transition_laws = [_]TransitionLaw{
    .{ .law = .state_holds_its_invariants, .holds = stateHoldsItsInvariants },
    .{ .law = .events_are_numbered_in_order, .holds = eventsAreNumberedInOrder },
    .{ .law = .unchanged_input_leaves_no_trace, .holds = unchangedInputLeavesNoTrace },
    .{ .law = .every_input_gets_its_answer, .holds = everyInputGetsItsAnswer },
    .{ .law = .repeated_call_does_nothing_twice, .holds = repeatedCallDoesNothingTwice },
    .{ .law = .sessions_evict_the_one_used_longest_ago, .holds = sessionsEvictTheOneUsedLongestAgo },
    .{ .law = .refused_call_changes_only_its_session, .holds = refusedCallChangesOnlyItsSession },
    .{ .law = .operations_start_and_finish_once, .holds = operationsStartAndFinishOnce },
    .{ .law = .computers_move_by_the_table, .holds = computersMoveByTheTable },
    .{ .law = .main_is_one_and_never_dropped, .holds = mainIsOneAndNeverDropped },
    .{ .law = .checkpoints_keep_their_lineage, .holds = checkpointsKeepTheirLineage },
    .{ .law = .ports_are_unique_and_none_leaks, .holds = portsAreUniqueAndNoneLeaks },
    .{ .law = .secrets_and_attachments_hold_together, .holds = secretsAndAttachmentsHoldTogether },
    .{ .law = .links_resolve_once, .holds = linksResolveOnce },
    .{ .law = .rows_keep_their_identity, .holds = rowsKeepTheirIdentity },
    .{ .law = .failures_are_the_ones_classed, .holds = failuresAreTheOnesClassed },
};

/// Whether `law` is read from one transition.
pub fn readFromOneTransition(law: Law) bool {
    for (transition_laws) |entry| {
        if (entry.law == law) return true;
    }
    return false;
}

/// What is wrong with the transition under `law`, or null when the law holds of it.
pub fn holds(law: Law, t: *const Transition) ?[]const u8 {
    inline for (transition_laws) |entry| {
        if (entry.law == law) return entry.holds(t);
    }
    return null;
}

/// Checks every law read from one transition, and gives the first that fails.
pub fn checkTransition(t: *const Transition, ran: *Counts) ?Violation {
    inline for (transition_laws) |entry| {
        ran.getPtr(entry.law).* += 1;
        if (entry.holds(t)) |detail| return .{ .law = entry.law, .detail = detail };
    }
    return null;
}

fn stateHoldsItsInvariants(t: *const Transition) ?[]const u8 {
    t.after.check() catch |err| return @errorName(err);
    const marks: core.invariants.Marks = .{
        .history = t.before.history,
        .last_input = t.before.last_input,
        .awake_ns = t.before.awake_ns,
        .last_event = t.before.last_event,
        .next = t.before.next,
    };
    core.invariants.checkFollows(&marks, t.after) catch |err| return @errorName(err);
    return null;
}

fn eventsAreNumberedInOrder(t: *const Transition) ?[]const u8 {
    const range = t.out.events orelse {
        if (t.after.ring.last != t.before.last_event) return "the ring took an event the outputs do not tell";
        return null;
    };
    if (!t.out.changed) return "an input that changed nothing put out events";
    if (range.first != t.before.last_event +| 1) return "the first event of an input does not follow the last event before it";
    if (range.last < range.first or range.last != t.after.ring.last) return "the last event of an input is not the ring's last";
    if (range.last - range.first >= limits.events_per_input_max) return "one input put out more events than one message holds";
    var seq = range.first;
    while (seq <= range.last) : (seq += 1) {
        const record = t.after.ring.get(seq) orelse return "an event of the input is not in the ring under its number";
        if (record.ends_input != (seq == range.last)) return "the end of an input is marked on another event than its last";
    }
    return null;
}

fn unchangedInputLeavesNoTrace(t: *const Transition) ?[]const u8 {
    if (t.out.changed) {
        if (t.after.last_input != t.before.last_input +| 1) return "an input that changed the state did not take the next number";
        return null;
    }
    if (t.out.effects.len != 0) return "an input that changed nothing put out an effect";
    if (t.out.events != null) return "an input that changed nothing put out an event";
    if (!sameBut(t, &.{})) return "an input the core says changed nothing changed the state";
    return null;
}

fn everyInputGetsItsAnswer(t: *const Transition) ?[]const u8 {
    switch (t.input.*) {
        .register => |r| {
            const answer = t.out.answer orelse return "a register got no answer";
            switch (r.origin) {
                .host => switch (answer) {
                    .registered => {},
                    .reply => return "a register from your Mac got a reply instead of a session",
                },
                .computer => switch (answer) {
                    .registered => return "a register from inside a computer got a session",
                    .reply => {},
                },
            }
        },
        .request => if (replyOf(t) == null) return "a request got no reply",
        .driver, .observation, .clock => if (t.out.answer != null) return "an input that is not a call got an answer",
    }
    return null;
}

/// Null when the reply refuses with `code` and the input changed nothing; `detail` otherwise.
fn refusedUnchanged(t: *const Transition, reply: *const api.Reply, code: api.ErrorCode, detail: []const u8) ?[]const u8 {
    if (t.out.changed) return detail;
    if (!refusedWith(reply, &.{code})) return detail;
    return null;
}

fn repeatedCallDoesNothingTwice(t: *const Transition) ?[]const u8 {
    const r = requestOf(t) orelse {
        switch (t.input.*) {
            .register => |reg| switch (reg.origin) {
                .host => {},
                // A register from inside a computer opens no session.
                .computer => {
                    const reply = replyOf(t) orelse return "a register from inside a computer was not refused";
                    return refusedUnchanged(t, reply, .not_allowed, "a register from inside a computer was not refused");
                },
            },
            // What a session remembers changes only by its own calls.
            .driver, .observation, .clock => if (!same.eql(@TypeOf(t.before.sessions), &t.before.sessions, &t.after.sessions)) return "an input that is no call changed a session",
            .request => {},
        }
        return null;
    };
    const reply = replyOf(t) orelse return "a request got no reply";
    switch (r.origin) {
        .host => {},
        .computer => return refusedUnchanged(t, reply, .not_allowed, "a call from inside a computer was not refused"),
    }
    if (r.history != t.before.history) return refusedUnchanged(t, reply, .session_evicted, "a call of a session of another history was not refused");
    const session = rowOf(&t.before.sessions, r.session) orelse {
        return refusedUnchanged(t, reply, .session_evicted, "a call of a session the table does not hold was not refused");
    };
    if (session.last) |*last| {
        if (r.number < last.number) return refusedUnchanged(t, reply, .number_too_low, "an older number was not refused");
        if (r.number == last.number) {
            if (!std.mem.eql(u8, &last.content_hash, &r.content_hash)) {
                return refusedUnchanged(t, reply, .content_differs, "a repeated number with other content was not refused");
            }
            if (t.out.changed) return "a repeated call ran again";
            if (!same.eql(api.Reply, reply, &last.reply)) return "a repeated call got another reply than its first";
            return null;
        }
        if (r.number - last.number > 1) return refusedUnchanged(t, reply, .invalid_input, "a number that skips one was not refused");
    } else if (r.number != 1) {
        return refusedUnchanged(t, reply, .invalid_input, "a first request under another number than 1 was not refused");
    }
    // The session's next number: the call is carried out, and the session keeps its reply.
    if (!t.out.changed) return "a new call was not carried out";
    const kept = rowOf(&t.after.sessions, r.session) orelse return "the session of a call that was carried out is gone";
    if (kept.last) |*now| {
        if (now.number != r.number or !std.mem.eql(u8, &now.content_hash, &r.content_hash)) return "the session does not keep its last call";
        if (!same.eql(api.Reply, &now.reply, reply)) return "the session keeps another reply than the one it gave";
    } else return "the session does not keep its last call";
    if (kept.last_input != t.after.last_input) return "the session does not keep when it was last used";
    if (t.after.sessions.len != t.before.sessions.len) return "a call added or removed a session";
    for (t.before.sessions.constSlice(), t.after.sessions.constSlice()) |*was, *now| {
        if (was.id != now.id) return "a call changed the table of sessions";
        if (was.id != r.session and !same.eql(@TypeOf(was.*), was, now)) return "a call changed another session than its own";
    }
    return null;
}

fn sessionsEvictTheOneUsedLongestAgo(t: *const Transition) ?[]const u8 {
    const origin = switch (t.input.*) {
        .register => |r| r.origin,
        .request, .driver, .observation, .clock => return null,
    };
    switch (origin) {
        .host => {},
        .computer => return null,
    }
    if (!t.out.changed) return "a register changed nothing";
    const given = switch (t.out.answer orelse return "a register got no answer") {
        .registered => |id| id,
        .reply => return "a register from your Mac got a reply instead of a session",
    };
    if (ids.raw(given) != t.before.next.session) return "a register did not give the next session";
    const before = t.before.sessions.constSlice();
    const after = t.after.sessions.constSlice();
    var evicted: ?usize = null;
    if (before.len == limits.sessions) {
        var oldest: usize = 0;
        for (before, 0..) |*row, i| {
            if (row.last_input < before[oldest].last_input) oldest = i;
        }
        evicted = oldest;
    }
    var kept: usize = 0;
    for (before, 0..) |*row, i| {
        if (evicted) |gone| {
            if (gone == i) continue;
        }
        if (kept >= after.len or !same.eql(@TypeOf(row.*), row, &after[kept])) return "a register changed or evicted a session other than the one used longest ago";
        kept += 1;
    }
    if (after.len != kept + 1) return "a register did not add exactly one session";
    const added = &after[kept];
    if (added.id != given or added.last != null or added.last_input != t.after.last_input) return "a new session does not start empty";
    // The events: the eviction, when there is one, then the session.
    var it = eventsOf(t);
    if (evicted) |gone| {
        const first = it.next() orelse return "an eviction put out no `session_evicted`";
        switch (first.event) {
            .session_evicted => |e| if (e.session != before[gone].id) return "`session_evicted` names another session than the one evicted",
            .session_registered, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => return "an eviction put out no `session_evicted`",
            .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => return "an eviction put out no `session_evicted`",
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => return "an eviction put out no `session_evicted`",
            .operation_started, .operation_finished => return "an eviction put out no `session_evicted`",
        }
    }
    const last = it.next() orelse return "a register put out no `session_registered`";
    switch (last.event) {
        .session_registered => |e| if (e.session != given) return "`session_registered` names another session than the one given",
        .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => return "a register put out no `session_registered`",
        .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => return "a register put out no `session_registered`",
        .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => return "a register put out no `session_registered`",
        .operation_started, .operation_finished => return "a register put out no `session_registered`",
    }
    if (it.next() != null) return "a register put out more than its session's events";
    return null;
}

fn refusedCallChangesOnlyItsSession(t: *const Transition) ?[]const u8 {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    const code = refusalOf(reply) orelse return null;
    if (t.out.effects.len != 0) return "a refused call put out an effect";
    if (!sameBut(t, &.{ "sessions", "last_input", "last_event" })) return "a refused call changed more than its session";
    for (t.before.sessions.constSlice(), 0..) |*row, i| {
        if (i >= t.after.sessions.len) return "a refused call removed a session";
        const now = &t.after.sessions.items[i];
        if (row.id != now.id) return "a refused call changed the table of sessions";
        if (row.id == r.session) continue;
        if (!same.eql(@TypeOf(row.*), row, now)) return "a refused call changed another session than its own";
    }
    if (t.after.sessions.len != t.before.sessions.len) return "a refused call added a session";
    var it = eventsOf(t);
    const record = it.next() orelse return "a refused call put out no `call_refused`";
    switch (record.event) {
        .call_refused => |e| if (e.session != r.session or e.number != r.number or e.code != code) return "`call_refused` names another call or failure than the one refused",
        .session_registered, .session_evicted, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => return "a refused call put out another event than `call_refused`",
        .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => return "a refused call put out another event than `call_refused`",
        .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => return "a refused call put out another event than `call_refused`",
        .operation_started, .operation_finished => return "a refused call put out another event than `call_refused`",
    }
    if (it.next() != null) return "a refused call put out more than `call_refused`";
    return null;
}

/// Whether an operation under way is what it was. Only one thing of it ever changes: that its
/// one-shot port forwarded its response, when the input is the observation that says so.
fn sameOperation(t: *const Transition, was: *const Operation, now: *const Operation) bool {
    if (same.eql(Operation, was, now)) return true;
    const port = switch (t.input.*) {
        .observation => |o| switch (o) {
            .port_finished => |ref| ref.port,
            .link_requested => return false,
        },
        .register, .request, .driver, .clock => return false,
    };
    var expected = was.*;
    switch (expected.work) {
        .open_link_and_callback => |*w| if (w.port.port == port) {
            w.port_finished = true;
        },
        .open_port => |*w| if (w.port.port == port) {
            w.port_finished = true;
        },
        .close_port => |*w| if (w.port == port) {
            w.port_finished = true;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host => {},
        .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link => {},
    }
    return same.eql(Operation, &expected, now);
}

fn operationsStartAndFinishOnce(t: *const Transition) ?[]const u8 {
    const ended = endedOperation(t);
    var started: usize = 0;
    var finished: usize = 0;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .operation_started => |e| {
                started += 1;
                if (rowOf(&t.before.operations, e.op) != null) return "an operation under way started again";
                if (ids.raw(e.op) < t.before.next.operation) return "an operation started under a number already given";
                const op = rowOf(&t.after.operations, e.op) orelse return "an operation that started is not under way";
                const computer = op.computer();
                if (e.kind != op.kind() or !same.eql(?ids.ComputerId, &e.computer, &computer) or e.holds_computer != (op.holds() != null)) {
                    return "`operation_started` tells another operation than the one under way";
                }
                const row = op.effectRow();
                var issued = false;
                for (t.out.effects.constSlice()) |*effect| {
                    if (same.eql(core.EffectRow, effect, &row)) issued = true;
                }
                if (!issued) return "an operation started without its effect";
            },
            .operation_finished => |e| {
                finished += 1;
                const op = ended orelse return "an operation finished that no driver's result names";
                if (op.id != e.op) return "another operation finished than the one its driver answered";
                if (rowOf(&t.after.operations, e.op) != null) return "an operation that finished is still under way";
                const result = resultOf(t) orelse return "an operation finished that no driver's result names";
                const expected: api.OperationOutcome = switch (result.outcome) {
                    .ok => .done,
                    .failed => |failure| .{ .failed = failure.code() },
                };
                if (!same.eql(api.OperationOutcome, &e.outcome, &expected)) return "an operation did not end as its driver said";
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host => {},
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved => {},
            .port_opening, .port_state, .port_closed => {},
        }
    }
    if (t.out.effects.len != started) return "an effect was put out for no operation that started";
    if (finished > 1) return "an operation finished twice";
    if (ended) |_| {
        if (finished != 1) return "the result of an operation's driver did not end it";
    } else if (resultOf(t) != null and t.out.changed) {
        return "a driver's result for no operation under way changed the state";
    }
    // Both tables are in the order their operations started: what is only in the first finished,
    // what is only in the second started.
    const before = t.before.operations.constSlice();
    const after = t.after.operations.constSlice();
    var i: usize = 0;
    var j: usize = 0;
    var gone: usize = 0;
    var new: usize = 0;
    while (i < before.len or j < after.len) {
        if (j == after.len or (i < before.len and ids.raw(before[i].id) < ids.raw(after[j].id))) {
            const op = ended orelse return "an operation is no longer under way and did not finish";
            if (op.id != before[i].id) return "an operation is no longer under way and did not finish";
            gone += 1;
            i += 1;
        } else if (i == before.len or ids.raw(after[j].id) < ids.raw(before[i].id)) {
            new += 1;
            j += 1;
        } else {
            if (!sameOperation(t, &before[i], &after[j])) return "an operation under way changed";
            i += 1;
            j += 1;
        }
    }
    if (gone != finished) return "an operation is no longer under way and did not finish";
    if (new != started) return "an operation is under way and never started";
    return null;
}

const Controlled = struct { control: moves.Control, computer: ids.ComputerId };

/// The control a call is, when it is one.
fn controlOf(call: *const input.Call) ?Controlled {
    return switch (call.*) {
        .computers_start => |a| .{ .control = .start, .computer = a.computer },
        .computers_stop => |a| .{ .control = .stop, .computer = a.computer },
        .computers_pause => |a| .{ .control = .pause, .computer = a.computer },
        .computers_resume => |a| .{ .control = .@"resume", .computer = a.computer },
        .computers_drop => |a| .{ .control = .drop, .computer = a.computer },
        .computers_setup, .network_set_mode, .network_allow_host, .network_revoke_host => null,
        .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete => null,
        .checkpoints_create, .checkpoints_restore, .checkpoints_fork => null,
        .links_approve, .links_deny, .ports_open, .ports_close => null,
    };
}

/// Whether any event of the input is the removal of `computer`.
pub fn dropped(t: *const Transition, computer: ids.ComputerId) bool {
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .computer_dropped => |e| if (e.computer == computer) return true,
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_checkpoint => {},
            .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started, .operation_finished => {},
        }
    }
    return false;
}

fn computersMoveByTheTable(t: *const Transition) ?[]const u8 {
    if (carriedOut(t)) |r| {
        if (controlOf(&r.call)) |c| {
            const reply = replyOf(t) orelse return null;
            const was = rowOf(&t.before.computers, c.computer) orelse {
                if (!refusedWith(reply, &.{.unknown_computer})) return "a control of a computer the state does not hold was not refused";
                return null;
            };
            if (moves.beingMadeOrDropped(was.state)) {
                if (!refusedWith(reply, &.{.operation_under_way})) return "a control of a computer being made or dropped was not refused";
                return null;
            }
            if (moves.refusedInEveryState(c.control, was.role)) |code| {
                if (!refusedWith(reply, &.{code})) return "a control the table refuses in every state was not refused with its failure";
                return null;
            }
            switch (moves.step(c.control, was.role, was.state)) {
                .refused => |code| if (!refusedWith(reply, &.{ code, .operation_under_way })) return "a control the table refuses was not refused with its failure",
                .moves => |m| switch (reply.*) {
                    .refused => |code| switch (code) {
                        .operation_under_way => {},
                        .table_full => if (t.before.operations.len < limits.operations) return "a control was refused for room while there was room",
                        .engine_unreachable, .version_unsupported, .unauthenticated, .invalid_input, .session_evicted, .number_too_low => return "a control the table lets through was refused with a failure that is not its own",
                        .content_differs, .source_full, .record_behind, .outcome_unknown, .not_allowed, .already_set_up => return "a control the table lets through was refused with a failure that is not its own",
                        .disk_too_small, .unknown_computer, .invalid_state, .cannot_drop_main, .computer_running, .invalid_host => return "a control the table lets through was refused with a failure that is not its own",
                        .duplicate_secret_name, .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy => return "a control the table lets through was refused with a failure that is not its own",
                        .expired, .unknown_port, .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged => return "a control the table lets through was refused with a failure that is not its own",
                        .log_damaged, .driver_failed => return "a control the table lets through was refused with a failure that is not its own",
                    },
                    .accepted => {
                        if (was.op != null) return "a control started on a computer an operation holds";
                        const now = rowOf(&t.after.computers, c.computer) orelse return "a control removed its computer before its driver answered";
                        if (now.state != m.during) return "a control did not put its computer in the state the table says";
                        const holder = now.op orelse return "a control does not hold its computer";
                        const op = rowOf(&t.after.operations, holder) orelse return "a control does not hold its computer";
                        switch (op.work) {
                            .control => |w| if (w.control != c.control or w.computer != c.computer or w.before != was.state) return "a control does not keep the state its computer was in",
                            .setup, .fork, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => return "a control started another operation than itself",
                            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_link_and_callback => return "a control started another operation than itself",
                            .open_port, .close_port => return "a control started another operation than itself",
                        }
                    },
                },
            }
        }
    }
    // The end of an operation that holds a computer: where the table says, for what its driver
    // answered.
    const op = endedOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    const outcome = outcomeOf(result);
    const held = op.holds() orelse return null;
    const was = rowOf(&t.before.computers, held) orelse return "an operation held a computer the state did not hold";
    const end: moves.End = switch (op.work) {
        .setup, .fork => switch (outcome) {
            .done => .{ .state = .stopped },
            .failed => .removed,
        },
        .control => |w| moves.end(w.control, was.role, w.before, outcome),
        // Restored or not, the computer is in the state it was in.
        .restore => |w| .{ .state = w.before },
        .create_checkpoint => .{ .state = was.state },
        .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => return null,
        .open_link, .open_link_and_callback, .open_port, .close_port => return null,
    };
    switch (end) {
        .removed => {
            if (rowOf(&t.after.computers, held) != null) return "a computer the table removes is still there";
            if (!dropped(t, held)) return "a computer was removed and no `computer_dropped` says so";
        },
        .state => |state| {
            const now = rowOf(&t.after.computers, held) orelse return "a computer the table keeps was removed";
            if (now.state != state) return "a computer did not end in the state the table says";
            if (now.op != null) return "a computer is still held by an operation that ended";
        },
    }
    return null;
}

fn mainOf(computers: []const api.ComputerRow) ?*const api.ComputerRow {
    for (computers) |*c| {
        switch (c.role) {
            .main => return c,
            .fork => {},
        }
    }
    return null;
}

fn mainIsOneAndNeverDropped(t: *const Transition) ?[]const u8 {
    var mains: usize = 0;
    for (t.after.computers.constSlice()) |*c| {
        switch (c.role) {
            .main => mains += 1,
            .fork => {},
        }
    }
    if (mains > 1) return "there are two mains";
    if (mainOf(t.before.computers.constSlice())) |was| {
        if (rowOf(&t.after.computers, was.id)) |now| {
            switch (now.role) {
                .main => {},
                .fork => return "main became a fork",
            }
        } else {
            // Only a setup that failed takes main away: it was never set up.
            const failed_setup = blk: {
                const op = endedOperation(t) orelse break :blk false;
                const result = resultOf(t) orelse break :blk false;
                switch (op.work) {
                    .setup => |w| if (w.computer != was.id) break :blk false,
                    .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => break :blk false,
                    .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_link_and_callback => break :blk false,
                    .open_port, .close_port => break :blk false,
                }
                break :blk switch (result.outcome) {
                    .ok => false,
                    .failed => true,
                };
            };
            if (!failed_setup) return "main was removed";
        }
    }
    // A drop of main is refused, whatever main is doing.
    if (carriedOut(t)) |r| {
        if (controlOf(&r.call)) |c| {
            switch (c.control) {
                .drop => if (rowOf(&t.before.computers, c.computer)) |was| {
                    switch (was.role) {
                        .main => {
                            const reply = replyOf(t) orelse return null;
                            const expected: api.ErrorCode = if (moves.beingMadeOrDropped(was.state)) .operation_under_way else .cannot_drop_main;
                            if (!refusedWith(reply, &.{expected})) return "a drop of main was not refused with its failure";
                        },
                        .fork => {},
                    }
                },
                .start, .stop, .pause, .@"resume" => {},
            }
        }
    }
    return null;
}

/// Whether `checkpoint` is one the core has to refuse: never handed out, being made, or one
/// whose creation it remembers failed.
fn checkpointRefused(before: *const Before, checkpoint: ids.CheckpointId) bool {
    if (ids.raw(checkpoint) == 0 or ids.raw(checkpoint) >= before.next.checkpoint) return true;
    for (before.failed_checkpoints.constSlice()) |failed| {
        if (failed == checkpoint) return true;
    }
    for (before.operations.constSlice()) |*op| {
        switch (op.work) {
            .create_checkpoint => |*w| if (w.checkpoint == checkpoint) return true,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .delete_secret, .open_link, .open_link_and_callback, .open_port, .close_port => {},
        }
    }
    return false;
}

fn checkpointsKeepTheirLineage(t: *const Transition) ?[]const u8 {
    const ended = endedOperation(t);
    var reached: ?api.ComputerCheckpoint = null;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .computer_checkpoint => |e| {
                if (reached != null) return "one input took a computer to two checkpoints";
                reached = e;
                const was = rowOf(&t.before.computers, e.computer) orelse return "a computer the state did not hold reached a checkpoint";
                const now = rowOf(&t.after.computers, e.computer) orelse return "a computer reached a checkpoint and is gone";
                // A fork that has no checkpoint of its own yet is at the one it was made from.
                const parent = was.last_checkpoint orelse was.parent_checkpoint;
                if (!same.eql(?ids.CheckpointId, &e.parent, &parent)) return "`computer_checkpoint` names another parent than the checkpoint the computer was at";
                const at = now.last_checkpoint orelse return "a computer that reached a checkpoint is at none";
                if (at != e.checkpoint) return "a computer is not at the checkpoint it reached";
                const op = ended orelse return "a computer reached a checkpoint no driver made or restored";
                const result = resultOf(t) orelse return "a computer reached a checkpoint no driver made or restored";
                switch (result.outcome) {
                    .ok => {},
                    .failed => return "a computer reached a checkpoint its driver failed to make or restore",
                }
                switch (op.work) {
                    .create_checkpoint => |*w| if (w.computer != e.computer or w.checkpoint != e.checkpoint) return "a computer reached another checkpoint than the one made",
                    .restore => |w| if (w.computer != e.computer or w.checkpoint != e.checkpoint) return "a computer reached another checkpoint than the one restored",
                    .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .attach_secret => return "a computer reached a checkpoint no driver made or restored",
                    .detach_secret, .delete_secret, .open_link, .open_link_and_callback, .open_port, .close_port => return "a computer reached a checkpoint no driver made or restored",
                }
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started, .operation_finished => {},
        }
    }
    for (t.after.computers.constSlice()) |*now| {
        if (rowOf(&t.before.computers, now.id)) |was| {
            if (same.eql(?ids.CheckpointId, &was.last_checkpoint, &now.last_checkpoint)) continue;
            const e = reached orelse return "a computer is at another checkpoint and no `computer_checkpoint` says so";
            if (e.computer != now.id) return "a computer is at another checkpoint and no `computer_checkpoint` says so";
        } else {
            // A new computer: main starts from nothing, a fork from the checkpoint it was made of.
            if (now.last_checkpoint != null) return "a new computer has a checkpoint of its own";
            const r = carriedOut(t) orelse return "a computer was added by no call";
            switch (r.call) {
                .computers_setup => if (now.parent_checkpoint != null) return "main has a parent checkpoint",
                .checkpoints_fork => |*a| {
                    const parent = now.parent_checkpoint orelse return "a fork has no parent checkpoint";
                    if (parent != a.checkpoint) return "a fork's parent is another checkpoint than the one it was made from";
                    if (checkpointRefused(t.before, a.checkpoint)) return "a fork was made from a checkpoint that failed, is being made or was never made";
                    const source = rowOf(&t.before.computers, a.computer) orelse return "a fork was made from a computer the state does not hold";
                    if (now.network_mode != source.network_mode) return "a fork did not take its source's network mode";
                    if (now.hosts.len != 0) return "a fork starts with allowed hosts";
                },
                .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return "a computer was added by a call that makes none",
                .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach => return "a computer was added by a call that makes none",
                .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore, .links_approve => return "a computer was added by a call that makes none",
                .links_deny, .ports_open, .ports_close => return "a computer was added by a call that makes none",
            }
        }
    }
    // The checkpoints the core remembers failed: only a creation that failed adds one.
    const failed_now = t.after.failed_checkpoints.constSlice();
    const failed_creation: ?ids.CheckpointId = blk: {
        const op = ended orelse break :blk null;
        const result = resultOf(t) orelse break :blk null;
        switch (result.outcome) {
            .ok => break :blk null,
            .failed => {},
        }
        break :blk switch (op.work) {
            .create_checkpoint => |*w| w.checkpoint,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => null,
            .detach_secret, .delete_secret, .open_link, .open_link_and_callback, .open_port, .close_port => null,
        };
    };
    if (failed_creation) |checkpoint| {
        if (failed_now.len == 0 or failed_now[failed_now.len - 1] != checkpoint) return "a checkpoint that failed is not remembered as failed";
    } else if (!same.eql(@TypeOf(t.before.failed_checkpoints), &t.before.failed_checkpoints, &t.after.failed_checkpoints)) {
        return "the checkpoints remembered as failed changed with no creation failing";
    }
    // A restore of a checkpoint the core has to refuse is refused.
    if (carriedOut(t)) |r| {
        const reply = replyOf(t) orelse return null;
        switch (r.call) {
            .checkpoints_restore => |a| if (checkpointRefused(t.before, a.checkpoint)) {
                if (!refusedWith(reply, &.{ .unknown_checkpoint, .unknown_computer, .operation_under_way })) return "a restore of a checkpoint that failed, is being made or was never made was not refused";
            },
            .checkpoints_fork => |*a| if (checkpointRefused(t.before, a.checkpoint)) {
                if (!refusedWith(reply, &.{ .unknown_checkpoint, .unknown_computer, .operation_under_way })) return "a fork of a checkpoint that failed, is being made or was never made was not refused";
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => {},
            .secrets_delete, .checkpoints_create, .links_approve, .links_deny, .ports_open, .ports_close => {},
        }
    }
    return null;
}

/// The computer an operation works on or reads, as far as a removed computer is concerned.
fn worksOn(op: *const Operation, computer: ids.ComputerId) bool {
    if (op.computer()) |id| {
        if (id == computer) return true;
    }
    return switch (op.work) {
        .fork => |*w| w.source == computer,
        .setup, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => false,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_link_and_callback => false,
        .open_port, .close_port => false,
    };
}

fn portsAreUniqueAndNoneLeaks(t: *const Transition) ?[]const u8 {
    const ports = t.after.ports.constSlice();
    for (ports, 0..) |*p, i| {
        for (ports[0..i]) |*earlier| {
            if (earlier.host_port == p.host_port) return "two ports hold one port of your Mac";
        }
        if (rowOf(&t.after.computers, p.computer) == null) return "a port belongs to a computer the state does not hold";
        if (rowOf(&t.before.ports, p.id) != null) continue;
        // A new port: its callback's own number, or the lowest one no port held.
        const callback = switch (t.input.*) {
            .request => |*r| switch (r.call) {
                .links_approve => true,
                .ports_open => false,
                .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return "a port was opened by a call that opens none",
                .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return "a port was opened by a call that opens none",
                .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_deny, .ports_close => return "a port was opened by a call that opens none",
            },
            .register, .driver, .observation, .clock => return "a port was opened by an input that is no call",
        };
        if (callback) {
            if (p.host_port != p.guest_port) return "a callback's port is not its own number on your Mac";
        } else {
            var lowest: u16 = limits.host_port_first;
            var tries: usize = 0;
            while (tries <= limits.ports) : (tries += 1) {
                var taken = false;
                for (t.before.ports.constSlice()) |*held| {
                    if (held.host_port == lowest) taken = true;
                }
                if (!taken) break;
                lowest +|= 1;
            }
            if (p.host_port != lowest) return "a new port did not take the lowest free port of your Mac";
        }
    }
    // Nothing of a removed computer stays.
    for (t.before.computers.constSlice()) |*was| {
        if (rowOf(&t.after.computers, was.id) != null) continue;
        for (ports) |*p| {
            if (p.computer == was.id) return "a port of a removed computer stays";
        }
        for (t.after.links.constSlice()) |*link| {
            if (link.computer == was.id) return "a link of a removed computer stays";
        }
        for (t.after.attachments.constSlice()) |*a| {
            if (a.computer == was.id) return "an attachment of a removed computer stays";
        }
        for (t.after.operations.constSlice()) |*op| {
            if (worksOn(op, was.id)) return "an operation on a removed computer stays under way";
        }
        if (!dropped(t, was.id)) return "a computer was removed and no `computer_dropped` says so";
    }
    return null;
}

/// Whether an operation under way works on `secret`: attaches it, detaches it or deletes it.
fn worksOnSecret(op: *const Operation, secret: ids.SecretId) bool {
    return switch (op.work) {
        .attach_secret => |*w| w.secret == secret,
        .detach_secret => |w| w.secret == secret,
        .delete_secret => |w| w.secret == secret,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .create_checkpoint => false,
        .open_link, .open_link_and_callback, .open_port, .close_port => false,
    };
}

fn secretsAndAttachmentsHoldTogether(t: *const Transition) ?[]const u8 {
    const attachments = t.after.attachments.constSlice();
    for (attachments, 0..) |*a, i| {
        if (rowOf(&t.after.secrets, a.secret) == null) return "an attachment names a secret the state does not hold";
        if (rowOf(&t.after.computers, a.computer) == null) return "an attachment names a computer the state does not hold";
        for (attachments[0..i]) |*earlier| {
            if (earlier.computer != a.computer) continue;
            if (earlier.secret == a.secret) return "a secret is attached twice to one computer";
            if (earlier.env_var.eql(&a.env_var)) return "two secrets are attached to one computer under one variable";
        }
    }
    for (t.before.secrets.constSlice()) |*was| {
        if (rowOf(&t.after.secrets, was.id) != null) continue;
        // A deleted secret: only its driver's answer deletes it, and nothing of it stays.
        const op = endedOperation(t) orelse return "a secret was removed and no driver deleted it";
        switch (op.work) {
            .delete_secret => |w| if (w.secret != was.id) return "another secret was removed than the one deleted",
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => return "a secret was removed and no driver deleted it",
            .detach_secret, .create_checkpoint, .open_link, .open_link_and_callback, .open_port, .close_port => return "a secret was removed and no driver deleted it",
        }
        for (t.after.operations.constSlice()) |*other| {
            if (worksOnSecret(other, was.id)) return "an operation on a deleted secret stays under way";
        }
    }
    if (carriedOut(t)) |r| {
        const reply = replyOf(t) orelse return null;
        switch (r.call) {
            // A secret is not deleted, attached or detached while an operation works on it.
            .secrets_delete => |a| for (t.before.operations.constSlice()) |*op| {
                if (!worksOnSecret(op, a.secret)) continue;
                if (!refusedWith(reply, &.{.operation_under_way})) return "a secret was deleted while an operation works on it";
            },
            .secrets_attach => |*a| switch (reply.*) {
                .refused => {},
                .accepted => for (t.before.attachments.constSlice()) |*row| {
                    if (row.computer != a.computer) continue;
                    if (row.secret == a.secret or row.env_var.eql(&a.env_var)) return "an attachment was accepted over one the computer already has";
                },
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_detach => {},
            .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => {},
            .ports_open, .ports_close => {},
        }
    }
    return null;
}

fn due(awake_ns: u64, link: *const api.LinkRow) bool {
    return awake_ns -| link.requested_awake_ns >= limits.link_ttl_ns;
}

fn linksResolveOnce(t: *const Transition) ?[]const u8 {
    var expired: usize = 0;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .link_resolved => |e| {
                const was = rowOf(&t.before.links, e.link) orelse return "a link that was not pending was resolved";
                if (rowOf(&t.after.links, e.link) != null) return "a resolved link is still pending";
                switch (e.outcome) {
                    .approved => {
                        const r = carriedOut(t) orelse return "a link was approved by no call";
                        switch (r.call) {
                            .links_approve => |a| if (a.link != e.link) return "another link was approved than the one the call names",
                            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return "a link was approved by another call than `links.approve`",
                            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return "a link was approved by another call than `links.approve`",
                            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_deny => return "a link was approved by another call than `links.approve`",
                            .ports_open, .ports_close => return "a link was approved by another call than `links.approve`",
                        }
                        if (due(t.before.awake_ns, was)) return "a link was approved after its time had passed";
                    },
                    .denied => {
                        const r = carriedOut(t) orelse return "a link was denied by no call";
                        switch (r.call) {
                            .links_deny => |a| if (a.link != e.link) return "another link was denied than the one the call names",
                            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return "a link was denied by another call than `links.deny`",
                            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return "a link was denied by another call than `links.deny`",
                            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve => return "a link was denied by another call than `links.deny`",
                            .ports_open, .ports_close => return "a link was denied by another call than `links.deny`",
                        }
                    },
                    .expired => {
                        expired += 1;
                        switch (t.input.*) {
                            // Its time has passed.
                            .clock => if (!due(t.after.awake_ns, was)) return "the clock expired a link whose time had not passed",
                            // The oldest pending link makes room for a new one.
                            .observation => |o| switch (o) {
                                .link_requested => if (t.before.links.len != limits.links or t.before.links.items[0].id != e.link) return "a new link pushed out another link than the oldest of a full table",
                                .port_finished => return "a link expired on an observation that asks for none",
                            },
                            .register, .request, .driver => return "a link expired on an input that is neither the clock nor a new link",
                        }
                    },
                }
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host => {},
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .port_opening, .port_state => {},
            .port_closed, .operation_started, .operation_finished => {},
        }
    }
    for (t.after.links.constSlice()) |*link| {
        if (rowOf(&t.before.links, link.id) != null) continue;
        if (ids.raw(link.id) < t.before.next.link) return "a link is pending under a number already given";
    }
    switch (t.input.*) {
        .clock => |c| {
            if (expired > limits.link_expiries_per_tick) return "one tick expired more links than its bound";
            // A reading older than the state's clock is not a tick: it changes nothing.
            if (c.awake_ns >= t.before.awake_ns and expired < limits.link_expiries_per_tick) {
                for (t.after.links.constSlice()) |*link| {
                    if (due(t.after.awake_ns, link)) return "a tick left pending a link whose time had passed, with room to expire it";
                }
            }
        },
        .request => |*r| if (t.out.changed) {
            const reply = replyOf(t) orelse return null;
            const named: ?ids.LinkId = switch (r.call) {
                .links_approve => |a| a.link,
                .links_deny => |a| a.link,
                .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => null,
                .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => null,
                .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .ports_open, .ports_close => null,
            };
            if (named) |link| {
                // A link that was resolved, by anything, is never resolved again.
                if (rowOf(&t.before.links, link) == null and !refusedWith(reply, &.{.unknown_link})) return "an answer to a link that is not pending was not refused";
            }
        },
        .register, .driver, .observation => {},
    }
    return null;
}

fn rowsKeepTheirIdentity(t: *const Transition) ?[]const u8 {
    for (t.after.computers.constSlice()) |*now| {
        const was = rowOf(&t.before.computers, now.id) orelse continue;
        if (!was.name.eql(&now.name) or was.role != now.role) return "a computer changed its name or its role";
        if (!same.eql(?ids.CheckpointId, &was.parent_checkpoint, &now.parent_checkpoint)) return "a computer changed the checkpoint it was made from";
    }
    for (t.after.secrets.constSlice()) |*now| {
        const was = rowOf(&t.before.secrets, now.id) orelse continue;
        if (!same.eql(api.SecretRow, was, now)) return "a secret changed its name or its hosts";
    }
    for (t.after.links.constSlice()) |*now| {
        const was = rowOf(&t.before.links, now.id) orelse continue;
        if (!same.eql(api.LinkRow, was, now)) return "a pending link changed";
    }
    for (t.after.ports.constSlice()) |*now| {
        const was = rowOf(&t.before.ports, now.id) orelse continue;
        if (was.computer != now.computer or was.guest_port != now.guest_port or was.host_port != now.host_port or was.kind != now.kind) {
            return "a port changed its computer, its numbers or its kind";
        }
    }
    for (t.after.attachments.constSlice()) |*now| {
        for (t.before.attachments.constSlice()) |*was| {
            if (was.secret != now.secret or was.computer != now.computer) continue;
            if (!was.env_var.eql(&now.env_var)) return "an attachment changed its variable";
        }
    }
    return null;
}

fn failuresAreTheOnesClassed(t: *const Transition) ?[]const u8 {
    if (replyOf(t)) |reply| {
        if (refusalOf(reply)) |code| {
            if (!reach.get(code).reply) return "the core refused a call with a failure it is not classed as giving";
        }
    }
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .call_refused => |e| if (!reach.get(e.code).reply) return "`call_refused` carries a failure the core is not classed as giving",
            .operation_finished => |e| switch (e.outcome) {
                .done => {},
                .failed => |code| if (!reach.get(code).operation) return "an operation ended with a failure no driver reports",
            },
            .session_registered, .session_evicted, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => {},
            .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// Where a control stands in `moves.table`
// ---------------------------------------------------------------------------------------------

/// How a cell of the table was met: the control was refused by it, or it moved the computer and
/// the driver then answered.
pub const Met = enum { refused, done, failed };

pub const Cell = struct {
    control: moves.Control,
    role: api.Role,
    state: api.ComputerState,
    met: Met,
};

/// Whether a history can meet `cell`. The core reads the table only for a computer that is not
/// being made or dropped; one in a state it does not stay in is held by an operation, and is
/// refused before the table is read unless the table refuses the control in every state.
pub fn cellCanBeMet(cell: Cell) bool {
    if (moves.beingMadeOrDropped(cell.state)) return false;
    if (moves.refusedInEveryState(cell.control, cell.role) == null and !moves.settled(cell.state)) return false;
    return switch (moves.step(cell.control, cell.role, cell.state)) {
        .refused => switch (cell.met) {
            .refused => true,
            .done, .failed => false,
        },
        .moves => switch (cell.met) {
            .refused => false,
            .done, .failed => true,
        },
    };
}

/// The cell of the table the transition met, when it met one.
pub fn cellMet(t: *const Transition) ?Cell {
    if (carriedOut(t)) |r| {
        const c = controlOf(&r.call) orelse return null;
        const was = rowOf(&t.before.computers, c.computer) orelse return null;
        if (moves.beingMadeOrDropped(was.state)) return null;
        const reply = replyOf(t) orelse return null;
        const code = refusalOf(reply) orelse return null;
        return switch (moves.step(c.control, was.role, was.state)) {
            .refused => |refusal| if (refusal == code) .{ .control = c.control, .role = was.role, .state = was.state, .met = .refused } else null,
            .moves => null,
        };
    }
    const op = endedOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    switch (op.work) {
        .control => |w| {
            const was = rowOf(&t.before.computers, w.computer) orelse return null;
            return .{ .control = w.control, .role = was.role, .state = w.before, .met = switch (outcomeOf(result)) {
                .done => .done,
                .failed => .failed,
            } };
        },
        .setup, .fork, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => return null,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_link_and_callback => return null,
        .open_port, .close_port => return null,
    }
}

// ---------------------------------------------------------------------------------------------
// Laws the loop around the core checks with these
// ---------------------------------------------------------------------------------------------

/// Whether `view` is what a client is sent of `state`: its tables, and of each operation its
/// kind and its computer.
pub fn shows(view: *const Projection, state: *const State) bool {
    if (view.history != state.history or ids.raw(view.seq) != state.ring.last) return false;
    inline for (.{ "computers", "secrets", "attachments", "links", "ports" }) |table| {
        if (!same.eql(@FieldType(Projection, table), &@field(view, table), &@field(state, table))) return false;
    }
    if (view.operations.len != state.operations.len) return false;
    for (view.operations.constSlice(), state.operations.constSlice()) |*row, *op| {
        const told: api.OperationRow = .{ .id = op.id, .computer = op.computer(), .kind = op.kind() };
        if (!same.eql(api.OperationRow, row, &told)) return false;
    }
    return true;
}

/// `client_follows_every_event`: hands `follower`, which shows the state before the input, the
/// input's events one at a time, as a transport may cut them. It shows the state before until the
/// last one, and the state after from then on.
pub fn follow(follower: *Follower, t: *const Transition) ?[]const u8 {
    var it = eventsOf(t);
    while (it.next()) |record| {
        follower.receive(t.after.history, record) catch |err| return @errorName(err);
        const seq = ids.raw(follower.view().seq);
        if (record.ends_input) {
            if (seq != ids.raw(record.seq)) return "a client that got the last event of an input does not show it";
        } else if (seq != t.before.last_event) {
            return "a client shows an input of which it got only a part";
        }
    }
    if (!shows(follower.view(), t.after)) return "a client that applied every event shows another state than the engine's";
    return null;
}

/// `saved_state_round_trips`, of a whole saved state: `bytes`, the state `state` saved as number
/// `save`, read back into `back` as the same state, which is written again into `again` as the
/// same bytes.
pub fn readsBack(bytes: []const u8, save: u64, state: *const State, back: *State, again: []u8) ?[]const u8 {
    const saved = core.codec.decodeState(bytes, back) catch |err| return @errorName(err);
    if (saved.save != save) return "a saved state reads back under another number";
    if (!same.eqlStateSince(state, back, 0)) return "a saved state reads back as another state";
    const rewritten = core.codec.encodeState(back, save, again) catch |err| return @errorName(err);
    if (!std.mem.eql(u8, bytes, rewritten)) return "a state read back is written again as other bytes";
    return null;
}

/// `saved_state_round_trips`, of what one input changed: every table of `state`, and every event
/// after `since`, is encoded into `buf` and reads back the same. A saved state is these same
/// encodings one after the other, so this holds every state to the law at the cost of its rows.
pub fn tablesReadBack(state: *const State, back: *State, buf: []u8, since: u64) ?[]const u8 {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == core.events.Ring) {
            var seq = @max(since +| 1, state.ring.oldest());
            while (seq <= state.ring.last) : (seq += 1) {
                const record = state.ring.get(seq) orelse return "an event is not in the ring under its number";
                const bytes = api.encodeToBuffer(api.EventRecord, record, buf) catch |err| return @errorName(err);
                var read: api.EventRecord = undefined;
                api.decodeAll(api.EventRecord, bytes, &read) catch |err| return @errorName(err);
                if (!same.eql(api.EventRecord, record, &read)) return "an event reads back as another event";
            }
        } else {
            const bytes = api.encodeToBuffer(F, &@field(state, name), buf) catch |err| return @errorName(err);
            api.decodeAll(F, bytes, &@field(back, name)) catch |err| return @errorName(err);
            if (!same.eql(F, &@field(state, name), &@field(back, name))) return "a part of the state reads back as another";
        }
    }
    return null;
}

/// `operations_end_once_drivers_answer`, once every driver has answered.
pub fn operationsEnded(state: *const State) ?[]const u8 {
    if (state.operations.len != 0) return "an operation is still under way after every driver answered";
    for (state.computers.constSlice()) |*c| {
        if (c.op != null or !moves.settled(c.state)) return "a computer is still between two states after every driver answered";
    }
    for (state.ports.constSlice()) |*p| {
        switch (p.state) {
            .open => {},
            .opening, .closing => return "a port is still opening or closing after every driver answered",
        }
    }
    return null;
}

/// `links_resolve_once_their_time_passed`, once the clock ticked as often as the core asked.
pub fn linksResolved(state: *const State) ?[]const u8 {
    if (state.links.len != 0) return "a link is still pending after its time passed";
    return null;
}

/// `clients_catch_up`, once a client read as often as its bound.
pub fn caughtUp(view: *const Projection, state: *const State) ?[]const u8 {
    if (!shows(view, state)) return "a client that kept reading does not hold the engine's last event";
    return null;
}

// ---------------------------------------------------------------------------------------------
// Planted faults
// ---------------------------------------------------------------------------------------------

/// A fault planted on purpose, to show its law catches it (`check-must-catch-a-fault`). None
/// exists in the engine. The first group is planted in a transition (`plant`); the others are
/// planted where the simulator's world checks their law, and its tests plant them there.
pub const Planted = enum {
    counter_went_back,
    event_skipped,
    silent_change,
    request_left_unanswered,
    repeat_changed_the_state,
    another_session_evicted,
    refused_call_changed_a_computer,
    operation_vanished,
    control_left_its_computer_in_place,
    main_removed,
    checkpoint_names_another_parent,
    port_of_a_dropped_computer_stays,
    attachment_of_a_deleted_secret_stays,
    link_resolved_and_still_pending,
    port_changed_its_number,
    failure_of_another_layer,
    // Planted in the loop around the core.
    event_not_delivered,
    client_shown_half_an_input,
    saved_byte_changed,
    replay_dropped_a_slot,
    malformed_input_let_through,
    view_differs_from_the_state,
    driver_never_answers,
    clock_stands_still,
    client_stops_reading,
    // Planted in the core itself (`core.Planted`).
    core_repeat_runs_again,
    core_content_differs_ignored,
    core_ring_skips_seq_check,
    core_history_not_checked,
    core_replay_drops_last_slot,
};

/// The law each planted fault is caught by.
pub fn caughtBy(fault: Planted) Law {
    return switch (fault) {
        .counter_went_back => .state_holds_its_invariants,
        .event_skipped => .events_are_numbered_in_order,
        .silent_change => .unchanged_input_leaves_no_trace,
        .request_left_unanswered => .every_input_gets_its_answer,
        .repeat_changed_the_state, .core_repeat_runs_again, .core_content_differs_ignored => .repeated_call_does_nothing_twice,
        .another_session_evicted => .sessions_evict_the_one_used_longest_ago,
        .refused_call_changed_a_computer => .refused_call_changes_only_its_session,
        .operation_vanished => .operations_start_and_finish_once,
        .control_left_its_computer_in_place => .computers_move_by_the_table,
        .main_removed => .main_is_one_and_never_dropped,
        .checkpoint_names_another_parent => .checkpoints_keep_their_lineage,
        .port_of_a_dropped_computer_stays => .ports_are_unique_and_none_leaks,
        .attachment_of_a_deleted_secret_stays => .secrets_and_attachments_hold_together,
        .link_resolved_and_still_pending => .links_resolve_once,
        .port_changed_its_number => .rows_keep_their_identity,
        .failure_of_another_layer => .failures_are_the_ones_classed,
        .event_not_delivered => .client_follows_every_event,
        .client_shown_half_an_input, .core_ring_skips_seq_check, .core_history_not_checked => .app_shows_only_real_states,
        .saved_byte_changed => .saved_state_round_trips,
        .replay_dropped_a_slot, .core_replay_drops_last_slot => .restart_rebuilds_the_same_state,
        .malformed_input_let_through => .refused_input_never_reaches_the_core,
        .view_differs_from_the_state => .read_agrees_with_state,
        .driver_never_answers => .operations_end_once_drivers_answer,
        .clock_stands_still => .links_resolve_once_their_time_passed,
        .client_stops_reading => .clients_catch_up,
    };
}

comptime {
    @setEvalBranchQuota(100_000);
    // No law without a fault planted for it.
    for (std.enums.values(Law)) |law| {
        var planted = false;
        for (std.enums.values(Planted)) |fault| {
            if (caughtBy(fault) == law) planted = true;
        }
        if (!planted) @compileError("no fault is planted for the law `" ++ @tagName(law) ++ "`");
    }
}

/// Plants `fault` in the last transition of `b`, which `reachFor` built for it.
pub fn plant(fault: Planted, b: *Bench) void {
    const state = b.state;
    switch (fault) {
        .counter_went_back => state.awake_ns = b.before.awake_ns - 1,
        .event_skipped => b.out.events.?.first += 1,
        .silent_change => state.awake_ns += 1,
        .request_left_unanswered => b.out.answer = null,
        .repeat_changed_the_state => b.out.changed = true,
        // The session used longest ago stays, and the one after it goes.
        .another_session_evicted => state.sessions.items[0] = b.before.sessions.items[0],
        .refused_call_changed_a_computer => state.computers.items[0].network_mode = .open,
        .operation_vanished => state.operations.len = 0,
        .control_left_its_computer_in_place => state.computers.items[0].state = .stopped,
        .main_removed => state.computers.len = 0,
        .checkpoint_names_another_parent => {
            const range = b.out.events.?;
            var seq = range.first;
            while (seq <= range.last) : (seq += 1) {
                const slot = &state.ring.slots[@intCast(seq % core.events.capacity)];
                switch (slot.event) {
                    .computer_checkpoint => |*e| e.parent = null,
                    .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
                    .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
                    .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
                    .operation_started, .operation_finished => {},
                }
            }
        },
        .port_of_a_dropped_computer_stays => state.ports.appendAssumeCapacity(b.before.ports.items[0]),
        .attachment_of_a_deleted_secret_stays => state.attachments.appendAssumeCapacity(b.before.attachments.items[0]),
        .link_resolved_and_still_pending => state.links.appendAssumeCapacity(b.before.links.items[0]),
        .port_changed_its_number => state.ports.items[0].guest_port += 1,
        .failure_of_another_layer => b.out.answer = .{ .reply = .{ .refused = .unauthenticated } },
        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => {},
        .malformed_input_let_through, .view_differs_from_the_state, .driver_never_answers, .clock_stands_still => {},
        .client_stops_reading, .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => {},
        .core_history_not_checked, .core_replay_drops_last_slot => {},
    }
}

/// Where a fault is planted.
pub const Where = enum {
    /// In one transition of the core, by `plant`.
    transition,
    /// In the loop around the core: the simulator's world plants it.
    loop,
    /// In the core itself, when compiling (`core.Planted`).
    core,
};

pub fn plantedIn(fault: Planted) Where {
    return switch (fault) {
        .counter_went_back, .event_skipped, .silent_change, .request_left_unanswered, .repeat_changed_the_state => .transition,
        .another_session_evicted, .refused_call_changed_a_computer, .operation_vanished => .transition,
        .control_left_its_computer_in_place, .main_removed, .checkpoint_names_another_parent => .transition,
        .port_of_a_dropped_computer_stays, .attachment_of_a_deleted_secret_stays, .link_resolved_and_still_pending => .transition,
        .port_changed_its_number, .failure_of_another_layer => .transition,
        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => .loop,
        .malformed_input_let_through, .view_differs_from_the_state, .driver_never_answers, .clock_stands_still => .loop,
        .client_stops_reading => .loop,
        .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => .core,
        .core_history_not_checked, .core_replay_drops_last_slot => .core,
    };
}

/// Whether `fault` is planted in a transition, by `plant`.
pub fn plantedInTransition(fault: Planted) bool {
    return switch (plantedIn(fault)) {
        .transition => true,
        .loop, .core => false,
    };
}

/// Runs a short history on `b` whose last input is the transition `fault` is planted in.
pub fn reachFor(fault: Planted, b: *Bench) Bench.Error!void {
    const name = api.ComputerName.init("main") catch |err| switch (err) {
        error.TooLong => return error.InvalidInput,
    };
    const nowhere = ids.make(ids.ComputerId, 99);
    switch (fault) {
        .counter_went_back => {
            try b.tick(1000);
            try b.tick(2000);
        },
        .event_skipped => try b.apply(&.{ .register = .{ .origin = .host } }),
        .silent_change => try b.apply(&.{ .driver = .{ .effect = ids.make(ids.EffectId, 7), .op = ids.make(ids.OperationId, 7), .outcome = .ok } }),
        .request_left_unanswered, .failure_of_another_layer => _ = try b.call(.{ .computers_start = .{ .computer = nowhere } }),
        .repeat_changed_the_state => {
            const again: input.Call = .{ .computers_start = .{ .computer = nowhere } };
            _ = try b.call(again);
            try b.apply(&b.request(b.number, &again));
        },
        .another_session_evicted => for (0..limits.sessions) |_| try b.apply(&.{ .register = .{ .origin = .host } }),
        .refused_call_changed_a_computer, .operation_vanished => {
            _ = try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } });
            _ = try b.call(.{ .computers_start = .{ .computer = nowhere } });
        },
        .control_left_its_computer_in_place => {
            const main = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = main } });
        },
        .main_removed => {
            _ = try setUp(b, name);
            try b.tick(1000);
        },
        .checkpoint_names_another_parent => {
            const main = try setUp(b, name);
            for (0..2) |_| {
                _ = try b.call(.{ .checkpoints_create = .{ .computer = main, .label = null } });
                try b.drive(.ok);
            }
        },
        .port_of_a_dropped_computer_stays => {
            const main = try setUp(b, name);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = main, .label = null } });
            try b.drive(.ok);
            const fork_name = api.ComputerName.init("fork") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .checkpoints_fork = .{ .computer = main, .checkpoint = ids.make(ids.CheckpointId, 1), .name = fork_name } });
            const fork = b.state.computers.items[1].id;
            try b.drive(.ok);
            _ = try b.call(.{ .ports_open = .{ .computer = fork, .guest_port = 3000, .kind = .oneshot_callback } });
            try b.drive(.ok);
            _ = try b.call(.{ .computers_drop = .{ .computer = fork } });
            try b.drive(.ok);
        },
        .attachment_of_a_deleted_secret_stays => {
            const main = try setUp(b, name);
            var hosts: api.SecretHosts = .{};
            hosts.appendAssumeCapacity(api.Host.init("pypi.org") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            });
            const secret_name = api.SecretName.init("token") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .secrets_add = .{ .name = secret_name, .allowed_hosts = hosts, .value_digest = @splat(0) } });
            const secret = b.state.secrets.items[0].id;
            const env_var = api.EnvVar.init("TOKEN") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = main, .env_var = env_var } });
            try b.drive(.ok);
            _ = try b.call(.{ .secrets_delete = .{ .secret = secret } });
            try b.drive(.ok);
        },
        .link_resolved_and_still_pending => {
            const main = try setUp(b, name);
            const url = api.Url.init("https://example.com/auth") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            try b.observe(.{ .link_requested = .{ .computer = main, .url = url, .callback_port = null } });
            _ = try b.call(.{ .links_deny = .{ .link = b.state.links.items[0].id } });
        },
        .port_changed_its_number => {
            const main = try setUp(b, name);
            _ = try b.call(.{ .ports_open = .{ .computer = main, .guest_port = 3000, .kind = .oneshot_callback } });
            try b.drive(.ok);
        },
        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => {},
        .malformed_input_let_through, .view_differs_from_the_state, .driver_never_answers, .clock_stands_still => {},
        .client_stops_reading, .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => {},
        .core_history_not_checked, .core_replay_drops_last_slot => {},
    }
}

/// Sets main up and lets its driver finish: main is stopped.
fn setUp(b: *Bench, name: api.ComputerName) Bench.Error!ids.ComputerId {
    _ = try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } });
    try b.drive(.ok);
    return b.state.computers.items[0].id;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const Bench = @import("bench.zig").Bench;
const testing = std.testing;

test "every fault planted in a transition is caught by its law, and the same transition holds without it" {
    var caught: usize = 0;
    for (std.enums.values(Planted)) |fault| {
        if (!plantedInTransition(fault)) continue;
        var b = try Bench.init(testing.allocator);
        defer b.deinit();
        try reachFor(fault, &b);
        if (b.check()) |violation| {
            std.debug.print("before {s} is planted: {s}: {s}\n", .{ @tagName(fault), @tagName(violation.law), violation.detail });
            return error.TestUnexpectedResult;
        }
        plant(fault, &b);
        if (holds(caughtBy(fault), &b.transition()) == null) {
            std.debug.print("planted {s}: not caught by {s}\n", .{ @tagName(fault), @tagName(caughtBy(fault)) });
            return error.TestUnexpectedResult;
        }
        // The whole list catches it too, whichever law reads it first.
        try testing.expect(b.check() != null);
        caught += 1;
    }
    try testing.expectEqual(transition_laws.len, caught);
}

test "every law read from one transition has its own planted fault" {
    for (transition_laws) |entry| {
        var planted: usize = 0;
        for (std.enums.values(Planted)) |fault| {
            if (caughtBy(fault) == entry.law and plantedInTransition(fault)) planted += 1;
        }
        try testing.expect(planted > 0);
    }
}

test "each liveness law has a number of its own" {
    try testing.expect(bounds.drain_answers > 0 and bounds.expiry_ticks > 1 and bounds.follow_reads > 2);
    for (std.enums.values(Law)) |law| try testing.expect(registry.get(law).says.len > 0);
}
