//! What `silo --json` prints (`silo-command`, `record-queried-with-ordinary-tools`): one JSON
//! object per line, each with `"v":2` first, the form's version (`json.form_version`), written by
//! the engine's one JSON encoder as the C interface writes the same values. A line of the record
//! is printed as the record stores it, with the record's own `"v":1`. `jq` and `grep` read it a
//! line at a time.
//!
//! A time the engine holds in nanoseconds since 1970 is printed twice: as the whole number, in
//! its field `X_ns`, and as RFC 3339 text in UTC with nine digits of fraction, in a field `X`
//! beside it (`created_at` beside `created_at_ns`). A reader that takes every number as a double,
//! as `jq` and JavaScript do, loses the last digits of the number past 2^53; the text keeps them.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const table = @import("table.zig");
const text_mod = @import("text.zig");

const api = engine.api;
const json = io.json;
const Projection = engine.core.projection.Projection;
const Writer = std.Io.Writer;
pub const Error = Writer.Error;

/// One value of the protocol, as one line: `{"v":2,...}`, as `json.writeVersioned` writes it
/// with each time's text beside it.
pub fn line(w: *Writer, comptime T: type, v: *const T) Error!void {
    var jw: json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    switch (@typeInfo(T)) {
        .@"struct" => try writeFields(&jw, T, v),
        .@"union" => try writeUnionFields(&jw, T, v),
        .void, .bool, .int, .@"enum", .optional, .array, .pointer, .float => {
            try jw.objectField("value");
            try writeValue(&jw, T, v);
        },
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set => @compileError("no versioned object holds a " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no versioned object holds a " ++ @typeName(T)),
    }
    try jw.endObject();
    try w.writeAll("\n");
}

/// The name of the RFC 3339 text printed beside a field that holds a time in nanoseconds since
/// 1970: `created_at` beside `created_at_ns`. null for any other field, and for a time on the
/// clock that counts only while the Mac is awake, which names no instant.
pub fn timeTextField(comptime name: []const u8, comptime F: type) ?[]const u8 {
    if (F != i64 and F != ?i64) return null;
    if (!std.mem.endsWith(u8, name, "_ns") or std.mem.indexOf(u8, name, "awake") != null) return null;
    return name[0 .. name.len - "_ns".len];
}

/// A struct whose fields are printed as an object: not a text or a list of the protocol, nor a
/// history, which `json.write` prints as one value.
fn isPlainStruct(comptime T: type) bool {
    return T != api.HistoryId and !text_mod.isText(T) and !text_mod.isList(T);
}

/// Writes `v` as `json.write` does, with each time's text beside it.
fn writeValue(jw: *json.Stringify, comptime T: type, v: *const T) Error!void {
    if (comptime text_mod.isList(T)) {
        try jw.beginArray();
        for (v.constSlice()) |*item| try writeValue(jw, T.Item, item);
        return jw.endArray();
    }
    switch (@typeInfo(T)) {
        .@"struct" => if (comptime isPlainStruct(T)) {
            try jw.beginObject();
            try writeFields(jw, T, v);
            try jw.endObject();
        } else try json.write(jw, T, v),
        .@"union" => {
            try jw.beginObject();
            try writeUnionFields(jw, T, v);
            try jw.endObject();
        },
        .optional => |o| if (v.*) |*inner| try writeValue(jw, o.child, inner) else try jw.write(null),
        .array => |a| if (a.child == u8) try json.write(jw, T, v) else {
            try jw.beginArray();
            for (v) |*item| try writeValue(jw, a.child, item);
            try jw.endArray();
        },
        .void, .bool, .int, .@"enum", .pointer, .float => try json.write(jw, T, v),
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set => @compileError("no JSON form for " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no JSON form for " ++ @typeName(T)),
    }
}

fn writeFields(jw: *json.Stringify, comptime T: type, v: *const T) Error!void {
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, s.field_types) |name, F| {
        try jw.objectField(name);
        try writeValue(jw, F, &@field(v.*, name));
        if (comptime timeTextField(name, F)) |text_name| {
            if (comptime @hasField(T, text_name)) @compileError(@typeName(T) ++ " already has a field " ++ text_name);
            try jw.objectField(text_name);
            const ns: ?i64 = @field(v.*, name);
            if (ns) |t| {
                var buf: [30]u8 = undefined;
                try jw.write(json.rfc3339(&buf, t));
            } else try jw.write(null);
        }
    }
}

fn writeUnionFields(jw: *json.Stringify, comptime T: type, v: *const T) Error!void {
    const u = @typeInfo(T).@"union";
    const Tag = u.tag_type.?;
    // Read apart, so a large union is never copied onto the stack (`api.tagOf`).
    const tag = api.tagOf(T, v);
    try jw.objectField("kind");
    try jw.write(@tagName(tag));
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(Tag, name)) {
            if (comptime F != void) {
                try jw.objectField("data");
                try writeValue(jw, F, api.constCaseOf(T, name, v));
            }
        }
    }
}

/// A line of a union whose case is `kind`, holding what `writeData` writes as its `data`.
fn caseLine(w: *Writer, kind: []const u8, comptime writeData: anytype, data: anytype) Error!void {
    var jw: json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("kind");
    try jw.write(kind);
    try jw.objectField("data");
    try writeData(&jw, data);
    try jw.endObject();
    try w.writeAll("\n");
}

fn writeState(jw: *json.Stringify, p: *const Projection) Error!void {
    try writeValue(jw, Projection, p);
}

fn writeEvent(jw: *json.Stringify, r: *const api.EventRecord) Error!void {
    try writeValue(jw, api.EventRecord, r);
}

fn writeResync(jw: *json.Stringify, rs: *const api.Resync) Error!void {
    try writeValue(jw, api.Resync, rs);
}

/// A string, as `json.writeString` writes every string of the C interface's answers: valid
/// UTF-8, with nothing a terminal reads as a command, and never an array of numbers.
fn writeString(jw: *json.Stringify, s: []const u8) Error!void {
    try json.writeString(jw, s, null);
}

// The lines of `engine follow`, each a case of `table.FollowLine`.

pub fn followState(w: *Writer, p: *const Projection) Error!void {
    try caseLine(w, "state", writeState, p);
}

pub fn followEvent(w: *Writer, r: *const api.EventRecord) Error!void {
    try caseLine(w, "event", writeEvent, r);
}

pub fn followResync(w: *Writer, rs: *const api.Resync) Error!void {
    try caseLine(w, "resync", writeResync, rs);
}

// The line of `receipts export --json`, a case of `table.ExportLine`.

pub fn exportText(w: *Writer, text: []const u8) Error!void {
    try caseLine(w, "text", writeString, text);
}

pub fn exportWritten(w: *Writer, path: []const u8) Error!void {
    try caseLine(w, "written", writeString, path);
}

/// The line an error prints on standard error: `table.ErrorLine`.
pub fn errorLine(w: *Writer, name: []const u8, exit: table.Exit, message: []const u8) Error!void {
    var jw: json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(json.form_version);
    try jw.objectField("error");
    try writeString(&jw, name);
    try jw.objectField("exit");
    try jw.write(@backingInt(exit));
    try jw.objectField("message");
    try writeString(&jw, message);
    try jw.endObject();
    try w.writeAll("\n");
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "every line is one JSON object with its version first" {
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const status: api.EngineStatus = .{ .version = 2, .history = @fromBackingInt(0xabc), .event_seq = @fromBackingInt(4), .recorder_acked_seq = @fromBackingInt(4), .recorder_state = .running, .computers_count = 1 };
    try line(&aw.writer, api.EngineStatus, &status);
    const accepted: api.Accepted = .{ .op = @fromBackingInt(7) };
    try line(&aw.writer, api.Accepted, &accepted);
    try exportText(&aw.writer, "# Receipt 2\n\"quoted\"\n");
    try exportWritten(&aw.writer, "/Users/a/receipt");
    try followResync(&aw.writer, &.{ .history = @fromBackingInt(1), .last_event = @fromBackingInt(9) });
    try errorLine(&aw.writer, "unknown_computer", .refused, "No computer has this id.");
    try testing.expectEqualStrings(
        \\{"v":2,"version":2,"history":"00000000000000000000000000000abc","event_seq":4,"recorder_acked_seq":4,"recorder_state":"running","computers_count":1}
        \\{"v":2,"kind":"op","data":7}
        \\{"v":2,"kind":"text","data":"# Receipt 2\n\"quoted\"\n"}
        \\{"v":2,"kind":"written","data":"/Users/a/receipt"}
        \\{"v":2,"kind":"resync","data":{"history":"00000000000000000000000000000001","last_event":9}}
        \\{"v":2,"error":"unknown_computer","exit":1,"message":"No computer has this id."}
        \\
    , aw.written());
}

test "a time in nanoseconds is printed with its RFC 3339 text beside it, at any depth" {
    var aw: Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const row: api.CheckpointRow = .{ .id = @fromBackingInt(1), .created_at_ns = 1_764_357_641_123_456_789, .trigger = .asked, .label = null, .parent = null };
    try line(&aw.writer, api.CheckpointRow, &row);
    var list: api.CheckpointList = .{ .rows = .{}, .next = null };
    try list.rows.append(row);
    try line(&aw.writer, api.CheckpointList, &list);
    try testing.expectEqualStrings(
        \\{"v":2,"id":1,"created_at_ns":1764357641123456789,"created_at":"2025-11-28T19:20:41.123456789Z","trigger":"asked","label":null,"parent":null}
        \\{"v":2,"rows":[{"id":1,"created_at_ns":1764357641123456789,"created_at":"2025-11-28T19:20:41.123456789Z","trigger":"asked","label":null,"parent":null}],"next":null}
        \\
    , aw.written());
    try testing.expectEqualStrings("created_at", comptime timeTextField("created_at_ns", i64).?);
    try testing.expectEqualStrings("until", comptime timeTextField("until_ns", ?i64).?);
    // A time on the clock that stops while the Mac sleeps names no instant.
    try testing.expectEqual(@as(?[]const u8, null), comptime timeTextField("requested_awake_ns", u64));
    try testing.expectEqual(@as(?[]const u8, null), comptime timeTextField("deadline_awake_ns", ?i64));
}
