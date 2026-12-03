//! The one JSON encoder for what the engine and its client write as text: record lines, receipt
//! exports and the answers of the C interface (`engine-client`: encode, never concatenate). It
//! walks the protocol's types: bounded text becomes a string, a bounded list an array, an id a
//! number, a history id 32 hex digits, a hash 64 hex digits, a word of the state its name, a
//! union an object whose `kind` names its case and whose `data` holds its payload.

const std = @import("std");
const api = @import("engine").api;
const printable = @import("printable.zig");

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

/// Writes a string value, through `filter` when there is one: always a JSON string of valid
/// UTF-8, every control character, DEL, C1 control and invisible character escaped as
/// `\uXXXX`, and every byte that is not UTF-8 written as U+FFFD, so that no text reaches a
/// terminal or a reader of the JSON as a command, and none is written as an array of numbers.
pub fn writeString(jw: *Stringify, text: []const u8, filter: ?Filter) Error!void {
    if (filter) |f| {
        const changed = f.filter_fn(f.ctx, f.gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
        };
        if (changed) |owned| {
            defer {
                std.crypto.secureZero(u8, owned);
                f.gpa.free(owned);
            }
            return writeSafe(jw, owned);
        }
    }
    try writeSafe(jw, text);
}

fn writeSafe(jw: *Stringify, text: []const u8) Error!void {
    try jw.beginWriteRaw();
    try writeStringLiteral(jw.writer, text);
    jw.endWriteRaw();
}

/// `text` as a JSON string, quotes and all, as `writeString` writes it.
pub fn writeStringLiteral(w: *std.Io.Writer, text: []const u8) Error!void {
    try w.writeByte('"');
    var it: printable.Iterator = .{ .bytes = text };
    while (it.next()) |item| switch (item) {
        .byte => try w.writeAll("\\ufffd"),
        .char => |c| switch (c.cp) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => if (printable.isShown(c.cp)) try w.writeAll(c.bytes) else try printable.writeJsonEscape(w, c.cp),
        },
    };
    try w.writeByte('"');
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
    // Read apart, so a large union is never copied onto the stack (`api.tagOf`).
    const tag = api.tagOf(T, v);
    try jw.objectField("kind");
    try jw.write(@tagName(tag));
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(Tag, name)) {
            switch (@typeInfo(F)) {
                .void => {},
                else => {
                    try jw.objectField("data");
                    try writeFiltered(jw, F, api.constCaseOf(T, name, v), filter);
                },
            }
        }
    }
}

/// The version of the form of every JSON object the client writes, the C interface's answers
/// and `silo --json`'s lines: the protocol's own. A record line keeps the record's version.
pub const form_version: u16 = api.version;

/// Writes `v` as one JSON object with its version first, `"v":3`: then a struct's fields, a
/// union's `kind` and `data`, or any other value under `value`. The C interface hands out what
/// it writes, and `silo --json` prints it, so the app and the command read the same objects.
pub fn writeVersioned(jw: *Stringify, comptime T: type, v: *const T) Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(form_version);
    switch (@typeInfo(T)) {
        .@"struct" => try writeFields(jw, T, v),
        .@"union" => try writeUnionFields(jw, T, v),
        .void, .bool, .int, .@"enum", .optional, .array, .pointer, .float => {
            try jw.objectField("value");
            try write(jw, T, v);
        },
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set => @compileError("no versioned object holds a " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no versioned object holds a " ++ @typeName(T)),
    }
    try jw.endObject();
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

/// Reads back a time written by `rfc3339`: exactly its form, digits only, a real date and time
/// of the UTC calendar between 1970 and the last nanosecond an `i64` holds. Anything else is
/// null, never a panic and never another instant.
pub fn parseRfc3339(s: []const u8) ?i64 {
    if (s.len != 30 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != '.' or s[29] != 'Z') return null;
    const year = digits(s[0..4]) orelse return null;
    const month = digits(s[5..7]) orelse return null;
    const mday = digits(s[8..10]) orelse return null;
    const hour = digits(s[11..13]) orelse return null;
    const minute = digits(s[14..16]) orelse return null;
    const second = digits(s[17..19]) orelse return null;
    const frac = digits(s[20..29]) orelse return null;
    if (year < 1970 or month < 1 or month > 12) return null;
    const y: std.time.epoch.Year = @intCast(year);
    const m: std.time.epoch.Month = @fromBackingInt(@as(u4, @intCast(month)));
    if (mday < 1 or mday > std.time.epoch.getDaysInMonth(y, m)) return null;
    if (hour > 23 or minute > 59 or second > 59 or frac >= std.time.ns_per_s) return null;
    var days: u128 = 0;
    var at: std.time.epoch.Year = 1970;
    while (at < y) : (at += 1) days += std.time.epoch.getDaysInYear(at);
    var mi: u4 = 1;
    while (mi < month) : (mi += 1) days += std.time.epoch.getDaysInMonth(y, @fromBackingInt(mi));
    days += mday - 1;
    const secs: u128 = ((days * 24 + hour) * 60 + minute) * 60 + second;
    return std.math.cast(i64, secs * std.time.ns_per_s + frac);
}

/// The number written in `s`, of ASCII digits only.
fn digits(s: []const u8) ?u64 {
    var n: u64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = n * 10 + (ch - '0');
    }
    return n;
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

test "a time that is not a real instant of the clock is refused, never a panic" {
    // Past the year 2262, nanoseconds since 1970 overflow 64 bits.
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2555-01-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("9999-12-31T23:59:59.999999999Z"));
    // Days, hours, minutes and seconds that no calendar has.
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-02-31T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2025-02-29T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T99:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T24:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:60:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:00:60.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-13-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-00-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-00T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("1969-12-31T23:59:59.999999999Z"));
    // Only digits: no sign, no separator.
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("+202-01-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:00:00.000_00000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T00:00:00.-00000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2026-01-01T0 :00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("9999-99-99T99:99:99.000000000Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339(""));

    // Every edge that is real reads back to the time written.
    try std.testing.expectEqual(@as(?i64, 0), parseRfc3339("1970-01-01T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, 951_782_400_000_000_000), parseRfc3339("2000-02-29T00:00:00.000000000Z"));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), parseRfc3339("2262-04-11T23:47:16.854775807Z"));
    try std.testing.expectEqual(@as(?i64, null), parseRfc3339("2262-04-11T23:47:16.854775808Z"));
    var buf: [30]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(3);
    for (0..2000) |_| {
        const t = prng.random().intRangeAtMost(i64, 0, std.math.maxInt(i64));
        try std.testing.expectEqual(@as(?i64, t), parseRfc3339(rfc3339(&buf, t)));
    }
}

test "a string is written as JSON of valid UTF-8 that shows no control or invisible character" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: Stringify = .{ .writer = &aw.writer };
    try jw.beginArray();
    for ([_][]const u8{
        "ok\xffbad",              "c1:\xc2\x9b",         "bidi:\u{202e}",       "del:\x7f",
        "esc:\x1b \"q\" \\ \n\t", "tag:\u{e0041}",       "caf\u{e9} \u{1f600}", "cut:\xe2\x80",
        "zw:\u{200b}\u{feff}",    "ls:\u{2028}\u{2029}", "shy:\u{ad}",
    }) |text| try writeString(&jw, text, null);
    try jw.endArray();
    try std.testing.expectEqualStrings(
        \\["ok\ufffdbad","c1:\u009b","bidi:\u202e","del:\u007f","esc:\u001b \"q\" \\ \n\t","tag:\udb40\udc41","café 😀","cut:\ufffd\ufffd","zw:\u200b\ufeff","ls:\u2028\u2029","shy:\u00ad"]
    , aw.written());
    // A Text of the protocol goes the same way.
    const label = try api.Label.init("x\xc2\x9by");
    const out = try alloc(gpa, api.Label, &label);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("\"x\\u009by\"", out);
}
