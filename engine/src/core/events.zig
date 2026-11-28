//! Numbered events and the ring of recent ones (`numbered-events`). A client is the state at
//! number N plus every event after N. A read of the ring checks the number of every slot it hands
//! out, and a client whose next event has left the ring, or who follows another history, is told
//! to start again from the whole state.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const checked = @import("checked.zig");
const Planted = @import("planted.zig").Planted;

pub const capacity = limits.events;
/// The highest event number. It stays far enough below the top of `u64` that a walk over the
/// ring never overflows.
pub const seq_max: u64 = std.math.maxInt(u64) - capacity;

pub const Ring = struct {
    /// The number of the last event put out, 0 before the first.
    last: u64 = 0,
    slots: [capacity]api.EventRecord = undefined,

    pub const max_encoded_size = 8 + 2 + capacity * api.maxEncodedSize(api.EventRecord);

    /// The number of the oldest event still in the ring.
    pub fn oldest(self: *const Ring) u64 {
        if (self.last <= capacity) return 1;
        return self.last - capacity + 1;
    }

    pub fn append(self: *Ring, event: *const api.Event) checked.Overflow!u64 {
        const seq = try checked.add(u64, self.last, 1);
        if (seq > seq_max) return error.Overflow;
        self.slots[checked.ringSlot(seq, capacity)] = .{
            .seq = ids.make(ids.EventSeq, seq),
            .ends_input = false,
            .event = event.*,
        };
        self.last = seq;
        return seq;
    }

    /// Marks the last event as the end of its input.
    pub fn markEnd(self: *Ring) void {
        std.debug.assert(self.last > 0);
        self.slots[checked.ringSlot(self.last, capacity)].ends_input = true;
    }

    /// The event numbered `seq`, if the ring still holds it.
    pub fn get(self: *const Ring, seq: u64) ?*const api.EventRecord {
        if (seq == 0 or seq > self.last or seq < self.oldest()) return null;
        const slot = &self.slots[checked.ringSlot(seq, capacity)];
        if (ids.raw(slot.seq) != seq) return null;
        return slot;
    }

    pub fn encodeWire(self: *const Ring, w: anytype) api.EncodeError!void {
        try api.encode(w, u64, &self.last);
        const count: u16 = if (self.last == 0) 0 else checked.narrow(u16, self.last - self.oldest() + 1) catch |err| switch (err) {
            error.Overflow => return error.NoSpace,
        };
        try api.encode(w, u16, &count);
        var seq = self.oldest();
        while (seq <= self.last) : (seq += 1) {
            try api.encode(w, api.EventRecord, &self.slots[checked.ringSlot(seq, capacity)]);
        }
    }

    pub fn decodeWire(out: *Ring, r: *api.Reader) api.DecodeError!void {
        out.last = try r.int(u64);
        if (out.last > seq_max) return error.InvalidTag;
        const count = try r.int(u16);
        const expected: u64 = if (out.last == 0) 0 else out.last - out.oldest() + 1;
        if (count != expected) return error.InvalidTag;
        var seq = out.oldest();
        while (seq <= out.last) : (seq += 1) {
            const slot = &out.slots[checked.ringSlot(seq, capacity)];
            try api.decodeInto(api.EventRecord, r, slot);
            if (ids.raw(slot.seq) != seq) return error.InvalidTag;
        }
        // A saved state is taken between inputs: its last event ends an input.
        if (out.last > 0 and !out.slots[checked.ringSlot(out.last, capacity)].ends_input) return error.InvalidTag;
    }
};

pub const Batch = api.List(api.EventRecord, limits.read_events_max);

pub const Read = enum {
    /// `out` holds the events after the asked number, ending at the end of an input; it may be
    /// empty when there is nothing new.
    events,
    /// Start again from the whole state.
    resync,
};

/// Reads the events after `after` in `history` into `out`.
pub fn read(
    comptime planted: Planted,
    ring: *const Ring,
    current: ids.HistoryId,
    history: ids.HistoryId,
    after: ids.EventSeq,
    out: *Batch,
) Read {
    out.len = 0;
    const check_history = switch (planted) {
        .history_not_checked => false,
        .none, .repeat_runs_again, .content_differs_ignored, .ring_skips_seq_check, .replay_drops_last_slot => true,
    };
    if (check_history and history != current) return .resync;
    if (ids.raw(after) > ring.last) return .resync;
    // A client holds a state between two inputs: the event it holds must end an input, and be
    // in the ring so that can be checked.
    const check_held = switch (planted) {
        .ring_skips_seq_check => false,
        .none, .repeat_runs_again, .content_differs_ignored, .history_not_checked, .replay_drops_last_slot => true,
    };
    if (check_held and ids.raw(after) > 0) {
        const held = ring.get(ids.raw(after)) orelse return .resync;
        if (!held.ends_input) return .resync;
    }
    if (ids.raw(after) == ring.last) return .events;
    var last_end: u16 = 0;
    var seq = ids.raw(after) + 1;
    while (seq <= ring.last and out.len < limits.read_events_max) : (seq += 1) {
        const record = switch (planted) {
            .ring_skips_seq_check => plantedSlot(ring, seq),
            .none, .repeat_runs_again, .content_differs_ignored, .history_not_checked, .replay_drops_last_slot => (ring.get(seq) orelse {
                out.len = 0;
                return .resync;
            }).*,
        };
        out.items[out.len] = record;
        out.len += 1;
        if (record.ends_input) last_end = out.len;
    }
    out.len = last_end;
    return .events;
}

/// The fault `ring_skips_seq_check`: the slot at the position of `seq`, stamped with `seq`
/// whatever it holds.
fn plantedSlot(ring: *const Ring, seq: u64) api.EventRecord {
    var record = ring.slots[checked.ringSlot(seq, capacity)];
    record.seq = ids.make(ids.EventSeq, seq);
    return record;
}
