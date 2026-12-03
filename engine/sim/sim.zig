//! The simulator (`core-and-its-loop-simulated`): the core, its saved state and its log, driven
//! by simulated callers, clients and drivers over histories made from a seed, and checked against
//! one list of laws.
//!
//! - `laws.zig`: the laws. Safety laws hold after every step, liveness laws within their number
//!   once the faults stop. Each has a fault planted for it.
//! - `actions.zig`: one step of a history, and the written fault model (`simulator-faults`).
//! - `gen.zig`: histories from a seed, made from the types of the protocol and of the core.
//! - `world.zig`: the loop around the core, which applies an action and checks the laws.
//! - `coverage.zig`: what a run met, and the gate that fails a run that never met something.
//! - `shrink.zig`: a failing history, shrunk by removing actions until none can be removed.
//! - `explore.zig`: every state the core reaches within a bound, breadth first, and every law
//!   on every transition between them. It says how many moves from its starts it is complete.
//! - `reads.zig`, `bench.zig`, `same.zig`: the reads the core's tables answer, the core alone,
//!   and values compared as the codec reads them.
//!
//! The command runs a range of seeds, then the exhaustive search. It fails on the first law a
//! history breaks, and prints the smallest history it found that still breaks that law in the
//! same way; it fails when every law held and the run never met something the gate tracks; and
//! it fails on the first law a transition of the search breaks, with the moves that lead to it.

const std = @import("std");
const engine = @import("engine");
const same = @import("same.zig");
const laws = @import("laws.zig");
const actions = @import("actions.zig");
const gen = @import("gen.zig");
const world = @import("world.zig");
const coverage = @import("coverage.zig");
const shrink = @import("shrink.zig");
const explore = @import("explore.zig");
const Bench = @import("bench.zig").Bench;

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const Action = actions.Action;
const History = actions.History;

/// One simulated world, the history it last ran and the law that history broke.
pub fn Sim(comptime core_fault: core.Planted) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        world: *world.World(core_fault),
        history: History = .{},
        action: *Action,
        /// What a shrunk history has to break to count as failing the same way: the law, and
        /// what was wrong under it. One law can break in several ways, and a history that breaks
        /// it in another way is another failure.
        law: laws.Law = .state_holds_its_invariants,
        detail: []const u8 = "",

        pub fn init(gpa: std.mem.Allocator, options: world.Options) !Self {
            const w = try world.World(core_fault).init(gpa, options);
            errdefer w.deinit();
            return .{ .gpa = gpa, .world = w, .action = try gpa.create(Action) };
        }

        pub fn deinit(s: *Self) void {
            s.history.deinit(s.gpa);
            s.gpa.destroy(s.action);
            s.world.deinit();
        }

        /// Runs the history of `seed` for `steps` actions, then lets the faults stop. Gives the
        /// first law it broke.
        pub fn run(s: *Self, seed: u64, steps: u64) !?world.Violation {
            if (steps == 0) return error.InvalidOptions;
            try s.world.reset();
            s.history.clear();
            var g = gen.Gen.init(seed, s.world.clients.len);
            var step: u64 = 0;
            while (step < steps and s.world.violation == null) : (step += 1) {
                g.next(s.action);
                try s.history.append(s.gpa, s.action);
                try s.world.apply(s.action);
            }
            if (s.world.violation == null) {
                s.action.* = .{ .settle = .{ .clients = true } };
                try s.history.append(s.gpa, s.action);
                try s.world.apply(s.action);
            }
            if (s.world.violation) |v| {
                s.law = v.law;
                s.detail = v.detail;
            }
            return s.world.violation;
        }

        /// Whether `candidate`, run from the start, breaks the law the last history broke, in
        /// the way it broke it.
        pub fn fails(s: *Self, candidate: *const History) !bool {
            try s.world.reset();
            try s.world.run(candidate, s.action);
            const v = s.world.violation orelse return false;
            return v.law == s.law and std.mem.eql(u8, v.detail, s.detail);
        }

        /// The smallest history found that breaks the law the last history broke, in the way it
        /// broke it.
        pub fn shrunk(s: *Self, stats: *shrink.Stats) !History {
            return shrink.minimize(s.gpa, &s.history, s, stats);
        }
    };
}

// ---------------------------------------------------------------------------------------------
// The command
// ---------------------------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) usage();
    const first = std.fmt.parseInt(u64, args[1], 10) catch usage();
    const count = std.fmt.parseInt(u64, args[2], 10) catch usage();
    const steps = std.fmt.parseInt(u64, args[3], 10) catch usage();
    if (count == 0 or steps == 0) usage();
    const end = std.math.add(u64, first, count) catch usage();

    var sim = try Sim(.none).init(init.gpa, .{});
    defer sim.deinit();
    var total: coverage.Coverage = .{};
    var seed = first;
    while (seed < end) : (seed += 1) {
        if (try sim.run(seed, steps)) |violation| {
            try report(&sim, violation, seed, steps);
            std.process.exit(1);
        }
        total.add(&sim.world.cov);
    }
    std.debug.print("sim: seeds {d} to {d}, {d} steps each: every law held over {d} inputs\n", .{ first, end - 1, steps, total.inputs });
    total.printSummary();
    const holes = total.holes();
    if (holes.count != 0) {
        std.debug.print("sim: {d} of the {d} buckets the gate tracks were never met, so the run proves less than it says:\n", .{ holes.count, holes.tracked });
        total.printHoles();
        std.process.exit(1);
    }
    std.debug.print("sim: every one of the {d} buckets the gate tracks was met\n", .{holes.tracked});

    // The exhaustive search, whatever the seeds: every state within its bound.
    const search = try explore.Explorer(.none).init(init.gpa, .{});
    defer search.deinit();
    const searched = try search.run();
    if (searched.found != null) {
        try search.printFound();
        std.process.exit(1);
    }
    search.printSummary();
    for (std.enums.values(explore.Race)) |race| {
        if (explore.raceIsMet(race) and searched.races.get(race) == 0) {
            std.debug.print("explore: never met: {s}\n", .{@tagName(race)});
            std.process.exit(1);
        }
    }
    std.debug.print("explore: every law held on every transition\n", .{});
}

/// Prints a broken law, and the smallest history found that still breaks it.
fn report(sim: *Sim(.none), violation: world.Violation, seed: u64, steps: u64) !void {
    std.debug.print("seed {d}, step {d}: {s}: {s}\n  the law: {s}\n", .{
        seed,
        violation.step,
        @tagName(violation.law),
        violation.detail,
        laws.registry.get(violation.law).says,
    });
    var stats: shrink.Stats = undefined;
    var small = try sim.shrunk(&stats);
    defer small.deinit(sim.gpa);
    std.debug.print("shrunk from {d} actions to {d} (shortest failing prefix {d}, {d} made simpler, {d} runs):\n", .{
        stats.from,
        small.len(),
        stats.prefix,
        stats.simplified,
        stats.runs,
    });
    // An id in an action is a pick (`actions.Pick`): N is the row at place N of those the state
    // holds, and 2^63 + N an id it may not hold.
    std.debug.print("(an id is a pick: N names the row at place N, 9223372036854775808 + N an id that may not be held)\n", .{});
    for (0..small.len()) |i| {
        try small.get(i, sim.action);
        std.debug.print("  {d}. ", .{i + 1});
        actions.print(sim.action);
        std.debug.print("\n", .{});
    }
    // A history is its seed and its length: run again, it fails the same way.
    const again = try sim.run(seed, steps);
    const same_way = if (again) |v| v.step == violation.step and v.law == violation.law and std.mem.eql(u8, v.detail, violation.detail) else false;
    std.debug.print("{s}: zig build sim -Dseed={d} -Dseeds=1 -Dsteps={d}\n", .{
        if (same_way) "reproduce with" else "did not fail again the same way (report it as flaky):",
        seed,
        steps,
    });
}

fn usage() noreturn {
    std.debug.print("usage: sim <first seed> <seeds, at least 1> <steps, at least 1>, with first seed + seeds within u64\n", .{});
    std.process.exit(2);
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn printViolation(what: []const u8, seed: u64, v: world.Violation) void {
    std.debug.print("{s}: seed {d}, step {d}: {s}: {s}\n", .{ what, seed, v.step, @tagName(v.law), v.detail });
}

/// The seeds and steps of the fixed run. Enough for every bucket the gate tracks: the tiny
/// limits keep fewer operations under way, so a run of them takes longer to meet each bucket.
const fixed_seeds = 12;
const fixed_steps = switch (api.limits_profile) {
    .tiny => 12000,
    .prod => 9000,
};

test "fixed seeds: every law holds, and every bucket the gate tracks is met" {
    var sim = try Sim(.none).init(testing.allocator, .{});
    defer sim.deinit();
    var total: coverage.Coverage = .{};
    for (1..fixed_seeds + 1) |seed| {
        if (try sim.run(seed, fixed_steps)) |v| {
            printViolation("fixed seeds", seed, v);
            return error.TestUnexpectedResult;
        }
        total.add(&sim.world.cov);
    }
    try testing.expectEqual(@as(u64, fixed_seeds * (fixed_steps + 1)), total.steps);
    // A check that never meets its case checks nothing (`every-check-runs`).
    const holes = total.holes();
    if (holes.count != 0) {
        total.printHoles();
        return error.TestUnexpectedResult;
    }
    // A law is counted when an input is one of its cases: the one that reads every state, for
    // every input; one that reads only a register or only a refusal, for fewer. The gate above
    // already failed if one was never counted.
    try testing.expect(total.laws.get(.state_holds_its_invariants) >= total.inputs);
    try testing.expect(total.laws.get(.every_input_gets_its_answer) >= total.inputs);
    try testing.expect(total.laws.get(.sessions_evict_the_one_used_longest_ago) < total.inputs / 4);
    // A call the core carried out is a case of the law of reasons, and of one of the two laws of
    // accepted and of refused calls: the three counts add up. Each is at least the calls that
    // stayed, since a call lost in a stop of the engine was read by the laws too.
    var accepted_calls: u64 = 0;
    var refused_calls: u64 = 0;
    for (std.enums.values(coverage.CallKind)) |kind| {
        accepted_calls += total.calls.get(kind).get(.accepted);
        refused_calls += total.calls.get(kind).get(.refused);
    }
    const accepted_read = total.laws.get(.accepted_call_does_what_it_answers);
    const refused_read = total.laws.get(.refused_call_changes_only_its_session);
    try testing.expectEqual(total.laws.get(.call_is_refused_for_a_reason_that_holds), accepted_read + refused_read);
    try testing.expect(accepted_read >= accepted_calls and accepted_read < accepted_calls + total.steps / 50);
    try testing.expect(refused_read >= refused_calls and refused_read < refused_calls + total.steps / 50);
    // And every operation that ended is a case of the law of what its end leaves.
    var ended: u64 = 0;
    for (std.enums.values(std.meta.Tag(core.Work))) |work| {
        for (std.enums.values(core.moves.Outcome)) |outcome| ended += total.works.get(work).get(outcome);
    }
    const ended_read = total.laws.get(.operation_ends_as_its_work_says);
    try testing.expect(ended_read >= ended and ended_read < ended + total.steps / 50);
    // Only the reads the core's tables answer were made, and each of them was.
    try testing.expectEqual(@as(usize, 7), total.reads.len);
    var reads_made: u64 = 0;
    for (total.reads) |made| reads_made += made;
    try testing.expectEqual(reads_made, total.laws.get(.read_agrees_with_state));
}

test "the same seed gives the same run" {
    var sim = try Sim(.none).init(testing.allocator, .{});
    defer sim.deinit();
    try testing.expect(try sim.run(21, 3000) == null);
    const inputs = sim.world.cov.inputs;
    const state = same.fingerprint(core.State, sim.world.state);
    try testing.expect(try sim.run(22, 3000) == null);
    try testing.expect(state != same.fingerprint(core.State, sim.world.state));
    try testing.expect(try sim.run(21, 3000) == null);
    try testing.expectEqual(inputs, sim.world.cov.inputs);
    try testing.expectEqual(state, same.fingerprint(core.State, sim.world.state));
}

test "options without a caller or a step are refused" {
    try testing.expectError(error.InvalidOptions, Sim(.none).init(testing.allocator, .{ .clients = 0 }));
    var sim = try Sim(.none).init(testing.allocator, .{ .clients = 1 });
    defer sim.deinit();
    try testing.expectError(error.InvalidOptions, sim.run(1, 0));
    // One client is enough: it calls, and follows only when woken.
    try testing.expect(try sim.run(3, 2500) == null);
}

/// Runs seeds until one breaks a law, which must be the one `fault` is planted for.
fn catches(comptime core_fault: core.Planted, fault: laws.Planted) !void {
    const plant: ?laws.Planted = switch (laws.plantedIn(fault)) {
        .loop => fault,
        .core => null,
        .transition => return error.TestUnexpectedResult,
    };
    var sim = try Sim(core_fault).init(testing.allocator, .{ .plant = plant });
    defer sim.deinit();
    // Long enough for the ring to wrap under the client that follows rarely.
    for (1..41) |seed| {
        const v = try sim.run(seed, gen.sleepy_period + 2000) orelse continue;
        if (v.law == laws.caughtBy(fault)) return;
        printViolation(@tagName(fault), seed, v);
        return error.TestUnexpectedResult;
    }
    std.debug.print("planted {s}: not caught\n", .{@tagName(fault)});
    return error.TestUnexpectedResult;
}

test "planted in the loop around the core: every fault is caught by its law" {
    var planted: usize = 0;
    for (std.enums.values(laws.Planted)) |fault| {
        switch (laws.plantedIn(fault)) {
            .loop => {},
            .transition, .core => continue,
        }
        try catches(.none, fault);
        planted += 1;
    }
    try testing.expectEqual(@as(usize, 16), planted);
}

/// The faults planted in the core itself, and the fault of the list each one is.
const core_faults = [_]struct { in_core: core.Planted, fault: laws.Planted }{
    .{ .in_core = .repeat_runs_again, .fault = .core_repeat_runs_again },
    .{ .in_core = .content_differs_ignored, .fault = .core_content_differs_ignored },
    .{ .in_core = .ring_skips_seq_check, .fault = .core_ring_skips_seq_check },
    .{ .in_core = .history_not_checked, .fault = .core_history_not_checked },
    .{ .in_core = .replay_drops_last_slot, .fault = .core_replay_drops_last_slot },
};

comptime {
    // Every fault the core can be built with is planted here, and every fault of the list that
    // is planted in the core is one of them.
    @setEvalBranchQuota(10_000);
    for (std.enums.values(core.Planted)) |in_core| {
        var listed = false;
        for (core_faults) |pair| {
            if (pair.in_core == in_core) listed = true;
        }
        if (!listed and in_core != .none) @compileError("no test plants the core's fault `" ++ @tagName(in_core) ++ "`");
    }
    for (std.enums.values(laws.Planted)) |fault| {
        var listed = false;
        for (core_faults) |pair| {
            if (pair.fault == fault) listed = true;
        }
        const in_core = switch (laws.plantedIn(fault)) {
            .core => true,
            .transition, .loop => false,
        };
        if (listed != in_core) @compileError("`" ++ @tagName(fault) ++ "` is planted in the core and in no test, or the other way round");
    }
}

test "planted in the core: a repeat that runs again is caught" {
    try catches(core_faults[0].in_core, core_faults[0].fault);
}

test "planted in the core: a repeat with other content that is not refused is caught" {
    try catches(core_faults[1].in_core, core_faults[1].fault);
}

test "planted in the core: a ring that skips its number check is caught" {
    try catches(core_faults[2].in_core, core_faults[2].fault);
}

test "planted in the core: a read that ignores the history is caught" {
    try catches(core_faults[3].in_core, core_faults[3].fault);
}

test "planted in the core: a replay that leaves out a slot is caught" {
    try catches(core_faults[4].in_core, core_faults[4].fault);
}

test "a failing history of more than a hundred steps is shrunk to the three that make it fail" {
    // Planted in the core: a repeated number with other content gets the first reply.
    var sim = try Sim(.content_differs_ignored).init(testing.allocator, .{});
    defer sim.deinit();
    var seed: u64 = 1;
    const violation = while (seed < 200) : (seed += 1) {
        const v = try sim.run(seed, 4000) orelse continue;
        // A failure with a long history before it.
        if (v.step >= 100) break v;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(laws.Law.repeated_call_does_nothing_twice, violation.law);
    const full = sim.history.len();
    try testing.expect(full > 100);

    var stats: shrink.Stats = undefined;
    var small = try sim.shrunk(&stats);
    defer small.deinit(testing.allocator);
    // A caller's first call opens its session, its second is carried out and its reply lost,
    // and its third is that number again with other content.
    try testing.expect(small.len() <= 3);
    try testing.expectEqual(full, stats.prefix);
    try testing.expect(try sim.fails(&small));
    // It breaks the same law in the same way, not another failure under that law.
    try testing.expectEqual(violation.law, sim.world.violation.?.law);
    try testing.expectEqualStrings(violation.detail, sim.world.violation.?.detail);
    sim.detail = "another way to break the same law";
    try testing.expect(!try sim.fails(&small));
    sim.detail = violation.detail;
    // Nothing more can be removed: without any one of its actions it does not fail.
    var less: History = .{};
    defer less.deinit(testing.allocator);
    for (0..small.len()) |skip| {
        less.clear();
        for (0..small.len()) |i| {
            if (i != skip) try less.appendFrom(testing.allocator, &small, i);
        }
        try testing.expect(!try sim.fails(&less));
    }
}

test "a checkpoint that failed is never restored, however many failed after it" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    var catalog: world.Catalog = .{};
    defer catalog.deinit(testing.allocator);
    const main_computer = (try b.call(.{ .computers_setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .closed } })).accepted.computer.computer;
    try b.drive(.ok);

    // Creations fail until two more have failed than the core remembers.
    const forgotten = core.limits.failed_checkpoints + 2;
    var failed_first: ?ids.CheckpointId = null;
    for (0..forgotten + 1) |i| {
        const checkpoint = (try b.call(.{ .checkpoints_create = .{ .computer = main_computer, .label = null } })).accepted.checkpoint.checkpoint;
        // The first one is made, so the computer has a checkpoint to be at; the others fail.
        const wanted: core.effects.DriverOutcome = if (i == 0) .ok else .{ .failed = .disk_too_small };
        if (i == 1) failed_first = checkpoint;
        try b.drive(try catalog.answer(testing.allocator, &b.out.effects.items[0].effect, wanted));
        try testing.expect(b.check() == null);
    }
    // The core no longer remembers the first failure, so it accepts the restore; the driver's
    // catalog, which stands for the one on disk, refuses it.
    const restore = try b.call(.{ .checkpoints_restore = .{ .computer = main_computer, .checkpoint = failed_first.? } });
    switch (restore) {
        .accepted => {},
        .refused => return error.TestUnexpectedResult,
    }
    // The restore's save is taken first; its swap is what the catalog refuses.
    const save = b.out.effects.items[0].effect.create_checkpoint.checkpoint;
    try b.drive(try catalog.answer(testing.allocator, &b.out.effects.items[0].effect, .ok));
    const answer = try catalog.answer(testing.allocator, &b.out.effects.items[0].effect, .ok);
    try testing.expectEqualDeep(core.effects.DriverOutcome{ .failed = .unknown_checkpoint }, answer);
    try b.drive(answer);
    try testing.expect(b.check() == null);
    const finished = b.state.ring.get(b.state.ring.last).?.event;
    try testing.expectEqualDeep(api.OperationOutcome{ .failed = .unknown_checkpoint }, finished.operation_finished.outcome);
    // The computer is at the save it took, as it was before the swap was refused.
    try testing.expectEqual(@as(?ids.CheckpointId, save), b.state.computers.items[0].last_checkpoint);
}

test "planted: a state that breaks an invariant is caught at the step that leaves it" {
    var b = try Bench.init(testing.allocator);
    defer b.deinit();
    // What a port opened during a setup that then failed used to leave: an operation under way
    // on a port the state no longer holds.
    core.invariants.fixture(b.state);
    try b.tick(b.state.awake_ns + 1);
    try testing.expect(laws.holds(.state_holds_its_invariants, &b.transition()) == null);
    core.invariants.plant(b.state, .operation_on_no_port);
    try testing.expectEqualStrings("RowMissing", laws.holds(.state_holds_its_invariants, &b.transition()).?);
}

test {
    _ = same;
    _ = laws;
    _ = actions;
    _ = gen;
    _ = world;
    _ = coverage;
    _ = shrink;
    _ = explore;
    _ = @import("bench.zig");
    _ = @import("reads.zig");
}
