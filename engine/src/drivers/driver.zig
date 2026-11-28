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

/// What drivers hand back to the engine, from any thread.
pub const Sink = struct {
    mutex: sys.Mutex = .{},
    items: [capacity]Pending = undefined,
    head: usize = 0,
    len: usize = 0,
    wake: ?*sys.Wake = null,

    /// One result for every effect that can be under way, and room for observations.
    pub const capacity = core.limits.effects + 64;

    pub const Pending = union(enum) {
        driver: DriverResult,
        observation: Observation,
    };

    fn push(self: *Sink, item: Pending) error{Full}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.len == capacity) return error.Full;
        self.items[(self.head + self.len) % capacity] = item;
        self.len += 1;
        if (self.wake) |w| w.signal();
    }

    pub fn complete(self: *Sink, row: *const EffectRow, outcome: core.effects.DriverOutcome) error{Full}!void {
        try self.push(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = outcome } });
    }

    pub fn observe(self: *Sink, observation: Observation) error{Full}!void {
        try self.push(.{ .observation = observation });
    }

    /// Takes the oldest item, if any.
    pub fn take(self: *Sink) ?Pending {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.len == 0) return null;
        const item = self.items[self.head];
        self.head = (self.head + 1) % capacity;
        self.len -= 1;
        return item;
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

/// A driver for tests: it completes every effect, at once or when the test says.
pub const MockDriver = struct {
    mutex: sys.Mutex = .{},
    mode: Mode = .complete,
    held: [core.limits.effects]EffectRow = undefined,
    held_len: usize = 0,
    issued: u64 = 0,
    sink: ?*Sink = null,

    pub const Mode = enum { complete, hold };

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

    fn issue(ctx: *anyopaque, row: *const EffectRow, sink: *Sink) void {
        const self: *MockDriver = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.issued += 1;
        switch (self.mode) {
            .complete => sink.complete(row, .ok) catch |err| switch (err) {
                error.Full => @panic("mock driver: sink full"),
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
