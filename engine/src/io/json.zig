//! The one JSON encoder for what the engine and its client write as text: record lines, receipt
//! exports and the answers of the C interface (`engine-client`: encode, never concatenate). It
//! walks the protocol's types: bounded text becomes a string, a bounded list an array, an id a
//! number, a history id 32 hex digits, a hash 64 hex digits, a word of the state its name, a
//! union an object whose `kind` names its case and whose `data` holds its payload.

const std = @import("std");
const api = @import("engine").api;

pub const Stringify = std.json.Stringify;
pub const Error = Stringify.Error;

fn isText(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "capacity") and !@hasDecl(T, "Item") and @hasField(T, "bytes");
}

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "capacity") and @hasDecl(T, "Item");
}

pub fn writeHex(jw: *Stringify, bytes: []const u8) Error!void {
    var buf: [128]u8 = undefined;
    std.debug.assert(bytes.len * 2 <= buf.len);
    const hex = std.fmt.bufPrint(&buf, "{x}", .{bytes}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.WriteFailed,
    };
    try jw.write(hex);
}

pub fn writeHistory(jw: *Stringify, h: api.HistoryId) Error!void {
    var buf: [32]u8 = undefined;
    const hex = std.fmt.bufPrint(&buf, "{x:0>32}", .{@backingInt(h)}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.WriteFailed,
    };
    try jw.write(hex);
}

/// Rewrites the text of string values before they are written, to take out what must never be
/// written down. Only string values pass through it: keys, numbers and the words of the state
/// are never touched, so the JSON stays whole.
pub const Filter = struct {
    ctx: *const anyopaque,
    /// `text` with what must not be written taken out, in memory from `gpa` that the caller
    /// wipes and frees, or null when nothing in it changes.
    filter_fn: *const fn (ctx: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8,
    gpa: std.mem.Allocator,
};

/// Writes a string value, through `filter` when there is one.
pub fn writeString(jw: *Stringify, text: []const u8, filter: ?Filter) Error!void {
    if (filter) |f| {
        const changed = f.filter_fn(f.ctx, f.gpa, text) catch return error.WriteFailed;
        if (changed) |owned| {
            defer {
                std.crypto.secureZero(u8, owned);
                f.gpa.free(owned);
            }
            return jw.write(owned);
        }
    }
    try jw.write(text);
}

/// Writes `v` as one JSON value.
pub fn write(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    return writeFiltered(jw, T, v, null);
}

/// Writes `v` as one JSON value, its string values through `filter`.
pub fn writeFiltered(jw: *Stringify, comptime T: type, v: *const T, filter: ?Filter) Error!void {
    if (T == api.HistoryId) return writeHistory(jw, v.*);
    if (comptime isText(T)) return writeString(jw, v.slice(), filter);
    if (comptime isList(T)) {
        try jw.beginArray();
        for (v.constSlice()) |*item| try writeFiltered(jw, T.Item, item, filter);
        return jw.endArray();
    }
    switch (@typeInfo(T)) {
        .void => try jw.write(null),
        .bool, .int => try jw.write(v.*),
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => try jw.write(@backingInt(v.*)),
            .exhaustive => try jw.write(@tagName(v.*)),
        },
        .optional => |o| if (v.*) |*inner| try writeFiltered(jw, o.child, inner, filter) else try jw.write(null),
        .array => |a| if (a.child == u8) {
            try writeHex(jw, v);
        } else {
            try jw.beginArray();
            for (v) |*item| try writeFiltered(jw, a.child, item, filter);
            try jw.endArray();
        },
        .@"struct" => {
            try jw.beginObject();
            try writeFieldsFiltered(jw, T, v, filter);
            try jw.endObject();
        },
        .@"union" => {
            try jw.beginObject();
            try writeUnionFieldsFiltered(jw, T, v, filter);
            try jw.endObject();
        },
        else => @compileError("no JSON form for " ++ @typeName(T)),
    }
}

/// Writes the fields of a struct into an object already begun.
pub fn writeFields(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    return writeFieldsFiltered(jw, T, v, null);
}

pub fn writeFieldsFiltered(jw: *Stringify, comptime T: type, v: *const T, filter: ?Filter) Error!void {
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, s.field_types) |name, F| {
        try jw.objectField(name);
        try writeFiltered(jw, F, &@field(v.*, name), filter);
    }
}

/// Writes `"kind"`, the name of a union's case, and `"data"`, its payload, into an object
/// already begun. A case with no payload has no `"data"`. The payload has an object of its own,
/// so a field of it named `kind` never repeats the case's.
pub fn writeUnionFields(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    return writeUnionFieldsFiltered(jw, T, v, null);
}

pub fn writeUnionFieldsFiltered(jw: *Stringify, comptime T: type, v: *const T, filter: ?Filter) Error!void {
    const u = @typeInfo(T).@"union";
    const Tag = u.tag_type.?;
    const tag = std.meta.activeTag(v.*);
    try jw.objectField("kind");
    try jw.write(@tagName(tag));
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(Tag, name)) {
            switch (@typeInfo(F)) {
                .void => {},
                else => {
                    try jw.objectField("data");
                    try writeFiltered(jw, F, &@field(v.*, name), filter);
                },
            }
        }
    }
}

/// Encodes `v` as one JSON value into memory the caller frees.
pub fn alloc(gpa: std.mem.Allocator, comptime T: type, v: *const T) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    write(&jw, T, v) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return aw.toOwnedSlice();
}

/// Writes the RFC 3339 form of a wall-clock time, with nanoseconds, in UTC.
pub fn rfc3339(buf: *[30]u8, wall_ns: i64) []const u8 {
    const ns: u64 = if (wall_ns < 0) 0 else @intCast(wall_ns);
    const secs = ns / std.time.ns_per_s;
    const frac = ns % std.time.ns_per_s;
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}Z", .{
        yd.year,
        md.month.numeric(),
        @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
        frac,
    }) catch |err| switch (err) {
        error.NoSpaceLeft => buf[0..0],
    };
}

/// Reads back a time written by `rfc3339`.
pub fn parseRfc3339(s: []const u8) ?i64 {
    if (s.len != 30 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != '.' or s[29] != 'Z') return null;
    const year = std.fmt.parseInt(u16, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const mday = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u64, s[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(u64, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(u64, s[17..19], 10) catch return null;
    const frac = std.fmt.parseInt(u64, s[20..29], 10) catch return null;
    if (year < 1970 or month < 1 or month > 12 or mday < 1 or mday > 31) return null;
    var days: u64 = 0;
    var y: u16 = 1970;
    while (y < year) : (y += 1) days += std.time.epoch.getDaysInYear(y);
    var m: u4 = 1;
    while (m < month) : (m += 1) {
        days += std.time.epoch.getDaysInMonth(year, @fromBackingInt(m));
    }
    days += mday - 1;
    const total = ((days * 24 + hour) * 60 + minute) * 60 + second;
    return std.math.cast(i64, total * std.time.ns_per_s + frac);
}

test "a union, a history and a time" {
    const gpa = std.testing.allocator;
    const ev: api.Event = .{ .computer_state = .{ .computer = @fromBackingInt(3), .state = .running } };
    const s = try alloc(gpa, api.Event, &ev);
    defer gpa.free(s);
    try std.testing.expectEqualStrings("{\"kind\":\"computer_state\",\"data\":{\"computer\":3,\"state\":\"running\"}}", s);
    // A payload's own `kind` never repeats the case's.
    const op: api.Event = .{ .operation_started = .{ .op = @fromBackingInt(1), .computer = null, .kind = .setup, .holds_computer = true } };
    const os = try alloc(gpa, api.Event, &op);
    defer gpa.free(os);
    try std.testing.expectEqualStrings("{\"kind\":\"operation_started\",\"data\":{\"op\":1,\"computer\":null,\"kind\":\"setup\",\"holds_computer\":true}}", os);

    const h: api.HistoryId = @fromBackingInt(0xabc);
    const hs = try alloc(gpa, api.HistoryId, &h);
    defer gpa.free(hs);
    try std.testing.expectEqualStrings("\"00000000000000000000000000000abc\"", hs);

    var buf: [30]u8 = undefined;
    const t = rfc3339(&buf, 1_764_357_641_123_456_789);
    try std.testing.expectEqualStrings("2025-11-28T19:20:41.123456789Z", t);
    try std.testing.expectEqual(@as(?i64, 1_764_357_641_123_456_789), parseRfc3339(t));
}
