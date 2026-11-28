//! The engine's durable state: two saved states written in turn, and a log of the inputs since
//! the last save, one slot of `limits.log_slot_size` bytes each (`formats-carry-versions`).
//!
//! An input that changed the state is written to its slot and flushed before anything it
//! produced leaves the engine. Every `save_every` slots the whole state is saved to the older of
//! the two files and flushed; writing then starts again at the log's first slot, over the slots
//! of the saves before, as the codec's replay expects.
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

pub const OpenError = datadir.StartError || error{ OutOfMemory, LogDamaged, CountersExhausted };

const Which = enum { a, b };

fn fileName(w: Which) []const u8 {
    return switch (w) {
        .a => "engine/state.a",
        .b => "engine/state.b",
    };
}

fn other(w: Which) Which {
    return switch (w) {
        .a => .b,
        .b => .a,
    };
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    dir: *const datadir.DataDir,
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

        var buf: sys.PathBuf = undefined;
        const log_path = try dir.sub(&buf, "engine/log");
        const log_fd = sys.open(log_path, .read_write_create) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.WriteFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        errdefer sys.close(log_fd);
        try datadir.checkPrivateFile(log_fd);

        var store: Store = .{
            .gpa = gpa,
            .dir = dir,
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
        sys.close(self.log_fd);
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
        const bytes = sys.readFileAlloc(self.gpa, p, codec.state_size_max) catch |err| switch (err) {
            error.NotFound => return .missing,
            error.TooLarge => return .damaged,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists, error.ReadFailed => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        const info = sys.stat(p) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => {
                self.gpa.free(bytes);
                return error.ReadFailed;
            },
            error.NameTooLong => {
                self.gpa.free(bytes);
                return error.NameTooLong;
            },
        };
        if (info.uid != sys.geteuid() or info.sharedWithOthers()) {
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

        const log_info = sys.fstat(self.log_fd) catch |err| switch (err) {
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
        const n = sys.preadFull(self.log_fd, log, 0) catch |err| switch (err) {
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
        self.last_wall_ns = sys.wallNs();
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
        sys.randomBytes(&id);
        self.state.init(@fromBackingInt(std.mem.readInt(u128, &id, .little)));
        // The first save is written to `a`: `newest` names `b` so that the save goes to `a`.
        self.newest = .b;
        self.save = 0;
        try self.saveNow();
    }

    /// Writes the input `body`, which `apply` just carried out, to its slot, and flushes it.
    /// Returns the wall time the slot holds.
    pub fn append(self: *Store, body: *const core.input.Body) error{WriteFailed}!i64 {
        const wall_ns = sys.wallNs();
        const slot: codec.Slot = .{
            .input = self.state.last_input,
            .save = self.save,
            .history = self.state.history,
            .wall_ns = wall_ns,
            .awake_ns = sys.awakeNs(),
        };
        const written = codec.encodeSlot(slot, body, self.slot_buf) catch |err| switch (err) {
            // A slot holds the largest input: the codec checks it when compiling.
            error.NoSpace => return error.WriteFailed,
        };
        @memset(self.slot_buf[written.len..], 0);
        try sys.pwriteAll(self.log_fd, self.slot_buf, self.slots * slot_size);
        try sys.flush(self.log_fd);
        self.slots += 1;
        return wall_ns;
    }

    pub fn saveIfDue(self: *Store) error{WriteFailed}!void {
        if (self.slots >= self.save_every) try self.saveNow();
    }

    /// Saves the whole state to the older file; the next slot is the log's first.
    pub fn saveNow(self: *Store) error{WriteFailed}!void {
        const next = std.math.add(u64, self.save, 1) catch return error.WriteFailed;
        const bytes = codec.encodeState(self.state, next, self.state_buf) catch |err| switch (err) {
            error.NoSpace => return error.WriteFailed,
        };
        const target = other(self.newest);
        var buf: sys.PathBuf = undefined;
        const p = self.dir.sub(&buf, fileName(target)) catch return error.WriteFailed;
        const fd = sys.open(p, .write_create) catch return error.WriteFailed;
        {
            defer sys.close(fd);
            try sys.writeAll(fd, bytes);
            try sys.flush(fd);
        }
        var dir_buf: sys.PathBuf = undefined;
        try sys.flushDir(self.dir.sub(&dir_buf, "engine") catch return error.WriteFailed);
        self.save = next;
        self.newest = target;
        self.slots = 0;
    }
};
