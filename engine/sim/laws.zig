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
    computers_are_peers,
    checkpoints_keep_their_lineage,
    ports_are_unique_and_none_leaks,
    secrets_and_attachments_hold_together,
    links_resolve_once,
    rows_keep_their_identity,
    failures_are_the_ones_classed,
    call_is_refused_for_a_reason_that_holds,
    accepted_call_does_what_it_answers,
    operation_ends_as_its_work_says,
    client_follows_every_event,
    app_shows_only_real_states,
    saved_state_round_trips,
    restart_rebuilds_the_same_state,
    refused_input_never_reaches_the_core,
    read_agrees_with_state,
    operations_end_once_drivers_answer,
    links_resolve_once_their_time_passed,
    clients_catch_up,
    narrowing_not_rolled_back,
    stale_answer_ignored,
    dead_helper_never_shown_alive,
    delete_converges,
    restore_swaps_only_after_its_save,
    restored_disk_is_the_checkpoint,
    fork_holds_its_source,
    grandchild_holds_its_source,
    checkpoints_read_back_as_taken,
    ports_end_once_their_time_passed,
    policy_converges,
    a_fault_free_sign_in_completes,
    checkpoint_work_settles,
    operations_succeed_without_faults,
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
    .computers_are_peers = .{ .kind = .safety, .says = "Any number of computers are set up, each under a name no other holds; one set up names no source, a fork names the computer and checkpoint it was made from, and nothing removes a computer but its drop or the failure of what was making it." },
    .checkpoints_keep_their_lineage = .{ .kind = .safety, .says = "A computer is at the checkpoint last taken of it or last restored, each such step names the checkpoint it came from, a fork starts from the one it was made from, and a checkpoint that failed is never restored or forked." },
    .ports_are_unique_and_none_leaks = .{ .kind = .safety, .says = "No two ports hold one port of your Mac, a new one takes the lowest free or its callback's, and nothing of a removed computer stays." },
    .secrets_and_attachments_hold_together = .{ .kind = .safety, .says = "Every attachment names a secret and a computer the state holds, once per computer and per variable, and a deleted secret leaves none." },
    .links_resolve_once = .{ .kind = .safety, .says = "A link is resolved once, by the answer, the clock or the full table that its resolution names, and never approved once its time has passed." },
    .rows_keep_their_identity = .{ .kind = .safety, .says = "What makes a row itself never changes: a computer's name and the computer and checkpoint it was made from, a secret's name and hosts, a port's numbers, a link." },
    .failures_are_the_ones_classed = .{ .kind = .safety, .says = "The core gives only the named failures `reach` says it gives." },
    .call_is_refused_for_a_reason_that_holds = .{ .kind = .safety, .says = "A call is refused only with a failure whose reason holds in the state before it, and is accepted only when no reason to refuse it holds." },
    .accepted_call_does_what_it_answers = .{ .kind = .safety, .says = "An accepted call answers what its call and the state before it decide, starts the one operation of its work or none, changes nothing else, and its events say exactly that; it answers `unchanged` only when the state already is what it asks for." },
    .operation_ends_as_its_work_says = .{ .kind = .safety, .says = "The end of an operation changes exactly what its work does for what its driver answered, done or failed, and its events say exactly that." },
    .client_follows_every_event = .{ .kind = .safety, .says = "A client that applies every event shows the engine's state after each input, and the state before it until the input's last event." },
    .app_shows_only_real_states = .{ .kind = .safety, .says = "A client that follows late, is left behind or is cut inside an input shows only a state the engine had." },
    .saved_state_round_trips = .{ .kind = .safety, .says = "A saved state reads back as the same state and is written again as the same bytes." },
    .restart_rebuilds_the_same_state = .{ .kind = .safety, .says = "The saved state and the log rebuild the state the engine was in, and each logged input puts out the same when applied again." },
    .refused_input_never_reaches_the_core = .{ .kind = .safety, .says = "An input validation refuses changes neither the state nor the log, and a valid input is never refused." },
    .read_agrees_with_state = .{ .kind = .safety, .says = "A read answered from what a client holds is the read answered from the engine's state." },
    .operations_end_once_drivers_answer = .{ .kind = .liveness, .says = "Once every driver answers, within two answers per operation under way no operation is under way, no computer is between two states and no port is opening or closing." },
    .links_resolve_once_their_time_passed = .{ .kind = .liveness, .says = "Once a link's time has passed, within `bounds.expiry_ticks` ticks of the clock the core asked for, no link is pending." },
    .clients_catch_up = .{ .kind = .liveness, .says = "A connected client that keeps reading holds the engine's last event within `bounds.follow_reads` reads." },
    .narrowing_not_rolled_back = .{ .kind = .safety, .says = "A computer's mode widens, a host is allowed or a secret attached only when its driver applied that change: a narrowing in force is never undone by anything else." },
    .stale_answer_ignored = .{ .kind = .safety, .says = "A link asked for or an exit told by a helper of another generation than the computer's current one changes nothing." },
    .dead_helper_never_shown_alive = .{ .kind = .safety, .says = "Once the current helper of a computer is seen gone, the computer is stopped at once, or, held by an operation, once that operation ends: never running, paused or not observed." },
    .delete_converges = .{ .kind = .safety, .says = "A deletion asks every computer that may hold the secret to wipe it; while it is under way the secret is attached nowhere and held only where it wipes it; and it ends done only with no holder and no attachment of it left." },
    .restore_swaps_only_after_its_save = .{ .kind = .safety, .says = "A restore's swap is asked of a driver only once its save is taken." },
    .restored_disk_is_the_checkpoint = .{ .kind = .safety, .says = "A restore that ends done leaves its computer at the checkpoint it restored, gone back to it." },
    .fork_holds_its_source = .{ .kind = .safety, .says = "A fork is made only of a source that is not being made, dropped or restored, and whose state is known." },
    .grandchild_holds_its_source = .{ .kind = .safety, .says = "A fork of a fork is made only once that fork is made." },
    .checkpoints_read_back_as_taken = .{ .kind = .safety, .says = "A computer is never at a checkpoint whose creation failed, and a checkpoint is told taken only when its driver made it." },
    .ports_end_once_their_time_passed = .{ .kind = .liveness, .says = "Once a one-shot port's time has passed, within `bounds.expiry_ticks` ticks of the clock it is closing or gone." },
    .policy_converges = .{ .kind = .liveness, .says = "Once every driver answers done, within `bounds.drain_answers` answers no policy change is under way and each computer's confirmed policy number is its last one, or the one before its first change that failed." },
    .a_fault_free_sign_in_completes = .{ .kind = .liveness, .says = "Once every driver answers done, within `bounds.drain_answers` answers a link whose callback port was being bound while it was wanted has sent the browser to it." },
    .checkpoint_work_settles = .{ .kind = .liveness, .says = "Once every driver answers done, within `bounds.drain_answers` answers no checkpoint is being made and no computer is being restored." },
    .operations_succeed_without_faults = .{ .kind = .liveness, .says = "Once every driver answers done, every checkpoint, restore and fork it answers ends done, unless the catalog does not hold what it asks for." },
});

/// The number of each liveness law.
pub const bounds = struct {
    /// Driver answers until no operation is under way, each answer done: a restore or a drop
    /// takes its save then does its work, and a bound callback port then opens its link, so
    /// each operation under way needs at most two.
    pub const drain_answers: usize = 2 * limits.operations;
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
    secret_digests: @FieldType(State, "secret_digests"),
    computer_marks: @FieldType(State, "computer_marks"),
    holders: @FieldType(State, "holders"),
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

/// The operation under way whose effect the input answers, when it is the result of its driver.
pub fn answeredOperation(t: *const Transition) ?*const Operation {
    const result = resultOf(t) orelse return null;
    for (t.before.operations.constSlice()) |*op| {
        if (op.effect == result.effect and op.id == result.op) return op;
    }
    return null;
}

/// The operation under way that the input ends, when it is the result of its driver.
pub fn endedOperation(t: *const Transition) ?*const Operation {
    const op = answeredOperation(t) orelse return null;
    if (rowOf(&t.after.operations, op.id) != null) return null;
    return op;
}

/// The operation under way that the input moves to its next step, with an effect of its own:
/// a save taken, a bind or a deletion asked again.
pub fn advancedOperation(t: *const Transition) ?*const Operation {
    const op = answeredOperation(t) orelse return null;
    if (rowOf(&t.after.operations, op.id) == null) return null;
    return op;
}

pub fn outcomeOf(result: core.effects.DriverResult) moves.Outcome {
    return switch (result.outcome) {
        .ok => .done,
        .failed => .failed,
        .gave_up => .gave_up,
    };
}

/// What the core tells of how an operation ended, for what its driver said.
/// How `op` ends once its driver answered `result` and it does not go on: as the answer says, but
/// a bind one of whose tries gave up, whose last try failed, ends as one that gave up.
fn endedAs(op: *const Operation, result: core.effects.DriverResult) api.OperationOutcome {
    if (endedMoved(op, outcomeOf(result)) != outcomeOf(result)) return .{ .failed = .outcome_unknown };
    return finishedAs(result);
}

fn endedMoved(op: *const Operation, moved: moves.Outcome) moves.Outcome {
    return switch (op.work) {
        .bind_callback => |*w| if (w.maybe_bound and moved == .failed) .gave_up else moved,
        else => moved,
    };
}

pub fn finishedAs(result: core.effects.DriverResult) api.OperationOutcome {
    return switch (result.outcome) {
        .ok => .done,
        .failed => |failure| .{ .failed = failure.code() },
        .gave_up => .{ .failed = .outcome_unknown },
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
    .outcome_unknown = .{ .operation = true },
    .not_allowed = .{ .reply = true },
    .disk_too_small = .{ .operation = true },
    .unknown_computer = .{ .reply = true },
    .invalid_state = .{ .reply = true },
    .operation_under_way = .{ .reply = true },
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
    // An operation ends with exactly the failures a driver may report, and `outcome_unknown`
    // when its driver gave up.
    for (std.enums.values(api.ErrorCode)) |code| {
        var reported = code == .outcome_unknown;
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
    /// What is wrong with the transition, or null when the law holds of it. It sets the flag
    /// when the transition is a case the law speaks of: a law that held of no such case was not
    /// checked (`every-check-runs`).
    holds: *const fn (*const Transition, *bool) ?[]const u8,
};

/// The laws read from one transition, in the order they are checked.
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
    .{ .law = .computers_are_peers, .holds = computersArePeers },
    .{ .law = .checkpoints_keep_their_lineage, .holds = checkpointsKeepTheirLineage },
    .{ .law = .ports_are_unique_and_none_leaks, .holds = portsAreUniqueAndNoneLeaks },
    .{ .law = .secrets_and_attachments_hold_together, .holds = secretsAndAttachmentsHoldTogether },
    .{ .law = .links_resolve_once, .holds = linksResolveOnce },
    .{ .law = .rows_keep_their_identity, .holds = rowsKeepTheirIdentity },
    .{ .law = .failures_are_the_ones_classed, .holds = failuresAreTheOnesClassed },
    .{ .law = .call_is_refused_for_a_reason_that_holds, .holds = callIsRefusedForAReasonThatHolds },
    .{ .law = .accepted_call_does_what_it_answers, .holds = acceptedCallDoesWhatItAnswers },
    .{ .law = .operation_ends_as_its_work_says, .holds = operationEndsAsItsWorkSays },
    .{ .law = .narrowing_not_rolled_back, .holds = narrowingNotRolledBack },
    .{ .law = .stale_answer_ignored, .holds = staleAnswerIgnored },
    .{ .law = .dead_helper_never_shown_alive, .holds = deadHelperNeverShownAlive },
    .{ .law = .delete_converges, .holds = deleteConverges },
    .{ .law = .restore_swaps_only_after_its_save, .holds = restoreSwapsOnlyAfterItsSave },
    .{ .law = .restored_disk_is_the_checkpoint, .holds = restoredDiskIsTheCheckpoint },
    .{ .law = .fork_holds_its_source, .holds = forkHoldsItsSource },
    .{ .law = .grandchild_holds_its_source, .holds = grandchildHoldsItsSource },
    .{ .law = .checkpoints_read_back_as_taken, .holds = checkpointsReadBackAsTaken },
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
    var its_case = false;
    inline for (transition_laws) |entry| {
        if (entry.law == law) return entry.holds(t, &its_case);
    }
    return null;
}

/// Whether the transition is a case `law` speaks of.
pub fn speaksOf(law: Law, t: *const Transition) bool {
    var its_case = false;
    inline for (transition_laws) |entry| {
        if (entry.law == law) _ = entry.holds(t, &its_case);
    }
    return its_case;
}

/// Checks every law read from one transition, and gives the first that fails. A law is counted
/// in `ran` when it held of a transition that is one of its cases.
pub fn checkTransition(t: *const Transition, ran: *Counts) ?Violation {
    inline for (transition_laws) |entry| {
        var its_case = false;
        if (entry.holds(t, &its_case)) |detail| return .{ .law = entry.law, .detail = detail };
        if (its_case) ran.getPtr(entry.law).* += 1;
    }
    return null;
}

fn stateHoldsItsInvariants(t: *const Transition, its_case: *bool) ?[]const u8 {
    // Every state between two inputs.
    its_case.* = true;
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

fn eventsAreNumberedInOrder(t: *const Transition, its_case: *bool) ?[]const u8 {
    const range = t.out.events orelse {
        if (t.after.ring.last != t.before.last_event) return "the ring took an event the outputs do not tell";
        return null;
    };
    its_case.* = true;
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

fn unchangedInputLeavesNoTrace(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (t.out.changed) {
        if (t.after.last_input != t.before.last_input +| 1) return "an input that changed the state did not take the next number";
        return null;
    }
    its_case.* = true;
    if (t.out.effects.len != 0) return "an input that changed nothing put out an effect";
    if (t.out.events != null) return "an input that changed nothing put out an event";
    if (!sameBut(t, &.{})) return "an input the core says changed nothing changed the state";
    return null;
}

fn everyInputGetsItsAnswer(t: *const Transition, its_case: *bool) ?[]const u8 {
    // Every input: it gets an answer, or has to get none.
    its_case.* = true;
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

fn repeatedCallDoesNothingTwice(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = requestOf(t) orelse {
        switch (t.input.*) {
            .register => |reg| switch (reg.origin) {
                .host => {},
                // A register from inside a computer opens no session.
                .computer => {
                    its_case.* = true;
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
    // The cases of the law: every call but the next one of a session the table holds.
    its_case.* = true;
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
    // The session's next number: the call is carried out, and the session keeps its reply. That
    // is the bookkeeping the law rests on, and no case of it.
    its_case.* = false;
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

fn sessionsEvictTheOneUsedLongestAgo(t: *const Transition, its_case: *bool) ?[]const u8 {
    const origin = switch (t.input.*) {
        .register => |r| r.origin,
        .request, .driver, .observation, .clock => return null,
    };
    switch (origin) {
        .host => {},
        .computer => return null,
    }
    its_case.* = true;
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
            .operation_started, .operation_finished, .computer_epochs => return "an eviction put out no `session_evicted`",
        }
    }
    const last = it.next() orelse return "a register put out no `session_registered`";
    switch (last.event) {
        .session_registered => |e| if (e.session != given) return "`session_registered` names another session than the one given",
        .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => return "a register put out no `session_registered`",
        .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => return "a register put out no `session_registered`",
        .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => return "a register put out no `session_registered`",
        .operation_started, .operation_finished, .computer_epochs => return "a register put out no `session_registered`",
    }
    if (it.next() != null) return "a register put out more than its session's events";
    return null;
}

fn refusedCallChangesOnlyItsSession(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    const code = refusalOf(reply) orelse return null;
    its_case.* = true;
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
        .operation_started, .operation_finished, .computer_epochs => return "a refused call put out another event than `call_refused`",
    }
    if (it.next() != null) return "a refused call put out more than `call_refused`";
    return null;
}

/// Whether an operation under way is what it was. Only two things of it ever change: that its
/// one-shot port forwarded its response, when the input is the observation that says so, and
/// its next step, when the input is its driver's answer that calls for one.
fn sameOperation(t: *const Transition, was: *const Operation, now: *const Operation) bool {
    if (same.eql(Operation, was, now)) return true;
    if (advancedOperation(t)) |op| {
        if (op.id == was.id) return now.id == was.id and same.eql(core.Work, &nextStep(t, was).work, &now.work) and
            ids.raw(now.effect) >= t.before.next.effect;
    }
    // A wait that passed: the effect goes out again, as it was.
    if (reissued(t, was)) {
        var expected = was.*;
        clearWait(&expected);
        if (same.eql(Operation, &expected, now)) return true;
    }
    // A deletion leaves out a computer that stopped or was dropped: it holds the value no more.
    switch (was.work) {
        .delete_secret => |*w| {
            var expected = was.*;
            var holders = w.holders;
            var k: usize = 0;
            while (k < holders.len) {
                if (stillHolds(t, holders.items[k])) k += 1 else holders.orderedRemove(k);
            }
            // And takes in a computer handed the secret since: it starts, or comes back from a
            // restore with a helper.
            for (t.after.holders.constSlice()) |*h| {
                if (h.secret != w.secret) continue;
                const was_held = for (t.before.holders.constSlice()) |*b| {
                    if (b.secret == h.secret and b.computer == h.computer) break true;
                } else false;
                if (!was_held) holders.append(h.computer) catch return false;
            }
            expected.work.delete_secret.holders = holders;
            if (same.eql(Operation, &expected, now)) return true;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    }
    const port = switch (t.input.*) {
        .observation => |o| switch (o) {
            .port_finished => |ref| ref.port,
            .link_requested, .computer_exited => return false,
        },
        .register, .request, .driver, .clock => return false,
    };
    var expected = was.*;
    switch (expected.work) {
        .bind_callback => |*w| if (w.port.port == port) {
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

/// The bind or close under way before the input, `id`, that a tick ends as its last try did: its
/// wait passed, and its link is no longer wanted once the tick expired what it expires, or its
/// helper is no longer the computer's.
fn endedOnTick(t: *const Transition, id: ids.OperationId) ?*const Operation {
    switch (t.input.*) {
        .clock => {},
        // A close waiting to be asked again ends with the stop or the swap that held its
        // computer, once its helper is no longer the computer's.
        .driver => {
            const held = (endedOperation(t) orelse return null).holds() orelse return null;
            const was = rowOf(&t.before.operations, id) orelse return null;
            if (was.waitingUntil() == null) return null;
            return switch (was.work) {
                .close_port => |w| if (w.computer != held) null else if (rowOf(&t.after.computers, w.computer)) |c| (if (c.helper_gen == w.helper_gen and mayRun(c.state)) null else was) else was,
                else => null,
            };
        },
        // Or with a helper's exit that ends the run of a computer no operation holds.
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                const was = rowOf(&t.before.operations, id) orelse return null;
                if (was.waitingUntil() == null) return null;
                return switch (was.work) {
                    .close_port => |w| if (w.computer != e.computer) null else if (rowOf(&t.after.computers, w.computer)) |c| (if (c.helper_gen == w.helper_gen and mayRun(c.state)) null else was) else was,
                    else => null,
                };
            },
            .link_requested, .port_finished => return null,
        },
        .register, .request => return null,
    }
    const was = rowOf(&t.before.operations, id) orelse return null;
    const wait = was.waitingUntil() orelse return null;
    if (wait > t.after.awake_ns) return null;
    return switch (was.work) {
        .bind_callback => |*w| if (stillWanted(t.after, w)) null else was,
        // A close whose helper is gone, stopped or replaced by a swap.
        .close_port => |w| if (rowOf(&t.after.computers, w.computer)) |c| (if (c.helper_gen == w.helper_gen and mayRun(c.state)) null else was) else was,
        else => null,
    };
}

/// Whether `was`, under way before the input, is a close the change ends with the operation that
/// held its computer: it waits to be asked again, and its helper is no longer the computer's
/// once the change is made.
fn retired(t: *const Transition, c: *const Change, was: *const Operation) bool {
    const computer = c.retires orelse return false;
    const w = switch (was.work) {
        .close_port => |w| w,
        else => return false,
    };
    if (w.computer != computer or was.waitingUntil() == null) return false;
    const row = rowOf(&t.before.computers, computer) orelse return false;
    const state = c.state orelse row.state;
    const gen = c.helper_gen orelse row.helper_gen;
    return !(gen == w.helper_gen and mayRun(state));
}

/// The close the port `port` of the state before is ended by, when `c` retires it.
fn retiredPort(t: *const Transition, c: *const Change, port: ids.PortId) bool {
    for (t.before.operations.constSlice()) |*was| switch (was.work) {
        .close_port => |w| if (w.port == port and retired(t, c, was)) return true,
        else => {},
    };
    return false;
}

/// Whether the browser may still be sent to a bind's link in `state`, as the core reads it on a
/// tick: the link waits, its time has not passed, and the run that asked goes on, not closed.
fn stillWanted(state: *const State, w: *const core.Binding) bool {
    if (state.awake_ns >= w.requested_awake_ns +| limits.link_ttl_ns) return false;
    if (rowOf(&state.links, w.link.link) == null) return false;
    const c = rowOf(&state.computers, w.port.computer) orelse return false;
    return c.helper_gen == w.helper_gen and moves.listens(c.state) and c.network_mode != .closed;
}

/// Whether the input is a tick of the clock that puts `op`'s waiting effect out again.
fn reissued(t: *const Transition, op: *const Operation) bool {
    switch (t.input.*) {
        .clock => {},
        .register, .request, .driver, .observation => return false,
    }
    const wait = op.waitingUntil() orelse return false;
    return wait <= t.after.awake_ns;
}

fn clearWait(op: *Operation) void {
    if (op.retry()) |r| r.wait_until = null;
}

/// Whether `computer` still may hold a secret's value after the input: it was not dropped, and
/// is not now stopped where it was not before.
fn stillHolds(t: *const Transition, computer: ids.ComputerId) bool {
    const now = rowOf(&t.after.computers, computer) orelse return false;
    const was = rowOf(&t.before.computers, computer) orelse return true;
    return now.state != .stopped or was.state == .stopped;
}

/// What an operation is once its driver's answer moved it to its next step: a save taken, or
/// the same work asked again.
fn nextStep(t: *const Transition, was: *const Operation) Operation {
    var next = was.*;
    const result = resultOf(t) orelse return next;
    const ok = switch (result.outcome) {
        .ok => true,
        .failed, .gave_up => false,
    };
    switch (next.work) {
        .restore => |*w| if (ok) {
            w.save.taken = true;
            // The swap launches a helper of its own in a computer that ran, of the next
            // generation never given out.
            if (w.before == .running or w.before == .paused) {
                if (markOfBefore(t.before, w.computer)) |m| w.helper_gen = m.last_helper_gen + 1;
            }
        },
        .control => |*w| if (w.save) |*save| if (ok) {
            save.taken = true;
        },
        .set_mode => |*w| waits(&w.retry, t.before.awake_ns),
        .revoke_host => |*w| waits(&w.retry, t.before.awake_ns),
        .detach_secret => |*w| waits(&w.retry, t.before.awake_ns),
        .delete_secret => |*w| waits(&w.retry, t.before.awake_ns),
        .bind_callback => |*w| {
            waits(&w.retry, t.before.awake_ns);
            if (result.outcome == .gave_up) w.maybe_bound = true;
        },
        .close_port => |*w| waits(&w.retry, t.before.awake_ns),
        .setup, .fork, .allow_host, .attach_secret => {},
        .create_checkpoint, .open_link, .open_port => {},
    }
    return next;
}

/// A failed effect asked again: one more try, counted up to `limits.retries_max`, out once the
/// clock reaches `now` plus the try's wait, the first `limits.retry_first_ns`, each one twice the
/// one before, and none longer than `limits.retry_wait_max_ns`.
fn waits(r: *core.effects.Retry, now: u64) void {
    var wait: u64 = limits.retry_first_ns;
    for (0..r.tries) |_| wait +|= wait;
    r.wait_until = now +| @min(wait, limits.retry_wait_max_ns);
    if (r.tries < limits.retries_max) r.tries += 1;
}

/// Whether a helper may run in `computer` before the input: a narrowing of its policy is asked
/// of it until it applies it.
fn mayRunIn(before: *const Before, computer: ids.ComputerId) bool {
    const row = rowOf(&before.computers, computer) orelse return false;
    return mayRun(row.state);
}

/// Whether the browser may still be sent to a bind's link: it waits, its time has not passed,
/// and the run that asked goes on, not closed.
fn bindWanted(before: *const Before, w: *const core.Binding) bool {
    if (before.awake_ns >= w.requested_awake_ns +| limits.link_ttl_ns) return false;
    if (rowOf(&before.links, w.link.link) == null) return false;
    const c = rowOf(&before.computers, w.port.computer) orelse return false;
    return c.helper_gen == w.helper_gen and moves.listens(c.state) and c.network_mode != .closed;
}

/// Whether the driver's answer to `op`, in the state before it, moves it to a next step rather
/// than ending it: a save taken; a narrowing while a helper may run, or a deletion, that failed;
/// a bind still wanted that failed, within its tries.
pub fn goesOn(before: *const Before, op: *const Operation, outcome: moves.Outcome) bool {
    const failed = outcome != .done;
    return switch (op.work) {
        .restore => |w| !w.save.taken and outcome == .done,
        .control => |w| if (w.save) |save| !save.taken and outcome == .done else false,
        .set_mode => |w| failed and w.narrowing and mayRunIn(before, w.change.computer),
        .revoke_host => |*w| failed and mayRunIn(before, w.change.computer),
        .detach_secret => |w| failed and mayRunIn(before, w.change.computer),
        .delete_secret => failed,
        .bind_callback => |*w| failed and w.retry.tries < limits.retries_max and !w.port_finished and bindWanted(before, w),
        // A close while a stop or a restore holds the computer, whose helper may outlive it.
        .close_port => |w| failed and !w.port_finished and closeKept(before, &w),
        .setup, .fork, .allow_host, .attach_secret => false,
        .create_checkpoint, .open_link, .open_port => false,
    };
}

/// Whether a close of a port in the helper of `w.helper_gen` is asked again: that helper is
/// still the computer's, and may outlive the stop or restore that holds it, not listening.
fn closeKept(before: *const Before, w: *const @FieldType(core.Work, "close_port")) bool {
    const row = rowOf(&before.computers, w.computer) orelse return false;
    return row.helper_gen == w.helper_gen and !moves.listens(row.state) and mayRun(row.state);
}

/// Whether going on, `op` puts its next effect out at once: a save taken does, an effect asked
/// again waits for the clock.
fn goesOnAtOnce(op: *const Operation) bool {
    return switch (op.work) {
        .restore, .control => true,
        .setup, .fork, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => false,
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => false,
    };
}

fn operationsStartAndFinishOnce(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ended = endedOperation(t);
    const advanced = advancedOperation(t);
    if (answeredOperation(t)) |op| {
        const result = resultOf(t) orelse return null;
        if (goesOn(t.before, op, outcomeOf(result)) != (advanced != null)) return "an operation went on to a next step, or ended, against what its work and its driver's answer say";
    }
    var at_once: usize = 0;
    if (advanced) |op| {
        const now = rowOf(&t.after.operations, op.id) orelse return "an operation that went on is not under way";
        if (now.effect == op.effect) return "an operation went on with the effect its driver already answered";
        const row = now.effectRow();
        var issued = false;
        for (t.out.effects.constSlice()) |*effect| {
            if (same.eql(core.EffectRow, effect, &row)) issued = true;
        }
        if (goesOnAtOnce(op)) {
            if (!issued) return "an operation went on without its next effect";
            at_once = 1;
        } else if (issued or now.waitingUntil() == null) return "an effect asked again went out before its wait";
    }
    // Each effect a tick puts out again is of an operation whose wait passed, and it is out.
    var again: usize = 0;
    for (t.before.operations.constSlice()) |*was| {
        if (!reissued(t, was)) continue;
        const now = rowOf(&t.after.operations, was.id) orelse continue;
        if (now.waitingUntil() != null) continue;
        const row = now.effectRow();
        for (t.out.effects.constSlice()) |*effect| {
            if (same.eql(core.EffectRow, effect, &row)) again += 1;
        }
    }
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
                // A bind waiting to be asked again whose link is no longer wanted ends on the
                // tick, as its last try did.
                if (endedOnTick(t, e.op)) |op| {
                    const about = op.computer();
                    if (!same.eql(?ids.ComputerId, &e.computer, &about)) return "an operation finished names another computer than the one it was about";
                    if (rowOf(&t.after.operations, e.op) != null) return "an operation that finished is still under way";
                    const maybe_bound = switch (op.work) {
                        .bind_callback => |*w| w.maybe_bound,
                        else => false,
                    };
                    const expected: api.OperationOutcome = .{ .failed = if (maybe_bound) .outcome_unknown else .driver_failed };
                    if (!same.eql(api.OperationOutcome, &e.outcome, &expected)) return "a bind no longer wanted did not end as its last try did";
                    continue;
                }
                finished += 1;
                const op = ended orelse return "an operation finished that no driver's result names";
                if (op.id != e.op) return "another operation finished than the one its driver answered";
                const about = op.computer();
                if (!same.eql(?ids.ComputerId, &e.computer, &about)) return "an operation finished names another computer than the one it was about";
                if (rowOf(&t.after.operations, e.op) != null) return "an operation that finished is still under way";
                const result = resultOf(t) orelse return "an operation finished that no driver's result names";
                const expected = endedAs(op, result);
                if (!same.eql(api.OperationOutcome, &e.outcome, &expected)) return "an operation did not end as its driver said";
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host => {},
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved => {},
            .port_opening, .port_state, .port_closed, .computer_epochs => {},
        }
    }
    // An operation started or finished, or a driver said something of one.
    if (started != 0 or finished != 0 or resultOf(t) != null) its_case.* = true;
    if (t.out.effects.len != started + at_once + again) return "an effect was put out for no operation that started, went on or waited";
    if (finished > 1) return "an operation finished twice";
    if (ended) |_| {
        if (finished != 1) return "the result of an operation's driver did not end it";
    } else if (advanced != null) {
        if (finished != 0) return "an operation that went on finished";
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
            if (endedOnTick(t, before[i].id) != null) {
                i += 1;
                continue;
            }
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
            .operation_started, .operation_finished, .computer_epochs => {},
        }
    }
    return false;
}

fn computersMoveByTheTable(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (carriedOut(t)) |r| {
        if (controlOf(&r.call)) |c| {
            const reply = replyOf(t) orelse return null;
            its_case.* = true;
            const was = rowOf(&t.before.computers, c.computer) orelse {
                if (!refusedWith(reply, &.{.unknown_computer})) return "a control of a computer the state does not hold was not refused";
                return null;
            };
            if (refusedWith(reply, &.{.unknown_computer})) return "a control of a computer the state holds was refused as of one it does not hold";
            // Something is under way on the computer: the core says so before it reads the
            // table. Nothing is: the table alone decides.
            if (underWay(t.before, &r.call)) {
                if (!refusedWith(reply, &.{.operation_under_way})) return "a control of a computer with something under way on it was not refused";
                return null;
            }
            if (refusedWith(reply, &.{.operation_under_way})) return "a control was refused as under way with nothing under way on its computer";
            switch (moves.step(c.control, was.state)) {
                .refused => |code| if (!refusedWith(reply, &.{code})) return "a control the table refuses was not refused with its failure",
                .moves => |m| switch (reply.*) {
                    .refused => |code| switch (code) {
                        .table_full => if (t.before.operations.len < limits.operations) return "a control was refused for room while there was room",
                        .engine_unreachable, .version_unsupported, .unauthenticated, .invalid_input, .session_evicted, .number_too_low => return "a control the table lets through was refused with a failure that is not its own",
                        .content_differs, .source_full, .record_behind, .outcome_unknown, .not_allowed => return "a control the table lets through was refused with a failure that is not its own",
                        .disk_too_small, .unknown_computer, .invalid_state, .operation_under_way, .computer_running, .invalid_host => return "a control the table lets through was refused with a failure that is not its own",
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
                            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => return "a control started another operation than itself",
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
    its_case.* = true;
    const was = rowOf(&t.before.computers, held) orelse return "an operation held a computer the state did not hold";
    const end: moves.End = switch (op.work) {
        .setup, .fork => switch (outcome) {
            .done => .{ .state = .stopped },
            .failed, .gave_up => .removed,
        },
        .control => |w| moves.end(w.control, w.before, outcome),
        // Restored or not, the computer is in the state it was in; a swap that gave up leaves
        // it not observed.
        .restore => |w| switch (outcome) {
            .done, .failed => .{ .state = w.before },
            .gave_up => .{ .state = if (w.save.taken) .not_observed else w.before },
        },
        .create_checkpoint => .{ .state = was.state },
        .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => return null,
        .open_link, .bind_callback, .open_port, .close_port => return null,
    };
    switch (end) {
        .removed => {
            if (rowOf(&t.after.computers, held) != null) return "a computer the table removes is still there";
            if (!dropped(t, held)) return "a computer was removed and no `computer_dropped` says so";
        },
        .state => |to| {
            // A helper that exited while the operation held the computer leaves it stopped.
            const exited = exitedAtEnd(t.before, op, if (resultOf(t)) |r| outcomeOf(r) else .done);
            const state = if (exited and showsAHelper(to)) api.ComputerState.stopped else to;
            const now = rowOf(&t.after.computers, held) orelse return "a computer the table keeps was removed";
            if (now.state != state) return "a computer did not end in the state the table says";
            if (now.op != null) return "a computer is still held by an operation that ended";
        },
    }
    return null;
}

/// Whether the input is the end of an operation that removes `computer`: its drop, done, or
/// its setup or fork, failed, which never made it.
fn removedByItsOperation(t: *const Transition, computer: ids.ComputerId) bool {
    const op = endedOperation(t) orelse return false;
    const result = resultOf(t) orelse return false;
    const outcome = outcomeOf(result);
    return switch (op.work) {
        .setup => |*w| w.computer == computer and outcome != .done,
        .fork => |*w| w.fork == computer and outcome != .done,
        .control => |w| w.computer == computer and w.control == .drop and outcome == .done,
        .restore, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => false,
        .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => false,
    };
}

fn computersArePeers(t: *const Transition, its_case: *bool) ?[]const u8 {
    // Nothing removes a computer but its own drop, or the failure of what was making it.
    for (t.before.computers.constSlice()) |*was| {
        if (rowOf(&t.after.computers, was.id) != null) continue;
        its_case.* = true;
        if (!removedByItsOperation(t, was.id)) return "a computer was removed by something else than its drop, or its setup or fork that failed";
    }
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    switch (r.call) {
        // Any number of computers are set up, each under a name no other computer holds.
        .computers_setup => |*a| {
            its_case.* = true;
            const taken = for (t.before.computers.constSlice()) |*c| {
                if (c.name.eql(&a.name)) break true;
            } else false;
            if (refusalOf(reply)) |code| {
                if (code == .invalid_input) {
                    if (!taken) return "a setup was refused under a name no computer holds";
                } else if (code != .table_full) return "a setup was refused for another reason than its name or room";
            } else if (taken) return "a setup was accepted under a name a computer holds";
        },
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
        .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach => {},
        .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork => {},
        .links_approve, .links_deny, .ports_open, .ports_close => {},
    }
    // A computer set up names no source; a fork names the computer and the checkpoint it was
    // made from.
    for (t.after.computers.constSlice()) |*now| {
        if (rowOf(&t.before.computers, now.id) != null) continue;
        its_case.* = true;
        switch (r.call) {
            .computers_setup => if (now.parent_computer != null or now.parent_checkpoint != null) return "a computer set up from nothing names a source",
            .checkpoints_fork => |*a| {
                const source = now.parent_computer orelse return "a fork names no computer it was made from";
                if (source != a.computer) return "a fork names another computer than the one it was made from";
                const parent = now.parent_checkpoint orelse return "a fork names no checkpoint it was made from";
                if (parent != a.checkpoint) return "a fork names another checkpoint than the one it was made from";
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach => {},
            .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore => {},
            .links_approve, .links_deny, .ports_open, .ports_close => {},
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
            // A save a restore or a drop is still taking.
            .restore => |*w| if (!w.save.taken and w.save.checkpoint == checkpoint) return true,
            .control => |*w| if (w.save) |save| {
                if (!save.taken and save.checkpoint == checkpoint) return true;
            },
            .setup, .fork, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port => {},
        }
    }
    return false;
}

fn checkpointsKeepTheirLineage(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ended = endedOperation(t);
    var reached: ?api.ComputerCheckpoint = null;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .computer_checkpoint => |e| {
                its_case.* = true;
                if (reached != null) return "one input took a computer to two checkpoints";
                reached = e;
                const was = rowOf(&t.before.computers, e.computer) orelse return "a computer the state did not hold reached a checkpoint";
                const now = rowOf(&t.after.computers, e.computer) orelse return "a computer reached a checkpoint and is gone";
                // A fork that has no checkpoint of its own yet is at the one it was made from.
                const parent = was.last_checkpoint orelse was.parent_checkpoint;
                if (!same.eql(?ids.CheckpointId, &e.parent, &parent)) return "`computer_checkpoint` names another parent than the checkpoint the computer was at";
                const at = now.last_checkpoint orelse return "a computer that reached a checkpoint is at none";
                if (at != e.checkpoint) return "a computer is not at the checkpoint it reached";
                const op = answeredOperation(t) orelse return "a computer reached a checkpoint no driver made or restored";
                const result = resultOf(t) orelse return "a computer reached a checkpoint no driver made or restored";
                switch (result.outcome) {
                    .ok => {},
                    .failed, .gave_up => return "a computer reached a checkpoint its driver failed to make or restore",
                }
                switch (op.work) {
                    .create_checkpoint => |*w| {
                        if (w.computer != e.computer or w.checkpoint != e.checkpoint) return "a computer reached another checkpoint than the one made";
                        if (!e.taken or !same.eql(?api.Label, &e.label, &w.label)) return "a checkpoint made is not told taken, with the label it was asked for";
                    },
                    // A restore's save, taken before its swap, then the checkpoint it goes back to.
                    .restore => |w| if (w.save.taken) {
                        if (w.computer != e.computer or w.checkpoint != e.checkpoint) return "a computer reached another checkpoint than the one restored";
                        if (e.taken or e.label != null) return "a checkpoint gone back to is told taken, or with a label";
                    } else {
                        if (w.computer != e.computer or w.save.checkpoint != e.checkpoint) return "a restore's save is another checkpoint than the one it takes";
                        if (!e.taken or e.label != null) return "a restore's save is not told taken, with no label";
                    },
                    // A drop's save, taken before the drop.
                    .control => |w| {
                        const save = w.save orelse return "a computer reached a checkpoint no driver made or restored";
                        if (save.taken or w.computer != e.computer or save.checkpoint != e.checkpoint) return "a drop's save is another checkpoint than the one it takes";
                        if (!e.taken or e.label != null) return "a drop's save is not told taken, with no label";
                    },
                    .setup, .fork, .set_mode, .allow_host, .revoke_host, .attach_secret => return "a computer reached a checkpoint no driver made or restored",
                    .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port => return "a computer reached a checkpoint no driver made or restored",
                }
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started, .operation_finished, .computer_epochs => {},
        }
    }
    for (t.after.computers.constSlice()) |*now| {
        if (rowOf(&t.before.computers, now.id)) |was| {
            if (same.eql(?ids.CheckpointId, &was.last_checkpoint, &now.last_checkpoint)) continue;
            const e = reached orelse return "a computer is at another checkpoint and no `computer_checkpoint` says so";
            if (e.computer != now.id) return "a computer is at another checkpoint and no `computer_checkpoint` says so";
        } else {
            // A new computer: one set up starts from nothing, a fork from the checkpoint it was made of.
            its_case.* = true;
            if (now.last_checkpoint != null) return "a new computer has a checkpoint of its own";
            const r = carriedOut(t) orelse return "a computer was added by no call";
            switch (r.call) {
                .computers_setup => if (now.parent_checkpoint != null) return "a computer set up from nothing has a parent checkpoint",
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
            .failed, .gave_up => {},
        }
        // A creation that failed, or the save of a restore or a drop that was not taken.
        break :blk switch (op.work) {
            .create_checkpoint => |*w| w.checkpoint,
            .restore => |w| if (w.save.taken) null else w.save.checkpoint,
            .control => |w| if (w.save) |save| (if (save.taken) null else save.checkpoint) else null,
            .setup, .fork, .set_mode, .allow_host, .revoke_host, .attach_secret => null,
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port => null,
        };
    };
    if (failed_creation) |checkpoint| {
        its_case.* = true;
        // It is remembered after those remembered before it, the oldest of which a full table
        // forgets.
        if (!rememberedAs(t.before.failed_checkpoints.constSlice(), failed_now, checkpoint)) return "a checkpoint that failed is not remembered as failed, after those that failed before it";
    } else if (!rememberedAs(t.before.failed_checkpoints.constSlice(), failed_now, null)) {
        return "the checkpoints remembered as failed changed with no creation failing";
    }
    // A restore or a fork of a checkpoint the core has to refuse is refused for it, and of no
    // other checkpoint. The core says first that the computer is not held, then that something
    // is under way on it: each only when it is so.
    if (carriedOut(t)) |r| {
        const reply = replyOf(t) orelse return null;
        const asked: ids.CheckpointId, const computer: ids.ComputerId = switch (r.call) {
            .checkpoints_restore => |a| .{ a.checkpoint, a.computer },
            .checkpoints_fork => |*a| .{ a.checkpoint, a.computer },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return null,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return null,
            .secrets_delete, .checkpoints_create, .links_approve, .links_deny, .ports_open, .ports_close => return null,
        };
        its_case.* = true;
        const held = rowOf(&t.before.computers, computer) != null;
        const under_way = underWay(t.before, &r.call);
        const refused = checkpointRefused(t.before, asked);
        if (refusedWith(reply, &.{.unknown_computer}) and held) return "a restore or a fork of a computer the state holds was refused as of one it does not hold";
        if (refusedWith(reply, &.{.operation_under_way}) and !under_way) return "a restore or a fork was refused as under way with nothing under way on its computer";
        if (refusedWith(reply, &.{.unknown_checkpoint}) and !refused) return "a restore or a fork of a checkpoint that was made was refused as of one that was not";
        if (!refused) return null;
        // A fork of a computer not observed is refused for that first.
        const unobserved = if (rowOf(&t.before.computers, computer)) |c| c.state == .not_observed and r.call == .checkpoints_fork else false;
        if (!held) {
            if (!refusedWith(reply, &.{.unknown_computer})) return "a restore or a fork of a computer the state does not hold was not refused";
        } else if (unobserved and refusedWith(reply, &.{.invalid_state})) {
            return null;
        } else if (under_way) {
            if (!refusedWith(reply, &.{.operation_under_way})) return "a restore or a fork of a computer with something under way on it was not refused";
        } else if (!refusedWith(reply, &.{.unknown_checkpoint})) {
            return "a restore or a fork of a checkpoint that failed, is being made or was never made was not refused";
        }
    }
    return null;
}

/// Whether `after` holds the checkpoints remembered as failed in `before`, then `failed` when
/// one just failed. A full table forgets its oldest to remember a new one.
fn rememberedAs(before: []const ids.CheckpointId, after: []const ids.CheckpointId, failed: ?ids.CheckpointId) bool {
    const new = failed orelse return std.mem.eql(ids.CheckpointId, before, after);
    const kept = if (before.len == limits.failed_checkpoints) before[1..] else before;
    if (after.len != kept.len + 1) return false;
    return std.mem.eql(ids.CheckpointId, kept, after[0..kept.len]) and after[kept.len] == new;
}

/// The lowest port of your Mac that none of `ports` holds.
fn lowestFreeHostPort(ports: []const api.PortRow) u16 {
    var lowest: u16 = limits.host_port_first;
    var tries: usize = 0;
    while (tries <= limits.ports) : (tries += 1) {
        var taken = false;
        for (ports) |*held| {
            if (held.host_port == lowest) taken = true;
        }
        if (!taken) break;
        lowest +|= 1;
    }
    return lowest;
}

/// The computer an operation works on or reads, as far as a removed computer is concerned.
fn worksOn(op: *const Operation, computer: ids.ComputerId) bool {
    if (op.computer()) |id| {
        if (id == computer) return true;
    }
    return switch (op.work) {
        .fork => |*w| w.source == computer,
        .setup, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => false,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => false,
        .open_port, .close_port => false,
    };
}

fn portsAreUniqueAndNoneLeaks(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ports = t.after.ports.constSlice();
    // A state that holds a port, or an input that removes a computer.
    if (ports.len != 0) its_case.* = true;
    // An event about a port names the computer the port belongs to.
    var it = eventsOf(t);
    while (it.next()) |record| {
        const port: ids.PortId, const computer: ids.ComputerId = switch (record.event) {
            .port_state => |e| .{ e.port, e.computer },
            .port_closed => |e| .{ e.port, e.computer },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => continue,
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host => continue,
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening => continue,
            .operation_started, .operation_finished, .computer_epochs => continue,
        };
        its_case.* = true;
        const was = rowOf(&t.before.ports, port) orelse return "an event names a port the state did not hold";
        if (was.computer != computer) return "an event about a port names another computer than the port's";
    }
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
        } else if (p.host_port != lowestFreeHostPort(t.before.ports.constSlice())) {
            return "a new port did not take the lowest free port of your Mac";
        }
    }
    // Nothing of a removed computer stays.
    for (t.before.computers.constSlice()) |*was| {
        if (rowOf(&t.after.computers, was.id) != null) continue;
        its_case.* = true;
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
        .attach_secret => |*w| w.change.secret == secret,
        .detach_secret => |w| w.change.secret == secret,
        .delete_secret => |*w| w.secret == secret,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .create_checkpoint => false,
        .open_link, .bind_callback, .open_port, .close_port => false,
    };
}

fn secretsAndAttachmentsHoldTogether(t: *const Transition, its_case: *bool) ?[]const u8 {
    const attachments = t.after.attachments.constSlice();
    // A state that holds an attachment, a secret that is removed, or a call on a secret.
    if (attachments.len != 0) its_case.* = true;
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
        its_case.* = true;
        const op = endedOperation(t) orelse return "a secret was removed and no driver deleted it";
        switch (op.work) {
            .delete_secret => |w| if (w.secret != was.id) return "another secret was removed than the one deleted",
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => return "a secret was removed and no driver deleted it",
            .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => return "a secret was removed and no driver deleted it",
        }
        for (t.after.operations.constSlice()) |*other| {
            if (worksOnSecret(other, was.id)) return "an operation on a deleted secret stays under way";
        }
    }
    if (carriedOut(t)) |r| {
        const reply = replyOf(t) orelse return null;
        switch (r.call) {
            // A secret is not deleted, attached or detached while an operation works on it.
            .secrets_delete => |a| {
                its_case.* = true;
                for (t.before.operations.constSlice()) |*op| {
                    if (!worksOnSecret(op, a.secret)) continue;
                    if (!refusedWith(reply, &.{.operation_under_way})) return "a secret was deleted while an operation works on it";
                }
            },
            .secrets_attach => |*a| {
                its_case.* = true;
                switch (reply.*) {
                    .refused => {},
                    .accepted => for (t.before.attachments.constSlice()) |*row| {
                        if (row.computer != a.computer) continue;
                        if (row.secret == a.secret or row.env_var.eql(&a.env_var)) return "an attachment was accepted over one the computer already has";
                    },
                }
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

/// Whether the link `link` is the one a new link of `computer` pushes out: the computer's oldest
/// when it has its share pending, or else the oldest of a full table.
fn pushedOut(before: *const Before, computer: ids.ComputerId, link: ids.LinkId) bool {
    var count: usize = 0;
    var oldest: ?ids.LinkId = null;
    for (before.links.constSlice()) |*row| {
        if (row.computer != computer) continue;
        count += 1;
        if (oldest == null) oldest = row.id;
    }
    if (count >= limits.links_per_computer) return oldest == link;
    return before.links.len == limits.links and before.links.items[0].id == link;
}

/// Whether the input ends the run of `computer`, and with it what the run held: a stop or a
/// restore of it accepted, its close accepted, or its current helper seen gone while it ran.
pub fn endsRunOf(t: *const Transition, computer: ids.ComputerId) bool {
    switch (t.input.*) {
        .request => |*r| {
            const reply = replyOf(t) orelse return false;
            if (refusalOf(reply) != null) return false;
            return switch (r.call) {
                .computers_stop => |a| a.computer == computer,
                .checkpoints_restore => |a| a.computer == computer,
                .network_set_mode => |a| a.computer == computer and a.mode == .closed,
                .computers_setup, .computers_start, .computers_pause, .computers_resume, .computers_drop => false,
                .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => false,
                .secrets_delete, .checkpoints_create, .checkpoints_fork, .links_approve, .links_deny => false,
                .ports_open, .ports_close => false,
            };
        },
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                const c = rowOf(&t.before.computers, computer) orelse return false;
                return e.computer == computer and e.helper_gen == c.helper_gen and moves.exited(c.state) == .stopped and c.op == null;
            },
            .link_requested, .port_finished => return false,
        },
        // The end of an operation that held the computer while its helper exited.
        .driver => {
            const op = endedOperation(t) orelse return false;
            const held = op.holds() orelse return false;
            if (held != computer) return false;
            const result = resultOf(t) orelse return false;
            const now = rowOf(&t.after.computers, computer) orelse return false;
            return exitedAtEnd(t.before, op, outcomeOf(result)) and now.state == .stopped;
        },
        .register, .clock => return false,
    }
}

fn linksResolveOnce(t: *const Transition, its_case: *bool) ?[]const u8 {
    var expired: usize = 0;
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .link_resolved => |e| {
                its_case.* = true;
                const was = rowOf(&t.before.links, e.link) orelse return "a link that was not pending was resolved";
                if (e.computer != was.computer) return "a resolved link names another computer than its own";
                if (rowOf(&t.after.links, e.link) != null) return "a resolved link is still pending";
                // The bind of a link's callback port ending: it approves the link, or lets it
                // expire.
                const by_bind = if (endedOperation(t)) |op| switch (op.work) {
                    .bind_callback => |*w| w.link.link == e.link,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => false,
                    .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port => false,
                } else false;
                if (by_bind) switch (e.outcome) {
                    .approved, .expired => {
                        if (e.outcome == .approved and due(t.before.awake_ns, was)) return "a link was approved after its time had passed";
                        continue;
                    },
                    .denied, .cancelled => return "a bind ended its link otherwise than approved or expired",
                };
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
                            // The oldest pending link of the computer at its share, or of a full
                            // table, makes room for a new one.
                            .observation => |o| switch (o) {
                                .link_requested => |*l| if (!pushedOut(t.before, l.computer, e.link)) return "a new link pushed out another link than the oldest of its computer at its share, or of a full table",
                                .port_finished, .computer_exited => return "a link expired on an observation that asks for none",
                            },
                            .register, .request, .driver => return "a link expired on an input that is neither the clock nor a new link",
                        }
                    },
                    // The run that asked ended: its computer stopped, was restored, exited or
                    // was closed.
                    .cancelled => if (!endsRunOf(t, was.computer)) return "a link was cancelled by an input that ends no run of its computer",
                }
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped => {},
            .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host => {},
            .secret_attached, .secret_detached, .secret_deleted, .link_requested, .port_opening, .port_state => {},
            .port_closed, .operation_started, .operation_finished, .computer_epochs => {},
        }
    }
    for (t.after.links.constSlice()) |*link| {
        if (rowOf(&t.before.links, link.id) != null) continue;
        // A new link: asked by the current helper of a computer that runs and is not closed,
        // with the callback port its URL names.
        its_case.* = true;
        if (ids.raw(link.id) < t.before.next.link) return "a link is pending under a number already given";
        const asked = switch (t.input.*) {
            .observation => |*o| switch (o.*) {
                .link_requested => |*l| l,
                .port_finished, .computer_exited => return "a link is pending that no program asked for",
            },
            .register, .request, .driver, .clock => return "a link is pending that no program asked for",
        };
        const c = rowOf(&t.before.computers, link.computer) orelse return "a link is pending of a computer the state did not hold";
        if (asked.helper_gen != c.helper_gen) return "a link an older helper asked for was kept";
        if (!moves.listens(c.state) or c.network_mode == .closed) return "a link of a computer that does not run, or is closed, was kept";
        const port = input.callbackPort(link.url.slice()) catch return "a link whose URL names no port the engine binds was kept";
        if (!same.eql(?u16, &port, &link.callback_port)) return "a link's callback port is not the one its URL names";
    }
    switch (t.input.*) {
        .clock => |c| {
            // A tick while a link is pending: it expires those whose time has passed.
            if (t.before.links.len != 0) its_case.* = true;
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
                its_case.* = true;
                // A link that was resolved, by anything, is never resolved again.
                if (rowOf(&t.before.links, link) == null and !refusedWith(reply, &.{.unknown_link})) return "an answer to a link that is not pending was not refused";
            }
        },
        .register, .driver, .observation => {},
    }
    return null;
}

fn rowsKeepTheirIdentity(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.computers.constSlice()) |*now| {
        const was = rowOf(&t.before.computers, now.id) orelse continue;
        // A row the state holds before the input and after it.
        its_case.* = true;
        if (!was.name.eql(&now.name)) return "a computer changed its name";
        if (!same.eql(?ids.ComputerId, &was.parent_computer, &now.parent_computer)) return "a computer changed the computer it was made from";
        if (!same.eql(?ids.CheckpointId, &was.parent_checkpoint, &now.parent_checkpoint)) return "a computer changed the checkpoint it was made from";
    }
    for (t.after.secrets.constSlice()) |*now| {
        const was = rowOf(&t.before.secrets, now.id) orelse continue;
        its_case.* = true;
        if (!same.eql(api.SecretRow, was, now)) return "a secret changed its name or its hosts";
    }
    for (t.after.links.constSlice()) |*now| {
        const was = rowOf(&t.before.links, now.id) orelse continue;
        its_case.* = true;
        if (!same.eql(api.LinkRow, was, now)) return "a pending link changed";
    }
    for (t.after.ports.constSlice()) |*now| {
        const was = rowOf(&t.before.ports, now.id) orelse continue;
        its_case.* = true;
        if (was.computer != now.computer or was.guest_port != now.guest_port or was.host_port != now.host_port or was.kind != now.kind) {
            return "a port changed its computer, its numbers or its kind";
        }
    }
    for (t.after.attachments.constSlice()) |*now| {
        for (t.before.attachments.constSlice()) |*was| {
            if (was.secret != now.secret or was.computer != now.computer) continue;
            its_case.* = true;
            if (!was.env_var.eql(&now.env_var)) return "an attachment changed its variable";
        }
    }
    return null;
}

fn failuresAreTheOnesClassed(t: *const Transition, its_case: *bool) ?[]const u8 {
    if (replyOf(t)) |reply| {
        if (refusalOf(reply)) |code| {
            its_case.* = true;
            if (!reach.get(code).reply) return "the core refused a call with a failure it is not classed as giving";
        }
    }
    var it = eventsOf(t);
    while (it.next()) |record| {
        switch (record.event) {
            .call_refused => |e| {
                its_case.* = true;
                if (!reach.get(e.code).reply) return "`call_refused` carries a failure the core is not classed as giving";
            },
            .operation_finished => |e| switch (e.outcome) {
                .done => {},
                .failed => |code| {
                    its_case.* = true;
                    if (!reach.get(code).operation) return "an operation ended with a failure no driver reports";
                },
            },
            .session_registered, .session_evicted, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => {},
            .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .computer_epochs => {},
            .operation_started => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// The laws of helpers, policies, secrets, restores and forks
// ---------------------------------------------------------------------------------------------

fn modeRank(mode: api.NetworkMode) u8 {
    return switch (mode) {
        .open => 2,
        .limited => 1,
        .closed => 0,
    };
}

fn narrowingNotRolledBack(t: *const Transition, its_case: *bool) ?[]const u8 {
    const ended = endedOperation(t);
    const applied = if (resultOf(t)) |r| r.outcome == .ok else false;
    for (t.after.computers.constSlice()) |*now| {
        const was = rowOf(&t.before.computers, now.id) orelse continue;
        if (modeRank(now.network_mode) > modeRank(was.network_mode)) {
            its_case.* = true;
            const op = ended orelse return "a computer's mode widened with no driver applying it";
            switch (op.work) {
                .set_mode => |w| if (!applied or w.change.computer != now.id or w.change.mode != now.network_mode) return "a computer's mode widened with no driver applying it",
                .setup, .fork, .control, .restore, .allow_host, .revoke_host, .attach_secret, .detach_secret => return "a computer's mode widened with no driver applying it",
                .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => return "a computer's mode widened with no driver applying it",
            }
        }
        for (now.hosts.constSlice()) |*host| {
            if (holdsHost(was, host)) continue;
            its_case.* = true;
            const op = ended orelse return "a host was allowed with no driver applying it";
            switch (op.work) {
                .allow_host => |*w| if (!applied or w.change.computer != now.id or !w.change.host.eql(host)) return "a host was allowed with no driver applying it",
                .setup, .fork, .control, .restore, .set_mode, .revoke_host, .attach_secret, .detach_secret => return "a host was allowed with no driver applying it",
                .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => return "a host was allowed with no driver applying it",
            }
        }
    }
    for (t.after.attachments.constSlice()) |*a| {
        const had = for (t.before.attachments.constSlice()) |*b| {
            if (b.secret == a.secret and b.computer == a.computer) break true;
        } else false;
        if (had) continue;
        its_case.* = true;
        const op = ended orelse return "a secret was attached with no driver applying it";
        switch (op.work) {
            .attach_secret => |*w| if (!applied or w.change.secret != a.secret or w.change.computer != a.computer) return "a secret was attached with no driver applying it",
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .detach_secret => return "a secret was attached with no driver applying it",
            .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => return "a secret was attached with no driver applying it",
        }
    }
    // A narrowing asked for is in force at once.
    if (carriedOut(t)) |r| if (replyOf(t)) |reply| if (refusalOf(reply) == null) switch (r.call) {
        .network_revoke_host => |*a| {
            its_case.* = true;
            if (rowOf(&t.after.computers, a.computer)) |now| if (holdsHost(now, &a.host)) return "a revoked host is still allowed after the call";
        },
        .network_set_mode => |a| if (rowOf(&t.after.computers, a.computer)) |now| {
            its_case.* = true;
            if (modeRank(now.network_mode) > modeRank(a.mode)) return "a narrowed mode is not in force after the call";
        },
        else => {},
    };
    return null;
}

fn staleAnswerIgnored(t: *const Transition, its_case: *bool) ?[]const u8 {
    const computer: ids.ComputerId, const helper_gen: u32 = switch (t.input.*) {
        .observation => |o| switch (o) {
            .link_requested => |*l| .{ l.computer, l.helper_gen },
            .computer_exited => |e| .{ e.computer, e.helper_gen },
            .port_finished => return null,
        },
        .register, .request, .driver, .clock => return null,
    };
    const was = rowOf(&t.before.computers, computer) orelse return null;
    if (was.helper_gen == helper_gen) return null;
    its_case.* = true;
    // The exit of the helper a restore's swap replaces is kept, and nothing else: it counts only
    // if the swap fails, and leaves the computer under that helper.
    const exit = switch (t.input.*) {
        .observation => |o| switch (o) {
            .computer_exited => true,
            .link_requested, .port_finished => false,
        },
        .register, .request, .driver, .clock => false,
    };
    if (exit and swapLaunches(t.before, computer, helper_gen)) {
        if (t.out.events != null) return "the exit of the helper a swap launches was told";
        for (t.after.computer_marks.constSlice()) |*m| {
            if (m.id == computer and !m.swap_exited) return "the exit of the helper a swap launches was not kept";
        }
        return null;
    }
    if (t.out.changed or t.out.events != null) return "what a helper of another generation told changed the state";
    return null;
}

fn deadHelperNeverShownAlive(t: *const Transition, its_case: *bool) ?[]const u8 {
    switch (t.input.*) {
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                const was = rowOf(&t.before.computers, e.computer) orelse return null;
                if (was.helper_gen != e.helper_gen) return null;
                const now = rowOf(&t.after.computers, e.computer) orelse return null;
                switch (moves.exited(was.state)) {
                    .ignored => return null,
                    .stopped, .held => {},
                }
                its_case.* = true;
                if (was.op != null) {
                    const m = for (t.after.computer_marks.constSlice()) |*m| {
                        if (m.id == e.computer) break m;
                    } else return "a computer whose helper exited has no mark";
                    if (!m.helper_exited) return "the exit of a held computer's helper was not kept";
                } else if (now.state != .stopped) return "a computer whose helper exited is not stopped";
            },
            .link_requested, .port_finished => {},
        },
        .driver => {
            const op = endedOperation(t) orelse return null;
            const held = op.holds() orelse return null;
            const result = resultOf(t) orelse return null;
            if (!exitedAtEnd(t.before, op, outcomeOf(result))) return null;
            its_case.* = true;
            const now = rowOf(&t.after.computers, held) orelse return null;
            if (showsAHelper(now.state)) return "a computer whose helper exited is shown with one once its operation ended";
        },
        .register, .request, .clock => {},
    }
    return null;
}

fn deleteConverges(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.operations.constSlice()) |*op| {
        if (rowOf(&t.before.operations, op.id) != null) continue;
        switch (op.work) {
            .delete_secret => |*w| {
                its_case.* = true;
                for (t.before.holders.constSlice()) |*h| {
                    if (h.secret != w.secret) continue;
                    if (std.mem.indexOfScalar(ids.ComputerId, w.holders.constSlice(), h.computer) == null) return "a deletion leaves out a computer that may hold the secret";
                }
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
        }
    }
    // While a deletion is under way, its secret is attached nowhere, so no helper launched is
    // handed it, and every computer that may hold it is one the deletion wipes.
    for (t.after.operations.constSlice()) |*op| switch (op.work) {
        .delete_secret => |*w| {
            its_case.* = true;
            for (t.after.attachments.constSlice()) |*a| if (a.secret == w.secret) return "a secret being deleted is still attached";
            for (t.after.holders.constSlice()) |*h| {
                if (h.secret != w.secret) continue;
                if (std.mem.indexOfScalar(ids.ComputerId, w.holders.constSlice(), h.computer) == null) return "a computer holds a secret being deleted that its deletion does not wipe";
            }
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    };
    const op = endedOperation(t) orelse return null;
    switch (op.work) {
        .delete_secret => |*w| {
            its_case.* = true;
            const result = resultOf(t) orelse return null;
            if (result.outcome != .ok) return null;
            for (t.after.holders.constSlice()) |*h| if (h.secret == w.secret) return "a secret deleted is still held";
            for (t.after.attachments.constSlice()) |*a| if (a.secret == w.secret) return "a secret deleted is still attached";
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
        .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    }
    return null;
}

fn restoreSwapsOnlyAfterItsSave(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.out.effects.constSlice()) |*row| switch (row.effect) {
        .restore_checkpoint => {
            its_case.* = true;
            const op = rowOf(&t.after.operations, row.op) orelse return "a swap was asked of no restore under way";
            switch (op.work) {
                .restore => |w| if (!w.save.taken) return "a swap was asked before its restore's save was taken",
                .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => return "a swap was asked of no restore under way",
                .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => return "a swap was asked of no restore under way",
            }
        },
        else => {},
    };
    return null;
}

fn restoredDiskIsTheCheckpoint(t: *const Transition, its_case: *bool) ?[]const u8 {
    const op = endedOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    switch (op.work) {
        .restore => |w| {
            if (result.outcome != .ok) return null;
            its_case.* = true;
            const now = rowOf(&t.after.computers, w.computer) orelse return "a restored computer is gone";
            const at = now.last_checkpoint orelse return "a restored computer is at no checkpoint";
            if (at != w.checkpoint) return "a restored computer is at another checkpoint than the one restored";
        },
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    }
    return null;
}

/// The source of an accepted fork, as it was before the call.
fn forkedSource(t: *const Transition) ?*const api.ComputerRow {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    if (refusalOf(reply) != null) return null;
    return switch (r.call) {
        .checkpoints_fork => |*a| rowOf(&t.before.computers, a.computer),
        else => null,
    };
}

fn forkHoldsItsSource(t: *const Transition, its_case: *bool) ?[]const u8 {
    const source = forkedSource(t) orelse return null;
    its_case.* = true;
    return switch (source.state) {
        .setting_up, .dropping, .restoring, .not_observed => "a fork was made of a source being made, dropped or restored, or not observed",
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming => null,
    };
}

fn grandchildHoldsItsSource(t: *const Transition, its_case: *bool) ?[]const u8 {
    const source = forkedSource(t) orelse return null;
    if (source.parent_computer == null) return null;
    its_case.* = true;
    if (source.state == .setting_up) return "a fork was made of a fork not made yet";
    return null;
}

fn checkpointsReadBackAsTaken(t: *const Transition, its_case: *bool) ?[]const u8 {
    for (t.after.computers.constSlice()) |*c| {
        const at = c.last_checkpoint orelse continue;
        its_case.* = true;
        for (t.after.failed_checkpoints.constSlice()) |failed| {
            if (failed == at) return "a computer is at a checkpoint whose creation failed";
        }
        if (ids.raw(at) >= t.after.next.checkpoint) return "a computer is at a checkpoint never handed out";
    }
    var it = eventsOf(t);
    while (it.next()) |record| switch (record.event) {
        .computer_checkpoint => |e| if (e.taken) {
            const result = resultOf(t) orelse return "a checkpoint was told taken by no driver";
            if (result.outcome != .ok) return "a checkpoint was told taken by a driver that did not make it";
        },
        else => {},
    };
    return null;
}

// ---------------------------------------------------------------------------------------------
// The reason of each refusal
// ---------------------------------------------------------------------------------------------

fn holdsHost(computer: *const api.ComputerRow, host: *const api.Host) bool {
    for (computer.hosts.constSlice()) |*held| {
        if (held.eql(host)) return true;
    }
    return false;
}

/// Whether the state holds `computer` and it is being made or dropped: no call starts anything
/// on it.
fn beingMadeOrDropped(before: *const Before, computer: ids.ComputerId) bool {
    const row = rowOf(&before.computers, computer) orelse return false;
    return moves.beingMadeOrDropped(row.state);
}

/// Whether an operation holds `computer`.
fn heldByAnOperation(before: *const Before, computer: ids.ComputerId) bool {
    const row = rowOf(&before.computers, computer) orelse return false;
    return row.op != null;
}

/// Whether something is under way on what `call` names, so that the call would race with it:
/// the computer is being made or dropped, an operation holds it, or one is under way on the
/// same mode, host, attachment, secret or port.
pub fn underWay(before: *const Before, call: *const input.Call) bool {
    const ops = before.operations.constSlice();
    switch (call.*) {
        .computers_setup, .secrets_add => return false,
        .computers_start, .computers_stop, .computers_pause, .computers_resume => |a| return beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer),
        // A computer is dropped only with nothing under way on it.
        .computers_drop => |a| {
            if (beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer)) return true;
            for (ops) |*op| {
                if (worksOn(op, a.computer)) return true;
            }
            return false;
        },
        .network_set_mode => |a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    .set_mode => |w| if (w.change.computer == a.computer) return true,
                    .setup, .fork, .control, .restore, .allow_host, .revoke_host, .attach_secret, .detach_secret => {},
                    .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
                }
            }
            return false;
        },
        .network_allow_host, .network_revoke_host => |*a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    .allow_host, .revoke_host => |*w| if (w.change.computer == a.computer and w.change.host.eql(&a.host)) return true,
                    .setup, .fork, .control, .restore, .set_mode, .attach_secret, .detach_secret, .delete_secret => {},
                    .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
                }
            }
            return false;
        },
        .secrets_attach => |*a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    // The same attachment, or another secret under the same variable.
                    .attach_secret => |*w| if (w.change.computer == a.computer and (w.change.secret == a.secret or w.change.env_var.eql(&a.env_var))) return true,
                    .detach_secret => |w| if (w.change.computer == a.computer and w.change.secret == a.secret) return true,
                    .delete_secret => |*w| if (w.secret == a.secret) return true,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .create_checkpoint => {},
                    .open_link, .bind_callback, .open_port, .close_port => {},
                }
            }
            return false;
        },
        .secrets_detach => |a| {
            if (beingMadeOrDropped(before, a.computer)) return true;
            for (ops) |*op| {
                switch (op.work) {
                    .attach_secret => |*w| if (w.change.computer == a.computer and w.change.secret == a.secret) return true,
                    .detach_secret => |w| if (w.change.computer == a.computer and w.change.secret == a.secret) return true,
                    .delete_secret => |*w| if (w.secret == a.secret) return true,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .create_checkpoint => {},
                    .open_link, .bind_callback, .open_port, .close_port => {},
                }
            }
            return false;
        },
        .secrets_delete => |a| {
            for (ops) |*op| {
                if (worksOnSecret(op, a.secret)) return true;
            }
            return false;
        },
        .checkpoints_create => |*a| return beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer),
        .checkpoints_restore => |a| return beingMadeOrDropped(before, a.computer) or heldByAnOperation(before, a.computer),
        // A fork reads its source: never one that is being made, dropped or restored.
        .checkpoints_fork => |*a| {
            const source = rowOf(&before.computers, a.computer) orelse return false;
            return beingMadeOrDropped(before, a.computer) or source.state == .restoring;
        },
        // A link whose callback port is being bound is answered already.
        .links_approve => |a| {
            const link = rowOf(&before.links, a.link) orelse return false;
            if (beingMadeOrDropped(before, link.computer)) return true;
            for (ops) |*op| switch (op.work) {
                .bind_callback => |*w| if (w.link.link == a.link) return true,
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
                .detach_secret, .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port => {},
            };
            return false;
        },
        .links_deny => |a| {
            const link = rowOf(&before.links, a.link) orelse return false;
            return beingMadeOrDropped(before, link.computer);
        },
        .ports_open => |a| return beingMadeOrDropped(before, a.computer),
        .ports_close => |a| {
            const port = rowOf(&before.ports, a.port) orelse return false;
            if (beingMadeOrDropped(before, port.computer)) return true;
            return switch (port.state) {
                .open => false,
                .opening, .closing => true,
            };
        },
    }
}

fn portsOf(before: *const Before, computer: ids.ComputerId) usize {
    var n: usize = 0;
    for (before.ports.constSlice()) |*p| {
        if (p.computer == computer) n += 1;
    }
    return n;
}

/// Whether `call` asks for one more row or one more operation than the tables have room for.
fn noRoom(before: *const Before, call: *const input.Call) bool {
    const no_operation = before.operations.len == limits.operations;
    switch (call.*) {
        .computers_setup, .checkpoints_fork => return before.computers.len == limits.computers or no_operation,
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return no_operation,
        .network_set_mode, .secrets_detach, .secrets_delete, .checkpoints_create, .checkpoints_restore, .ports_close => return no_operation,
        // A host that is already allowed asks for nothing. Hosts being allowed count against
        // the computer's table, so that each has its row when its driver answers.
        .network_allow_host => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            if (holdsHost(computer, &a.host)) return false;
            var being_allowed: usize = 0;
            for (before.operations.constSlice()) |*op| {
                switch (op.work) {
                    .allow_host => |*w| if (w.change.computer == a.computer) {
                        being_allowed += 1;
                    },
                    .setup, .fork, .control, .restore, .set_mode, .revoke_host, .attach_secret, .detach_secret => {},
                    .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
                }
            }
            return computer.hosts.len + being_allowed >= limits.allowed_hosts_per_computer or no_operation;
        },
        // A host that is not allowed asks for nothing.
        .network_revoke_host => |*a| {
            const computer = rowOf(&before.computers, a.computer) orelse return false;
            return holdsHost(computer, &a.host) and no_operation;
        },
        .secrets_add => return before.secrets.len == limits.secrets,
        // Attachments under way count against the table too.
        .secrets_attach => {
            var being_attached: usize = 0;
            for (before.operations.constSlice()) |*op| {
                switch (op.work) {
                    .attach_secret => being_attached += 1,
                    .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .detach_secret => {},
                    .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
                }
            }
            return before.attachments.len + being_attached >= limits.secret_attachments or no_operation;
        },
        .links_approve => |a| {
            const link = rowOf(&before.links, a.link) orelse return false;
            return (link.callback_port != null and (before.ports.len == limits.ports or portsOf(before, link.computer) >= limits.ports_per_computer)) or no_operation;
        },
        // A denial starts no operation.
        .links_deny => return false,
        .ports_open => |a| return before.ports.len == limits.ports or portsOf(before, a.computer) >= limits.ports_per_computer or no_operation,
    }
}

/// Whether the core has reason to refuse `call` with `code` in the state before it. A call may
/// have several reasons to be refused; which one the core gives first is said by the laws of
/// what it is about, where it matters.
pub fn reasonHolds(before: *const Before, call: *const input.Call, code: api.ErrorCode) bool {
    switch (code) {
        // What a session, the place a call comes from, validation, a driver or the loop gives:
        // never a reason to refuse a call the core carries out.
        .engine_unreachable, .version_unsupported, .unauthenticated, .session_evicted, .number_too_low, .content_differs => return false,
        .source_full, .record_behind, .outcome_unknown, .not_allowed, .disk_too_small, .invalid_host => return false,
        .unknown_receipt, .write_failed, .state_damaged, .log_damaged, .driver_failed => return false,
        .table_full => return noRoom(before, call),
        .operation_under_way => return underWay(before, call),
        .invalid_input => switch (call.*) {
            // A name another computer has.
            .computers_setup => |*a| {
                for (before.computers.constSlice()) |*c| {
                    if (c.name.eql(&a.name)) return true;
                }
                return false;
            },
            .checkpoints_fork => |*a| {
                for (before.computers.constSlice()) |*c| {
                    if (c.name.eql(&a.name)) return true;
                }
                return false;
            },
            // The computer already has this secret, or another under this variable.
            .secrets_attach => |*a| {
                for (before.attachments.constSlice()) |*row| {
                    if (row.computer == a.computer and (row.secret == a.secret or row.env_var.eql(&a.env_var))) return true;
                }
                return false;
            },
            // The secret is not attached to the computer.
            .secrets_detach => |a| {
                for (before.attachments.constSlice()) |*row| {
                    if (row.computer == a.computer and row.secret == a.secret) return false;
                }
                return true;
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_delete => return false,
            .checkpoints_create, .checkpoints_restore, .links_approve, .links_deny, .ports_open, .ports_close => return false,
        },
        .unknown_computer => {
            const named: ids.ComputerId = switch (call.*) {
                .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => |a| a.computer,
                .network_set_mode => |a| a.computer,
                .network_allow_host, .network_revoke_host => |*a| a.computer,
                .secrets_attach => |*a| a.computer,
                .secrets_detach => |a| a.computer,
                .checkpoints_create => |*a| a.computer,
                .checkpoints_restore => |a| a.computer,
                .checkpoints_fork => |*a| a.computer,
                .ports_open => |a| a.computer,
                .computers_setup, .secrets_add, .secrets_delete, .links_approve, .links_deny, .ports_close => return false,
            };
            return rowOf(&before.computers, named) == null;
        },
        // What `moves.table` refuses a control with.
        .invalid_state, .computer_running => {
            if (controlOf(call)) |c| {
                const was = rowOf(&before.computers, c.computer) orelse return false;
                return switch (moves.step(c.control, was.state)) {
                    .refused => |refusal| refusal == code,
                    .moves => false,
                };
            }
            // A checkpoint is taken or restored only of a computer whose state is known and not
            // between two; a port is opened only into a computer that runs.
            if (code != .invalid_state) return false;
            switch (call.*) {
                .checkpoints_create => |*a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !moves.observedAndSettled(was.state);
                },
                .checkpoints_restore => |a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !moves.observedAndSettled(was.state);
                },
                .ports_open => |a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return !moves.listens(was.state);
                },
                // Nothing is forked of a computer a helper the engine lost sight of may write.
                .checkpoints_fork => |*a| {
                    const was = rowOf(&before.computers, a.computer) orelse return false;
                    return was.state == .not_observed;
                },
                .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
                .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
                .secrets_delete, .links_approve, .links_deny, .ports_close => return false,
            }
        },
        .duplicate_secret_name => switch (call.*) {
            .secrets_add => |*a| {
                for (before.secrets.constSlice()) |*s| {
                    if (s.name.eql(&a.name)) return true;
                }
                return false;
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve => return false,
            .links_deny, .ports_open, .ports_close => return false,
        },
        .empty_hosts => switch (call.*) {
            .secrets_add => |*a| return a.allowed_hosts.len == 0,
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve => return false,
            .links_deny, .ports_open, .ports_close => return false,
        },
        .unknown_secret => {
            const named: ids.SecretId = switch (call.*) {
                .secrets_attach => |*a| a.secret,
                .secrets_detach => |a| a.secret,
                .secrets_delete => |a| a.secret,
                .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
                .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .checkpoints_create => return false,
                .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny, .ports_open, .ports_close => return false,
            };
            return rowOf(&before.secrets, named) == null;
        },
        .unknown_checkpoint => switch (call.*) {
            .checkpoints_restore => |a| return checkpointRefused(before, a.checkpoint),
            .checkpoints_fork => |*a| return checkpointRefused(before, a.checkpoint),
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .links_approve, .links_deny, .ports_open, .ports_close => return false,
        },
        .unknown_link => switch (call.*) {
            .links_approve, .links_deny => |a| return rowOf(&before.links, a.link) == null,
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .ports_open, .ports_close => return false,
        },
        .port_busy => switch (call.*) {
            // A callback takes its own number on your Mac, which no port of any computer holds,
            // and in its computer, where no port of that computer holds it.
            .links_approve => |a| {
                const link = rowOf(&before.links, a.link) orelse return false;
                const callback = link.callback_port orelse return false;
                for (before.ports.constSlice()) |*p| {
                    if (p.host_port == callback or (p.computer == link.computer and p.guest_port == callback)) return true;
                }
                return false;
            },
            .ports_open => |a| {
                for (before.ports.constSlice()) |*p| {
                    if (p.computer == a.computer and p.guest_port == a.guest_port) return true;
                }
                return false;
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_deny, .ports_close => return false,
        },
        .expired => switch (call.*) {
            .links_approve => |a| {
                const link = rowOf(&before.links, a.link) orelse return false;
                return due(before.awake_ns, link);
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_deny, .ports_open => return false,
            .ports_close => return false,
        },
        .unknown_port => switch (call.*) {
            .ports_close => |a| return rowOf(&before.ports, a.port) == null,
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => return false,
            .ports_open => return false,
        },
        .not_supported_in_mvp => switch (call.*) {
            // A kind of port the engine does not open yet.
            .ports_open => |a| return switch (a.kind) {
                .oneshot_callback => false,
                .forward => true,
            },
            .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => return false,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach => return false,
            .secrets_delete, .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => return false,
            .ports_close => return false,
        },
    }
}

fn callIsRefusedForAReasonThatHolds(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    its_case.* = true;
    switch (reply.*) {
        .refused => |code| if (!reasonHolds(t.before, &r.call, code)) return "a call was refused with a failure whose reason does not hold",
        .accepted => for (std.enums.values(api.ErrorCode)) |code| {
            if (reasonHolds(t.before, &r.call, code)) return "a call was accepted while a reason to refuse it holds";
        },
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// What an accepted call and the end of an operation change
// ---------------------------------------------------------------------------------------------

/// A computer that a call adds, as far as the call decides it: it starts being made, at no
/// checkpoint, with no allowed host, held by the operation that makes it.
const NewComputer = struct {
    name: api.ComputerName,
    network_mode: api.NetworkMode,
    parent_computer: ?ids.ComputerId,
    parent_checkpoint: ?ids.CheckpointId,
};

/// Whether the input changes which operation holds the computer it works on.
const Hold = enum {
    as_it_was,
    /// The operation the input starts holds it.
    taken,
    /// The operation the input ends held it.
    released,
};

/// What an accepted call, or the end of an operation, changes of the state. Each field names one
/// thing that differs from the state before the input, and what no field names is as it was.
/// The events of the input say the same things, one event for each, in the order of `tells`.
const Change = struct {
    /// A link that is resolved, and how.
    link: ?api.LinkResolved = null,
    /// A computer that is added.
    added: ?NewComputer = null,
    /// A computer that is removed, with every row that belongs to it.
    removed: ?ids.ComputerId = null,
    /// The computer whose row changes, then each thing that changes of it.
    computer: ?ids.ComputerId = null,
    state: ?api.ComputerState = null,
    checkpoint: ?ids.CheckpointId = null,
    /// Of the checkpoint reached: whether it was just taken, and the label it was asked for with.
    checkpoint_taken: bool = false,
    checkpoint_label: ?api.Label = null,
    network_mode: ?api.NetworkMode = null,
    host_allowed: ?*const api.Host = null,
    host_revoked: ?*const api.Host = null,
    hold: Hold = .as_it_was,
    secret_added: ?*const input.SecretMeta = null,
    attached: ?*const api.Attach = null,
    detached: ?api.Detach = null,
    /// A secret being deleted: attached nowhere from the call on, each attachment told gone.
    unattached: ?ids.SecretId = null,
    /// The computer a holding operation that ended held: its closes waiting to be asked again
    /// whose helper is no longer its own end with it (`retired`).
    retires: ?ids.ComputerId = null,
    secret_deleted: ?ids.SecretId = null,
    /// A port that is added, being opened.
    port_added: ?api.PortRow = null,
    port_state: ?api.PortStateChanged = null,
    port_closed: ?api.PortClosed = null,
    /// A checkpoint is handed out, to be made.
    checkpoint_handed_out: bool = false,
    /// A checkpoint whose creation failed is remembered.
    checkpoint_failed: ?ids.CheckpointId = null,
    /// The computer's helper generation and policy numbers, when they change.
    helper_gen: ?u32 = null,
    policy_epoch: ?u64 = null,
    acked_epoch: ?u64 = null,
    /// A computer whose run ends: its pending links are cancelled, and, when `ports`, its open
    /// ports closed.
    run_ended: ?RunEnded = null,
    /// The work of the operation that starts.
    started: ?core.Work = null,
    /// The operation that ends, and how.
    ended: ?api.OperationFinished = null,
    /// The operation the input moves to its next step, as it is after it.
    went_on: ?Operation = null,
    /// The mark of `computer` as the input leaves it.
    mark: ?core.ComputerMark = null,
    /// A computer that may hold a secret from now on, and one that no longer does.
    holder_added: ?core.Holder = null,
    holder_removed: ?core.Holder = null,
    /// A computer that holds no secret's value any more: it stopped.
    holders_gone: ?ids.ComputerId = null,
    /// A computer that starts, handed every secret attached to it, or being attached.
    holders_restored: ?ids.ComputerId = null,
};

/// The secrets a starting `computer` is handed that it was not holding, in the order the core
/// takes them: its attachments, then the attachments under way to it.
fn restoredHolders(before: *const Before, computer: ids.ComputerId, out: *[limits.holders]core.Holder) []const core.Holder {
    var n: usize = 0;
    const held = struct {
        fn listed(b: *const Before, list: []const core.Holder, secret: ids.SecretId, c: ids.ComputerId) bool {
            for (b.holders.constSlice()) |*h| if (h.secret == secret and h.computer == c) return true;
            for (list) |*h| if (h.secret == secret and h.computer == c) return true;
            return false;
        }
    }.listed;
    for (before.attachments.constSlice()) |*a| {
        if (a.computer != computer or held(before, out[0..n], a.secret, computer)) continue;
        out[n] = .{ .secret = a.secret, .computer = computer };
        n += 1;
    }
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .attach_secret => |*w| if (w.change.computer == computer and !held(before, out[0..n], w.change.secret, computer)) {
            out[n] = .{ .secret = w.change.secret, .computer = computer };
            n += 1;
        },
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    };
    return out[0..n];
}

const RunEnded = struct { computer: ids.ComputerId, ports: bool };

fn linkEnds(c: *const Change, link: *const api.LinkRow) bool {
    const ended = c.run_ended orelse return false;
    return ended.computer == link.computer;
}

fn portEnds(c: *const Change, port: *const api.PortRow) bool {
    const ended = c.run_ended orelse return false;
    if (!ended.ports or ended.computer != port.computer) return false;
    return switch (port.state) {
        .open => true,
        .opening, .closing => false,
    };
}

/// The operation an input starts, when it starts one: it takes the next number, and so does its
/// effect.
fn startedBy(before: *const Before, c: *const Change) ?Operation {
    const work = c.started orelse return null;
    return .{
        .id = ids.make(ids.OperationId, before.next.operation),
        .effect = ids.make(ids.EffectId, before.next.effect),
        .work = work,
    };
}

/// What is wrong with the transition against `c`, or null when the state after is the state
/// before with exactly what `c` names, and the events say exactly that. A field added to the
/// state does not compile until it is read here.
fn changedAs(t: *const Transition, c: *const Change) ?[]const u8 {
    inline for (comptime std.enums.values(std.meta.FieldEnum(Before))) |field| {
        const ok = switch (field) {
            // The laws of sessions and of inputs say what a call does to these.
            .sessions, .last_input => true,
            .history => t.after.history == t.before.history,
            .awake_ns => t.after.awake_ns == t.before.awake_ns,
            .next => nextIs(t, c),
            .computers => computersAre(t, c),
            .secrets => secretsAre(t, c),
            .attachments => attachmentsAre(t, c),
            .links => linksAre(t, c),
            .ports => portsAre(t, c),
            .operations => operationsAre(t, c),
            .failed_checkpoints => rememberedAs(t.before.failed_checkpoints.constSlice(), t.after.failed_checkpoints.constSlice(), c.checkpoint_failed),
            .computer_marks => marksAre(t, c),
            .holders => holdersAre(t, c),
            .secret_digests => digestsAre(t, c),
            .last_event => tells(t, c),
        };
        if (!ok) return comptime notAs(field);
    }
    return null;
}

/// What `changedAs` says of a field of the state that is not what the input leaves of it.
pub fn notAs(comptime field: std.meta.FieldEnum(Before)) []const u8 {
    return switch (field) {
        .sessions, .last_input => "",
        .history, .awake_ns => "an accepted call or the end of an operation changed the clock or the history",
        .next => "the next ids are not those before the input, with one more for each row it made",
        .computers => "the computers are not those before the input with what it does to them",
        .secrets => "the secrets are not those before the input with what it does to them",
        .attachments => "the attachments are not those before the input with what it does to them",
        .links => "the pending links are not those before the input with what it does to them",
        .ports => "the ports are not those before the input with what it does to them",
        .operations => "the operations under way are not those before the input with the one it starts or ends",
        .failed_checkpoints => "the checkpoints remembered as failed are not those before the input with the one that just failed",
        .secret_digests => "the digests of the secrets' values are not those before the input with what it does to them",
        .computer_marks => "the marks of the computers are not those before the input with what it does to them",
        .holders => "the holders of the secrets are not those before the input with what it does to them",
        .last_event => "the events of the input do not say exactly what it did",
    };
}

fn nextIs(t: *const Transition, c: *const Change) bool {
    var want = t.before.next;
    if (c.added != null) want.computer += 1;
    if (c.secret_added != null) want.secret += 1;
    if (c.port_added != null) want.port += 1;
    if (c.checkpoint_handed_out) want.checkpoint += 1;
    if (c.started != null) {
        want.operation += 1;
        want.effect += 1;
    }
    if (c.went_on != null) want.effect += 1;
    return same.eql(@TypeOf(want), &want, &t.after.next);
}

fn marksAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.computer_marks.constSlice();
    var j: usize = 0;
    for (t.before.computer_marks.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.id) continue;
        }
        var want = was.*;
        if (c.mark) |m| {
            if (m.id == was.id) want = m;
        }
        if (j == after.len or !same.eql(core.ComputerMark, &want, &after[j])) return false;
        j += 1;
    }
    if (c.added != null) {
        if (j == after.len) return false;
        const new: core.ComputerMark = .init(ids.make(ids.ComputerId, t.before.next.computer));
        if (!same.eql(core.ComputerMark, &new, &after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

fn holdersAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.holders.constSlice();
    var j: usize = 0;
    var present = false;
    for (t.before.holders.constSlice()) |*was| {
        if (c.removed) |gone| if (gone == was.computer) continue;
        if (c.holders_gone) |gone| if (gone == was.computer) continue;
        if (c.secret_deleted) |gone| if (gone == was.secret) continue;
        if (c.holder_removed) |gone| if (gone.secret == was.secret and gone.computer == was.computer) continue;
        if (c.holder_added) |new| if (new.secret == was.secret and new.computer == was.computer) {
            present = true;
        };
        if (j == after.len or !same.eql(core.Holder, was, &after[j])) return false;
        j += 1;
    }
    if (c.holder_added) |new| if (!present) {
        if (j == after.len or !same.eql(core.Holder, &new, &after[j])) return false;
        j += 1;
    };
    if (c.holders_restored) |computer| {
        var buf: [limits.holders]core.Holder = undefined;
        for (restoredHolders(t.before, computer, &buf)) |*new| {
            if (j == after.len or !same.eql(core.Holder, new, &after[j])) return false;
            j += 1;
        }
    }
    return j == after.len;
}

fn digestsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.secret_digests.constSlice();
    var j: usize = 0;
    for (t.before.secret_digests.constSlice()) |*was| {
        if (c.secret_deleted) |gone| {
            if (gone == was.id) continue;
        }
        if (j == after.len or !same.eql(@TypeOf(was.*), was, &after[j])) return false;
        j += 1;
    }
    if (c.secret_added) |new| {
        if (j == after.len) return false;
        const now = &after[j];
        if (ids.raw(now.id) != t.before.next.secret or !std.mem.eql(u8, &now.value_digest, &new.value_digest)) return false;
        j += 1;
    }
    return j == after.len;
}

fn computersAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.computers.constSlice();
    var j: usize = 0;
    // How many of the computers the change names the state before held.
    var named: usize = 0;
    for (t.before.computers.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.id) {
                named += 1;
                continue;
            }
        }
        if (j == after.len) return false;
        const now = &after[j];
        j += 1;
        if (c.computer) |changed| {
            if (changed == was.id) {
                named += 1;
                if (!computerIs(t, c, was, now)) return false;
                continue;
            }
        }
        if (!same.eql(api.ComputerRow, was, now)) return false;
    }
    if (c.added) |*new| {
        if (j == after.len or !newComputerIs(t, new, &after[j])) return false;
        j += 1;
    }
    return j == after.len and named == @as(usize, @intFromBool(c.removed != null)) + @intFromBool(c.computer != null);
}

/// Whether `now` is `was` with what `c` changes of it. A field added to a computer's row does
/// not compile until it is read here.
fn computerIs(t: *const Transition, c: *const Change, was: *const api.ComputerRow, now: *const api.ComputerRow) bool {
    inline for (comptime std.enums.values(std.meta.FieldEnum(api.ComputerRow))) |field| {
        const ok = switch (field) {
            // What makes a computer itself.
            .id => now.id == was.id,
            .name => now.name.eql(&was.name),
            .parent_computer => same.eql(?ids.ComputerId, &now.parent_computer, &was.parent_computer),
            .parent_checkpoint => same.eql(?ids.CheckpointId, &now.parent_checkpoint, &was.parent_checkpoint),
            .state => now.state == (c.state orelse was.state),
            .network_mode => now.network_mode == (c.network_mode orelse was.network_mode),
            .last_checkpoint => blk: {
                const want: ?ids.CheckpointId = c.checkpoint orelse was.last_checkpoint;
                break :blk same.eql(?ids.CheckpointId, &now.last_checkpoint, &want);
            },
            .op => blk: {
                const want: ?ids.OperationId = switch (c.hold) {
                    .as_it_was => was.op,
                    .taken => ids.make(ids.OperationId, t.before.next.operation),
                    .released => null,
                };
                break :blk same.eql(?ids.OperationId, &now.op, &want);
            },
            .hosts => hostsAre(c, was, now),
            .helper_gen => now.helper_gen == (c.helper_gen orelse was.helper_gen),
            .policy_epoch => now.policy_epoch == (c.policy_epoch orelse was.policy_epoch),
            .acked_epoch => now.acked_epoch == (c.acked_epoch orelse was.acked_epoch),
        };
        if (!ok) return false;
    }
    return true;
}

fn hostsAre(c: *const Change, was: *const api.ComputerRow, now: *const api.ComputerRow) bool {
    const after = now.hosts.constSlice();
    var j: usize = 0;
    var revoked = false;
    for (was.hosts.constSlice()) |*host| {
        if (c.host_revoked) |gone| {
            if (!revoked and gone.eql(host)) {
                revoked = true;
                continue;
            }
        }
        if (j == after.len or !host.eql(&after[j])) return false;
        j += 1;
    }
    if (c.host_revoked != null and !revoked) return false;
    if (c.host_allowed) |new| {
        if (j == after.len or !new.eql(&after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

/// Whether `now` is the row of the computer `new` describes, as a call adds it.
fn newComputerIs(t: *const Transition, new: *const NewComputer, now: *const api.ComputerRow) bool {
    inline for (comptime std.enums.values(std.meta.FieldEnum(api.ComputerRow))) |field| {
        const ok = switch (field) {
            .id => ids.raw(now.id) == t.before.next.computer,
            .name => now.name.eql(&new.name),
            .state => now.state == .setting_up,
            .network_mode => now.network_mode == new.network_mode,
            .last_checkpoint => now.last_checkpoint == null,
            .parent_computer => same.eql(?ids.ComputerId, &now.parent_computer, &new.parent_computer),
            .parent_checkpoint => same.eql(?ids.CheckpointId, &now.parent_checkpoint, &new.parent_checkpoint),
            // The operation that makes it holds it.
            .op => if (now.op) |holder| ids.raw(holder) == t.before.next.operation else false,
            .hosts => now.hosts.len == 0,
            // A new computer has launched no helper and asked for no policy yet.
            .helper_gen => now.helper_gen == 0,
            .policy_epoch => now.policy_epoch == 0,
            .acked_epoch => now.acked_epoch == 0,
        };
        if (!ok) return false;
    }
    return true;
}

fn secretsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.secrets.constSlice();
    var j: usize = 0;
    var deleted = false;
    for (t.before.secrets.constSlice()) |*was| {
        if (c.secret_deleted) |gone| {
            if (gone == was.id) {
                deleted = true;
                continue;
            }
        }
        if (j == after.len or !same.eql(api.SecretRow, was, &after[j])) return false;
        j += 1;
    }
    if (c.secret_deleted != null and !deleted) return false;
    if (c.secret_added) |new| {
        if (j == after.len) return false;
        const now = &after[j];
        if (ids.raw(now.id) != t.before.next.secret or !now.name.eql(&new.name) or !same.eql(api.SecretHosts, &now.hosts, &new.allowed_hosts)) return false;
        j += 1;
    }
    return j == after.len;
}

fn attachmentsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.attachments.constSlice();
    var j: usize = 0;
    var detached = false;
    for (t.before.attachments.constSlice()) |*was| {
        // What a removed computer and a deleted secret take with them.
        if (c.removed) |gone| {
            if (gone == was.computer) continue;
        }
        if (c.secret_deleted) |gone| {
            if (gone == was.secret) continue;
        }
        if (c.unattached) |gone| {
            if (gone == was.secret) continue;
        }
        if (c.detached) |gone| {
            if (gone.secret == was.secret and gone.computer == was.computer) {
                detached = true;
                continue;
            }
        }
        if (j == after.len or !same.eql(api.AttachmentRow, was, &after[j])) return false;
        j += 1;
    }
    if (c.detached != null and !detached) return false;
    if (c.attached) |new| {
        if (j == after.len) return false;
        const now = &after[j];
        if (now.secret != new.secret or now.computer != new.computer or !now.env_var.eql(&new.env_var)) return false;
        j += 1;
    }
    return j == after.len;
}

fn linksAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.links.constSlice();
    var j: usize = 0;
    var resolved = false;
    for (t.before.links.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.computer) continue;
        }
        if (c.link) |gone| {
            if (gone.link == was.id) {
                resolved = true;
                continue;
            }
        }
        if (linkEnds(c, was)) continue;
        if (j == after.len or !same.eql(api.LinkRow, was, &after[j])) return false;
        j += 1;
    }
    if (c.link != null and !resolved) return false;
    return j == after.len;
}

fn portsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.ports.constSlice();
    var j: usize = 0;
    // How many of the ports the change names the state before held.
    var named: usize = 0;
    for (t.before.ports.constSlice()) |*was| {
        if (c.removed) |gone| {
            if (gone == was.computer) continue;
        }
        if (c.port_closed) |gone| {
            if (gone.port == was.id) {
                named += 1;
                continue;
            }
        }
        if (portEnds(c, was)) continue;
        if (retiredPort(t, c, was.id)) continue;
        if (j == after.len) return false;
        var want = was.*;
        if (c.port_state) |changed| {
            if (changed.port == was.id) {
                named += 1;
                want.state = changed.state;
            }
        }
        if (!same.eql(api.PortRow, &want, &after[j])) return false;
        j += 1;
    }
    if (c.port_added) |*new| {
        if (j == after.len or !same.eql(api.PortRow, new, &after[j])) return false;
        j += 1;
    }
    return j == after.len and named == @as(usize, @intFromBool(c.port_closed != null)) + @intFromBool(c.port_state != null);
}

fn operationsAre(t: *const Transition, c: *const Change) bool {
    const after = t.after.operations.constSlice();
    var j: usize = 0;
    var ended = false;
    for (t.before.operations.constSlice()) |*was| {
        if (c.ended) |gone| {
            if (gone.op == was.id) {
                ended = true;
                continue;
            }
        }
        if (retired(t, c, was)) continue;
        var want = was.*;
        if (c.went_on) |next| {
            if (next.id == was.id) want = next;
        }
        // A deletion leaves out a computer that stopped or was dropped.
        switch (want.work) {
            .delete_secret => |*w| for ([_]?ids.ComputerId{ c.removed, c.holders_gone }) |maybe| {
                const gone = maybe orelse continue;
                var k: usize = 0;
                while (k < w.holders.len) {
                    if (w.holders.items[k] == gone) w.holders.orderedRemove(k) else k += 1;
                }
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
        }
        // A deletion under way wipes a secret handed to a computer that starts.
        if (c.holders_restored) |computer| switch (want.work) {
            .delete_secret => |*w| {
                var buf: [limits.holders]core.Holder = undefined;
                for (restoredHolders(t.before, computer, &buf)) |*new| {
                    if (new.secret == w.secret) w.holders.append(computer) catch return false;
                }
            },
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
        };
        if (j == after.len or !same.eql(Operation, &want, &after[j])) return false;
        j += 1;
    }
    if (c.ended != null and !ended) return false;
    if (startedBy(t.before, c)) |*new| {
        if (j == after.len or !same.eql(Operation, new, &after[j])) return false;
        j += 1;
    }
    return j == after.len;
}

/// The events an input has to put out, held against those it put out, one by one.
const Told = struct {
    events: Events,
    as_told: bool = true,

    fn next(told: *Told, event: api.Event) void {
        const record = told.events.next() orelse {
            told.as_told = false;
            return;
        };
        if (!same.eql(api.Event, &record.event, &event)) told.as_told = false;
    }
};

/// Whether the events of the input are those that say what `c` names, each once, in this order,
/// and no other.
fn tells(t: *const Transition, c: *const Change) bool {
    var told: Told = .{ .events = eventsOf(t) };
    if (c.link) |resolved| told.next(.{ .link_resolved = resolved });
    if (c.added) |*new| told.next(.{
        .computer_added = .{
            .computer = ids.make(ids.ComputerId, t.before.next.computer),
            .name = new.name,
            .state = .setting_up,
            .network_mode = new.network_mode,
            .parent_computer = new.parent_computer,
            .parent_checkpoint = new.parent_checkpoint,
            // Who holds it is told by `operation_started`.
            .op = null,
        },
    });
    if (c.removed) |computer| told.next(.{ .computer_dropped = .{ .computer = computer } });
    if (c.computer) |computer| {
        if (c.state) |state| told.next(.{ .computer_state = .{ .computer = computer, .state = state } });
        if (c.checkpoint) |checkpoint| {
            // A fork that has no checkpoint of its own yet is at the one it was made from.
            const parent: ?ids.CheckpointId = if (rowOf(&t.before.computers, computer)) |was| was.last_checkpoint orelse was.parent_checkpoint else null;
            told.next(.{ .computer_checkpoint = .{ .computer = computer, .checkpoint = checkpoint, .parent = parent, .taken = c.checkpoint_taken, .label = c.checkpoint_label } });
        }
        if (c.network_mode) |mode| told.next(.{ .network_mode = .{ .computer = computer, .mode = mode } });
    }
    if (c.run_ended) |ended| {
        for (t.before.links.constSlice()) |*link| {
            if (linkEnds(c, link)) told.next(.{ .link_resolved = .{ .link = link.id, .outcome = .cancelled, .computer = ended.computer } });
        }
        for (t.before.ports.constSlice()) |*port| {
            if (portEnds(c, port)) told.next(.{ .port_closed = .{ .port = port.id, .computer = ended.computer } });
        }
    }
    if (c.computer) |computer| {
        if (c.host_allowed) |host| told.next(.{ .host_allowed = .{ .computer = computer, .host = host.* } });
        if (c.host_revoked) |host| told.next(.{ .host_revoked = .{ .computer = computer, .host = host.* } });
    }
    if (c.secret_added) |new| {
        const secret = ids.make(ids.SecretId, t.before.next.secret);
        told.next(.{ .secret_added = .{ .secret = secret, .name = new.name } });
        for (new.allowed_hosts.constSlice()) |*host| told.next(.{ .secret_host = .{ .secret = secret, .host = host.* } });
    }
    if (c.attached) |new| told.next(.{ .secret_attached = new.* });
    if (c.detached) |gone| told.next(.{ .secret_detached = gone });
    if (c.unattached) |secret| for (t.before.attachments.constSlice()) |*a| {
        if (a.secret == secret) told.next(.{ .secret_detached = .{ .secret = secret, .computer = a.computer } });
    };
    if (c.secret_deleted) |secret| told.next(.{ .secret_deleted = .{ .secret = secret } });
    if (c.helper_gen != null or c.policy_epoch != null or c.acked_epoch != null) {
        if (c.computer) |computer| {
            if (rowOf(&t.before.computers, computer)) |was| told.next(.{ .computer_epochs = .{
                .computer = computer,
                .helper_gen = c.helper_gen orelse was.helper_gen,
                .policy_epoch = c.policy_epoch orelse was.policy_epoch,
                .acked_epoch = c.acked_epoch orelse was.acked_epoch,
            } }) else told.as_told = false;
        } else told.as_told = false;
    }
    if (c.port_added) |new| told.next(.{ .port_opening = new });
    if (c.port_state) |changed| told.next(.{ .port_state = changed });
    if (c.port_closed) |closed| told.next(.{ .port_closed = closed });
    // An operation an ending one leads to starts once that one is told finished.
    if (c.ended != null and c.started != null) told.next(.{ .operation_finished = c.ended.? });
    if (startedBy(t.before, c)) |*op| told.next(.{ .operation_started = .{
        .op = op.id,
        .computer = op.computer(),
        .kind = op.kind(),
        .holds_computer = op.holds() != null,
    } });
    if (c.started == null) {
        if (c.ended) |ended| told.next(.{ .operation_finished = ended });
    }
    // The closes it retires end after it, each its port closed first.
    for (t.before.operations.constSlice()) |*was| {
        if (!retired(t, c, was)) continue;
        const w = was.work.close_port;
        told.next(.{ .port_closed = .{ .port = w.port, .computer = w.computer } });
        told.next(.{ .operation_finished = .{ .op = was.id, .outcome = .{ .failed = .driver_failed }, .computer = w.computer } });
    }
    return told.as_told and told.events.next() == null;
}

/// The row of a port being opened as `port` says.
fn openingPort(port: core.effects.OpenPort, expires_awake_ns: u64) api.PortRow {
    return .{
        .id = port.port,
        .computer = port.computer,
        .guest_port = port.guest_port,
        .host_port = port.host_port,
        .kind = port.kind,
        .state = .opening,
        .expires_awake_ns = expires_awake_ns,
    };
}

/// Whether a mode allows less than another: open, then limited, then closed.
fn narrower(from: api.NetworkMode, to: api.NetworkMode) bool {
    const rank = struct {
        fn of(mode: api.NetworkMode) u8 {
            return switch (mode) {
                .open => 0,
                .limited => 1,
                .closed => 2,
            };
        }
    }.of;
    return rank(to) > rank(from);
}

/// What `call`, accepted, has to answer, and into `c` what it has to change, from the call and
/// the state before it. Null when the state before holds no row the call can be carried out on.
fn acceptedAs(before: *const Before, call: *const input.Call, c: *Change) ?api.Accepted {
    const op = ids.make(ids.OperationId, before.next.operation);
    switch (call.*) {
        .computers_setup => |*a| {
            const computer = ids.make(ids.ComputerId, before.next.computer);
            c.added = .{ .name = a.name, .network_mode = a.network_mode, .parent_computer = null, .parent_checkpoint = null };
            c.started = .{ .setup = .{ .computer = computer, .name = a.name, .network_mode = a.network_mode } };
            return .{ .computer = .{ .op = op, .computer = computer } };
        },
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {
            const control = controlOf(call) orelse return null;
            const was = rowOf(&before.computers, control.computer) orelse return null;
            const moving = switch (moves.step(control.control, was.state)) {
                .moves => |m| m,
                .refused => return null,
            };
            c.computer = was.id;
            c.state = moving.during;
            c.hold = .taken;
            var helper_gen = was.helper_gen;
            var save: ?core.Save = null;
            switch (control.control) {
                // A start launches the helper of the next generation, handed the secrets.
                .start => {
                    var mark = markOfBefore(before, was.id) orelse return null;
                    helper_gen = mark.last_helper_gen + 1;
                    mark.last_helper_gen = helper_gen;
                    c.mark = mark;
                    c.helper_gen = helper_gen;
                    c.holders_restored = was.id;
                },
                // A stop ends what the run held for programs inside.
                .stop => c.run_ended = .{ .computer = was.id, .ports = true },
                // A drop takes its checkpoint first.
                .drop => {
                    c.checkpoint_handed_out = true;
                    save = .{ .checkpoint = ids.make(ids.CheckpointId, before.next.checkpoint), .taken = false };
                },
                .pause, .@"resume" => {},
            }
            c.started = .{ .control = .{ .control = control.control, .computer = was.id, .before = was.state, .helper_gen = helper_gen, .policy_epoch = was.policy_epoch, .save = save } };
            return .{ .op = op };
        },
        // A narrowing is in force from the call on, and a close cancels the pending links; each
        // change of policy takes the next number.
        .network_set_mode => |a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            const narrowing = narrower(was.network_mode, a.mode);
            if (narrowing) {
                c.network_mode = a.mode;
                if (a.mode == .closed) c.run_ended = .{ .computer = a.computer, .ports = false };
            }
            c.policy_epoch = was.policy_epoch + 1;
            c.started = .{ .set_mode = .{ .change = a, .epoch = was.policy_epoch + 1, .narrowing = narrowing } };
            return .{ .op = op };
        },
        // A host that is already allowed stays so, and one that is not stays out: nothing starts.
        .network_allow_host => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            if (holdsHost(was, &a.host)) return .unchanged;
            c.computer = a.computer;
            c.policy_epoch = was.policy_epoch + 1;
            c.started = .{ .allow_host = .{ .change = a.*, .epoch = was.policy_epoch + 1 } };
            return .{ .op = op };
        },
        .network_revoke_host => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            if (!holdsHost(was, &a.host)) return .unchanged;
            c.computer = a.computer;
            c.host_revoked = &a.host;
            c.policy_epoch = was.policy_epoch + 1;
            c.started = .{ .revoke_host = .{ .change = a.*, .epoch = was.policy_epoch + 1, .narrowing = true } };
            return .{ .op = op };
        },
        .secrets_add => |*a| {
            c.secret_added = a;
            return .{ .secret = .{ .secret = ids.make(ids.SecretId, before.next.secret), .name = a.name, .allowed_hosts = a.allowed_hosts } };
        },
        .secrets_attach => |*a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.policy_epoch = was.policy_epoch + 1;
            // Only a computer a helper may run in holds the value from the call on.
            if (mayRun(was.state)) c.holder_added = .{ .secret = a.secret, .computer = a.computer };
            c.started = .{ .attach_secret = .{ .change = a.*, .epoch = was.policy_epoch + 1 } };
            return .{ .attachment = .{ .op = op, .secret = a.secret, .computer = a.computer, .placeholder = api.placeholder(a.secret) } };
        },
        // A detachment is a narrowing: in force from the call on.
        .secrets_detach => |a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.detached = a;
            c.policy_epoch = was.policy_epoch + 1;
            c.started = .{ .detach_secret = .{ .change = a, .epoch = was.policy_epoch + 1, .narrowing = true } };
            return .{ .op = op };
        },
        // Every computer that may hold the secret wipes it.
        .secrets_delete => |a| {
            var holders: @FieldType(core.effects.DeleteSecret, "holders") = .{};
            for (before.holders.constSlice()) |*row| {
                if (row.secret == a.secret) holders.append(row.computer) catch return null;
            }
            c.unattached = a.secret;
            c.started = .{ .delete_secret = .{ .secret = a.secret, .holders = holders } };
            return .{ .op = op };
        },
        .checkpoints_create => |*a| {
            if (rowOf(&before.computers, a.computer) == null) return null;
            const checkpoint = ids.make(ids.CheckpointId, before.next.checkpoint);
            c.computer = a.computer;
            c.hold = .taken;
            c.checkpoint_handed_out = true;
            c.started = .{ .create_checkpoint = .{ .computer = a.computer, .checkpoint = checkpoint, .label = a.label, .trigger = .asked } };
            return .{ .checkpoint = .{ .op = op, .checkpoint = checkpoint } };
        },
        // A restore ends the run, and takes its save first.
        .checkpoints_restore => |a| {
            const was = rowOf(&before.computers, a.computer) orelse return null;
            c.computer = a.computer;
            c.state = .restoring;
            c.hold = .taken;
            c.run_ended = .{ .computer = a.computer, .ports = true };
            c.checkpoint_handed_out = true;
            const save: core.Save = .{ .checkpoint = ids.make(ids.CheckpointId, before.next.checkpoint), .taken = false };
            // Until its save is taken the computer is under the helper it ran under.
            c.started = .{ .restore = .{ .computer = a.computer, .checkpoint = a.checkpoint, .before = was.state, .save = save, .helper_gen = was.helper_gen } };
            return .{ .op = op };
        },
        // A fork takes its source's network mode, and nothing else of it.
        .checkpoints_fork => |*a| {
            const source = rowOf(&before.computers, a.computer) orelse return null;
            const computer = ids.make(ids.ComputerId, before.next.computer);
            c.added = .{ .name = a.name, .network_mode = source.network_mode, .parent_computer = a.computer, .parent_checkpoint = a.checkpoint };
            c.started = .{ .fork = .{ .source = a.computer, .checkpoint = a.checkpoint, .fork = computer, .name = a.name } };
            return .{ .computer = .{ .op = op, .computer = computer } };
        },
        .links_approve => |a| {
            const link = rowOf(&before.links, a.link) orelse return null;
            const open: core.effects.OpenLink = .{ .link = link.id, .computer = link.computer, .url = link.url };
            // A callback takes its own number on your Mac; its link waits until it is bound.
            if (link.callback_port) |callback| {
                const owner = rowOf(&before.computers, link.computer) orelse return null;
                const port: core.effects.OpenPort = .{
                    .port = ids.make(ids.PortId, before.next.port),
                    .computer = link.computer,
                    .guest_port = callback,
                    .host_port = callback,
                    .kind = .oneshot_callback,
                };
                c.port_added = openingPort(port, link.requested_awake_ns +| limits.link_ttl_ns);
                c.started = .{ .bind_callback = .{ .link = open, .port = port, .requested_awake_ns = link.requested_awake_ns, .port_finished = false, .helper_gen = owner.helper_gen } };
                return .{ .link_callback = .{ .op = op, .link = a.link, .port = port.port, .host_port = port.host_port } };
            }
            c.link = .{ .link = a.link, .outcome = .approved, .computer = link.computer };
            c.started = .{ .open_link = open };
            return .{ .link = .{ .op = op, .link = a.link } };
        },
        .links_deny => |a| {
            const link = rowOf(&before.links, a.link) orelse return null;
            c.link = .{ .link = a.link, .outcome = .denied, .computer = link.computer };
            return .{ .link_denied = a.link };
        },
        .ports_open => |a| {
            const owner = rowOf(&before.computers, a.computer) orelse return null;
            const port: core.effects.OpenPort = .{
                .port = ids.make(ids.PortId, before.next.port),
                .computer = a.computer,
                .guest_port = a.guest_port,
                .host_port = lowestFreeHostPort(before.ports.constSlice()),
                .kind = a.kind,
            };
            c.port_added = openingPort(port, before.awake_ns +| limits.link_ttl_ns);
            c.started = .{ .open_port = .{ .port = port, .port_finished = false, .helper_gen = owner.helper_gen } };
            return .{ .port = .{ .op = op, .port = port.port, .host_port = port.host_port } };
        },
        .ports_close => |a| {
            const port = rowOf(&before.ports, a.port) orelse return null;
            c.port_state = .{ .port = a.port, .state = .closing, .computer = port.computer };
            const owner = rowOf(&before.computers, port.computer) orelse return null;
            c.started = .{ .close_port = .{ .port = a.port, .computer = port.computer, .port_finished = false, .helper_gen = owner.helper_gen } };
            return .{ .op = op };
        },
    }
}

fn acceptedCallDoesWhatItAnswers(t: *const Transition, its_case: *bool) ?[]const u8 {
    const r = carriedOut(t) orelse return null;
    const reply = replyOf(t) orelse return null;
    const answered = switch (reply.*) {
        .accepted => |*a| a,
        .refused => return null,
    };
    its_case.* = true;
    var change: Change = .{};
    const decided = acceptedAs(t.before, &r.call, &change) orelse return "a call was accepted that the state before it gives nothing to do";
    if (!same.eql(api.Accepted, answered, &decided)) return "an accepted call answers something else than what its call and the state before it decide";
    return changedAs(t, &change);
}

fn markOfBefore(before: *const Before, computer: ids.ComputerId) ?core.ComputerMark {
    for (before.computer_marks.constSlice()) |*m| {
        if (m.id == computer) return m.*;
    }
    return null;
}

/// The policy numbers of `computer` once its helper answered change `epoch` of `op`, done or
/// not: its mark, and the highest number below which no change is under way or failed.
fn answeredPolicy(before: *const Before, c: *Change, op: *const Operation, computer: ids.ComputerId, epoch: u64, done: bool) void {
    const was = rowOf(&before.computers, computer) orelse return;
    var mark = c.mark orelse (markOfBefore(before, computer) orelse return);
    if (done) {
        mark.done_max = @max(mark.done_max, epoch);
    } else {
        mark.fail(epoch);
    }
    c.computer = computer;
    c.mark = mark;
    var pending_min: ?u64 = null;
    for (before.operations.constSlice()) |*other| {
        if (other.id == op.id) continue;
        const pending: ?u64 = switch (other.work) {
            .set_mode => |w| if (w.change.computer == computer) w.epoch else null,
            .allow_host, .revoke_host => |*w| if (w.change.computer == computer) w.epoch else null,
            .attach_secret => |*w| if (w.change.computer == computer) w.epoch else null,
            .detach_secret => |w| if (w.change.computer == computer) w.epoch else null,
            .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint => null,
            .open_link, .bind_callback, .open_port, .close_port => null,
        };
        if (pending) |e| pending_min = if (pending_min) |p| @min(p, e) else e;
    }
    const reached = mark.confirmed(pending_min);
    const acked = c.acked_epoch orelse was.acked_epoch;
    if (reached > acked) c.acked_epoch = reached;
}

/// Whether a restore's swap of `computer` is out, launching its helper of generation `gen`.
fn swapLaunches(before: *const Before, computer: ids.ComputerId, gen: u32) bool {
    for (before.operations.constSlice()) |*op| switch (op.work) {
        .restore => |w| if (w.computer == computer and w.save.taken and (w.before == .running or w.before == .paused)) return w.helper_gen == gen,
        else => {},
    };
    return false;
}

/// Whether `w`, a restore that ended this way, had a swap that ran, or may have, in a computer
/// that ran.
fn swapRan(w: *const @FieldType(core.Work, "restore"), outcome: moves.Outcome) bool {
    return w.save.taken and outcome != .failed and (w.before == .running or w.before == .paused);
}

/// Whether the helper `op`'s computer is under once `op` ends this way exited while `op` held
/// it: the one a restore's swap that failed leaves, or else the computer's current one.
fn exitedAtEnd(before: *const Before, op: *const Operation, outcome: moves.Outcome) bool {
    const held = op.holds() orelse return false;
    const m = markOfBefore(before, held) orelse return false;
    switch (op.work) {
        .restore => |*w| if (swapRan(w, outcome)) return m.swap_exited,
        else => {},
    }
    return m.helper_exited;
}

/// Whether a computer in `state` is shown with a helper that runs, or may.
fn showsAHelper(state: api.ComputerState) bool {
    return switch (state) {
        .running, .paused, .not_observed => true,
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => false,
    };
}

/// A port whose opening ended and is not to stay open: closed by an operation of its own when it
/// is bound into the helper of generation `helper_gen` while that helper still is, or may be,
/// the computer's, its row gone otherwise.
fn portUnwanted(before: *const Before, c: *Change, port: ids.PortId, computer: ids.ComputerId, helper_gen: u32, port_finished: bool, outcome: core.effects.DriverOutcome) void {
    const bound = switch (outcome) {
        .ok, .gave_up => true,
        .failed => false,
    };
    const its_helper = if (rowOf(&before.computers, computer)) |row| row.helper_gen == helper_gen and mayRun(row.state) else false;
    if (bound and !port_finished and its_helper) {
        c.port_state = .{ .port = port, .state = .closing, .computer = computer };
        c.started = .{ .close_port = .{ .port = port, .computer = computer, .port_finished = false, .helper_gen = helper_gen } };
    } else {
        c.port_closed = .{ .port = port, .computer = computer };
    }
}

/// Whether a helper may run in a computer in `state`: one that must apply a narrowing, and may
/// hold a port bound into it.
fn mayRun(state: api.ComputerState) bool {
    return switch (state) {
        .setting_up, .stopped, .dropping => false,
        .starting, .running, .stopping, .pausing, .paused, .resuming, .restoring, .not_observed => true,
    };
}

/// What the driver's answer to `op` has to change: its next step, or its end. Null when the
/// state before holds no computer the work names.
fn endsAs(before: *const Before, op: *const Operation, outcome: core.effects.DriverOutcome) ?Change {
    const result: core.effects.DriverResult = .{ .effect = op.effect, .op = op.id, .outcome = outcome };
    const moved = outcomeOf(result);
    const done = moved == .done;
    if (goesOn(before, op, moved)) {
        var c: Change = .{};
        var next = op.*;
        next.effect = ids.make(ids.EffectId, before.next.effect);
        switch (next.work) {
            .restore => |*w| {
                w.save.taken = true;
                c.computer = w.computer;
                c.checkpoint = w.save.checkpoint;
                c.checkpoint_taken = true;
                // A computer that ran comes back from the swap under a helper of its own, of a
                // generation never given out; it takes it once the swap ran.
                if (w.before == .running or w.before == .paused) {
                    var mark = markOfBefore(before, w.computer) orelse return null;
                    w.helper_gen = mark.last_helper_gen + 1;
                    mark.last_helper_gen = w.helper_gen;
                    c.mark = mark;
                }
            },
            .control => |*w| if (w.save) |*save| {
                save.taken = true;
                c.computer = w.computer;
                c.checkpoint = save.checkpoint;
                c.checkpoint_taken = true;
            },
            // Asked again once its wait passed.
            .set_mode => |*w| waits(&w.retry, before.awake_ns),
            .revoke_host => |*w| waits(&w.retry, before.awake_ns),
            .detach_secret => |*w| waits(&w.retry, before.awake_ns),
            .delete_secret => |*w| waits(&w.retry, before.awake_ns),
            .bind_callback => |*w| {
                waits(&w.retry, before.awake_ns);
                if (outcome == .gave_up) w.maybe_bound = true;
            },
            .close_port => |*w| waits(&w.retry, before.awake_ns),
            .setup, .fork, .allow_host, .attach_secret => {},
            .create_checkpoint, .open_link, .open_port => {},
        }
        c.went_on = next;
        return c;
    }
    var c: Change = .{ .ended = .{ .op = op.id, .outcome = endedAs(op, result), .computer = op.computer() } };
    // The closes of its computer waiting to be asked again whose helper the end leaves behind
    // end with it.
    c.retires = op.holds();
    // A helper that exited while the operation held its computer: stopped once it ends, when it
    // would be shown with a helper.
    const exited = exitedAtEnd(before, op, moved);
    if (op.holds()) |held| if (markOfBefore(before, held)) |m| {
        if (m.helper_exited or m.swap_exited) {
            var cleared = m;
            cleared.helper_exited = false;
            cleared.swap_exited = false;
            c.mark = cleared;
        }
    };
    const land = struct {
        fn at(gone: bool, to: api.ComputerState) api.ComputerState {
            return if (gone and showsAHelper(to)) .stopped else to;
        }
    }.at;
    switch (op.work) {
        // A computer that was made is stopped; one that was not is gone.
        .setup => |*w| madeOrGone(&c, w.computer, done),
        .fork => |*w| madeOrGone(&c, w.fork, done),
        .control => |w| {
            if (rowOf(&before.computers, w.computer) == null) return null;
            // A drop whose save was not taken drops nothing.
            if (w.save) |save| if (!save.taken) {
                c.checkpoint_failed = save.checkpoint;
            };
            switch (moves.end(w.control, w.before, moved)) {
                .state => |to| {
                    const state = land(exited, to);
                    c.computer = w.computer;
                    c.state = state;
                    c.hold = .released;
                    if (state == .stopped) {
                        c.holders_gone = w.computer;
                        c.run_ended = .{ .computer = w.computer, .ports = true };
                    }
                    // A start's helper read the whole policy it was launched with.
                    if (w.control == .start and done) {
                        var mark = c.mark orelse (markOfBefore(before, w.computer) orelse return null);
                        mark.readWhole(w.policy_epoch);
                        c.mark = mark;
                        const was = rowOf(&before.computers, w.computer) orelse return null;
                        // As far as no change under way or failed holds it below.
                        var pending_min: ?u64 = null;
                        for (before.operations.constSlice()) |*other| {
                            if (other.id == op.id) continue;
                            const pending: ?u64 = switch (other.work) {
                                .set_mode => |p| if (p.change.computer == w.computer) p.epoch else null,
                                .allow_host, .revoke_host => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .attach_secret => |*p| if (p.change.computer == w.computer) p.epoch else null,
                                .detach_secret => |p| if (p.change.computer == w.computer) p.epoch else null,
                                .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint => null,
                                .open_link, .bind_callback, .open_port, .close_port => null,
                            };
                            if (pending) |e| pending_min = if (pending_min) |p| @min(p, e) else e;
                        }
                        const reached = mark.confirmed(pending_min);
                        if (reached > was.acked_epoch) c.acked_epoch = reached;
                    }
                },
                .removed => c.removed = w.computer,
            }
        },
        // Restored or not, the computer is in the state it was in; a swap that gave up leaves it
        // not observed.
        .restore => |w| {
            c.computer = w.computer;
            c.hold = .released;
            const to: api.ComputerState = if (moved == .gave_up and w.save.taken) .not_observed else w.before;
            // A swap that ran, or may have, leaves the computer under the helper it launched.
            if (swapRan(&w, moved)) c.helper_gen = w.helper_gen;
            c.state = land(exited, to);
            // A computer left stopped holds no secret's value, and nothing of its run.
            if (c.state.? == .stopped) {
                c.holders_gone = w.computer;
                c.run_ended = .{ .computer = w.computer, .ports = true };
            }
            if (showsAHelper(c.state.?)) c.holders_restored = w.computer;
            if (!w.save.taken) c.checkpoint_failed = w.save.checkpoint;
            if (done) c.checkpoint = w.checkpoint;
        },
        // A widening is in force once applied; a narrowing was from the call on.
        .set_mode => |w| {
            if (done) if (rowOf(&before.computers, w.change.computer)) |was| {
                if (was.network_mode != w.change.mode) c.network_mode = w.change.mode;
            };
            answeredPolicy(before, &c, op, w.change.computer, w.epoch, done);
        },
        .allow_host => |*w| {
            if (done) c.host_allowed = &w.change.host;
            answeredPolicy(before, &c, op, w.change.computer, w.epoch, done);
        },
        .revoke_host => |*w| answeredPolicy(before, &c, op, w.change.computer, w.epoch, done),
        .attach_secret => |*w| {
            if (done) c.attached = &w.change;
            answeredPolicy(before, &c, op, w.change.computer, w.epoch, done);
        },
        // Only a confirmed detach takes the value out of the computer.
        .detach_secret => |w| {
            if (done) c.holder_removed = .{ .secret = w.change.secret, .computer = w.change.computer };
            answeredPolicy(before, &c, op, w.change.computer, w.epoch, done);
        },
        .delete_secret => |*w| if (done) {
            c.secret_deleted = w.secret;
        },
        // A checkpoint that was made is the one its computer is at; one that was not is
        // remembered as failed.
        .create_checkpoint => |*w| {
            c.computer = w.computer;
            c.hold = .released;
            if (exited) if (rowOf(&before.computers, w.computer)) |was| if (showsAHelper(was.state)) {
                c.state = .stopped;
                c.holders_gone = w.computer;
                c.run_ended = .{ .computer = w.computer, .ports = true };
            };
            if (done) {
                c.checkpoint = w.checkpoint;
                c.checkpoint_taken = true;
                c.checkpoint_label = w.label;
            } else c.checkpoint_failed = w.checkpoint;
        },
        // The link left its table when it was approved.
        .open_link => {},
        // The browser is sent to the link only once its port is bound, while it is wanted; else
        // a link still waiting expires with it, and the port is not kept.
        .bind_callback => |*w| {
            const link = rowOf(&before.links, w.link.link);
            if (done and bindWanted(before, w) and !w.port_finished) {
                c.link = .{ .link = w.link.link, .outcome = .approved, .computer = w.link.computer };
                c.port_state = .{ .port = w.port.port, .state = .open, .computer = w.port.computer };
                c.started = .{ .open_link = w.link };
            } else {
                if (link) |l| c.link = .{ .link = l.id, .outcome = .expired, .computer = l.computer };
                // A bind one of whose tries gave up ends as one that gave up, its port maybe bound.
                const as_ended: core.effects.DriverOutcome = if (endedMoved(op, moved) == .gave_up) .gave_up else outcome;
                portUnwanted(before, &c, w.port.port, w.port.computer, w.helper_gen, w.port_finished, as_ended);
            }
        },
        .open_port => |*w| {
            const same_run = if (rowOf(&before.computers, w.port.computer)) |row| row.helper_gen == w.helper_gen and moves.listens(row.state) else false;
            if (done and same_run and !w.port_finished) {
                c.port_state = .{ .port = w.port.port, .state = .open, .computer = w.port.computer };
            } else portUnwanted(before, &c, w.port.port, w.port.computer, w.helper_gen, w.port_finished, outcome);
        },
        // A port that already forwarded its one response closes all the same, and so does one
        // whose computer no longer listens.
        .close_port => |w| {
            const listening = if (rowOf(&before.computers, w.computer)) |row| row.helper_gen == w.helper_gen and moves.listens(row.state) else false;
            if (done or w.port_finished or !listening) {
                c.port_closed = .{ .port = w.port, .computer = w.computer };
            } else {
                c.port_state = .{ .port = w.port, .state = .open, .computer = w.computer };
            }
        },
    }
    return c;
}

fn madeOrGone(c: *Change, computer: ids.ComputerId, done: bool) void {
    if (done) {
        c.computer = computer;
        c.state = .stopped;
        c.hold = .released;
    } else {
        c.removed = computer;
    }
}

fn operationEndsAsItsWorkSays(t: *const Transition, its_case: *bool) ?[]const u8 {
    const op = answeredOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    its_case.* = true;
    const change = endsAs(t.before, op, result.outcome) orelse return "an operation ended on a computer the state did not hold";
    return changedAs(t, &change);
}

// ---------------------------------------------------------------------------------------------
// Where a control stands in `moves.table`
// ---------------------------------------------------------------------------------------------

/// How a cell of the table was met: the control was refused by it, or it moved the computer and
/// the driver then answered.
pub const Met = enum { refused, done, failed, gave_up };

/// How a computer came to be. Every computer is a peer and the table holds of both alike, so a
/// history meets each cell for a computer of each.
pub const Origin = enum { set_up, forked };

pub fn originOf(c: *const api.ComputerRow) Origin {
    return if (c.parent_computer == null) .set_up else .forked;
}

pub const Cell = struct {
    control: moves.Control,
    origin: Origin,
    state: api.ComputerState,
    met: Met,
};

/// Whether a history can meet `cell`. The core reads the table only for a computer that is not
/// being made or dropped; one in a state it does not stay in is held by an operation, and is
/// refused before the table is read.
pub fn cellCanBeMet(cell: Cell) bool {
    if (!moves.settled(cell.state)) return false;
    return switch (moves.step(cell.control, cell.state)) {
        .refused => switch (cell.met) {
            .refused => true,
            .done, .failed, .gave_up => false,
        },
        .moves => switch (cell.met) {
            .refused => false,
            .done, .failed, .gave_up => true,
        },
    };
}

/// The cell of the table the transition met, when it met one.
pub fn cellMet(t: *const Transition) ?Cell {
    if (carriedOut(t)) |r| {
        const c = controlOf(&r.call) orelse return null;
        const was = rowOf(&t.before.computers, c.computer) orelse return null;
        const reply = replyOf(t) orelse return null;
        const code = refusalOf(reply) orelse return null;
        // As the core does: nothing of the table for a computer being made or dropped.
        if (moves.beingMadeOrDropped(was.state)) return null;
        return switch (moves.step(c.control, was.state)) {
            .refused => |refusal| if (refusal == code) .{ .control = c.control, .origin = originOf(was), .state = was.state, .met = .refused } else null,
            .moves => null,
        };
    }
    const op = endedOperation(t) orelse return null;
    const result = resultOf(t) orelse return null;
    switch (op.work) {
        .control => |w| {
            const was = rowOf(&t.before.computers, w.computer) orelse return null;
            return .{ .control = w.control, .origin = originOf(was), .state = w.before, .met = switch (outcomeOf(result)) {
                .done => .done,
                .failed => .failed,
                .gave_up => .gave_up,
            } };
        },
        .setup, .fork, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => return null,
        .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => return null,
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

/// `checkpoint_work_settles`, once every driver answered done.
pub fn checkpointWorkSettled(state: *const State) ?[]const u8 {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .create_checkpoint => return "a checkpoint is still being made after every driver answered",
        .restore => return "a restore is still under way after every driver answered",
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => {},
        .delete_secret, .open_link, .bind_callback, .open_port, .close_port => {},
    };
    for (state.computers.constSlice()) |*c| switch (c.state) {
        .restoring => return "a computer is still being restored after every driver answered",
        .setting_up, .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .not_observed => {},
    };
    return null;
}

/// What a computer's drivers answered of its policy, as the world keeps it, apart from the
/// core: the highest change applied, the highest a helper read whole when it started, and every
/// change that failed above that one.
pub const ToldPolicy = struct {
    done_max: u64 = 0,
    whole: u64 = 0,
    failed: std.ArrayList(u64) = .empty,

    /// The highest policy number the answers allow to be confirmed: the highest applied below
    /// the first change that failed above the one read whole, and that one at least.
    pub fn confirmed(p: *const ToldPolicy) u64 {
        var limit: u64 = std.math.maxInt(u64);
        for (p.failed.items) |f| {
            if (f > p.whole) limit = @min(limit, f - 1);
        }
        return @max(@min(p.done_max, limit), p.whole);
    }
};

/// `policy_converges`, once every driver answered done: no policy change is under way, and no
/// computer's confirmed policy number is above what its drivers answered allows, `told`, nor
/// below it, unless the core let go of failures it could not keep, and then confirms less.
pub fn policyConverged(state: *const State, told: *const std.AutoHashMapUnmanaged(u64, ToldPolicy)) ?[]const u8 {
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => return "a policy change is still under way after every driver answered",
        .setup, .fork, .control, .restore, .delete_secret, .create_checkpoint => {},
        .open_link, .bind_callback, .open_port, .close_port => {},
    };
    for (state.computers.constSlice()) |*c| {
        const p = told.getPtr(ids.raw(c.id)) orelse continue;
        const allowed = p.confirmed();
        if (c.acked_epoch > allowed) return "a computer's confirmed policy number is above what its drivers answered after every driver answered";
        const mark = rowOf(&state.computer_marks, c.id) orelse return "a computer has no mark";
        if (mark.failed_beyond == null and c.acked_epoch < allowed) return "a computer's confirmed policy number is short of what its drivers answered after every driver answered";
    }
    return null;
}

/// Whether the browser may still be sent to the link `w` binds a port for: the link waits, its
/// time has not passed, and the run that asked goes on, not closed.
pub fn signInWanted(state: *const State, w: *const core.Binding) bool {
    if (state.awake_ns >= w.requested_awake_ns +| limits.link_ttl_ns) return false;
    if (rowOf(&state.links, w.link.link) == null) return false;
    const c = rowOf(&state.computers, w.port.computer) orelse return false;
    if (c.helper_gen != w.helper_gen or !moves.listens(c.state) or w.port_finished) return false;
    return switch (c.network_mode) {
        .closed => false,
        .open, .limited => true,
    };
}

/// The links whose callback port is being bound while they are wanted.
pub const Wanted = api.List(ids.LinkId, limits.operations);

pub fn wantedSignIns(state: *const State) Wanted {
    var out: Wanted = .{};
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .bind_callback => |*w| if (signInWanted(state, w)) out.appendAssumeCapacity(w.link.link),
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .open_port, .close_port => {},
    };
    return out;
}

/// `a_fault_free_sign_in_completes`: each link of `wanted` was approved among the events after
/// `after`, and none is pending.
pub fn signInsCompleted(state: *const State, wanted: *const Wanted, after: u64) ?[]const u8 {
    for (wanted.constSlice()) |link| {
        if (rowOf(&state.links, link) != null) return "a link whose port was bound while it was wanted is still pending";
        var approved = false;
        var seq = after + 1;
        while (seq <= state.ring.last) : (seq += 1) {
            const record = state.ring.get(seq) orelse continue;
            switch (record.event) {
                .link_resolved => |r| if (r.link == link) switch (r.outcome) {
                    .approved => approved = true,
                    else => {},
                },
                else => {},
            }
        }
        if (!approved) return "a link whose port was bound while it was wanted never sent the browser to it";
    }
    return null;
}

/// `ports_end_once_their_time_passed`, once the clock ticked as often as the core asked: no
/// one-shot port whose time passed by `now`, the clock outside the engine, is still open.
pub fn portsEnded(state: *const State, now: u64) ?[]const u8 {
    for (state.ports.constSlice()) |*p| {
        switch (p.kind) {
            .forward => continue,
            .oneshot_callback => {},
        }
        switch (p.state) {
            .open => if (p.expires_awake_ns <= now) return "a one-shot port whose time passed is still open",
            .opening, .closing => {},
        }
    }
    return null;
}

/// `dead_helper_never_shown_alive`, once every driver answered: a computer whose helper, the
/// one its drivers last launched in it, was seen gone is not shown with one.
pub fn deadHelperGone(state: *const State, computer: ids.ComputerId) ?[]const u8 {
    const c = rowOf(&state.computers, computer) orelse return null;
    return switch (c.state) {
        .running, .paused, .not_observed => "a computer whose helper exited is shown with one after every driver answered",
        .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring => null,
    };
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
    computer_removed,
    checkpoint_names_another_parent,
    port_of_a_dropped_computer_stays,
    attachment_of_a_deleted_secret_stays,
    link_resolved_and_still_pending,
    port_changed_its_number,
    failure_of_another_layer,
    refused_as_under_way_on_an_idle_computer,
    unchanged_answered_to_a_change,
    deleted_secret_left_behind,
    failed_checkpoint_forgotten,
    second_computer_refused,
    narrowing_undone,
    stale_exit_heard,
    dead_helper_shown_running,
    holder_left_out_of_delete,
    deleting_secret_still_attached,
    dead_helper_running_after_its_operation,
    swap_before_save,
    restored_elsewhere,
    fork_of_a_source_being_restored,
    grandchild_of_a_fork_being_made,
    failed_checkpoint_read_back,
    // Planted in the loop around the core.
    event_not_delivered,
    client_shown_half_an_input,
    saved_byte_changed,
    replay_dropped_a_slot,
    malformed_input_let_through,
    malformed_input_refused_as_another,
    refused_input_changed_the_state,
    view_differs_from_the_state,
    driver_never_answers,
    clock_stands_still,
    client_stops_reading,
    clock_never_read,
    policy_never_answered,
    bind_never_answered,
    checkpoint_never_answered,
    checkpoint_driver_fails,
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
        .computer_removed, .second_computer_refused => .computers_are_peers,
        .narrowing_undone => .narrowing_not_rolled_back,
        .stale_exit_heard => .stale_answer_ignored,
        .dead_helper_shown_running => .dead_helper_never_shown_alive,
        .holder_left_out_of_delete, .deleting_secret_still_attached => .delete_converges,
        .dead_helper_running_after_its_operation => .dead_helper_never_shown_alive,
        .swap_before_save => .restore_swaps_only_after_its_save,
        .restored_elsewhere => .restored_disk_is_the_checkpoint,
        .fork_of_a_source_being_restored => .fork_holds_its_source,
        .grandchild_of_a_fork_being_made => .grandchild_holds_its_source,
        .failed_checkpoint_read_back => .checkpoints_read_back_as_taken,
        .checkpoint_names_another_parent, .failed_checkpoint_forgotten => .checkpoints_keep_their_lineage,
        .port_of_a_dropped_computer_stays => .ports_are_unique_and_none_leaks,
        .attachment_of_a_deleted_secret_stays => .secrets_and_attachments_hold_together,
        .link_resolved_and_still_pending => .links_resolve_once,
        .port_changed_its_number => .rows_keep_their_identity,
        .failure_of_another_layer => .failures_are_the_ones_classed,
        .refused_as_under_way_on_an_idle_computer => .call_is_refused_for_a_reason_that_holds,
        .unchanged_answered_to_a_change => .accepted_call_does_what_it_answers,
        .deleted_secret_left_behind => .operation_ends_as_its_work_says,
        .event_not_delivered => .client_follows_every_event,
        .client_shown_half_an_input, .core_ring_skips_seq_check, .core_history_not_checked => .app_shows_only_real_states,
        .saved_byte_changed => .saved_state_round_trips,
        .replay_dropped_a_slot, .core_replay_drops_last_slot => .restart_rebuilds_the_same_state,
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => .refused_input_never_reaches_the_core,
        .view_differs_from_the_state => .read_agrees_with_state,
        .driver_never_answers => .operations_end_once_drivers_answer,
        .clock_stands_still => .links_resolve_once_their_time_passed,
        .client_stops_reading => .clients_catch_up,
        .clock_never_read => .ports_end_once_their_time_passed,
        .policy_never_answered => .policy_converges,
        .bind_never_answered => .a_fault_free_sign_in_completes,
        .checkpoint_never_answered => .checkpoint_work_settles,
        .checkpoint_driver_fails => .operations_succeed_without_faults,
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
        .computer_removed => state.computers.len = 0,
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
                    .operation_started, .operation_finished, .computer_epochs => {},
                }
            }
        },
        // The port the dropped fork had while it ran.
        .port_of_a_dropped_computer_stays => state.ports.appendAssumeCapacity(.{
            .id = ids.make(ids.PortId, 1),
            .computer = b.before.computers.items[1].id,
            .guest_port = 3000,
            .host_port = limits.host_port_first,
            .kind = .oneshot_callback,
            .state = .open,
            .expires_awake_ns = limits.link_ttl_ns,
        }),
        .attachment_of_a_deleted_secret_stays => state.attachments.appendAssumeCapacity(b.before.attachments.items[0]),
        .link_resolved_and_still_pending => state.links.appendAssumeCapacity(b.before.links.items[0]),
        .port_changed_its_number => state.ports.items[0].guest_port += 1,
        .failure_of_another_layer => b.out.answer = .{ .reply = .{ .refused = .unauthenticated } },
        // The computer is stopped, and nothing is under way on it.
        .refused_as_under_way_on_an_idle_computer => answerAs(b, .{ .refused = .operation_under_way }),
        // The call started a change of the computer's mode.
        .unchanged_answered_to_a_change => answerAs(b, .{ .accepted = .unchanged }),
        // Its driver deleted the secret, and the state still holds it.
        .deleted_secret_left_behind => state.secrets.appendAssumeCapacity(b.before.secrets.items[0]),
        // The second failure is remembered. The first no longer is: a checkpoint that was made,
        // and that the computer has left, is remembered in its place.
        .failed_checkpoint_forgotten => state.failed_checkpoints.items[0] = ids.make(ids.CheckpointId, 2),
        // The second computer is refused as if its name were taken.
        .second_computer_refused => answerAs(b, .{ .refused = .invalid_input }),
        // The host revoked comes back with no driver applying anything.
        .narrowing_undone => state.computers.items[0].hosts.appendAssumeCapacity(api.Host.init("pypi.org") catch unreachable),
        .stale_exit_heard => b.out.changed = true,
        .dead_helper_shown_running => state.computers.items[0].state = .running,
        .holder_left_out_of_delete => state.operations.items[state.operations.len - 1].work.delete_secret.holders.len = 0,
        // The secret being deleted keeps its attachment, and a helper launched would be handed it.
        .deleting_secret_still_attached => state.attachments.appendAssumeCapacity(b.before.attachments.items[0]),
        // The checkpoint that held the computer ends, and the computer is shown running.
        .dead_helper_running_after_its_operation => state.computers.items[0].state = .running,
        // The swap is asked with the save.
        .swap_before_save => {
            const op = &state.operations.items[state.operations.len - 1];
            const w = op.work.restore;
            b.out.effects.items[0].effect = .{ .restore_checkpoint = .{ .computer = w.computer, .checkpoint = w.checkpoint, .save = w.save.checkpoint, .helper_gen = w.helper_gen } };
        },
        .restored_elsewhere => state.computers.items[0].last_checkpoint = ids.make(ids.CheckpointId, 2),
        .fork_of_a_source_being_restored, .grandchild_of_a_fork_being_made => answerAs(b, .{ .accepted = .{ .computer = .{ .op = ids.make(ids.OperationId, 99), .computer = ids.make(ids.ComputerId, 99) } } }),
        .failed_checkpoint_read_back => state.computers.items[0].last_checkpoint = state.failed_checkpoints.items[state.failed_checkpoints.len - 1],
        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => {},
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => {},
        .view_differs_from_the_state, .driver_never_answers, .clock_stands_still => {},
        .client_stops_reading, .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => {},
        .core_history_not_checked, .core_replay_drops_last_slot => {},
        .clock_never_read, .policy_never_answered, .bind_never_answered, .checkpoint_never_answered, .checkpoint_driver_fails => {},
    }
}

/// Makes `reply` the answer to the call that is the last input of `b`, the way a core that gave
/// it would: the reply, what the call's session keeps of it, and the failure `call_refused`
/// tells. Nothing but the answer itself is then wrong.
pub fn answerAs(b: *Bench, reply: api.Reply) void {
    b.out.answer = .{ .reply = reply };
    for (b.state.sessions.slice()) |*session| {
        if (session.id != b.session) continue;
        if (session.last) |*last| last.reply = reply;
    }
    const code = refusalOf(&reply) orelse return;
    const range = b.out.events orelse return;
    var seq = range.first;
    while (seq <= range.last) : (seq += 1) {
        const slot = &b.state.ring.slots[@intCast(seq % core.events.capacity)];
        switch (slot.event) {
            .call_refused => |*e| e.code = code,
            .session_registered, .session_evicted, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint => {},
            .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached => {},
            .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed => {},
            .operation_started, .operation_finished, .computer_epochs => {},
        }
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
        .control_left_its_computer_in_place, .computer_removed, .checkpoint_names_another_parent => .transition,
        .port_of_a_dropped_computer_stays, .attachment_of_a_deleted_secret_stays, .link_resolved_and_still_pending => .transition,
        .port_changed_its_number, .failure_of_another_layer => .transition,
        .refused_as_under_way_on_an_idle_computer, .unchanged_answered_to_a_change, .deleted_secret_left_behind => .transition,
        .failed_checkpoint_forgotten, .second_computer_refused => .transition,
        .narrowing_undone => .transition,
        .stale_exit_heard => .transition,
        .dead_helper_shown_running => .transition,
        .holder_left_out_of_delete, .deleting_secret_still_attached => .transition,
        .dead_helper_running_after_its_operation => .transition,
        .swap_before_save => .transition,
        .restored_elsewhere => .transition,
        .fork_of_a_source_being_restored => .transition,
        .grandchild_of_a_fork_being_made => .transition,
        .failed_checkpoint_read_back => .transition,

        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => .loop,
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => .loop,
        .view_differs_from_the_state, .driver_never_answers, .clock_stands_still, .client_stops_reading => .loop,
        .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => .core,
        .core_history_not_checked, .core_replay_drops_last_slot => .core,
        .clock_never_read, .policy_never_answered, .bind_never_answered, .checkpoint_never_answered, .checkpoint_driver_fails => .loop,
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
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
        },
        .computer_removed => {
            _ = try setUp(b, name);
            try b.tick(1000);
        },
        .checkpoint_names_another_parent => {
            const computer = try setUp(b, name);
            for (0..2) |_| {
                _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
                try b.drive(.ok);
            }
        },
        .port_of_a_dropped_computer_stays => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
            try b.drive(.ok);
            const fork_name = api.ComputerName.init("fork") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = ids.make(ids.CheckpointId, 1), .name = fork_name } });
            const fork = b.state.computers.items[1].id;
            try b.drive(.ok);
            // The fork ran with a port, was stopped, and is dropped: its save, then its drop.
            _ = try b.call(.{ .computers_start = .{ .computer = fork } });
            try b.drive(.ok);
            _ = try b.call(.{ .ports_open = .{ .computer = fork, .guest_port = 3000, .kind = .oneshot_callback } });
            try b.drive(.ok);
            _ = try b.call(.{ .computers_stop = .{ .computer = fork } });
            try b.drive(.ok);
            _ = try b.call(.{ .computers_drop = .{ .computer = fork } });
            try b.drive(.ok);
            try b.drive(.ok);
        },
        .attachment_of_a_deleted_secret_stays, .deleted_secret_left_behind => {
            const computer = try setUp(b, name);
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
            _ = try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env_var } });
            try b.drive(.ok);
            _ = try b.call(.{ .secrets_delete = .{ .secret = secret } });
            try b.drive(.ok);
        },
        .link_resolved_and_still_pending => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            const url = api.Url.init("https://example.com/auth") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            try b.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = 1, .url = url } });
            _ = try b.call(.{ .links_deny = .{ .link = b.state.links.items[0].id } });
        },
        .port_changed_its_number => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .ports_open = .{ .computer = computer, .guest_port = 3000, .kind = .oneshot_callback } });
            try b.drive(.ok);
        },
        // A stop of a computer that is stopped: the table refuses it.
        .refused_as_under_way_on_an_idle_computer => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_stop = .{ .computer = computer } });
        },
        .unchanged_answered_to_a_change => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .network_set_mode = .{ .computer = computer, .mode = .open } });
        },
        // The first checkpoint of the computer fails, its second and its third are made, its fourth
        // fails.
        .failed_checkpoint_forgotten => {
            const computer = try setUp(b, name);
            for ([_]core.effects.DriverOutcome{ .{ .failed = .disk_too_small }, .ok, .ok, .{ .failed = .disk_too_small } }) |outcome| {
                _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
                try b.drive(outcome);
            }
        },
        // A second computer set up beside the first, under a name of its own.
        .second_computer_refused => {
            _ = try setUp(b, name);
            const second = api.ComputerName.init("second") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .computers_setup = .{ .name = second, .network_mode = .limited } });
        },
        .narrowing_undone => {
            const computer = try setUp(b, name);
            const host = api.Host.init("pypi.org") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } });
            try b.drive(.ok);
            _ = try b.call(.{ .network_revoke_host = .{ .computer = computer, .host = host } });
        },
        // An exit of the helper before the one a start launched.
        .stale_exit_heard, .dead_helper_shown_running => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            const gen: u32 = if (fault == .stale_exit_heard) 0 else 1;
            try b.observe(.{ .computer_exited = .{ .computer = computer, .helper_gen = gen } });
        },
        .dead_helper_running_after_its_operation => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
            try b.observe(.{ .computer_exited = .{ .computer = computer, .helper_gen = 1 } });
            try b.drive(.ok);
        },
        .holder_left_out_of_delete, .deleting_secret_still_attached => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .computers_start = .{ .computer = computer } });
            try b.drive(.ok);
            const secret = try reachSecret(b);
            const env = api.EnvVar.init("TOKEN") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            _ = try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env } });
            try b.drive(.ok);
            _ = try b.call(.{ .secrets_delete = .{ .secret = secret } });
        },
        .swap_before_save, .restored_elsewhere => {
            const computer = try setUp(b, name);
            const first = try reachCheckpoint(b, computer);
            _ = try reachCheckpoint(b, computer);
            _ = try b.call(.{ .checkpoints_restore = .{ .computer = computer, .checkpoint = first } });
            if (fault == .restored_elsewhere) {
                try b.drive(.ok);
                try b.drive(.ok);
            }
        },
        .fork_of_a_source_being_restored, .grandchild_of_a_fork_being_made => {
            const computer = try setUp(b, name);
            const checkpoint = try reachCheckpoint(b, computer);
            const fork_name = api.ComputerName.init("fork") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            const grand = api.ComputerName.init("grand") catch |err| switch (err) {
                error.TooLong => return error.InvalidInput,
            };
            if (fault == .fork_of_a_source_being_restored) {
                _ = try b.call(.{ .checkpoints_restore = .{ .computer = computer, .checkpoint = checkpoint } });
                _ = try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = fork_name } });
            } else {
                _ = try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = fork_name } });
                const fork = b.state.computers.items[b.state.computers.len - 1].id;
                _ = try b.call(.{ .checkpoints_fork = .{ .computer = fork, .checkpoint = checkpoint, .name = grand } });
            }
        },
        .failed_checkpoint_read_back => {
            const computer = try setUp(b, name);
            _ = try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } });
            try b.drive(.{ .failed = .disk_too_small });
        },
        .event_not_delivered, .client_shown_half_an_input, .saved_byte_changed, .replay_dropped_a_slot => {},
        .malformed_input_let_through, .malformed_input_refused_as_another, .refused_input_changed_the_state => {},
        .view_differs_from_the_state, .driver_never_answers, .clock_stands_still => {},
        .client_stops_reading, .core_repeat_runs_again, .core_content_differs_ignored, .core_ring_skips_seq_check => {},
        .core_history_not_checked, .core_replay_drops_last_slot => {},
        .clock_never_read, .policy_never_answered, .bind_never_answered, .checkpoint_never_answered, .checkpoint_driver_fails => {},
    }
}

/// Sets a computer up and lets its driver finish: it is stopped. It is the first computer.
/// The reply of a call `reachFor` needs accepted; a refusal is invalid input.
fn reachAccepted(reply: api.Reply) Bench.Error!api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => error.InvalidInput,
    };
}

/// Takes a checkpoint of `computer` and lets its driver make it, for `reachFor`.
fn reachCheckpoint(b: *Bench, computer: ids.ComputerId) Bench.Error!ids.CheckpointId {
    const made = try reachAccepted(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }));
    try b.drive(.ok);
    return made.checkpoint.checkpoint;
}

/// Adds a secret that one host may be sent, for `reachFor`.
fn reachSecret(b: *Bench) Bench.Error!ids.SecretId {
    var hosts: api.SecretHosts = .{};
    hosts.appendAssumeCapacity(api.Host.init("pypi.org") catch return error.InvalidInput);
    const name = api.SecretName.init("token") catch return error.InvalidInput;
    const added = try reachAccepted(try b.call(.{ .secrets_add = .{ .name = name, .allowed_hosts = hosts, .value_digest = @splat(0) } }));
    return added.secret.secret;
}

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
    try testing.expectEqual(@as(usize, 32), caught);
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

const WorkKind = std.meta.Tag(core.Work);
const CallKind = std.meta.Tag(input.Call);

fn acceptedOf(reply: api.Reply) !api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => error.TestUnexpectedResult,
    };
}

/// Takes a checkpoint of `computer` and lets its driver make it.
fn checkpointOf(b: *Bench, computer: ids.ComputerId) !ids.CheckpointId {
    const made = try acceptedOf(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }));
    try b.drive(.ok);
    return made.checkpoint.checkpoint;
}

/// Adds a secret that one host may be sent.
fn secretOf(b: *Bench) !ids.SecretId {
    var hosts: api.SecretHosts = .{};
    hosts.appendAssumeCapacity(try api.Host.init("pypi.org"));
    const added = try acceptedOf(try b.call(.{ .secrets_add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value_digest = @splat(0) } }));
    return added.secret.secret;
}

/// A link a computer asks to open, with a callback or without. A computer that does not run is
/// started first: only one that runs asks.
fn linkOf(b: *Bench, computer: ids.ComputerId, callback_port: ?u16) !ids.LinkId {
    const row = rowOf(&b.state.computers, computer) orelse return error.TestUnexpectedResult;
    if (row.state == .stopped) {
        _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
        try b.drive(.ok);
    }
    const helper_gen = (rowOf(&b.state.computers, computer) orelse return error.TestUnexpectedResult).helper_gen;
    var buf: [128]u8 = undefined;
    const url = if (callback_port) |port|
        try std.fmt.bufPrint(&buf, "https://example.com/auth?redirect_uri=http://localhost:{d}/cb", .{port})
    else
        "https://example.com/auth";
    try b.observe(.{ .link_requested = .{ .computer = computer, .helper_gen = helper_gen, .url = try api.Url.init(url) } });
    return b.state.links.items[b.state.links.len - 1].id;
}

/// Runs a short history on `b` whose last input starts an operation of `work`. The computer set up
/// first is the one it works on. A work added to the core does not compile until it has its
/// history here.
/// A computer set up and started: a port forwards only into a computer that runs.
fn running(b: *Bench, name: api.ComputerName) !ids.ComputerId {
    const computer = try setUp(b, name);
    _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
    try b.drive(.ok);
    return computer;
}

fn startWork(b: *Bench, work: WorkKind) !void {
    const name = try api.ComputerName.init("main");
    const host = try api.Host.init("pypi.org");
    const env_var = try api.EnvVar.init("TOKEN");
    const started: api.Reply = switch (work) {
        .setup => try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } }),
        .fork => blk: {
            const computer = try setUp(b, name);
            const checkpoint = try checkpointOf(b, computer);
            break :blk try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = try api.ComputerName.init("fork") } });
        },
        .control => try b.call(.{ .computers_start = .{ .computer = try setUp(b, name) } }),
        // The computer is at its second checkpoint, and goes back to its first: its save is
        // taken, and its swap is what is answered next.
        .restore => blk: {
            const computer = try setUp(b, name);
            const first = try checkpointOf(b, computer);
            _ = try checkpointOf(b, computer);
            const reply = try b.call(.{ .checkpoints_restore = .{ .computer = computer, .checkpoint = first } });
            try b.drive(.ok);
            break :blk reply;
        },
        .set_mode => try b.call(.{ .network_set_mode = .{ .computer = try setUp(b, name), .mode = .open } }),
        .allow_host => try b.call(.{ .network_allow_host = .{ .computer = try setUp(b, name), .host = host } }),
        // A narrowing is asked again only of a computer a helper runs in.
        .revoke_host => blk: {
            const computer = try running(b, name);
            _ = try acceptedOf(try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } }));
            try b.drive(.ok);
            break :blk try b.call(.{ .network_revoke_host = .{ .computer = computer, .host = host } });
        },
        .attach_secret, .detach_secret, .delete_secret => blk: {
            const computer = switch (work) {
                .detach_secret => try running(b, name),
                else => try setUp(b, name),
            };
            const secret = try secretOf(b);
            const attach: input.Call = .{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env_var } };
            switch (work) {
                .attach_secret => break :blk try b.call(attach),
                .detach_secret, .delete_secret => {},
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .create_checkpoint => return error.TestUnexpectedResult,
                .open_link, .bind_callback, .open_port, .close_port => return error.TestUnexpectedResult,
            }
            _ = try acceptedOf(try b.call(attach));
            try b.drive(.ok);
            break :blk switch (work) {
                .detach_secret => try b.call(.{ .secrets_detach = .{ .secret = secret, .computer = computer } }),
                .delete_secret => try b.call(.{ .secrets_delete = .{ .secret = secret } }),
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => return error.TestUnexpectedResult,
                .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => return error.TestUnexpectedResult,
            };
        },
        .create_checkpoint => try b.call(.{ .checkpoints_create = .{ .computer = try setUp(b, name), .label = null } }),
        .open_link => blk: {
            const computer = try setUp(b, name);
            break :blk try b.call(.{ .links_approve = .{ .link = try linkOf(b, computer, null) } });
        },
        // Its link's time then passes: a bind that fails is not tried again.
        .bind_callback => blk: {
            const computer = try setUp(b, name);
            const reply = try b.call(.{ .links_approve = .{ .link = try linkOf(b, computer, 8085) } });
            try b.tick(b.state.awake_ns + limits.link_ttl_ns);
            break :blk reply;
        },
        .open_port => try b.call(.{ .ports_open = .{ .computer = try running(b, name), .guest_port = 3000, .kind = .oneshot_callback } }),
        .close_port => blk: {
            const computer = try running(b, name);
            const opened = try acceptedOf(try b.call(.{ .ports_open = .{ .computer = computer, .guest_port = 3000, .kind = .oneshot_callback } }));
            try b.drive(.ok);
            break :blk try b.call(.{ .ports_close = .{ .port = opened.port.port } });
        },
    };
    _ = try acceptedOf(started);
    try testing.expectEqual(work, std.meta.activeTag(b.state.operations.items[b.state.operations.len - 1].work));
}

/// The part of the state that differs between an operation of `work` done and the same one
/// failed, as `changedAs` reads the state: the first it reads that is not the same.
fn doneDiffersIn(work: WorkKind) std.meta.FieldEnum(Before) {
    return switch (work) {
        // A change of policy done is confirmed on its computer's row.
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .create_checkpoint => .computers,
        .attach_secret => .computers,
        // A narrowing or a deletion that fails is asked again, with an effect of its own.
        .revoke_host, .detach_secret, .delete_secret => .next,
        // A bind done once its link's time passed is closed by an operation of its own.
        .bind_callback => .next,
        .open_port, .close_port => .ports,
        // An opened link leaves nothing in the state: only its event says how it ended.
        .open_link => .last_event,
    };
}

/// Fails unless a law said exactly `expected` of a transition a fault was planted in.
fn expectDetail(expected: []const u8, said: ?[]const u8) !void {
    const detail = said orelse {
        std.debug.print("planted, and not caught: {s}\n", .{expected});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqualStrings(expected, detail);
}

fn printBroken(what: []const u8, name: []const u8, violation: ?Violation) void {
    const v = violation orelse return;
    std.debug.print("{s} {s}: {s}: {s}\n", .{ what, name, @tagName(v.law), v.detail });
}

test "every work ends as it says, done and failed, and the state the other answer leaves is caught" {
    const gpa = testing.allocator;
    const answers = [_]core.effects.DriverOutcome{ .ok, .{ .failed = .failed } };
    var ended: usize = 0;
    for (std.enums.values(WorkKind)) |work| {
        for (answers, 0..) |answer, i| {
            var b = try Bench.init(gpa);
            defer b.deinit();
            try startWork(&b, work);
            try b.drive(answer);
            printBroken("the end of", @tagName(work), b.check());
            try testing.expect(b.check() == null);
            const law: Law = .operation_ends_as_its_work_says;
            try testing.expect(speaksOf(law, &b.transition()));

            // Planted: the driver answered one way, and the state is the one its other answer
            // leaves. Done, with nothing done; failed, with the work carried out all the same.
            var other = try Bench.init(gpa);
            defer other.deinit();
            try startWork(&other, work);
            try other.drive(answers[1 - i]);
            const planted: Transition = .{ .before = b.before, .after = other.state, .input = b.body, .out = &b.out };
            const differs = doneDiffersIn(work);
            const expected: []const u8 = switch (differs) {
                inline else => |field| notAs(field),
            };
            const detail = holds(law, &planted) orelse {
                std.debug.print("planted {s}, answered {s}: the other answer's state is not caught\n", .{ @tagName(work), @tagName(answer) });
                return error.TestUnexpectedResult;
            };
            try testing.expectEqualStrings(expected, detail);

            // Planted: the state is right, and an event that says what was done names another
            // operation. A deletion asked again tells nothing.
            ended += 1;
            const range = b.out.events orelse continue;
            // The operation's end is its last event, or the one before what it leads to.
            var seq = range.last;
            while (b.state.ring.slots[@intCast(seq % core.events.capacity)].event != .operation_finished) seq -= 1;
            const slot = &b.state.ring.slots[@intCast(seq % core.events.capacity)];
            slot.event.operation_finished.op = ids.make(ids.OperationId, ids.raw(slot.event.operation_finished.op) + 1);
            try expectDetail(notAs(.last_event), holds(law, &b.transition()));
        }
    }
    try testing.expectEqual(@as(usize, 30), ended);
}

/// Runs a short history on `b` after which `kind` is accepted, and gives the call. `second`
/// asks for the other way the call is accepted, when it has one; null when it has none. A call
/// added to the core does not compile until it has its history here.
fn acceptedCall(b: *Bench, kind: CallKind, second: bool) !?input.Call {
    const name = try api.ComputerName.init("main");
    const host = try api.Host.init("pypi.org");
    const env_var = try api.EnvVar.init("TOKEN");
    switch (kind) {
        .computers_setup => return if (second) null else .{ .computers_setup = .{ .name = name, .network_mode = .limited } },
        .secrets_add => {
            if (second) return null;
            var hosts: api.SecretHosts = .{};
            hosts.appendAssumeCapacity(host);
            return .{ .secrets_add = .{ .name = try api.SecretName.init("token"), .allowed_hosts = hosts, .value_digest = @splat(0) } };
        },
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop, .network_set_mode => {},
        .network_allow_host, .network_revoke_host, .secrets_attach, .secrets_detach, .secrets_delete, .checkpoints_create => {},
        .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny, .ports_open, .ports_close => {},
    }
    const computer = try setUp(b, name);
    switch (kind) {
        // A host that is allowed already, and one that is not: nothing to do.
        .network_allow_host => {
            if (second) {
                _ = try acceptedOf(try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } }));
                try b.drive(.ok);
            }
            return .{ .network_allow_host = .{ .computer = computer, .host = host } };
        },
        .network_revoke_host => {
            if (!second) {
                _ = try acceptedOf(try b.call(.{ .network_allow_host = .{ .computer = computer, .host = host } }));
                try b.drive(.ok);
            }
            return .{ .network_revoke_host = .{ .computer = computer, .host = host } };
        },
        // A link with a callback, and one without.
        .links_approve => return .{ .links_approve = .{ .link = try linkOf(b, computer, if (second) 8085 else null) } },
        .computers_setup, .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
        .network_set_mode, .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete, .checkpoints_create => {},
        .checkpoints_restore, .checkpoints_fork, .links_deny, .ports_open, .ports_close => {},
    }
    if (second) return null;
    switch (kind) {
        .computers_start => return .{ .computers_start = .{ .computer = computer } },
        .computers_stop, .computers_pause, .computers_resume => {
            _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            switch (kind) {
                .computers_stop => return .{ .computers_stop = .{ .computer = computer } },
                .computers_pause => return .{ .computers_pause = .{ .computer = computer } },
                .computers_resume => {},
                .computers_setup, .computers_start, .computers_drop, .network_set_mode, .network_allow_host => return error.TestUnexpectedResult,
                .network_revoke_host, .secrets_add, .secrets_attach, .secrets_detach, .secrets_delete => return error.TestUnexpectedResult,
                .checkpoints_create, .checkpoints_restore, .checkpoints_fork, .links_approve, .links_deny => return error.TestUnexpectedResult,
                .ports_open, .ports_close => return error.TestUnexpectedResult,
            }
            _ = try acceptedOf(try b.call(.{ .computers_pause = .{ .computer = computer } }));
            try b.drive(.ok);
            return .{ .computers_resume = .{ .computer = computer } };
        },
        // A fork, stopped once it is made.
        .computers_drop => {
            const checkpoint = try checkpointOf(b, computer);
            const made = try acceptedOf(try b.call(.{ .checkpoints_fork = .{ .computer = computer, .checkpoint = checkpoint, .name = try api.ComputerName.init("fork") } }));
            try b.drive(.ok);
            return .{ .computers_drop = .{ .computer = made.computer.computer } };
        },
        .network_set_mode => return .{ .network_set_mode = .{ .computer = computer, .mode = .open } },
        .secrets_attach => return .{ .secrets_attach = .{ .secret = try secretOf(b), .computer = computer, .env_var = env_var } },
        .secrets_detach => {
            const secret = try secretOf(b);
            _ = try acceptedOf(try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = env_var } }));
            try b.drive(.ok);
            return .{ .secrets_detach = .{ .secret = secret, .computer = computer } };
        },
        .secrets_delete => return .{ .secrets_delete = .{ .secret = try secretOf(b) } },
        .checkpoints_create => return .{ .checkpoints_create = .{ .computer = computer, .label = null } },
        .checkpoints_restore => return .{ .checkpoints_restore = .{ .computer = computer, .checkpoint = try checkpointOf(b, computer) } },
        .checkpoints_fork => return .{ .checkpoints_fork = .{ .computer = computer, .checkpoint = try checkpointOf(b, computer), .name = try api.ComputerName.init("fork") } },
        .links_deny => return .{ .links_deny = .{ .link = try linkOf(b, computer, null) } },
        // A port forwards only into a computer that runs.
        .ports_open, .ports_close => {
            _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
            try b.drive(.ok);
            if (kind == .ports_open) return .{ .ports_open = .{ .computer = computer, .guest_port = 3000, .kind = .oneshot_callback } };
            const opened = try acceptedOf(try b.call(.{ .ports_open = .{ .computer = computer, .guest_port = 3000, .kind = .oneshot_callback } }));
            try b.drive(.ok);
            return .{ .ports_close = .{ .port = opened.port.port } };
        },
        .computers_setup, .network_allow_host, .network_revoke_host, .secrets_add, .links_approve => return error.TestUnexpectedResult,
    }
}

/// Another answer of the same kind than `accepted`: one id or number of it is another. A way to
/// accept a call added to the protocol does not compile until it has its other answer here.
fn anotherAnswer(accepted: api.Accepted) api.Accepted {
    return switch (accepted) {
        .unchanged => .{ .op = ids.make(ids.OperationId, 1) },
        .op => |op| .{ .op = ids.make(ids.OperationId, ids.raw(op) + 1) },
        .computer => |a| .{ .computer = .{ .op = a.op, .computer = ids.make(ids.ComputerId, ids.raw(a.computer) + 1) } },
        .secret => |a| .{ .secret = .{ .secret = ids.make(ids.SecretId, ids.raw(a.secret) + 1), .name = a.name, .allowed_hosts = a.allowed_hosts } },
        .attachment => |a| .{ .attachment = .{ .op = a.op, .secret = a.secret, .computer = a.computer, .placeholder = api.placeholder(ids.make(ids.SecretId, ids.raw(a.secret) + 1)) } },
        .checkpoint => |a| .{ .checkpoint = .{ .op = a.op, .checkpoint = ids.make(ids.CheckpointId, ids.raw(a.checkpoint) + 1) } },
        .link => |a| .{ .link = .{ .op = a.op, .link = ids.make(ids.LinkId, ids.raw(a.link) + 1) } },
        .link_callback => |a| .{ .link_callback = .{ .op = a.op, .link = a.link, .port = a.port, .host_port = a.host_port + 1 } },
        .link_denied => |link| .{ .link_denied = ids.make(ids.LinkId, ids.raw(link) + 1) },
        .port => |a| .{ .port = .{ .op = a.op, .port = a.port, .host_port = a.host_port + 1 } },
    };
}

test "every call is accepted as its call decides, in every way a call is accepted, and another answer or a lost operation is caught" {
    const gpa = testing.allocator;
    const law: Law = .accepted_call_does_what_it_answers;
    const another = "an accepted call answers something else than what its call and the state before it decide";
    var ways: std.EnumArray(std.meta.Tag(api.Accepted), usize) = .initFill(0);
    var accepted_calls: usize = 0;
    for (std.enums.values(CallKind)) |kind| {
        for ([_]bool{ false, true }) |second| {
            var b = try Bench.init(gpa);
            defer b.deinit();
            const call = try acceptedCall(&b, kind, second) orelse continue;
            const operations = b.state.operations.len;
            const accepted = try acceptedOf(try b.call(call));
            printBroken("accepted", @tagName(kind), b.check());
            try testing.expect(b.check() == null);
            try testing.expect(speaksOf(law, &b.transition()));
            ways.getPtr(std.meta.activeTag(accepted)).* += 1;
            accepted_calls += 1;

            // Planted: an answer of the same kind that names another row or another number, and
            // `unchanged` for a call that changed something or an operation for one that did not.
            answerAs(&b, .{ .accepted = anotherAnswer(accepted) });
            try expectDetail(another, holds(law, &b.transition()));
            switch (accepted) {
                .unchanged => {},
                .op, .computer, .secret, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port => {
                    answerAs(&b, .{ .accepted = .unchanged });
                    try expectDetail(another, holds(law, &b.transition()));
                    // The answer is all that is wrong: the session keeps it, and no other law
                    // reads what an accepted call answers against what it did.
                    try testing.expectEqual(law, b.check().?.law);
                },
            }
            answerAs(&b, .{ .accepted = accepted });
            try testing.expect(b.check() == null);

            // Planted: the call answers that it started an operation, and none is under way.
            if (b.state.operations.len == operations) continue;
            b.state.operations.len -= 1;
            try expectDetail(notAs(.operations), holds(law, &b.transition()));
        }
    }
    try testing.expectEqual(@as(usize, 23), accepted_calls);
    for (std.enums.values(std.meta.Tag(api.Accepted))) |way| {
        if (ways.get(way) == 0) {
            std.debug.print("never accepted as: {s}\n", .{@tagName(way)});
            return error.TestUnexpectedResult;
        }
    }
}

/// Makes the reply of the last input of `b` a refusal with `code`, and gives what `law` says of
/// it.
fn refusedAs(b: *Bench, code: api.ErrorCode, law: Law) ?[]const u8 {
    answerAs(b, .{ .refused = code });
    return holds(law, &b.transition());
}

test "planted: a call refused as under way, or as of an unknown computer, when neither is so, is caught" {
    const gpa = testing.allocator;
    const name = try api.ComputerName.init("main");
    const reasons: Law = .call_is_refused_for_a_reason_that_holds;
    const table: Law = .computers_move_by_the_table;
    const lineage: Law = .checkpoints_keep_their_lineage;
    const no_reason = "a call was refused with a failure whose reason does not hold";
    {
        // The computer is stopped and nothing is under way on it: the table refuses a stop.
        var b = try Bench.init(gpa);
        defer b.deinit();
        const computer = try setUp(&b, name);
        try testing.expectEqualDeep(api.Reply{ .refused = .invalid_state }, try b.call(.{ .computers_stop = .{ .computer = computer } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control was refused as under way with nothing under way on its computer", refusedAs(&b, .operation_under_way, table));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));
        try expectDetail("a control of a computer the state holds was refused as of one it does not hold", refusedAs(&b, .unknown_computer, table));
        try expectDetail(no_reason, refusedAs(&b, .unknown_computer, reasons));
        try testing.expect(refusedAs(&b, .invalid_state, table) == null and refusedAs(&b, .invalid_state, reasons) == null);

        // The table lets a start through: it is not under way either.
        _ = try acceptedOf(try b.call(.{ .computers_start = .{ .computer = computer } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control was refused as under way with nothing under way on its computer", refusedAs(&b, .operation_under_way, table));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));

        // The computer is starting: a second start is under way, and no other failure says so.
        try testing.expectEqualDeep(api.Reply{ .refused = .operation_under_way }, try b.call(.{ .computers_start = .{ .computer = computer } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control of a computer with something under way on it was not refused", refusedAs(&b, .invalid_state, table));

        // A computer the state does not hold is unknown, and nothing is under way on it.
        try testing.expectEqualDeep(api.Reply{ .refused = .unknown_computer }, try b.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 99) } }));
        try testing.expect(b.check() == null);
        try expectDetail("a control of a computer the state does not hold was not refused", refusedAs(&b, .operation_under_way, table));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));
    }
    inline for (.{ "checkpoints_restore", "checkpoints_fork" }) |call_name| {
        // A checkpoint of the computer fails; it is stopped again, with nothing under way on it.
        var b = try Bench.init(gpa);
        defer b.deinit();
        const computer = try setUp(&b, name);
        const made = try checkpointOf(&b, computer);
        const failed = (try acceptedOf(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }))).checkpoint.checkpoint;
        try b.drive(.{ .failed = .disk_too_small });
        const of_failed: input.Call = if (comptime std.mem.eql(u8, call_name, "checkpoints_restore"))
            .{ .checkpoints_restore = .{ .computer = computer, .checkpoint = failed } }
        else
            .{ .checkpoints_fork = .{ .computer = computer, .checkpoint = failed, .name = try api.ComputerName.init("fork") } };
        try testing.expectEqualDeep(api.Reply{ .refused = .unknown_checkpoint }, try b.call(of_failed));
        try testing.expect(b.check() == null);
        try expectDetail("a restore or a fork was refused as under way with nothing under way on its computer", refusedAs(&b, .operation_under_way, lineage));
        try expectDetail(no_reason, refusedAs(&b, .operation_under_way, reasons));
        try expectDetail("a restore or a fork of a computer the state holds was refused as of one it does not hold", refusedAs(&b, .unknown_computer, lineage));
        try expectDetail(no_reason, refusedAs(&b, .unknown_computer, reasons));

        // The checkpoint that was made is known: a refusal that says it is not is caught.
        const of_made: input.Call = if (comptime std.mem.eql(u8, call_name, "checkpoints_restore"))
            .{ .checkpoints_restore = .{ .computer = computer, .checkpoint = made } }
        else
            .{ .checkpoints_fork = .{ .computer = computer, .checkpoint = made, .name = try api.ComputerName.init("fork") } };
        _ = try acceptedOf(try b.call(of_made));
        try testing.expect(b.check() == null);
        try expectDetail("a restore or a fork of a checkpoint that was made was refused as of one that was not", refusedAs(&b, .unknown_checkpoint, lineage));
        try expectDetail(no_reason, refusedAs(&b, .unknown_checkpoint, reasons));
    }
    {
        // Planted: a second setup under the name the first holds is accepted.
        var b = try Bench.init(gpa);
        defer b.deinit();
        _ = try setUp(&b, name);
        try testing.expectEqualDeep(api.Reply{ .refused = .invalid_input }, try b.call(.{ .computers_setup = .{ .name = name, .network_mode = .limited } }));
        try testing.expect(b.check() == null);
        answerAs(&b, .{ .accepted = .unchanged });
        try expectDetail("a call was accepted while a reason to refuse it holds", holds(reasons, &b.transition()));
        try expectDetail("a setup was accepted under a name a computer holds", holds(.computers_are_peers, &b.transition()));
    }
}

test "a full table of failed checkpoints forgets its oldest, and one that forgets another is caught" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    const computer = try setUp(&b, try api.ComputerName.init("main"));
    for (0..limits.failed_checkpoints + 1) |_| {
        _ = try acceptedOf(try b.call(.{ .checkpoints_create = .{ .computer = computer, .label = null } }));
        try b.drive(.{ .failed = .disk_too_small });
        try testing.expect(b.check() == null);
    }
    // The table was full: the first failure is forgotten, and every other is still remembered.
    try testing.expectEqual(@as(usize, limits.failed_checkpoints), b.state.failed_checkpoints.len);
    try testing.expectEqual(ids.make(ids.CheckpointId, 2), b.state.failed_checkpoints.items[0]);
    const law: Law = .checkpoints_keep_their_lineage;
    const forgotten = "a checkpoint that failed is not remembered as failed, after those that failed before it";
    // Planted: the oldest is kept, and the one after it forgotten in its place.
    b.state.failed_checkpoints.items[0] = b.before.failed_checkpoints.items[0];
    try expectDetail(forgotten, holds(law, &b.transition()));
    try expectDetail(notAs(.failed_checkpoints), holds(.operation_ends_as_its_work_says, &b.transition()));
    // Planted: the new failure is remembered, and nothing was forgotten for it.
    b.state.failed_checkpoints.items[0] = ids.make(ids.CheckpointId, 2);
    try testing.expect(holds(law, &b.transition()) == null);
    b.state.failed_checkpoints.len -= 1;
    try expectDetail(forgotten, holds(law, &b.transition()));
}

test "a law is counted only for a transition that is one of its cases" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    // A tick of the clock, with nothing in the state: no call, no operation, no row.
    try b.tick(1000);
    var ran: Counts = .initFill(0);
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    for (std.enums.values(Law)) |law| {
        const counted: u64 = switch (law) {
            .state_holds_its_invariants, .every_input_gets_its_answer => 1,
            .events_are_numbered_in_order, .unchanged_input_leaves_no_trace, .repeated_call_does_nothing_twice => 0,
            .sessions_evict_the_one_used_longest_ago, .refused_call_changes_only_its_session, .operations_start_and_finish_once => 0,
            .computers_move_by_the_table, .computers_are_peers, .checkpoints_keep_their_lineage => 0,
            .ports_are_unique_and_none_leaks, .secrets_and_attachments_hold_together, .links_resolve_once => 0,
            .rows_keep_their_identity, .failures_are_the_ones_classed, .call_is_refused_for_a_reason_that_holds => 0,
            .accepted_call_does_what_it_answers, .operation_ends_as_its_work_says, .client_follows_every_event => 0,
            .app_shows_only_real_states, .saved_state_round_trips, .restart_rebuilds_the_same_state => 0,
            .refused_input_never_reaches_the_core, .read_agrees_with_state, .operations_end_once_drivers_answer => 0,
            .links_resolve_once_their_time_passed, .clients_catch_up => 0,
            .narrowing_not_rolled_back, .stale_answer_ignored, .dead_helper_never_shown_alive, .delete_converges => 0,
            .restore_swaps_only_after_its_save, .restored_disk_is_the_checkpoint, .fork_holds_its_source => 0,
            .grandchild_holds_its_source, .checkpoints_read_back_as_taken, .ports_end_once_their_time_passed => 0,
            .policy_converges, .a_fault_free_sign_in_completes, .checkpoint_work_settles => 0,
            .operations_succeed_without_faults => 0,
        };
        try testing.expectEqual(counted, ran.get(law));
    }
    // A register: the law of sessions now has its case, and so has the law of events.
    try b.apply(&.{ .register = .{ .origin = .host } });
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    try testing.expectEqual(@as(u64, 1), ran.get(.sessions_evict_the_one_used_longest_ago));
    try testing.expectEqual(@as(u64, 1), ran.get(.events_are_numbered_in_order));
    try testing.expectEqual(@as(u64, 2), ran.get(.state_holds_its_invariants));
    // A call that is refused, sent again: the law of refusals, then the law of repeats.
    _ = try b.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 9) } });
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    try testing.expectEqual(@as(u64, 1), ran.get(.refused_call_changes_only_its_session));
    try testing.expectEqual(@as(u64, 1), ran.get(.call_is_refused_for_a_reason_that_holds));
    try testing.expectEqual(@as(u64, 0), ran.get(.repeated_call_does_nothing_twice));
    try b.apply(&b.request(b.number, &.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 9) } }));
    try testing.expect(checkTransition(&b.transition(), &ran) == null);
    try testing.expectEqual(@as(u64, 1), ran.get(.repeated_call_does_nothing_twice));
    try testing.expectEqual(@as(u64, 1), ran.get(.refused_call_changes_only_its_session));
}

test "policy_converges reads a confirmed number short of, or above, what the drivers answered" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    const computer = try setUp(&b, try api.ComputerName.init("main"));
    _ = try b.call(.{ .computers_start = .{ .computer = computer } });
    try b.drive(.ok);
    _ = try b.call(.{ .network_allow_host = .{ .computer = computer, .host = try api.Host.init("pypi.org") } });
    try b.drive(.ok);
    // What the drivers answered: change 1 applied.
    var told: std.AutoHashMapUnmanaged(u64, ToldPolicy) = .empty;
    defer told.deinit(testing.allocator);
    try told.put(testing.allocator, ids.raw(computer), .{ .done_max = 1 });
    try testing.expect(policyConverged(b.state, &told) == null);
    // Planted: the core confirms less than its helper applied.
    b.state.computers.items[0].acked_epoch = 0;
    try expectDetail("a computer's confirmed policy number is short of what its drivers answered after every driver answered", policyConverged(b.state, &told));
    // Planted: the core confirms a change its helper failed to apply.
    b.state.computers.items[0].acked_epoch = 1;
    told.getPtr(ids.raw(computer)).?.done_max = 0;
    try expectDetail("a computer's confirmed policy number is above what its drivers answered after every driver answered", policyConverged(b.state, &told));
}
