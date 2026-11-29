//! The loop's simulator (`core-and-its-loop-simulated`): what the engine keeps on disk, driven
//! on a simulated machine (`io.sim_sys`) with no real disk and no real clock, the same by seed.
//! It runs the real data directory, store, record, recorder, secret vault, core and codec, and
//! the server's own input path (`loop/inputs.zig`), and stops the machine at every call it makes:
//! crashes that keep nothing, part, zeros or any part in any order of what was not flushed, and
//! calls that fail, in whole or in part. After every stop it starts again and checks:
//!
//! - the data directory, the store and the record open, and the state holds its invariants;
//! - every input acknowledged is there, at most the one in flight more, and the state is the one
//!   those inputs make, byte for byte;
//! - the engine's record holds every event of the state's ring, and the record of the engine and
//!   of every computer verifies whole, against the head its writer last wrote;
//! - no descriptor the stopped process opened stays open.
//!
//! The same history is run with two values of each secret: no byte of either, in any form a
//! vault looks for, is anywhere on the machine, in a file or in a file removed, and the record is
//! the same byte for byte (`secret-values`): the value changes nothing but its seal's digest.
//!
//! Each check has a fault planted for it (`Planted`), and a test shows it is caught
//! (`check-must-catch-a-fault`).
//!
//! ```
//! loop-sim [first seed] [seeds] [random steps] [sweep stride]
//! ```

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const loop = @import("loop");

const api = engine.api;
const core = engine.core;
const input = core.input;
const sys = io.sys;
const sim_sys = io.sim_sys;
const SimSys = sim_sys.SimSys;
const datadir = loop.datadir;
const Store = loop.store_mod.Store;
const Recording = loop.recording.Recording;
const Vault = loop.secret_vault.Vault;
const inputs = loop.inputs;
const Allocator = std.mem.Allocator;

pub const Property = enum {
    opens_after_every_stop,
    /// An input fails only where a fault struck one of the machine's calls.
    inputs_fail_only_by_fault,
    state_holds_its_invariants,
    acknowledged_inputs_survive,
    record_catches_up,
    record_verifies,
    descriptors_closed,
    secret_never_written,
    record_independent_of_secret,
};

pub const Violation = struct {
    property: Property,
    /// Where it was found: the action of the history, or the end.
    step: u64,
    detail: [160]u8 = @splat(0),
    detail_len: usize = 0,

    pub fn text(self: *const Violation) []const u8 {
        return self.detail[0..self.detail_len];
    }
};

/// A fault planted on purpose in the harness, to show a check catches it. None is in the
/// engine.
pub const Planted = enum {
    none,
    /// The vault is never told a secret's value, so nothing takes it out of what is written.
    vault_not_told,
    /// The machine's flush returns without making anything durable, as a store that skipped it.
    flush_skipped,
};

pub const Stats = struct {
    runs: u64 = 0,
    actions: u64 = 0,
    inputs_acked: u64 = 0,
    starts: u64 = 0,
    stops_by_fault: u64 = 0,
    crashes: u64 = 0,
    warm_restarts: u64 = 0,
    calls_refused: u64 = 0,
    saves: u64 = 0,
    segments_rotated: u64 = 0,
    scopes_verified: u64 = 0,
    secrets_redacted: u64 = 0,
    wall_jumps: u64 = 0,
    files_compared: u64 = 0,
    bytes_scanned: u64 = 0,
};

const data_path = "/data";

/// The values a history's secrets hold: two, the second starting inside the first.
pub const Values = struct {
    first: []const u8,
    second: []const u8,
};

pub const values_a: Values = .{ .first = "TOPSECRET_ALPHA_9999", .second = "ALPHA_9999_TAILPIECE" };
pub const values_b: Values = .{ .first = "TOPSECRET_OMEGA_7777", .second = "OMEGA_7777_TAILPIECE" };

pub const Options = struct {
    seed: u64,
    values: Values = values_a,
    planted: Planted = .none,
    /// Inputs between two saves: small, so saves go to `state.a` and `state.b` in turn.
    save_every: u32 = 3,
    /// Segments small enough that every history rotates them.
    segment_size_max: u64 = 1024,
};

// ---------------------------------------------------------------------------------------------
// The process: what the engine holds open between a start and a stop
// ---------------------------------------------------------------------------------------------

const Process = struct {
    gpa: Allocator,
    dir: datadir.DataDir,
    seal_key: [32]u8,
    store: Store,
    vault: Vault,
    recording: Recording,
    outputs: *core.Outputs,
    scratch: *api.Request,
    body: *[api.body_size_max]u8,
    sealed: *[api.body_size_max]u8,
    awake_base: u64,
    awake_at_start: u64,

    /// Starts as `loop.Engine.start` does, without its sockets.
    fn start(gpa: Allocator, ops: *const sys.Sys, opts: *const Options) !*Process {
        const p = try gpa.create(Process);
        errdefer gpa.destroy(p);
        p.gpa = gpa;
        p.dir = try datadir.openWithSys(ops, data_path);
        errdefer p.dir.release();
        p.seal_key = try datadir.loadSealKey(&p.dir);
        p.store = try Store.open(gpa, &p.dir, opts.save_every);
        errdefer p.store.deinit();
        p.vault = try Vault.init(gpa);
        errdefer p.vault.deinit();
        p.recording = try Recording.openWithOptions(gpa, &p.dir, &p.vault, @backingInt(p.store.state.history), .{ .segment_size_max = opts.segment_size_max });
        errdefer p.recording.close();
        try p.recording.catchUp(p.store.state, p.store.last_wall_ns);
        p.awake_base = p.store.state.awake_ns;
        p.awake_at_start = try ops.awakeNs();
        p.outputs = try gpa.create(core.Outputs);
        errdefer gpa.destroy(p.outputs);
        p.scratch = try gpa.create(api.Request);
        errdefer gpa.destroy(p.scratch);
        p.body = try gpa.create([api.body_size_max]u8);
        errdefer gpa.destroy(p.body);
        p.sealed = try gpa.create([api.body_size_max]u8);
        return p;
    }

    /// Stops as `loop.Engine.deinit` does: a clean stop saves, and a failed save loses nothing,
    /// for the log replays it.
    fn stop(p: *Process, clean: bool) void {
        if (clean) p.store.saveNow() catch |err| switch (err) {
            error.WriteFailed => {},
        };
        const gpa = p.gpa;
        gpa.destroy(p.sealed);
        gpa.destroy(p.body);
        gpa.destroy(p.scratch);
        gpa.destroy(p.outputs);
        p.recording.close();
        p.vault.deinit();
        p.store.deinit();
        p.dir.release();
        gpa.destroy(p);
    }

    fn state(p: *const Process) *core.State {
        return p.store.state;
    }
};

// ---------------------------------------------------------------------------------------------
// The world: the machine, the process, the caller and the driver
// ---------------------------------------------------------------------------------------------

/// What a history does next.
const Action = union(enum) {
    register,
    call: CallFn,
    /// The driver answers every effect under way: done, or failed when the seed says.
    drive: struct { fail_percent: u8 = 0 },
    /// A program inside `main` asks to open a URL that holds the secrets' values in every form.
    link_requested,
    port_finished,
    /// The awake clock moves on, and the engine reads it.
    tick: u64,
    /// The wall clock is set, forward or back, as by the user or the network.
    wall: i64,
    save,
};

/// Builds a call from the state as it is; null when what it needs is not there.
const CallFn = *const fn (w: *World) ?api.MutationCall;

const Failed = error{Stopped};

pub const World = struct {
    gpa: Allocator,
    machine: *SimSys,
    opts: Options,
    /// The machine as the process is given it: the simulated one, or a lying one for a plant.
    ops: sys.Sys,
    lying: sys.Sys.VTable,
    proc: ?*Process = null,
    rng: std.Random.DefaultPrng,
    stats: Stats = .{},
    violation: ?Violation = null,
    step: u64 = 0,

    /// The history the caller and the model follow, and the state's digest after each input of
    /// it: `digests.items[n]` after input `n`.
    history: ?api.HistoryId = null,
    digests: std.ArrayList([32]u8) = .empty,
    /// The last input whose caller was answered.
    acked: u64 = 0,
    /// The inputs the process applied in memory, acknowledged or not.
    applied: u64 = 0,

    session: ?u64 = null,
    next_number: u64 = 1,
    /// The checkpoints the driver made, by number: its catalog on disk, kept across restarts.
    made: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn init(gpa: Allocator, machine: *SimSys, opts: Options) World {
        var w: World = .{
            .gpa = gpa,
            .machine = machine,
            .opts = opts,
            .ops = machine.ops(),
            .lying = undefined,
            .rng = .init(opts.seed ^ 0x5eed_10_0b),
        };
        w.lying = w.ops.vtable.*;
        return w;
    }

    pub fn deinit(w: *World) void {
        if (w.proc) |p| p.stop(false);
        w.proc = null;
        w.digests.deinit(w.gpa);
        w.made.deinit(w.gpa);
    }

    /// The machine the process is given.
    fn machineOps(w: *World) *const sys.Sys {
        switch (w.opts.planted) {
            .flush_skipped => {
                w.lying.flush = noFlush;
                w.ops = .{ .ctx = w.machine, .vtable = &w.lying };
            },
            .none, .vault_not_told => {},
        }
        return &w.ops;
    }

    fn noFlush(_: *anyopaque, _: sys.Fd) sys.WriteError!void {}

    fn fail(w: *World, property: Property, comptime fmt: []const u8, args: anytype) void {
        if (w.violation != null) return;
        var v: Violation = .{ .property = property, .step = w.step };
        const written = std.fmt.bufPrint(&v.detail, fmt, args) catch v.detail[0..];
        v.detail_len = written.len;
        w.violation = v;
    }

    // -----------------------------------------------------------------------------------------
    // Starting and stopping
    // -----------------------------------------------------------------------------------------

    /// Starts the process, after a stop or for the first time, and checks what it found. A
    /// start a fault stops is stopped as any other, and tried again; one that fails with no
    /// fault left is a violation.
    fn ensureStarted(w: *World) Failed!*Process {
        var tries: usize = 0;
        while (w.proc == null) : (tries += 1) {
            if (tries == 4) {
                w.fail(.opens_after_every_stop, "the data does not open after {d} tries", .{tries});
                return error.Stopped;
            }
            w.machine.struck = false;
            const p = Process.start(w.gpa, w.machineOps(), &w.opts) catch |err| {
                if (!w.machine.struck) {
                    w.fail(.opens_after_every_stop, "the start failed with {t}, and no fault struck", .{err});
                    return error.Stopped;
                }
                w.stats.stops_by_fault += 1;
                w.afterStop();
                continue;
            };
            w.proc = p;
            w.stats.starts += 1;
            w.checkStart(p);
        }
        return w.proc.?;
    }

    /// The process stopped by a fault: what it held is closed, the machine starts again if it
    /// crashed, and nothing the process opened stays open.
    fn afterStop(w: *World) void {
        if (w.proc) |p| p.stop(false);
        w.proc = null;
        if (w.machine.crashed) {
            w.stats.crashes += 1;
            w.machine.restart();
        } else {
            w.stats.warm_restarts += 1;
        }
        if (w.machine.openFds() != 0) w.fail(.descriptors_closed, "{d} descriptors open after the process stopped", .{w.machine.openFds()});
        w.applied = w.acked;
    }

    /// Stops the machine between two calls, as `how` says.
    fn crash(w: *World, how: sim_sys.Crash) void {
        w.machine.crashAs(how);
        w.afterStop();
    }

    /// The fault, held aside while the simulator checks what the process left, so that it strikes
    /// only the process's own calls: still its `at`-th one.
    const Held = struct { fault: ?sim_sys.Fault, calls: u64, op_calls: std.EnumArray(sim_sys.Op, u64) };

    fn holdFault(w: *World) Held {
        const held: Held = .{ .fault = w.machine.fault, .calls = w.machine.calls, .op_calls = w.machine.op_calls };
        w.machine.fault = null;
        return held;
    }

    fn releaseFault(w: *World, held: Held) void {
        var f = held.fault orelse return;
        f.at += if (f.op) |op| w.machine.op_calls.get(op) - held.op_calls.get(op) else w.machine.calls - held.calls;
        w.machine.fault = f;
    }

    /// What every start must find.
    fn checkStart(w: *World, p: *Process) void {
        const held = w.holdFault();
        defer w.releaseFault(held);
        const st = p.state();
        st.check() catch |err| w.fail(.state_holds_its_invariants, "the state the store opened breaks {t}", .{err});
        // The inputs acknowledged, and at most the one in flight.
        const n = st.last_input;
        if (w.history) |h| {
            if (st.history != h) {
                if (w.acked != 0) w.fail(.acknowledged_inputs_survive, "a new history after {d} inputs were acknowledged", .{w.acked});
                w.resetModel(st);
            } else if (n < w.acked or n > w.acked + 1) {
                w.fail(.acknowledged_inputs_survive, "{d} inputs found, {d} acknowledged", .{ n, w.acked });
            } else if (n < w.digests.items.len) {
                if (!std.mem.eql(u8, &w.digests.items[n], &api.digest(core.State, st))) {
                    w.fail(.acknowledged_inputs_survive, "the state after input {d} differs from the one its inputs make", .{n});
                }
                w.digests.shrinkRetainingCapacity(n + 1);
            } else {
                w.fail(.acknowledged_inputs_survive, "input {d} found, never applied", .{n});
            }
        } else w.resetModel(st);
        w.acked = n;
        w.applied = n;
        // The record holds every event of the ring, and reads whole.
        if (p.recording.engine_scope.last_engine_event != st.ring.last) {
            w.fail(.record_catches_up, "the record holds event {d}, the ring {d}", .{ p.recording.engine_scope.last_engine_event, st.ring.last });
        }
        w.verifyRecord(p);
    }

    fn resetModel(w: *World, st: *const core.State) void {
        w.history = st.history;
        w.digests.clearRetainingCapacity();
        // Inputs before this start are not known to the model: their digests are left empty,
        // and the state found is taken as the one they make.
        w.digests.appendNTimes(w.gpa, @splat(0), st.last_input) catch @panic("out of memory");
        w.digests.append(w.gpa, api.digest(core.State, st)) catch @panic("out of memory");
        w.session = null;
        w.next_number = 1;
    }

    fn verifyRecord(w: *World, p: *Process) void {
        const scopes = 1 + p.recording.computers.count();
        var i: usize = 0;
        while (i < scopes) : (i += 1) {
            const scope = if (i == 0) &p.recording.engine_scope else p.recording.computers.values()[i - 1];
            const report = scope.verify() catch |err| {
                w.fail(.record_verifies, "the record of {d} does not read: {t}", .{ scope.computer, err });
                return;
            };
            w.stats.scopes_verified += 1;
            w.stats.segments_rotated += report.segments -| 1;
            switch (report.outcome) {
                .intact => {},
                .damaged, .torn_tail, .version_unsupported => w.fail(.record_verifies, "the record of {d} is {t} at segment {?d}", .{ scope.computer, report.outcome, report.bad_segment }),
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Inputs
    // -----------------------------------------------------------------------------------------

    /// Applies one input as `loop.Engine.applyInput` and `publish` do, and acknowledges it.
    fn applyInput(w: *World, p: *Process, in: *const input.Input, secret_value: ?[]const u8) !void {
        const st = p.state();
        try core.apply(st, in, p.outputs);
        if (!p.outputs.changed) return;
        w.applied = st.last_input;
        w.digests.shrinkRetainingCapacity(@min(w.digests.items.len, st.last_input));
        while (w.digests.items.len < st.last_input) try w.digests.append(w.gpa, @splat(0));
        try w.digests.append(w.gpa, api.digest(core.State, st));
        const wall_ns = try p.store.append(&in.body);
        try inputs.followAndRecord(st, &p.vault, &p.recording, p.outputs.events, secret_value, wall_ns);
        switch (w.opts.planted) {
            // The vault forgets every value the input gave it.
            .vault_not_told => for (st.secrets.constSlice()) |*s| p.vault.remove(s.id),
            .none, .flush_skipped => {},
        }
        w.acked = st.last_input;
        w.stats.inputs_acked += 1;
        try inputs.noteEffects(&p.recording, p.outputs);
        const saves = p.store.save;
        try p.store.saveIfDue();
        w.stats.saves += p.store.save - saves;
    }

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    fn register(w: *World, p: *Process) !void {
        const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } };
        const in = try input.validate(&raw);
        try w.applyInput(p, &in, null);
        switch (p.outputs.answer.?) {
            .registered => |id| {
                w.session = @backingInt(id);
                w.next_number = 1;
            },
            .reply => return error.NotRegistered,
        }
    }

    /// Sends a call as the server takes it from the socket: sealed, guarded, validated.
    fn call(w: *World, p: *Process, c: api.MutationCall) !void {
        if (w.session == null) try w.register(p);
        const session = w.session.?;
        const request: api.Request = .{ .history = p.state().history, .call = c };
        const body = try api.encodeToBuffer(api.Request, &request, p.body);
        const head = header(.request, session, w.next_number, body);
        defer std.crypto.secureZero(u8, p.body);
        defer std.crypto.secureZero(u8, p.sealed);
        const sealed = switch (inputs.seal(&p.seal_key, .host, head, body, p.sealed, p.scratch)) {
            .refused => {
                w.stats.calls_refused += 1;
                return;
            },
            .ok => |s| s,
        };
        const raw: input.Raw = .{ .frame = sealed.frame };
        const in = input.validate(&raw) catch {
            w.stats.calls_refused += 1;
            return;
        };
        if (inputs.labelRefused(p.state(), &p.vault, &in, sealed.frame.sealed)) {
            w.stats.calls_refused += 1;
            return;
        }
        try w.applyInput(p, &in, sealed.secret_value);
        switch (p.outputs.answer.?) {
            .reply => |reply| {
                try inputs.keepRepeatedValue(p.state(), &p.vault, reply, sealed.secret_value);
                switch (reply) {
                    .accepted => {},
                    .refused => w.stats.calls_refused += 1,
                }
                // The core took the number: the next call has the next one.
                w.next_number += 1;
            },
            .registered => return error.NotAReply,
        }
    }

    /// A driver's word, as `loop.Engine.fromDriver` takes it.
    fn fromDriver(w: *World, p: *Process, raw_in: input.Raw) !void {
        var raw = raw_in;
        const before = raw;
        switch (inputs.redactObservation(w.gpa, &p.vault, &raw)) {
            .keep => {},
            .drop => return,
        }
        if (!std.meta.eql(before, raw)) w.stats.secrets_redacted += 1;
        const in = input.validate(&raw) catch return;
        try w.applyInput(p, &in, null);
    }

    fn drive(w: *World, p: *Process, fail_percent: u8) !void {
        // Every effect under way, as the engine hands them out after a start.
        var rows: std.ArrayList(core.EffectRow) = .empty;
        defer rows.deinit(w.gpa);
        for (p.state().operations.constSlice()) |*op| try rows.append(w.gpa, op.effectRow());
        const r = w.rng.random();
        for (rows.items) |*row| {
            const outcome: core.effects.DriverOutcome = switch (row.effect) {
                // A secret whose value the engine does not hold cannot be handed out.
                .attach_secret => |e| if (!p.vault.has(e.secret)) .{ .failed = .failed } else w.chosen(r, fail_percent),
                .create_checkpoint => |e| blk: {
                    const o = w.chosen(r, fail_percent);
                    switch (o) {
                        .ok => try w.made.put(w.gpa, @backingInt(e.checkpoint), {}),
                        .failed => {},
                    }
                    break :blk o;
                },
                .restore_checkpoint => |e| if (w.made.contains(@backingInt(e.checkpoint))) w.chosen(r, fail_percent) else .{ .failed = .unknown_checkpoint },
                .fork_computer => |e| if (w.made.contains(@backingInt(e.checkpoint))) w.chosen(r, fail_percent) else .{ .failed = .unknown_checkpoint },
                .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => w.chosen(r, fail_percent),
                .update_network_mode, .allow_host, .revoke_host, .detach_secret, .delete_secret => w.chosen(r, fail_percent),
                .open_link, .open_link_and_callback, .open_port, .close_port => w.chosen(r, fail_percent),
            };
            try w.fromDriver(p, .{ .driver = .{ .effect = row.id, .op = row.op, .outcome = outcome } });
        }
    }

    fn chosen(_: *World, r: std.Random, fail_percent: u8) core.effects.DriverOutcome {
        if (fail_percent == 0 or r.uintLessThan(u8, 100) >= fail_percent) return .ok;
        return .{ .failed = .failed };
    }

    fn tick(w: *World, p: *Process, ns: u64) !void {
        w.machine.advance(ns);
        const now = try w.ops.awakeNs();
        const raw: input.Raw = .{ .clock = .{ .awake_ns = p.awake_base +| (now -| p.awake_at_start) } };
        const in = input.validate(&raw) catch return;
        try w.applyInput(p, &in, null);
    }

    fn act(w: *World, p: *Process, action: Action) !void {
        switch (action) {
            .register => try w.register(p),
            .call => |f| if (f(w)) |c| try w.call(p, c),
            .drive => |d| try w.drive(p, d.fail_percent),
            .link_requested => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                var url_buf: [1024]u8 = undefined;
                const url = linkUrl(&url_buf, w.opts.values) catch return;
                try w.fromDriver(p, .{ .observation = .{ .link_requested = .{ .computer = main_id, .url = try api.Url.init(url), .callback_port = null } } });
            },
            .port_finished => for (p.state().ports.constSlice()) |*port| {
                try w.fromDriver(p, .{ .observation = .{ .port_finished = .{ .port = port.id } } });
                break;
            },
            .tick => |ns| try w.tick(p, ns),
            .wall => |ns| {
                w.machine.setWall(ns);
                w.stats.wall_jumps += 1;
            },
            .save => {
                try p.store.saveNow();
                w.stats.saves += 1;
            },
        }
    }

    /// Does `action`, starting the process first when it is stopped. A fault that stops it
    /// stops the process as the engine would stop, and the action is done again after the start:
    /// a caller sends its call again with the same number.
    pub fn run(w: *World, action: Action) Failed!void {
        w.step += 1;
        w.stats.actions += 1;
        var tries: usize = 0;
        while (tries < 4) : (tries += 1) {
            const p = try w.ensureStarted();
            if (w.violation != null) return error.Stopped;
            w.machine.struck = false;
            w.act(p, action) catch |err| {
                if (!w.machine.struck) {
                    w.fail(.inputs_fail_only_by_fault, "{t} with no fault struck", .{err});
                    return error.Stopped;
                }
                w.stats.stops_by_fault += 1;
                w.afterStop();
                continue;
            };
            return;
        }
        w.fail(.opens_after_every_stop, "an action failed {d} times", .{tries});
        return error.Stopped;
    }

    /// Stops the process cleanly, or as the machine stopping `how` says, starts it again and
    /// checks what it finds, then stops it cleanly.
    pub fn finish(w: *World, how: ?sim_sys.Crash) void {
        if (w.violation != null) return;
        if (how) |c| {
            if (w.proc == null) _ = w.ensureStarted() catch return;
            w.crash(c);
        } else w.stopClean();
        _ = w.ensureStarted() catch return;
        w.stopClean();
        if (w.machine.openFds() != 0) w.fail(.descriptors_closed, "{d} descriptors open at the end", .{w.machine.openFds()});
    }

    /// Stops the process cleanly. A fault that strikes its save is one more stop: the machine
    /// starts again if it crashed.
    fn stopClean(w: *World) void {
        const p = w.proc orelse return;
        p.stop(true);
        w.proc = null;
        if (w.machine.crashed) {
            w.stats.crashes += 1;
            w.machine.restart();
        }
    }
};

fn computerNamed(st: *const core.State, name: []const u8) ?api.ComputerId {
    for (st.computers.constSlice()) |*c| {
        if (std.mem.eql(u8, c.name.slice(), name)) return c.id;
    }
    return null;
}

fn secretNamed(st: *const core.State, name: []const u8) ?api.SecretId {
    for (st.secrets.constSlice()) |*s| {
        if (std.mem.eql(u8, s.name.slice(), name)) return s.id;
    }
    return null;
}

/// A URL that holds both values: as they are, in base64, JSON-escaped, and overlapping.
fn linkUrl(buf: []u8, values: Values) error{NoSpaceLeft}![]const u8 {
    var b64: [64]u8 = undefined;
    const encoded = std.base64.url_safe_no_pad.Encoder.encode(&b64, values.first);
    return std.fmt.bufPrint(buf, "https://login.example.com/cb?code={s}&t={s}&both={s}{s}", .{ values.first, encoded, values.first[0..10], values.second });
}

// ---------------------------------------------------------------------------------------------
// The scripted history: every feature that writes to disk, in one history
// ---------------------------------------------------------------------------------------------

fn text(comptime T: type, s: []const u8) T {
    return T.init(s) catch @panic("a scripted text is too long");
}

const script = struct {
    fn setupMain(_: *World) ?api.MutationCall {
        return .{ .computers = .{ .setup = .{ .name = text(api.ComputerName, "main"), .network_mode = .limited } } };
    }
    fn addFirst(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "api.github.com")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, "github"), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.first) } } };
    }
    fn addSecond(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "registry.npmjs.org")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, "npm"), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.second) } } };
    }
    fn attachFirst(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        return .{ .secrets = .{ .attach = .{ .secret = secretNamed(st, "github") orelse return null, .computer = computerNamed(st, "main") orelse return null, .env_var = text(api.EnvVar, "GITHUB_TOKEN") } } };
    }
    fn allowHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .allow_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    fn checkpoint(w: *World, label: ?[]const u8) ?api.MutationCall {
        return .{ .checkpoints = .{ .create = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .label = if (label) |l| text(api.Label, l) else null } } };
    }
    fn checkpointFirst(w: *World) ?api.MutationCall {
        return checkpoint(w, "first");
    }
    fn checkpointSecond(w: *World) ?api.MutationCall {
        return checkpoint(w, "second");
    }
    fn checkpointPlain(w: *World) ?api.MutationCall {
        return checkpoint(w, null);
    }
    /// A label that holds a secret's value: refused before the core sees it.
    fn checkpointSecretLabel(w: *World) ?api.MutationCall {
        var buf: [63]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "before {s}", .{w.opts.values.first}) catch return null;
        return checkpoint(w, label);
    }
    /// The oldest checkpoint the driver made of main.
    fn madeCheckpoint(w: *World, nth: usize) ?api.CheckpointId {
        var found: usize = 0;
        var n: u64 = 1;
        while (n < w.proc.?.state().next.checkpoint) : (n += 1) {
            if (!w.made.contains(n)) continue;
            if (found == nth) return @fromBackingInt(n);
            found += 1;
        }
        return null;
    }
    fn restoreFirst(w: *World) ?api.MutationCall {
        return .{ .checkpoints = .{ .restore = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .checkpoint = madeCheckpoint(w, 0) orelse return null } } };
    }
    fn forkSecond(w: *World) ?api.MutationCall {
        return .{ .checkpoints = .{ .fork = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .checkpoint = madeCheckpoint(w, 1) orelse return null, .name = text(api.ComputerName, "fork") } } };
    }
    fn openPort(w: *World) ?api.MutationCall {
        return .{ .ports = .{ .open = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .guest_port = 8080, .kind = .forward } } };
    }
    fn closePort(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.ports.constSlice()) |*port| return .{ .ports = .{ .close = .{ .port = port.id } } };
        return null;
    }
    fn approveLink(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.links.constSlice()) |*link| return .{ .links = .{ .approve = .{ .link = link.id } } };
        return null;
    }
    /// A computer named with a secret's value: validation refuses the name.
    fn setupSecretName(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .setup = .{ .name = api.ComputerName.init(w.opts.values.first) catch return null, .network_mode = .closed } } };
    }
    /// A host that holds a secret's value: validation refuses the host.
    fn allowSecretHost(w: *World) ?api.MutationCall {
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{w.opts.values.second}) catch return null;
        return .{ .network = .{ .allow_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = api.Host.init(host) catch return null } } };
    }
    /// A secret whose hosts hold its own value: refused before the core sees it.
    fn addSecretInHost(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{w.opts.values.first}) catch return null;
        hosts.append(api.Host.init(host) catch return null) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, "leaky"), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.first) } } };
    }
    fn detachFirst(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        return .{ .secrets = .{ .detach = .{ .secret = secretNamed(st, "github") orelse return null, .computer = computerNamed(st, "main") orelse return null } } };
    }
    fn deleteSecond(w: *World) ?api.MutationCall {
        return .{ .secrets = .{ .delete = .{ .secret = secretNamed(w.proc.?.state(), "npm") orelse return null } } };
    }
    fn dropFork(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .drop = .{ .computer = computerNamed(w.proc.?.state(), "fork") orelse return null } } };
    }
};

/// The scripted history.
const scenario = [_]Action{
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    .{ .call = script.addFirst },
    .{ .call = script.addSecond },
    .{ .call = script.addSecretInHost },
    .{ .call = script.attachFirst },
    .{ .drive = .{} },
    .{ .call = script.allowHost },
    .{ .drive = .{} },
    .{ .call = script.checkpointFirst },
    .{ .drive = .{} },
    .{ .tick = 2 * std.time.ns_per_s },
    .{ .call = script.checkpointSecond },
    .{ .drive = .{} },
    .{ .call = script.checkpointSecretLabel },
    .{ .call = script.restoreFirst },
    .{ .drive = .{} },
    .save,
    .{ .call = script.checkpointPlain },
    .{ .drive = .{} },
    .{ .call = script.forkSecond },
    .{ .drive = .{} },
    .{ .call = script.openPort },
    .{ .drive = .{} },
    .port_finished,
    .{ .call = script.closePort },
    .{ .drive = .{} },
    .link_requested,
    .{ .call = script.approveLink },
    .{ .drive = .{} },
    .{ .call = script.setupSecretName },
    .{ .call = script.allowSecretHost },
    .{ .wall = 1_700_000_000_000_000_000 },
    .{ .tick = 61 * std.time.ns_per_s },
    .{ .call = script.detachFirst },
    .{ .drive = .{} },
    .{ .call = script.deleteSecond },
    .{ .drive = .{} },
    .{ .call = script.dropFork },
    .{ .drive = .{} },
    .save,
};

/// Runs the scripted history on a fresh machine, with a fault, then stops the machine as `end`
/// says and checks what the next start finds.
pub fn runScenario(gpa: Allocator, opts: Options, fault: ?sim_sys.Fault, end: ?sim_sys.Crash, stats: *Stats) !?Violation {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = .init(gpa, &machine, opts);
    defer w.deinit();
    machine.fault = fault;
    for (scenario) |action| w.run(action) catch break;
    w.finish(end);
    if (w.violation == null) machine.expectNoLeaks() catch |err| w.fail(.descriptors_closed, "{t} at the end", .{err});
    add(stats, &w.stats);
    stats.runs += 1;
    return w.violation;
}

/// The calls the scripted history makes with no fault, by kind and in all.
pub fn cleanCalls(gpa: Allocator, opts: Options) !struct { calls: u64, op_calls: std.EnumArray(sim_sys.Op, u64) } {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = .init(gpa, &machine, opts);
    defer w.deinit();
    for (scenario) |action| try w.run(action);
    if (w.violation) |v| {
        std.debug.print("the history with no fault breaks {t}: {s}\n", .{ v.property, v.text() });
        return error.TestUnexpectedResult;
    }
    return .{ .calls = machine.calls, .op_calls = machine.op_calls };
}

pub const SweepEffects = [_]sim_sys.Effect{ .fail, .fail_partial, .fail_dropping, .crash, .crash_after, .torn, .crash_partial, .crash_zero_fill, .crash_out_of_order };
/// The faults after which the history may end in a crash. After a flush that failed and dropped
/// what it would have made durable, a start on the same machine trusts what the cache still
/// holds, and makes nothing it finds durable again: a crash after it can lose that. Such a
/// history ends in a clean stop, as the store's and the recorder's own sweeps end.
fn crashMayFollow(effect: sim_sys.Effect) bool {
    return switch (effect) {
        .fail_dropping => false,
        .fail, .fail_partial, .crash, .crash_after, .torn, .crash_partial, .crash_zero_fill, .crash_out_of_order => true,
    };
}

/// Runs the scripted history once for every `stride`-th call it makes and every effect, the fault
/// on that call; after the history, the machine stops again as each kind of crash.
pub fn sweep(gpa: Allocator, opts: Options, stride: u64, stats: *Stats) !?Violation {
    const total = (try cleanCalls(gpa, opts)).calls;
    const ends = [_]?sim_sys.Crash{ null, .lose_all, .keep_first, .zero_fill, .out_of_order };
    var k: u64 = 1;
    var turn: usize = 0;
    while (k <= total) : (k += stride) {
        for (SweepEffects) |effect| {
            var o = opts;
            o.seed = opts.seed *% 7919 +% k;
            const end = if (crashMayFollow(effect)) ends[turn % ends.len] else null;
            turn += 1;
            if (try runScenario(gpa, o, .{ .at = k, .effect = effect }, end, stats)) |v| {
                std.debug.print("call {d} of {d}, {t}, then {?t}: {t} at step {d}: {s}\n", .{ k, total, effect, end, v.property, v.step, v.text() });
                return v;
            }
        }
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// Random histories
// ---------------------------------------------------------------------------------------------

const random_calls = [_]CallFn{
    script.setupMain,    script.addFirst,        script.addSecond,       script.attachFirst,
    script.allowHost,    script.checkpointFirst, script.checkpointPlain, script.checkpointSecretLabel,
    script.restoreFirst, script.forkSecond,      script.openPort,        script.closePort,
    script.approveLink,  script.setupSecretName, script.allowSecretHost, script.detachFirst,
    script.deleteSecond, script.dropFork,        random.startAny,        random.stopAny,
    random.revokeHost,   random.setMode,         random.denyLink,        script.addSecretInHost,
};

const random = struct {
    fn anyComputer(w: *World) ?api.ComputerId {
        const st = w.proc.?.state();
        if (st.computers.len == 0) return null;
        return st.computers.items[w.rng.random().uintLessThan(usize, st.computers.len)].id;
    }
    fn startAny(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .start = .{ .computer = anyComputer(w) orelse return null } } };
    }
    fn stopAny(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .stop = .{ .computer = anyComputer(w) orelse return null } } };
    }
    fn revokeHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .revoke_host = .{ .computer = anyComputer(w) orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    fn setMode(w: *World) ?api.MutationCall {
        const modes = [_]api.NetworkMode{ .closed, .limited, .open };
        return .{ .network = .{ .set_mode = .{ .computer = anyComputer(w) orelse return null, .mode = modes[w.rng.random().uintLessThan(usize, modes.len)] } } };
    }
    fn denyLink(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.links.constSlice()) |*link| return .{ .links = .{ .deny = .{ .link = link.id } } };
        return null;
    }
};

/// A random history of `steps` actions: calls, driver results that fail, the clocks moving and
/// the wall clock jumping, saves, crashes of every kind, and faults on calls a few ahead.
pub fn runRandom(gpa: Allocator, opts: Options, steps: u64, stats: *Stats) !?Violation {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = .init(gpa, &machine, opts);
    defer w.deinit();
    var prng: std.Random.DefaultPrng = .init(opts.seed);
    const r = prng.random();
    var i: u64 = 0;
    while (i < steps and w.violation == null) : (i += 1) {
        const roll = r.uintLessThan(u16, 1000);
        const action: Action = if (roll < 550)
            .{ .call = random_calls[r.uintLessThan(usize, random_calls.len)] }
        else if (roll < 780)
            .{ .drive = .{ .fail_percent = 20 } }
        else if (roll < 820)
            .link_requested
        else if (roll < 840)
            .port_finished
        else if (roll < 900)
            .{ .tick = r.uintLessThan(u64, 120 * std.time.ns_per_s) }
        else if (roll < 920)
            // The wall clock set anywhere from 1970 to 2100.
            .{ .wall = @intCast(r.uintLessThan(u64, 4_102_444_800) * std.time.ns_per_s) }
        else if (roll < 940)
            .save
        else blk: {
            if (roll < 970) {
                // A fault on one of the next calls.
                const effects = [_]sim_sys.Effect{ .fail, .fail_partial, .crash, .crash_after, .torn, .crash_partial, .crash_zero_fill, .crash_out_of_order };
                comptime for (effects) |e| std.debug.assert(crashMayFollow(e));
                machine.fault = .{ .at = machine.calls + 1 + r.uintLessThan(u64, 40), .effect = effects[r.uintLessThan(usize, effects.len)] };
            } else if (w.proc != null) {
                const crashes = [_]sim_sys.Crash{ .lose_all, .keep_first, .zero_fill, .out_of_order };
                w.crash(crashes[r.uintLessThan(usize, crashes.len)]);
            }
            break :blk .{ .tick = std.time.ns_per_ms };
        };
        w.run(action) catch break;
    }
    machine.fault = null;
    w.finish(if (w.violation == null) .out_of_order else null);
    if (w.violation == null) machine.expectNoLeaks() catch |err| w.fail(.descriptors_closed, "{t} at the end", .{err});
    add(stats, &w.stats);
    stats.runs += 1;
    return w.violation;
}

// ---------------------------------------------------------------------------------------------
// Secrets: never written, and the record the same whatever their value
// ---------------------------------------------------------------------------------------------

/// Every form of `value` the vault looks for: as it is, as JSON writes it in a string, and in
/// base64, standard and URL-safe, with padding and without.
fn forms(gpa: Allocator, value: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |f| gpa.free(f);
        out.deinit(gpa);
    }
    try out.append(gpa, try gpa.dupe(u8, value));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.encodeJsonStringChars(value, .{}, &aw.writer);
    try out.append(gpa, try gpa.dupe(u8, aw.written()));
    inline for (.{ std.base64.standard, std.base64.standard_no_pad, std.base64.url_safe, std.base64.url_safe_no_pad }) |codec| {
        const buf = try gpa.alloc(u8, codec.Encoder.calcSize(value.len));
        _ = codec.Encoder.encode(buf, value);
        try out.append(gpa, buf);
    }
    return out.toOwnedSlice(gpa);
}

const Scan = struct {
    needles: []const []const u8,
    found: ?[]const u8 = null,
    bytes: u64 = 0,

    fn visit(s: *Scan, bytes: []const u8) void {
        s.bytes += bytes.len;
        for (s.needles) |needle| {
            if (std.mem.indexOf(u8, bytes, needle) != null) s.found = needle;
        }
    }
};

/// Fails unless no form of any of `values` is in any byte the machine keeps.
fn checkNoSecret(gpa: Allocator, machine: *const SimSys, values: []const Values, stats: *Stats) !?Violation {
    var needles: std.ArrayList([]u8) = .empty;
    defer {
        for (needles.items) |n| gpa.free(n);
        needles.deinit(gpa);
    }
    for (values) |v| for ([_][]const u8{ v.first, v.second }) |value| {
        const fs = try forms(gpa, value);
        defer gpa.free(fs);
        try needles.appendSlice(gpa, fs);
    };
    var scan: Scan = .{ .needles = needles.items };
    machine.eachKeptBytes(&scan, Scan.visit);
    stats.bytes_scanned += scan.bytes;
    if (scan.found) |needle| {
        var v: Violation = .{ .property = .secret_never_written, .step = 0 };
        const written = std.fmt.bufPrint(&v.detail, "a form of a secret's value is on the machine: {s}", .{needle}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    }
    return null;
}

/// Runs one history twice, its secrets holding `values_a` then `values_b`, and checks neither is
/// ever written and the record is the same byte for byte.
pub fn differential(gpa: Allocator, seed: u64, steps: ?u64, planted: Planted, stats: *Stats) !?Violation {
    var machines: [2]SimSys = .{ .init(gpa, .{ .seed = seed }), .init(gpa, .{ .seed = seed }) };
    defer for (&machines) |*m| m.deinit();
    const runs = [2]Values{ values_a, values_b };
    for (&machines, runs) |*machine, values| {
        var w: World = .init(gpa, machine, .{ .seed = seed, .values = values, .planted = planted });
        defer w.deinit();
        if (steps) |n| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            var i: u64 = 0;
            while (i < n and w.violation == null) : (i += 1) {
                const action: Action = switch (r.uintLessThan(u8, 10)) {
                    0...5 => .{ .call = random_calls[r.uintLessThan(usize, random_calls.len)] },
                    6, 7 => .{ .drive = .{ .fail_percent = 20 } },
                    8 => .link_requested,
                    else => .{ .tick = r.uintLessThan(u64, 90 * std.time.ns_per_s) },
                };
                w.run(action) catch break;
            }
        } else for (scenario) |action| w.run(action) catch break;
        w.finish(.lose_all);
        add(stats, &w.stats);
        stats.runs += 1;
        if (w.violation) |v| return v;
    }
    if (try checkNoSecret(gpa, &machines[0], &runs, stats)) |v| return v;
    if (try checkNoSecret(gpa, &machines[1], &runs, stats)) |v| return v;
    // The record: every file under `record/`, the same in both, byte for byte.
    const a = try machines[0].files(gpa);
    defer freeFiles(gpa, a);
    const b = try machines[1].files(gpa);
    defer freeFiles(gpa, b);
    var compared: u64 = 0;
    var ai: usize = 0;
    var bi: usize = 0;
    while (true) {
        const fa = nextRecordFile(a, &ai);
        const fb = nextRecordFile(b, &bi);
        if (fa == null and fb == null) break;
        var v: Violation = .{ .property = .record_independent_of_secret, .step = 0 };
        if (fa == null or fb == null or !std.mem.eql(u8, fa.?.path, fb.?.path)) {
            const written = std.fmt.bufPrint(&v.detail, "the record holds other files: {s} and {s}", .{ if (fa) |f| f.path else "none", if (fb) |f| f.path else "none" }) catch v.detail[0..];
            v.detail_len = written.len;
            return v;
        }
        if (!std.mem.eql(u8, fa.?.bytes, fb.?.bytes)) {
            const written = std.fmt.bufPrint(&v.detail, "{s} differs with the secret's value", .{fa.?.path}) catch v.detail[0..];
            v.detail_len = written.len;
            return v;
        }
        compared += 1;
    }
    stats.files_compared += compared;
    if (compared == 0) {
        var v: Violation = .{ .property = .record_independent_of_secret, .step = 0 };
        const written = std.fmt.bufPrint(&v.detail, "no record to compare", .{}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    }
    return null;
}

fn nextRecordFile(files: []const SimSys.File, at: *usize) ?SimSys.File {
    while (at.* < files.len) {
        const f = files[at.*];
        at.* += 1;
        if (std.mem.startsWith(u8, f.path, data_path ++ "/record/")) return f;
    }
    return null;
}

fn freeFiles(gpa: Allocator, files: []SimSys.File) void {
    for (files) |f| gpa.free(f.path);
    gpa.free(files);
}

fn add(total: *Stats, more: *const Stats) void {
    inline for (@typeInfo(Stats).@"struct".field_names) |name| @field(total, name) += @field(more, name);
}

// ---------------------------------------------------------------------------------------------
// The program
// ---------------------------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const number = struct {
        fn of(a: []const [:0]const u8, i: usize, default: u64) u64 {
            if (a.len <= i) return default;
            return std.fmt.parseInt(u64, a[i], 10) catch usage();
        }
    }.of;
    const first = number(args, 1, 1);
    const seeds = number(args, 2, 4);
    const steps = number(args, 3, 2000);
    const stride = number(args, 4, 1);
    if (seeds == 0 or steps == 0 or stride == 0) usage();
    const gpa = init.gpa;
    var stats: Stats = .{};
    var failed = false;
    if (try sweep(gpa, .{ .seed = first }, stride, &stats)) |_| failed = true;
    var seed = first;
    while (seed < first + seeds and !failed) : (seed += 1) {
        if (try runRandom(gpa, .{ .seed = seed }, steps, &stats)) |v| {
            std.debug.print("seed {d}: {t} at step {d}: {s}\n", .{ seed, v.property, v.step, v.text() });
            failed = true;
        }
        if (try differential(gpa, seed, steps / 4, .none, &stats)) |v| {
            std.debug.print("seed {d}, the secret's value changed: {t}: {s}\n", .{ seed, v.property, v.text() });
            failed = true;
        }
    }
    if (!failed) {
        if (try differential(gpa, first, null, .none, &stats)) |v| {
            std.debug.print("the scripted history, the secret's value changed: {t}: {s}\n", .{ v.property, v.text() });
            failed = true;
        }
    }
    std.debug.print("loop-sim: {d} runs, {d} actions, {d} inputs acknowledged, {d} starts, {d} stops by a fault, {d} crashes, {d} warm restarts, {d} saves, {d} segments rotated, {d} scopes verified, {d} calls refused, {d} values redacted, {d} wall jumps, {d} record files compared, {d} bytes scanned for secrets\n", .{
        stats.runs,          stats.actions,          stats.inputs_acked, stats.starts,           stats.stops_by_fault,
        stats.crashes,       stats.warm_restarts,    stats.saves,        stats.segments_rotated, stats.scopes_verified,
        stats.calls_refused, stats.secrets_redacted, stats.wall_jumps,   stats.files_compared,   stats.bytes_scanned,
    });
    if (failed) std.process.exit(1);
}

fn usage() noreturn {
    std.debug.print("usage: loop-sim [first seed] [seeds] [random steps] [sweep stride]\n", .{});
    std.process.exit(2);
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn expectNone(v: ?Violation) !void {
    if (v) |found| {
        std.debug.print("{t} at step {d}: {s}\n", .{ found.property, found.step, found.text() });
        return error.TestUnexpectedResult;
    }
}

test "the scripted history holds with no fault, and every feature that writes happens in it" {
    var stats: Stats = .{};
    try expectNone(try runScenario(testing.allocator, .{ .seed = 1 }, null, .lose_all, &stats));
    try testing.expect(stats.inputs_acked > 30);
    try testing.expect(stats.saves >= 2);
    try testing.expect(stats.segments_rotated > 0);
    try testing.expect(stats.secrets_redacted > 0);
    try testing.expect(stats.calls_refused >= 4);
    try testing.expect(stats.wall_jumps > 0);
}

test "a failure or a crash at every seventh call loses no acknowledged input, and the record reads" {
    var stats: Stats = .{};
    try expectNone(try sweep(testing.allocator, .{ .seed = 3 }, 7, &stats));
    try testing.expect(stats.crashes > 0 and stats.warm_restarts > 0);
}

test "random histories with crashes, faults and clock jumps hold" {
    var stats: Stats = .{};
    for ([_]u64{ 1, 2 }) |seed| try expectNone(try runRandom(testing.allocator, .{ .seed = seed }, 400, &stats));
    try testing.expect(stats.crashes > 0);
}

test "no secret's value is ever written, and the record is the same whatever it is" {
    var stats: Stats = .{};
    try expectNone(try differential(testing.allocator, 1, null, .none, &stats));
    try expectNone(try differential(testing.allocator, 5, 150, .none, &stats));
    try testing.expect(stats.files_compared > 0 and stats.bytes_scanned > 0);
}

test "planted: a vault never told a value is caught writing it" {
    var stats: Stats = .{};
    const v = (try differential(testing.allocator, 1, null, .vault_not_told, &stats)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Property.secret_never_written, v.property);
}

test "planted: a flush skipped is caught losing an acknowledged input" {
    var stats: Stats = .{};
    const v = (try runScenario(testing.allocator, .{ .seed = 1, .planted = .flush_skipped }, null, .lose_all, &stats)) orelse return error.TestUnexpectedResult;
    try testing.expect(v.property == .acknowledged_inputs_survive or v.property == .opens_after_every_stop or v.property == .record_verifies);
}
