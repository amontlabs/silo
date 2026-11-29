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
//! On start the newer valid save is read and the slots written after it are replayed; a torn last
//! slot is dropped, since nothing it produced left the engine. A save found damaged while slots
//! written after it remain stops the engine with a named failure, never a state that silently
//! forgot inputs.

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
    /// What the start found, for the engine's status.
    replayed: usize = 0,
    /// The wall time of the last input replayed, or of the start when none was: the time the
    /// record gives events it writes again after a stop.
    last_wall_ns: i64 = 0,
    dropped_torn_tail: bool = false,

    pub fn open(gpa: std.mem.Allocator, dir: *const datadir.DataDir, save_every: u32) OpenError!Store {
        const state = try gpa.create(core.State);
        errdefer gpa.destroy(state);
        const state_buf = try gpa.alloc(u8, codec.state_size_max);
        errdefer gpa.free(state_buf);
        const slot_buf = try gpa.create([slot_size]u8);
        errdefer gpa.destroy(slot_buf);

        const ops = dir.ops;
        var buf: sys.PathBuf = undefined;
        const log_path = try dir.sub(&buf, "engine/log");
        const log_made = if (ops.stat(log_path)) |_| false else |err| switch (err) {
            error.NotFound => true,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        const log_fd = ops.open(log_path, .read_write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        errdefer ops.close(log_fd);
        try datadir.checkPrivateFileWithSys(ops, log_fd);
        var dir_buf: sys.PathBuf = undefined;
        const engine_dir = try dir.sub(&dir_buf, "engine");
        // A new log's entry is flushed before a slot in it is: a flushed slot of a log whose
        // entry a crash took away would be an input lost.
        if (log_made) try ops.flushDir(engine_dir);
        // A save cut short by a stop is never read: its file goes before anything is read.
        var tmp_buf: sys.PathBuf = undefined;
        try ops.unlink(try dir.sub(&tmp_buf, tmp_name));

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
        };
        try store.load();
        return store;
    }

    pub fn deinit(self: *Store) void {
        self.ops.close(self.log_fd);
        self.gpa.destroy(self.slot_buf);
        self.gpa.free(self.state_buf);
        self.gpa.destroy(self.state);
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

    fn load(self: *Store) OpenError!void {
        const scratch = try self.gpa.create(core.State);
        defer self.gpa.destroy(scratch);
        const a = try self.readSaved(.a, scratch);
        defer switch (a) {
            .valid => |v| self.gpa.free(v.bytes),
            .missing, .damaged => {},
        };
        const b = try self.readSaved(.b, scratch);
        defer switch (b) {
            .valid => |v| self.gpa.free(v.bytes),
            .missing, .damaged => {},
        };

        const log_info = self.ops.fstat(self.log_fd) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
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
                    if (log_info.size != 0) return error.StateDamaged;
                    return self.fresh();
                },
                .damaged => return error.StateDamaged,
            },
            .damaged => switch (b) {
                .valid => |vb| .{ .which = .b, .save = vb.save, .bytes = vb.bytes },
                .missing, .damaged => return error.StateDamaged,
            },
        };

        const log = try self.gpa.alloc(u8, @intCast(log_info.size));
        defer self.gpa.free(log);
        const n = self.ops.preadFull(self.log_fd, log, 0) catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
        if (n != log.len) return error.ReadFailed;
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
    }

    fn fresh(self: *Store) OpenError!void {
        var id: [16]u8 = undefined;
        self.ops.randomBytes(&id);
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
        const next = std.math.add(u64, self.save, 1) catch return error.WriteFailed;
        const bytes = codec.encodeState(self.state, next, self.state_buf) catch |err| switch (err) {
            error.NoSpace => return error.WriteFailed,
        };
        const target = other(self.newest);
        var tmp_buf: sys.PathBuf = undefined;
        const tmp = self.dir.sub(&tmp_buf, tmp_name) catch return error.WriteFailed;
        var dst_buf: sys.PathBuf = undefined;
        const dst = self.dir.sub(&dst_buf, fileName(target)) catch return error.WriteFailed;
        var dir_buf: sys.PathBuf = undefined;
        const engine_dir = self.dir.sub(&dir_buf, "engine") catch return error.WriteFailed;
        // A file left by a save that failed is written over: the name is fixed and the
        // directory is the engine's alone.
        const fd = ops.open(tmp, .write_create) catch return error.WriteFailed;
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
fn register(state: *core.State) !core.input.Body {
    const body: core.input.Body = .{ .register = .{ .origin = .host } };
    const in = try core.input.fromLog(&body);
    const out = try testing.allocator.create(core.Outputs);
    defer testing.allocator.destroy(out);
    try core.apply(state, &in, out);
    try testing.expect(out.changed);
    return body;
}

/// The state a history reaches after its first `inputs` registers.
fn expectedDigest(history: engine.api.HistoryId, inputs: u64) ![32]u8 {
    const state = try testing.allocator.create(core.State);
    defer testing.allocator.destroy(state);
    state.init(history);
    while (state.last_input < inputs) _ = try register(state);
    return engine.api.digest(core.State, state);
}

const History = struct {
    const inputs_total = 7;
    const save_every = 2;

    /// Inputs whose slot was flushed: what the engine may have acknowledged.
    committed: u64 = 0,

    /// Opens the data directory and its store, and writes inputs until `inputs_total` are in,
    /// saving every `save_every`, so that saves go to `a` and `b` in turn; then saves.
    fn run(h: *History, ops: *const sys.Sys) !void {
        var dir = try datadir.openWithSys(ops, "/data");
        defer dir.release();
        var store = try Store.open(testing.allocator, &dir, save_every);
        defer store.deinit();
        while (store.state.last_input < inputs_total) {
            const body = try register(store.state);
            _ = try store.append(&body);
            h.committed = store.state.last_input;
            try store.saveIfDue();
        }
        try store.saveNow();
    }

    const Found = struct { inputs: u64, dropped_torn_tail: bool };

    /// Opens the store again and checks it holds every input committed, at most one more, and
    /// exactly the state those inputs make.
    fn check(h: *const History, ops: *const sys.Sys) !Found {
        var dir = try datadir.openWithSys(ops, "/data");
        defer dir.release();
        var store = try Store.open(testing.allocator, &dir, save_every);
        defer store.deinit();
        const n = store.state.last_input;
        if (n < h.committed or n > h.committed + 1) {
            std.debug.print("committed {d}, found {d}\n", .{ h.committed, n });
            return error.TestUnexpectedResult;
        }
        const want = try expectedDigest(store.state.history, n);
        try testing.expectEqualSlices(u8, &want, &engine.api.digest(core.State, store.state));
        return .{ .inputs = n, .dropped_torn_tail = store.dropped_torn_tail };
    }
};

/// What a sweep of every call found.
const Sweep = struct { runs: u64 = 0, struck: u64 = 0 };

/// Runs the history once for each call it makes and each effect, the fault on that call; then
/// opens the store again on the same machine, after a restart when the fault crashed it.
fn sweep(seeds: []const u64) !Sweep {
    var total: u64 = 0;
    {
        var sim: SimSys = .init(testing.allocator, .{});
        defer sim.deinit();
        sim.mkdirDurable("/");
        const ops = sim.ops();
        var h: History = .{};
        try h.run(&ops);
        total = sim.calls;
        try testing.expectEqual(@as(u64, History.inputs_total), h.committed);
        try sim.expectNoLeaks();
    }
    var found: Sweep = .{};
    for (seeds) |seed| for (1..total + 1) |k| for (std.enums.values(Effect)) |effect| {
        var sim: SimSys = .init(testing.allocator, .{ .seed = seed *% 7919 +% k });
        defer sim.deinit();
        sim.fault = .{ .at = k, .effect = effect };
        const ops = sim.ops();
        var h: History = .{};
        if (h.run(&ops)) |_| {} else |err| switch (err) {
            error.WriteFailed, error.ReadFailed, error.ClockFailed => {},
            else => {
                std.debug.print("call {d} {t}: the run failed with {t}\n", .{ k, effect, err });
                return err;
            },
        }
        found.runs += 1;
        found.struck += @intFromBool(sim.struck);
        try testing.expectEqual(@as(usize, 0), sim.openFds());
        sim.restart();
        _ = h.check(&ops) catch |err| {
            std.debug.print("call {d} {t}: the store did not open again: {t}\n", .{ k, effect, err });
            return err;
        };
        // The store goes on from there to the end, and keeps all of it.
        try h.run(&ops);
        try testing.expectEqual(History.Found{ .inputs = History.inputs_total, .dropped_torn_tail = false }, try h.check(&ops));
        try sim.expectNoLeaks();
    };
    return found;
}

test "a failure or a crash at any call never bricks the store, nor loses a committed input" {
    const found = try sweep(&.{ 1, 2, 3 });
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
