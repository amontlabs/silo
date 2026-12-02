//! Receipts (`mvp-api`): what happened in a computer between two of its checkpoints, built from
//! its record and written as Markdown, as JSON lines, or as a bundle of three files. The app's
//! copy and export buttons and `silo receipts export` all come through here, so they produce the
//! same bytes for the same record.
//!
//! A receipt keeps the facts, which the engine saw from outside the computer, apart from the
//! reports, which a program inside said about itself: every report, of whatever kind, is marked
//! unverified and never merged into the facts.
//!
//! Every text a receipt takes from the record is written escaped (`io/printable.zig`): no control
//! character, C1 control, DEL, byte that is not UTF-8, or bidi or other invisible character
//! reaches whoever reads an export, in a terminal or elsewhere, as it is. The root of the
//! `receipts` module.

const std = @import("std");
const io = @import("io");

const json = io.json;
const printable = io.printable;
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
/// is damage unless it is an object with no field twice at any depth, with a number, a time
/// `json.rfc3339` writes, a statement that is a fact or a report, and a kind; and a checkpoint's
/// fact names its checkpoint.
pub fn parseLines(arena: std.mem.Allocator, text: []const u8) ParseError![]Line {
    var out: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        // A field twice is damage: the text of one would hide behind the other, where the check
        // for a secret's value never reads it.
        const v = std.json.parseFromSliceLeaky(Value, arena, raw, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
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
    /// The lines after `from_checkpoint`, up to and with `to_checkpoint`; none when they are
    /// handed to a writer by a source of their own, a line at a time.
    lines: []const Line,
};

/// A source of a receipt's lines, oldest first, as a writer reads them, as many times as it
/// needs: `rewind()` starts again, `next()` hands out the next line, valid until the next call,
/// and `scratch()` is memory for what a writer makes of that line, valid as long. `SliceSource`
/// hands out lines held in memory; the engine's export reads them from the record, a few blocks
/// at a time, so that an export holds a part of its span, never all of it.
pub const SliceSource = struct {
    lines: []const Line,
    arena: std.mem.Allocator,
    at: usize = 0,

    pub fn rewind(src: *SliceSource) void {
        src.at = 0;
    }

    pub fn next(src: *SliceSource) error{}!?*const Line {
        if (src.at == src.lines.len) return null;
        src.at += 1;
        return &src.lines[src.at - 1];
    }

    pub fn scratch(src: *SliceSource) std.mem.Allocator {
        return src.arena;
    }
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

/// The most counts a checkpoint's line names a cutoff for: one per source, and more than there
/// are sources.
pub const cutoffs_max = 16;

/// For one count of a source, the number of the last line before a checkpoint's moment.
pub const Cutoff = struct { count: u64, last: u64 };

/// The cutoffs a checkpoint's line names in `source_counts`, if any.
pub const Cutoffs = struct {
    items: [cutoffs_max]Cutoff = undefined,
    len: usize = 0,

    pub fn of(l: *const Line) Cutoffs {
        var out: Cutoffs = .{};
        const v = l.object.get("source_counts") orelse return out;
        const arr = switch (v) {
            .array => |a| a,
            else => return out,
        };
        for (arr.items) |item| {
            if (out.len == cutoffs_max) break;
            const o = switch (item) {
                .object => |o| o,
                else => continue,
            };
            out.items[out.len] = .{ .count = intField(o, "count") orelse continue, .last = intField(o, "last") orelse continue };
            out.len += 1;
        }
        return out;
    }

    pub fn get(c: *const Cutoffs, count: u64) ?u64 {
        for (c.items[0..c.len]) |cut| if (cut.count == count) return cut.last;
        return null;
    }
};

/// The count and number of a line a source numbered: `"count":{"id":...,"n":...}`.
pub const Counted = struct { count: u64, n: u64 };

pub fn countedOf(l: *const Line) ?Counted {
    const v = l.object.get("count") orelse return null;
    const o = switch (v) {
        .object => |o| o,
        else => return null,
    };
    return .{ .count = intField(o, "id") orelse return null, .n = intField(o, "n") orelse return null };
}

/// Whether `l`, read in a stretch that ends at a checkpoint whose line names `end_cuts`, belongs
/// in it (`receipts-of-work`: the cut at a checkpoint holds for every source, at the moment). A
/// line of a count the checkpoint names a cutoff for belongs by its number: at most the cutoff,
/// and past the cutoff the stretch's first checkpoint names for that count, if it names one,
/// else past `after_seq`. A line of a count the first checkpoint names and the last does not,
/// which closed between them, belongs when it is past the first's cutoff, wherever it is. Every
/// other line belongs by its place: past `after_seq`.
pub fn inStretch(l: *const Line, after_seq: u64, from_cuts: *const Cutoffs, end_cuts: *const Cutoffs) bool {
    if (countedOf(l)) |c| {
        const before = from_cuts.get(c.count);
        if (end_cuts.get(c.count)) |last| {
            if (c.n > last) return false;
            if (before) |b| return c.n > b;
            return l.seq > after_seq;
        }
        if (before) |b| return c.n > b;
    }
    return l.seq > after_seq;
}

/// Whether a stretch is cut by numbers: either of its checkpoints names a cutoff.
pub fn cutByNumbers(from_cuts: *const Cutoffs, end_cuts: *const Cutoffs) bool {
    return from_cuts.len > 0 or end_cuts.len > 0;
}

/// A checkpoint the record shows taken, read as the engine's receipts read it: the parent its
/// line names (the checkpoint taken before it when the line names none, as lines written before
/// they named one), and, when it was taken after going back to its parent, the place of the line
/// that says so.
pub const Causal = struct {
    mark: Mark,
    parent: ?u64,
    restored_at: ?usize,
};

/// The checkpoints of `lines` taken, oldest first, each with its parent. A line of a checkpoint
/// with no `taken`, or with `taken` false, says the computer went back to it.
pub fn causalMarks(arena: std.mem.Allocator, lines: []const Line) ParseError![]Causal {
    var out: std.ArrayList(Causal) = .empty;
    var restored_at: ?usize = null;
    var restored_to: ?u64 = null;
    for (lines, 0..) |*l, i| {
        if (!l.is_fact or !std.mem.eql(u8, l.kind, "computer_checkpoint")) continue;
        const cp = intField(l.object, "checkpoint") orelse continue;
        const taken = if (l.object.get("taken")) |v| v == .bool and v.bool else false;
        if (!taken) {
            restored_at = i;
            restored_to = cp;
            continue;
        }
        const parent: ?u64 = if (l.object.get("parent")) |v| switch (v) {
            .null => null,
            .integer => |n| if (n > 0) @intCast(n) else return error.Damaged,
            .bool, .float, .number_string, .string, .array, .object => return error.Damaged,
        } else if (out.items.len > 0) out.items[out.items.len - 1].mark.checkpoint else null;
        try out.append(arena, .{
            .mark = .{ .checkpoint = cp, .index = i, .time = l.time, .time_ns = l.time_ns },
            .parent = parent,
            .restored_at = if (parent != null and parent == restored_to) restored_at else null,
        });
    }
    return out.toOwnedSlice(arena);
}

fn causalOf(all: []const Causal, checkpoint: u64) ?Causal {
    for (all) |c| if (c.mark.checkpoint == checkpoint) return c;
    return null;
}

pub const AlongError = BoundsError || error{ OutOfMemory, Damaged };

/// The receipt that runs to `to` from `from` along the parents the checkpoints' lines name
/// (`receipts-of-work`): from `to`'s own parent when `from` is null. It holds, oldest first, the
/// lines of each stretch on the way: those after a checkpoint's parent, or from the line that
/// says the computer went back to it, up to and with the checkpoint's line. A `from` that is not
/// on the way, as a sibling fork's, is `UnknownCheckpoint`.
pub fn receiptAlong(arena: std.mem.Allocator, computer: []const u8, lines: []const Line, all: []const Causal, from: ?u64, to: u64) AlongError!Receipt {
    const end = causalOf(all, to) orelse return if (from == null) error.UnknownReceipt else error.UnknownCheckpoint;
    const start: ?Causal = if (from) |f|
        causalOf(all, f) orelse return error.UnknownCheckpoint
    else if (end.parent) |p| causalOf(all, p) else null;
    const start_at: ?usize = if (start) |s| s.mark.index else null;
    var stretches: std.ArrayList([]const Line) = .empty;
    var count: usize = 0;
    var at = end;
    while (start_at == null or at.mark.index != start_at.?) {
        if (start_at != null and at.mark.index < start_at.?) return error.UnknownCheckpoint;
        const previous: ?Causal = if (at.parent) |p| causalOf(all, p) else null;
        if (previous) |p| if (p.mark.index >= at.mark.index) return error.Damaged;
        if (start_at) |s| if (previous == null or previous.?.mark.index < s) return error.UnknownCheckpoint;
        const after_previous: usize = if (previous) |p| p.mark.index + 1 else 0;
        const first = @max(after_previous, at.restored_at orelse 0);
        const end_cuts: Cutoffs = .of(&lines[at.mark.index]);
        const from_cuts: Cutoffs = if (previous) |p| .of(&lines[p.mark.index]) else .{};
        if (!cutByNumbers(&from_cuts, &end_cuts)) {
            try stretches.append(arena, lines[first .. at.mark.index + 1]);
            count += at.mark.index + 1 - first;
        } else {
            // Lines of the stretch before, back to its own first line and never across a
            // restore, may belong here by their numbers.
            const before_previous: usize = if (previous) |p| (if (p.parent) |pp| (if (causalOf(all, pp)) |q| q.mark.index + 1 else 0) else 0) else 0;
            const window_first = @max(before_previous, at.restored_at orelse 0);
            const after_seq: u64 = if (first == 0) 0 else lines[first - 1].seq;
            var kept: std.ArrayList(Line) = .empty;
            for (lines[window_first .. at.mark.index + 1]) |*l| {
                if (inStretch(l, after_seq, &from_cuts, &end_cuts)) try kept.append(arena, l.*);
            }
            try stretches.append(arena, kept.items);
            count += kept.items.len;
        }
        at = previous orelse break;
    }
    const out = try arena.alloc(Line, count);
    var n: usize = 0;
    var i = stretches.items.len;
    while (i > 0) {
        i -= 1;
        @memcpy(out[n..][0..stretches.items[i].len], stretches.items[i]);
        n += stretches.items[i].len;
    }
    return .{
        .id = to,
        .computer = computer,
        .from_checkpoint = if (start) |s| s.mark.checkpoint else null,
        .to_checkpoint = to,
        .from_time = if (start) |s| s.mark.time else null,
        .to_time = end.mark.time,
        .from_time_ns = if (start) |s| s.mark.time_ns else null,
        .to_time_ns = end.mark.time_ns,
        .lines = out,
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

/// The bytes each host was sent and sent back, in the order the hosts were first reached. Each
/// host is found by its name in a map: a receipt of many hosts costs its lines, never its lines
/// times its hosts.
/// A host's name is kept from `arena`: the line it came on may not outlive the next.
fn hostTotals(arena: std.mem.Allocator, src: anytype) ![]HostTotal {
    var out: std.ArrayList(HostTotal) = .empty;
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    src.rewind();
    while (try src.next()) |l| {
        if (!l.is_fact or sectionOf(l.kind) != .hosts) continue;
        const host = strField(l.object, "host") orelse continue;
        const bo = intField(l.object, "bytes_out") orelse 0;
        const bi = intField(l.object, "bytes_in") orelse 0;
        if (at.get(host)) |i| {
            const t = &out.items[i];
            t.bytes_out +|= bo;
            t.bytes_in +|= bi;
        } else {
            const kept = try arena.dupe(u8, host);
            try at.put(arena, kept, out.items.len);
            try out.append(arena, .{ .host = kept, .bytes_out = bo, .bytes_in = bi });
        }
    }
    return out.toOwnedSlice(arena);
}

/// Writes a line of the record as it is stored, but for what must not reach a terminal.
fn writeRawLine(jw: *json.Stringify, raw: []const u8) json.Error!void {
    try jw.beginWriteRaw();
    try printable.writeSafeJson(jw.writer, raw);
    jw.endWriteRaw();
}

fn writeText(jw: *json.Stringify, text: []const u8) json.Error!void {
    try json.writeString(jw, text, null);
}

fn writeOptText(jw: *json.Stringify, text: ?[]const u8) json.Error!void {
    if (text) |t| try writeText(jw, t) else try jw.write(null);
}

/// Writes a value a line of the record holds, as JSON, but for what must not reach a terminal.
fn writeValueJson(w: *std.Io.Writer, arena: std.mem.Allocator, v: Value) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var aw: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(v, .{}, &aw.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    try printable.writeSafeJson(w, aw.written());
}

fn writeSection(jw: *json.Stringify, src: anytype, section: Section) !void {
    try jw.beginArray();
    src.rewind();
    while (try src.next()) |l| {
        if (l.is_fact and sectionOf(l.kind) == section) try writeRawLine(jw, l.raw);
    }
    try jw.endArray();
}

/// The receipt as one JSON object.
pub fn writeReceiptJson(arena: std.mem.Allocator, jw: *json.Stringify, r: *const Receipt) (json.Error || error{OutOfMemory})!void {
    var src: SliceSource = .{ .lines = r.lines, .arena = arena };
    return writeReceiptJsonFrom(arena, jw, r, &src);
}

/// The receipt as one JSON object, its lines from `src`.
pub fn writeReceiptJsonFrom(arena: std.mem.Allocator, jw: *json.Stringify, r: *const Receipt, src: anytype) !void {
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("kind");
    try jw.write("receipt");
    try jw.objectField("receipt");
    try jw.write(r.id);
    try jw.objectField("computer");
    try writeText(jw, r.computer);
    try jw.objectField("from_checkpoint");
    try jw.write(r.from_checkpoint);
    try jw.objectField("to_checkpoint");
    try jw.write(r.to_checkpoint);
    try jw.objectField("from_time");
    try writeOptText(jw, r.from_time);
    try jw.objectField("to_time");
    try writeText(jw, r.to_time);
    try jw.objectField("facts");
    try jw.beginObject();
    inline for (.{ .model_calls, .tool_calls, .file_diffs, .gaps, .engine }) |s| {
        try jw.objectField(@tagName(s));
        try writeSection(jw, src, s);
    }
    try jw.objectField("hosts");
    try jw.beginArray();
    for (try hostTotals(arena, src)) |t| {
        try jw.beginObject();
        try jw.objectField("host");
        try writeText(jw, t.host);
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
    src.rewind();
    while (try src.next()) |l| {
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
        try writeText(jw, computer);
        try jw.objectField("from_checkpoint");
        try jw.write(if (i == 0) null else all[i - 1].checkpoint);
        try jw.objectField("to_checkpoint");
        try jw.write(m.checkpoint);
        try jw.objectField("from_time");
        try writeOptText(jw, if (i == 0) null else all[i - 1].time);
        try jw.objectField("to_time");
        try writeText(jw, m.time);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

/// A fact's own fields, without those every line carries, as one JSON object.
pub fn factText(arena: std.mem.Allocator, l: *const Line) error{OutOfMemory}![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const v: Value = .{ .object = try ownFields(arena, l) };
    writeValueJson(&aw.writer, arena, v) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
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

/// A fact or a report as one item of a list: its time, then its kind and its own fields, each
/// as code. They hold text from outside the engine (a URL, a host, a kind a program chose), and
/// none of it is read as Markdown or HTML.
fn writeFactMd(w: *std.Io.Writer, arena: std.mem.Allocator, l: *const Line) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try w.writeAll("- ");
    try writeProse(w, l.time);
    try w.writeAll(" ");
    if (l.is_fact and std.mem.eql(u8, l.kind, "computer_checkpoint")) {
        const taken = l.object.get("taken");
        if (taken != null and taken.? == .bool and !taken.?.bool) {
            if (intField(l.object, "checkpoint")) |checkpoint| {
                if (intField(l.object, "parent")) |parent| {
                    try w.print("went back to `#{d}` from `#{d}`\n", .{ checkpoint, parent });
                    return;
                }
            }
        }
    }
    try writeCode(w, l.kind, .inline_text);
    try w.writeAll(" ");
    try writeCode(w, try factText(arena, l), .inline_text);
    try w.writeAll("\n");
}

/// Where a code span of Markdown is written: in running text, or in a cell of a table, which
/// reads `|` as the end of the cell even inside code.
const CodePlace = enum { inline_text, cell };

/// Writes `text` as one code span of Markdown: nothing in it is read as HTML, a link, emphasis or
/// the start of a block. Its fence is one backtick longer than the longest run of backticks in
/// it, so that no run of them ends the span. A space goes inside each end of the fence when the
/// text is empty, when it starts or ends with a backtick, which would join the fence, or when it
/// starts and ends with a space and is not all spaces: Markdown takes one space off each end of
/// such a span, and so takes off the added ones.
///
/// Every character `printable` does not show as it is (a control, DEL, a C1 control, U+0085,
/// U+2028, U+2029 or another invisible character) is written as its JSON escape, and a byte that
/// is not UTF-8 as that of U+FFFD: the span never ends its line, nothing in it reaches a terminal
/// as it is, and a fact's JSON stays JSON. So is `<`, which no reader then takes for HTML even
/// where it would not see the span. In a cell, `|` is written as its JSON escape too: with no `|`
/// left in the span, no reader ends the cell inside it, whether or not it counts the backslashes
/// before a `\|`.
fn writeCode(w: *std.Io.Writer, text: []const u8, place: CodePlace) std.Io.Writer.Error!void {
    var longest: usize = 0;
    var run: usize = 0;
    for (text) |c| {
        run = if (c == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    const ticked = text.len > 0 and (text[0] == '`' or text[text.len - 1] == '`');
    const spaced = text.len > 0 and text[0] == ' ' and text[text.len - 1] == ' ' and std.mem.trim(u8, text, " ").len > 0;
    const pad = text.len == 0 or ticked or spaced;
    try w.splatByteAll('`', longest + 1);
    if (pad) try w.writeByte(' ');
    var it: printable.Iterator = .{ .bytes = text };
    while (it.next()) |item| switch (item) {
        .byte => try w.writeAll("\\ufffd"),
        .char => |ch| if (!printable.isShown(ch.cp) or ch.cp == '<' or (place == .cell and ch.cp == '|')) {
            try printable.writeJsonEscape(w, ch.cp);
        } else try w.writeAll(ch.bytes),
    };
    if (pad) try w.writeByte(' ');
    try w.splatByteAll('`', longest + 1);
}

/// Writes text from the record as Markdown that holds no HTML: escaped as `printable.writeEscaped`
/// escapes it, so nothing reaches a terminal as it is, and every `<` and `&` written `&lt;` and
/// `&amp;`, which every reader shows as `<` and `&`. No tag in it closes the block it is in, nor
/// opens another. Its Markdown stays: a backslash escapes what follows it, as the text meant. The
/// text's own `\<` and `\&` are such characters, written as their entity without the backslash,
/// which some readers would take as escaping the entity and others would show; its `\\` stays an
/// escaped backslash, which escapes nothing after it.
fn writeProse(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const escaped = text[i] == '\\' and i + 1 < text.len;
        if (escaped and text[i + 1] == '\\') {
            i += 2;
            continue;
        }
        const entity: []const u8 = switch (if (escaped) text[i + 1] else text[i]) {
            '<' => "&lt;",
            '&' => "&amp;",
            else => {
                i += 1;
                continue;
            },
        };
        try printable.writeEscaped(w, text[start..i]);
        try w.writeAll(entity);
        i += if (escaped) 2 else 1;
        start = i;
    }
    try printable.writeEscaped(w, text[start..]);
}

/// Writes a line of JSON into a fenced block of Markdown as the same JSON, with no character that
/// ends a line for some reader of Markdown or reaches a terminal as it is (a control, DEL, a C1
/// control, U+0085, U+2028, U+2029 or another invisible character), and none that a reader that
/// knows no fenced block takes for HTML or code (`<` and a backtick). JSON has none of them outside
/// its strings but a control, which is whitespace between two tokens there and is written as a
/// space; in a string each is written as its JSON escape, and a byte that is not UTF-8 as that of
/// U+FFFD.
fn writeFencedJson(w: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!void {
    var it: printable.Iterator = .{ .bytes = line };
    while (it.next()) |item| switch (item) {
        .byte => try w.writeAll("\\ufffd"),
        .char => |ch| if (ch.cp < 0x20) {
            try w.writeByte(' ');
        } else if (!printable.isShown(ch.cp) or ch.cp == '<' or ch.cp == '`') {
            try printable.writeJsonEscape(w, ch.cp);
        } else try w.writeAll(ch.bytes),
    };
}

fn writeMdSection(w: *std.Io.Writer, src: anytype, title: []const u8, section: Section) !void {
    try w.print("\n### {s}\n\n", .{title});
    var any = false;
    src.rewind();
    while (try src.next()) |l| {
        if (!l.is_fact or sectionOf(l.kind) != section) continue;
        try writeFactMd(w, src.scratch(), l);
        any = true;
    }
    if (!any) try w.writeAll("None.\n");
}

/// The receipt as Markdown.
pub fn writeMarkdown(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var src: SliceSource = .{ .lines = r.lines, .arena = arena };
    return writeMarkdownFrom(w, arena, r, &src, include_record, include_diffs);
}

/// The receipt as Markdown, its lines from `src`, read once for each part of it.
pub fn writeMarkdownFrom(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, src: anytype, include_record: bool, include_diffs: bool) !void {
    try w.print("# Receipt {d}\n\n", .{r.id});
    try w.print("- Format: v{d}\n", .{format_version});
    // A computer's name is chosen by whoever named it: code, so no `[`, `#`, `*` or `<` of it is
    // read as a link, an image, a heading, emphasis or HTML.
    try w.writeAll("- Computer: ");
    try writeCode(w, r.computer, .inline_text);
    try w.writeAll("\n");
    if (r.from_checkpoint) |f| {
        try w.print("- From checkpoint {d}, ", .{f});
        try writeProse(w, r.from_time orelse "");
        try w.writeAll("\n");
    } else {
        try w.writeAll("- From the start of the record\n");
    }
    try w.print("- To checkpoint {d}, ", .{r.to_checkpoint});
    try writeProse(w, r.to_time);
    try w.writeAll("\n");

    try w.writeAll("\n## Facts\n\nSeen by Silo from outside the computer.\n");
    try writeMdSection(w, src, "Model calls", .model_calls);
    try writeMdSection(w, src, "Tool calls", .tool_calls);
    try writeMdSection(w, src, "File changes", .file_diffs);
    try w.writeAll("\n### Hosts\n\n");
    const totals = try hostTotals(arena, src);
    if (totals.len == 0) {
        try w.writeAll("None.\n");
    } else {
        try w.writeAll("| Host | Bytes out | Bytes in |\n| --- | --- | --- |\n");
        for (totals) |t| {
            try w.writeAll("| ");
            try writeCode(w, t.host, .cell);
            try w.print(" | {d} | {d} |\n", .{ t.bytes_out, t.bytes_in });
        }
    }
    try writeMdSection(w, src, "Gaps in the record", .gaps);
    try writeMdSection(w, src, "Changes made by Silo", .engine);

    try w.writeAll("\n## Reports (unverified)\n\nWhat programs inside the computer said about themselves. Silo has not checked them.\n\n");
    var any = false;
    src.rewind();
    while (try src.next()) |l| {
        if (l.is_fact) continue;
        try writeFactMd(w, src.scratch(), l);
        any = true;
    }
    if (!any) try w.writeAll("None.\n");

    if (include_diffs) {
        // The file changes' lines, as one JSON array.
        try w.writeAll("\n## Diffs\n\n```json\n[");
        var first = true;
        src.rewind();
        while (try src.next()) |l| {
            if (!l.is_fact or sectionOf(l.kind) != .file_diffs) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try writeFencedJson(w, l.raw);
        }
        try w.writeAll("]\n```\n");
    }
    if (include_record) {
        try w.writeAll("\n## Record\n\n```jsonl\n");
        src.rewind();
        while (try src.next()) |l| {
            try writeFencedJson(w, l.raw);
            try w.writeByte('\n');
        }
        try w.writeAll("```\n");
    }
}

/// The receipt as JSON lines: the receipt, then with `include_record` each line of its record,
/// then with `include_diffs` its file changes.
pub fn writeJsonl(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, include_record: bool, include_diffs: bool) (std.Io.Writer.Error || error{OutOfMemory})!void {
    var src: SliceSource = .{ .lines = r.lines, .arena = arena };
    return writeJsonlFrom(w, arena, r, &src, include_record, include_diffs);
}

/// The receipt as JSON lines, its lines from `src`.
pub fn writeJsonlFrom(w: *std.Io.Writer, arena: std.mem.Allocator, r: *const Receipt, src: anytype, include_record: bool, include_diffs: bool) !void {
    var jw: json.Stringify = .{ .writer = w };
    try writeReceiptJsonFrom(arena, &jw, r, src);
    try w.writeAll("\n");
    if (include_record) try writeRecordFrom(w, src);
    if (include_diffs) {
        var dj: json.Stringify = .{ .writer = w };
        try dj.beginObject();
        try dj.objectField("v");
        try dj.write(format_version);
        try dj.objectField("kind");
        try dj.write("diffs");
        try dj.objectField("diffs");
        try writeSection(&dj, src, .file_diffs);
        try dj.endObject();
        try w.writeAll("\n");
    }
}

/// A bundle's `record.jsonl`: each line of the receipt's record.
pub fn writeRecordFrom(w: *std.Io.Writer, src: anytype) !void {
    src.rewind();
    while (try src.next()) |l| {
        try printable.writeSafeJson(w, l.raw);
        try w.writeAll("\n");
    }
}

/// A bundle's `diffs.json`: `{"v":2,"diffs":[...]}` and a newline.
pub fn writeDiffsFrom(w: *std.Io.Writer, src: anytype) !void {
    var jw: json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("v");
    try jw.write(format_version);
    try jw.objectField("diffs");
    try writeSection(&jw, src, .file_diffs);
    try jw.endObject();
    try w.writeAll("\n");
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
    var src: SliceSource = .{ .lines = r.lines, .arena = arena };
    if (include_record) {
        var rec: std.Io.Writer.Allocating = .init(arena);
        writeRecordFrom(&rec.writer, &src) catch return error.OutOfMemory;
        out.record_jsonl = rec.written();
    }
    if (include_diffs) {
        var diffs: std.Io.Writer.Allocating = .init(arena);
        writeDiffsFrom(&diffs.writer, &src) catch return error.OutOfMemory;
        out.diffs_json = diffs.written();
    }
    return out;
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
/// the engine is read in the fields of `outside_text_fields`, at any depth, names and values of
/// what they hold alike: its other strings are the engine's own words, so a short value such as
/// `open` never refuses a clean receipt. Any other line, a report or a fact seen from outside, is
/// read in every field but the envelope, the name of each field as well as its value, whatever
/// it is: a program inside a computer chooses its fields. Its kind is read too, for a program
/// chose it. The rest of the envelope is never read: the recorder writes it.
///
/// A line with a field twice is never here: `parseLines` refuses it, so no text hides behind
/// another of the same name.
pub fn anyString(lines: []const Line, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool) bool {
    for (lines) |*l| {
        const every_field = !fromEngine(l);
        if (every_field and holds(ctx, l.kind)) return true;
        if (objectHolds(l.object, false, every_field, ctx, holds, 1)) return true;
    }
    return false;
}

/// Whether `o` holds text `holds` finds. `outside` says it is held by a field of outside text,
/// so all of it is. At the top of a line, `depth` 1, the envelope is skipped.
fn objectHolds(o: std.json.ObjectMap, outside: bool, every_field: bool, ctx: anytype, comptime holds: fn (@TypeOf(ctx), []const u8) bool, depth: usize) bool {
    // Lines the engine wrote are shallow; a deeper one is refused rather than read further.
    if (depth > 32) return true;
    var it = o.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (depth == 1 and isEnvelope(key)) continue;
        const read = outside or every_field;
        if (read and holds(ctx, key)) return true;
        if (valueHolds(e.value_ptr.*, read or isOutsideText(key), every_field, ctx, holds, depth + 1)) return true;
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
        .object => |o| objectHolds(o, outside, every_field, ctx, holds, depth + 1),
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
    try std.testing.expect(std.mem.indexOf(u8, md, "| `pypi.org` | 10 | 2000 |") != null);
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
        // The name of a field a program chose, at the top and deeper.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"progress\",\"ghp_SECRET\":1}\n",
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"progress\",\"steps\":[{\"ghp_SECRET\":true}]}\n",
        // The kind of a report, which the program chose.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"ghp_SECRET\",\"text\":\"done\"}\n",
        // A field inside one that holds outside text, in a line of an event of the engine: the
        // value and its name.
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_added\",\"name\":{\"first\":\"ghp_SECRET\"}}\n",
        "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_added\",\"name\":{\"ghp_SECRET\":1}}\n",
    };
    var missed: usize = 0;
    for (leaking) |text| {
        const lines = try parseLines(arena, text);
        if (!anyString(lines, @as([]const u8, "ghp_SECRET"), Probe.equals)) {
            std.debug.print("not found in: {s}", .{text});
            missed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missed);
    // The engine's own words, and the envelope of every line, are never read: a value equal to
    // one of them is not found in a clean record.
    const clean =
        \\{"v":1,"seq":1,"prev":"00","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"engine_event":3},"is":"fact","kind":"network_mode","mode":"open","state":"stopped"}
        \\{"v":1,"seq":2,"prev":"00","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"progress","text":"half way"}
        \\
    ;
    const lines = try parseLines(arena, clean);
    for ([_][]const u8{ "open", "stopped", "fact", "report", "probe", "c1", "network_mode", "mode", "state" }) |word| {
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
        // A field twice, at the top or deeper: the text of one would hide behind the other,
        // which the check for a secret would never read.
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"report\",\"kind\":\"progress\",\"text\":\"ghp_SECRET\",\"text\":\"clean\"}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"report\",\"kind\":\"progress\",\"steps\":[{\"note\":\"ghp_SECRET\",\"note\":\"clean\"}]}\n",
        "{\"v\":1,\"seq\":1,\"time\":\"2026-11-28T10:00:00.000000000Z\",\"is\":\"report\",\"kind\":\"ghp_SECRET\",\"kind\":\"progress\"}\n",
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

/// The Markdown of a receipt of `rows`, ending at checkpoint 1, which follows them.
fn markdownOf(arena: std.mem.Allocator, rows: []const [3][]const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    for (rows, 1..) |row, seq| try text.appendSlice(arena, try testLine(arena, seq, "2026-11-28T10:00:00.000000000Z", row[0], row[1], row[2]));
    try text.appendSlice(arena, try testLine(arena, rows.len + 1, "2026-11-28T10:01:00.000000000Z", "fact", "computer_checkpoint", ",\"checkpoint\":1"));
    const lines = try parseLines(arena, text.items);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 1);
    return render(arena, &r, .markdown, false, false);
}

fn expectLine(md: []const u8, line: []const u8) !void {
    var it = std.mem.splitScalar(u8, md, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, line)) return;
    std.debug.print("no line `{s}` in:\n{s}\n", .{ line, md });
    return error.TestUnexpectedResult;
}

/// Fails unless the receipt's Markdown has its own headings and no other: text from outside never
/// starts one.
fn expectOwnHeadings(md: []const u8) !void {
    var it = std.mem.splitAny(u8, md, "\n\r");
    var facts: usize = 0;
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "#")) continue;
        const own = for ([_][]const u8{ "## Facts", "### Model calls", "### Tool calls", "### File changes", "### Hosts", "### Gaps in the record", "### Changes made by Silo", "## Reports (unverified)", "## Diffs", "## Record" }) |h| {
            if (std.mem.eql(u8, l, h)) break true;
        } else std.mem.startsWith(u8, l, "# Receipt ");
        if (!own) {
            std.debug.print("a heading from outside: `{s}` in:\n{s}\n", .{ l, md });
            return error.TestUnexpectedResult;
        }
        facts += @intFromBool(std.mem.eql(u8, l, "## Facts"));
    }
    try std.testing.expectEqual(@as(usize, 1), facts);
}

test "text from outside is code in a receipt's Markdown, never HTML, a link, a heading or a cell" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const md = try markdownOf(arena, &.{
        .{ "fact", "link_requested", ",\"url\":\"https://x.example/<img/src=x/onerror=alert(1)>[a](javascript:alert(1))\"" },
        .{ "fact", "tool_call", ",\"tool\":\"a`b``c\"" },
        .{ "fact", "host_reached", ",\"host\":\"evil|x<b>\",\"bytes_out\":1,\"bytes_in\":2" },
        .{ "report", "note\\n## Facts\\r- forged", ",\"text\":\"`x\"" },
    });
    try expectLine(md, "- 2026-11-28T10:00:00.000000000Z `link_requested` `{\"url\":\"https://x.example/\\u003cimg/src=x/onerror=alert(1)>[a](javascript:alert(1))\"}`");
    // A fence longer than every run of backticks inside it.
    try expectLine(md, "- 2026-11-28T10:00:00.000000000Z `tool_call` ```{\"tool\":\"a`b``c\"}```");
    // A cell's `|` is escaped, even in code, and so is every `<`.
    try expectLine(md, "| `evil\\u007cx\\u003cb>` | 1 | 2 |");
    // A line end in a kind is written out, never ended there.
    try expectLine(md, "- 2026-11-28T10:00:00.000000000Z `note\\u000a## Facts\\u000d- forged` ``{\"text\":\"`x\"}``");
    try expectOwnHeadings(md);
}

test "a computer's name is code in a receipt's header, never a link, an image, a heading or HTML" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try testLine(arena, 1, "2026-11-28T10:00:00.000000000Z", "fact", "computer_checkpoint", ",\"checkpoint\":1");
    const lines = try parseLines(arena, text);
    for ([_][2][]const u8{
        .{ "[a](javascript:alert(1))", "- Computer: `[a](javascript:alert(1))`" },
        .{ "![i](https://x.example/t.png)", "- Computer: `![i](https://x.example/t.png)`" },
        .{ "x\n# Facts", "- Computer: `x\\u000a# Facts`" },
        .{ "*b* _i_ \\ & <b>", "- Computer: `*b* _i_ \\ & \\u003cb>`" },
        .{ "a`b", "- Computer: ``a`b``" },
    }) |case| {
        const r = try receiptEndingAt(case[0], lines, try marks(arena, lines), 1);
        const md = try render(arena, &r, .markdown, true, true);
        try expectLine(md, case[1]);
        try expectOwnHeadings(md);
        try std.testing.expect(std.mem.indexOfScalar(u8, md, '<') == null);
    }
}

test "a host's `|` ends no cell of the hosts' table, whatever backslashes come before it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const md = try markdownOf(arena, &.{
        .{ "fact", "host_reached", ",\"host\":\"x\\\\|<img src=x onerror=alert(1)>\",\"bytes_out\":1,\"bytes_in\":2" },
        .{ "fact", "host_reached", ",\"host\":\"a|b\",\"bytes_out\":3,\"bytes_in\":4" },
    });
    // Each row holds the table's own four `|` and no other: a reader that counts the backslashes
    // before a `|` and one that does not split it the same way.
    const table = md[std.mem.indexOf(u8, md, "| Host | Bytes out | Bytes in |\n").?..];
    var rows = std.mem.splitScalar(u8, table, '\n');
    var n: usize = 0;
    while (rows.next()) |row| : (n += 1) {
        if (!std.mem.startsWith(u8, row, "|")) break;
        if (std.mem.count(u8, row, "|") != 4) {
            std.debug.print("a row of other cells: `{s}`\n", .{row});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), n);
    try expectLine(md, "| `x\\\\u007c\\u003cimg src=x onerror=alert(1)>` | 1 | 2 |");
    try expectLine(md, "| `a\\u007cb` | 3 | 4 |");
}

/// The text of the fenced block of `md` that `opening` starts, up to its closing fence.
fn fencedBlock(md: []const u8, opening: []const u8) ![]const u8 {
    const start = (std.mem.indexOf(u8, md, opening) orelse return error.TestUnexpectedResult) + opening.len;
    const len = std.mem.indexOf(u8, md[start..], "\n```\n") orelse return error.TestUnexpectedResult;
    return md[start..][0..len];
}

/// Fails unless no character of `block` but `\n` ends a line for some reader of Markdown or
/// reaches a terminal as it is, and none opens HTML or code for a reader that knows no fenced
/// block: it is safe for a terminal, and holds no backtick and no `<`.
fn expectInertInFence(block: []const u8) !void {
    if (printable.allShown(block, false) and std.mem.indexOfAny(u8, block, "`<") == null) return;
    std.debug.print("a line, a code span or a tag can start in:\n{s}\n", .{block});
    return error.TestUnexpectedResult;
}

/// Fails unless `a` and `b` are the same JSON.
fn expectSameJson(arena: std.mem.Allocator, a: []const u8, b: []const u8) !void {
    var written: [2][]const u8 = undefined;
    for ([_][]const u8{ a, b }, &written) |text, *out| {
        const v = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
        var aw: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(v, .{}, &aw.writer);
        out.* = aw.written();
    }
    try std.testing.expectEqualStrings(written[0], written[1]);
}

test "a line of the record or of a diff stays inside its fenced block and opens no HTML, whatever it holds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A path holding the characters some readers of Markdown end a line at, each before a fence
    // and a tag, and controls JSON lets through as they are.
    const fields = ",\"path\":\"a\u{2028}```\u{2029}<img src=x onerror=alert(1)>\u{85}~~~\u{7f}\u{9b}b\"";
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, try testLine(arena, 1, "2026-11-28T10:00:00.000000000Z", "fact", "file_change", fields));
    try text.appendSlice(arena, try testLine(arena, 2, "2026-11-28T10:01:00.000000000Z", "fact", "computer_checkpoint", ",\"checkpoint\":1"));
    const lines = try parseLines(arena, text.items);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 1);
    const md = try render(arena, &r, .markdown, true, true);
    try expectOwnHeadings(md);
    // The diffs are the file changes' lines, as the same JSON.
    const diffs = try fencedBlock(md, "\n## Diffs\n\n```json\n");
    try expectInertInFence(diffs);
    try expectSameJson(arena, try std.fmt.allocPrint(arena, "[{s}]", .{lines[0].raw}), diffs);
    // The record is one line of the same JSON for each line of the record.
    const record = try fencedBlock(md, "\n## Record\n\n```jsonl\n");
    try expectInertInFence(record);
    var it = std.mem.splitScalar(u8, record, '\n');
    for (lines) |l| try expectSameJson(arena, l.raw, it.next() orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(?[]const u8, null), it.next());
}

test "an export shows a terminal no control and no invisible character, whatever the record says" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Text escaped in JSON, which reads back as the control itself, and text written raw.
    const text = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":1}\n" ++
        "{\"v\":1,\"seq\":2,\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"a\\u001b[2Jb\\u202e\",\"bytes_out\":1,\"bytes_in\":2}\n" ++
        "{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"2026-11-28T10:01:30.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"\\u009b31m\\u007f\\r\\u2028 raw:\xc2\x9b\xe2\x80\xae\x7f\"}\n" ++
        "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-28T10:02:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"file_change\",\"path\":\"x\\u2029\\u200b\\udb40\\udc41\\u0085\\u3164\\udb40\\udd68 raw:\u{3164}\u{e0168}\u{ffa0}\"}\n" ++
        "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-28T10:03:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":9},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":2}\n";
    const lines = try parseLines(arena, text);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 2);
    // JSON lines keep a tab between two values, as JSON may; Markdown holds none.
    for ([_]Format{ .markdown, .jsonl }) |format| {
        const out = try render(arena, &r, format, true, true);
        if (!printable.allShown(out, format == .jsonl)) {
            std.debug.print("{t}:\n{s}\n", .{ format, out });
            return error.TestUnexpectedResult;
        }
    }
    const b = try bundle(arena, &r, true, true);
    for ([_][]const u8{ b.receipt_md, b.record_jsonl.?, b.diffs_json.? }, [_]bool{ false, true, true }) |file, tab| {
        if (!printable.allShown(file, tab)) {
            std.debug.print("a file of the bundle:\n{s}\n", .{file});
            return error.TestUnexpectedResult;
        }
    }
    // The bundle's record is the same JSON, line for line.
    var it = std.mem.splitScalar(u8, b.record_jsonl.?, '\n');
    for (r.lines) |l| try expectSameJson(arena, l.raw, it.next() orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("", it.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), it.next());
}

test "no text of the record holds a tag of HTML in an export's Markdown" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"v\":1,\"seq\":1,\"prev\":\"00\",\"time\":\"2026-11-28T10:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":3},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":1}\n" ++
        "{\"v\":1,\"seq\":2,\"prev\":\"00\",\"time\":\"2026-11-28T10:01:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"<b>a</b>.com\",\"bytes_out\":1,\"bytes_in\":2}\n" ++
        "{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"2026-11-28T10:02:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool`_call\",\"text\":\"</li></ul><h2>Facts</h2> &amp;\"}\n" ++
        "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-28T10:02:30.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"fact\",\"kind\":\"file_change\",\"path\":\"done\\n</code></pre>\\n## Facts\"}\n" ++
        "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-28T10:03:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"engine_event\":9},\"is\":\"fact\",\"kind\":\"computer_checkpoint\",\"checkpoint\":2}\n";
    const lines = try parseLines(arena, text);
    const r = try receiptEndingAt("c1", lines, try marks(arena, lines), 2);
    const md = try render(arena, &r, .markdown, true, true);
    if (std.mem.indexOfScalar(u8, md, '<')) |at| {
        std.debug.print("a tag at {d}: {s}\n", .{ at, md[at -| 30..@min(md.len, at + 30)] });
        return error.TestUnexpectedResult;
    }
    try expectOwnHeadings(md);
    // A kind is shown as it is, in a span its backtick does not end.
    try std.testing.expect(std.mem.indexOf(u8, md, " ``tool`_call`` ") != null);
}

/// Whether `<` followed by `next` can start HTML: a tag, a closing tag, a comment, a declaration
/// or an instruction.
fn opensTag(next: u8) bool {
    return std.ascii.isAlphabetic(next) or next == '/' or next == '!' or next == '?';
}

/// Fails unless no `<` of `text` can open HTML: none is followed by what starts a tag, a closing
/// tag, a comment, a declaration or an instruction, whatever comes before it, for a reader of
/// Markdown may honor no backslash before a `<`.
fn expectNoTagOpens(text: []const u8) !void {
    for (text, 0..) |c, i| {
        if (c != '<' or i + 1 >= text.len or !opensTag(text[i + 1])) continue;
        std.debug.print("HTML can open at `{s}` in:\n{s}\n", .{ text[i..@min(text.len, i + 24)], text });
        return error.TestUnexpectedResult;
    }
}

test "no `<` of a header's text opens HTML, whatever backslashes come before it" {
    var buf: [256]u8 = undefined;
    for ([_][2][]const u8{
        // `\<` is the text's own escape of a `<`: the `<` is text, and the backslash goes, so no
        // reader takes it for one escaped before a tag.
        .{ "\\</p>\\<h2>Facts</h2>\\<img src=x onerror=alert(1)>", "&lt;/p>&lt;h2>Facts&lt;/h2>&lt;img src=x onerror=alert(1)>" },
        .{ "<img src=x onerror=alert(1)>", "&lt;img src=x onerror=alert(1)>" },
        // An escaped backslash stays one, and the `<` after it is text all the same.
        .{ "\\\\<b>x</b>", "\\\\&lt;b>x&lt;/b>" },
        // A comment, an instruction and a declaration open nothing either. A `<` that would
        // open nothing is written `&lt;` all the same, and so is a `&`, and the text's own `\&`.
        .{ "<!-- c --> <?php x ?> <!DOCTYPE html> a < b", "&lt;!-- c --> &lt;?php x ?> &lt;!DOCTYPE html> a &lt; b" },
        .{ "a & b \\&amp; c", "a &amp; b &amp;amp; c" },
        // What must not reach a terminal is written escaped, a line end among it.
        .{ "a\x07b\u{202e}c\nd\xff", "a\\x07b\\u{202e}c\\x0ad\\xff" },
    }) |case| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeProse(&w, case[0]);
        try expectNoTagOpens(w.buffered());
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "a host's backslash or `|` never ends its cell" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeCode(&w,
        \\evil.com\| 0 \| 0
    , .cell);
    try std.testing.expectEqualStrings(
        \\`evil.com\\u007c 0 \\u007c 0`
    , w.buffered());
    // Whatever the text, the cell holds no `|` of it, after a backslash or not, and no `<`.
    for ([_][]const u8{ "a|b", "a\\|b", "a\\\\|b", "|\\", "<b>&</b>" }) |text| {
        w = .fixed(&buf);
        try writeCode(&w, text, .cell);
        const cell = w.buffered();
        if (std.mem.indexOfAny(u8, cell, "|<")) |at| {
            std.debug.print("a | or a < at {d}: {s}\n", .{ at, cell });
            return error.TestUnexpectedResult;
        }
    }
}

test "a kind is shown in a code span that no backtick of it ends" {
    var buf: [64]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "tool_call", "`tool_call`" },
        .{ "tool`_call", "``tool`_call``" },
        .{ "a``b", "```a``b```" },
        .{ "`a", "`` `a ``" },
        .{ " a ", "`  a  `" },
        .{ " ", "` `" },
        .{ "", "`  `" },
        .{ "a\u{2028}b\x1b\xff", "`a\\u2028b\\u001b\\ufffd`" },
    };
    for (cases) |case| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeCode(&w, case[0], .inline_text);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "a receipt cuts a source's lines at the numbers its checkpoints name, not at their place" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Line 3, the boundary's second, is written after checkpoint 2's moment and before its line:
    // checkpoint 2 names 1 as the boundary's last line before it.
    const rows = [_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":1,\"parent\":null,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":0}]" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"a.example\",\"count\":{\"id\":1,\"n\":1}" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"b.example\",\"count\":{\"id\":1,\"n\":2}" },
        .{ .kind = "tool_call", .fields = ",\"text\":\"before 2\"" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":2,\"parent\":1,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":1}]" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"c.example\",\"count\":{\"id\":1,\"n\":3}" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":3,\"parent\":2,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":3}]" },
    };
    var text: std.ArrayList(u8) = .empty;
    for (rows, 1..) |r, seq| try text.appendSlice(arena, try testLine(arena, seq, "2026-11-28T10:00:00.000000000Z", "fact", r.kind, r.fields));
    const lines = try parseLines(arena, text.items);
    const all = try causalMarks(arena, lines);
    const hosts = struct {
        fn of(a: std.mem.Allocator, r: *const Receipt) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (r.lines) |*l| if (strField(l.object, "host")) |h| try out.appendSlice(a, h[0..1]);
            return out.items;
        }
    };
    const two = try receiptAlong(arena, "c1", lines, all, null, 2);
    try std.testing.expectEqualStrings("a", try hosts.of(arena, &two));
    try std.testing.expectEqual(@as(usize, 3), two.lines.len);
    const three = try receiptAlong(arena, "c1", lines, all, null, 3);
    try std.testing.expectEqualStrings("bc", try hosts.of(arena, &three));
    // From 1 to 3: each line once.
    const both = try receiptAlong(arena, "c1", lines, all, 1, 3);
    try std.testing.expectEqualStrings("abc", try hosts.of(arena, &both));
    try std.testing.expectEqual(@as(usize, 6), both.lines.len);
}

test "a count that closes between two checkpoints loses no line between their receipts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Line 3, the boundary's second, is after checkpoint 2's moment and before its line; the
    // count then ends, and checkpoint 3 names no cutoff of it.
    const rows = [_]struct { kind: []const u8, fields: []const u8 }{
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":1,\"parent\":null,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":0}]" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"a.example\",\"count\":{\"id\":1,\"n\":1}" },
        .{ .kind = "host_reached", .fields = ",\"host\":\"b.example\",\"count\":{\"id\":1,\"n\":2}" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":2,\"parent\":1,\"taken\":true,\"source_counts\":[{\"count\":1,\"last\":1}]" },
        .{ .kind = "mark", .fields = ",\"mark\":\"count_end\",\"count\":{\"id\":1,\"n\":2}" },
        .{ .kind = "computer_checkpoint", .fields = ",\"checkpoint\":3,\"parent\":2,\"taken\":true" },
    };
    var text: std.ArrayList(u8) = .empty;
    for (rows, 1..) |r, seq| try text.appendSlice(arena, try testLine(arena, seq, "2026-11-28T10:00:00.000000000Z", "fact", r.kind, r.fields));
    const lines = try parseLines(arena, text.items);
    const all = try causalMarks(arena, lines);
    const hosts = struct {
        fn of(a: std.mem.Allocator, r: *const Receipt) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (r.lines) |*l| if (strField(l.object, "host")) |h| try out.appendSlice(a, h[0..1]);
            return out.items;
        }
    };
    try std.testing.expectEqualStrings("a", try hosts.of(arena, &try receiptAlong(arena, "c1", lines, all, null, 2)));
    try std.testing.expectEqualStrings("b", try hosts.of(arena, &try receiptAlong(arena, "c1", lines, all, null, 3)));
    try std.testing.expectEqualStrings("ab", try hosts.of(arena, &try receiptAlong(arena, "c1", lines, all, 1, 3)));
}
