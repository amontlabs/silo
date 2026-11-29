//! Drivers do what the core asks (`engine-shape`): run a virtual machine, carry the network, take
//! a checkpoint. The engine hands each effect to its driver once the input that put it out is
//! flushed, and again after a restart while it is still under way, so a driver treats an effect
//! it has seen before as the same request. A driver answers later, through a `Sink`, with a
//! driver result; what it notices unasked it reports as an observation. Both come back into the
//! core as inputs like any other. The root of the `drivers` module.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const core = engine.core;
const sys = io.sys;

pub const EffectRow = core.EffectRow;
pub const DriverResult = core.effects.DriverResult;
pub const Observation = core.input.Observation;

/// A queue of at most `capacity` items, first in first out.
fn Queue(comptime T: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        items: [capacity]T = undefined,
        head: usize = 0,
        len: usize = 0,

        fn push(self: *Self, item: T) error{Full}!void {
            if (self.len == capacity) return error.Full;
            self.items[(self.head + self.len) % capacity] = item;
            self.len += 1;
        }

        fn peek(self: *const Self) ?*const T {
            if (self.len == 0) return null;
            return &self.items[self.head];
        }

        fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            return item;
        }
    };
}

/// An item of a queue, with the number of its place among everything the sink took.
fn Numbered(comptime T: type) type {
    return struct { seq: u64, item: T };
}

/// What drivers hand back to the engine, from any thread. Results and observations each have a
/// queue of their own, so however many observations the programs inside the computers cause, the
/// answer to an effect always has its place. Both leave in the order they came: each is numbered
/// as it is taken in, under the lock, and `take` hands out whichever of the two oldest has the
/// lower number. A port that finished is never seen after the drop of its computer that came
/// later.
pub const Sink = struct {
    mutex: sys.Mutex = .{},
    results: Queue(Numbered(DriverResult), results_capacity) = .{},
    observations: Queue(Numbered(Observation), observations_capacity) = .{},
    /// The number the next result or observation takes.
    next_seq: u64 = 0,
    wake: ?*sys.Wake = null,

    /// One result for every operation that can be under way: each has one effect, answered once.
    pub const results_capacity = core.limits.operations;
    /// Observations wait here for the loop's next turn. One that finds no room is refused, and
    /// its driver decides: what a program inside asked for, it may ask again.
    pub const observations_capacity = 64;

    pub const Pending = union(enum) {
        driver: DriverResult,
        observation: Observation,
    };

    pub fn complete(self: *Sink, row: *const EffectRow, outcome: core.effects.DriverOutcome) error{Full}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.results.push(.{ .seq = self.next_seq, .item = .{ .effect = row.id, .op = row.op, .outcome = outcome } });
        self.next_seq += 1;
        if (self.wake) |w| w.signal();
    }

    pub fn observe(self: *Sink, observation: Observation) error{Full}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.observations.push(.{ .seq = self.next_seq, .item = observation });
        self.next_seq += 1;
        if (self.wake) |w| w.signal();
    }

    /// Takes the oldest result or observation, whichever came first.
    pub fn take(self: *Sink) ?Pending {
        self.mutex.lock();
        defer self.mutex.unlock();
        const result_first = if (self.results.peek()) |r|
            if (self.observations.peek()) |o| r.seq < o.seq else true
        else if (self.observations.peek() != null) false else return null;
        if (result_first) return .{ .driver = self.results.pop().?.item };
        return .{ .observation = self.observations.pop().?.item };
    }
};

pub const Driver = struct {
    ctx: *anyopaque,
    issue_fn: *const fn (ctx: *anyopaque, row: *const EffectRow, sink: *Sink) void,
    /// The driver's name, for the engine's status.
    name: []const u8,
    /// Effects this driver failed because the helper that carries them out does not exist yet.
    unavailable: ?*const u64 = null,
    /// Gives the driver the engine's sink when the engine starts, and takes it back, with null,
    /// before the engine stops: a driver that answers later never holds a sink that is gone.
    attach_fn: ?*const fn (ctx: *anyopaque, sink: ?*Sink) void = null,

    pub fn issue(self: Driver, row: *const EffectRow, sink: *Sink) void {
        self.issue_fn(self.ctx, row, sink);
    }

    pub fn attach(self: Driver, sink: ?*Sink) void {
        if (self.attach_fn) |f| f(self.ctx, sink);
    }
};

/// What a driver can do with an effect today.
pub const Reach = enum {
    /// A change of the engine's own metadata: nothing outside the engine has to act.
    local,
    /// A virtual machine, the network boundary, a checkpoint or a port: a helper that lands with
    /// a later feature.
    helper,
};

pub fn reachOf(effect: *const core.Effect) Reach {
    return switch (effect.*) {
        .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => .local,
        .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => .helper,
        .create_checkpoint, .restore_checkpoint, .fork_computer => .helper,
        .open_link, .open_link_and_callback, .open_port, .close_port => .helper,
    };
}

/// The driver `silo-engine` runs with until the helpers land: it completes the effects that
/// change only the engine's metadata, and fails every other one as `driver_unavailable`.
pub const LocalDriver = struct {
    /// Effects failed because no helper exists yet.
    unavailable: u64 = 0,
    /// Results the sink had no room for.
    dropped: u64 = 0,

    pub fn driver(self: *LocalDriver) Driver {
        return .{ .ctx = self, .issue_fn = issue, .name = "local", .unavailable = &self.unavailable };
    }

    fn issue(ctx: *anyopaque, row: *const EffectRow, sink: *Sink) void {
        const self: *LocalDriver = @ptrCast(@alignCast(ctx));
        const outcome: core.effects.DriverOutcome = switch (reachOf(&row.effect)) {
            .local => .ok,
            .helper => blk: {
                self.unavailable += 1;
                break :blk .{ .failed = .failed };
            },
        };
        sink.complete(row, outcome) catch |err| switch (err) {
            error.Full => self.dropped += 1,
        };
    }
};

/// A driver for tests: it completes every effect, at once or when the test says. With `faults`
/// it answers as a real driver may: some effects fail, and a checkpoint it never made cannot be
/// restored or forked.
pub const MockDriver = struct {
    mutex: sys.Mutex = .{},
    mode: Mode = .complete,
    held: [core.limits.operations]EffectRow = undefined,
    held_len: usize = 0,
    issued: u64 = 0,
    sink: ?*Sink = null,
    faults: ?Faults = null,
    /// The checkpoints it made, which stand for the catalog on disk.
    made: [made_max]u64 = undefined,
    made_len: usize = 0,
    /// Effects it answered with a failure.
    failed: u64 = 0,

    pub const Mode = enum { complete, hold };
    pub const made_max = 4096;

    /// How often an effect fails, out of 100, from a seed.
    pub const Faults = struct {
        prng: std.Random.DefaultPrng,
        percent: u8,

        pub fn init(seed: u64, percent: u8) Faults {
            return .{ .prng = .init(seed), .percent = percent };
        }
    };

    pub fn driver(self: *MockDriver) Driver {
        return .{ .ctx = self, .issue_fn = issue, .name = "mock", .attach_fn = attach };
    }

    fn attach(ctx: *anyopaque, sink: ?*Sink) void {
        const self: *MockDriver = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.sink = sink;
        // Effects held for an engine that stopped are handed out again by the next one.
        if (sink == null) self.held_len = 0;
    }

    fn madeCheckpoint(self: *const MockDriver, checkpoint: core.ids.CheckpointId) bool {
        return std.mem.indexOfScalar(u64, self.made[0..self.made_len], @backingInt(checkpoint)) != null;
    }

    /// What the driver answers to `effect`. Asked again about a checkpoint it made, it answers
    /// the same: a driver treats an effect it has seen as the same request.
    fn answer(self: *MockDriver, effect: *const core.Effect) core.effects.DriverOutcome {
        const faults = if (self.faults) |*f| f else return .ok;
        const random = faults.prng.random();
        switch (effect.*) {
            .create_checkpoint => |*e| {
                if (self.madeCheckpoint(e.checkpoint)) return .ok;
                if (self.made_len == made_max or random.uintLessThan(u8, 100) < faults.percent) return .{ .failed = .disk_too_small };
                self.made[self.made_len] = @backingInt(e.checkpoint);
                self.made_len += 1;
                return .ok;
            },
            .restore_checkpoint => |e| if (!self.madeCheckpoint(e.checkpoint)) return .{ .failed = .unknown_checkpoint },
            .fork_computer => |*e| if (!self.madeCheckpoint(e.checkpoint)) return .{ .failed = .unknown_checkpoint },
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
            .open_link, .open_link_and_callback, .open_port, .close_port => {},
        }
        if (random.uintLessThan(u8, 100) >= faults.percent) return .ok;
        const failures = [_]core.effects.DriverFailure{ .failed, .disk_too_small, .port_busy };
        return .{ .failed = failures[random.uintLessThan(usize, failures.len)] };
    }

    fn issue(ctx: *anyopaque, row: *const EffectRow, sink: *Sink) void {
        const self: *MockDriver = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.issued += 1;
        switch (self.mode) {
            .complete => {
                const outcome = self.answer(&row.effect);
                switch (outcome) {
                    .ok => {},
                    .failed => self.failed += 1,
                }
                sink.complete(row, outcome) catch |err| switch (err) {
                    error.Full => @panic("mock driver: sink full"),
                };
            },
            .hold => {
                for (self.held[0..self.held_len]) |*h| {
                    if (h.id == row.id) return;
                }
                if (self.held_len < self.held.len) {
                    self.held[self.held_len] = row.*;
                    self.held_len += 1;
                }
            },
        }
    }

    /// Completes every held effect with `outcome`.
    pub fn release(self: *MockDriver, outcome: core.effects.DriverOutcome) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        const sink = self.sink orelse return 0;
        const n = self.held_len;
        for (self.held[0..n]) |*row| sink.complete(row, outcome) catch |err| switch (err) {
            error.Full => @panic("mock driver: sink full"),
        };
        self.held_len = 0;
        return n;
    }

    /// Reports what a program inside a computer did, as a driver would.
    pub fn observe(self: *MockDriver, observation: Observation) error{ Full, NoSink }!void {
        self.mutex.lock();
        const sink = self.sink;
        self.mutex.unlock();
        try (sink orelse return error.NoSink).observe(observation);
    }
};

test "the local driver completes metadata and fails what needs a helper" {
    var sink: Sink = .{};
    var local: LocalDriver = .{};
    const d = local.driver();
    const meta: EffectRow = .{ .id = @fromBackingInt(1), .op = @fromBackingInt(1), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1) } } };
    d.issue(&meta, &sink);
    const vm: EffectRow = .{ .id = @fromBackingInt(2), .op = @fromBackingInt(2), .effect = .{ .start_computer = .{ .computer = @fromBackingInt(1) } } };
    d.issue(&vm, &sink);
    try std.testing.expectEqual(core.effects.DriverOutcome.ok, sink.take().?.driver.outcome);
    try std.testing.expectEqual(core.effects.DriverOutcome{ .failed = .failed }, sink.take().?.driver.outcome);
    try std.testing.expect(sink.take() == null);
    try std.testing.expectEqual(@as(u64, 1), local.unavailable);
}

test "observations never keep a driver's result out of the sink, nor results an observation" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    // The programs inside the computers ask for links without end: the sink takes what it has
    // room for and refuses the rest.
    const asked: Observation = .{ .port_finished = .{ .port = @fromBackingInt(1) } };
    var taken: usize = 0;
    while (taken < 100_000) : (taken += 1) {
        sink.observe(asked) catch |err| switch (err) {
            error.Full => break,
        };
    }
    try std.testing.expectEqual(@as(usize, Sink.observations_capacity), taken);
    // The answer to every operation under way still has its place.
    var n: u64 = 1;
    while (n <= core.limits.operations) : (n += 1) {
        const row: EffectRow = .{ .id = @fromBackingInt(n), .op = @fromBackingInt(n), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1) } } };
        sink.complete(&row, .ok) catch |err| switch (err) {
            error.Full => {
                std.debug.print("the result of effect {d} was refused: the sink is full of {d} observations\n", .{ n, taken });
                return error.TestUnexpectedResult;
            },
        };
    }
    // One answer more than there can be operations is refused: it is not one of theirs.
    const extra: EffectRow = .{ .id = @fromBackingInt(n), .op = @fromBackingInt(n), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1) } } };
    try std.testing.expectError(error.Full, sink.complete(&extra, .ok));
    // Everything leaves in the order it came: the observations, then the results.
    var observed: usize = 0;
    while (observed < taken) : (observed += 1) {
        switch (sink.take().?) {
            .observation => {},
            .driver => return error.TestUnexpectedResult,
        }
    }
    n = 1;
    while (n <= core.limits.operations) : (n += 1) {
        switch (sink.take().?) {
            .driver => |d| try std.testing.expectEqual(n, @backingInt(d.effect)),
            .observation => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(sink.take() == null);
}

test "a mock driver with faults fails some effects, and never restores a checkpoint it did not make" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    const outcomeOf = struct {
        fn of(s: *Sink) core.effects.DriverOutcome {
            return s.take().?.driver.outcome;
        }
    }.of;
    const create: EffectRow = .{ .id = @fromBackingInt(1), .op = @fromBackingInt(1), .effect = .{ .create_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(7), .label = null } } };
    const restore: EffectRow = .{ .id = @fromBackingInt(2), .op = @fromBackingInt(2), .effect = .{ .restore_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(7) } } };
    const start: EffectRow = .{ .id = @fromBackingInt(3), .op = @fromBackingInt(3), .effect = .{ .start_computer = .{ .computer = @fromBackingInt(1) } } };

    // Without faults, everything is done.
    var plain: MockDriver = .{};
    plain.driver().issue(&restore, sink);
    try std.testing.expectEqual(core.effects.DriverOutcome.ok, outcomeOf(sink));

    // With faults that never strike, only what cannot be done fails: the checkpoint was not made.
    var careful: MockDriver = .{ .faults = .init(1, 0) };
    careful.driver().issue(&restore, sink);
    try std.testing.expectEqual(core.effects.DriverOutcome{ .failed = .unknown_checkpoint }, outcomeOf(sink));
    careful.driver().issue(&create, sink);
    try std.testing.expectEqual(core.effects.DriverOutcome.ok, outcomeOf(sink));
    careful.driver().issue(&restore, sink);
    try std.testing.expectEqual(core.effects.DriverOutcome.ok, outcomeOf(sink));
    try std.testing.expectEqual(@as(u64, 1), careful.failed);

    // With faults that always strike, everything fails, by a name the protocol has.
    var failing: MockDriver = .{ .faults = .init(1, 100) };
    for ([_]*const EffectRow{ &create, &start }) |row| {
        failing.driver().issue(row, sink);
        switch (outcomeOf(sink)) {
            .ok => return error.TestUnexpectedResult,
            .failed => {},
        }
    }
    try std.testing.expectEqual(@as(u64, 2), failing.failed);
}

test "results and observations leave the sink in the order they came" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    // A port that finished, then the drop of its computer done, then another port: the loop
    // sees them in that order, never the drop before the port it ended.
    const row: EffectRow = .{ .id = @fromBackingInt(1), .op = @fromBackingInt(1), .effect = .{ .drop_computer = .{ .computer = @fromBackingInt(1) } } };
    try sink.observe(.{ .port_finished = .{ .port = @fromBackingInt(1) } });
    try sink.complete(&row, .ok);
    try sink.observe(.{ .port_finished = .{ .port = @fromBackingInt(2) } });
    try std.testing.expectEqual(@as(u64, 1), @backingInt(sink.take().?.observation.port_finished.port));
    try std.testing.expectEqual(@as(u64, 1), @backingInt(sink.take().?.driver.effect));
    try std.testing.expectEqual(@as(u64, 2), @backingInt(sink.take().?.observation.port_finished.port));
    try std.testing.expect(sink.take() == null);

    // Results that fill their queue leave every observation its place, and both keep their order.
    var n: u64 = 1;
    while (n <= core.limits.operations) : (n += 1) {
        const r: EffectRow = .{ .id = @fromBackingInt(n), .op = @fromBackingInt(n), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1) } } };
        try sink.complete(&r, .ok);
    }
    try std.testing.expectError(error.Full, sink.complete(&row, .ok));
    var k: u64 = 1;
    while (k <= Sink.observations_capacity) : (k += 1) try sink.observe(.{ .port_finished = .{ .port = @fromBackingInt(k) } });
    n = 1;
    while (n <= core.limits.operations) : (n += 1) try std.testing.expectEqual(n, @backingInt(sink.take().?.driver.effect));
    k = 1;
    while (k <= Sink.observations_capacity) : (k += 1) try std.testing.expectEqual(k, @backingInt(sink.take().?.observation.port_finished.port));
    try std.testing.expect(sink.take() == null);
}
