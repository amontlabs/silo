//! The engine's saved formats (`formats-carry-versions`): a saved state, of version 6, and a slot
//! of the log, of version 2. Both start with their format's version, carry a SHA-256 checksum,
//! and encode every field explicitly through the protocol's codec, never as raw memory. A reader
//! states the formats it reads and refuses any other with a named error.
//!
//! The saved state is version 6: it keeps each computer's mark, every computer that may hold a
//! secret's value, and each port's time. Version 5 held none of them, and in it first a
//! computer's row held its helper generation and policy numbers,
//! the state holds the digest of each secret's value, and an operation under way holds the save
//! a restore or a drop takes first. Version 4 held none of them. In version 4 the events of its
//! ring first named their computer and, for a checkpoint reached, whether it was taken and its
//! label. Version 3, which held the same rows, had events
//! without them. Version 3 also gave a computer's row the computer and the checkpoint it was
//! forked from in place of a role, which version 2 held; version 1 kept a session's last call and
//! each operation under way in another layout. A state saved as any of them is refused by name,
//! never read as damage. The engine's working state may be rebuilt (`formats-carry-versions`);
//! the record never is.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const state_mod = @import("state.zig");
const input = @import("input.zig");
const core = @import("core.zig");
const checked = @import("checked.zig");
const invariants = @import("invariants.zig");
const Planted = @import("planted.zig").Planted;

const Sha256 = std.crypto.hash.sha2.Sha256;
const State = state_mod.State;

/// The format of the saved state this build writes, and the ones it reads.
pub const state_format_version: u16 = 6;
pub const state_formats_read = [_]u16{6};
/// The format of a slot of the log this build writes, and the ones it reads.
/// Version 2: an observation names the generation of the helper that saw it, a driver may say
/// it gave up, and a computer's exit is an observation. Version 1 had none of them.
pub const slot_format_version: u16 = 2;
pub const slot_formats_read = [_]u16{2};

// ---------------------------------------------------------------------------------------------
// The saved state
// ---------------------------------------------------------------------------------------------

pub const state_magic = "SILOSTAT".*;
pub const state_header_size = 128;
pub const state_size_max = state_header_size + api.maxEncodedSize(State);

pub const Saved = struct {
    history: ids.HistoryId,
    /// The number of this save, one more than the save before.
    save: u64,
    last_input: u64,
    last_event: u64,
};

pub const StateError = error{ StateDamaged, VersionUnsupported };

// Offsets of the saved state's header.
const s_format = 8;
const s_checksum = 16;
const s_history = 48;
const s_save = 64;
const s_last_input = 72;
const s_last_event = 80;
const s_body_size = 88;

pub fn encodeState(state: *const State, save: u64, buf: []u8) api.EncodeError![]u8 {
    if (buf.len < state_header_size) return error.NoSpace;
    const body = try api.encodeToBuffer(State, state, buf[state_header_size..]);
    const header = buf[0..state_header_size];
    @memset(header, 0);
    header[0..8].* = state_magic;
    std.mem.writeInt(u16, header[s_format..][0..2], state_format_version, .little);
    std.mem.writeInt(u128, header[s_history..][0..16], ids.raw(state.history), .little);
    std.mem.writeInt(u64, header[s_save..][0..8], save, .little);
    std.mem.writeInt(u64, header[s_last_input..][0..8], state.last_input, .little);
    std.mem.writeInt(u64, header[s_last_event..][0..8], state.ring.last, .little);
    std.mem.writeInt(u64, header[s_body_size..][0..8], body.len, .little);
    const sum = stateChecksum(header, body);
    header[s_checksum..][0..32].* = sum;
    return buf[0 .. state_header_size + body.len];
}

fn stateChecksum(header: *const [state_header_size]u8, body: []const u8) [32]u8 {
    var zeroed = header.*;
    @memset(zeroed[s_checksum..][0..32], 0);
    var h: Sha256 = .init(.{});
    h.update(&zeroed);
    h.update(body);
    return h.finalResult();
}

/// Checksums of the saved state and of a slot, for tests that build a valid file of another
/// format.
pub fn resealState(bytes: []u8) void {
    const sum = stateChecksum(bytes[0..state_header_size], bytes[state_header_size..]);
    bytes[s_checksum..][0..32].* = sum;
}

/// Reads a saved state into `out`. The checksum is checked first, so damage is never read as
/// a newer format; a later format keeps the checksum where this one has it, over the same
/// bytes, so that this reader refuses it by name.
pub fn decodeState(bytes: []const u8, out: *State) StateError!Saved {
    if (bytes.len < state_header_size) return error.StateDamaged;
    const header = bytes[0..state_header_size];
    const body_size = std.mem.readInt(u64, header[s_body_size..][0..8], .little);
    if (body_size != bytes.len - state_header_size) return error.StateDamaged;
    const body = bytes[state_header_size..];
    const sum = stateChecksum(header, body);
    if (!std.mem.eql(u8, &sum, header[s_checksum..][0..32])) return error.StateDamaged;
    if (!std.mem.eql(u8, header[0..8], &state_magic)) return error.StateDamaged;
    const format = std.mem.readInt(u16, header[s_format..][0..2], .little);
    if (std.mem.indexOfScalar(u16, &state_formats_read, format) == null) return error.VersionUnsupported;
    if (!allZero(header[s_format + 2 .. s_checksum]) or !allZero(header[s_body_size + 8 ..])) return error.StateDamaged;
    api.decodeAll(State, body, out) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.StateDamaged,
    };
    const saved: Saved = .{
        .history = ids.make(ids.HistoryId, std.mem.readInt(u128, header[s_history..][0..16], .little)),
        .save = std.mem.readInt(u64, header[s_save..][0..8], .little),
        .last_input = std.mem.readInt(u64, header[s_last_input..][0..8], .little),
        .last_event = std.mem.readInt(u64, header[s_last_event..][0..8], .little),
    };
    if (saved.history != out.history or saved.last_input != out.last_input or saved.last_event != out.ring.last) {
        return error.StateDamaged;
    }
    // Bytes that read as a state, and are not one the engine could have been in, are damage.
    if (!invariants.stateHolds(out)) return error.StateDamaged;
    return saved;
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// A slot of the log
// ---------------------------------------------------------------------------------------------

pub const slot_header_size = 88;

pub const Slot = struct {
    /// The input's number, one more than the one before.
    input: u64,
    /// The save this input follows.
    save: u64,
    history: ids.HistoryId,
    wall_ns: i64,
    awake_ns: u64,
};

pub const SlotError = error{
    /// The checksum fails: a write cut short, or a slot never written.
    Torn,
    /// The checksum holds and the slot is wrong: its reserved bytes or its input.
    LogDamaged,
    /// The checksum holds and the format is one this reader does not read.
    VersionUnsupported,
};

// Offsets of a slot's header.
const l_format = 32;
const l_size = 36;
const l_input = 40;
const l_save = 48;
const l_history = 56;
const l_wall = 72;
const l_awake = 80;

comptime {
    if (slot_header_size + api.maxEncodedSize(input.Body) > limits.log_slot_size) {
        @compileError("an input can be larger than one slot of the log");
    }
}

pub fn encodeSlot(slot: Slot, body: *const input.Body, out: *[limits.log_slot_size]u8) api.EncodeError![]u8 {
    const encoded = try api.encodeToBuffer(input.Body, body, out[slot_header_size..]);
    const size = slot_header_size + encoded.len;
    @memset(out[0..slot_header_size], 0);
    std.mem.writeInt(u16, out[l_format..][0..2], slot_format_version, .little);
    const size32 = checked.narrow(u32, size) catch |err| switch (err) {
        error.Overflow => return error.NoSpace,
    };
    std.mem.writeInt(u32, out[l_size..][0..4], size32, .little);
    std.mem.writeInt(u64, out[l_input..][0..8], slot.input, .little);
    std.mem.writeInt(u64, out[l_save..][0..8], slot.save, .little);
    std.mem.writeInt(u128, out[l_history..][0..16], ids.raw(slot.history), .little);
    std.mem.writeInt(i64, out[l_wall..][0..8], slot.wall_ns, .little);
    std.mem.writeInt(u64, out[l_awake..][0..8], slot.awake_ns, .little);
    var h: Sha256 = .init(.{});
    h.update(out[32..size]);
    out[0..32].* = h.finalResult();
    return out[0..size];
}

pub fn resealSlot(bytes: []u8) void {
    var h: Sha256 = .init(.{});
    h.update(bytes[32..]);
    bytes[0..32].* = h.finalResult();
}

/// Reads the header of a slot of the log, once its checksum holds.
pub fn decodeSlotHeader(bytes: []const u8) SlotError!Slot {
    if (bytes.len < slot_header_size) return error.Torn;
    const size = std.mem.readInt(u32, bytes[l_size..][0..4], .little);
    if (size < slot_header_size or size > bytes.len) return error.Torn;
    var h: Sha256 = .init(.{});
    h.update(bytes[32..size]);
    if (!std.mem.eql(u8, &h.finalResult(), bytes[0..32])) return error.Torn;
    const format = std.mem.readInt(u16, bytes[l_format..][0..2], .little);
    if (std.mem.indexOfScalar(u16, &slot_formats_read, format) == null) return error.VersionUnsupported;
    if (!allZero(bytes[l_format + 2 .. l_size])) return error.LogDamaged;
    return .{
        .input = std.mem.readInt(u64, bytes[l_input..][0..8], .little),
        .save = std.mem.readInt(u64, bytes[l_save..][0..8], .little),
        .history = ids.make(ids.HistoryId, std.mem.readInt(u128, bytes[l_history..][0..16], .little)),
        .wall_ns = std.mem.readInt(i64, bytes[l_wall..][0..8], .little),
        .awake_ns = std.mem.readInt(u64, bytes[l_awake..][0..8], .little),
    };
}

/// Reads a slot of the log; its input goes into `body`.
pub fn decodeSlot(bytes: []const u8, body: *input.Body) SlotError!Slot {
    const slot = try decodeSlotHeader(bytes);
    const size = std.mem.readInt(u32, bytes[l_size..][0..4], .little);
    api.decodeAll(input.Body, bytes[slot_header_size..size], body) catch |err| switch (err) {
        error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.LogDamaged,
    };
    return slot;
}

// ---------------------------------------------------------------------------------------------
// Replay
// ---------------------------------------------------------------------------------------------

pub const ReplayError = error{ StateDamaged, LogDamaged, VersionUnsupported, CountersExhausted };

pub const Replayed = struct {
    saved: Saved,
    /// The slots applied after the saved state, from the first slot of the log.
    applied: usize,
    /// Whether the log ended at a slot whose checksum fails, dropped as the last write.
    dropped_torn_tail: bool,
};

/// Rebuilds the state from a saved state and the slots of the log, in the order of the log.
///
/// The log is a ring of slots written at full size: after a save, writing starts again at the
/// first slot, over the slots of the saves before. So the slots of this save come first, in
/// order, and replay stops at the first slot that is not one of them: a slot whose checksum
/// fails (a write cut short, dropped since nothing it produced left the engine) or a slot of an
/// older save. Past that point, any slot of this save means a hole in the log: `LogDamaged`.
/// A slot of this save with the wrong number, or a body that does not read, is `LogDamaged`;
/// a slot of a format this reader does not read is `VersionUnsupported`.
pub fn replay(comptime p: Planted, out: *State, saved_bytes: []const u8, slots: []const []const u8) ReplayError!Replayed {
    const saved = try decodeState(saved_bytes, out);
    var result: Replayed = .{ .saved = saved, .applied = 0, .dropped_torn_tail = false };
    var body: input.Body = undefined;
    var stop: usize = slots.len;
    const skip_at: ?usize = switch (p) {
        .replay_drops_last_slot => lastOfSave(slots, out.history, saved.save),
        .none, .repeat_runs_again, .content_differs_ignored, .ring_skips_seq_check, .history_not_checked => null,
    };
    for (slots, 0..) |bytes, i| {
        const slot = decodeSlotHeader(bytes) catch |err| switch (err) {
            // The checksum covers the format too, so a write cut short reads as torn, even when
            // what was cut is the format: it is dropped as the last write, if nothing of this
            // save follows. A slot whose checksum holds and whose format is unknown is refused
            // by name.
            error.Torn => {
                result.dropped_torn_tail = true;
                stop = i;
                break;
            },
            error.LogDamaged => return error.LogDamaged,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        if (slot.history != out.history or slot.save != saved.save) {
            stop = i;
            break;
        }
        // The first slots of the log follow this save, in order.
        const next = checked.add(u64, out.last_input, 1) catch |err| switch (err) {
            error.Overflow => return error.LogDamaged,
        };
        if (slot.input != next) return error.LogDamaged;
        _ = decodeSlot(bytes, &body) catch |err| switch (err) {
            error.Torn, error.LogDamaged => return error.LogDamaged,
            error.VersionUnsupported => return error.VersionUnsupported,
        };
        if (skip_at) |at| {
            if (at == i) break;
        }
        const in = input.fromLog(&body) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return error.LogDamaged,
        };
        var outputs: core.Outputs = undefined;
        try core.apply(out, &in, &outputs);
        // A slot holds only an input that changed the state; one that changes nothing now is not
        // the input that was written.
        if (!outputs.changed or out.last_input != slot.input) return error.LogDamaged;
        result.applied += 1;
    }
    for (slots[stop..]) |later| try checkLeftOver(later, out.history, saved.save);
    if (!invariants.stateHolds(out)) return error.StateDamaged;
    return result;
}

/// A slot past where replay stopped is either torn or of an older save, and reads whole: a slot
/// of this save would be one after a hole, and a slot of a newer save means the saved state is
/// older than its log.
fn checkLeftOver(bytes: []const u8, history: ids.HistoryId, save: u64) ReplayError!void {
    var body: input.Body = undefined;
    const slot = decodeSlot(bytes, &body) catch |err| switch (err) {
        error.Torn => return,
        error.LogDamaged => return error.LogDamaged,
        error.VersionUnsupported => return error.VersionUnsupported,
    };
    if (slot.history == history and slot.save >= save) return error.LogDamaged;
}

/// The fault `replay_drops_last_slot`: the position of the last slot of this save.
fn lastOfSave(slots: []const []const u8, history: ids.HistoryId, save: u64) ?usize {
    var last: ?usize = null;
    for (slots, 0..) |bytes, i| {
        const slot = decodeSlotHeader(bytes) catch |err| switch (err) {
            error.Torn, error.LogDamaged, error.VersionUnsupported => return last,
        };
        if (slot.history != history or slot.save != save) return last;
        last = i;
    }
    return last;
}
