//! Values compared, copied and printed as the protocol's codec reads them: a list up to its
//! length and a text up to its length, never the bytes past them, which hold nothing. Two values
//! are the same here exactly when their encodings are the same bytes.

const std = @import("std");
const engine = @import("engine");
const api = engine.api;
const core = engine.core;
const meta = core.meta;

const Ring = core.events.Ring;
const State = core.State;

fn noForm(comptime T: type) noreturn {
    @compileError("the simulator has no way to read a " ++ @typeName(T));
}

/// Whether `a` and `b` encode to the same bytes.
pub fn eql(comptime T: type, a: *const T, b: *const T) bool {
    switch (@typeInfo(T)) {
        .void => return true,
        .bool, .int, .@"enum" => return a.* == b.*,
        .optional => |o| {
            if (a.*) |*x| {
                if (b.*) |*y| return eql(o.child, x, y);
                return false;
            }
            return b.* == null;
        },
        .array => |array| {
            if (array.child == u8) return std.mem.eql(u8, a, b);
            for (a, b) |*x, *y| {
                if (!eql(array.child, x, y)) return false;
            }
            return true;
        },
        .@"struct" => |s| {
            if (T == Ring) return eqlRingSince(a, b, 0);
            if (comptime meta.isText(T)) return std.mem.eql(u8, a.slice(), b.slice());
            if (comptime meta.isList(T)) {
                if (a.len != b.len) return false;
                for (a.constSlice(), b.constSlice()) |*x, *y| {
                    if (!eql(T.Item, x, y)) return false;
                }
                return true;
            }
            inline for (s.field_names, s.field_types) |name, F| {
                if (!eql(F, &@field(a.*, name), &@field(b.*, name))) return false;
            }
            return true;
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse noForm(T);
            const tag = std.meta.activeTag(a.*);
            if (tag != std.meta.activeTag(b.*)) return false;
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name)) return eql(F, &@field(a.*, name), &@field(b.*, name));
            }
            // A tag is always one of the union's fields.
            return false;
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noForm(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noForm(T),
        .enum_literal, .spirv => noForm(T),
    }
}

/// Whether two rings hold the same last number and the same events after `since`. Events up to
/// `since` are taken as already compared.
pub fn eqlRingSince(a: *const Ring, b: *const Ring, since: u64) bool {
    if (a.last != b.last) return false;
    var seq = @max(since +| 1, a.oldest());
    while (seq <= a.last) : (seq += 1) {
        const x = a.get(seq) orelse return false;
        const y = b.get(seq) orelse return false;
        if (!eql(api.EventRecord, x, y)) return false;
    }
    return true;
}

/// Whether two states are the same, their events after `since` included.
pub fn eqlStateSince(a: *const State, b: *const State, since: u64) bool {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == Ring) {
            if (!eqlRingSince(&@field(a, name), &@field(b, name), since)) return false;
        } else {
            if (!eql(F, &@field(a, name), &@field(b, name))) return false;
        }
    }
    return true;
}

/// Whether a row of `Row` holds a list, which is then copied only up to its length.
fn rowHoldsList(comptime Row: type) bool {
    return switch (@typeInfo(Row)) {
        .@"struct" => |s| for (s.field_types) |F| {
            if (meta.isList(F)) break true;
        } else false,
        .void, .bool, .int, .@"enum", .@"union", .optional, .array => false,
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noForm(Row),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noForm(Row),
        .enum_literal, .spirv => noForm(Row),
    };
}

/// Makes the table `to` equal `from`, copying only the rows in use.
pub fn copyTable(to: anytype, from: anytype) void {
    const Item = @TypeOf(to.*).Item;
    if (comptime rowHoldsList(Item)) {
        to.len = from.len;
        for (from.constSlice(), to.items[0..from.len]) |*source, *target| meta.copyRow(Item, target, source);
    } else {
        meta.copyList(to, from);
    }
}

/// The slot of the event numbered `seq`.
fn slotOf(seq: u64) usize {
    return @intCast(seq % core.events.capacity);
}

/// Makes `to` equal `from`: every table up to its length, and the events the ring still holds.
pub fn copyState(to: *State, from: *const State) void {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == Ring) {
            to.ring.last = from.ring.last;
            if (from.ring.last > 0) {
                var seq = from.ring.oldest();
                while (seq <= from.ring.last) : (seq += 1) to.ring.slots[slotOf(seq)] = from.ring.slots[slotOf(seq)];
            }
        } else if (comptime meta.isList(F)) {
            copyTable(&@field(to, name), &@field(from, name));
        } else {
            @field(to, name) = @field(from, name);
        }
    }
}

/// Takes `to`, which was a copy of `from` and has since had inputs applied, back to `from`:
/// every table, and only the slots of the ring those inputs wrote.
pub fn rewindState(to: *State, from: *const State) void {
    const info = @typeInfo(State).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (F == Ring) {
            var seq = from.ring.last + 1;
            while (seq <= to.ring.last) : (seq += 1) to.ring.slots[slotOf(seq)] = from.ring.slots[slotOf(seq)];
            to.ring.last = from.ring.last;
        } else if (comptime meta.isList(F)) {
            copyTable(&@field(to, name), &@field(from, name));
        } else {
            @field(to, name) = @field(from, name);
        }
    }
}

/// Makes `view` what a client is sent of `state`, copying only the rows in use.
pub fn project(view: *core.projection.Projection, state: *const State) void {
    view.history = state.history;
    view.seq = state.lastEvent();
    inline for (.{ "computers", "secrets", "attachments", "links", "ports" }) |table| {
        copyTable(&@field(view, table), &@field(state, table));
    }
    view.operations.len = 0;
    // Both tables have as many rows.
    for (state.operations.constSlice()) |*op| {
        view.operations.appendAssumeCapacity(.{ .id = op.id, .computer = op.computer(), .kind = op.kind() });
    }
}

/// Hashes what is written, to tell two encodings apart without holding them.
pub const Fingerprint = struct {
    hasher: std.hash.Wyhash = .init(0x51_10),

    pub fn writeAll(self: *Fingerprint, bytes: []const u8) api.EncodeError!void {
        self.hasher.update(bytes);
    }
};

/// A hash of the encoding of `value`.
pub fn fingerprint(comptime T: type, value: *const T) u64 {
    var w: Fingerprint = .{};
    api.encode(&w, T, value) catch |err| switch (err) {
        // A hash has no end, so it never runs out of space.
        error.NoSpace => {},
    };
    return w.hasher.final();
}

// ---------------------------------------------------------------------------------------------
// Printing
// ---------------------------------------------------------------------------------------------

/// Prints `value` on one line: a text as its bytes, a list as its items, an id as its number.
pub fn print(comptime T: type, value: *const T) void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => std.debug.print("{}", .{value.*}),
        .int => std.debug.print("{d}", .{value.*}),
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => std.debug.print("{d}", .{@backingInt(value.*)}),
            .exhaustive => std.debug.print("{s}", .{@tagName(value.*)}),
        },
        .optional => |o| if (value.*) |*inner| print(o.child, inner) else std.debug.print("none", .{}),
        .array => |array| if (array.child == u8) {
            // A hash: its first bytes tell two apart.
            const shown = @min(array.len, 4);
            for (value[0..shown]) |byte| std.debug.print("{x:0>2}", .{byte});
            if (shown < array.len) std.debug.print("..", .{});
        } else {
            std.debug.print("[", .{});
            for (value, 0..) |*item, i| {
                if (i > 0) std.debug.print(", ", .{});
                print(array.child, item);
            }
            std.debug.print("]", .{});
        },
        .@"struct" => |s| if (comptime meta.isText(T)) {
            const bytes = value.checkedSlice() orelse "<longer than its bound>";
            std.debug.print("\"{s}\"", .{bytes[0..@min(bytes.len, 96)]});
        } else if (comptime meta.isList(T)) {
            std.debug.print("[", .{});
            for (value.constSlice(), 0..) |*item, i| {
                if (i > 0) std.debug.print(", ", .{});
                print(T.Item, item);
            }
            std.debug.print("]", .{});
        } else {
            std.debug.print("{{", .{});
            inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                if (i > 0) std.debug.print(", ", .{});
                std.debug.print("{s}=", .{name});
                print(F, &@field(value.*, name));
            }
            std.debug.print("}}", .{});
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse noForm(T);
            const tag = std.meta.activeTag(value.*);
            std.debug.print("{s}", .{@tagName(tag)});
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name) and F != void) {
                    std.debug.print("(", .{});
                    print(F, &@field(value.*, name));
                    std.debug.print(")", .{});
                }
            }
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noForm(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noForm(T),
        .enum_literal, .spirv => noForm(T),
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "two states are the same exactly when their encodings are" {
    const a = try testing.allocator.create(State);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(State);
    defer testing.allocator.destroy(b);
    core.invariants.fixture(a);
    copyState(b, a);
    try testing.expect(eqlStateSince(a, b, 0));
    try testing.expectEqual(fingerprint(State, a), fingerprint(State, b));

    // What lies past a list's length is no part of the value.
    b.sessions.items[b.sessions.len].id = @fromBackingInt(77);
    try testing.expect(eqlStateSince(a, b, 0));
    try testing.expectEqual(fingerprint(State, a), fingerprint(State, b));

    // One byte of one text, one field of one row and one event each make two states differ.
    b.computers.items[0].name.bytes[0] ^= 1;
    try testing.expect(!eqlStateSince(a, b, 0));
    try testing.expect(fingerprint(State, a) != fingerprint(State, b));
    copyState(b, a);
    b.ports.items[0].state = .closing;
    try testing.expect(!eqlStateSince(a, b, 0));
    copyState(b, a);
    b.ring.slots[slotOf(b.ring.last)].ends_input = false;
    try testing.expect(!eqlStateSince(a, b, 0));
    // The same event, taken as already compared, is not read again.
    try testing.expect(eqlStateSince(a, b, b.ring.last));
}

test "a state goes back to the one it was copied from" {
    const a = try testing.allocator.create(State);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(State);
    defer testing.allocator.destroy(b);
    core.invariants.fixture(a);
    copyState(b, a);
    const event: api.Event = .{ .computer_dropped = .{ .computer = @fromBackingInt(3) } };
    for (0..core.events.capacity + 3) |_| _ = try b.ring.append(&event);
    b.ring.markEnd();
    b.computers.len -= 1;
    b.awake_ns += 5;
    try testing.expect(!eqlStateSince(a, b, 0));
    rewindState(b, a);
    try testing.expect(eqlStateSince(a, b, 0));
}
