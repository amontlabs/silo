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
const api = engine.api;
const sys = io.sys;

pub const EffectRow = core.EffectRow;
pub const DriverResult = core.effects.DriverResult;
pub const Observation = core.input.RawObservation;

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

/// What drivers hand back to the engine, from any thread. Results, links asked for, ports that
/// ended and helpers that exited each have a place of their own, so however many links the
/// programs inside the computers ask for, or ports they end, the answer to an effect and a
/// helper's exit always have theirs. All leave in the order they came: each is numbered as it is
/// taken in, under the lock, and `take` hands out whichever waiting has the lowest number. A port
/// that finished is never seen after the drop of its computer that came later.
pub const Sink = struct {
    mutex: sys.Mutex = .{},
    results: Queue(Numbered(DriverResult), results_capacity) = .{},
    observations: Queue(Numbered(Observation), observations_capacity) = .{},
    endings: Queue(Numbered(Observation), endings_capacity) = .{},
    /// One place per computer: the last exit seen of each, a later generation in place of an
    /// earlier one, since only the current helper's exit means anything to the engine.
    exits: [exits_capacity]?Numbered(core.input.ComputerExited) = @splat(null),
    /// The computers the engine holds: only their helpers' exits are kept. Never more than the
    /// engine holds, so never more than there are places.
    live: [core.limits.computers]core.ids.ComputerId = undefined,
    live_len: usize = 0,
    /// The number the next result or observation takes.
    next_seq: u64 = 0,
    wake: ?*sys.Wake = null,

    /// One result for every operation that can be under way: each has one effect, answered once.
    pub const results_capacity = core.limits.operations;
    /// Links asked for wait here for the loop's next turn. One that finds no room is refused,
    /// and its driver decides: what a program inside asked for, it may ask again.
    pub const observations_capacity = 64;
    /// One place for each port the engine holds: a port finishes once, so an ending already
    /// waiting is not queued twice. One that finds no room is refused, and its driver tells it
    /// again.
    pub const endings_capacity = core.limits.ports;
    /// Two places per computer: while a restore's swap is out, the helper it replaces and the one
    /// it launches both run, and either one's exit may be the one that counts.
    pub const exits_capacity = 2 * core.limits.computers;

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

    /// Takes in what a driver saw. A helper's exit is never refused.
    pub fn observe(self: *Sink, observation: Observation) error{Full}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (observation) {
            .link_requested => try self.observations.push(.{ .seq = self.next_seq, .item = observation }),
            .port_finished => {
                if (self.waiting(observation)) return;
                try self.endings.push(.{ .seq = self.next_seq, .item = observation });
            },
            .computer_exited => |e| self.exited(e),
        }
        self.next_seq += 1;
        if (self.wake) |w| w.signal();
    }

    /// Keeps `e` in one of its computer's two places: the exits of its two latest generations, a
    /// later one in place of the earliest, never one of the same generation twice. The exit of
    /// a computer the engine does not hold takes no place, so each of those it holds, never more
    /// than half the places, always finds its two.
    fn exited(self: *Sink, e: core.input.ComputerExited) void {
        if (!self.isLive(e.computer)) return;
        var free: ?usize = null;
        var mine: usize = 0;
        var earliest: ?usize = null;
        for (&self.exits, 0..) |*slot, i| {
            const held = slot.* orelse {
                if (free == null) free = i;
                continue;
            };
            if (held.item.computer != e.computer) continue;
            if (held.item.helper_gen == e.helper_gen) return;
            mine += 1;
            if (earliest) |at| {
                if (held.item.helper_gen < self.exits[at].?.item.helper_gen) earliest = i;
            } else earliest = i;
        }
        if (mine < 2) {
            // Every place taken holds one of at most two per computer the engine holds: one is
            // free.
            std.debug.assert(free != null);
            self.exits[free.?] = .{ .seq = self.next_seq, .item = e };
            return;
        }
        const at = earliest.?;
        if (self.exits[at].?.item.helper_gen < e.helper_gen) self.exits[at] = .{ .seq = self.next_seq, .item = e };
    }

    /// The computers the engine holds, as it holds them now: the loop tells the sink after
    /// every input. An exit waiting of any other is let go, and a later one is not kept.
    pub fn setLive(self: *Sink, computers: []const core.ids.ComputerId) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(computers.len <= core.limits.computers);
        @memcpy(self.live[0..computers.len], computers);
        self.live_len = computers.len;
        for (&self.exits) |*slot| {
            if (slot.*) |held| if (!self.isLive(held.item.computer)) {
                slot.* = null;
            };
        }
    }

    fn isLive(self: *const Sink, computer: core.ids.ComputerId) bool {
        return std.mem.indexOfScalar(core.ids.ComputerId, self.live[0..self.live_len], computer) != null;
    }

    /// Whether the same port's ending already waits in the sink.
    fn waiting(self: *const Sink, ending: Observation) bool {
        var i: usize = 0;
        while (i < self.endings.len) : (i += 1) {
            const queued = &self.endings.items[(self.endings.head + i) % endings_capacity].item;
            const same = switch (ending) {
                .port_finished => |p| switch (queued.*) {
                    .port_finished => |q| p.port == q.port,
                    .link_requested, .computer_exited => false,
                },
                .link_requested, .computer_exited => false,
            };
            if (same) return true;
        }
        return false;
    }

    /// Takes the oldest result or observation, whichever came first.
    pub fn take(self: *Sink) ?Pending {
        self.mutex.lock();
        defer self.mutex.unlock();
        const From = union(enum) { results, observations, endings, exit: usize };
        var oldest: u64 = std.math.maxInt(u64);
        var from: ?From = null;
        if (self.results.peek()) |r| {
            oldest = r.seq;
            from = .results;
        }
        if (self.observations.peek()) |o| if (o.seq < oldest) {
            oldest = o.seq;
            from = .observations;
        };
        if (self.endings.peek()) |e| if (e.seq < oldest) {
            oldest = e.seq;
            from = .endings;
        };
        for (self.exits, 0..) |slot, i| if (slot) |e| if (e.seq < oldest) {
            oldest = e.seq;
            from = .{ .exit = i };
        };
        return switch (from orelse return null) {
            .results => .{ .driver = self.results.pop().?.item },
            .observations => .{ .observation = self.observations.pop().?.item },
            .endings => .{ .observation = self.endings.pop().?.item },
            .exit => |i| blk: {
                const e = self.exits[i].?.item;
                self.exits[i] = null;
                break :blk .{ .observation = .{ .computer_exited = e } };
            },
        };
    }
};

/// What a driver may read of the engine while it is handed an effect: the core's state and the
/// value of a secret. Both are valid only on the engine's thread, during `issue`: a driver copies
/// out what it needs there, and never keeps the state, nor reads it from another thread.
pub const EngineView = struct {
    ctx: *anyopaque,
    state_fn: *const fn (ctx: *anyopaque) *const core.State,
    /// Copies the value of secret `id` into `out` and returns it, or null when the engine holds
    /// no value of it or `out` is too short. The driver wipes `out` once it sent the value.
    secret_value_fn: *const fn (ctx: *anyopaque, id: core.ids.SecretId, out: []u8) ?[]const u8,

    pub fn state(self: EngineView) *const core.State {
        return self.state_fn(self.ctx);
    }

    pub fn secretValue(self: EngineView, id: core.ids.SecretId, out: []u8) ?[]const u8 {
        return self.secret_value_fn(self.ctx, id, out);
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
    /// before the engine stops: a driver that answers later never holds a sink that is gone. The
    /// call with null returns only once no call of the driver into the sink is under way, for
    /// the engine frees the sink right after it.
    attach_fn: ?*const fn (ctx: *anyopaque, sink: ?*Sink) void = null,
    /// Gives the driver the engine's view once it is attached, and takes it back, with null,
    /// before the engine stops. A driver that reads nothing of the engine has none.
    view_fn: ?*const fn (ctx: *anyopaque, view: ?EngineView) void = null,
    /// How a Mac reaches computer `computer`, named `name`, over SSH: null when its name is no
    /// alias ssh takes. A driver with no SSH has none, and the engine says it is not supported.
    ssh_info_fn: ?*const fn (ctx: *anyopaque, computer: core.ids.ComputerId, name: []const u8) ?api.SshInfo = null,
    /// The alias alone, as `ssh_info_fn` gives it, read from nothing but the name: what every
    /// computer's summary holds.
    ssh_alias_fn: ?*const fn (ctx: *anyopaque, computer: core.ids.ComputerId, name: []const u8) ?api.SshAlias = null,
    /// Whether the record of a computer this driver runs holds the file changes its checkpoints
    /// are compared by: the disk tap's `file_change` facts.
    supports_diff: bool = false,

    pub fn issue(self: Driver, row: *const EffectRow, sink: *Sink) void {
        self.issue_fn(self.ctx, row, sink);
    }

    pub fn attach(self: Driver, sink: ?*Sink) void {
        if (self.attach_fn) |f| f(self.ctx, sink);
    }

    pub fn setView(self: Driver, view: ?EngineView) void {
        if (self.view_fn) |f| f(self.ctx, view);
    }
};

/// The driver that carries effects out with the helpers of the Mac.
pub const helper = @import("helper.zig");
pub const HelperDriver = helper.HelperDriver;

test {
    _ = helper;
}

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
        .open_link, .open_port, .close_port => .helper,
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
/// it answers as a real driver may: some effects fail, and a computer is restored or forked only
/// from a checkpoint it made of that computer, or of a computer it descends from, up to the
/// checkpoint its fork was made from.
pub const MockDriver = struct {
    mutex: sys.Mutex = .{},
    mode: Mode = .complete,
    held: [core.limits.operations]EffectRow = undefined,
    held_len: usize = 0,
    issued: u64 = 0,
    sink: ?*Sink = null,
    faults: ?Faults = null,
    /// The checkpoints it made, each of the computer it was taken of, and the forks it made, each
    /// with what it was made from: they stand for the catalog on disk.
    made: [made_max]Made = undefined,
    made_len: usize = 0,
    forks: [made_max]Fork = undefined,
    forks_len: usize = 0,
    /// Effects it answered with a failure.
    failed: u64 = 0,

    pub const Mode = enum { complete, hold };
    pub const made_max = 4096;
    pub const Made = struct { checkpoint: core.ids.CheckpointId, computer: core.ids.ComputerId };
    pub const Fork = struct { fork: core.ids.ComputerId, source: core.ids.ComputerId, checkpoint: core.ids.CheckpointId };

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

    /// The computer `checkpoint` was taken of, when the driver made it.
    fn ownerOf(self: *const MockDriver, checkpoint: core.ids.CheckpointId) ?core.ids.ComputerId {
        for (self.made[0..self.made_len]) |m| {
            if (m.checkpoint == checkpoint) return m.computer;
        }
        return null;
    }

    fn forkOf(self: *const MockDriver, computer: core.ids.ComputerId) ?Fork {
        for (self.forks[0..self.forks_len]) |f| {
            if (f.fork == computer) return f;
        }
        return null;
    }

    /// Whether `computer` holds `checkpoint` on disk: one taken of it, or one its source held
    /// when the fork was made. Checkpoints are numbered in the order they are taken, so its
    /// source's holds up to the one the fork was made from, and no later one.
    fn holds(self: *const MockDriver, computer: core.ids.ComputerId, checkpoint: core.ids.CheckpointId) bool {
        const owner = self.ownerOf(checkpoint) orelse return false;
        var at = computer;
        var last: ?u64 = null;
        // A fork is made after its source, so the walk ends within one step per fork.
        for (0..self.forks_len + 1) |_| {
            if (owner == at) return if (last) |l| @backingInt(checkpoint) <= l else true;
            const f = self.forkOf(at) orelse return false;
            at = f.source;
            last = @min(last orelse @backingInt(f.checkpoint), @backingInt(f.checkpoint));
        }
        return false;
    }

    /// What the driver answers to `effect`. Asked again about a checkpoint or a fork it made, it
    /// answers the same: a driver treats an effect it has seen as the same request.
    fn answer(self: *MockDriver, effect: *const core.Effect) core.effects.DriverOutcome {
        const faults = if (self.faults) |*f| f else return .ok;
        const random = faults.prng.random();
        switch (effect.*) {
            .create_checkpoint => |*e| {
                if (self.ownerOf(e.checkpoint) != null) return .ok;
                if (self.made_len == made_max or random.uintLessThan(u8, 100) < faults.percent) return .{ .failed = .disk_too_small };
                self.made[self.made_len] = .{ .checkpoint = e.checkpoint, .computer = e.computer };
                self.made_len += 1;
                return .ok;
            },
            .restore_checkpoint => |e| if (!self.holds(e.computer, e.checkpoint)) return .{ .failed = .unknown_checkpoint },
            .fork_computer => |*e| {
                if (self.forkOf(e.fork) != null) return .ok;
                if (!self.holds(e.source, e.checkpoint)) return .{ .failed = .unknown_checkpoint };
                if (self.forks_len == made_max or random.uintLessThan(u8, 100) < faults.percent) return .{ .failed = .disk_too_small };
                self.forks[self.forks_len] = .{ .fork = e.fork, .source = e.source, .checkpoint = e.checkpoint };
                self.forks_len += 1;
                return .ok;
            },
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
            .open_link, .open_port, .close_port => {},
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
                    .failed, .gave_up => self.failed += 1,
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
        // Held until the observation is in the sink: `attach(null)` waits for it, so the engine
        // frees its sink with nothing left to come.
        self.mutex.lock();
        defer self.mutex.unlock();
        try (self.sink orelse return error.NoSink).observe(observation);
    }
};

test "the local driver completes metadata and fails what needs a helper" {
    var sink: Sink = .{};
    var local: LocalDriver = .{};
    const d = local.driver();
    const meta: EffectRow = .{ .id = @fromBackingInt(1), .op = @fromBackingInt(1), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1), .holders = .{} } } };
    d.issue(&meta, &sink);
    const vm: EffectRow = .{ .id = @fromBackingInt(2), .op = @fromBackingInt(2), .effect = .{ .start_computer = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .policy_epoch = 0 } } };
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
    const asked: Observation = .{ .link_requested = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .url = try engine.api.Url.init("https://example.com") } };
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
        const row: EffectRow = .{ .id = @fromBackingInt(n), .op = @fromBackingInt(n), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1), .holders = .{} } } };
        sink.complete(&row, .ok) catch |err| switch (err) {
            error.Full => {
                std.debug.print("the result of effect {d} was refused: the sink is full of {d} observations\n", .{ n, taken });
                return error.TestUnexpectedResult;
            },
        };
    }
    // One answer more than there can be operations is refused: it is not one of theirs.
    const extra: EffectRow = .{ .id = @fromBackingInt(n), .op = @fromBackingInt(n), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1), .holders = .{} } } };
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

test "a flood of links never keeps out a port that finished or a helper that exited" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    const asked: Observation = .{ .link_requested = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .url = try engine.api.Url.init("https://example.com") } };
    while (true) sink.observe(asked) catch |err| switch (err) {
        error.Full => break,
    };
    // Every port the engine can hold finishes, and every computer's helper exits: each finds
    // its place, and one told twice takes it once.
    var p: u64 = 1;
    while (p <= core.limits.ports) : (p += 1) {
        try sink.observe(.{ .port_finished = .{ .port = @fromBackingInt(p) } });
        try sink.observe(.{ .port_finished = .{ .port = @fromBackingInt(p) } });
    }
    var held: [core.limits.computers]core.ids.ComputerId = undefined;
    for (&held, 0..) |*id, i| id.* = @fromBackingInt(i + 1);
    sink.setLive(&held);
    var c: u64 = 1;
    while (c <= core.limits.computers) : (c += 1) {
        try sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(c), .helper_gen = 1 } });
        try sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(c), .helper_gen = 1 } });
    }
    var endings: usize = 0;
    while (sink.take()) |pending| switch (pending) {
        .observation => |o| switch (o) {
            .port_finished, .computer_exited => endings += 1,
            .link_requested => {},
        },
        .driver => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, core.limits.ports + core.limits.computers), endings);
    // Each computer's place holds its last exit: the second of each replaced the first.
}

test "a helper's exit always finds its place, however many ports ended before it" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    // Short one-shot ports end, more than there are places, each of a port the engine may no
    // longer hold.
    var p: u64 = 1;
    while (p <= 4 * (core.limits.ports + core.limits.computers)) : (p += 1) {
        sink.observe(.{ .port_finished = .{ .port = @fromBackingInt(p) } }) catch |err| switch (err) {
            error.Full => {},
        };
    }
    // Every computer's helper exits, then the one of the next generation: none is refused, and
    // both are kept.
    var held: [core.limits.computers]core.ids.ComputerId = undefined;
    for (&held, 0..) |*id, i| id.* = @fromBackingInt(i + 1);
    sink.setLive(&held);
    var c: u64 = 1;
    while (c <= core.limits.computers) : (c += 1) {
        try sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(c), .helper_gen = 1 } });
        try sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(c), .helper_gen = 2 } });
    }
    var exits: usize = 0;
    while (sink.take()) |pending| switch (pending) {
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                exits += 1;
                try std.testing.expect(e.helper_gen == 1 or e.helper_gen == 2);
            },
            .port_finished, .link_requested => {},
        },
        .driver => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2 * core.limits.computers), exits);
}

test "a computer dropped long ago never takes a live computer's place, however many were dropped since" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    // Many more computers are made and dropped than the sink has places.
    var dropped: u64 = 1;
    while (dropped <= 4 * core.limits.computers) : (dropped += 1) {
        sink.setLive(&.{@fromBackingInt(dropped)});
        sink.setLive(&.{});
    }
    // The engine holds a full set of computers, and each one's helper exits.
    var live: [core.limits.computers]core.ids.ComputerId = undefined;
    for (&live, 0..) |*id, i| id.* = @fromBackingInt(1000 + i);
    sink.setLive(&live);
    for (live) |id| try sink.observe(.{ .computer_exited = .{ .computer = id, .helper_gen = 1 } });
    // A late exit of the first computer dropped.
    try sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(1), .helper_gen = 1 } });
    var seen: usize = 0;
    while (sink.take()) |pending| switch (pending) {
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                try std.testing.expect(@backingInt(e.computer) >= 1000);
                seen += 1;
            },
            .port_finished, .link_requested => return error.TestUnexpectedResult,
        },
        .driver => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, core.limits.computers), seen);
}

test "a dropped computer's exit gives way to a live one's, never the other way round" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    // Every place holds the exit of a computer the engine holds.
    var live: [core.limits.computers]core.ids.ComputerId = undefined;
    for (&live, 0..) |*id, i| id.* = @fromBackingInt(i + 1);
    sink.setLive(&live);
    for (live) |id| try sink.observe(.{ .computer_exited = .{ .computer = id, .helper_gen = 1 } });
    // The last is dropped, and the engine makes another, whose helper exits too.
    const replacement: core.ids.ComputerId = @fromBackingInt(core.limits.computers + 1);
    live[live.len - 1] = replacement;
    sink.setLive(&live);
    try sink.observe(.{ .computer_exited = .{ .computer = replacement, .helper_gen = 1 } });
    // A late exit of the computer dropped takes no place.
    try sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(core.limits.computers), .helper_gen = 2 } });
    var seen: [core.limits.computers + 2]bool = @splat(false);
    while (sink.take()) |pending| switch (pending) {
        .observation => |o| switch (o) {
            .computer_exited => |e| seen[@backingInt(e.computer)] = true,
            .port_finished, .link_requested => return error.TestUnexpectedResult,
        },
        .driver => return error.TestUnexpectedResult,
    };
    var c: u64 = 1;
    while (c < core.limits.computers) : (c += 1) try std.testing.expect(seen[c]);
    try std.testing.expect(seen[core.limits.computers + 1]);
    try std.testing.expect(!seen[core.limits.computers]);
}

test "both helpers of a computer whose swap is out keep their exits: the one it replaces and the one it launches" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    var live: [core.limits.computers]core.ids.ComputerId = undefined;
    for (&live, 0..) |*id, i| id.* = @fromBackingInt(i + 1);
    sink.setLive(&live);
    // Every computer is being restored: the helper the swap replaces and the one it launches
    // both exit before the loop takes anything. An older one's late exit is told too.
    for (live) |id| {
        try sink.observe(.{ .computer_exited = .{ .computer = id, .helper_gen = 4 } });
        try sink.observe(.{ .computer_exited = .{ .computer = id, .helper_gen = 5 } });
        try sink.observe(.{ .computer_exited = .{ .computer = id, .helper_gen = 3 } });
    }
    var seen: [core.limits.computers + 1][2]bool = @splat(.{ false, false });
    var count: usize = 0;
    while (sink.take()) |pending| switch (pending) {
        .observation => |o| switch (o) {
            .computer_exited => |e| {
                count += 1;
                try std.testing.expect(e.helper_gen == 4 or e.helper_gen == 5);
                seen[@backingInt(e.computer)][e.helper_gen - 4] = true;
            },
            .port_finished, .link_requested => return error.TestUnexpectedResult,
        },
        .driver => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2 * core.limits.computers), count);
    for (live) |id| try std.testing.expect(seen[@backingInt(id)][0] and seen[@backingInt(id)][1]);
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
    const create: EffectRow = .{ .id = @fromBackingInt(1), .op = @fromBackingInt(1), .effect = .{ .create_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(7), .label = null, .trigger = .asked } } };
    const restore: EffectRow = .{ .id = @fromBackingInt(2), .op = @fromBackingInt(2), .effect = .{ .restore_checkpoint = .{ .computer = @fromBackingInt(1), .checkpoint = @fromBackingInt(7), .save = @fromBackingInt(8), .helper_gen = 1 } } };
    const start: EffectRow = .{ .id = @fromBackingInt(3), .op = @fromBackingInt(3), .effect = .{ .start_computer = .{ .computer = @fromBackingInt(1), .helper_gen = 1, .policy_epoch = 0 } } };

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
            .ok, .gave_up => return error.TestUnexpectedResult,
            .failed => {},
        }
    }
    try std.testing.expectEqual(@as(u64, 2), failing.failed);
}

test "a mock driver with faults restores or forks a computer only from a checkpoint it holds" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    var mock: MockDriver = .{ .faults = .init(1, 0) };
    const d = mock.driver();
    var next: u64 = 0;
    const Ask = struct {
        fn outcome(dr: Driver, sk: *Sink, id: *u64, effect: core.Effect) core.effects.DriverOutcome {
            id.* += 1;
            const row: EffectRow = .{ .id = @fromBackingInt(id.*), .op = @fromBackingInt(id.*), .effect = effect };
            dr.issue(&row, sk);
            return sk.take().?.driver.outcome;
        }
    };
    const ok: core.effects.DriverOutcome = .ok;
    const unknown: core.effects.DriverOutcome = .{ .failed = .unknown_checkpoint };
    const c = struct {
        fn id(n: u64) core.ids.ComputerId {
            return @fromBackingInt(n);
        }
        fn cp(n: u64) core.ids.CheckpointId {
            return @fromBackingInt(n);
        }
    };
    const name = try engine.api.ComputerName.init("f");
    // Computers 1 and 2 are peers, each set up from nothing: checkpoints 1 and 3 are of 1, 2 of 2.
    for ([_][2]u64{ .{ 1, 1 }, .{ 2, 2 }, .{ 1, 3 } }) |made| {
        try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .create_checkpoint = .{ .computer = c.id(made[0]), .checkpoint = c.cp(made[1]), .label = null, .trigger = .asked } }));
    }
    // A computer goes back to its own checkpoint, never to a peer's.
    try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(1), .checkpoint = c.cp(1), .save = c.cp(99), .helper_gen = 1 } }));
    try std.testing.expectEqual(unknown, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(1), .checkpoint = c.cp(2), .save = c.cp(99), .helper_gen = 1 } }));
    try std.testing.expectEqual(unknown, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(2), .checkpoint = c.cp(1), .save = c.cp(99), .helper_gen = 1 } }));
    // A fork is made of a computer from its own checkpoint, never from a peer's.
    try std.testing.expectEqual(unknown, Ask.outcome(d, sink, &next, .{ .fork_computer = .{ .source = c.id(2), .checkpoint = c.cp(1), .fork = c.id(3), .name = name } }));
    try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .fork_computer = .{ .source = c.id(1), .checkpoint = c.cp(1), .fork = c.id(4), .name = name } }));
    // Computer 4, a fork of 1 at checkpoint 1, holds 1, and its own 4; not 3, which 1 took after
    // the fork, nor 2, of a peer.
    try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .create_checkpoint = .{ .computer = c.id(4), .checkpoint = c.cp(4), .label = null, .trigger = .asked } }));
    try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(4), .checkpoint = c.cp(1), .save = c.cp(99), .helper_gen = 1 } }));
    try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(4), .checkpoint = c.cp(4), .save = c.cp(99), .helper_gen = 1 } }));
    try std.testing.expectEqual(unknown, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(4), .checkpoint = c.cp(3), .save = c.cp(99), .helper_gen = 1 } }));
    try std.testing.expectEqual(unknown, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(4), .checkpoint = c.cp(2), .save = c.cp(99), .helper_gen = 1 } }));
    // A fork of the fork, from its source's checkpoint, holds what its source held.
    try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .fork_computer = .{ .source = c.id(4), .checkpoint = c.cp(1), .fork = c.id(5), .name = name } }));
    try std.testing.expectEqual(ok, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(5), .checkpoint = c.cp(1), .save = c.cp(99), .helper_gen = 1 } }));
    try std.testing.expectEqual(unknown, Ask.outcome(d, sink, &next, .{ .restore_checkpoint = .{ .computer = c.id(5), .checkpoint = c.cp(4), .save = c.cp(99), .helper_gen = 1 } }));
    try std.testing.expectEqual(unknown, Ask.outcome(d, sink, &next, .{ .fork_computer = .{ .source = c.id(5), .checkpoint = c.cp(3), .fork = c.id(6), .name = name } }));
}

test "a mock driver's observation under way holds up the engine taking its sink back" {
    const sink = try std.testing.allocator.create(Sink);
    defer std.testing.allocator.destroy(sink);
    sink.* = .{};
    var mock: MockDriver = .{};
    mock.driver().attach(sink);
    const Threads = struct {
        fn observe(m: *MockDriver) void {
            m.observe(.{ .port_finished = .{ .port = @fromBackingInt(1) } }) catch |err| switch (err) {
                error.Full, error.NoSink => {},
            };
        }
        fn detach(m: *MockDriver, done: *std.atomic.Value(bool)) void {
            m.driver().attach(null);
            done.store(true, .release);
        }
    };
    // The sink is busy: the observation waits for it, on the driver's thread.
    sink.mutex.lock();
    const observer = try std.Thread.spawn(.{}, Threads.observe, .{&mock});
    sys.sleepMs(100);
    // The engine stops: once `attach(null)` returns, it frees the sink.
    var detached: std.atomic.Value(bool) = .init(false);
    const detacher = try std.Thread.spawn(.{}, Threads.detach, .{ &mock, &detached });
    sys.sleepMs(100);
    const returned_first = detached.load(.acquire);
    sink.mutex.unlock();
    observer.join();
    detacher.join();
    if (returned_first) {
        std.debug.print("the sink was taken back while an observation was still to be put in it\n", .{});
        return error.TestUnexpectedResult;
    }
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
        const r: EffectRow = .{ .id = @fromBackingInt(n), .op = @fromBackingInt(n), .effect = .{ .delete_secret = .{ .secret = @fromBackingInt(1), .holders = .{} } } };
        try sink.complete(&r, .ok);
    }
    try std.testing.expectError(error.Full, sink.complete(&row, .ok));
    var k: u32 = 1;
    while (k <= Sink.observations_capacity) : (k += 1) try sink.observe(.{ .link_requested = .{ .computer = @fromBackingInt(1), .helper_gen = k, .url = try engine.api.Url.init("https://example.com") } });
    n = 1;
    while (n <= core.limits.operations) : (n += 1) try std.testing.expectEqual(n, @backingInt(sink.take().?.driver.effect));
    k = 1;
    while (k <= Sink.observations_capacity) : (k += 1) try std.testing.expectEqual(k, sink.take().?.observation.link_requested.helper_gen);
    try std.testing.expect(sink.take() == null);
}
