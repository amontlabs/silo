//! Receipts (`mvp-api`): what happened in a computer between two of its checkpoints, built from
//! its record and written as Markdown, as JSON lines, or as a bundle of three files. The app's
//! copy and export buttons and `silo receipts export` all come through here, so they produce the
//! same bytes for the same record.
//!
//! A receipt keeps the facts, which the engine saw from outside the computer, apart from the
//! reports, which a program inside said about itself: every report, of whatever kind, is marked
//! unverified and never merged into the facts. The root of the `receipts` module.

const std = @import("std");
const io = @import("io");

const json = io.json;
const Value = std.json.Value;

pub const format_version: u16 = 2;

pub const Format = enum { markdown, jsonl, bundle };

/// One line of the record, read.
pub const Line = struct {
    raw: []const u8,
    seq: u64,
    time: []const u8,
    /// `time`, read.
    time_ns: i64,
    is_fact: bool,
    kind: []const u8,
    object: std.json.ObjectMap,
};

pub const ParseError = error{ Damaged, OutOfMemory };

/// Reads stored lines, one per line of `text`. Everything points into `text` or `arena`. A line
/// is damage unless it is an object with a number, a time `json.rfc3339` writes, a statement
/// that is a fact or a report, and a kind; and a checkpoint's fact names its checkpoint.
pub fn parseLines(arena: std.mem.Allocator, text: []const u8) ParseError![]Line {
    var out: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        const v = std.json.parseFromSliceLeaky(Value, arena, raw, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Damaged,
        };
        const obj = switch (v) {
            .object => |o| o,
            else => return error.Damaged,
        };
        const seq = intField(obj, "seq") orelse return error.Damaged;
        const time = strField(obj, "time") orelse return error.Damaged;
        const is = strField(obj, "is") orelse return error.Damaged;
        const is_fact = if (std.mem.eql(u8, is, "fact")) true else if (std.mem.eql(u8, is, "report")) false else return error.Damaged;
        const kind = strField(obj, "kind") orelse return error.Damaged;
        if (is_fact and std.mem.eql(u8, kind, "computer_checkpoint") and intField(obj, "checkpoint") == null) return error.Damaged;
        try out.append(arena, .{
            .raw = raw,
            .seq = seq,
            .time = time,
            .time_ns = json.parseRfc3339(time) orelse return error.Damaged,
            .is_fact = is_fact,
            .kind = kind,
            .object = obj,
        });
    }
    return out.toOwnedSlice(arena);
}

pub fn strField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = obj.get(name) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn intField(obj: std.json.ObjectMap, name: []const u8) ?u64 {
    const v = obj.get(name) orelse return null;
    return switch (v) {
        .integer => |i| std.math.cast(u64, i),
        else => null,
    };
}

/// A checkpoint as the record saw it taken.
pub const Mark = struct {
    checkpoint: u64,
    /// The position of its line among the lines read.
    index: usize,
    time: []const u8,
    time_ns: i64,
};

/// The checkpoints the record of one computer shows, oldest first. Every checkpoint's fact that
/// `parseLines` read names its checkpoint.
pub fn marks(arena: std.mem.Allocator, lines: []const Line) error{OutOfMemory}![]Mark {
    var out: std.ArrayList(Mark) = .empty;
    for (lines, 0..) |*l, i| {
        if (!l.is_fact or !std.mem.eql(u8, l.kind, "computer_checkpoint")) continue;
        const cp = intField(l.object, "checkpoint") orelse continue;
        try out.append(arena, .{ .checkpoint = cp, .index = i, .time = l.time, .time_ns = l.time_ns });
    }
    return out.toOwnedSlice(arena);
}

pub const Receipt = struct {
    /// A receipt is named by the checkpoint that ends it.
    id: u64,
    computer: []const u8,
    from_checkpoint: ?u64,
    to_checkpoint: u64,
    from_time: ?[]const u8,
    to_time: []const u8,
    /// `from_time` and `to_time`, read.
    from_time_ns: ?i64,
    to_time_ns: i64,
    /// The lines after `from_checkpoint`, up to and with `to_checkpoint`.
    lines: []const Line,
};

pub const BoundsError = error{ UnknownCheckpoint, UnknownReceipt };

/// The receipt that ends at `to`, starting at the checkpoint before it.
pub fn receiptEndingAt(computer: []const u8, lines: []const Line, all: []const Mark, to: u64) BoundsError!Receipt {
    for (all, 0..) |m, i| {
        if (m.checkpoint != to) continue;
        const from: ?Mark = if (i == 0) null else all[i - 1];
        return .{
            .id = to,
            .computer = computer,
            .from_checkpoint = if (from) |f| f.checkpoint else null,
            .to_checkpoint = to,
            .from_time = if (from) |f| f.time else null,
            .to_time = m.time,
            .from_time_ns = if (from) |f| f.time_ns else null,
            .to_time_ns = m.time_ns,
            .lines = lines[if (from) |f| f.index + 1 else 0 .. m.index + 1],
        };
    }
    return error.UnknownReceipt;
}

/// The receipt between two checkpoints of one computer.
pub fn receiptBetween(computer: []const u8, lines: []const Line, all: []const Mark, from: u64, to: u64) BoundsError!Receipt {
    var from_mark: ?Mark = null;
    var to_mark: ?Mark = null;
    for (all) |m| {
        if (m.checkpoint == from) from_mark = m;
        if (m.checkpoint == to) to_mark = m;
    }
    const f = from_mark orelse return error.UnknownCheckpoint;
    const t = to_mark orelse return error.UnknownCheckpoint;
    if (t.index < f.index) return error.UnknownCheckpoint;
    return .{
        .id = to,
        .computer = computer,
        .from_checkpoint = from,
        .to_checkpoint = to,
        .from_time = f.time,
        .to_time = t.time,
        .from_time_ns = f.time_ns,
        .to_time_ns = t.time_ns,
        .lines = lines[f.index + 1 .. t.index + 1],
    };
}

/// Where a fact goes in a receipt.
const Section = enum { model_calls, tool_calls, file_diffs, hosts, gaps, engine };

fn sectionOf(kind: []const u8) Section {
    if (std.mem.eql(u8, kind, "model_call")) return .model_calls;
    if (std.mem.eql(u8, kind, "tool_call")) return .tool_calls;
    if (std.mem.eql(u8, kind, "file_change")) return .file_diffs;
    if (std.mem.eql(u8, kind, "host_reached")) return .hosts;
    if (std.mem.eql(u8, kind, "gap")) return .gaps;
    return .engine;
}

const HostTotal = struct { host: []const u8, bytes_out: u64, bytes_in: u64 };

fn hostTotals(arena: std.mem.Allocator, r: *const Receipt) error{OutOfMemory}![]HostTotal {
    var out: std.ArrayList(HostTotal) = .empty;
    for (r.lines) |*l| {
        if (!l.is_fact or sectionOf(l.kind) != .hosts) continue;
        const host = strField(l.object, "host") orelse continue;
        const bo = intField(l.object, "bytes_out") orelse 0;
        const bi = intField(l.object, "bytes_in") orelse 0;
        for (out.items) |*t| {
            if (std.mem.eql(u8, t.host, host)) {
                t.bytes_out +|= bo;
                t.bytes_in +|= bi;
                break;
            }
        } else try out.append(arena, .{ .host = host, .bytes_out = bo, .bytes_in = bi });
    }
    return out.toOwnedSlice(arena);
}

fn writeRawLine(jw: *json.Stringify, raw: []const u8) json.Error!void {
    try jw.beginWriteRaw();
    try jw.writer.writeAll(raw);
    jw.endWriteRaw();
}

fn writeSection(jw: *json.Stringify, r: *const Receipt, section: Section) json.Error!void {
    try jw.beginArray();
    for (r.lines) |*l| {
        if (l.is_fact and sectionOf(l.kind) == section) try writeRawLine(jw, l.raw);
    }
    try jw.endArray();
}

/// The receipt as one JSON object.
pub fn writeReceiptJson(arena: std.mem.Allocator, jw: *json.Stringify, r: *const Receipt) (json.Error || error{OutOfMemory})!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("kind");
    try jw.write("receipt");
    try jw.objectField("receipt");
    try jw.write(r.id);
    try jw.objectField("computer");
    try jw.write(r.computer);
    try jw.objectField("from_checkpoint");
    try jw.write(r.from_checkpoint);
    try jw.objectField("to_checkpoint");
    try jw.write(r.to_checkpoint);
    try jw.objectField("from_time");
    try jw.write(r.from_time);
    try jw.objectField("to_time");
    try jw.write(r.to_time);
    try jw.objectField("facts");
    try jw.beginObject();
    inline for (.{ .model_calls, .tool_calls, .file_diffs, .gaps, .engine }) |s| {
        try jw.objectField(@tagName(s));
        try writeSection(jw, r, s);
    }
    try jw.objectField("hosts");
    try jw.beginArray();
    for (try hostTotals(arena, r)) |t| {
        try jw.beginObject();
        try jw.objectField("host");
        try jw.write(t.host);
        try jw.objectField("bytes_out");
        try jw.write(t.bytes_out);
        try jw.objectField("bytes_in");
        try jw.write(t.bytes_in);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try jw.objectField("reports");
    try jw.beginArray();
    for (r.lines) |*l| {
        if (!l.is_fact) try writeRawLine(jw, l.raw);
    }
    try jw.endArray();
    try jw.endObject();
}

/// `receipts.list`: every receipt the record of one computer shows, oldest first, whose end
/// falls in `[since, until)`.
pub fn writeList(jw: *json.Stringify, computer: []const u8, all: []const Mark, since_ns: ?i64, until_ns: ?i64) json.Error!void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("receipts");
    try jw.beginArray();
    for (all, 0..) |m, i| {
        if (since_ns) |s| if (m.time_ns < s) continue;
        if (until_ns) |u| if (m.time_ns >= u) continue;
        try jw.beginObject();
        try jw.objectField("receipt");
        try jw.write(m.checkpoint);
        try jw.objectField("computer");
        try jw.write(computer);
        try jw.objectField("from_checkpoint");
        try jw.write(if (i == 0) null else all[i - 1].checkpoint);
        try jw.objectField("to_checkpoint");
        try jw.write(m.checkpoint);
        try jw.objectField("from_time");
        try jw.write(if (i == 0) null else all[i - 1].time);
        try jw.objectField("to_time");
        try jw.write(m.time);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

/// A fact's own fields, without those every line carries, as one JSON object.
pub fn factText(arena: std.mem.Allocator, l: *const Line) error{OutOfMemory}![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const v: Value = .{ .object = try ownFields(arena, l) };
    std.json.Stringify.value(v, .{}, &aw.writer) catch return error.OutOfMemory;
    return aw.written();
}

fn ownFields(arena: std.mem.Allocator, l: *const Line) error{OutOfMemory}!std.json.ObjectMap {
    var rest: std.json.ObjectMap = .empty;
    var it = l.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const common = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };
        for (common) |c| {
            if (std.mem.eql(u8, k, c)) break;
        } else try rest.put(arena, k, e.value_ptr.*);
    }
    return rest;
}

fn writeFactMd(w: *std.Io.Writer, arena: std.mem.Allocator, l: *const Line) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var rest: std.json.ObjectMap = .empty;
    var it = l.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const common = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };
        for (common) |c| {
            if (std.mem.eql(u8, k, c)) break;
        } else try rest.put(arena, k, e.value_ptr.*);
    }
    try w.print("- {s} `{s}` ", .{ l.time, l.kind });
    const v: Value = .{ .object = rest };
    try std.json.Stringify.value(v, .{}, w);
    try w.writeAll("\n");
}

fn writeMdSection(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, title: []const u8, section: Section) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try w.print("\n### {s}\n\n", .{title});
    var any = false;
    for (r.lines) |*l| {
        if (!l.is_fact or sectionOf(l.kind) != section) continue;
        try writeFactMd(w, arena, l);
        any = true;
    }
    if (!any) try w.writeAll("None.\n");
}

/// The receipt as Markdown.
pub fn writeMarkdown(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try w.print("# Receipt {d}\n\n", .{r.id});
    try w.print("- Format: v{d}\n", .{format_version});
    try w.print("- Computer: {s}\n", .{r.computer});
    if (r.from_checkpoint) |f| {
        try w.print("- From checkpoint {d}, {s}\n", .{ f, r.from_time.? });
    } else {
        try w.writeAll("- From the start of the record\n");
    }
    try w.print("- To checkpoint {d}, {s}\n", .{ r.to_checkpoint, r.to_time });

    try w.writeAll("\n## Facts\n\nSeen by Silo from outside the computer.\n");
    try writeMdSection(w, arena, r, "Model calls", .model_calls);
    try writeMdSection(w, arena, r, "Tool calls", .tool_calls);
    try writeMdSection(w, arena, r, "File changes", .file_diffs);
    try w.writeAll("\n### Hosts\n\n");
    const totals = try hostTotals(arena, r);
    if (totals.len == 0) {
        try w.writeAll("None.\n");
    } else {
        try w.writeAll("| Host | Bytes out | Bytes in |\n| --- | --- | --- |\n");
        for (totals) |t| try w.print("| {s} | {d} | {d} |\n", .{ t.host, t.bytes_out, t.bytes_in });
    }
    try writeMdSection(w, arena, r, "Gaps in the record", .gaps);
    try writeMdSection(w, arena, r, "Changes made by Silo", .engine);

    try w.writeAll("\n## Reports (unverified)\n\nWhat programs inside the computer said about themselves. Silo has not checked them.\n\n");
    var any = false;
    for (r.lines) |*l| {
        if (l.is_fact) continue;
        try writeFactMd(w, arena, l);
        any = true;
    }
    if (!any) try w.writeAll("None.\n");

    if (include_diffs) {
        try w.writeAll("\n## Diffs\n\n```json\n");
        try writeDiffsJson(w, r);
        try w.writeAll("\n```\n");
    }
    if (include_record) {
        try w.writeAll("\n## Record\n\n```jsonl\n");
        for (r.lines) |*l| try w.print("{s}\n", .{l.raw});
        try w.writeAll("```\n");
    }
}

fn writeDiffsJson(w: *std.Io.Writer, r: *const Receipt) std.Io.Writer.Error!void {
    var jw: json.Stringify = .{ .writer = w };
    try writeSection(&jw, r, .file_diffs);
}

/// The receipt as JSON lines: the receipt, then with `include_record` each line of its record,
/// then with `include_diffs` its file changes.
pub fn writeJsonl(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var jw: json.Stringify = .{ .writer = w };
    try writeReceiptJson(arena, &jw, r);
    try w.writeAll("\n");
    if (include_record) {
        for (r.lines) |*l| try w.print("{s}\n", .{l.raw});
    }
    if (include_diffs) {
        var dj: json.Stringify = .{ .writer = w };
        try dj.beginObject();
        try dj.objectField("v");
        try dj.write(format_version);
        try dj.objectField("kind");
        try dj.write("diffs");
        try dj.objectField("diffs");
        try writeSection(&dj, r, .file_diffs);
        try dj.endObject();
        try w.writeAll("\n");
    }
}

pub const Bundle = struct {
    receipt_md: []u8,
    /// With `include_record`.
    record_jsonl: ?[]u8,
    /// With `include_diffs`.
    diffs_json: ?[]u8,
};

/// The files of a bundle: `receipt.md`, then `record.jsonl` with `include_record` and
/// `diffs.json` with `include_diffs`.
pub fn bundle(arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) error{OutOfMemory}!Bundle {
    var md: std.Io.Writer.Allocating = .init(arena);
    writeMarkdown(&md.writer, arena, r, false, false) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    var out: Bundle = .{ .receipt_md = md.written(), .record_jsonl = null, .diffs_json = null };
    if (include_record) {
        var rec: std.Io.Writer.Allocating = .init(arena);
        for (r.lines) |*l| rec.writer.print("{s}\n", .{l.raw}) catch return error.OutOfMemory;
        out.record_jsonl = rec.written();
    }
    if (include_diffs) {
        var diffs: std.Io.Writer.Allocating = .init(arena);
        writeDiffsObject(&diffs.writer, r) catch return error.OutOfMemory;
        diffs.writer.writeAll("\n") catch return error.OutOfMemory;
        out.diffs_json = diffs.written();
    }
    return out;
}

/// `{"v":2,"diffs":[...]}`: the file changes of a receipt, with the version of their form.
fn writeDiffsObject(w: *std.Io.Writer, r: *const Receipt) std.Io.Writer.Error!void {
    var jw: json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("diffs");
    try writeSection(&jw, r, .file_diffs);
    try jw.endObject();
}

/// The fields whose text comes from outside the engine: a caller, a program inside a computer,
/// or a host. Every other string value of a line is a word of the engine (a state, a network
/// mode, a kind), never text that can hold a secret's value.
const outside_text_fields = [_][]const u8{ "name", "label", "url", "host", "env_var", "text", "summary", "path", "title", "model", "tool", "command" };

fn isOutsideText(key: []const u8) bool {
    for (outside_text_fields) |f| {
        if (std.mem.eql(u8, key, f)) return true;
    }
    return false;
}

/// The fields every line carries, which the recorder writes itself.
const envelope_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };

fn isEnvelope(key: []const u8) bool {
    for (envelope_fields) |f| {
        if (std.mem.eql(u8, key, f)) return true;
    }
    return false;
}

/// Whether a line was written of an event of the engine: a fact whose source is
/// `engine_event`. Every other line, a report or a fact seen from outside, is text from outside
/// the engine in every field but the envelope.
fn fromEngine(l: *const Line) bool {
    if (!l.is_fact) return false;
    const source = l.object.get("source") orelse return false;
    return switch (source) {
        .object => |o| o.get("engine_event") != null,
        .null, .bool, .integer, .float, .number_string, .string, .array => false,
    };
}

/// Whether the text a line took from outside holds text `holds` finds. A line of an event of
/// the engine is read in the fields of `outside_text_fields`, at any depth: its other strings
/// are the engine's own words, so a short value such as `open` never refuses a clean receipt.
/// Any other line, a report or a fact seen from outside, is read in every field but the
/// envelope, whatever its name: a program inside a computer chooses its fields. The envelope is
/// never read.
pub fn anyString(lines: []const Line, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    for (lines) |*l| {
        const every_field = !fromEngine(l);
        var it = l.object.iterator();
        while (it.next()) |e| {
            if (isEnvelope(e.key_ptr.*)) continue;
            const outside = every_field or isOutsideText(e.key_ptr.*);
            if (valueHolds(e.value_ptr.*, outside, every_field, ctx, holds, 1)) return true;
        }
    }
    return false;
}

fn objectHolds(o: std.json.ObjectMap, every_field: bool, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool, depth: usize) bool {
    // Lines the engine wrote are shallow; a deeper one is refused rather than read further.
    if (depth > 32) return true;
    var it = o.iterator();
    while (it.next()) |e| {
        const outside = every_field or isOutsideText(e.key_ptr.*);
        if (valueHolds(e.value_ptr.*, outside, every_field, ctx, holds, depth + 1)) return true;
    }
    return false;
}

fn valueHolds(v: Value, outside: bool, every_field: bool, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool, depth: usize) bool {
    if (depth > 32) return true;
    return switch (v) {
        .string, .number_string => |s| outside and holds(ctx, s),
        .array => |a| for (a.items) |item| {
            if (valueHolds(item, outside, every_field, ctx, holds, depth + 1)) break true;
        } else false,
        .object => |o| objectHolds(o, every_field, ctx, holds, depth + 1),
        .null, .bool, .integer, .float => false,
    };
}

/// Renders a receipt as `format` into memory from `arena`. A bundle is rendered by `bundle`.
pub fn render(arena: std.mem.Allocator, r: *const Receipt, format: Format, include_record: bool, include_diffs: bool) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    switch (format) {
        .markdown => writeMarkdown(&aw.writer, arena, r, include_record, include_diffs) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        },
        .jsonl, .bundle => writeJsonl(&aw.writer, arena, r, include_record, include_diffs) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        },
    }
    return aw.written();
}

test "a receipt keeps facts apart from what programs said, whatever kind of report they made" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":1}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}
        \\{"v":1,"seq":3,"prev":"00","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"I fixed the tests."}
        \\{"v":1,"seq":4,"prev":"00","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","computer_id":1,"checkpoint":2}
        \\
    ;
    const lines = try parseLines(arena, text);
    const all = try marks(arena, lines);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    const r = try receiptEndingAt("c1", lines, all, 2);
    try std.testing.expectEqual(@as(?u64, 1), r.from_checkpoint);
    const md = try render(arena, &r, .markdown, false, false);
    try std.testing.expect(std.mem.indexOf(u8, md, "| pypi.org | 10 | 2000 |") != null);
    // A report of an old kind, `agent_summary`, is one report among the others: never a section
    // of its own.
    try std.testing.expect(std.mem.indexOf(u8, md, "Agent summary") == null);
    const reports = std.mem.indexOf(u8, md, "## Reports (unverified)").?;
    try std.testing.expect(std.mem.indexOfPos(u8, md, reports, "I fixed the tests.") != null);
    try std.testing.expect(std.mem.indexOf(u8, md[0..reports], "I fixed the tests.") == null);
    const jl = try render(arena, &r, .jsonl, true, true);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, jl[0..std.mem.indexOfScalar(u8, jl, '\n').?], .{});
    try std.testing.expect(parsed.object.get("agent_summary") == null);
    const in_reports = parsed.object.get("reports").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), in_reports.len);
    try std.testing.expectEqualStrings("agent_summary", in_reports[0].object.get("kind").?.string);
    try std.testing.expect(std.mem.startsWith(u8, jl, "{\"v\":2,\"kind\":\"receipt\""));
    // The same record gives the same bytes.
    try std.testing.expectEqualStrings(md, try render(arena, &r, .markdown, false, false));
}

/// A line of the record as the recorder writes it, with `fields` after the common ones.
fn testLine(arena: std.mem.Allocator, seq: u64, time: []const u8, is: []const u8, kind: []const u8, fields: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"v\":1,\"seq\":{d},\"prev\":\"00\",\"time\":\"{s}\",\"computer\":\"c1\",\"source\":{{\"outside\":\"test\"}},\"is\":\"{s}\",\"kind\":\"{s}\"{s}}}\n", .{ seq, time, is, kind, fields });
}

test "a secret in any field of a report or a fact seen from outside is found, and the engine's own words never are" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Probe = struct {
        fn equals(needle: []const u8, text: []const u8) bool {
            return std.mem.indexOf(u8, text, needle) != null;
        }
    };
    const leaking = [_][]const u8{
        // A report of the old kind `agent_summary`, and one of another kind, with the secret in
        // a field no list names.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"agent_summary\",\"text\":\"done\",\"detail\":\"ghp_SECRET\"}\n",
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"progress\",\"steps\":[{\"note\":\"ghp_SECRET\"}]}\n",
        // A fact seen from outside, with the secret in a field no list names.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"pypi.org\",\"via\":\"ghp_SECRET\"}\n",
        // A line of an event of the engine, with the secret in a field that holds outside text.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_added\",\"name\":\"ghp_SECRET\"}\n",
    };
    for (leaking) |text| {
        const lines = try parseLines(arena, text);
        if (!anyString(lines, @as([]const u8, "ghp_SECRET"), Probe.equals)) {
            std.debug.print("not found in: {s}", .{text});
            return error.TestUnexpectedResult;
        }
    }
    // The engine's own words, and the envelope of every line, are never read: a value equal to
    // one of them is not found in a clean record.
    const clean =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"network_mode","mode":"open","state":"stopped"}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"progress","text":"half way"}
        \\
    ;
    const lines = try parseLines(arena, clean);
    for ([_][]const u8{ "open", "stopped", "fact", "report", "probe", "c1", "progress", "network_mode" }) |word| {
        if (anyString(lines, word, Probe.equals)) {
            std.debug.print("found in a clean record: {s}\n", .{word});
            return error.TestUnexpectedResult;
        }
    }
}

test "a line whose time, kind of statement or checkpoint does not read is damage" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good_time = "2026-11-28T10:00:00.000000000Z";
    const Case = struct { time: []const u8 = good_time, is: []const u8 = "fact", kind: []const u8 = "gap", fields: []const u8 = "" };
    for ([_]Case{
        .{ .time = "2026-02-31T00:00:00.000000000Z" },
        .{ .time = "9999-99-99T99:99:99.000000000Z" },
        .{ .time = "2555-01-01T00:00:00.000000000Z" },
        .{ .is = "rumour" },
        .{ .kind = "computer_checkpoint" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":\"two\"" },
    }) |case| {
        const text = try testLine(arena, 1, case.time, case.is, case.kind, case.fields);
        if (parseLines(arena, text)) |_| {
            std.debug.print("read as whole: {s}", .{text});
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.Damaged, err);
    }
}

test "a line that is not a line of the record is damage" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "not json\n",
        "[1,2]\n",
        "{\"v\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":-1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1.5,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":7,\"is\":\"fact\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"kind\":\"gap\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\"}\n",
        // A whole line, then one cut short.
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"fact\",\"kind\":\"gap\"}\n{\"v\":1,\"se\n",
    }) |text| {
        try std.testing.expectError(error.Damaged, parseLines(arena, text));
    }
    // No line at all is an empty record, not damage.
    try std.testing.expectEqual(@as(usize, 0), (try parseLines(arena, "")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseLines(arena, "\n\n")).len);
}

/// Three checkpoints, a host reached twice between the first two, and nothing between the last
/// two.
fn threeCheckpoints(arena: std.mem.Allocator) ![]Line {
    var text: std.ArrayList(u8) = .empty;
    const rows = [_]struct { time: []const u8, is: []const u8, kind: []const u8, fields: []const u8 }{
        .{ .time = "2026-11-28T10:00:00.000000000Z", .is = "fact", .kind = "computer_checkpoint", .fields = ",\"checkpoint\":1" },
        .{ .time = "2026-11-28T10:01:00.000000000Z", .is = "fact", .kind = "host_reached", .fields = ",\"host\":\"pypi.org\",\"bytes_out\":10,\"bytes_in\":20" },
        .{ .time = "2026-11-28T10:02:00.000000000Z", .is = "fact", .kind = "host_reached", .fields = ",\"host\":\"pypi.org\",\"bytes_out\":1,\"bytes_in\":2" },
        .{ .time = "2026-11-28T10:03:00.000000000Z", .is = "report", .kind = "progress", .fields = ",\"text\":\"half way\"" },
        .{ .time = "2026-11-28T10:04:00.000000000Z", .is = "fact", .kind = "computer_checkpoint", .fields = ",\"checkpoint\":2" },
        .{ .time = "2026-11-28T10:05:00.000000000Z", .is = "fact", .kind = "computer_checkpoint", .fields = ",\"checkpoint\":3" },
    };
    for (rows, 1..) |r, seq| try text.appendSlice(arena, try testLine(arena, seq, r.time, r.is, r.kind, r.fields));
    return parseLines(arena, text.items);
}

test "a receipt with nothing in it, and checkpoints the record does not show" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try threeCheckpoints(arena);
    const all = try marks(arena, lines);
    try std.testing.expectEqual(@as(usize, 3), all.len);

    // Between two checkpoints with nothing between them: the checkpoint's own line, and every
    // section says so.
    const r = try receiptEndingAt("c1", lines, all, 3);
    try std.testing.expectEqual(@as(usize, 1), r.lines.len);
    const md = try render(arena, &r, .markdown, false, false);
    try std.testing.expect(std.mem.indexOf(u8, md, "### Hosts\n\nNone.\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "## Reports (unverified)\n\nWhat programs inside the computer said about themselves. Silo has not checked them.\n\nNone.\n") != null);
    // From a checkpoint to itself: no line.
    const same = try receiptBetween("c1", lines, all, 2, 2);
    try std.testing.expectEqual(@as(usize, 0), same.lines.len);
    _ = try render(arena, &same, .jsonl, true, true);
    // The first receipt starts with the record.
    const first = try receiptEndingAt("c1", lines, all, 1);
    try std.testing.expectEqual(@as(?u64, null), first.from_checkpoint);
    try std.testing.expectEqual(@as(usize, 1), first.lines.len);

    try std.testing.expectError(error.UnknownReceipt, receiptEndingAt("c1", lines, all, 4));
    try std.testing.expectError(error.UnknownCheckpoint, receiptBetween("c1", lines, all, 1, 4));
    try std.testing.expectError(error.UnknownCheckpoint, receiptBetween("c1", lines, all, 3, 1));
    try std.testing.expectError(error.UnknownReceipt, receiptEndingAt("c1", &.{}, &.{}, 1));
}

test "the list holds the receipts that end in the range, the start in and the end out" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try threeCheckpoints(arena);
    const all = try marks(arena, lines);
    const at = struct {
        fn ns(t: []const u8) i64 {
            return json.parseRfc3339(t).?;
        }
    }.ns;
    const Case = struct { since: ?i64, until: ?i64, want: []const u64 };
    for ([_]Case{
        .{ .since = null, .until = null, .want = &.{ 1, 2, 3 } },
        .{ .since = at("2026-11-28T10:04:00.000000000Z"), .until = null, .want = &.{ 2, 3 } },
        .{ .since = null, .until = at("2026-11-28T10:04:00.000000000Z"), .want = &.{1} },
        .{ .since = at("2026-11-28T10:04:00.000000000Z"), .until = at("2026-11-28T10:04:00.000000000Z"), .want = &.{} },
        .{ .since = at("2026-11-28T10:06:00.000000000Z"), .until = null, .want = &.{} },
    }) |case| {
        var aw: std.Io.Writer.Allocating = .init(arena);
        var jw: json.Stringify = .{ .writer = &aw.writer };
        try writeList(&jw, "c1", all, case.since, case.until);
        const parsed = try std.json.parseFromSliceLeaky(struct { v: u16, receipts: []const struct { receipt: u64 } }, arena, aw.written(), .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(case.want.len, parsed.receipts.len);
        for (case.want, parsed.receipts) |w, got| try std.testing.expectEqual(w, got.receipt);
    }
}

test "the same record gives the same bytes, in every form" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try threeCheckpoints(arena);
    const all = try marks(arena, lines);
    const r = try receiptEndingAt("c1", lines, all, 2);
    const jl = try render(arena, &r, .jsonl, false, false);
    try std.testing.expectEqualStrings(
        "{\"v\":2,\"kind\":\"receipt\",\"receipt\":2,\"computer\":\"c1\",\"from_checkpoint\":1,\"to_checkpoint\":2," ++
            "\"from_time\":\"2026-11-28T10:00:00.000000000Z\",\"to_time\":\"2026-11-28T10:04:00.000000000Z\"," ++
            "\"facts\":{\"model_calls\":[],\"tool_calls\":[],\"file_diffs\":[],\"gaps\":[],\"engine\":[" ++
            "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-28T10:04:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"test\"},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":2}]," ++
            "\"hosts\":[{\"host\":\"pypi.org\",\"bytes_out\":11,\"bytes_in\":22}]}," ++
            "\"reports\":[{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-28T10:03:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"test\"},\"is\":\"report\",\"kind\":\"progress\",\"text\":\"half way\"}]}\n",
        jl,
    );
    // Every form, rendered twice from records read twice, is the same bytes.
    const again = try threeCheckpoints(arena);
    const r2 = try receiptEndingAt("c1", again, try marks(arena, again), 2);
    for ([_]Format{ .markdown, .jsonl }) |f| {
        for ([_]bool{ false, true }) |rec| for ([_]bool{ false, true }) |diffs| {
            try std.testing.expectEqualStrings(try render(arena, &r, f, rec, diffs), try render(arena, &r2, f, rec, diffs));
        };
    }
    const b1 = try bundle(arena, &r, true, true);
    const b2 = try bundle(arena, &r2, true, true);
    try std.testing.expectEqualStrings(b1.receipt_md, b2.receipt_md);
    try std.testing.expectEqualStrings(b1.record_jsonl.?, b2.record_jsonl.?);
    try std.testing.expectEqualStrings("{\"v\":2,\"diffs\":[]}\n", b1.diffs_json.?);
}
