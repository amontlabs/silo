//! The core alone, with no loop around it: one state, the state before its last input, and what
//! that input put out. The exhaustive search and the scripted tests drive the core through it and
//! read each transition from it.

const std = @import("std");
const engine = @import("engine");
const laws = @import("laws.zig");

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const State = core.State;

pub const Bench = struct {
    gpa: std.mem.Allocator,
    state: *State,
    before: *laws.Before,
    /// The last input.
    body: *input.Body,
    out: core.Outputs = .{},
    /// The one session every call of the bench is made in, and its last number.
    session: ids.SessionId,
    number: u64 = 0,
    ran: laws.Counts = .initFill(0),

    pub const Error = error{ OutOfMemory, NoSession, NoOperation } || input.ValidationError || core.Error;

    /// A new history, with one session registered.
    pub fn init(gpa: std.mem.Allocator) Error!Bench {
        const state = try gpa.create(State);
        errdefer gpa.destroy(state);
        const before = try gpa.create(laws.Before);
        errdefer gpa.destroy(before);
        const body = try gpa.create(input.Body);
        errdefer gpa.destroy(body);
        state.init(ids.make(ids.HistoryId, 1));
        var b: Bench = .{ .gpa = gpa, .state = state, .before = before, .body = body, .session = ids.make(ids.SessionId, 0) };
        try b.apply(&.{ .register = .{ .origin = .host } });
        b.session = switch (b.out.answer orelse return error.NoSession) {
            .registered => |id| id,
            .reply => return error.NoSession,
        };
        return b;
    }

    pub fn deinit(b: *Bench) void {
        b.gpa.destroy(b.body);
        b.gpa.destroy(b.before);
        b.gpa.destroy(b.state);
    }

    pub fn apply(b: *Bench, body: *const input.Body) Error!void {
        return b.applyPlanted(.none, body);
    }

    /// Applies one input, keeping the state before it.
    pub fn applyPlanted(b: *Bench, comptime planted: core.Planted, body: *const input.Body) Error!void {
        if (b.body != body) b.body.* = body.*;
        const in = try input.fromLog(b.body);
        laws.snapshot(b.before, b.state);
        try core.applyPlanted(planted, b.state, &in, &b.out);
    }

    /// The last input, as the laws read it.
    pub fn transition(b: *const Bench) laws.Transition {
        return .{ .before = b.before, .after = b.state, .input = b.body, .out = &b.out };
    }

    /// The first law the last input broke.
    pub fn check(b: *Bench) ?laws.Violation {
        return laws.checkTransition(&b.transition(), &b.ran);
    }

    /// The request that carries `call` under `number`, as validation hands it to the core.
    pub fn request(b: *const Bench, number: u64, call_value: *const input.Call) input.Body {
        return .{ .request = .{
            .origin = .host,
            .history = b.state.history,
            .session = b.session,
            .number = number,
            .content_hash = api.digest(input.Call, call_value),
            .call = call_value.*,
        } };
    }

    /// Makes `call` under the session's next number.
    pub fn call(b: *Bench, call_value: input.Call) Error!api.Reply {
        b.number += 1;
        try b.apply(&b.request(b.number, &call_value));
        return switch (b.out.answer orelse return error.NoSession) {
            .reply => |reply| reply,
            .registered => error.NoSession,
        };
    }

    /// The driver answers the operation that started last.
    pub fn drive(b: *Bench, outcome: core.effects.DriverOutcome) Error!void {
        if (b.state.operations.len == 0) return error.NoOperation;
        const op = &b.state.operations.items[b.state.operations.len - 1];
        try b.apply(&.{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = outcome } });
    }

    /// What a driver reports, once validated as the loop does.
    pub fn observe(b: *Bench, observation: input.RawObservation) Error!void {
        const in = try input.validate(&.{ .observation = observation });
        try b.apply(&in.body);
    }

    pub fn tick(b: *Bench, awake_ns: u64) Error!void {
        try b.apply(&.{ .clock = .{ .awake_ns = awake_ns } });
    }
};
