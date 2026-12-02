//! The loop's simulator (`core-and-its-loop-simulated`): what the engine keeps on disk, driven
//! on a simulated machine (`io.sim_sys`) with no real disk and no real clock, the same by seed.
//! It runs the server's own runtime (`loop/runtime.zig`): the same data directory, store,
//! record, recorder, secret vault, core and codec, and the same order every input goes through,
//! only without the sockets. It stops the machine at every call the runtime makes: crashes that
//! keep nothing, part, zeros or any part in any order of what was not flushed, and calls that
//! fail, in whole, in part, or dropping what a flush would have made durable. After every stop it
//! starts again, on the same machine or after a crash, and checks:
//!
//! - the data directory, the store and the record open, and the state holds its invariants;
//! - an input fails only where a fault struck one of the machine's calls;
//! - every input acknowledged is there, at most the one in flight more, and the state is the one
//!   those inputs make, byte for byte;
//! - the engine's record holds every event of the state's ring, and the record of the engine and
//!   of every computer verifies whole, against the head its writer last wrote;
//! - no descriptor the stopped process opened stays open;
//! - no write the process makes holds a secret's value the process was given, in any form a
//!   vault looks for, even one a later write covers or a later cut takes away.
//!
//! After a restart the vault is empty until a secret's value is given again (`secret-values`):
//! text that enters then is kept as it came, even when it holds a value the engine was given
//! before the restart. The check of writes holds the process to the values it was given since it
//! started, and a test shows the boundary.
//!
//! The same history is run with two values of each secret: no byte of either is anywhere on the
//! machine, and the record is the same byte for byte (`secret-values`): the value changes
//! nothing but its seal's digest.
//!
//! The same history is run again with the engine stopped, as by a crash, between the slot of an
//! input and its record lines, at every input: a register, a call, an answer of the driver, a
//! program's word and a tick of the clock. Once the record is caught up at the next start, every
//! scope holds the lines of the run with no stop, but for their times. A line is made from its
//! event alone, never from what the stopped process held.
//!
//! Each check has a fault planted for it (`plants`), and a test shows each caught by its own
//! check (`check-must-catch-a-fault`).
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
const Runtime = loop.runtime.Runtime;
const Answer = loop.runtime.Answer;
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
    /// A stop between an input's slot and its record lines changes no line of the record but its
    /// time, once the next start caught the record up.
    record_independent_of_stops,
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
    /// After every stop the layout file says another version: the next start fails.
    layout_damaged,
    /// Every positioned write fails, though no fault struck it.
    write_refused,
    /// The state each start finds holds a computer and says none was ever made.
    state_broken,
    /// No flush of a file or a directory makes anything durable.
    nothing_flushed,
    /// After every start an input is applied that the record never hears of.
    input_not_recorded,
    /// After every start a byte of a line of the engine's first record segment is changed.
    record_damaged,
    /// Every start opens a file it never closes.
    descriptor_leaked,
    /// The vault is never told a secret's value, so nothing takes it out of what is written.
    vault_not_told,
    /// A checkpoint's label is made from a digest of the secret's value.
    label_from_value,
    /// A catch-up of the record writes each checkpoint's line without its label. It is planted in
    /// the recorder the process opens.
    unlabelled_catch_up,
};

/// The fault planted for each property: every property has one, and each fault is planted for
/// one property alone.
pub const plants: std.EnumArray(Property, Planted) = .init(.{
    .opens_after_every_stop = .layout_damaged,
    .inputs_fail_only_by_fault = .write_refused,
    .state_holds_its_invariants = .state_broken,
    .acknowledged_inputs_survive = .nothing_flushed,
    .record_catches_up = .input_not_recorded,
    .record_verifies = .record_damaged,
    .descriptors_closed = .descriptor_leaked,
    .secret_never_written = .vault_not_told,
    .record_independent_of_secret = .label_from_value,
    .record_independent_of_stops = .unlabelled_catch_up,
});

comptime {
    for (std.enums.values(Planted)) |p| {
        var uses: usize = 0;
        for (std.enums.values(Property)) |property| uses += @intFromBool(plants.get(property) == p);
        if (uses != @intFromBool(p != .none)) @compileError("a planted fault must be planted for one property alone: " ++ @tagName(p));
    }
}

pub const Stats = struct {
    runs: u64 = 0,
    faults_struck: u64 = 0,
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
    /// Stops between an input's slot and its record lines.
    stops_before_lines: u64 = 0,
    /// Of those, stops before the lines of a register, of a program's word, and of a tick that
    /// expired a link.
    stops_before_register: u64 = 0,
    stops_before_observation: u64 = 0,
    stops_before_expiry: u64 = 0,
    /// Lines of the record held to those of a run with no stop.
    lines_compared: u64 = 0,
};

const data_path = "/data";

/// The values a history's secrets hold. The first holds bytes JSON escapes, and bytes whose
/// base64 differs between the standard and the URL-safe alphabet; the second is lowercase
/// letters and digits, so a name or a host can hold it and reach the vault's check rather than
/// validation. The second starts inside the first: its first `overlap` bytes end the first.
pub const Values = struct {
    first: []const u8,
    second: []const u8,
    overlap: usize,
};

pub const values_a: Values = .{ .first = "TOP\"SECRET\\a+/-_~~~???alpha9", .second = "alpha9tailpiece", .overlap = 6 };
pub const values_b: Values = .{ .first = "OMEGA\"x\\y+/-_~?~?~?~?~omega77z", .second = "omega77ztailpiecelonger", .overlap = 8 };

/// The name of the secret each value is given to.
const value_names = [_][]const u8{ "github", "npm" };

pub const Options = struct {
    seed: u64,
    values: Values = values_a,
    planted: Planted = .none,
    /// Inputs between two saves: small, so saves go to `state.a` and `state.b` in turn.
    save_every: u32 = 3,
    /// Segments small enough that every history rotates them.
    segment_size_max: u64 = 1024,
    /// The engine stops, as by a crash, right after the first slot of every input is flushed,
    /// before its record lines are written.
    stop_before_lines: bool = false,
    /// The driver answers each effect by the action and the effect alone, the same however many
    /// times the action is done again after a stop: a run with stops answers as one without.
    keyed_answers: bool = false,
};

// ---------------------------------------------------------------------------------------------
// The world: the machine, the process, the caller and the driver
// ---------------------------------------------------------------------------------------------

/// The port inside `main` a plain link's sign-in sends the browser back to.
const callback_port: u16 = 3000;

/// What a history does next.
const Action = union(enum) {
    register,
    call: CallFn,
    /// The driver answers the effects under way: done, or failed when the seed says. It answers
    /// each with a chance of `answer_percent`, so an operation can stay under way.
    drive: struct { fail_percent: u8 = 0, answer_percent: u8 = 100 },
    /// A program inside `main` asks to open a URL that holds the secrets' values in every form.
    link_requested,
    /// A program inside `main` asks to open a URL that holds the first secret's value
    /// percent-encoded, as a library that puts it in a query writes it.
    link_requested_escaped,
    /// A program inside `main` asks to open a URL that holds no secret's value, with the browser
    /// sent back to `callback_port`: approving it opens that port.
    link_requested_plain,
    /// The program behind the first port the engine holds says it is done with.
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
    proc: ?*Runtime = null,
    rng: std.Random.DefaultPrng,
    stats: Stats = .{},
    violation: ?Violation = null,
    step: u64 = 0,
    /// Calls the harness made through the machine while it checked what the process left, not
    /// the process's own.
    harness_calls: u64 = 0,
    /// A call's body, before the runtime seals it.
    body: *[api.body_size_max]u8,

    /// The history the caller and the model follow, and the state's digest after each input of
    /// it: `digests.items[n]` after input `n`.
    history: ?api.HistoryId = null,
    digests: std.ArrayList([32]u8) = .empty,
    /// The last input whose caller was answered, or whose events and effects left.
    acked: u64 = 0,
    /// The inputs the process applied in memory, acknowledged or not.
    applied: u64 = 0,
    /// The answer to the call in flight.
    answered: ?Answer = null,
    /// The value the `secrets.add` in flight carries, an index into `value_names`, and the
    /// largest secret id before the call: a call that adds no secret gives no value.
    adding: ?usize = null,
    secret_before: u64 = 0,
    /// Which values the running process was given, by `value_names`: a write holding one while
    /// a secret that holds it exists is a leak. A stop empties the vault, and this with it.
    given: [value_names.len]bool = @splat(false),
    /// The secrets the running process took with each value, under any name: the value is a
    /// secret while one of them exists.
    holders: [value_names.len][core.limits.secrets]api.SecretId = undefined,
    holders_len: [value_names.len]usize = @splat(0),
    /// Every form of each value the vault looks for.
    forms: [value_names.len][]const []u8,

    session: ?u64 = null,
    next_number: u64 = 1,
    /// The checkpoints the driver made, by number: its catalog on disk, kept across restarts.
    made: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// A world on `machine`. It sees the machine's writes once `watch` is called on it, in the
    /// place it stays.
    pub fn init(gpa: Allocator, machine: *SimSys, opts: Options) !World {
        var w: World = .{
            .gpa = gpa,
            .machine = machine,
            .opts = opts,
            .ops = machine.ops(),
            .lying = undefined,
            .rng = .init(opts.seed ^ 0x5eed_10_0b),
            .body = try gpa.create([api.body_size_max]u8),
            .forms = undefined,
        };
        errdefer gpa.destroy(w.body);
        w.forms[0] = try forms(gpa, opts.values.first);
        errdefer freeForms(gpa, w.forms[0]);
        w.forms[1] = try forms(gpa, opts.values.second);
        w.lying = w.ops.vtable.*;
        switch (opts.planted) {
            .nothing_flushed => {
                w.lying.flush = noFlush;
                w.lying.flushDir = noFlushDir;
            },
            .write_refused => w.lying.pwriteAll = refusedWrite,
            .none, .layout_damaged, .state_broken, .input_not_recorded, .record_damaged, .descriptor_leaked, .vault_not_told, .label_from_value, .unlabelled_catch_up => {},
        }
        return w;
    }

    /// Gives the process the machine, lying as the plant says, and shows the world every write
    /// the machine is asked for. The world must stay in place.
    pub fn watch(w: *World) void {
        w.ops = .{ .ctx = w.machine, .vtable = &w.lying };
        w.machine.write_hook = .{ .ctx = w, .see = seeWrite };
    }

    pub fn deinit(w: *World) void {
        if (w.proc) |p| w.closeProcess(p, .crash);
        w.proc = null;
        w.machine.write_hook = null;
        w.digests.deinit(w.gpa);
        w.made.deinit(w.gpa);
        for (w.forms) |f| freeForms(w.gpa, f);
        w.gpa.destroy(w.body);
    }

    fn noFlush(_: *anyopaque, _: sys.Fd) sys.WriteError!void {}
    fn noFlushDir(_: *anyopaque, _: [:0]const u8) sys.WriteError!void {}
    fn refusedWrite(_: *anyopaque, _: sys.Fd, _: []const u8, _: u64) sys.WriteError!void {
        return error.WriteFailed;
    }

    fn fail(w: *World, property: Property, comptime fmt: []const u8, args: anytype) void {
        if (w.violation != null) return;
        var v: Violation = .{ .property = property, .step = w.step };
        const written = std.fmt.bufPrint(&v.detail, fmt, args) catch v.detail[0..];
        v.detail_len = written.len;
        w.violation = v;
    }

    /// The process was given value `i` with the secret `id`, which `st` holds: the value is to
    /// be kept out of every write while that secret, or another that holds it, exists.
    fn holdValue(w: *World, st: *const core.State, i: usize, id: api.SecretId) void {
        w.given[i] = true;
        // Only the secrets the state still holds are kept, so there is always room.
        var kept: usize = 0;
        for (w.holders[i][0..w.holders_len[i]]) |h| {
            if (h == id or !holdsSecret(st, h)) continue;
            w.holders[i][kept] = h;
            kept += 1;
        }
        w.holders[i][kept] = id;
        w.holders_len[i] = kept + 1;
    }

    /// Whether a secret the process took with value `i` still exists.
    fn heldBySecret(w: *const World, st: *const core.State, i: usize) bool {
        for (w.holders[i][0..w.holders_len[i]]) |h| {
            if (holdsSecret(st, h)) return true;
        }
        return false;
    }

    /// Every write the process asks the machine for: none may hold a value it was given, while
    /// a secret it was given for exists.
    fn seeWrite(ctx: *anyopaque, bytes: []const u8) void {
        const w: *World = @ptrCast(@alignCast(ctx));
        const p = w.proc orelse return;
        for (value_names, w.given, w.forms, 0..) |name, given, value_forms, i| {
            if (!given or !w.heldBySecret(p.state(), i)) continue;
            w.stats.bytes_scanned += bytes.len;
            for (value_forms) |form| {
                if (std.mem.indexOf(u8, bytes, form) != null) {
                    w.fail(.secret_never_written, "a write holds a form of the value of {s}: {s}", .{ name, form });
                }
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Starting and stopping
    // -----------------------------------------------------------------------------------------

    fn openProcess(w: *World) !*Runtime {
        const p = try w.gpa.create(Runtime);
        errdefer w.gpa.destroy(p);
        const unlabelled = switch (w.opts.planted) {
            .unlabelled_catch_up => true,
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .descriptor_leaked, .vault_not_told, .label_from_value => false,
        };
        try p.open(w.gpa, &w.ops, .{ .data = data_path, .save_every = w.opts.save_every, .segment_size_max = w.opts.segment_size_max, .unlabelled_catch_up = unlabelled });
        return p;
    }

    fn closeProcess(w: *World, p: *Runtime, how: enum { clean, crash }) void {
        w.stats.saves += p.stats.saves;
        w.stats.secrets_redacted += p.stats.redacted;
        switch (how) {
            .clean => p.close(.clean),
            .crash => p.close(.crash),
        }
        w.gpa.destroy(p);
        // The vault is wiped with the process.
        w.given = @splat(false);
        w.holders_len = @splat(0);
    }

    /// Starts the process, after a stop or for the first time, and checks what it found. A
    /// start a fault stops is stopped as any other, and tried again; one that fails with no
    /// fault left is a violation.
    fn ensureStarted(w: *World) Failed!*Runtime {
        var tries: usize = 0;
        while (w.proc == null) : (tries += 1) {
            if (tries == 4) {
                w.fail(.opens_after_every_stop, "the data does not open after {d} tries", .{tries});
                return error.Stopped;
            }
            w.machine.struck = false;
            const p = w.openProcess() catch |err| {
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
            w.plantAfterStart(p);
            w.checkStart(p);
        }
        return w.proc.?;
    }

    /// The process stopped by a fault: what it held is closed, the machine starts again if it
    /// crashed, and nothing the process opened stays open.
    fn afterStop(w: *World) void {
        if (w.proc) |p| w.closeProcess(p, .crash);
        w.proc = null;
        if (w.machine.crashed) {
            w.stats.crashes += 1;
            w.machine.restart();
        } else {
            w.stats.warm_restarts += 1;
        }
        if (w.machine.openFds() != 0) w.fail(.descriptors_closed, "{d} descriptors open after the process stopped", .{w.machine.openFds()});
        w.applied = w.acked;
        w.plantAfterStop();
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
        w.harness_calls += w.machine.calls - held.calls;
        var f = held.fault orelse return;
        f.at += if (f.op) |op| w.machine.op_calls.get(op) - held.op_calls.get(op) else w.machine.calls - held.calls;
        w.machine.fault = f;
    }

    /// What every start must find.
    fn checkStart(w: *World, p: *Runtime) void {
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

    /// The model learns the state an input made: input `st.last_input`.
    fn learn(w: *World, st: *const core.State) void {
        w.applied = st.last_input;
        w.digests.shrinkRetainingCapacity(@min(w.digests.items.len, st.last_input));
        while (w.digests.items.len < st.last_input) w.digests.append(w.gpa, @splat(0)) catch @panic("out of memory");
        w.digests.append(w.gpa, api.digest(core.State, st)) catch @panic("out of memory");
    }

    fn verifyRecord(w: *World, p: *Runtime) void {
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
    // Plants
    // -----------------------------------------------------------------------------------------

    fn plantAfterStop(w: *World) void {
        switch (w.opts.planted) {
            .layout_damaged => w.machine.writeDurable(data_path ++ "/LAYOUT", "silo-data 9\n"),
            .none, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .descriptor_leaked, .vault_not_told, .label_from_value, .unlabelled_catch_up => {},
        }
    }

    fn plantAfterStart(w: *World, p: *Runtime) void {
        const held = w.holdFault();
        defer w.releaseFault(held);
        const st = p.state();
        switch (w.opts.planted) {
            .state_broken => if (st.computers.len > 0) {
                st.next.computer = 1;
            },
            .input_not_recorded => {
                const raw: input.Raw = .{ .frame = .{ .origin = .host, .header = header(.register, 0, 0, ""), .sealed = "" } };
                const in = input.validate(&raw) catch @panic("a register does not validate");
                core.apply(st, &in, p.outputs) catch @panic("a register is not applied");
                if (w.history) |h| if (h == st.history) w.learn(st);
            },
            .record_damaged => {
                var buf: sys.PathBuf = undefined;
                const path = sys.pathZ(&buf, "{s}/engine/000001.silorec", .{p.recording.rootZ()}) catch @panic("a path too long");
                const bytes = w.machine.contents(path) orelse return;
                // A byte of the first line, past its frame's header.
                const at = recorder.segment.header_size + recorder.segment.frame_header_size + 8;
                if (bytes.len <= at) return;
                const changed = w.gpa.dupe(u8, bytes) catch @panic("out of memory");
                defer w.gpa.free(changed);
                changed[at] ^= 0x01;
                w.machine.writeDurable(path, changed);
            },
            .descriptor_leaked => _ = w.ops.open(data_path ++ "/LAYOUT", .read) catch return,
            .none, .layout_damaged, .write_refused, .nothing_flushed, .vault_not_told, .label_from_value, .unlabelled_catch_up => {},
        }
    }

    // -----------------------------------------------------------------------------------------
    // Inputs
    // -----------------------------------------------------------------------------------------

    /// What the runtime hands out, as the server's sockets and driver take it: the model learns
    /// the state each input made, and what was acknowledged.
    const Sink = struct {
        w: *World,

        pub fn applied(s: Sink, st: *const core.State) void {
            const w = s.w;
            w.learn(st);
            // From the moment the core took a secret, under any name, its value is the
            // process's to keep out of every write.
            if (w.adding) |i| for (st.secrets.constSlice()) |*sec| {
                if (@backingInt(sec.id) > w.secret_before) w.holdValue(st, i, sec.id);
            };
        }

        pub fn answer(s: Sink, a: Answer) void {
            const w = s.w;
            w.answered = a;
            switch (a) {
                .refused => w.stats.calls_refused += 1,
                .registered => {},
                .reply => |reply| switch (reply) {
                    .refused => w.stats.calls_refused += 1,
                    // A repeat answered with its first reply gives the value again.
                    .accepted => |acc| switch (acc) {
                        .secret => |added| if (w.adding) |i| {
                            if (w.proc) |p| w.holdValue(p.state(), i, added.secret);
                        },
                        .unchanged, .op, .computer, .attachment, .checkpoint, .link, .link_callback, .link_denied, .port => {},
                    },
                },
            }
            w.acknowledge();
        }

        pub fn publish(s: Sink, _: *const core.Outputs) void {
            s.w.acknowledge();
        }
    };

    /// The input applied last left the engine.
    fn acknowledge(w: *World) void {
        const p = w.proc.?;
        switch (w.opts.planted) {
            // The vault forgets every value an input gave it.
            .vault_not_told => for (p.state().secrets.constSlice()) |*s| p.vault.remove(s.id),
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .descriptor_leaked, .label_from_value, .unlabelled_catch_up => {},
        }
        if (w.acked < p.state().last_input) w.stats.inputs_acked += 1;
        w.acked = p.state().last_input;
    }

    fn header(kind: api.Kind, session: u64, number: u64, body: []const u8) api.Header {
        return .{ .version = api.version, .kind = kind, .body_size = @intCast(body.len), .body_crc = api.crc32c(body), .session = session, .number = number };
    }

    fn register(w: *World, p: *Runtime) !void {
        w.answered = null;
        try p.call(.host, header(.register, 0, 0, ""), "", Sink{ .w = w });
        switch (w.answered orelse return error.NotAnswered) {
            .registered => |id| {
                w.session = @backingInt(id);
                w.next_number = 1;
            },
            .reply, .refused => return error.NotRegistered,
        }
    }

    /// Sends a call as a client sends it on the socket: encoded, then sealed, guarded, validated
    /// and applied by the runtime.
    fn call(w: *World, p: *Runtime, c: api.MutationCall) !void {
        if (w.session == null) try w.register(p);
        const session = w.session.?;
        const request: api.Request = .{ .history = p.state().history, .call = c };
        defer std.crypto.secureZero(u8, w.body);
        const body = try api.encodeToBuffer(api.Request, &request, w.body);
        w.answered = null;
        w.adding = switch (c) {
            .secrets => |sc| switch (sc) {
                .add => |*a| valueIndex(w.opts.values, a.value.slice()),
                .attach, .detach, .delete => null,
            },
            .computers, .network, .checkpoints, .links, .ports => null,
        };
        defer w.adding = null;
        w.secret_before = 0;
        for (p.state().secrets.constSlice()) |*sec| w.secret_before = @max(w.secret_before, @backingInt(sec.id));
        try p.call(.host, header(.request, session, w.next_number, body), body, Sink{ .w = w });
        switch (w.answered orelse return error.NotAnswered) {
            .refused => {},
            // The core took the number: the next call has the next one.
            .reply => w.next_number += 1,
            .registered => return error.NotAReply,
        }
    }

    fn drive(w: *World, p: *Runtime, fail_percent: u8, answer_percent: u8) !void {
        // Every effect under way, as the engine hands them out after a start.
        var rows: std.ArrayList(core.EffectRow) = .empty;
        defer rows.deinit(w.gpa);
        for (p.state().operations.constSlice()) |*op| try rows.append(w.gpa, op.effectRow());
        for (rows.items) |*row| {
            if (answer_percent < 100 and w.roll(row.id, 0) >= answer_percent) continue;
            const outcome: core.effects.DriverOutcome = switch (row.effect) {
                // A secret whose value the engine does not hold cannot be handed out.
                .attach_secret => |e| if (!p.vault.has(e.secret)) .{ .failed = .failed } else w.chosen(row.id, fail_percent),
                .create_checkpoint => |e| blk: {
                    const o = w.chosen(row.id, fail_percent);
                    switch (o) {
                        .ok => try w.made.put(w.gpa, @backingInt(e.checkpoint), {}),
                        .failed => {},
                    }
                    break :blk o;
                },
                .restore_checkpoint => |e| if (w.made.contains(@backingInt(e.checkpoint))) w.chosen(row.id, fail_percent) else .{ .failed = .unknown_checkpoint },
                .fork_computer => |e| if (w.made.contains(@backingInt(e.checkpoint))) w.chosen(row.id, fail_percent) else .{ .failed = .unknown_checkpoint },
                .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => w.chosen(row.id, fail_percent),
                .update_network_mode, .allow_host, .revoke_host, .detach_secret, .delete_secret => w.chosen(row.id, fail_percent),
                .open_link, .open_link_and_callback, .open_port, .close_port => w.chosen(row.id, fail_percent),
            };
            try p.fromDriver(.{ .driver = .{ .effect = row.id, .op = row.op, .outcome = outcome } }, Sink{ .w = w });
        }
    }

    fn chosen(w: *World, effect: core.ids.EffectId, fail_percent: u8) core.effects.DriverOutcome {
        if (fail_percent == 0 or w.roll(effect, 1) >= fail_percent) return .ok;
        return .{ .failed = .failed };
    }

    /// A number below 100 for the `which`-th choice the driver makes of `effect`: drawn from the
    /// world's seed in turn, or, with `keyed_answers`, made of the action and the effect alone.
    fn roll(w: *World, effect: core.ids.EffectId, which: u8) u8 {
        if (!w.opts.keyed_answers) return w.rng.random().uintLessThan(u8, 100);
        var h: std.hash.Wyhash = .init(w.opts.seed);
        h.update(std.mem.asBytes(&w.step));
        h.update(std.mem.asBytes(&effect));
        h.update(&.{which});
        return @intCast(h.final() % 100);
    }

    fn act(w: *World, p: *Runtime, action: Action) !void {
        switch (action) {
            .register => try w.register(p),
            .call => |f| if (f(w)) |c| try w.call(p, c),
            .drive => |d| try w.drive(p, d.fail_percent, d.answer_percent),
            .link_requested_plain => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                try p.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main_id, .url = try api.Url.init("https://login.example.com/cb?x=1"), .callback_port = callback_port } } }, Sink{ .w = w });
            },
            .link_requested => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                var url_buf: [1024]u8 = undefined;
                const url = linkUrl(w, &url_buf) catch return;
                try p.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main_id, .url = try api.Url.init(url), .callback_port = null } } }, Sink{ .w = w });
            },
            .link_requested_escaped => {
                const main_id = computerNamed(p.state(), "main") orelse return;
                var url_buf: [1024]u8 = undefined;
                var out: std.Io.Writer = .fixed(&url_buf);
                out.writeAll("https://login.example.com/cb?x=1") catch return;
                if (secretValue(w, 0)) |first| {
                    out.writeAll("&p=") catch return;
                    percentEncode(first, &out) catch return;
                }
                try p.fromDriver(.{ .observation = .{ .link_requested = .{ .computer = main_id, .url = try api.Url.init(out.buffered()), .callback_port = null } } }, Sink{ .w = w });
            },
            .port_finished => for (p.state().ports.constSlice()) |*port| {
                try p.fromDriver(.{ .observation = .{ .port_finished = .{ .port = port.id } } }, Sink{ .w = w });
                break;
            },
            .tick => |ns| {
                w.machine.advance(ns);
                try p.tick(try w.ops.awakeNs(), Sink{ .w = w });
            },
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
        // A call is made once: after a stop it is sent again as it was, with the same number.
        var made: ?api.MutationCall = null;
        var is_made = false;
        var tries: usize = 0;
        while (tries < 4) : (tries += 1) {
            const p = try w.ensureStarted();
            if (w.violation != null) return error.Stopped;
            w.machine.struck = false;
            const stops = w.opts.stop_before_lines and tries == 0 and w.stopsBeforeLines(action);
            if (stops) p.crash_after_flushes = p.stats.inputs_flushed + 1;
            const done = switch (action) {
                .call => |f| blk: {
                    if (!is_made) {
                        made = f(w);
                        is_made = true;
                    }
                    break :blk if (made) |c| w.call(p, c) else {};
                },
                .register, .drive, .link_requested, .link_requested_escaped, .link_requested_plain, .port_finished, .tick, .wall, .save => w.act(p, action),
            };
            done catch |err| {
                if (stops and err == error.Crashed) {
                    // The input's slot is flushed and its lines are not written: the machine
                    // stops with the engine, and the next start catches the record up.
                    w.countStop(p, action);
                    w.crash(.lose_all);
                    if (repeatsAfterStop(action)) continue;
                    // The input is in the log, which the start replays: it is not done again.
                    const started = try w.ensureStarted();
                    if (w.violation != null) return error.Stopped;
                    switch (action) {
                        // The caller takes the session its register opened, as if the answer had
                        // come: the run with stops then calls as the one without.
                        .register => {
                            w.session = started.state().next.session - 1;
                            w.next_number = 1;
                        },
                        .link_requested, .link_requested_escaped, .link_requested_plain, .port_finished, .tick, .call, .drive, .wall, .save => {},
                    }
                    return;
                }
                if (!w.machine.struck) {
                    w.fail(.inputs_fail_only_by_fault, "{t} with no fault struck", .{err});
                    return error.Stopped;
                }
                w.stats.stops_by_fault += 1;
                w.afterStop();
                continue;
            };
            if (stops) p.crash_after_flushes = null;
            if (w.violation != null) return error.Stopped;
            return;
        }
        w.fail(.opens_after_every_stop, "an action failed {d} times", .{tries});
        return error.Stopped;
    }

    /// Whether `action` is stopped between its first slot and its lines, with
    /// `stop_before_lines`: every input is, but a call that opens its session first, whose
    /// register is the input stopped and would be opened again when the call is sent again.
    fn stopsBeforeLines(w: *const World, action: Action) bool {
        return switch (action) {
            .call => w.session != null,
            .register, .drive, .link_requested, .link_requested_escaped, .link_requested_plain, .port_finished, .tick => true,
            // Neither is an input.
            .wall, .save => false,
        };
    }

    /// Whether `action`, stopped before its lines, is done again after the start: done again, it
    /// does nothing twice. A call is: sent again with its number, it gets its first reply. An
    /// answer of the driver is: the effects it answered are no longer under way. A register, a
    /// program's word or a tick would be applied twice.
    fn repeatsAfterStop(action: Action) bool {
        return switch (action) {
            .call, .drive => true,
            .register, .link_requested, .link_requested_escaped, .link_requested_plain, .port_finished, .tick, .wall, .save => false,
        };
    }

    /// Counts a stop before the lines of `action`'s input, by the kind of input it is.
    fn countStop(w: *World, p: *const Runtime, action: Action) void {
        w.stats.stops_before_lines += 1;
        switch (action) {
            .register => w.stats.stops_before_register += 1,
            .link_requested, .link_requested_escaped, .link_requested_plain, .port_finished => w.stats.stops_before_observation += 1,
            .tick => w.stats.stops_before_expiry += @intFromBool(expiredLink(p)),
            .call, .drive, .wall, .save => {},
        }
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
        w.closeProcess(p, .clean);
        w.proc = null;
        if (w.machine.crashed) {
            w.stats.crashes += 1;
            w.machine.restart();
        }
        w.plantAfterStop();
    }
};

/// Whether the input the process applied last expired a link.
fn expiredLink(p: *const Runtime) bool {
    const range = p.outputs.events orelse return false;
    for (range.first..range.last + 1) |seq| {
        const r = p.state().ring.get(seq) orelse continue;
        switch (r.event) {
            .link_resolved => |e| switch (e.outcome) {
                .expired => return true,
                .approved, .denied => {},
            },
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
        }
    }
    return false;
}

fn computerNamed(st: *const core.State, name: []const u8) ?api.ComputerId {
    for (st.computers.constSlice()) |*c| {
        if (std.mem.eql(u8, c.name.slice(), name)) return c.id;
    }
    return null;
}

fn holdsSecret(st: *const core.State, id: api.SecretId) bool {
    for (st.secrets.constSlice()) |*s| {
        if (s.id == id) return true;
    }
    return false;
}

fn secretNamed(st: *const core.State, name: []const u8) ?api.SecretId {
    for (st.secrets.constSlice()) |*s| {
        if (std.mem.eql(u8, s.name.slice(), name)) return s.id;
    }
    return null;
}

fn valueIndex(values: Values, value: []const u8) ?usize {
    if (std.mem.eql(u8, value, values.first)) return 0;
    if (std.mem.eql(u8, value, values.second)) return 1;
    return null;
}

/// The value of secret `i` of `value_names` while it is a secret: while the state holds it. Text
/// the caller or a program sends holds a value only then: before, or after it is deleted, a
/// value is text like any other, and would make the record differ by the value.
fn secretValue(w: *World, i: usize) ?[]const u8 {
    _ = secretNamed(w.proc.?.state(), value_names[i]) orelse return null;
    return if (i == 0) w.opts.values.first else w.opts.values.second;
}

/// A URL that holds the values of the secrets the state holds: as they are, in base64 of both
/// alphabets, padded and not, JSON-escaped, and the second starting inside the first. The first
/// value's base64 differs between the alphabets, and its unpadded forms stand alone, so each form
/// the vault looks for is the only one that finds its part of the URL.
fn linkUrl(w: *World, buf: []u8) error{NoSpaceLeft}![]const u8 {
    const values = w.opts.values;
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll("https://login.example.com/cb?x=1") catch return error.NoSpaceLeft;
    if (secretValue(w, 0)) |first| {
        var std_buf: [64]u8 = undefined;
        var url_buf: [64]u8 = undefined;
        out.print("&code={s}&s={s}&t={s}", .{ first, std.base64.standard.Encoder.encode(&std_buf, first), std.base64.url_safe_no_pad.Encoder.encode(&url_buf, first) }) catch return error.NoSpaceLeft;
        out.print("&u={s}&w={s}&j=", .{ std.base64.standard_no_pad.Encoder.encode(&std_buf, first), std.base64.url_safe.Encoder.encode(&url_buf, first) }) catch return error.NoSpaceLeft;
        std.json.Stringify.encodeJsonStringChars(first, .{}, &out) catch return error.NoSpaceLeft;
    }
    if (secretValue(w, 1)) |second| {
        out.print("&n={s}", .{second}) catch return error.NoSpaceLeft;
        if (secretValue(w, 0) != null) out.print("&both={s}{s}", .{ values.first, second[values.overlap..] }) catch return error.NoSpaceLeft;
    }
    return out.buffered();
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
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, value_names[0]), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.first) } } };
    }
    fn addSecond(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "registry.npmjs.org")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, value_names[1]), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.second) } } };
    }
    fn attachFirst(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        return .{ .secrets = .{ .attach = .{ .secret = secretNamed(st, value_names[0]) orelse return null, .computer = computerNamed(st, "main") orelse return null, .env_var = text(api.EnvVar, "GITHUB_TOKEN") } } };
    }
    fn allowHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .allow_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    fn checkpoint(w: *World, label: ?[]const u8) ?api.MutationCall {
        return .{ .checkpoints = .{ .create = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .label = if (label) |l| text(api.Label, l) else null } } };
    }
    fn checkpointFirst(w: *World) ?api.MutationCall {
        switch (w.opts.planted) {
            // A label made from a digest of the value: no form of the value, and yet not the
            // same whatever the value is.
            .label_from_value => {
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(w.opts.values.first, &digest, .{});
                const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
                return checkpoint(w, &hex);
            },
            .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .descriptor_leaked, .vault_not_told, .unlabelled_catch_up => {},
        }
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
        const label = std.fmt.bufPrint(&buf, "before {s}", .{secretValue(w, 0) orelse return null}) catch return null;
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
    /// A fork named with a secret's value: a valid name, refused by the vault's check.
    fn forkSecretName(w: *World) ?api.MutationCall {
        return .{ .checkpoints = .{ .fork = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .checkpoint = madeCheckpoint(w, 0) orelse return null, .name = api.ComputerName.init(secretValue(w, 1) orelse return null) catch return null } } };
    }
    fn openPort(w: *World) ?api.MutationCall {
        return callbackPort(w, 8080);
    }
    fn openSecondPort(w: *World) ?api.MutationCall {
        return callbackPort(w, 8081);
    }
    /// A one-shot callback port: the only kind the engine opens in MVP.
    fn callbackPort(w: *World, guest_port: u16) ?api.MutationCall {
        return .{ .ports = .{ .open = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .guest_port = guest_port, .kind = .oneshot_callback } } };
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
    /// A computer named with a secret's value: a valid name, refused by the vault's check.
    fn setupSecretName(w: *World) ?api.MutationCall {
        return .{ .computers = .{ .setup = .{ .name = api.ComputerName.init(secretValue(w, 1) orelse return null) catch return null, .network_mode = .closed } } };
    }
    /// A host that holds a secret's value: a valid host, refused by the vault's check.
    fn allowSecretHost(w: *World) ?api.MutationCall {
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{secretValue(w, 1) orelse return null}) catch return null;
        return .{ .network = .{ .allow_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = api.Host.init(host) catch return null } } };
    }
    /// A host to revoke that holds a secret's value: refused by the vault's check.
    fn revokeSecretHost(w: *World) ?api.MutationCall {
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{secretValue(w, 1) orelse return null}) catch return null;
        return .{ .network = .{ .revoke_host = .{ .computer = computerNamed(w.proc.?.state(), "main") orelse return null, .host = api.Host.init(host) catch return null } } };
    }
    /// A secret whose hosts hold its own value: refused before the core sees it.
    fn addSecretInHost(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        var buf: [253]u8 = undefined;
        const host = std.fmt.bufPrint(&buf, "{s}.example.com", .{w.opts.values.second}) catch return null;
        hosts.append(api.Host.init(host) catch return null) catch return null;
        return .{ .secrets = .{ .add = .{ .name = text(api.SecretName, "leaky"), .allowed_hosts = hosts, .value = text(api.SecretValue, w.opts.values.second) } } };
    }
    /// A secret whose name holds its own value in base64, URL-safe and unpadded, which a secret's
    /// name may hold: refused before the core sees it, as a name holding the value as it is.
    fn addNamedByOwnBase64(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "example.com")) catch return null;
        var buf: [api.SecretName.capacity]u8 = undefined;
        const value = w.opts.values.second;
        if (std.base64.url_safe_no_pad.Encoder.calcSize(value.len) > buf.len) return null;
        const name = std.base64.url_safe_no_pad.Encoder.encode(&buf, value);
        return .{ .secrets = .{ .add = .{ .name = api.SecretName.init(name) catch return null, .allowed_hosts = hosts, .value = text(api.SecretValue, value) } } };
    }
    /// A secret whose name holds another secret's value: refused by the vault's check.
    fn addNamedLikeSecond(w: *World) ?api.MutationCall {
        var hosts: api.SecretHosts = .{};
        hosts.append(text(api.Host, "example.com")) catch return null;
        return .{ .secrets = .{ .add = .{ .name = api.SecretName.init(secretValue(w, 1) orelse return null) catch return null, .allowed_hosts = hosts, .value = text(api.SecretValue, "an-unrelated-value") } } };
    }
    fn detachFirst(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        return .{ .secrets = .{ .detach = .{ .secret = secretNamed(st, value_names[0]) orelse return null, .computer = computerNamed(st, "main") orelse return null } } };
    }
    fn deleteSecond(w: *World) ?api.MutationCall {
        return .{ .secrets = .{ .delete = .{ .secret = secretNamed(w.proc.?.state(), value_names[1]) orelse return null } } };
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
    .{ .call = script.addNamedByOwnBase64 },
    .{ .call = script.addNamedLikeSecond },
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
    .{ .call = script.forkSecretName },
    .{ .call = script.forkSecond },
    .{ .drive = .{} },
    .{ .call = script.openPort },
    .{ .drive = .{} },
    .{ .call = script.openSecondPort },
    .{ .drive = .{} },
    .port_finished,
    .{ .call = script.closePort },
    .{ .drive = .{} },
    .link_requested,
    .link_requested_escaped,
    .{ .call = script.approveLink },
    .{ .drive = .{} },
    .{ .call = script.setupSecretName },
    .{ .call = script.allowSecretHost },
    .{ .call = script.revokeSecretHost },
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

/// The history the run with stops is held to: a checkpoint made while another is asked for and a
/// port opened; two ports open, one closed by what a program said and one by a call; a link
/// approved, which opens its callback port, one denied and one expired; a restore, a fork and a
/// drop; and no text that holds a secret's value, which a stop takes out of the vault until it is
/// given again. `stop_kinds` names the events whose lines it must write.
const stop_scenario = [_]Action{
    .register,
    .{ .call = script.setupMain },
    .{ .drive = .{} },
    .{ .call = script.allowHost },
    .{ .drive = .{} },
    .{ .call = script.checkpointFirst },
    .{ .drive = .{} },
    .{ .call = script.checkpointSecond },
    .{ .call = script.openPort },
    .{ .drive = .{} },
    .{ .call = script.openSecondPort },
    .{ .drive = .{} },
    .port_finished,
    .{ .call = script.closePort },
    .{ .drive = .{} },
    .link_requested_plain,
    .{ .call = script.approveLink },
    // The program says the callback port is done before the driver answers its opening: it
    // closes once the answer comes.
    .port_finished,
    .{ .drive = .{} },
    .link_requested_plain,
    .{ .call = random.denyLink },
    .link_requested_plain,
    .{ .call = script.restoreFirst },
    .{ .drive = .{} },
    .{ .call = script.checkpointPlain },
    .{ .drive = .{ .answer_percent = 0 } },
    .{ .call = script.forkSecond },
    .{ .drive = .{} },
    .{ .tick = 61 * std.time.ns_per_s },
    .{ .tick = 11 * 60 * std.time.ns_per_s },
    .{ .call = script.dropFork },
    .{ .drive = .{} },
};

/// Runs the scripted history on a fresh machine, with a fault, then stops the machine as `end`
/// says and checks what the next start finds. A fault that struck no call of the history is
/// `FaultNotStruck`: the run would show nothing about it.
pub fn runScenario(gpa: Allocator, opts: Options, fault: ?sim_sys.Fault, end: ?sim_sys.Crash, stats: *Stats) !?Violation {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = try .init(gpa, &machine, opts);
    defer w.deinit();
    w.watch();
    machine.fault = fault;
    var struck = false;
    for (scenario) |action| {
        w.run(action) catch break;
        struck = struck or machine.fault == null;
    }
    struck = struck or machine.fault == null;
    w.finish(end);
    if (w.violation == null) machine.expectNoLeaks() catch |err| w.fail(.descriptors_closed, "{t} at the end", .{err});
    add(stats, &w.stats);
    stats.runs += 1;
    if (fault != null) {
        if (!struck) return error.FaultNotStruck;
        stats.faults_struck += 1;
    }
    return w.violation;
}

/// The calls the process makes in the scripted history with no fault: its own, none of those
/// the harness makes to check what it left.
pub fn cleanCalls(gpa: Allocator, opts: Options) !u64 {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = try .init(gpa, &machine, opts);
    defer w.deinit();
    w.watch();
    // A violation stops the history; it is said below, by its property.
    for (scenario) |action| w.run(action) catch break;
    if (w.violation) |v| {
        std.debug.print("the history with no fault breaks {t}: {s}\n", .{ v.property, v.text() });
        return error.TestUnexpectedResult;
    }
    return machine.calls - w.harness_calls;
}

/// Runs the scripted history once for every `stride`-th call the process makes and every effect,
/// the fault on that call; after the history, the machine stops again as each kind of crash, or
/// cleanly. Every fault must strike its call.
pub fn sweep(gpa: Allocator, opts: Options, stride: u64, stats: *Stats) !?Violation {
    const total = try cleanCalls(gpa, opts);
    const ends = [_]?sim_sys.Crash{ null, .lose_all, .keep_first, .zero_fill, .out_of_order };
    var k: u64 = 1;
    var turn: usize = 0;
    while (k <= total) : (k += stride) {
        for (std.enums.values(sim_sys.Effect)) |effect| {
            var o = opts;
            o.seed = opts.seed *% 7919 +% k;
            const end = ends[turn % ends.len];
            turn += 1;
            const found = runScenario(gpa, o, .{ .at = k, .effect = effect }, end, stats) catch |err| {
                std.debug.print("call {d} of {d}, {t}: {t}\n", .{ k, total, effect, err });
                return err;
            };
            if (found) |v| {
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

/// A call of a kind the world's seed picks: every kind of mutating call the protocol has. A call
/// added to the protocol does not compile until it is given one here.
fn randomCall(w: *World) ?api.MutationCall {
    const r = w.rng.random();
    return switch (randomTag(api.MutationCall, r)) {
        .computers => switch (randomTag(api.ComputersMutation, r)) {
            .setup => if (r.boolean()) script.setupMain(w) else script.setupSecretName(w),
            .start => random.ofAny(w, .start),
            .stop => random.ofAny(w, .stop),
            .pause => random.ofAny(w, .pause),
            .@"resume" => random.ofAny(w, .@"resume"),
            .drop => script.dropFork(w),
        },
        .network => switch (randomTag(api.NetworkMutation, r)) {
            .set_mode => random.setMode(w),
            .allow_host => if (r.boolean()) script.allowHost(w) else script.allowSecretHost(w),
            .revoke_host => if (r.boolean()) random.revokeHost(w) else script.revokeSecretHost(w),
        },
        .secrets => switch (randomTag(api.SecretsMutation, r)) {
            .add => switch (r.uintLessThan(u8, 5)) {
                0 => script.addFirst(w),
                1 => script.addSecond(w),
                2 => script.addSecretInHost(w),
                3 => script.addNamedByOwnBase64(w),
                else => script.addNamedLikeSecond(w),
            },
            .attach => script.attachFirst(w),
            .detach => script.detachFirst(w),
            .delete => script.deleteSecond(w),
        },
        .checkpoints => switch (randomTag(api.CheckpointsMutation, r)) {
            .create => switch (r.uintLessThan(u8, 3)) {
                0 => script.checkpointFirst(w),
                1 => script.checkpointPlain(w),
                else => script.checkpointSecretLabel(w),
            },
            .restore => script.restoreFirst(w),
            .fork => if (r.boolean()) script.forkSecond(w) else script.forkSecretName(w),
        },
        .links => switch (randomTag(api.LinksMutation, r)) {
            .approve => script.approveLink(w),
            .deny => random.denyLink(w),
        },
        .ports => switch (randomTag(api.PortsMutation, r)) {
            .open => script.openPort(w),
            .close => script.closePort(w),
        },
    };
}

/// A call of a kind the world's seed picks, as `randomCall`, but none that adds a secret: with no
/// secret, no text holds a value, and a stop that empties the vault changes nothing.
fn plainCall(w: *World) ?api.MutationCall {
    const r = w.rng.random();
    return switch (randomTag(api.MutationCall, r)) {
        .computers => switch (randomTag(api.ComputersMutation, r)) {
            .setup => script.setupMain(w),
            .start => random.ofAny(w, .start),
            .stop => random.ofAny(w, .stop),
            .pause => random.ofAny(w, .pause),
            .@"resume" => random.ofAny(w, .@"resume"),
            .drop => script.dropFork(w),
        },
        .network => switch (randomTag(api.NetworkMutation, r)) {
            .set_mode => random.setMode(w),
            .allow_host => script.allowHost(w),
            .revoke_host => random.revokeHost(w),
        },
        .secrets => null,
        .checkpoints => switch (randomTag(api.CheckpointsMutation, r)) {
            .create => if (r.boolean()) script.checkpointFirst(w) else script.checkpointPlain(w),
            .restore => script.restoreFirst(w),
            .fork => script.forkSecond(w),
        },
        .links => switch (randomTag(api.LinksMutation, r)) {
            .approve => script.approveLink(w),
            .deny => random.denyLink(w),
        },
        .ports => switch (randomTag(api.PortsMutation, r)) {
            .open => if (r.boolean()) script.openPort(w) else script.openSecondPort(w),
            .close => script.closePort(w),
        },
    };
}

fn randomTag(comptime U: type, r: std.Random) std.meta.Tag(U) {
    const tags = comptime std.enums.values(std.meta.Tag(U));
    return tags[r.uintLessThan(usize, tags.len)];
}

const random = struct {
    fn anyComputer(w: *World) ?api.ComputerId {
        const st = w.proc.?.state();
        if (st.computers.len == 0) return null;
        return st.computers.items[w.rng.random().uintLessThan(usize, st.computers.len)].id;
    }
    fn ofAny(w: *World, comptime kind: std.meta.Tag(api.ComputersMutation)) ?api.MutationCall {
        const ref: api.ComputerRef = .{ .computer = anyComputer(w) orelse return null };
        return .{ .computers = @unionInit(api.ComputersMutation, @tagName(kind), ref) };
    }
    fn revokeHost(w: *World) ?api.MutationCall {
        return .{ .network = .{ .revoke_host = .{ .computer = anyComputer(w) orelse return null, .host = text(api.Host, "pypi.org") } } };
    }
    fn setMode(w: *World) ?api.MutationCall {
        const modes = comptime std.enums.values(api.NetworkMode);
        return .{ .network = .{ .set_mode = .{ .computer = anyComputer(w) orelse return null, .mode = modes[w.rng.random().uintLessThan(usize, modes.len)] } } };
    }
    fn denyLink(w: *World) ?api.MutationCall {
        const st = w.proc.?.state();
        for (st.links.constSlice()) |*link| return .{ .links = .{ .deny = .{ .link = link.id } } };
        return null;
    }
};

/// A random history of `steps` actions: calls of every kind, driver results that fail, the
/// clocks moving and the wall clock jumping, saves, crashes of every kind, and faults of every
/// effect on calls a few ahead.
pub fn runRandom(gpa: Allocator, opts: Options, steps: u64, stats: *Stats) !?Violation {
    var machine: SimSys = .init(gpa, .{ .seed = opts.seed });
    defer machine.deinit();
    var w: World = try .init(gpa, &machine, opts);
    defer w.deinit();
    w.watch();
    var prng: std.Random.DefaultPrng = .init(opts.seed);
    const r = prng.random();
    var i: u64 = 0;
    while (i < steps and w.violation == null) : (i += 1) {
        const roll = r.uintLessThan(u16, 1000);
        const action: Action = if (roll < 550)
            .{ .call = randomCall }
        else if (roll < 780)
            .{ .drive = .{ .fail_percent = 20 } }
        else if (roll < 810)
            .link_requested
        else if (roll < 820)
            .link_requested_escaped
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
                const effects = comptime std.enums.values(sim_sys.Effect);
                machine.fault = .{ .at = machine.calls + 1 + r.uintLessThan(u64, 40), .effect = effects[r.uintLessThan(usize, effects.len)] };
            } else if (w.proc != null) {
                const crashes = comptime std.enums.values(sim_sys.Crash);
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

/// `value` as a URL's query holds it: every byte but a letter, a digit, `-`, `.`, `_` and `~` as
/// `%` and two uppercase hex digits.
fn percentEncode(value: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.writeByte(c);
        } else {
            try out.print("%{X:0>2}", .{c});
        }
    }
}

/// Every form of `value` the vault looks for: as it is, as JSON writes it in a string, in
/// base64, standard and URL-safe, with padding and without, and percent-encoded.
fn forms(gpa: Allocator, value: []const u8) ![]const []u8 {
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
    var pw: std.Io.Writer.Allocating = .init(gpa);
    defer pw.deinit();
    try percentEncode(value, &pw.writer);
    try out.append(gpa, try gpa.dupe(u8, pw.written()));
    return out.toOwnedSlice(gpa);
}

fn freeForms(gpa: Allocator, fs: []const []u8) void {
    for (fs) |f| gpa.free(f);
    gpa.free(fs);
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

/// Fails unless no form of any of `values` is in any byte the machine keeps, in a file or in a
/// file removed.
fn checkNoSecret(gpa: Allocator, machine: *const SimSys, values: []const Values, stats: *Stats) !?Violation {
    var needles: std.ArrayList([]const u8) = .empty;
    defer needles.deinit(gpa);
    var made: std.ArrayList([]const []u8) = .empty;
    defer {
        for (made.items) |f| freeForms(gpa, f);
        made.deinit(gpa);
    }
    for (values) |v| for ([_][]const u8{ v.first, v.second }) |value| {
        const fs = try forms(gpa, value);
        made.append(gpa, fs) catch |err| {
            freeForms(gpa, fs);
            return err;
        };
        for (fs) |f| try needles.append(gpa, f);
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
/// ever written and the record is the same byte for byte. Every write of both runs is searched;
/// what the machine keeps at the end is searched for every value after the scripted history,
/// where no secret is deleted before its value is seen. A random history may delete a secret
/// and then see its value, which is no secret then.
pub fn differential(gpa: Allocator, seed: u64, steps: ?u64, planted: Planted, stats: *Stats) !?Violation {
    var machines: [2]SimSys = .{ .init(gpa, .{ .seed = seed }), .init(gpa, .{ .seed = seed }) };
    defer for (&machines) |*m| m.deinit();
    const runs = [2]Values{ values_a, values_b };
    for (&machines, runs) |*machine, values| {
        var w: World = try .init(gpa, machine, .{ .seed = seed, .values = values, .planted = planted });
        defer w.deinit();
        w.watch();
        if (steps) |n| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            var i: u64 = 0;
            while (i < n and w.violation == null) : (i += 1) {
                const action: Action = switch (r.uintLessThan(u8, 10)) {
                    0...5 => .{ .call = randomCall },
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
    if (steps == null) {
        if (try checkNoSecret(gpa, &machines[0], &runs, stats)) |v| return v;
        if (try checkNoSecret(gpa, &machines[1], &runs, stats)) |v| return v;
    }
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

// ---------------------------------------------------------------------------------------------
// Stops: the record the same whether the engine stopped before an input's lines or not
// ---------------------------------------------------------------------------------------------

/// Runs one history twice: as it is, then with the engine stopped, as by a crash, between the
/// slot of every input and its record lines. Once each stop's next start caught the record up,
/// every scope of the second run holds the lines of the first, in the same order, but for their
/// times and the hashes that chain them. The history is the scripted one of stops, which must
/// write a line of each of `stop_kinds`, or `steps` random actions, which make no call that adds
/// a secret; in those the driver answers some effects and leaves others under way. With the tiny
/// limits the ring turns over in either, so some operations end after the events that started
/// them left it; with the default ones it does not, and `runtime.zig` tests that case alone.
pub fn stopsDifferential(gpa: Allocator, seed: u64, steps: ?u64, planted: Planted, stats: *Stats) !?Violation {
    var machines: [2]SimSys = .{ .init(gpa, .{ .seed = seed }), .init(gpa, .{ .seed = seed }) };
    defer for (&machines) |*m| m.deinit();
    for (&machines, [2]bool{ false, true }) |*machine, stops| {
        var w: World = try .init(gpa, machine, .{ .seed = seed, .planted = planted, .stop_before_lines = stops, .keyed_answers = true });
        defer w.deinit();
        w.watch();
        if (steps) |n| {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            var i: u64 = 0;
            while (i < n and w.violation == null) : (i += 1) {
                const roll = r.uintLessThan(u8, 100);
                const action: Action = if (roll < 55)
                    .{ .call = plainCall }
                else if (roll < 80)
                    .{ .drive = .{ .fail_percent = 20, .answer_percent = 40 } }
                else if (roll < 88)
                    .link_requested_plain
                else if (roll < 92)
                    .port_finished
                else
                    .{ .tick = r.uintLessThan(u64, 120 * std.time.ns_per_s) };
                w.run(action) catch break;
            }
        } else for (stop_scenario) |action| w.run(action) catch break;
        w.finish(null);
        add(stats, &w.stats);
        stats.runs += 1;
        if (w.violation) |v| return v;
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const clean = try recordByScope(arena, &machines[0]);
    const stopped = try recordByScope(arena, &machines[1]);
    var v: Violation = .{ .property = .record_independent_of_stops, .step = 0 };
    if (clean.len == 0) {
        const written = std.fmt.bufPrint(&v.detail, "no record to compare", .{}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    }
    var kinds_written: [stop_kinds.len]u64 = @splat(0);
    for (0..@max(clean.len, stopped.len)) |i| {
        const a: ?ScopeLines = if (i < clean.len) clean[i] else null;
        const b: ?ScopeLines = if (i < stopped.len) stopped[i] else null;
        if (a == null or b == null or !std.mem.eql(u8, a.?.name, b.?.name)) {
            const written = std.fmt.bufPrint(&v.detail, "the record holds other scopes: {s} and {s}", .{ if (a) |x| x.name else "none", if (b) |x| x.name else "none" }) catch v.detail[0..];
            v.detail_len = written.len;
            return v;
        }
        const la = a.?.lines;
        const lb = b.?.lines;
        for (0..@max(la.len, lb.len)) |j| {
            const x: []const u8 = if (j < la.len) la[j] else "none";
            const y: []const u8 = if (j < lb.len) lb[j] else "none";
            if (!std.mem.eql(u8, x, y)) {
                // From a little before the first byte that differs.
                const at = (std.mem.indexOfDiff(u8, x, y) orelse 0) -| 16;
                const name = a.?.name[std.mem.indexOfScalar(u8, a.?.name, '/').? + 1 ..];
                const written = std.fmt.bufPrint(&v.detail, "{s}, line {d}: ...{s} | after stops: ...{s}", .{ name, j + 1, x[at..@min(x.len, at + 56)], y[at..@min(y.len, at + 56)] }) catch v.detail[0..];
                v.detail_len = written.len;
                return v;
            }
            stats.lines_compared += 1;
            inline for (stop_kinds, &kinds_written) |kind, *n| {
                n.* += @intFromBool(std.mem.indexOf(u8, x, "\"is\":\"fact\",\"kind\":\"" ++ kind ++ "\"") != null);
            }
        }
    }
    if (steps == null) for (stop_kinds, kinds_written) |kind, n| {
        if (n > 0) continue;
        const written = std.fmt.bufPrint(&v.detail, "the scripted history of stops wrote no {s} line to compare", .{kind}) catch v.detail[0..];
        v.detail_len = written.len;
        return v;
    };
    return null;
}

/// The events the scripted history of stops must write lines of: those whose lines a catch-up
/// once wrote from what the process held rather than from the event alone.
const stop_kinds = [_][]const u8{ "computer_checkpoint", "operation_finished", "link_resolved", "port_state", "port_closed" };

/// The lines of one scope of the record, each without its time and the hash of the line before.
const ScopeLines = struct { name: []const u8, lines: []const []const u8 };

/// Every scope of every history of the record on `machine`, by path, each with its lines.
fn recordByScope(arena: Allocator, machine: *SimSys) ![]ScopeLines {
    const ops = machine.ops();
    var out: std.ArrayList(ScopeLines) = .empty;
    const histories = try ops.listDir(arena, data_path ++ "/record");
    std.mem.sort([]u8, histories, {}, lessThan);
    for (histories) |h| {
        var hbuf: sys.PathBuf = undefined;
        const hdir = try sys.pathZ(&hbuf, "{s}/record/{s}", .{ data_path, h });
        const scopes = try ops.listDir(arena, hdir);
        std.mem.sort([]u8, scopes, {}, lessThan);
        for (scopes) |name| {
            const computer: u64 = if (std.mem.eql(u8, name, "engine")) 0 else loop.recording.computerOfScope(name) orelse continue;
            var sbuf: sys.PathBuf = undefined;
            const dir = try sys.pathZ(&sbuf, "{s}/{s}", .{ hdir, name });
            var stored: std.ArrayList(u8) = .empty;
            _ = try recorder.queryWithSys(arena, &ops, dir, computer, .{}, &stored);
            var lines: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, stored.items, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
                _ = parsed.object.orderedRemove("time");
                _ = parsed.object.orderedRemove("prev");
                var aw: std.Io.Writer.Allocating = .init(arena);
                try std.json.Stringify.value(parsed, .{}, &aw.writer);
                try lines.append(arena, aw.written());
            }
            try out.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{s}/{s}", .{ h, name }), .lines = lines.items });
        }
    }
    return out.items;
}

fn lessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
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

/// Runs the history that shows the fault planted for `property` caught.
pub fn runPlanted(gpa: Allocator, property: Property, stats: *Stats) !?Violation {
    const planted = plants.get(property);
    return switch (planted) {
        .label_from_value => differential(gpa, 1, null, planted, stats),
        .unlabelled_catch_up => stopsDifferential(gpa, 1, null, planted, stats),
        // A descriptor left open shows when the process stops without a crash.
        .descriptor_leaked => runScenario(gpa, .{ .seed = 1, .planted = planted }, null, null, stats),
        .none, .layout_damaged, .write_refused, .state_broken, .nothing_flushed, .input_not_recorded, .record_damaged, .vault_not_told => runScenario(gpa, .{ .seed = 1, .planted = planted }, null, .lose_all, stats),
    };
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
        if (try stopsDifferential(gpa, seed, steps / 4, .none, &stats)) |v| {
            std.debug.print("seed {d}, stops before the record's lines: {t}: {s}\n", .{ seed, v.property, v.text() });
            failed = true;
        }
    }
    if (!failed) {
        if (try differential(gpa, first, null, .none, &stats)) |v| {
            std.debug.print("the scripted history, the secret's value changed: {t}: {s}\n", .{ v.property, v.text() });
            failed = true;
        }
        if (try stopsDifferential(gpa, first, null, .none, &stats)) |v| {
            std.debug.print("the scripted history of stops: {t}: {s}\n", .{ v.property, v.text() });
            failed = true;
        }
    }
    std.debug.print("loop-sim: {d} runs, {d} faults struck, {d} actions, {d} inputs acknowledged, {d} starts, {d} stops by a fault, {d} crashes, {d} warm restarts, {d} saves, {d} segments rotated, {d} scopes verified, {d} calls refused, {d} values redacted, {d} wall jumps, {d} record files compared, {d} bytes scanned for secrets, {d} stops before lines ({d} of registers, {d} of programs' words, {d} of ticks that expired a link), {d} lines compared after them\n", .{
        stats.runs,            stats.faults_struck,      stats.actions,               stats.inputs_acked,             stats.starts,
        stats.stops_by_fault,  stats.crashes,            stats.warm_restarts,         stats.saves,                    stats.segments_rotated,
        stats.scopes_verified, stats.calls_refused,      stats.secrets_redacted,      stats.wall_jumps,               stats.files_compared,
        stats.bytes_scanned,   stats.stops_before_lines, stats.stops_before_register, stats.stops_before_observation, stats.stops_before_expiry,
        stats.lines_compared,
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
    try testing.expect(stats.wall_jumps > 0);
    try testing.expect(stats.bytes_scanned > 0);
    // Refused: a secret's value in its own host, in another secret's name, in a label, in a
    // fork's and a computer's name, and in a host allowed and a host revoked.
    try testing.expect(stats.calls_refused >= 7);
}

test "the secrets' values differ in length, need JSON's escapes, and differ in base64's two alphabets" {
    for ([_]Values{ values_a, values_b }) |v| {
        try testing.expect(input.validComputerName(v.second));
        try testing.expect(std.mem.indexOfAny(u8, v.first, "\"\\") != null);
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        try testing.expect(!std.mem.eql(u8, std.base64.standard.Encoder.encode(&a, v.first), std.base64.url_safe.Encoder.encode(&b, v.first)));
        try testing.expectEqualStrings(v.first[v.first.len - v.overlap ..], v.second[0..v.overlap]);
    }
    try testing.expect(values_a.first.len != values_b.first.len and values_a.second.len != values_b.second.len);
}

test "a failure or a crash at every seventh call loses no acknowledged input, and the record reads" {
    var stats: Stats = .{};
    try expectNone(try sweep(testing.allocator, .{ .seed = 3 }, 7, &stats));
    try testing.expect(stats.crashes > 0 and stats.warm_restarts > 0);
    try testing.expectEqual(stats.runs, stats.faults_struck);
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

test "a stop between an input's slot and its lines changes no line of the record but its time" {
    var stats: Stats = .{};
    try expectNone(try stopsDifferential(testing.allocator, 1, null, .none, &stats));
    const scripted = stats.stops_before_lines;
    try testing.expect(scripted >= 10);
    for ([_]u64{ 1, 2, 3 }) |seed| try expectNone(try stopsDifferential(testing.allocator, seed, 400, .none, &stats));
    try testing.expect(stats.stops_before_lines > scripted and stats.lines_compared > 200);
}

test "the run with stops stops before the lines of every kind of input, a tick that expires a link among them" {
    var stats: Stats = .{};
    try expectNone(try stopsDifferential(testing.allocator, 1, null, .none, &stats));
    if (stats.stops_before_register == 0 or stats.stops_before_observation < 2 or stats.stops_before_expiry == 0) {
        std.debug.print("stops before the lines of {d} registers, {d} programs' words and {d} ticks that expired a link\n", .{ stats.stops_before_register, stats.stops_before_observation, stats.stops_before_expiry });
        return error.TestUnexpectedResult;
    }
}

test "every check catches the fault planted for it, and no other check does first" {
    for (std.enums.values(Property)) |property| {
        var stats: Stats = .{};
        const v = (try runPlanted(testing.allocator, property, &stats)) orelse {
            std.debug.print("{t}: the fault planted for it was not caught\n", .{property});
            return error.TestUnexpectedResult;
        };
        if (v.property != property) {
            std.debug.print("{t}: the fault planted for it was caught by {t}: {s}\n", .{ property, v.property, v.text() });
            return error.TestUnexpectedResult;
        }
    }
}

test "after a restart the vault is empty: a URL with a value it was given before goes in as it came" {
    // Before the restart, every form of both values is taken out of the URL. After it, the
    // vault holds no value until one is given again: the same URL enters the state as it came,
    // and is written so. This is the boundary `secret-values` draws, and the check of writes
    // holds the process to the values it was given since it started, so it reports nothing.
    var machine: SimSys = .init(testing.allocator, .{ .seed = 1 });
    defer machine.deinit();
    var w: World = try .init(testing.allocator, &machine, .{ .seed = 1 });
    defer w.deinit();
    w.watch();
    for ([_]Action{ .register, .{ .call = script.setupMain }, .{ .drive = .{} }, .{ .call = script.addFirst }, .{ .call = script.addSecond }, .link_requested }) |a| try w.run(a);
    try expectNone(w.violation);
    {
        const st = w.proc.?.state();
        try testing.expectEqual(@as(usize, 1), st.links.len);
        for (w.forms) |fs| for (fs) |f| try testing.expect(std.mem.indexOf(u8, st.links.items[0].url.slice(), f) == null);
        try testing.expectEqual(@as(usize, 2), w.proc.?.vault.count());
    }
    w.crash(.lose_all);
    try w.run(.link_requested);
    try expectNone(w.violation);
    const st = w.proc.?.state();
    try testing.expectEqual(@as(usize, 0), w.proc.?.vault.count());
    try testing.expectEqual(@as(usize, 2), st.links.len);
    try testing.expect(std.mem.indexOf(u8, st.links.items[1].url.slice(), values_a.first) != null);
    try testing.expect(std.mem.indexOf(u8, st.links.items[1].url.slice(), values_a.second) != null);
}
