//! The simulator: the core, its saved state and its log, driven by simulated clients and drivers
//! over a seeded random history. It loses replies, repeats calls with the same and with other
//! content, sends old numbers, evicts sessions, leaves clients behind until the ring has wrapped,
//! stops the engine at any point (torn log writes included), starts it again from its saved state
//! and log, and rebuilds the engine under a new history. After every step it checks:
//!
//! - `app-shows-only-real-states`: every client's state equals the state the engine had at that
//!   client's history and event number, and a client never applies an event across a hole;
//! - `repeated-call-does-nothing-twice`: a repeated call, or a repeated driver result, changes no
//!   byte of the state, puts out no event and no effect, and gets its first reply;
//! - that a restart from the saved state and the log rebuilds the same state, byte for byte;
//! - that an input refused by validation never reaches the core;
//! - that every state the engine is in between two inputs, and every state a client shows,
//!   holds its invariants (`core.invariants`), and that nothing that only grows went back.
//!
//! Each check has a fault planted for it (`core.Planted`), and a test shows the check catches it.

const std = @import("std");
const engine = @import("engine");
const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const codec = core.codec;
const Projection = core.projection.Projection;
const Follower = core.projection.Follower;
const State = core.State;
const Planted = core.Planted;

pub const Property = enum {
    app_shows_only_real_states,
    repeated_call_does_nothing_twice,
    restart_rebuilds_the_same_state,
    refused_input_never_reaches_the_core,
    state_holds_its_invariants,
};

pub const Violation = struct {
    seed: u64,
    step: u64,
    property: Property,
    detail: []const u8,
};

pub const Stats = struct {
    steps: u64 = 0,
    inputs_logged: u64 = 0,
    repeats_checked: u64 = 0,
    content_differs_checked: u64 = 0,
    number_too_low_checked: u64 = 0,
    driver_repeats_checked: u64 = 0,
    replies_lost: u64 = 0,
    follows: u64 = 0,
    resyncs: u64 = 0,
    ring_wrap_resyncs: u64 = 0,
    history_resyncs: u64 = 0,
    crashes: u64 = 0,
    torn_tails: u64 = 0,
    saves: u64 = 0,
    rebuilds: u64 = 0,
    evictions_seen: u64 = 0,
    refused_inputs: u64 = 0,
    stale_history_checked: u64 = 0,
    evicted_session_checked: u64 = 0,
    secret_value_checked: u64 = 0,
    partial_inputs_checked: u64 = 0,
    stale_slots_replayed_over: u64 = 0,
    unknown_checkpoints_answered: u64 = 0,
    events: u64 = 0,
    states_checked: u64 = 0,
    table_full_answered: u64 = 0,
};

pub const Result = struct {
    violation: ?Violation,
    stats: Stats,
};

pub const Options = struct {
    seed: u64,
    steps: u64,
    clients: usize = 3,
};

const Key = struct { history: u128, seq: u64 };
const CallKey = struct { history: u128, session: u64, number: u64 };
const Recorded = struct { reply: api.Reply, body_hash: [32]u8 };

const body_max = 8192;
/// Slots of the simulated log. The engine saves before the log is full, and writes the next
/// save's slots over the older ones from the first slot.
const log_slots = 256;
/// The key of the transport's digest of secret values.
const secret_key: [32]u8 = @splat(0x5e);
/// Steps between two follows of the sleepy client: more events than the ring holds.
const sleepy_period = 4000;
/// One step in this many rebuilds the engine under a new history.
const rebuild_odds = 5000;

const Pending = struct {
    number: u64,
    len: usize,
    bytes: [body_max]u8,

    fn body(p: *const Pending) []const u8 {
        return p.bytes[0..p.len];
    }
};

const ModelSession = struct { id: u64, used: u64 };

/// The checkpoint driver's catalog, which stands for the one on disk: the checkpoints it made.
/// A restore or a fork of any other checkpoint fails with `unknown_checkpoint`, however many
/// failed checkpoints the core still remembers.
pub const Catalog = struct {
    made: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn deinit(c: *Catalog, gpa: std.mem.Allocator) void {
        c.made.deinit(gpa);
    }

    pub fn clear(c: *Catalog) void {
        c.made.clearRetainingCapacity();
    }

    /// The driver's answer to `effect`. Asked again about the same checkpoint, it answers the
    /// same, as a driver keyed by what it makes does.
    pub fn answer(c: *Catalog, gpa: std.mem.Allocator, effect: *const core.Effect, random: std.Random) !core.effects.DriverOutcome {
        switch (effect.*) {
            .create_checkpoint => |e| {
                if (c.made.contains(ids.raw(e.checkpoint))) return .ok;
                if (random.uintLessThan(u8, 100) < 70) {
                    try c.made.put(gpa, ids.raw(e.checkpoint), {});
                    return .ok;
                }
                return .{ .failed = .disk_too_small };
            },
            .restore_checkpoint => |e| if (!c.made.contains(ids.raw(e.checkpoint))) return .{ .failed = .unknown_checkpoint },
            .fork_computer => |e| if (!c.made.contains(ids.raw(e.checkpoint))) return .{ .failed = .unknown_checkpoint },
            else => {},
        }
        if (random.uintLessThan(u8, 100) < 85) return .ok;
        const generic = [_]core.effects.DriverFailure{ .failed, .disk_too_small, .port_busy };
        return .{ .failed = generic[random.uintLessThan(usize, generic.len)] };
    }
};

const Client = struct {
    session: ?ids.SessionId = null,
    session_history: u128 = 0,
    next_number: u64 = 1,
    /// The highest number of this session the engine carried out.
    carried_out: u64 = 0,
    pending: ?*Pending = null,
    pending_store: *Pending,
    follower: *Follower,
    connected: bool = true,
    /// A client that follows rarely, so the ring leaves it behind.
    sleepy: bool,
};

/// One stop of the engine, chosen before an input is applied.
const Crash = enum { none, before_write, torn_write, after_flush };

const Fed = union(enum) {
    /// Validation refused the input; it never reached the core.
    refused: api.ErrorCode,
    /// The engine stopped before the input reached the disk.
    lost,
    applied: struct { out: core.Outputs, reply_lost: bool },
};

pub fn run(comptime planted: Planted, gpa: std.mem.Allocator, options: Options) !Result {
    // At least one client calls the engine; the first one also follows it rarely.
    if (options.clients == 0 or options.steps == 0) return error.InvalidOptions;
    var w = try World(planted).init(gpa, options);
    defer w.deinit();
    while (w.stats.steps < options.steps and w.violation == null) {
        try w.step();
        w.stats.steps += 1;
        if (w.violation == null) try w.checkClients();
        if (w.violation == null) w.checkInvariants();
    }
    return .{ .violation = w.violation, .stats = w.stats };
}

fn World(comptime planted: Planted) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        options: Options,
        prng: std.Random.DefaultPrng,
        stats: Stats = .{},
        violation: ?Violation = null,

        state: *State,
        scratch_view: *Projection,
        batch: *core.events.Batch,
        save_buf: []u8,
        slot_buf: *[core.limits.log_slot_size]u8,
        saved: std.ArrayList(u8) = .empty,
        save_number: u64 = 0,
        /// The log, a ring of slots of full size, as on disk.
        log: []([core.limits.log_slot_size]u8),
        log_views: [][]const u8,
        /// Where the next slot is written, and how far the log was ever written.
        log_pos: usize = 0,
        log_high: usize = 0,

        digests: std.AutoHashMapUnmanaged(Key, [32]u8) = .empty,
        replies: std.AutoHashMapUnmanaged(CallKey, Recorded) = .empty,
        clients: []Client,
        driver: std.ArrayList(core.EffectRow) = .empty,
        delivered: std.ArrayList(core.effects.DriverResult) = .empty,
        next_history: u128 = 0x5b1e_0000_0000_0000,
        awake: u64 = 0,
        names: u64 = 0,
        /// Where the state stood after the last step, to hold the next to it.
        marks: core.invariants.Marks = undefined,
        catalog: Catalog = .{},
        /// The simulator's own model of the engine's session table, kept from what it sent
        /// and what the engine answered, never read from the engine's state.
        model_sessions: std.ArrayList(ModelSession) = .empty,
        model_next_session: u64 = 1,
        model_clock: u64 = 0,
        seal_scratch: *api.Request,
        seal_buf: []u8,

        fn init(gpa: std.mem.Allocator, options: Options) !Self {
            const state = try gpa.create(State);
            const clients = try gpa.alloc(Client, options.clients);
            for (clients, 0..) |*c, i| {
                c.* = .{
                    .pending_store = try gpa.create(Pending),
                    .follower = try gpa.create(Follower),
                    .sleepy = i == 0,
                };
            }
            var w: Self = .{
                .gpa = gpa,
                .options = options,
                .prng = .init(options.seed),
                .state = state,
                .scratch_view = try gpa.create(Projection),
                .batch = try gpa.create(core.events.Batch),
                .save_buf = try gpa.alloc(u8, codec.state_size_max),
                .slot_buf = try gpa.create([core.limits.log_slot_size]u8),
                .log = try gpa.alloc([core.limits.log_slot_size]u8, log_slots),
                .log_views = try gpa.alloc([]const u8, log_slots),
                .seal_scratch = try gpa.create(api.Request),
                .seal_buf = try gpa.alloc(u8, api.body_size_max),
                .clients = clients,
            };
            for (w.log, w.log_views) |*slot, *view| {
                @memset(slot, 0);
                view.* = slot;
            }
            try w.newHistory();
            w.marks = core.invariants.marksOf(w.state);
            for (w.clients) |*c| c.follower.reset(w.state);
            return w;
        }

        fn deinit(w: *Self) void {
            const gpa = w.gpa;
            gpa.free(w.log);
            gpa.free(w.log_views);
            gpa.destroy(w.seal_scratch);
            gpa.free(w.seal_buf);
            w.catalog.deinit(gpa);
            w.model_sessions.deinit(gpa);
            w.saved.deinit(gpa);
            w.digests.deinit(gpa);
            w.replies.deinit(gpa);
            w.driver.deinit(gpa);
            w.delivered.deinit(gpa);
            for (w.clients) |*c| {
                gpa.destroy(c.pending_store);
                gpa.destroy(c.follower);
            }
            gpa.free(w.clients);
            gpa.destroy(w.scratch_view);
            gpa.destroy(w.batch);
            gpa.free(w.save_buf);
            gpa.destroy(w.slot_buf);
            gpa.destroy(w.state);
        }

        fn random(w: *Self) std.Random {
            return w.prng.random();
        }

        fn chance(w: *Self, percent: u64) bool {
            return w.random().uintLessThan(u64, 100) < percent;
        }

        fn fail(w: *Self, property: Property, detail: []const u8) void {
            if (w.violation == null) {
                w.violation = .{ .seed = w.options.seed, .step = w.stats.steps, .property = property, .detail = detail };
            }
        }

        // -------------------------------------------------------------------------------------
        // The engine's disk
        // -------------------------------------------------------------------------------------

        fn newHistory(w: *Self) !void {
            w.next_history += 1;
            w.state.init(ids.make(ids.HistoryId, w.next_history));
            w.save_number = 0;
            try w.save();
            w.driver.clearRetainingCapacity();
            w.delivered.clearRetainingCapacity();
            w.catalog.clear();
            w.model_sessions.clearRetainingCapacity();
            w.model_next_session = 1;
            try w.recordDigest();
        }

        fn save(w: *Self) !void {
            w.save_number += 1;
            const bytes = try codec.encodeState(w.state, w.save_number, w.save_buf);
            w.saved.clearRetainingCapacity();
            try w.saved.appendSlice(w.gpa, bytes);
            // The slots of the saves before stay, and are written over from the first slot.
            w.log_pos = 0;
            w.stats.saves += 1;
        }

        fn stateDigest(w: *Self) [32]u8 {
            return api.digest(State, w.state);
        }

        fn recordDigest(w: *Self) !void {
            w.scratch_view.fill(w.state);
            try w.digests.put(w.gpa, .{ .history = ids.raw(w.state.history), .seq = w.state.ring.last }, core.projection.digest(w.scratch_view));
        }

        /// The engine stops; it starts again from its saved state and log.
        fn crashAndRestart(w: *Self, expected: [32]u8) !void {
            w.stats.crashes += 1;
            const replayed = codec.replay(planted, w.state, w.saved.items, w.log_views[0..w.log_high]) catch |err| {
                w.fail(.restart_rebuilds_the_same_state, @errorName(err));
                return;
            };
            if (replayed.dropped_torn_tail) w.stats.torn_tails += 1;
            if (replayed.applied < w.log_high) w.stats.stale_slots_replayed_over += 1;
            // The engine writes its next slot after the last one it replayed.
            w.log_pos = replayed.applied;
            if (!std.mem.eql(u8, &expected, &w.stateDigest())) {
                w.fail(.restart_rebuilds_the_same_state, "the state after a restart differs from the state before the stop");
                return;
            }
            // The drivers learn again what is under way.
            w.driver.clearRetainingCapacity();
            for (w.state.operations.constSlice()) |*op| try w.driver.append(w.gpa, op.effectRow());
            for (w.clients) |*c| c.connected = w.chance(50);
        }

        fn pickCrash(w: *Self) Crash {
            if (!w.chance(2)) return .none;
            return switch (w.random().uintLessThan(u8, 3)) {
                0 => .before_write,
                1 => .torn_write,
                else => .after_flush,
            };
        }

        /// One turn of the loop around the core: validate, apply, write the log, flush, and only
        /// then let the outputs leave.
        fn feed(w: *Self, raw: *const input.Raw) !Fed {
            const in = input.validate(raw) catch |err| return .{ .refused = input.refusal(err) };
            const crash = w.pickCrash();
            const before = switch (crash) {
                .before_write, .torn_write => w.stateDigest(),
                .none, .after_flush => undefined,
            };
            if (crash == .before_write) {
                try w.crashAndRestart(before);
                return .lost;
            }
            var out: core.Outputs = undefined;
            try core.applyPlanted(planted, w.state, &in, &out);
            if (!out.changed) return .{ .applied = .{ .out = out, .reply_lost = false } };

            const slot = try codec.encodeSlot(.{
                .input = w.state.last_input,
                .save = w.save_number,
                .history = w.state.history,
                .wall_ns = @intCast(w.awake),
                .awake_ns = w.awake,
            }, &in.body, w.slot_buf);
            const target = &w.log[w.log_pos];
            if (crash == .torn_write) {
                // Half the slot reached the disk, over what the slot held before.
                const half = slot.len / 2 + 1;
                @memcpy(target[0..half], slot[0..half]);
                target[half - 1] ^= 0x5a;
                w.log_high = @max(w.log_high, w.log_pos + 1);
                try w.crashAndRestart(before);
                return .lost;
            }
            @memcpy(target[0..slot.len], slot);
            w.log_pos += 1;
            w.log_high = @max(w.log_high, w.log_pos);
            w.stats.inputs_logged += 1;
            if (out.events) |range| {
                const count = range.last - range.first + 1;
                if (count > api.events_per_message_max) w.fail(.app_shows_only_real_states, "one input put out more events than one message holds");
                w.stats.events += count;
                try w.recordDigest();
            }
            try w.driver.appendSlice(w.gpa, out.effects.constSlice());
            if (w.log_pos >= log_slots - 1) try w.save();
            if (crash == .after_flush) {
                try w.crashAndRestart(w.stateDigest());
                return .{ .applied = .{ .out = out, .reply_lost = true } };
            }
            return .{ .applied = .{ .out = out, .reply_lost = false } };
        }

        // -------------------------------------------------------------------------------------
        // Steps
        // -------------------------------------------------------------------------------------

        fn step(w: *Self) !void {
            // The sleepy client follows once in a while, after the ring has wrapped.
            if (w.stats.steps % sleepy_period == sleepy_period - 1) return w.follow(0, true);
            if (w.random().uintLessThan(u64, rebuild_odds) == 0) return w.rebuild();
            const roll = w.random().uintLessThan(u64, 100);
            const c = w.random().uintLessThan(usize, w.clients.len);
            if (roll < 30) return w.newCall(c);
            if (roll < 40) return w.retry(c);
            if (roll < 44) return w.retryOther(c);
            if (roll < 47) return w.staleNumber(c);
            if (roll < 60) return w.follow(c, false);
            if (roll < 62) {
                w.clients[c].connected = !w.clients[c].connected;
                return;
            }
            if (roll < 76) return w.driverResult();
            if (roll < 79) return w.driverRepeat();
            if (roll < 83) return w.observe();
            if (roll < 87) return w.tick();
            if (roll < 89) return w.crashNow();
            if (roll < 91) return w.save();
            if (roll < 93) return w.registerBurst();
            if (roll < 97) return w.refusedInput();
        }

        fn crashNow(w: *Self) !void {
            try w.crashAndRestart(w.stateDigest());
        }

        /// The engine's state is lost and set up again: a new history begins.
        fn rebuild(w: *Self) !void {
            w.stats.rebuilds += 1;
            try w.newHistory();
        }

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

        /// The transport: checks the frame and seals its body, so a secret's value goes to the
        /// secret store and only its digest to the core; then the loop takes the input.
        fn deliver(w: *Self, origin: api.CallerOrigin, h: api.Header, body: []const u8) !Fed {
            const sealed: []const u8 = switch (h.kind) {
                .register => blk: {
                    api.checkFrame(h, body) catch return .{ .refused = .invalid_input };
                    break :blk "";
                },
                else => (api.seal(&secret_key, h, body, w.seal_buf, w.seal_scratch) catch return .{ .refused = .invalid_input }).body,
            };
            const raw: input.Raw = .{ .frame = .{ .origin = origin, .header = h, .sealed = sealed } };
            return w.feed(&raw);
        }

        fn register(w: *Self, ci: ?usize) !void {
            const fed = try w.deliver(.host, header(.register, 0, 0, ""), "");
            switch (fed) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "a register was refused"),
                .lost => {},
                .applied => |a| {
                    try w.modelRegister(&a.out);
                    if (w.violation != null) return;
                    if (a.out.events) |range| {
                        var seq = range.first;
                        while (seq <= range.last) : (seq += 1) {
                            const record = w.state.ring.get(seq) orelse continue;
                            switch (record.event) {
                                .session_evicted => w.stats.evictions_seen += 1,
                                else => {},
                            }
                        }
                    }
                    if (a.reply_lost or w.chance(5)) {
                        w.stats.replies_lost += 1;
                        return;
                    }
                    const i = ci orelse return;
                    const cl = &w.clients[i];
                    switch (a.out.answer.?) {
                        .registered => |id| {
                            cl.session = id;
                            cl.session_history = ids.raw(w.state.history);
                            cl.next_number = 1;
                            cl.carried_out = 0;
                            cl.pending = null;
                        },
                        .reply => w.fail(.refused_input_never_reaches_the_core, "a register got a reply"),
                    }
                },
            }
        }

        fn registerBurst(w: *Self) !void {
            const n = w.random().uintLessThan(usize, core.limits.sessions);
            for (0..n) |_| try w.register(null);
        }

        /// Whether the client holds a session, of this history or of one before a rebuild.
        fn ready(w: *Self, ci: usize) bool {
            return w.clients[ci].session != null;
        }

        fn newCall(w: *Self, ci: usize) !void {
            if (!w.ready(ci)) return w.register(ci);
            const cl = &w.clients[ci];
            if (cl.pending != null) return w.retry(ci);
            const p = cl.pending_store;
            p.number = cl.next_number;
            p.len = try w.makeCall(&p.bytes);
            cl.pending = p;
            try w.send(ci, p.number, p.body());
        }

        fn retry(w: *Self, ci: usize) !void {
            if (!w.ready(ci)) return;
            const p = w.clients[ci].pending orelse return;
            try w.send(ci, p.number, p.body());
        }

        fn retryOther(w: *Self, ci: usize) !void {
            if (!w.ready(ci)) return;
            const p = w.clients[ci].pending orelse return;
            var other: [body_max]u8 = undefined;
            const len = if (w.chance(50)) try otherSecretValue(p.body(), &other) orelse try w.makeCall(&other) else try w.makeCall(&other);
            if (std.mem.eql(u8, &try contentOf(other[0..len]), &try contentOf(p.body()))) return;
            if (p.number > w.clients[ci].carried_out) {
                // Not carried out yet: the caller may still change its mind.
                @memcpy(p.bytes[0..len], other[0..len]);
                p.len = len;
            }
            try w.send(ci, p.number, other[0..len]);
        }

        fn staleNumber(w: *Self, ci: usize) !void {
            if (!w.ready(ci)) return;
            const cl = &w.clients[ci];
            if (cl.next_number < 3) return;
            const number = 1 + w.random().uintLessThan(u64, cl.next_number - 2);
            var body: [body_max]u8 = undefined;
            const len = try w.makeCall(&body);
            try w.send(ci, number, body[0..len]);
        }

        /// The same `secrets.add`, with another value, when `body` is one.
        fn otherSecretValue(body: []const u8, out: *[body_max]u8) !?usize {
            var call: api.MutationCall = undefined;
            try api.decodeAll(api.MutationCall, body, &call);
            switch (call) {
                .secrets => |*c| switch (c.*) {
                    .add => |*a| {
                        a.value = try api.SecretValue.init(if (std.mem.eql(u8, a.value.slice(), "other")) "another" else "other");
                        return (try api.encodeToBuffer(api.MutationCall, &call, out)).len;
                    },
                    else => return null,
                },
                else => return null,
            }
        }

        fn isSecretAdd(body: []const u8) !?[]const u8 {
            var call: api.MutationCall = undefined;
            try api.decodeAll(api.MutationCall, body, &call);
            return switch (call) {
                .secrets => |c| switch (c) {
                    .add => body,
                    else => null,
                },
                else => null,
            };
        }

        fn callKey(w: *Self, ci: usize, number: u64) CallKey {
            return .{
                .history = w.clients[ci].session_history,
                .session = ids.raw(w.clients[ci].session.?),
                .number = number,
            };
        }

        fn send(w: *Self, ci: usize, number: u64, body: []const u8) !void {
            const cl = &w.clients[ci];
            const session = cl.session.?;
            const key = w.callKey(ci, number);
            const body_hash = try contentOf(body);
            // A session of a history before a rebuild, or one evicted from the table, is never
            // used again, even when a session of the same id now exists.
            const stale_history = cl.session_history != ids.raw(w.state.history);
            const evicted = !stale_history and w.modelSession(session) == null;
            const held = !stale_history and !evicted;
            const known = if (held and number == cl.carried_out) w.replies.get(key) else null;
            const too_low = held and number < cl.carried_out;
            const watched = known != null or too_low or !held;
            const before_digest = if (watched) w.stateDigest() else undefined;
            const before_event = w.state.ring.last;

            var request_buf: [body_max + 32]u8 = undefined;
            const request_bytes = try wrap(ids.make(ids.HistoryId, cl.session_history), body, &request_buf);
            const fed = try w.deliver(.host, header(.request, ids.raw(session), number, request_bytes), request_bytes);
            const a = switch (fed) {
                .refused => {
                    w.fail(.refused_input_never_reaches_the_core, "a valid call was refused by validation");
                    return;
                },
                .lost => return,
                .applied => |a| a,
            };
            const reply = a.out.answer.?.reply;
            switch (reply) {
                .refused => |code| switch (code) {
                    .table_full => w.stats.table_full_answered += 1,
                    else => {},
                },
                .accepted => {},
            }

            if (!held) {
                if (stale_history) w.stats.stale_history_checked += 1 else w.stats.evicted_session_checked += 1;
                if (!std.meta.eql(reply, api.Reply{ .refused = .session_evicted })) {
                    return w.fail(.repeated_call_does_nothing_twice, "a call of an evicted or older session was not refused");
                }
                w.expectUnchanged(&a.out, before_digest, before_event);
                if (w.violation != null) return;
            } else if (known) |first| {
                const same = std.mem.eql(u8, &first.body_hash, &body_hash);
                if (same) {
                    w.stats.repeats_checked += 1;
                    if (!std.meta.eql(reply, first.reply)) return w.fail(.repeated_call_does_nothing_twice, "a repeat got another reply");
                } else {
                    w.stats.content_differs_checked += 1;
                    if (try isSecretAdd(body) != null) w.stats.secret_value_checked += 1;
                    if (!std.meta.eql(reply, api.Reply{ .refused = .content_differs })) {
                        return w.fail(.repeated_call_does_nothing_twice, "a repeat with other content was not refused");
                    }
                }
                w.expectUnchanged(&a.out, before_digest, before_event);
                if (w.violation != null) return;
            } else if (too_low) {
                w.stats.number_too_low_checked += 1;
                if (!std.meta.eql(reply, api.Reply{ .refused = .number_too_low })) {
                    return w.fail(.repeated_call_does_nothing_twice, "an old number was not refused");
                }
                w.expectUnchanged(&a.out, before_digest, before_event);
                if (w.violation != null) return;
            } else if (a.out.changed) {
                try w.replies.put(w.gpa, key, .{ .reply = reply, .body_hash = body_hash });
                cl.carried_out = number;
                w.modelUse(session);
            }

            if (a.reply_lost or w.chance(10)) {
                w.stats.replies_lost += 1;
                return;
            }
            // The reply reaches the client.
            const consumed = a.out.changed or (known != null and std.mem.eql(u8, &known.?.body_hash, &body_hash));
            const is_pending = if (cl.pending) |p| p.number == number else false;
            if (consumed and is_pending) {
                cl.pending = null;
                cl.next_number = number + 1;
            }
            switch (reply) {
                .refused => |code| switch (code) {
                    .session_evicted => {
                        cl.session = null;
                        cl.pending = null;
                    },
                    else => {},
                },
                .accepted => {},
            }
        }

        /// The body of a request: `call`, encoded, under `history`.
        fn wrap(history: ids.HistoryId, call: []const u8, out: []u8) ![]u8 {
            var envelope: api.Request = .{ .history = history, .call = undefined };
            try api.decodeAll(api.MutationCall, call, &envelope.call);
            return api.encodeToBuffer(api.Request, &envelope, out);
        }

        /// What makes two calls the same: their bytes, the secret's value included.
        fn contentOf(body: []const u8) ![32]u8 {
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(body, &hash, .{});
            return hash;
        }

        fn modelSession(w: *Self, session: ids.SessionId) ?usize {
            for (w.model_sessions.items, 0..) |m, i| {
                if (m.id == ids.raw(session)) return i;
            }
            return null;
        }

        fn modelUse(w: *Self, session: ids.SessionId) void {
            const i = w.modelSession(session) orelse return;
            w.model_clock += 1;
            w.model_sessions.items[i].used = w.model_clock;
        }

        /// A register reached the engine: the model evicts the session used longest ago when
        /// the table is full, and gives the next id, which the engine must have given too.
        fn modelRegister(w: *Self, out: *const core.Outputs) !void {
            if (w.model_sessions.items.len == core.limits.sessions) {
                var oldest: usize = 0;
                for (w.model_sessions.items, 0..) |m, i| {
                    if (m.used < w.model_sessions.items[oldest].used) oldest = i;
                }
                _ = w.model_sessions.orderedRemove(oldest);
            }
            const id = w.model_next_session;
            w.model_next_session += 1;
            w.model_clock += 1;
            try w.model_sessions.append(w.gpa, .{ .id = id, .used = w.model_clock });
            switch (out.answer orelse return w.fail(.repeated_call_does_nothing_twice, "a register got no answer")) {
                .registered => |given| if (ids.raw(given) != id) w.fail(.repeated_call_does_nothing_twice, "the engine gave another session than the model"),
                .reply => w.fail(.repeated_call_does_nothing_twice, "a register got a reply"),
            }
        }

        fn expectUnchanged(w: *Self, out: *const core.Outputs, before_digest: [32]u8, before_event: u64) void {
            if (out.changed or out.effects.len != 0 or w.state.ring.last != before_event) {
                return w.fail(.repeated_call_does_nothing_twice, "a repeat put out events or effects");
            }
            if (!std.mem.eql(u8, &before_digest, &w.stateDigest())) {
                return w.fail(.repeated_call_does_nothing_twice, "a repeat changed the state");
            }
        }

        // -------------------------------------------------------------------------------------
        // Calls
        // -------------------------------------------------------------------------------------

        const host_pool = [_][]const u8{ "api.github.com", "pypi.org", "registry.npmjs.org", "8.8.8.8", "api.anthropic.com", "crates.io" };
        const env_pool = [_][]const u8{ "GITHUB_TOKEN", "NPM_TOKEN", "API_KEY" };
        const port_pool = [_]u16{ 3000, 8080, 8085, 5173 };

        fn pickComputer(w: *Self) ids.ComputerId {
            const list = w.state.computers.constSlice();
            if (list.len == 0 or w.chance(10)) return ids.make(ids.ComputerId, 1 + w.random().uintLessThan(u64, 40));
            return list[w.random().uintLessThan(usize, list.len)].id;
        }

        fn pickSecret(w: *Self) ids.SecretId {
            const list = w.state.secrets.constSlice();
            if (list.len == 0 or w.chance(10)) return ids.make(ids.SecretId, 1 + w.random().uintLessThan(u64, 20));
            return list[w.random().uintLessThan(usize, list.len)].id;
        }

        fn pickLink(w: *Self) ids.LinkId {
            const list = w.state.links.constSlice();
            if (list.len == 0 or w.chance(10)) return ids.make(ids.LinkId, 1 + w.random().uintLessThan(u64, 20));
            return list[w.random().uintLessThan(usize, list.len)].id;
        }

        fn pickPort(w: *Self) ids.PortId {
            const list = w.state.ports.constSlice();
            if (list.len == 0 or w.chance(10)) return ids.make(ids.PortId, 1 + w.random().uintLessThan(u64, 20));
            return list[w.random().uintLessThan(usize, list.len)].id;
        }

        fn pickHost(w: *Self) !api.Host {
            return api.Host.init(host_pool[w.random().uintLessThan(usize, host_pool.len)]);
        }

        fn pickCheckpoint(w: *Self) ids.CheckpointId {
            return ids.make(ids.CheckpointId, 1 + w.random().uintLessThan(u64, w.state.next.checkpoint + 1));
        }

        fn makeCall(w: *Self, buf: *[body_max]u8) !usize {
            const call = try w.randomCall();
            return (try api.encodeToBuffer(api.MutationCall, &call, buf)).len;
        }

        fn randomCall(w: *Self) !api.MutationCall {
            const computer = w.pickComputer();
            var name_buf: [16]u8 = undefined;
            return switch (w.random().uintLessThan(u8, 20)) {
                0 => .{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .limited } } },
                1 => .{ .computers = .{ .start = .{ .computer = computer } } },
                2 => .{ .computers = .{ .stop = .{ .computer = computer } } },
                3 => .{ .computers = .{ .pause = .{ .computer = computer } } },
                4 => .{ .computers = .{ .@"resume" = .{ .computer = computer } } },
                5 => .{ .computers = .{ .drop = .{ .computer = computer } } },
                6 => .{ .network = .{ .set_mode = .{ .computer = computer, .mode = w.random().enumValue(api.NetworkMode) } } },
                7 => .{ .network = .{ .allow_host = .{ .computer = computer, .host = try w.pickHost() } } },
                8 => .{ .network = .{ .revoke_host = .{ .computer = computer, .host = try w.pickHost() } } },
                9 => blk: {
                    var hosts: api.SecretHosts = .{};
                    try hosts.append(try w.pickHost());
                    var value_buf: [24]u8 = undefined;
                    const value = try std.fmt.bufPrint(&value_buf, "value-{d}", .{w.random().int(u32)});
                    var secret_name: [8]u8 = undefined;
                    break :blk .{ .secrets = .{ .add = .{
                        .name = try api.SecretName.init(try std.fmt.bufPrint(&secret_name, "s{d}", .{w.random().uintLessThan(u8, 6)})),
                        .allowed_hosts = hosts,
                        .value = try api.SecretValue.init(value),
                    } } };
                },
                10 => .{ .secrets = .{ .attach = .{
                    .secret = w.pickSecret(),
                    .computer = computer,
                    .env_var = try api.EnvVar.init(env_pool[w.random().uintLessThan(usize, env_pool.len)]),
                } } },
                11 => .{ .secrets = .{ .detach = .{ .secret = w.pickSecret(), .computer = computer } } },
                12 => .{ .secrets = .{ .delete = .{ .secret = w.pickSecret() } } },
                13 => .{ .checkpoints = .{ .create = .{ .computer = computer, .label = null } } },
                14 => .{ .checkpoints = .{ .restore = .{ .computer = computer, .checkpoint = w.pickCheckpoint() } } },
                15 => .{ .checkpoints = .{ .fork = .{
                    .computer = computer,
                    .checkpoint = w.pickCheckpoint(),
                    .name = try api.ComputerName.init(try std.fmt.bufPrint(&name_buf, "fork-{d}", .{w.random().uintLessThan(u8, 50)})),
                } } },
                16 => .{ .links = .{ .approve = .{ .link = w.pickLink() } } },
                17 => .{ .links = .{ .deny = .{ .link = w.pickLink() } } },
                18 => .{ .ports = .{ .open = .{
                    .computer = computer,
                    .guest_port = port_pool[w.random().uintLessThan(usize, port_pool.len)],
                    .kind = if (w.chance(85)) .oneshot_callback else .forward,
                } } },
                else => .{ .ports = .{ .close = .{ .port = w.pickPort() } } },
            };
        }

        // -------------------------------------------------------------------------------------
        // Drivers, observations and the clock
        // -------------------------------------------------------------------------------------

        fn driverResult(w: *Self) !void {
            if (w.driver.items.len == 0) return;
            const row = w.driver.swapRemove(w.random().uintLessThan(usize, w.driver.items.len));
            const result: core.effects.DriverResult = .{
                .effect = row.id,
                .op = row.op,
                .outcome = try w.catalog.answer(w.gpa, &row.effect, w.random()),
            };
            switch (result.outcome) {
                .failed => |f| switch (f) {
                    .unknown_checkpoint => w.stats.unknown_checkpoints_answered += 1,
                    .failed, .disk_too_small, .port_busy => {},
                },
                .ok => {},
            }
            const raw: input.Raw = .{ .driver = result };
            switch (try w.feed(&raw)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "a driver result was refused"),
                .lost => {},
                .applied => {
                    if (w.delivered.items.len >= 64) _ = w.delivered.orderedRemove(0);
                    try w.delivered.append(w.gpa, result);
                },
            }
        }

        /// A driver sends a result again. Unless its effect is still under way (its first send was
        /// lost in a stop), it changes nothing.
        fn driverRepeat(w: *Self) !void {
            if (w.delivered.items.len == 0) return;
            const result = w.delivered.items[w.random().uintLessThan(usize, w.delivered.items.len)];
            for (w.state.operations.constSlice()) |*op| {
                if (op.effect == result.effect) return;
            }
            const before_digest = w.stateDigest();
            const before_event = w.state.ring.last;
            const raw: input.Raw = .{ .driver = result };
            switch (try w.feed(&raw)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "a driver result was refused"),
                .lost => {},
                .applied => |a| {
                    w.stats.driver_repeats_checked += 1;
                    w.expectUnchanged(&a.out, before_digest, before_event);
                },
            }
        }

        fn observe(w: *Self) !void {
            const raw: input.Raw = if (w.chance(70)) .{ .observation = .{ .link_requested = .{
                .computer = w.pickComputer(),
                .url = try api.Url.init("https://accounts.example.com/o/oauth2/auth?redirect_uri=http://127.0.0.1:8085/"),
                .callback_port = if (w.chance(60)) port_pool[w.random().uintLessThan(usize, port_pool.len)] else null,
            } } } else .{ .observation = .{ .port_finished = .{ .port = w.pickPort() } } };
            switch (try w.feed(&raw)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "an observation was refused"),
                .lost, .applied => {},
            }
        }

        fn tick(w: *Self) !void {
            w.awake += w.random().uintLessThan(u64, 240 * std.time.ns_per_s);
            const raw: input.Raw = .{ .clock = .{ .awake_ns = w.awake } };
            switch (try w.feed(&raw)) {
                .refused => w.fail(.refused_input_never_reaches_the_core, "a clock input was refused"),
                .lost, .applied => {},
            }
        }

        /// A malformed input, which validation must refuse before the core sees it: it goes
        /// through the same loop as every input, and neither the state nor the log changes.
        fn refusedInput(w: *Self) !void {
            var call_buf: [body_max]u8 = undefined;
            const call_len = try w.makeCall(&call_buf);
            var buf: [body_max + 64]u8 = undefined;
            const good = try wrap(w.state.history, call_buf[0..call_len], &buf);
            const len = good.len;
            // A malformed message, through the transport, or a malformed input from a driver.
            const Bad = union(enum) { message: struct { h: api.Header, body: []const u8 }, raw: input.Raw };
            var bad: Bad = undefined;
            switch (w.random().uintLessThan(u8, 8)) {
                0 => {
                    buf[len] = 0;
                    bad = .{ .message = .{ .h = header(.request, 1, 1, buf[0 .. len + 1]), .body = buf[0 .. len + 1] } };
                },
                1 => {
                    buf[16] = 0xee;
                    bad = .{ .message = .{ .h = header(.request, 1, 1, buf[0..len]), .body = buf[0..len] } };
                },
                2 => {
                    var h = header(.request, 1, 1, buf[0..len]);
                    h.body_crc +%= 1;
                    bad = .{ .message = .{ .h = h, .body = buf[0..len] } };
                },
                3 => {
                    const host: api.Request = .{ .history = w.state.history, .call = .{ .network = .{ .allow_host = .{ .computer = w.pickComputer(), .host = try api.Host.init("192.168.1.10") } } } };
                    const bytes = try api.encodeToBuffer(api.Request, &host, &buf);
                    bad = .{ .message = .{ .h = header(.request, 1, 1, bytes), .body = bytes } };
                },
                4 => bad = .{ .raw = .{ .driver = .{ .effect = ids.make(ids.EffectId, 0), .op = ids.make(ids.OperationId, 1), .outcome = .ok } } },
                5 => {
                    var url = try api.Url.init("https://example.com");
                    url.len = api.Url.capacity + 1;
                    bad = .{ .raw = .{ .observation = .{ .link_requested = .{ .computer = w.pickComputer(), .url = url, .callback_port = null } } } };
                },
                6 => {
                    // A read is answered from the state, never taken as an input: sent as a
                    // request, it does not read as a call.
                    const read: api.Read = .{ .history = w.state.history, .call = .{ .computers = .list } };
                    const bytes = try api.encodeToBuffer(api.Read, &read, &buf);
                    bad = .{ .message = .{ .h = header(.request, 1, 1, bytes), .body = bytes } };
                },
                else => bad = .{ .raw = .{ .observation = .{ .link_requested = .{
                    .computer = w.pickComputer(),
                    .url = try api.Url.init("file:///etc/passwd"),
                    .callback_port = null,
                } } } },
            }
            const before = w.stateDigest();
            const before_pos = w.log_pos;
            const fed = switch (bad) {
                .message => |m| try w.deliver(.host, m.h, m.body),
                .raw => |*r| try w.feed(r),
            };
            switch (fed) {
                .refused => {
                    w.stats.refused_inputs += 1;
                    if (!std.mem.eql(u8, &before, &w.stateDigest()) or w.log_pos != before_pos) {
                        w.fail(.refused_input_never_reaches_the_core, "a refused input changed the state or the log");
                    }
                },
                .lost, .applied => w.fail(.refused_input_never_reaches_the_core, "validation let a malformed input through"),
            }
        }

        // -------------------------------------------------------------------------------------
        // Clients following the engine
        // -------------------------------------------------------------------------------------

        fn follow(w: *Self, ci: usize, woken: bool) !void {
            const cl = &w.clients[ci];
            if (!cl.connected and !woken) return;
            if (cl.sleepy and !woken) return;
            w.stats.follows += 1;
            const view = cl.follower.view();
            const behind = ids.raw(view.seq) + 1 < w.state.ring.oldest();
            const other_history = view.history != w.state.history;
            switch (core.events.read(planted, &w.state.ring, w.state.history, view.history, view.seq, w.batch)) {
                .resync => {
                    w.stats.resyncs += 1;
                    if (other_history) {
                        w.stats.history_resyncs += 1;
                    } else if (behind) {
                        w.stats.ring_wrap_resyncs += 1;
                    }
                    cl.follower.reset(w.state);
                },
                // Events reach the client one at a time, as the transport may cut them; after
                // each one the client shows only a state the engine had.
                .events => for (w.batch.constSlice()) |*record| {
                    cl.follower.receive(w.state.history, record) catch |err| {
                        w.fail(.app_shows_only_real_states, @errorName(err));
                        return;
                    };
                    if (cl.follower.staged.len > 0) w.stats.partial_inputs_checked += 1;
                    w.checkClient(cl);
                    if (w.violation != null) return;
                },
            }
        }

        fn checkClients(w: *Self) !void {
            for (w.clients) |*cl| {
                w.checkClient(cl);
                if (w.violation != null) return;
            }
        }

        /// Holds the engine's state, what a client would be sent of it, and what every client
        /// shows, to their invariants; and the state to the one the step before left.
        fn checkInvariants(w: *Self) void {
            w.stats.states_checked += 1;
            w.state.check() catch |err| return w.fail(.state_holds_its_invariants, @errorName(err));
            core.invariants.checkFollows(&w.marks, w.state) catch |err| return w.fail(.state_holds_its_invariants, @errorName(err));
            w.marks = core.invariants.marksOf(w.state);
            w.scratch_view.fill(w.state);
            w.scratch_view.check() catch |err| return w.fail(.state_holds_its_invariants, @errorName(err));
            for (w.clients) |*cl| {
                cl.follower.view().check() catch |err| return w.fail(.state_holds_its_invariants, @errorName(err));
            }
        }

        fn checkClient(w: *Self, cl: *const Client) void {
            const view = cl.follower.view();
            const key: Key = .{ .history = ids.raw(view.history), .seq = ids.raw(view.seq) };
            const real = w.digests.get(key) orelse {
                return w.fail(.app_shows_only_real_states, "a client holds a state at a number the engine never had");
            };
            if (!std.mem.eql(u8, &real, &core.projection.digest(view))) {
                return w.fail(.app_shows_only_real_states, "a client's state differs from the engine's at the same number");
            }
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
    var total: Stats = .{};
    var seed = first;
    while (seed < end) : (seed += 1) {
        const result = try run(.none, init.gpa, .{ .seed = seed, .steps = steps });
        if (result.violation) |v| {
            std.debug.print("seed {d}, step {d}: {s}: {s}\n", .{ v.seed, v.step, @tagName(v.property), v.detail });
            // A history is its seed and its length: the shortest one that fails ends at the
            // failing step. Run it again to show it fails the same way.
            const again = try run(.none, init.gpa, .{ .seed = seed, .steps = v.step + 1 });
            const same = if (again.violation) |w| w.step == v.step and w.property == v.property else false;
            std.debug.print("{s}: zig build sim -Dseed={d} -Dseeds=1 -Dsteps={d}\n", .{
                if (same) "reproduce with" else "did not fail again the same way (report it as flaky):",
                seed,
                v.step + 1,
            });
            std.process.exit(1);
        }
        add(&total, &result.stats);
    }
    std.debug.print("sim: seeds {d} to {d}, {d} steps each: every property held\n", .{ first, end - 1, steps });
    inline for (@typeInfo(Stats).@"struct".field_names) |name| std.debug.print("  {s}: {d}\n", .{ name, @field(total, name) });
}

fn usage() noreturn {
    std.debug.print("usage: sim <first seed> <seeds, at least 1> <steps, at least 1>, with first seed + seeds within u64\n", .{});
    std.process.exit(2);
}

fn add(total: *Stats, more: *const Stats) void {
    inline for (@typeInfo(Stats).@"struct".field_names) |name| @field(total, name) += @field(more, name);
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "fixed seeds: every property holds, and every case the checks look for happens" {
    var total: Stats = .{};
    for (1..7) |seed| {
        const result = try run(.none, testing.allocator, .{ .seed = seed, .steps = 6000 });
        if (result.violation) |v| {
            std.debug.print("seed {d}, step {d}: {s}: {s}\n", .{ v.seed, v.step, @tagName(v.property), v.detail });
            return error.TestUnexpectedResult;
        }
        add(&total, &result.stats);
    }
    // A check that never meets its case checks nothing.
    try testing.expect(total.repeats_checked > 0);
    try testing.expect(total.content_differs_checked > 0);
    try testing.expect(total.number_too_low_checked > 0);
    try testing.expect(total.driver_repeats_checked > 0);
    try testing.expect(total.ring_wrap_resyncs > 0);
    try testing.expect(total.history_resyncs > 0);
    try testing.expect(total.crashes > 0);
    try testing.expect(total.torn_tails > 0);
    try testing.expect(total.evictions_seen > 0);
    try testing.expect(total.refused_inputs > 0);
    try testing.expect(total.stale_history_checked > 0);
    try testing.expect(total.evicted_session_checked > 0);
    try testing.expect(total.secret_value_checked > 0);
    try testing.expect(total.partial_inputs_checked > 0);
    try testing.expect(total.stale_slots_replayed_over > 0);
    try testing.expectEqual(total.steps, total.states_checked);
}

test "options without a caller or a step are refused" {
    try testing.expectError(error.InvalidOptions, run(.none, testing.allocator, .{ .seed = 1, .steps = 0 }));
}

/// Runs seeds until one shows a violation, which must be of `property`.
fn catches(comptime planted: Planted, property: Property) !void {
    for (1..41) |seed| {
        const result = try run(planted, testing.allocator, .{ .seed = seed, .steps = 8000 });
        if (result.violation) |v| {
            if (v.property == property) return;
            std.debug.print("planted {s}: caught as {s}: {s}\n", .{ @tagName(planted), @tagName(v.property), v.detail });
            return error.TestUnexpectedResult;
        }
    }
    std.debug.print("planted {s}: not caught\n", .{@tagName(planted)});
    return error.TestUnexpectedResult;
}

test "planted: a repeat that runs again is caught" {
    try catches(.repeat_runs_again, .repeated_call_does_nothing_twice);
}

test "planted: a repeat with other content that is not refused is caught" {
    try catches(.content_differs_ignored, .repeated_call_does_nothing_twice);
}

test "planted: a ring that skips its number check is caught" {
    try catches(.ring_skips_seq_check, .app_shows_only_real_states);
}

test "planted: a read that ignores the history is caught" {
    try catches(.history_not_checked, .app_shows_only_real_states);
}

test "planted: a replay that leaves out a slot is caught" {
    try catches(.replay_drops_last_slot, .restart_rebuilds_the_same_state);
}

/// A small loop for scripted tests: the core, the transport, and the driver's catalog.
const Script = struct {
    state: *State,
    scratch: *api.Request,
    out: core.Outputs = .{},
    catalog: Catalog = .{},
    prng: std.Random.DefaultPrng = .init(9),
    session: ids.SessionId = undefined,
    number: u64 = 1,
    body: [body_max]u8 = undefined,
    sealed: [body_max]u8 = undefined,

    fn init() !Script {
        const state = try testing.allocator.create(State);
        state.init(ids.make(ids.HistoryId, 1));
        var s: Script = .{ .state = state, .scratch = try testing.allocator.create(api.Request) };
        const reg: input.Raw = .{ .frame = .{ .origin = .host, .header = World(.none).header(.register, 0, 0, ""), .sealed = "" } };
        try s.run(&reg);
        s.session = s.out.answer.?.registered;
        return s;
    }

    fn deinit(s: *Script) void {
        s.catalog.deinit(testing.allocator);
        testing.allocator.destroy(s.state);
        testing.allocator.destroy(s.scratch);
    }

    fn run(s: *Script, raw: *const input.Raw) !void {
        const in = try input.validate(raw);
        try core.apply(s.state, &in, &s.out);
    }

    fn call(s: *Script, c: api.MutationCall) !api.Reply {
        const request: api.Request = .{ .history = s.state.history, .call = c };
        const bytes = try api.encodeToBuffer(api.Request, &request, &s.body);
        const head = World(.none).header(.request, ids.raw(s.session), s.number, bytes);
        s.number += 1;
        const sealed = try api.seal(&secret_key, head, bytes, &s.sealed, s.scratch);
        try s.run(&.{ .frame = .{ .origin = .host, .header = head, .sealed = sealed.body } });
        return s.out.answer.?.reply;
    }

    /// The driver answers the effect the last input put out, from its catalog.
    fn drive(s: *Script) !core.effects.DriverOutcome {
        const row = s.out.effects.constSlice()[0];
        const outcome = try s.catalog.answer(testing.allocator, &row.effect, s.prng.random());
        try s.run(&.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = outcome } });
        return outcome;
    }
};

test "a checkpoint that failed is never restored, however many failed after it" {
    var s = try Script.init();
    defer s.deinit();
    const computer = (try s.call(.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init("main"), .network_mode = .closed } } })).accepted.computer.computer;
    // The setup is answered without the catalog's chance.
    try s.run(&.{ .driver = .{ .effect = s.out.effects.items[0].id, .op = s.out.effects.items[0].op, .outcome = .ok } });

    // Creations fail until two more have failed than the core remembers.
    const forgotten = core.limits.failed_checkpoints + 2;
    var failed_first: ?ids.CheckpointId = null;
    var failures: usize = 0;
    var tries: usize = 0;
    while (failures < forgotten and tries < 10_000) : (tries += 1) {
        const cp = (try s.call(.{ .checkpoints = .{ .create = .{ .computer = computer, .label = null } } })).accepted.checkpoint.checkpoint;
        switch (try s.drive()) {
            .ok => {},
            .failed => {
                failures += 1;
                if (failed_first == null) failed_first = cp;
            },
        }
    }
    try testing.expectEqual(@as(usize, forgotten), failures);
    // The core no longer remembers the first failure, so it accepts the restore; the driver's
    // catalog, which stands for the one on disk, refuses it.
    const restore = try s.call(.{ .checkpoints = .{ .restore = .{ .computer = computer, .checkpoint = failed_first.? } } });
    switch (restore) {
        .accepted => try testing.expectEqualDeep(core.effects.DriverOutcome{ .failed = .unknown_checkpoint }, try s.drive()),
        .refused => return error.TestUnexpectedResult,
    }
    const finished = s.state.ring.get(s.state.ring.last).?.event;
    try testing.expectEqualDeep(api.OperationOutcome{ .failed = .unknown_checkpoint }, finished.operation_finished.outcome);
}

test "planted: a state that breaks an invariant is caught at the step that leaves it" {
    var w = try World(.none).init(testing.allocator, .{ .seed = 7, .steps = 300 });
    defer w.deinit();
    while (w.stats.steps < 300) : (w.stats.steps += 1) {
        try w.step();
        w.checkInvariants();
        try testing.expect(w.violation == null);
    }
    // What a port opened during a setup that then failed used to leave: an operation under way
    // on a port the state no longer holds.
    core.invariants.fixture(w.state);
    w.marks = core.invariants.marksOf(w.state);
    w.checkInvariants();
    try testing.expect(w.violation == null);
    core.invariants.plant(w.state, .operation_on_no_port);
    w.checkInvariants();
    try testing.expectEqual(Property.state_holds_its_invariants, w.violation.?.property);
    try testing.expectEqualStrings("RowMissing", w.violation.?.detail);
}

test "one client is enough" {
    const result = try run(.none, testing.allocator, .{ .seed = 3, .steps = 2000, .clients = 1 });
    try testing.expect(result.violation == null);
    try testing.expectError(error.InvalidOptions, run(.none, testing.allocator, .{ .seed = 1, .steps = 10, .clients = 0 }));
}
