//! What `silo --json` prints (`silo-command`, `record-queried-with-ordinary-tools`): one JSON
//! object per line, each with `"v":2` first, the form's version (`json.form_version`), written by
//! the engine's one JSON encoder as the C interface writes the same values. A line of the record
//! is printed as the record stores it, with the record's own `"v":1`. `jq` and `grep` read it a
//! line at a time.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const table = @import("table.zig");

const api = engine.api;
const json = io.json;
const Projection = engine.core.projection.Projection;
const Writer = std.Io.Writer;
pub const Error = Writer.Error;

/// One value of the protocol, as one line: `{"v":2,...}`.
pub fn line(w: *Writer, comptime T: type, v: *const T) Error!void {
    var jw: json.Stringify = .{ .writer = w };
    try json.writeVersioned(&jw, T, v);
    try w.writeAll("\n");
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
    try json.write(jw, Projection, p);
}

fn writeEvent(jw: *json.Stringify, r: *const api.EventRecord) Error!void {
    try json.write(jw, api.EventRecord, r);
}

fn writeResync(jw: *json.Stringify, rs: *const api.Resync) Error!void {
    try json.write(jw, api.Resync, rs);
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
