//! The engine's durable state: two saved states written in turn, and a log of the inputs since
//! the last save, one slot of `limits.log_slot_size` bytes each (`formats-carry-versions`).
//!
//! An input that changed the state is written to its slot and flushed before anything it
//! produced leaves the engine. Every `save_every` slots the whole state is saved to the older of
//! the two files and flushed; writing then starts again at the log's first slot, over the slots
//! of the saves before, as the codec's replay expects.
//!
//! A save is written whole to `engine/state.tmp`, flushed, renamed over the older file and the
//! directory flushed: a stop at any point leaves the older file as it was, or the new one whole,
//! so a stop during the first save of a new data directory leaves no save at all, never a
//! damaged one.
//!
//! On start the log is written again whole under a new entry, the newer valid save is read and
//! the slots written after it are replayed; a torn last slot is dropped, since nothing it produced
//! left the engine. Then the state is saved anew: a start cannot tell what it read from the disk
//! from what it read from the system's cache, which a flush that failed may have kept there and
//! never written. A save found damaged while slots written after it remain, or a save with no log
//! beside it, stops the engine with a named failure, never a state that silently forgot inputs.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const datadir = @import("datadir.zig");

const core = engine.core;
const codec = core.codec;
const limits = core.limits;
const sys = io.sys;

const slot_size = limits.log_slot_size;

pub const OpenError = datadir.StartError || error{ OutOfMemory, LogDamaged, CountersExhausted, ClockFailed };

const Which = enum { a, b };

fn fileName(w: Which) []const u8 {
    return switch (w) {
        .a => "engine/state.a",
        .b => "engine/state.b",
    };
}

/// Where a save is written before it is renamed into place.
const tmp_name = "engine/state.tmp";

fn other(w: Which) Which {
    return switch (w) {
        .a => .b,
        .b => .a,
    };
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    dir: *const datadir.DataDir,
    /// The machine the data directory was opened on: every call of the store goes through it.
    ops: *const sys.Sys,
    /// The state as of the last flushed input. The engine applies inputs to it in place.
    state: *core.State,
    save: u64,
    /// Slots written since the last save.
    slots: u64,
    log_fd: sys.Fd,
    newest: Which,
    save_every: u32,
    state_buf: []u8,
    slot_buf: *[slot_size]u8,
    /// True when the store allocated `state` and `state_buf` itself and owns freeing them.
    owns_buffers: bool = true,
    /// What the start found, for the engine's status.
    replayed: usize = 0,
    /// The wall time of the last input replayed, or of the start when none was: the time the
    /// record gives events it writes again after a stop.
    last_wall_ns: i64 = 0,
    dropped_torn_tail: bool = false,

    /// Caller-owned `state` and `state_buf` (`state_buf.len == codec.state_size_max`), for
    /// simulators and tests that reopen the store thousands of times without repeatedly mapping
    /// and unmapping multi-megabyte buffers. Reused `state` and `state_buf` are poisoned with
    /// `0xAA` on open so un-decoded fields still fail recovery checks as they would on fresh
    /// safe-mode memory.
    pub const Buffers = struct {
        state: *core.State,
        state_buf: []u8,
    };

    pub fn open(gpa: std.mem.Allocator, dir: *const datadir.DataDir, save_every: u32) OpenError!Store {
        return openWithBuffers(gpa, dir, save_every, null);
    }

    pub fn openWithBuffers(gpa: std.mem.Allocator, dir: *const datadir.DataDir, save_every: u32, buffers: ?Buffers) OpenError!Store {
        const owns_buffers = buffers == null;
        const state = if (buffers) |b| b.state else try gpa.create(core.State);
        errdefer if (owns_buffers) gpa.destroy(state);
        const state_buf = if (buffers) |b| b.state_buf else try gpa.alloc(u8, codec.state_size_max);
        errdefer if (owns_buffers) gpa.free(state_buf);
        std.debug.assert(state_buf.len == codec.state_size_max);
        if (!owns_buffers) {
            @memset(std.mem.asBytes(state), 0xAA);
            @memset(state_buf, 0xAA);
        }
        const slot_buf = try gpa.create([slot_size]u8);
        errdefer gpa.destroy(slot_buf);

        const ops = dir.ops;
        var buf: sys.PathBuf = undefined;
        const log_path = try dir.sub(&buf, "engine/log");
        const log_found = if (ops.stat(log_path)) |_| true else |err| switch (err) {
            error.NotFound => false,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        // The log's entry is flushed before the first save is written: a save with no log
        // beside it is a log taken away, with the inputs in it, never a new data directory.
        if (!log_found) for ([_]Which{ .a, .b }) |w| {
            var save_buf: sys.PathBuf = undefined;
            if (ops.stat(try dir.sub(&save_buf, fileName(w)))) |_| return error.LogDamaged else |err| switch (err) {
                error.NotFound => {},
                error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
                error.NameTooLong => return error.NameTooLong,
            }
        };
        // A save cut short by a stop is never read: its file goes before anything is read.
        var tmp_buf: sys.PathBuf = undefined;
        try ops.unlink(try dir.sub(&tmp_buf, tmp_name));
        // What a run before this one wrote and did not flush (a slot of the log, the log's entry,
        // a save renamed into place) reads from the system's cache as if it were durable; what a
        // flush that failed dropped (`fail_dropping`) reads so too, and no later flush makes it
        // durable. So the start trusts none of it: the log is written again whole, under a new
        // entry, and flushed with the engine's directory before anything is read from it; once
        // the state is loaded it is saved anew. Nothing served from what was found, or
        // acknowledged after it, goes in a crash.
        const log_bytes = try readLog(gpa, ops, log_path, log_found);
        defer gpa.free(log_bytes);
        var engine_buf: sys.PathBuf = undefined;
        ops.writeFileAtomic(try dir.sub(&engine_buf, "engine"), "log", log_bytes) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        const log_fd = ops.open(log_path, .read_write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        errdefer ops.close(log_fd);
        try datadir.checkPrivateFileWithSys(ops, log_fd);

        var store: Store = .{
            .gpa = gpa,
            .dir = dir,
            .ops = ops,
            .state = state,
            .save = 0,
            .slots = 0,
            .log_fd = log_fd,
            .newest = .a,
            .save_every = save_every,
            .state_buf = state_buf,
            .slot_buf = slot_buf,
            .owns_buffers = owns_buffers,
        };
        switch (try store.load(log_bytes)) {
            // A new state was saved already.
            .fresh => {},
            .loaded => store.saveNow() catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
            },
        }
        return store;
    }

    /// The log's bytes as they read, empty when there is none. It must be this user's alone.
    fn readLog(gpa: std.mem.Allocator, ops: *const sys.Sys, log_path: [:0]const u8, found: bool) OpenError![]u8 {
        if (!found) return gpa.alloc(u8, 0);
        const fd = ops.open(log_path, .read) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        defer ops.close(fd);
        try datadir.checkPrivateFileWithSys(ops, fd);
        const info = ops.fstat(fd) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        const bytes = try gpa.alloc(u8, @intCast(info.size));
        errdefer gpa.free(bytes);
        const n = ops.preadFull(fd, bytes, 0) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        if (n != bytes.len) return error.ReadFailed;
        return bytes;
    }

    pub fn deinit(self: *Store) void {
        self.ops.close(self.log_fd);
        self.gpa.destroy(self.slot_buf);
        if (self.owns_buffers) {
            self.gpa.free(self.state_buf);
            self.gpa.destroy(self.state);
        }
    }

    const Found = union(enum) {
        missing,
        damaged,
        valid: struct { save: u64, bytes: []u8 },
    };

    fn readSaved(self: *Store, w: Which, scratch: *core.State) OpenError!Found {
        var buf: sys.PathBuf = undefined;
        const p = try self.dir.sub(&buf, fileName(w));
        const bytes = self.ops.readFileAlloc(self.gpa, p, codec.state_size_max) catch |err| switch (err) {
            error.NotFound => return .missing,
            error.TooLarge => return .damaged,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.ReadFailed => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const info = self.ops.stat(p) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => {
                self.gpa.free(bytes);
                return error.ReadFailed;
            },
            error.NameTooLong => {
                self.gpa.free(bytes);
                return error.NameTooLong;
            },
        };
        if (info.uid != self.ops.geteuid() or info.sharedWithOthers()) {
            self.gpa.free(bytes);
            return error.InsecurePermissions;
        }
        const saved = codec.decodeState(bytes, scratch) catch |err| switch (err) {
            error.StateDamaged => {
                self.gpa.free(bytes);
                return .damaged;
            },
            error.VersionUnsupported => {
                self.gpa.free(bytes);
                return error.VersionUnsupported;
            },
        };
        return .{ .valid = .{ .save = saved.save, .bytes = bytes } };
    }

    const Loaded = enum { fresh, loaded };

    fn load(self: *Store, log: []const u8) OpenError!Loaded {
        // `self.state` is not yet live: validate each saved file into it before replaying the
        // chosen one into `self.state` below.
        const a = try self.readSaved(.a, self.state);
        defer switch (a) {
            .valid => |v| self.gpa.free(v.bytes),
            .missing, .damaged => {},
        };
        const b = try self.readSaved(.b, self.state);
        defer switch (b) {
            .valid => |v| self.gpa.free(v.bytes),
            .missing, .damaged => {},
        };

        const chosen: struct { which: Which, save: u64, bytes: []const u8 } = switch (a) {
            .valid => |va| switch (b) {
                .valid => |vb| if (vb.save > va.save)
                    .{ .which = .b, .save = vb.save, .bytes = vb.bytes }
                else
                    .{ .which = .a, .save = va.save, .bytes = va.bytes },
                .missing, .damaged => .{ .which = .a, .save = va.save, .bytes = va.bytes },
            },
            .missing => switch (b) {
                .valid => |vb| .{ .which = .b, .save = vb.save, .bytes = vb.bytes },
                .missing => {
                    // A log with no saved state is a state that was lost.
                    if (log.len != 0) return error.StateDamaged;
                    try self.fresh();
                    return .fresh;
                },
                .damaged => return error.StateDamaged,
            },
            .damaged => switch (b) {
                .valid => |vb| .{ .which = .b, .save = vb.save, .bytes = vb.bytes },
                .missing, .damaged => return error.StateDamaged,
            },
        };

        const count = (log.len + slot_size - 1) / slot_size;
        const slices = try self.gpa.alloc([]const u8, count);
        defer self.gpa.free(slices);
        for (slices, 0..) |*s, i| s.* = log[i * slot_size .. @min(log.len, (i + 1) * slot_size)];

        const result = codec.replay(.none, self.state, chosen.bytes, slices) catch |err| switch (err) {
            error.StateDamaged => return error.StateDamaged,
            error.LogDamaged => return error.LogDamaged,
            error.VersionUnsupported => return error.VersionUnsupported,
            error.CountersExhausted => return error.CountersExhausted,
        };
        self.save = chosen.save;
        self.newest = chosen.which;
        self.slots = result.applied;
        self.replayed = result.applied;
        self.dropped_torn_tail = result.dropped_torn_tail;
        self.last_wall_ns = try self.ops.wallNs();
        if (result.applied > 0) {
            if (codec.decodeSlotHeader(slices[result.applied - 1])) |slot| {
                self.last_wall_ns = slot.wall_ns;
            } else |err| switch (err) {
                // Replay read this slot whole.
                error.Torn, error.LogDamaged, error.VersionUnsupported => {},
            }
        }
        return .loaded;
    }

    fn fresh(self: *Store) OpenError!void {
        self.last_wall_ns = try self.ops.wallNs();
        var id: [16]u8 = undefined;
        try self.ops.randomBytes(&id);
        self.state.init(@fromBackingInt(std.mem.readInt(u128, &id, .little)));
        // The first save is written to `a`: `newest` names `b` so that the save goes to `a`.
        self.newest = .b;
        self.save = 0;
        try self.saveNow();
    }

    /// Writes the input `body`, which `apply` just carried out, to its slot, and flushes it.
    /// Returns the wall time the slot holds. A clock that cannot be read fails the write: a slot
    /// never holds a made-up time.
    pub fn append(self: *Store, body: *const core.input.Body) error{WriteFailed}!i64 {
        const wall_ns = self.ops.wallNs() catch |err| switch (err) {
            error.ClockFailed => return error.WriteFailed,
        };
        const awake_ns = self.ops.awakeNs() catch |err| switch (err) {
            error.ClockFailed => return error.WriteFailed,
        };
        const slot: codec.Slot = .{
            .input = self.state.last_input,
            .save = self.save,
            .history = self.state.history,
            .wall_ns = wall_ns,
            .awake_ns = awake_ns,
        };
        const written = codec.encodeSlot(slot, body, self.slot_buf) catch |err| switch (err) {
            // A slot holds the largest input: the codec checks it when compiling.
            error.NoSpace => return error.WriteFailed,
        };
        @memset(self.slot_buf[written.len..], 0);
        try self.ops.pwriteAll(self.log_fd, self.slot_buf, self.slots * slot_size);
        try self.ops.flush(self.log_fd);
        self.slots += 1;
        return wall_ns;
    }

    pub fn saveIfDue(self: *Store) error{WriteFailed}!void {
        if (self.slots >= self.save_every) try self.saveNow();
    }

    /// Saves the whole state in place of the older file; the next slot is the log's first.
    pub fn saveNow(self: *Store) error{WriteFailed}!void {
        const ops = self.ops;
        const next = std.math.add(u64, self.save, 1) catch |err| switch (err) {
            error.Overflow => return error.WriteFailed,
        };
        const bytes = codec.encodeState(self.state, next, self.state_buf) catch |err| switch (err) {
            error.NoSpace => return error.WriteFailed,
        };
        const target = other(self.newest);
        var tmp_buf: sys.PathBuf = undefined;
        const tmp = self.dir.sub(&tmp_buf, tmp_name) catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        var dst_buf: sys.PathBuf = undefined;
        const dst = self.dir.sub(&dst_buf, fileName(target)) catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        var dir_buf: sys.PathBuf = undefined;
        const engine_dir = self.dir.sub(&dir_buf, "engine") catch |err| switch (err) {
            error.NameTooLong => return error.WriteFailed,
        };
        // A file left by a save that failed is written over: the name is fixed and the
        // directory is the engine's alone.
        const fd = ops.open(tmp, .write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.NameTooLong => return error.WriteFailed,
        };
        {
            defer ops.close(fd);
            try ops.writeAll(fd, bytes);
            try ops.flush(fd);
        }
        try ops.rename(tmp, dst);
        try ops.flushDir(engine_dir);
        self.save = next;
        self.newest = target;
        self.slots = 0;
    }
};

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;
const Effect = io.sim_sys.Effect;

test {
    _ = datadir;
}

/// Applies to `state` an input that always changes it, and returns it for the log.
fn register(alloc: std.mem.Allocator, state: *core.State) !core.input.Body {
    const body: core.input.Body = .{ .register = .{ .origin = .host } };
    const in = try core.input.fromLog(&body);
    const out = try alloc.create(core.Outputs);
    defer alloc.destroy(out);
    try core.apply(state, &in, out);
    try testing.expect(out.changed);
    return body;
}

/// The state a history reaches after its first `inputs` registers.
fn expectedDigestInto(alloc: std.mem.Allocator, state: *core.State, history: engine.api.HistoryId, inputs: u64) ![32]u8 {
    @memset(std.mem.asBytes(state), 0xAA);
    state.init(history);
    while (state.last_input < inputs) _ = try register(alloc, state);
    return engine.api.digest(core.State, state);
}

const History = struct {
    const inputs_total = 7;
    const save_every = 2;

    /// Inputs whose slot was flushed: what the engine may have acknowledged.
    committed: u64 = 0,
    /// The inputs the store held when a run last opened it: what the engine may have served.
    seen: u64 = 0,
    /// The inputs a run commits before it returns, as an engine the machine stops just after it
    /// acknowledged them, or just after it started for 0; every input when null.
    stop_after: ?u64 = null,

    /// Opens the data directory and its store, and writes inputs until `inputs_total` are in,
    /// saving every `save_every`, so that saves go to `a` and `b` in turn; then saves.
    fn runWith(h: *History, alloc: std.mem.Allocator, ops: *const sys.Sys, buffers: ?Store.Buffers) !void {
        var dir = try datadir.openWithSys(ops, "/data");
        defer dir.release();
        var store = try Store.openWithBuffers(alloc, &dir, save_every, buffers);
        defer store.deinit();
        h.seen = store.state.last_input;
        if (h.stop_after == 0) return;
        var made: u64 = 0;
        while (store.state.last_input < inputs_total) {
            const body = try register(alloc, store.state);
            _ = try store.append(&body);
            h.committed = store.state.last_input;
            made += 1;
            if (h.stop_after) |stop| if (made == stop) return;
            try store.saveIfDue();
        }
        try store.saveNow();
    }

    fn run(h: *History, ops: *const sys.Sys) !void {
        return h.runWith(testing.allocator, ops, null);
    }

    const Found = struct { inputs: u64, dropped_torn_tail: bool };

    /// Opens the store again and checks it holds every input committed or served, at most one
    /// more, and exactly the state those inputs make.
    fn checkWith(h: *const History, alloc: std.mem.Allocator, ops: *const sys.Sys, buffers: ?Store.Buffers, expect_state: ?*core.State) !Found {
        var dir = try datadir.openWithSys(ops, "/data");
        defer dir.release();
        var store = try Store.openWithBuffers(alloc, &dir, save_every, buffers);
        defer store.deinit();
        const n = store.state.last_input;
        if (n < h.committed or n < h.seen or n > h.committed + 1) {
            std.debug.print("committed {d}, seen {d}, found {d}\n", .{ h.committed, h.seen, n });
            return error.TestUnexpectedResult;
        }
        const owned = expect_state == null;
        const st = expect_state orelse try alloc.create(core.State);
        defer if (owned) alloc.destroy(st);
        const want = try expectedDigestInto(alloc, st, store.state.history, n);
        try testing.expectEqualSlices(u8, &want, &engine.api.digest(core.State, store.state));
        return .{ .inputs = n, .dropped_torn_tail = store.dropped_torn_tail };
    }

    fn check(h: *const History, ops: *const sys.Sys) !Found {
        return h.checkWith(testing.allocator, ops, null, null);
    }
};

/// What a sweep of every call found.
const Sweep = struct { runs: u64 = 0, struck: u64 = 0 };

/// The calls of a history run with no fault, all of them and by kind.
fn cleanRun() !struct { calls: u64, op_calls: std.EnumArray(io.sim_sys.Op, u64) } {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var h: History = .{};
    try h.run(&ops);
    try testing.expectEqual(@as(u64, History.inputs_total), h.committed);
    try sim.expectNoLeaks();
    return .{ .calls = sim.calls, .op_calls = sim.op_calls };
}

fn sweepOne(alloc: std.mem.Allocator, buffers: Store.Buffers, expect_state: *core.State, seed: u64, k: u64, effect: Effect) !bool {
    var sim: SimSys = .init(alloc, .{ .seed = seed *% 7919 +% k });
    defer sim.deinit();
    sim.fault = .{ .at = k, .effect = effect };
    const ops = sim.ops();
    var h: History = .{};
    if (h.runWith(alloc, &ops, buffers)) |_| {} else |err| switch (err) {
        error.WriteFailed, error.ReadFailed, error.ClockFailed => {},
        else => {
            std.debug.print("call {d} {t}: the run failed with {t}\n", .{ k, effect, err });
            return err;
        },
    }
    const struck = sim.struck;
    try testing.expectEqual(@as(usize, 0), sim.openFds());
    sim.restart();
    _ = h.checkWith(alloc, &ops, buffers, expect_state) catch |err| {
        std.debug.print("call {d} {t}: the store did not open again: {t}\n", .{ k, effect, err });
        return err;
    };
    // The store goes on from there to the end, and keeps all of it.
    try h.runWith(alloc, &ops, buffers);
    try testing.expectEqual(History.Found{ .inputs = History.inputs_total, .dropped_torn_tail = false }, try h.checkWith(alloc, &ops, buffers, expect_state));
    try sim.expectNoLeaks();
    return struck;
}

fn durableStartOne(alloc: std.mem.Allocator, buffers: Store.Buffers, expect_state: *core.State, k: u64, effect: Effect, how: io.sim_sys.Crash, stop: ?u64) !void {
    var sim: SimSys = .init(alloc, .{ .seed = k });
    defer sim.deinit();
    sim.fault = .{ .at = k, .effect = effect };
    const ops = sim.ops();
    var h: History = .{};
    h.runWith(alloc, &ops, buffers) catch |err| switch (err) {
        error.WriteFailed, error.ReadFailed, error.ClockFailed => {},
        else => return err,
    };
    try testing.expect(sim.struck and !sim.crashed);
    h.stop_after = stop;
    h.runWith(alloc, &ops, buffers) catch |err| {
        std.debug.print("call {d} {t}: the start after it failed with {t}\n", .{ k, effect, err });
        return err;
    };
    sim.crashAs(how);
    sim.restart();
    h.stop_after = null;
    _ = h.checkWith(alloc, &ops, buffers, expect_state) catch |err| {
        std.debug.print("call {d} {t}, then {t} after {?d} inputs: {t}\n", .{ k, effect, how, stop, err });
        return err;
    };
    try h.runWith(alloc, &ops, buffers);
    try testing.expectEqual(History.Found{ .inputs = History.inputs_total, .dropped_torn_tail = false }, try h.checkWith(alloc, &ops, buffers, expect_state));
    try sim.expectNoLeaks();
}

test "a failure or a crash at any call never bricks the store, nor loses a committed input" {
    const seeds = [_]u64{ 1, 2, 3 };
    const calls_total: usize = @intCast((try cleanRun()).calls);
    const effects = std.enums.values(Effect);
    const total_tasks: usize = seeds.len * calls_total * effects.len;
    const workers_max: usize = 12;
    const cpus = std.Thread.getCpuCount() catch 1;
    const n_workers = @min(workers_max, @min(@max(total_tasks, 1), @max(cpus, 1)));
    var next_task: std.atomic.Value(usize) = .init(0);
    var failed: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        runs: u64 = 0,
        struck: u64 = 0,
        err: ?anyerror = null,

        fn run(self: *@This(), calls_n: usize, tot: usize, next: *std.atomic.Value(usize), fail_flag: *std.atomic.Value(bool)) void {
            const alloc = self.dbg.allocator();
            const st = alloc.create(core.State) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.destroy(st);
            const sb = alloc.alloc(u8, codec.state_size_max) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.free(sb);
            const exp = alloc.create(core.State) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.destroy(exp);
            const buffers: Store.Buffers = .{ .state = st, .state_buf = sb };
            while (!fail_flag.load(.acquire)) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= tot) return;
                const e_idx = idx % effects.len;
                const rem = idx / effects.len;
                const k: u64 = (rem % calls_n) + 1;
                const seed = seeds[rem / calls_n];
                const struck = sweepOne(alloc, buffers, exp, seed, k, effects[e_idx]) catch |err| {
                    self.err = err;
                    fail_flag.store(true, .release);
                    return;
                };
                self.runs += 1;
                self.struck += @intFromBool(struck);
            }
        }
    };
    var states: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], calls_total, total_tasks, &next_task, &failed }) catch null;
    }
    states[0].run(calls_total, total_tasks, &next_task, &failed);
    for (threads) |maybe_t| if (maybe_t) |t| t.join();
    // Deinit each worker's DebugAllocator serially after join so leak reporting cannot race on
    // Zig's test runner log counter.
    var leaked = false;
    for (states[0..n_workers]) |*s| {
        if (s.dbg.deinit() == .leak) leaked = true;
    }
    var found: Sweep = .{};
    for (states[0..n_workers]) |*s| {
        if (s.err) |err| return err;
        found.runs += s.runs;
        found.struck += s.struck;
    }
    if (leaked) return error.MemoryLeak;
    try testing.expectEqual(found.runs, found.struck);
}

test "a slot cut short by a crash is dropped, and every slot before it kept" {
    // Cuts inside the slot's checksum, before its input's number, at the end of its header, and
    // in its body: a register's slot is a header and two bytes.
    const cuts = [_]u64{ 1, 31, 40, codec.slot_header_size - 1, codec.slot_header_size + 1 };
    for (1..History.inputs_total + 1) |i| for (cuts) |cut| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.fault = .{ .at = i, .op = .pwrite, .effect = .torn, .cut = cut };
        const ops = sim.ops();
        var h: History = .{};
        try testing.expectError(error.WriteFailed, h.run(&ops));
        try testing.expectEqual(@as(u64, i - 1), h.committed);
        sim.restart();
        // Dropped; or, when the bytes of an older slot left under the cut match the new ones,
        // whole and replayed as the input it is. A cut before the input's number always tears.
        const found = try h.check(&ops);
        try testing.expect(found.dropped_torn_tail != (found.inputs == i));
        if (cut <= 40) try testing.expect(found.dropped_torn_tail);
        try h.run(&ops);
        try testing.expect(!(try h.check(&ops)).dropped_torn_tail);
        try sim.expectNoLeaks();
    };
}

test "a save left half written by a stop is removed on start and never read" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var h: History = .{};
    try h.run(&ops);
    sim.writeDurable("/data/engine/state.tmp", "a save cut short");
    try testing.expectEqual(@as(u64, History.inputs_total), (try h.check(&ops)).inputs);
    try testing.expect(!sim.exists("/data/engine/state.tmp"));
    try sim.expectNoLeaks();
}

test "a crash while the first save is written leaves a data directory that opens" {
    for (std.enums.values(Effect)) |effect| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        // The first write of a fresh data directory, after its layout, is its first save.
        sim.fault = .{ .at = 2, .op = .write, .effect = effect };
        const ops = sim.ops();
        var h: History = .{};
        try testing.expectError(error.WriteFailed, h.run(&ops));
        try testing.expect(sim.struck);
        sim.restart();
        try testing.expectEqual(History.Found{ .inputs = 0, .dropped_torn_tail = false }, try h.check(&ops));
        try sim.expectNoLeaks();
    }
}

test "a start after a failed call makes what it finds durable before it commits more" {
    // The engine stopped on a failed call, and starts again on the same machine with its cache
    // intact: what the failed run left there reads as if durable. Then the machine stops, just
    // after the start, after one more input committed, or after all of them.
    const total = (try cleanRun()).calls;
    const effs = [_]Effect{ .fail, .fail_partial, .fail_dropping };
    const crashes = std.enums.values(io.sim_sys.Crash);
    const stops = [_]?u64{ 0, 1, null };
    const total_tasks: usize = @as(usize, @intCast(total)) * effs.len * crashes.len * stops.len;
    const workers_max: usize = 12;
    const cpus = std.Thread.getCpuCount() catch 1;
    const n_workers = @min(workers_max, @min(@max(total_tasks, 1), @max(cpus, 1)));
    var next_task: std.atomic.Value(usize) = .init(0);
    var failed: std.atomic.Value(bool) = .init(false);
    const Worker = struct {
        dbg: std.heap.DebugAllocator(.{}) = .init,
        runs: u64 = 0,
        err: ?anyerror = null,

        fn run(self: *@This(), tot: usize, next: *std.atomic.Value(usize), fail_flag: *std.atomic.Value(bool)) void {
            const alloc = self.dbg.allocator();
            const st = alloc.create(core.State) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.destroy(st);
            const sb = alloc.alloc(u8, codec.state_size_max) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.free(sb);
            const exp = alloc.create(core.State) catch |err| {
                self.err = err;
                fail_flag.store(true, .release);
                return;
            };
            defer alloc.destroy(exp);
            const buffers: Store.Buffers = .{ .state = st, .state_buf = sb };
            while (!fail_flag.load(.acquire)) {
                const idx = next.fetchAdd(1, .monotonic);
                if (idx >= tot) return;
                const s_idx = idx % stops.len;
                const r1 = idx / stops.len;
                const c_idx = r1 % crashes.len;
                const r2 = r1 / crashes.len;
                const e_idx = r2 % effs.len;
                const k: u64 = (r2 / effs.len) + 1;
                durableStartOne(alloc, buffers, exp, k, effs[e_idx], crashes[c_idx], stops[s_idx]) catch |err| {
                    self.err = err;
                    fail_flag.store(true, .release);
                    return;
                };
                self.runs += 1;
            }
        }
    };
    var states: [workers_max]Worker = @splat(.{});
    var threads: [workers_max - 1]?std.Thread = @splat(null);
    for (1..n_workers) |i| {
        threads[i - 1] = std.Thread.spawn(.{}, Worker.run, .{ &states[i], total_tasks, &next_task, &failed }) catch null;
    }
    states[0].run(total_tasks, &next_task, &failed);
    for (threads) |maybe_t| if (maybe_t) |t| t.join();
    var leaked = false;
    for (states[0..n_workers]) |*s| {
        if (s.dbg.deinit() == .leak) leaked = true;
    }
    var runs: u64 = 0;
    for (states[0..n_workers]) |*s| {
        if (s.err) |err| return err;
        runs += s.runs;
    }
    if (leaked) return error.MemoryLeak;
    try testing.expectEqual(total * 3 * crashes.len * 3, runs);
}

test "a flush that fails stops the history, and a crash after it loses nothing committed" {
    // A failed flush may have dropped what it covered: the store never takes it as done.
    const clean = try cleanRun();
    for ([_]io.sim_sys.Op{ .flush, .flush_dir }) |op| for (1..clean.op_calls.get(op) + 1) |k| {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.fault = .{ .at = k, .op = op, .effect = .fail_dropping };
        const ops = sim.ops();
        var h: History = .{};
        try testing.expectError(error.WriteFailed, h.run(&ops));
        try testing.expect(sim.struck);
        sim.crash();
        sim.restart();
        _ = try h.check(&ops);
        try h.run(&ops);
        try testing.expectEqual(History.Found{ .inputs = History.inputs_total, .dropped_torn_tail = false }, try h.check(&ops));
        try sim.expectNoLeaks();
    };
}

test "a log taken away beside a save is damage, never an empty log" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    // Two saves, then one input in the log after the second.
    var h: History = .{ .stop_after = 3 };
    try h.run(&ops);
    try testing.expectEqual(@as(u64, 3), h.committed);
    sim.removeDurable("/data/engine/log");
    try testing.expectError(error.LogDamaged, h.check(&ops));
    try testing.expect(!sim.exists("/data/engine/log"));
    try sim.expectNoLeaks();
}

test "a new store's last wall time is the time it started" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var dir = try datadir.openWithSys(&ops, "/data");
    defer dir.release();
    var store = try Store.open(testing.allocator, &dir, History.save_every);
    defer store.deinit();
    try testing.expectEqual(@as(usize, 0), store.replayed);
    try testing.expectEqual(sim.wall_ns, store.last_wall_ns);
}
