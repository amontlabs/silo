//! The simulated world: the core, and around it what the engine's loop gives it. A transport that
//! checks and seals each message, a disk with a saved state and a log, drivers that answer when
//! and as they are told, a clock, callers with their sessions, and clients that follow the
//! engine's events.
//!
//! The world applies one action at a time (`actions.Action`) and decides nothing by chance: the
//! action says what goes wrong. After every input the core took, the world checks every safety
//! law (`laws.zig`): those read from the one transition, and those that need the disk and the
//! clients it holds. On `settle` the faults stop and it checks every liveness law within its
//! number.

const std = @import("std");
const engine = @import("engine");
const same = @import("same.zig");
const laws = @import("laws.zig");
const reads = @import("reads.zig");
const actions = @import("actions.zig");
const gen = @import("gen.zig");
const coverage = @import("coverage.zig");

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const codec = core.codec;
const limits = core.limits;
const State = core.State;
const Projection = core.projection.Projection;
const Follower = core.projection.Follower;
const DriverResult = core.effects.DriverResult;
const DriverOutcome = core.effects.DriverOutcome;
const Action = actions.Action;
const Pick = actions.Pick;

/// Slots of the simulated log. The engine saves before the log is full, and writes the next
/// save's slots over the older ones from the first slot.
const log_slots = 256;
/// The key of the transport's digest of secret values.
const secret_key: [32]u8 = @splat(0x5e);
/// The first history's number, less one.
const first_history: u128 = 0x5b1e_0000_0000_0000;
/// How many of the results the engine took the drivers remember, to send one again.
const delivered_max = 64;

pub const Violation = struct {
    law: laws.Law,
    detail: []const u8,
    /// The action during which the law broke, counted from 0.
    step: u64,
};

pub const Options = struct {
    clients: usize = 3,
    /// A fault planted in the loop around the core, to show its law catches it.
    plant: ?laws.Planted = null,
};

/// The checkpoint driver's catalog, which stands for the one on disk: the checkpoints it made.
/// A restore or a fork of any other checkpoint fails with `unknown_checkpoint`, whatever the
/// driver was told to answer and however many failed checkpoints the core still remembers.
pub const Catalog = struct {
    made: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn deinit(c: *Catalog, gpa: std.mem.Allocator) void {
        c.made.deinit(gpa);
    }

    pub fn clear(c: *Catalog) void {
        c.made.clearRetainingCapacity();
    }

    /// The driver's answer to `effect`, when it is told to answer `wanted`. Asked again about a
    /// checkpoint it made, it answers the same, as a driver keyed by what it makes does.
    pub fn answer(c: *Catalog, gpa: std.mem.Allocator, effect: *const core.Effect, wanted: DriverOutcome) error{OutOfMemory}!DriverOutcome {
        switch (effect.*) {
            .create_checkpoint => |e| {
                if (c.made.contains(ids.raw(e.checkpoint))) return .ok;
                switch (wanted) {
                    .ok => try c.made.put(gpa, ids.raw(e.checkpoint), {}),
                    .failed, .gave_up => {},
                }
            },
            .restore_checkpoint => |e| if (!c.made.contains(ids.raw(e.checkpoint))) return .{ .failed = .unknown_checkpoint },
            .fork_computer => |e| if (!c.made.contains(ids.raw(e.checkpoint))) return .{ .failed = .unknown_checkpoint },
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
            .open_link, .open_port, .close_port => {},
        }
        return wanted;
    }
};

pub fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
    return .{
        .version = api.version,
        .kind = kind,
        .body_size = @intCast(body.len),
        .body_crc = api.crc32c(body),
        .session = session,
        .number = number,
    };
}

const Key = struct { history: u128, seq: u64 };

/// A call a caller made and has no reply to yet.
const Pending = struct { number: u64, call: api.MutationCall };
/// The last call of a caller the engine carried out, and the reply it gave first.
const First = struct { call: api.MutationCall, reply: api.Reply };

const Client = struct {
    session: ?ids.SessionId = null,
    session_history: u128 = 0,
    next_number: u64 = 1,
    /// The highest number of this session the engine carried out.
    carried_out: u64 = 0,
    has_pending: bool = false,
    pending: *Pending,
    has_first: bool = false,
    first: *First,
    follower: *Follower,
    connected: bool = true,
};

/// An effect a driver has not answered yet.
const Asked = struct {
    row: core.EffectRow,
    /// The step at which it was asked.
    step: u64,
    /// The engine stopped and started since it asked.
    restarted: bool,
};

/// What a driver's result says of a computer's policy: a change applied or failed, or a start's
/// helper that read it whole.
const PolicyAnswer = struct {
    computer: ids.ComputerId,
    op: ids.OperationId,
    epoch: u64,
    whole: bool,
    ok: bool,
};

fn policyAnswered(state: *const core.State, in: *const core.input.Body) ?PolicyAnswer {
    const r = switch (in.*) {
        .driver => |r| r,
        .register, .request, .observation, .clock => return null,
    };
    const op = laws.rowOf(&state.operations, r.op) orelse return null;
    if (op.effect != r.effect) return null;
    const ok = switch (r.outcome) {
        .ok => true,
        .failed, .gave_up => false,
    };
    return switch (op.work) {
        .set_mode => |w| .{ .computer = w.change.computer, .op = op.id, .epoch = w.epoch, .whole = false, .ok = ok },
        .allow_host, .revoke_host => |*w| .{ .computer = w.change.computer, .op = op.id, .epoch = w.epoch, .whole = false, .ok = ok },
        .attach_secret => |*w| .{ .computer = w.change.computer, .op = op.id, .epoch = w.epoch, .whole = false, .ok = ok },
        .detach_secret => |w| .{ .computer = w.change.computer, .op = op.id, .epoch = w.epoch, .whole = false, .ok = ok },
        .control => |w| switch (w.control) {
            .start => if (ok) .{ .computer = w.computer, .op = op.id, .epoch = w.policy_epoch, .whole = true, .ok = true } else null,
            .stop, .pause, .@"resume", .drop => null,
        },
        else => null,
    };
}

/// What a driver's result says of the helper that runs in a computer: one launched, of its
/// generation, or none any more.
const HelperChange = struct { computer: ids.ComputerId, gen: ?u32 };

fn helperChanged(state: *const core.State, in: *const core.input.Body) ?HelperChange {
    const r = switch (in.*) {
        .driver => |r| r,
        .register, .request, .observation, .clock => return null,
    };
    const op = laws.rowOf(&state.operations, r.op) orelse return null;
    if (op.effect != r.effect) return null;
    // A driver that gave up may have done what it was asked: its helper is taken to run.
    const done = switch (r.outcome) {
        .ok, .gave_up => true,
        .failed => false,
    };
    if (!done) return null;
    return switch (op.effectRow().effect) {
        .start_computer => |e| .{ .computer = e.computer, .gen = e.helper_gen },
        .restore_checkpoint => |e| switch (op.work) {
            .restore => |w| if (w.before == .running or w.before == .paused) .{ .computer = e.computer, .gen = e.helper_gen } else null,
            else => null,
        },
        .stop_computer, .drop_computer => |ref| if (r.outcome == .ok) .{ .computer = ref.computer, .gen = null } else null,
        else => null,
    };
}

/// Whether `effect` makes a checkpoint, restores one or forks one.
fn checkpointWork(effect: *const core.Effect) bool {
    return switch (effect.*) {
        .create_checkpoint, .restore_checkpoint, .fork_computer => true,
        else => false,
    };
}

/// One helper of one computer.
const Helper = struct {
    computer: ids.ComputerId,
    gen: u32,
    /// The engine showed the computer without a helper since, no operation holding it.
    shown_gone: bool = false,
};

const Fed = union(enum) {
    /// Validation refused the input; it never reached the core.
    refused: api.ErrorCode,
    /// The engine stopped before the input reached the disk, or a law broke.
    lost,
    applied: struct { out: core.Outputs, reply_lost: bool },
};

pub fn World(comptime core_fault: core.Planted) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        /// Holds the world itself and every buffer of a fixed size.
        arena: std.heap.ArenaAllocator = undefined,
        options: Options,
        cov: coverage.Coverage = .{},
        violation: ?Violation = null,

        /// The engine's state, in memory.
        state: *State,
        /// What the disk holds, applied: the saved state and every slot of the log after it.
        shadow: *State,
        /// Where a state read back is held against the one written.
        back: *State,
        before: *laws.Before,
        /// A client that applies every event of every input.
        lockstep: *Follower,
        scratch_view: *Projection,
        batch: *core.events.Batch,
        /// The saved state, as bytes, and where it is written again.
        save_a: []u8,
        save_b: []u8,
        saved_len: usize = 0,
        save_number: u64 = 0,
        slot_buf: *[limits.log_slot_size]u8,
        /// The log, a ring of slots of full size, as on disk.
        log: []([limits.log_slot_size]u8),
        log_views: [][]const u8,
        /// Where the next slot is written, and how far the log was ever written.
        log_pos: usize = 0,
        log_high: usize = 0,

        /// What a client is sent of each state the engine was in, by history and event number.
        digests: std.AutoHashMapUnmanaged(Key, u64) = .empty,
        clients: []Client,
        asked: std.ArrayList(Asked) = .empty,
        asked_again: std.ArrayList(Asked) = .empty,
        delivered: std.ArrayList(DriverResult) = .empty,
        catalog: Catalog = .{},
        /// The helpers seen gone, each by its computer and generation: a helper that exited
        /// tells nothing more.
        dead: std.ArrayList(Helper) = .empty,
        /// What the drivers answered of each computer's policy changes, by computer: the
        /// numbers applied, failed and read whole, as a helper told them.
        policies: std.AutoHashMapUnmanaged(u64, laws.ToldPolicy) = .empty,
        /// The generation of the helper that runs in each computer, as its drivers launched
        /// it: a start's, or a restore's swap of a computer that ran. Gone once it exits, or is
        /// stopped or dropped.
        live: std.AutoHashMapUnmanaged(u64, u32) = .empty,
        next_history: u128 = first_history,
        awake: u64 = 0,

        request: *api.Request,
        call: *api.MutationCall,
        seal_scratch: *api.Request,
        seal_buf: []u8,
        body_buf: []u8,
        answer_a: *reads.Answer,
        answer_b: *reads.Answer,
        read: *api.ReadCall,

        pub fn init(gpa: std.mem.Allocator, options: Options) !*Self {
            if (options.clients == 0 or options.clients > 8) return error.InvalidOptions;
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            errdefer arena_state.deinit();
            const arena = arena_state.allocator();
            const clients = try arena.alloc(Client, options.clients);
            for (clients) |*c| {
                c.* = .{
                    .pending = try arena.create(Pending),
                    .first = try arena.create(First),
                    .follower = try arena.create(Follower),
                };
            }
            const w = try arena.create(Self);
            w.* = .{
                .gpa = gpa,
                .options = options,
                .state = try arena.create(State),
                .shadow = try arena.create(State),
                .back = try arena.create(State),
                .before = try arena.create(laws.Before),
                .lockstep = try arena.create(Follower),
                .scratch_view = try arena.create(Projection),
                .batch = try arena.create(core.events.Batch),
                .save_a = try arena.alloc(u8, codec.state_size_max),
                .save_b = try arena.alloc(u8, codec.state_size_max),
                .slot_buf = try arena.create([limits.log_slot_size]u8),
                .log = try arena.alloc([limits.log_slot_size]u8, log_slots),
                .log_views = try arena.alloc([]const u8, log_slots),
                .clients = clients,
                .request = try arena.create(api.Request),
                .call = try arena.create(api.MutationCall),
                .seal_scratch = try arena.create(api.Request),
                .seal_buf = try arena.alloc(u8, api.body_size_max),
                .body_buf = try arena.alloc(u8, api.body_size_max),
                .answer_a = try arena.create(reads.Answer),
                .answer_b = try arena.create(reads.Answer),
                .read = try arena.create(api.ReadCall),
            };
            w.arena = arena_state;
            for (w.log, w.log_views) |*slot, *view| view.* = slot;
            try w.reset();
            return w;
        }

        pub fn deinit(w: *Self) void {
            const gpa = w.gpa;
            w.digests.deinit(gpa);
            w.asked.deinit(gpa);
            w.dead.deinit(gpa);
            var it = w.policies.valueIterator();
            while (it.next()) |p| p.failed.deinit(gpa);
            w.policies.deinit(gpa);
            w.live.deinit(gpa);
            w.asked_again.deinit(gpa);
            w.delivered.deinit(gpa);
            w.catalog.deinit(gpa);
            var arena = w.arena;
            arena.deinit();
        }

        /// Starts the world again from nothing: an engine with no state, an empty disk, and
        /// callers and clients that know nothing.
        pub fn reset(w: *Self) !void {
            w.cov = .{};
            w.violation = null;
            for (w.log) |*slot| @memset(slot, 0);
            w.log_pos = 0;
            w.log_high = 0;
            w.digests.clearRetainingCapacity();
            w.next_history = first_history;
            w.awake = 0;
            for (w.clients) |*c| {
                c.session = null;
                c.session_history = 0;
                c.next_number = 1;
                c.carried_out = 0;
                c.has_pending = false;
                c.has_first = false;
                c.connected = true;
            }
            try w.newHistory();
            for (w.clients) |*c| c.follower.resetTo(w.lockstep.view());
        }

        /// Applies one action.
        pub fn apply(w: *Self, action: *const Action) !void {
            if (w.violation != null) return;
            switch (action.*) {
                .call => |*a| try w.doCall(a),
                .register => |a| try w.registerOnce(a.client % w.clients.len, a.origin, a.reply_lost, a.around),
                .registers => |a| for (0..@min(a.count, limits.sessions + 1)) |_| {
                    try w.registerOnce(null, .host, false, actions.calm);
                },
                .driver => |a| if (w.asked.items.len > 0) {
                    const waiting = w.asked.items.len;
                    try w.answer(if (a.pick == actions.asked_last) waiting - 1 else a.pick % waiting, a.outcome, a.around);
                },
                .stale_result => |a| try w.doStale(a),
                .observe => |*a| try w.doObserve(a),
                .clock => |a| try w.doClock(a),
                .malformed => |a| try w.doMalformed(a),
                .follow => |a| {
                    const cl = &w.clients[a.client % w.clients.len];
                    if (a.wake) cl.connected = true;
                    if (cl.connected) _ = w.readEvents(cl, a.cut_after);
                },
                .connect => |a| {
                    const cl = &w.clients[a.client % w.clients.len];
                    cl.connected = !cl.connected;
                    if (!cl.connected) w.cov.fault(.client_disconnected);
                },
                .restart => |a| {
                    w.cov.fault(.stopped_between_inputs);
                    try w.stopAndStart(a.reconnect);
                },
                .save => try w.save(),
                .rebuild => {
                    w.cov.fault(.history_rebuilt);
                    try w.newHistory();
                },
                .read => |*a| w.doRead(a),
                .settle => |a| try w.settle(a.clients),
            }
            if (w.violation == null) w.cov.steps += 1;
        }

        /// Applies the actions of `history` from the first, until one breaks a law.
        pub fn run(w: *Self, history: *const actions.History, action: *Action) !void {
            for (0..history.len()) |i| {
                if (w.violation != null) return;
                history.get(i, action) catch |err| switch (err) {
                    error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.HistoryDamaged,
                };
                try w.apply(action);
            }
        }

        fn fail(w: *Self, law: laws.Law, detail: []const u8) void {
            if (w.violation == null) w.violation = .{ .law = law, .detail = detail, .step = w.cov.steps };
        }

        fn plants(w: *const Self, fault: laws.Planted) bool {
            const planted = w.options.plant orelse return false;
            return planted == fault;
        }

        // -------------------------------------------------------------------------------------
        // The engine's disk
        // -------------------------------------------------------------------------------------

        /// The engine's files are lost, or there were none: a new history begins.
        fn newHistory(w: *Self) !void {
            w.next_history += 1;
            w.state.init(ids.make(ids.HistoryId, w.next_history));
            w.save_number = 0;
            try w.save();
            w.asked.clearRetainingCapacity();
            w.delivered.clearRetainingCapacity();
            w.catalog.clear();
            w.dead.clearRetainingCapacity();
            var it = w.policies.valueIterator();
            while (it.next()) |p| p.failed.deinit(w.gpa);
            w.policies.clearRetainingCapacity();
            w.live.clearRetainingCapacity();
            w.cov.newHistory();
            same.project(w.scratch_view, w.state);
            w.lockstep.resetTo(w.scratch_view);
            try w.remember();
        }

        /// The engine saves its state, and starts its log again at the first slot. The slots of
        /// the saves before stay, and are written over.
        fn save(w: *Self) !void {
            w.save_number += 1;
            const bytes = try codec.encodeState(w.state, w.save_number, w.save_a);
            w.saved_len = bytes.len;
            w.log_pos = 0;
            if (w.plants(.saved_byte_changed)) {
                bytes[bytes.len - 1] ^= 1;
                codec.resealState(bytes);
            }
            // What the disk now holds, applied, is this state.
            if (laws.readsBack(bytes, w.save_number, w.state, w.shadow, w.save_b)) |detail| return w.fail(.saved_state_round_trips, detail);
            w.cov.checked(.saved_state_round_trips);
        }

        fn remember(w: *Self) !void {
            const view = w.lockstep.view();
            try w.digests.put(w.gpa, .{ .history = ids.raw(view.history), .seq = ids.raw(view.seq) }, same.fingerprint(Projection, view));
        }

        /// The engine stops; it starts again from its saved state and its log.
        fn stopAndStart(w: *Self, reconnect: u8) !void {
            var slots = w.log_views[0..w.log_high];
            if (w.plants(.replay_dropped_a_slot) and w.log_pos > 0) slots = w.log_views[0 .. w.log_pos - 1];
            const replayed = codec.replay(core_fault, w.state, w.save_a[0..w.saved_len], slots) catch |err| return w.fail(.restart_rebuilds_the_same_state, @errorName(err));
            // The engine writes its next slot after the last one it replayed.
            w.log_pos = replayed.applied;
            if (!same.eqlStateSince(w.state, w.shadow, 0)) return w.fail(.restart_rebuilds_the_same_state, "the state after a restart is not the state before the stop");
            w.cov.checked(.restart_rebuilds_the_same_state);
            // The drivers learn again what is under way.
            w.asked_again.clearRetainingCapacity();
            for (w.state.operations.constSlice()) |*op| {
                var step = w.cov.steps;
                for (w.asked.items) |old| {
                    if (old.row.id == op.effect) step = old.step;
                }
                try w.asked_again.append(w.gpa, .{ .row = op.effectRow(), .step = step, .restarted = true });
            }
            std.mem.swap(std.ArrayList(Asked), &w.asked, &w.asked_again);
            for (w.clients, 0..) |*c, i| {
                c.connected = (reconnect >> @intCast(i % 8)) & 1 == 1;
                if (!c.connected) w.cov.fault(.client_disconnected);
            }
        }

        /// `restart_rebuilds_the_same_state`, one input at a time: the slot just written, read
        /// from the disk and applied to what the disk held before, puts out what the engine put
        /// out and leaves the engine's state.
        fn appliedAgain(w: *Self, slot_bytes: []const u8, out: *const core.Outputs) ?[]const u8 {
            var body: input.Body = undefined;
            const slot = codec.decodeSlot(slot_bytes, &body) catch |err| return @errorName(err);
            if (slot.input != w.state.last_input or slot.history != w.state.history or slot.save != w.save_number) return "a slot of the log names another input than the one written";
            const in = input.fromLog(&body) catch |err| return @errorName(err);
            const since = w.shadow.ring.last;
            var again: core.Outputs = undefined;
            core.apply(w.shadow, &in, &again) catch |err| return @errorName(err);
            if (!same.eql(core.Outputs, &again, out)) return "an input of the log, applied again, puts out something else";
            if (!same.eqlStateSince(w.shadow, w.state, since)) return "the saved state and the log rebuild another state than the engine's";
            w.cov.checked(.restart_rebuilds_the_same_state);
            return null;
        }

        /// `client_follows_every_event`: the client that gets every event shows the state after.
        fn followed(w: *Self, t: *const laws.Transition) void {
            var cut = t.out.*;
            if (w.plants(.event_not_delivered)) {
                if (cut.events) |range| cut.events = if (range.first == range.last) null else .{ .first = range.first, .last = range.last - 1 };
            }
            const delivered: laws.Transition = .{ .before = t.before, .after = t.after, .input = t.input, .out = &cut };
            if (laws.follow(w.lockstep, &delivered)) |detail| return w.fail(.client_follows_every_event, detail);
            w.lockstep.view().check() catch |err| return w.fail(.state_holds_its_invariants, @errorName(err));
            // The law's case is an input that put out events for the client to apply.
            if (t.out.events != null) w.cov.checked(.client_follows_every_event);
        }

        /// One turn of the loop around the core: validate, apply, write the log, flush, and only
        /// then let the outputs leave.
        fn feed(w: *Self, raw: *const input.Raw, around: actions.Around) !Fed {
            const in = input.validate(raw) catch |err| return .{ .refused = input.refusal(err) };
            switch (around.crash) {
                .before_write => {
                    w.cov.fault(.stopped_before_a_write);
                    try w.stopAndStart(around.reconnect);
                    return .lost;
                },
                .none, .torn_write, .after_flush => {},
            }
            laws.snapshot(w.before, w.state);
            const answered = policyAnswered(w.state, &in.body);
            const launched = helperChanged(w.state, &in.body);
            var out: core.Outputs = undefined;
            try core.applyPlanted(core_fault, w.state, &in, &out);
            const t: laws.Transition = .{ .before = w.before, .after = w.state, .input = &in.body, .out = &out };
            if (laws.checkTransition(&t, &w.cov.laws)) |broken| {
                w.fail(broken.law, broken.detail);
                return .lost;
            }
            if (launched) |l| try w.tellHelper(l);
            w.markShownGone();
            if (!out.changed) {
                w.cov.record(&t);
                return w.taken(answered, .{ .out = out, .reply_lost = false });
            }

            const slot = try codec.encodeSlot(.{
                .input = w.state.last_input,
                .save = w.save_number,
                .history = w.state.history,
                .wall_ns = @intCast(w.awake),
                .awake_ns = w.awake,
            }, &in.body, w.slot_buf);
            const target = &w.log[w.log_pos];
            switch (around.crash) {
                .torn_write => {
                    // Half the slot reached the disk, over what the slot held before.
                    const half = slot.len / 2 + 1;
                    @memcpy(target[0..half], slot[0..half]);
                    target[half - 1] ^= 0x5a;
                    w.log_high = @max(w.log_high, w.log_pos + 1);
                    w.cov.fault(.write_torn);
                    try w.stopAndStart(around.reconnect);
                    return .lost;
                },
                .none, .before_write, .after_flush => {},
            }
            @memcpy(target[0..slot.len], slot);
            w.log_pos += 1;
            w.log_high = @max(w.log_high, w.log_pos);

            if (w.appliedAgain(target, &out)) |detail| w.fail(.restart_rebuilds_the_same_state, detail);
            if (w.violation != null) return .lost;
            w.cov.record(&t);
            w.followed(&t);
            if (w.violation != null) return .lost;
            if (laws.tablesReadBack(w.state, w.back, w.save_b, w.before.last_event)) |detail| {
                w.fail(.saved_state_round_trips, detail);
                return .lost;
            }
            w.cov.checked(.saved_state_round_trips);
            if (out.events != null) try w.remember();
            for (out.effects.constSlice()) |row| try w.asked.append(w.gpa, .{ .row = row, .step = w.cov.steps, .restarted = false });
            if (w.log_pos >= log_slots - 1) try w.save();
            if (w.violation != null) return .lost;
            switch (around.crash) {
                .after_flush => {
                    // The input is on disk; what it put out never left.
                    w.cov.fault(.stopped_after_a_flush);
                    try w.stopAndStart(around.reconnect);
                    return w.taken(answered, .{ .out = out, .reply_lost = true });
                },
                .none, .before_write, .torn_write => {},
            }
            return w.taken(answered, .{ .out = out, .reply_lost = false });
        }

        /// The transport: checks the frame and seals its body, so a secret's value goes to the
        /// secret store and only its digest to the core; then the loop takes the input.
        fn deliver(w: *Self, origin: api.CallerOrigin, h: api.Header, body: []const u8, around: actions.Around) !Fed {
            // A frame that does not check, or a body that does not read as a request, is refused.
            const sealed: []const u8 = switch (h.kind) {
                .register => blk: {
                    api.checkFrame(h, body) catch |err| switch (err) {
                        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return .{ .refused = .invalid_input },
                    };
                    break :blk "";
                },
                .hello, .welcome, .registered, .request, .reply, .read, .state, .follow, .events, .resync, .error_msg => blk: {
                    const sealed = api.seal(&secret_key, h, body, w.seal_buf, w.seal_scratch) catch |err| switch (err) {
                        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return .{ .refused = .invalid_input },
                        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return .{ .refused = .invalid_input },
                        error.NoSpace => return error.NoSpace,
                    };
                    break :blk sealed.body;
                },
            };
            const raw: input.Raw = .{ .frame = .{ .origin = origin, .header = h, .sealed = sealed } };
            return w.feed(&raw, around);
        }

        /// Sends `call` as a request of `session` under `number`.
        fn sendCall(w: *Self, call: *const api.MutationCall, history: ids.HistoryId, session: u64, number: u64, origin: api.CallerOrigin, around: actions.Around) !Fed {
            w.request.* = .{ .history = history, .call = call.* };
            const bytes = try api.encodeToBuffer(api.Request, w.request, w.body_buf);
            return w.deliver(origin, header(.request, session, number, bytes), bytes, around);
        }

        // -------------------------------------------------------------------------------------
        // Picks
        // -------------------------------------------------------------------------------------

        /// Turns every pick in `value` into an id.
        fn resolve(w: *const Self, comptime T: type, value: *T) void {
            if (comptime gen.isId(T)) {
                value.* = w.idOf(T, Pick.of(value.*));
                return;
            }
            switch (@typeInfo(T)) {
                .void, .bool, .int, .@"enum", .array => {},
                .optional => |o| if (value.*) |*inner| w.resolve(o.child, inner),
                .@"struct" => |s| if (comptime core.meta.isList(T)) {
                    for (value.slice()) |*item| w.resolve(T.Item, item);
                } else if (comptime !core.meta.isText(T)) {
                    inline for (s.field_names, s.field_types) |name, F| w.resolve(F, &@field(value.*, name));
                },
                .@"union" => |u| {
                    const tag = std.meta.activeTag(value.*);
                    inline for (u.field_names, u.field_types) |name, F| {
                        if (tag == @field(u.tag_type.?, name)) w.resolve(F, &@field(value.*, name));
                    }
                },
                .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => @compileError("no pick in a " ++ @typeName(T)),
                .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => @compileError("no pick in a " ++ @typeName(T)),
                .enum_literal, .spirv => @compileError("no pick in a " ++ @typeName(T)),
            }
        }

        /// The id a pick names: of a row the state holds, by position, or any id up to the next
        /// one never given. Every kind of id is classed here: by the table whose rows it names
        /// and the counter it comes from, or as one no call, read or observation names.
        fn idOf(w: *const Self, comptime Id: type, pick: Pick) Id {
            const state = w.state;
            const table: ?[]const u8, const counter: ?[]const u8 = switch (Id) {
                ids.ComputerId => .{ "computers", "computer" },
                ids.SecretId => .{ "secrets", "secret" },
                ids.LinkId => .{ "links", "link" },
                ids.PortId => .{ "ports", "port" },
                // The catalog of checkpoints is on disk: the state holds only their counter.
                ids.CheckpointId => .{ null, "checkpoint" },
                // A receipt is the loop's: the core holds no table and no counter of them, and
                // only reads the loop alone answers name one.
                ids.ReceiptId => .{ null, null },
                ids.SessionId, ids.OperationId, ids.EffectId, ids.EventSeq, ids.HistoryId => @compileError("no call, read or observation names a " ++ @typeName(Id) ++ " by a pick"),
                else => @compileError("the world has no way to pick a " ++ @typeName(Id) ++ ": class it in `idOf`"),
            };
            if (table) |name| {
                const rows = @field(state, name).constSlice();
                if (pick.held and rows.len > 0) return rows[pick.index % rows.len].id;
            }
            const next: u64 = if (counter) |name| @field(state.next, name) else 8;
            if (table == null and pick.held and next > 1) {
                // A checkpoint a computer is at, or any that was handed out.
                if (Id == ids.CheckpointId and pick.index % 2 == 0 and state.computers.len > 0) {
                    const c = &state.computers.items[(pick.index / 2) % state.computers.len];
                    if (c.last_checkpoint orelse c.parent_checkpoint) |checkpoint| return checkpoint;
                }
                return ids.make(Id, 1 + (pick.index / 2) % (next - 1));
            }
            return ids.make(Id, 1 + pick.index % (next + 1));
        }

        // -------------------------------------------------------------------------------------
        // Callers
        // -------------------------------------------------------------------------------------

        fn registerOnce(w: *Self, client: ?usize, origin: api.CallerOrigin, reply_lost: bool, around: actions.Around) !void {
            const applied = switch (try w.deliver(origin, header(.register, 0, 0, ""), "", around)) {
                .refused => return w.fail(.refused_input_never_reaches_the_core, "a register was refused by validation"),
                .lost => return,
                .applied => |a| a,
            };
            const session = switch (applied.out.answer orelse return) {
                .registered => |id| id,
                .reply => return w.cov.fault(.call_from_inside_a_computer),
            };
            if (applied.reply_lost or reply_lost) return w.cov.fault(.reply_lost);
            const cl = &w.clients[client orelse return];
            cl.session = session;
            cl.session_history = ids.raw(w.state.history);
            cl.next_number = 1;
            cl.carried_out = 0;
            cl.has_pending = false;
            cl.has_first = false;
        }

        /// The same `secrets.add` as `pending` with another value, in `out`, when it is one.
        fn otherValue(pending: *const api.MutationCall, out: *api.MutationCall) void {
            switch (pending.*) {
                .secrets => |*s| switch (s.*) {
                    .add => |*add| {
                        out.* = pending.*;
                        const other = if (std.mem.eql(u8, add.value.slice(), "other")) "another" else "other";
                        out.secrets.add.value = api.SecretValue.init(other) catch |err| switch (err) {
                            error.TooLong => .{},
                        };
                    },
                    .attach, .detach, .delete => {},
                },
                .computers, .network, .checkpoints, .links, .ports => {},
            }
        }

        fn doCall(w: *Self, a: *const actions.Call) !void {
            const ci = a.client % w.clients.len;
            const cl = &w.clients[ci];
            // A caller with no session opens one first.
            const session = cl.session orelse return w.registerOnce(ci, .host, a.reply_lost, a.around);
            const call = w.call;
            var number: u64 = undefined;
            switch (a.mode) {
                .fresh, .again => {
                    if (!cl.has_pending) {
                        switch (a.mode) {
                            .again => return,
                            .fresh, .other_content, .old_number, .skipped_number => {},
                        }
                        cl.pending.* = .{ .number = cl.next_number, .call = a.call };
                        w.resolve(api.MutationCall, &cl.pending.call);
                        cl.has_pending = true;
                    } else {
                        w.cov.fault(.call_sent_again);
                    }
                    number = cl.pending.number;
                    call.* = cl.pending.call;
                },
                .other_content => {
                    if (!cl.has_pending) return;
                    call.* = a.call;
                    w.resolve(api.MutationCall, call);
                    if (a.same_call_other_value) otherValue(&cl.pending.call, call);
                    if (same.eql(api.MutationCall, call, &cl.pending.call)) return;
                    number = cl.pending.number;
                    // Not carried out yet: the caller may still change its mind.
                    if (number > cl.carried_out) cl.pending.call = call.*;
                    w.cov.fault(.call_sent_again_with_other_content);
                },
                .old_number => {
                    if (cl.next_number < 3) return;
                    number = 1 + a.distance % (cl.next_number - 2);
                    call.* = a.call;
                    w.resolve(api.MutationCall, call);
                },
                .skipped_number => {
                    number = cl.carried_out + 2 + a.distance % 3;
                    call.* = a.call;
                    w.resolve(api.MutationCall, call);
                    w.cov.fault(.number_skipped);
                },
            }

            // A session of a history before a rebuild, or one evicted from the table, is never
            // used again, even when a session of the same id now exists.
            const stale_history = cl.session_history != ids.raw(w.state.history);
            const held = !stale_history and laws.rowOf(&w.state.sessions, session) != null;
            const from_your_mac = switch (a.origin) {
                .host => true,
                .computer => false,
            };
            const known = held and from_your_mac and cl.has_first and number == cl.carried_out;
            const too_low = held and from_your_mac and number < cl.carried_out;

            const applied = switch (try w.sendCall(call, ids.make(ids.HistoryId, cl.session_history), ids.raw(session), number, a.origin, a.around)) {
                .refused => return w.fail(.refused_input_never_reaches_the_core, "a valid call was refused by validation"),
                .lost => return,
                .applied => |x| x,
            };
            const reply = switch (applied.out.answer orelse return) {
                .reply => |r| r,
                .registered => return,
            };
            if (!from_your_mac) return w.cov.fault(.call_from_inside_a_computer);

            var repeat_of_first = false;
            if (!held) {
                w.cov.fault(if (stale_history) .session_of_an_older_history_used else .evicted_session_used);
            } else if (known) {
                // The caller's own memory of the reply it was given first, against the engine's.
                if (same.eql(api.MutationCall, call, &cl.first.call)) {
                    repeat_of_first = true;
                    if (applied.out.changed or !same.eql(api.Reply, &reply, &cl.first.reply)) {
                        return w.fail(.repeated_call_does_nothing_twice, "a repeated call did not get the reply it got first");
                    }
                } else if (!same.eql(api.Reply, &reply, &.{ .refused = .content_differs })) {
                    return w.fail(.repeated_call_does_nothing_twice, "a repeated number with other content was not refused");
                }
                w.cov.checked(.repeated_call_does_nothing_twice);
            } else if (too_low) {
                w.cov.fault(.old_number_sent);
            } else if (applied.out.changed) {
                cl.first.* = .{ .call = call.*, .reply = reply };
                cl.has_first = true;
                cl.carried_out = number;
            }

            if (applied.reply_lost or a.reply_lost) return w.cov.fault(.reply_lost);
            // The reply reaches the caller.
            if ((applied.out.changed or repeat_of_first) and cl.has_pending and cl.pending.number == number) {
                cl.has_pending = false;
                cl.next_number = number + 1;
            }
            if (same.eql(api.Reply, &reply, &.{ .refused = .session_evicted })) {
                cl.session = null;
                cl.has_pending = false;
                cl.has_first = false;
            }
        }

        // -------------------------------------------------------------------------------------
        // Drivers, observations and the clock
        // -------------------------------------------------------------------------------------

        /// A driver answers the effect at `index` of those it was asked.
        fn answer(w: *Self, index: usize, wanted: DriverOutcome, around: actions.Around) !void {
            const asked = w.asked.items[index];
            const result: DriverResult = .{
                .effect = asked.row.id,
                .op = asked.row.op,
                .outcome = try w.catalog.answer(w.gpa, &asked.row.effect, wanted),
            };
            switch (try w.feed(&.{ .driver = result }, around)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "a driver's result was refused by validation"),
                // The answer was lost with the engine: the driver answers again later.
                .lost => {},
                .applied => {
                    if (index != 0) w.cov.fault(.results_out_of_order);
                    if (w.cov.steps - asked.step >= actions.delay_steps) w.cov.fault(.result_delayed);
                    if (asked.restarted) w.cov.fault(.result_after_a_restart);
                    for (w.asked.items, 0..) |row, i| {
                        if (row.row.id == result.effect) {
                            _ = w.asked.orderedRemove(i);
                            break;
                        }
                    }
                    if (w.delivered.items.len >= delivered_max) _ = w.delivered.orderedRemove(0);
                    try w.delivered.append(w.gpa, result);
                },
            }
        }

        /// A driver sends a result that ends nothing: one the engine already took, one under
        /// another operation's number, or one for an effect never asked.
        fn doStale(w: *Self, a: actions.StaleResult) !void {
            const state = w.state;
            const result: DriverResult = switch (a.how) {
                .sent_twice => blk: {
                    if (w.delivered.items.len == 0) return;
                    w.cov.fault(.result_sent_twice);
                    break :blk w.delivered.items[a.pick % w.delivered.items.len];
                },
                .another_operation => blk: {
                    if (state.operations.len == 0) return;
                    const op = &state.operations.items[a.pick % state.operations.len];
                    w.cov.fault(.result_for_another_operation);
                    break :blk .{ .effect = op.effect, .op = ids.make(ids.OperationId, ids.raw(op.id) + 1 + a.pick % 3), .outcome = a.outcome };
                },
                .no_effect => blk: {
                    w.cov.fault(.result_for_no_effect);
                    break :blk .{
                        .effect = ids.make(ids.EffectId, state.next.effect + a.pick % 4),
                        .op = ids.make(ids.OperationId, state.next.operation + a.pick % 4),
                        .outcome = a.outcome,
                    };
                },
            };
            switch (try w.feed(&.{ .driver = result }, actions.calm)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "a driver's result was refused by validation"),
                .lost => {},
                .applied => |applied| if (applied.out.changed) w.fail(.operations_start_and_finish_once, "a result that ends nothing changed the state"),
            }
        }

        fn doObserve(w: *Self, a: *const actions.Observe) !void {
            var observation = a.observation;
            w.resolve(input.RawObservation, &observation);
            var exit: ?Helper = null;
            switch (observation) {
                .link_requested => |*l| {
                    // A program asks from a computer that runs: when the one picked does not and
                    // another does, the link is that one's.
                    l.computer = w.running(l.computer, l.helper_gen);
                    l.helper_gen = w.helperGen(l.computer, l.helper_gen);
                    // A program runs only in a helper that has not exited.
                    if (w.isDead(l.computer, l.helper_gen)) return;
                    if (laws.rowOf(&w.state.computers, l.computer) == null) w.cov.fault(.observation_of_nothing);
                },
                .computer_exited => |*e| {
                    e.helper_gen = w.helperGen(e.computer, e.helper_gen);
                    // A helper exits once.
                    if (w.isDead(e.computer, e.helper_gen)) return;
                    if (laws.rowOf(&w.state.computers, e.computer) == null) w.cov.fault(.observation_of_nothing);
                    // The helper seen gone is the one that runs in the computer, as the world
                    // knows it from what its drivers launched, whatever the engine holds.
                    if (w.live.get(ids.raw(e.computer))) |live_gen| {
                        if (live_gen == e.helper_gen) exit = .{ .computer = e.computer, .gen = e.helper_gen };
                    }
                },
                .port_finished => |ref| if (laws.rowOf(&w.state.ports, ref.port)) |port| {
                    switch (port.state) {
                        .opening, .closing => w.cov.fault(.port_finished_early),
                        .open => {},
                    }
                } else w.cov.fault(.observation_of_nothing),
            }
            switch (try w.feed(&.{ .observation = observation }, a.around)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "an observation was refused by validation"),
                // An exit the engine lost is told again: the helper is gone only once one is taken.
                .lost => {},
                .applied => if (exit) |h| {
                    try w.dead.append(w.gpa, h);
                    _ = w.live.remove(ids.raw(h.computer));
                },
            }
        }

        /// Marks each helper seen gone whose computer the engine now shows without one, no
        /// operation holding it: what the computer does after is another run's.
        fn markShownGone(w: *Self) void {
            for (w.dead.items) |*h| {
                if (h.shown_gone) continue;
                const row = laws.rowOf(&w.state.computers, h.computer) orelse {
                    h.shown_gone = true;
                    continue;
                };
                if (row.op != null) continue;
                if (laws.deadHelperGone(w.state, h.computer) == null) h.shown_gone = true;
            }
        }

        /// The first effect from `from` on that a driver answers once the faults stop: under a
        /// planted fault, a driver that never answers one kind of effect leaves it unanswered.
        fn nextToAnswer(w: *const Self, from: usize) ?usize {
            var i = from;
            while (i < w.asked.items.len) : (i += 1) {
                const effect = &w.asked.items[i].row.effect;
                const skipped = switch (effect.*) {
                    .create_checkpoint, .restore_checkpoint => w.plants(.checkpoint_never_answered) and w.makesOrRestoresACheckpoint(w.asked.items[i].row.op),
                    .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => w.plants(.policy_never_answered),
                    .open_port => w.plants(.bind_never_answered) and w.bindsAWantedLink(w.asked.items[i].row.op),
                    else => false,
                };
                if (!skipped) return i;
            }
            return null;
        }

        /// An input the engine took for good: what it told of a policy is kept.
        fn taken(w: *Self, answered: ?PolicyAnswer, applied: @FieldType(Fed, "applied")) !Fed {
            try w.tellPolicy(answered);
            return .{ .applied = applied };
        }

        /// Keeps what a driver said of a computer's policy. A change asked again after a failure
        /// is not failed yet: only one whose operation ended failed is.
        fn tellPolicy(w: *Self, told: ?PolicyAnswer) !void {
            const a = told orelse return;
            const entry = try w.policies.getOrPut(w.gpa, ids.raw(a.computer));
            if (!entry.found_existing) entry.value_ptr.* = .{};
            const record = entry.value_ptr;
            if (a.whole) {
                record.whole = @max(record.whole, a.epoch);
                record.done_max = @max(record.done_max, a.epoch);
            } else if (a.ok) {
                record.done_max = @max(record.done_max, a.epoch);
            } else if (laws.rowOf(&w.state.operations, a.op) == null) {
                try record.failed.append(w.gpa, a.epoch);
            }
        }

        /// Keeps which helper runs in a computer. A helper seen gone before one launched in its
        /// place, or before its computer was stopped, has its end told: the one launched since
        /// is another run's.
        fn tellHelper(w: *Self, change: HelperChange) !void {
            if (change.gen) |launched_gen| {
                try w.live.put(w.gpa, ids.raw(change.computer), launched_gen);
            } else _ = w.live.remove(ids.raw(change.computer));
            for (w.dead.items) |*h| {
                if (h.computer == change.computer) h.shown_gone = true;
            }
        }

        /// Whether operation `op` makes a checkpoint or restores one: not the save of a control
        /// or a drop.
        fn makesOrRestoresACheckpoint(w: *const Self, op: ids.OperationId) bool {
            const row = laws.rowOf(&w.state.operations, op) orelse return false;
            return switch (row.work) {
                .create_checkpoint, .restore => true,
                else => false,
            };
        }

        /// Whether operation `op` binds the callback port of a link still wanted.
        fn bindsAWantedLink(w: *const Self, op: ids.OperationId) bool {
            const row = laws.rowOf(&w.state.operations, op) orelse return false;
            return switch (row.work) {
                .bind_callback => |*b| laws.signInWanted(w.state, b),
                else => false,
            };
        }

        /// Whether the helper of generation `gen` of `computer` was seen gone.
        fn isDead(w: *const Self, computer: ids.ComputerId, helper_gen: u32) bool {
            for (w.dead.items) |h| {
                if (h.computer == computer and h.gen == helper_gen) return true;
            }
            return false;
        }

        /// `operations_succeed_without_faults`: the operation `op`, whose effect `effect` its
        /// driver was told to answer done, did not end failed when the catalog held what it
        /// asks for. `after` is the last event before the answer.
        fn succeeded(w: *const Self, op: ids.OperationId, effect: *const core.Effect, after: u64) ?[]const u8 {
            const held = switch (effect.*) {
                .create_checkpoint => true,
                .fork_computer => |e| w.catalog.made.contains(ids.raw(e.checkpoint)),
                .restore_checkpoint => |e| w.catalog.made.contains(ids.raw(e.checkpoint)),
                else => return null,
            };
            if (!held) return null;
            var seq = after + 1;
            while (seq <= w.state.ring.last) : (seq += 1) {
                const record = w.state.ring.get(seq) orelse continue;
                switch (record.event) {
                    .operation_finished => |f| if (f.op == op) switch (f.outcome) {
                        .done => {},
                        else => return "a checkpoint, restore or fork its driver made ended failed",
                    },
                    else => {},
                }
            }
            return null;
        }

        /// `computer` when it listens or is no computer the state holds; else the computer that
        /// listens at the place `index` picks among those that do, when one does.
        fn running(w: *const Self, computer: ids.ComputerId, index: u32) ids.ComputerId {
            const row = laws.rowOf(&w.state.computers, computer) orelse return computer;
            if (core.moves.listens(row.state)) return computer;
            var count: u32 = 0;
            for (w.state.computers.constSlice()) |*c| {
                if (core.moves.listens(c.state)) count += 1;
            }
            if (count == 0) return computer;
            var at = index % count;
            for (w.state.computers.constSlice()) |*c| {
                if (!core.moves.listens(c.state)) continue;
                if (at == 0) return c.id;
                at -= 1;
            }
            return computer;
        }

        /// The generation of the helper that reports of `computer`: its current one, or one up
        /// to two before, as the action's `back` says.
        fn helperGen(w: *const Self, computer: ids.ComputerId, back: u32) u32 {
            const row = laws.rowOf(&w.state.computers, computer) orelse return back % 3;
            return row.helper_gen -| (back % 3);
        }

        fn doClock(w: *Self, a: actions.Clock) !void {
            var reading = w.awake;
            if (a.backwards) {
                reading = w.awake -| a.advance_ns;
                if (reading < w.state.awake_ns) w.cov.fault(.clock_read_backwards);
            } else {
                w.awake += a.advance_ns;
                reading = w.awake;
                if (a.advance_ns >= limits.link_ttl_ns) w.cov.fault(.clock_jumped);
            }
            _ = try w.tick(reading, a.around);
        }

        /// The clock, as an input. Gives when the core next wants it.
        fn tick(w: *Self, awake_ns: u64, around: actions.Around) !?u64 {
            switch (try w.feed(&.{ .clock = .{ .awake_ns = awake_ns } }, around)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "the clock was refused by validation"),
                .lost => {},
                .applied => |applied| return applied.out.deadline_awake_ns,
            }
            return null;
        }

        // -------------------------------------------------------------------------------------
        // Malformed inputs
        // -------------------------------------------------------------------------------------

        fn textOf(comptime T: type, s: []const u8) T {
            return T.init(s) catch |err| switch (err) {
                error.TooLong => .{},
            };
        }

        /// A malformed input, which the transport or validation refuses before the core sees
        /// it: it goes the way every input goes, and neither the state nor the log changes.
        fn doMalformed(w: *Self, a: actions.Bad) !void {
            const state = w.state;
            const computer = ids.make(ids.ComputerId, 1 + a.pick % 4);
            const secret = ids.make(ids.SecretId, 1 + a.pick % 4);
            const good: api.MutationCall = .{ .network = .{ .set_mode = .{ .computer = computer, .mode = .open } } };
            const log_before = w.log_pos;
            const log_high_before = w.log_high;
            const event_before = state.ring.last;

            const bad_call: ?api.MutationCall = switch (a.kind) {
                .private_host => .{ .network = .{ .allow_host = .{ .computer = computer, .host = textOf(api.Host, "192.168.1.10") } } },
                .computer_name_uppercase => .{ .computers = .{ .setup = .{ .name = textOf(api.ComputerName, "Main"), .network_mode = .limited } } },
                .variable_lowercase => .{ .secrets = .{ .attach = .{ .secret = secret, .computer = computer, .env_var = textOf(api.EnvVar, "token") } } },
                .guest_port_zero => .{ .ports = .{ .open = .{ .computer = computer, .guest_port = 0, .kind = .oneshot_callback } } },
                .checkpoint_zero => .{ .checkpoints = .{ .restore = .{ .computer = computer, .checkpoint = ids.make(ids.CheckpointId, 0) } } },
                .label_not_printable => .{ .checkpoints = .{ .create = .{ .computer = computer, .label = textOf(api.Label, "\x01") } } },
                .secret_host_twice => blk: {
                    var hosts: api.SecretHosts = .{};
                    hosts.appendAssumeCapacity(textOf(api.Host, "pypi.org"));
                    hosts.appendAssumeCapacity(textOf(api.Host, "pypi.org"));
                    break :blk .{ .secrets = .{ .add = .{ .name = textOf(api.SecretName, "twice"), .allowed_hosts = hosts, .value = textOf(api.SecretValue, "v") } } };
                },
                .trailing_byte, .unknown_group, .wrong_checksum, .result_for_effect_zero, .url_longer_than_its_bound => null,
                .read_sent_as_a_request, .url_not_http, .version_unsupported, .register_under_a_session => null,
                .request_number_zero, .callback_port_zero, .another_kind_of_message => null,
            };

            var fed: Fed = if (w.plants(.malformed_input_let_through))
                // Planted: the input is taken as a well-formed one.
                try w.deliver(.host, header(.register, 0, 0, ""), "", actions.calm)
            else if (bad_call) |*call|
                try w.sendCall(call, state.history, 1, 1, .host, actions.calm)
            else switch (a.kind) {
                .trailing_byte, .unknown_group, .wrong_checksum, .request_number_zero => blk: {
                    w.request.* = .{ .history = state.history, .call = good };
                    var len = (try api.encodeToBuffer(api.Request, w.request, w.body_buf)).len;
                    var number: u64 = 1;
                    var crc_off: u32 = 0;
                    switch (a.kind) {
                        .trailing_byte => {
                            w.body_buf[len] = 0;
                            len += 1;
                        },
                        // The group of the call follows the history.
                        .unknown_group => w.body_buf[@sizeOf(u128)] = 0xee,
                        .wrong_checksum => crc_off = 1,
                        .request_number_zero => number = 0,
                        .private_host, .result_for_effect_zero, .url_longer_than_its_bound, .read_sent_as_a_request, .url_not_http => {},
                        .version_unsupported, .register_under_a_session, .callback_port_zero, .computer_name_uppercase => {},
                        .variable_lowercase, .guest_port_zero, .checkpoint_zero, .secret_host_twice, .label_not_printable => {},
                        .another_kind_of_message => {},
                    }
                    var h = header(.request, 1, number, w.body_buf[0..len]);
                    h.body_crc +%= crc_off;
                    break :blk try w.deliver(.host, h, w.body_buf[0..len], actions.calm);
                },
                .read_sent_as_a_request => blk: {
                    // A read is answered from the state, never taken as an input: sent as a
                    // request, it does not read as a call.
                    const read: api.Read = .{ .history = state.history, .call = .{ .computers = .list } };
                    const bytes = try api.encodeToBuffer(api.Read, &read, w.body_buf);
                    break :blk try w.deliver(.host, header(.request, 1, 1, bytes), bytes, actions.calm);
                },
                .version_unsupported => blk: {
                    var h = header(.register, 0, 0, "");
                    h.version = api.version + 1;
                    break :blk try w.deliver(.host, h, "", actions.calm);
                },
                .register_under_a_session => try w.deliver(.host, header(.register, 1, 0, ""), "", actions.calm),
                .another_kind_of_message => try w.deliver(.host, header(.hello, 0, 0, ""), "", actions.calm),
                .result_for_effect_zero => try w.feed(&.{ .driver = .{ .effect = ids.make(ids.EffectId, 0), .op = ids.make(ids.OperationId, 1), .outcome = .ok } }, actions.calm),
                .url_longer_than_its_bound => blk: {
                    var long = textOf(api.Url, "https://example.com");
                    long.len = api.Url.capacity + 1;
                    break :blk try w.feed(&.{ .observation = .{ .link_requested = .{ .computer = computer, .helper_gen = 0, .url = long } } }, actions.calm);
                },
                .url_not_http => try w.feed(&.{ .observation = .{ .link_requested = .{ .computer = computer, .helper_gen = 0, .url = textOf(api.Url, "file:///etc/passwd") } } }, actions.calm),
                .callback_port_zero => try w.feed(&.{ .observation = .{ .link_requested = .{ .computer = computer, .helper_gen = 0, .url = textOf(api.Url, "https://a.example/?redirect_uri=http://localhost:0/") } } }, actions.calm),
                .private_host, .computer_name_uppercase, .variable_lowercase, .guest_port_zero, .checkpoint_zero => .lost,
                .secret_host_twice, .label_not_printable => .lost,
            };

            switch (fed) {
                .refused => |*code| {
                    // Planted: the input is refused, with a failure that is not its own.
                    if (w.plants(.malformed_input_refused_as_another)) code.* = switch (code.*) {
                        .invalid_input => .invalid_host,
                        .engine_unreachable, .version_unsupported, .unauthenticated, .session_evicted, .number_too_low, .content_differs => .invalid_input,
                        .source_full, .table_full, .record_behind, .outcome_unknown, .not_allowed, .disk_too_small => .invalid_input,
                        .unknown_computer, .invalid_state, .operation_under_way, .computer_running, .invalid_host => .invalid_input,
                        .duplicate_secret_name, .empty_hosts, .unknown_secret, .unknown_checkpoint, .unknown_link, .port_busy => .invalid_input,
                        .expired, .unknown_port, .not_supported_in_mvp, .unknown_receipt, .write_failed, .state_damaged => .invalid_input,
                        .log_damaged, .driver_failed => .invalid_input,
                    };
                    // Planted: the input is refused, and one byte of the state changes all the
                    // same, with no number, no event and no slot of the log to tell.
                    if (w.plants(.refused_input_changed_the_state)) state.awake_ns += 1;
                },
                .lost, .applied => {},
            }

            switch (fed) {
                .refused => |code| {
                    if (code != a.kind.refusedWith()) return w.fail(.refused_input_never_reaches_the_core, "a malformed input was refused with another failure than its own");
                    // The log is where it was, and the state is still what the disk holds: no
                    // byte of it changed, and it took no event.
                    if (w.log_pos != log_before or w.log_high != log_high_before) return w.fail(.refused_input_never_reaches_the_core, "a refused input changed the state or the log");
                    if (state.ring.last != event_before or !same.eqlStateSince(state, w.shadow, event_before)) {
                        return w.fail(.refused_input_never_reaches_the_core, "a refused input changed the state or the log");
                    }
                    w.cov.checked(.refused_input_never_reaches_the_core);
                    w.cov.invalid.getPtr(code).* += 1;
                    w.cov.malformed.getPtr(a.kind).* += 1;
                },
                .lost, .applied => w.fail(.refused_input_never_reaches_the_core, "validation let a malformed input through"),
            }
        }

        // -------------------------------------------------------------------------------------
        // Clients following the engine, and reads
        // -------------------------------------------------------------------------------------

        const ReadOutcome = enum { resynced, events, nothing };

        /// A client reads the ring once. Its events reach it one at a time, as the transport may
        /// cut them, and after `cut_after` of them, unless that is 0, its connection is cut.
        /// After each event the client shows only a state the engine had.
        fn readEvents(w: *Self, cl: *Client, cut_after: u8) ReadOutcome {
            const view = cl.follower.view();
            const behind = ids.raw(view.seq) + 1 < w.state.ring.oldest();
            const other_history = view.history != w.state.history;
            switch (core.events.read(core_fault, &w.state.ring, w.state.history, view.history, view.seq, w.batch)) {
                .resync => {
                    if (other_history) {
                        w.cov.fault(.client_of_an_older_history);
                    } else if (behind) {
                        w.cov.fault(.client_left_behind);
                        w.cov.met(.ring_wrapped);
                    }
                    // The client starts again from the whole state, as the engine sends it.
                    cl.follower.resetTo(w.lockstep.view());
                    w.checkClient(cl);
                    return .resynced;
                },
                .events => {
                    for (w.batch.constSlice(), 0..) |*record, i| {
                        if (cut_after != 0 and i == cut_after) {
                            // A client whose connection ended drops the input it held a part
                            // of, and reads it again from its first event.
                            if (cl.follower.staged.len > 0) w.cov.fault(.events_cut_inside_an_input);
                            cl.follower.staged.len = 0;
                            cl.connected = false;
                            w.cov.fault(.client_disconnected);
                            return .events;
                        }
                        if (w.plants(.client_shown_half_an_input)) {
                            // Planted: the client shows each event as it comes.
                            cl.follower.views[cl.follower.shown].apply(record) catch |err| {
                                w.fail(.app_shows_only_real_states, @errorName(err));
                                return .events;
                            };
                        } else {
                            cl.follower.receive(w.state.history, record) catch |err| {
                                w.fail(.app_shows_only_real_states, @errorName(err));
                                return .events;
                            };
                        }
                        w.checkClient(cl);
                        if (w.violation != null) return .events;
                    }
                    return if (w.batch.len == 0) .nothing else .events;
                },
            }
        }

        /// `app_shows_only_real_states`: what the client shows is what the engine would have
        /// sent a client at that event of that history.
        fn checkClient(w: *Self, cl: *const Client) void {
            const view = cl.follower.view();
            const real = w.digests.get(.{ .history = ids.raw(view.history), .seq = ids.raw(view.seq) }) orelse {
                return w.fail(.app_shows_only_real_states, "a client holds a state at a number the engine never had");
            };
            if (real != same.fingerprint(Projection, view)) return w.fail(.app_shows_only_real_states, "a client's state differs from the engine's at the same number");
            view.check() catch |err| return w.fail(.state_holds_its_invariants, @errorName(err));
            w.cov.checked(.app_shows_only_real_states);
        }

        fn doRead(w: *Self, a: *const actions.Read) void {
            w.read.* = a.call;
            w.resolve(api.ReadCall, w.read);
            // A read the loop alone answers reads nothing of the core: there is nothing to hold
            // it to here, so nothing is checked and nothing is counted.
            const bucket = coverage.reads.indexOf(w.read) orelse return;
            var view: *const Projection = w.lockstep.view();
            if (w.plants(.view_differs_from_the_state)) {
                // Planted: the read is answered from a view one event ahead and one computer short.
                w.scratch_view.copyFrom(view);
                w.scratch_view.seq = ids.make(ids.EventSeq, ids.raw(view.seq) + 1);
                if (w.scratch_view.computers.len > 0) w.scratch_view.computers.len -= 1;
                view = w.scratch_view;
            }
            if (reads.agrees(w.state, view, w.read, w.answer_a, w.answer_b)) |detail| return w.fail(.read_agrees_with_state, detail);
            w.cov.checked(.read_agrees_with_state);
            w.cov.reads[bucket] += 1;
        }

        // -------------------------------------------------------------------------------------
        // Once the faults stop
        // -------------------------------------------------------------------------------------

        /// The faults stop: every driver answers, the clock ticks when the core asks and, when
        /// `clients` says so, every client reads. Each liveness law holds within its number.
        fn settle(w: *Self, clients: bool) !void {
            // Every driver answers, the one asked first before the others. Each liveness law is
            // counted when it had something to bring to an end: an operation under way, a link
            // pending, a client behind.
            const under_way = w.state.operations.len != 0;
            const wanted = laws.wantedSignIns(w.state);
            const ring_before = w.state.ring.last;
            var checkpoint_work = false;
            for (w.state.operations.constSlice()) |*op| switch (op.work) {
                .create_checkpoint, .restore, .fork => checkpoint_work = true,
                else => {},
            };
            var answers: usize = 0;
            const stuck: usize = if (w.plants(.driver_never_answers)) 1 else 0;
            while (answers < laws.bounds.drain_answers) : (answers += 1) {
                if (w.nextToAnswer(stuck)) |index| {
                    const asked = w.asked.items[index].row;
                    const last = w.state.ring.last;
                    // Planted: a driver says it failed to make a checkpoint, a restore or a fork.
                    const told: DriverOutcome = if (w.plants(.checkpoint_driver_fails) and checkpointWork(&asked.effect)) .{ .failed = .disk_too_small } else .ok;
                    try w.answer(index, told, actions.calm);
                    if (w.violation != null) return;
                    if (w.succeeded(asked.op, &asked.effect, last)) |detail| return w.fail(.operations_succeed_without_faults, detail);
                } else {
                    // An effect waiting to be asked again goes out once the clock passes its wait.
                    var wait: ?u64 = null;
                    for (w.state.operations.constSlice()) |*op| {
                        const until = op.waitingUntil() orelse continue;
                        wait = if (wait) |x| @min(x, until) else until;
                    }
                    const until = wait orelse break;
                    w.awake = @max(w.awake, until);
                    _ = try w.tick(w.awake, actions.calm);
                }
                if (w.violation != null) return;
            }
            if (checkpoint_work) w.cov.checked(.operations_succeed_without_faults);
            for (w.dead.items) |h| {
                if (h.shown_gone) continue;
                // Still held: the operation that holds it is the law of operations' to end.
                if (laws.rowOf(&w.state.computers, h.computer)) |row| if (row.op != null) continue;
                if (laws.deadHelperGone(w.state, h.computer)) |detail| return w.fail(.dead_helper_never_shown_alive, detail);
            }
            if (w.dead.items.len != 0) w.cov.checked(.dead_helper_never_shown_alive);
            if (laws.checkpointWorkSettled(w.state)) |detail| return w.fail(.checkpoint_work_settles, detail);
            if (checkpoint_work) w.cov.checked(.checkpoint_work_settles);
            if (laws.policyConverged(w.state, &w.policies)) |detail| return w.fail(.policy_converges, detail);
            if (w.state.computers.len != 0) w.cov.checked(.policy_converges);
            if (laws.signInsCompleted(w.state, &wanted, ring_before)) |detail| return w.fail(.a_fault_free_sign_in_completes, detail);
            if (wanted.len != 0) w.cov.checked(.a_fault_free_sign_in_completes);
            if (laws.operationsEnded(w.state)) |detail| return w.fail(.operations_end_once_drivers_answer, detail);
            if (under_way) w.cov.checked(.operations_end_once_drivers_answer);

            // The clock passes every link's time, then ticks again while the core asks for it.
            const pending = w.state.links.len != 0;
            var oneshot = false;
            for (w.state.ports.constSlice()) |*port| switch (port.kind) {
                .oneshot_callback => oneshot = true,
                .forward => {},
            };
            if (!w.plants(.clock_stands_still)) w.awake += limits.link_ttl_ns;
            var ticks: usize = 0;
            while (ticks < laws.bounds.expiry_ticks) : (ticks += 1) {
                // Planted: the clock passes a one-shot port's time, and the engine is never told.
                if (w.plants(.clock_never_read) and oneshot) break;
                const deadline = try w.tick(w.awake, actions.calm);
                if (w.violation != null) return;
                const due = deadline orelse break;
                if (due > w.awake) break;
            }
            if (laws.portsEnded(w.state, w.awake)) |detail| return w.fail(.ports_end_once_their_time_passed, detail);
            if (oneshot) w.cov.checked(.ports_end_once_their_time_passed);
            if (laws.linksResolved(w.state)) |detail| return w.fail(.links_resolve_once_their_time_passed, detail);
            if (pending) w.cov.checked(.links_resolve_once_their_time_passed);

            // Every client connects again and reads.
            if (!clients) return;
            var behind = false;
            for (w.clients) |*cl| {
                if (!laws.shows(cl.follower.view(), w.state)) behind = true;
            }
            for (w.clients, 0..) |*cl, i| {
                if (w.plants(.client_stops_reading) and i == w.clients.len - 1) continue;
                cl.connected = true;
                var reads_done: usize = 0;
                while (reads_done < laws.bounds.follow_reads) : (reads_done += 1) {
                    switch (w.readEvents(cl, 0)) {
                        .resynced, .events => {},
                        .nothing => break,
                    }
                    if (w.violation != null) return;
                }
            }
            for (w.clients) |*cl| {
                if (laws.caughtUp(cl.follower.view(), w.state)) |detail| return w.fail(.clients_catch_up, detail);
            }
            if (behind) w.cov.checked(.clients_catch_up);
        }
    };
}
