//! What the engine keeps in memory of a computer's record to answer `checkpoints.list`,
//! `receipts.*` and `network.list_hosts` without reading the whole record for each read
//! (`mvp-api`): the checkpoints its record shows taken, where each one's line is, where its first
//! `computer_added` line is, the time of its first line, and the hosts its boundary's
//! `host_reached` facts name, seen and denied. Of a line's text it keeps only those hosts, which
//! reached the record through the secret vault's filter: a secret's value in one was replaced
//! before it was written. It is made the first time a read needs it, then brought up to the
//! record's last line before each read: every line is read once, through the scope's checked
//! reader (`recorder.Scope.walk`), and read as a receipt reads it (`receipts.parseLines`).

const std = @import("std");
const recorder = @import("recorder");
const receipts = @import("receipts");

/// A checkpoint the record shows taken: its number, the time of its line, and where its line is.
pub const Taken = struct {
    checkpoint: u64,
    time_ns: i64,
    parent: ?u64,
    restored_at: u64,
    at: recorder.Located,
};

/// The most hosts kept seen, and denied: those past them are not kept.
pub const hosts_max = 64;

/// Hosts, each once, in the order the record first names them.
pub const Hosts = struct {
    items: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Hosts, gpa: std.mem.Allocator) void {
        for (self.items.items) |h| gpa.free(h);
        self.items.deinit(gpa);
    }

    pub fn has(self: *const Hosts, host: []const u8) bool {
        for (self.items.items) |h| if (std.mem.eql(u8, h, host)) return true;
        return false;
    }

    /// Keeps `host` when it is new and there is room.
    fn note(self: *Hosts, gpa: std.mem.Allocator, host: []const u8) error{OutOfMemory}!void {
        if (self.items.items.len >= hosts_max or self.has(host)) return;
        try self.items.ensureUnusedCapacity(gpa, 1);
        self.items.appendAssumeCapacity(try gpa.dupe(u8, host));
    }
};

pub const Index = struct {
    /// The index holds what lines 1 to `upto` say.
    upto: u64 = 0,
    /// The checkpoints taken, oldest first.
    taken: std.ArrayList(Taken) = .empty,
    /// The first fact `computer_added`, if the record holds one.
    added: ?recorder.Located = null,
    /// The time of the record's first line.
    first_time_ns: ?i64 = null,
    /// A line that does not read as a receipt reads a line: every read of the checkpoints and
    /// receipts of the record is refused, as when it was read whole. A line once read and checked
    /// never changes, so neither does this.
    unreadable: bool = false,
    restored_at: u64 = 0,
    restored_to: ?u64 = null,
    /// The hosts the computer reached, and those the boundary refused it.
    seen: Hosts = .{},
    denied: Hosts = .{},

    pub fn deinit(self: *Index, gpa: std.mem.Allocator) void {
        self.taken.deinit(gpa);
        self.seen.deinit(gpa);
        self.denied.deinit(gpa);
        self.* = .{};
    }

    /// Reads the lines of `scope` the index does not hold yet. A read that fails part way keeps
    /// the lines read before it, each whole.
    pub fn refresh(self: *Index, gpa: std.mem.Allocator, scope: *const recorder.Scope) recorder.QueryError!void {
        if (self.unreadable) return;
        const head = scope.head() orelse return;
        if (head.seq <= self.upto) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var reader: Reader = .{ .gpa = gpa, .arena = &arena, .index = self };
        try scope.walk(gpa, self.upto + 1, .{}, &reader, Reader.take);
    }

    /// The checkpoint `checkpoint` among those taken, the first if the record shows it twice.
    pub fn takenOf(self: *const Index, checkpoint: u64) ?usize {
        for (self.taken.items, 0..) |t, i| {
            if (t.checkpoint == checkpoint) return i;
        }
        return null;
    }
};

const Reader = struct {
    gpa: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    index: *Index,

    fn take(r: *Reader, line: *const recorder.Line) recorder.QueryError!bool {
        const index = r.index;
        std.debug.assert(line.at.seq == index.upto + 1);
        _ = r.arena.reset(.retain_capacity);
        // Room for the line's checkpoint first: a line read is noted whole, or not at all.
        try index.taken.ensureUnusedCapacity(r.gpa, 1);
        const lines = receipts.parseLines(r.arena.allocator(), line.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged => {
                index.unreadable = true;
                return false;
            },
        };
        // A stored line holds no newline: one that did would read as two lines, or none.
        if (lines.len != 1) {
            index.unreadable = true;
            return false;
        }
        const l = &lines[0];
        if (l.is_fact and std.mem.eql(u8, l.kind, "computer_checkpoint")) {
            const checkpoint = receipts.intField(l.object, "checkpoint").?;
            if (takenMark(l)) {
                const parent = if (l.object.get("parent")) |value| switch (value) {
                    .null => null,
                    .integer => |n| if (n > 0) @as(u64, @intCast(n)) else {
                        index.unreadable = true;
                        return false;
                    },
                    else => {
                        index.unreadable = true;
                        return false;
                    },
                } else if (index.taken.getLastOrNull()) |previous| previous.checkpoint else null;
                index.taken.appendAssumeCapacity(.{
                    .checkpoint = checkpoint,
                    .time_ns = l.time_ns,
                    .at = line.at,
                    .parent = parent,
                    .restored_at = if (parent != null and parent == index.restored_to) index.restored_at else 0,
                });
            } else {
                index.restored_at = line.at.seq;
                index.restored_to = checkpoint;
            }
        }
        if (index.added == null and l.is_fact and std.mem.eql(u8, l.kind, "computer_added")) index.added = line.at;
        if (l.is_fact and std.mem.eql(u8, l.kind, "host_reached")) {
            if (receipts.strField(l.object, "host")) |host| {
                const list = if (deniedLine(l)) &index.denied else &index.seen;
                try list.note(r.gpa, host);
            }
        }
        if (index.first_time_ns == null) index.first_time_ns = l.time_ns;
        index.upto = line.at.seq;
        return true;
    }
};

/// Whether a `host_reached` line says the boundary refused the connection.
fn deniedLine(l: *const receipts.Line) bool {
    if (l.object.get("denied")) |v| switch (v) {
        .bool => |b| if (b) return true,
        .null, .integer, .float, .number_string, .string, .array, .object => {},
    };
    const way = receipts.strField(l.object, "way") orelse return false;
    return std.mem.eql(u8, way, "refused");
}

/// Whether a checkpoint's line says it was taken, not restored.
pub fn takenMark(l: *const receipts.Line) bool {
    const v = l.object.get("taken") orelse return false;
    return switch (v) {
        .bool => |b| b,
        .null, .integer, .float, .number_string, .string, .array, .object => false,
    };
}
