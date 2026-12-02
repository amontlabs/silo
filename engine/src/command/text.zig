//! What `silo` prints for a person (`silo-command`, `never-shown-as-a-fact`): one value as a
//! list of its fields, rows as a table whose columns are the fields `--json` names, a record
//! line marked as a fact, a report, which is unverified, or a gap, and what the engine accepted
//! as a sentence.
//!
//! Text from the record, a URL or anything a program inside a computer wrote is printed escaped
//! (`io/printable.zig`), so it never reaches the terminal as a command to it or turns the rest of
//! a line around. A record line's text values are quoted, and a line longer than the width it is
//! given is cut into rows that each start with what the line is: a report padded to wrap on a
//! terminal never draws a row that reads as a fact.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const table = @import("table.zig");

const api = engine.api;
const json = io.json;
const printable = io.printable;
const Writer = std.Io.Writer;
pub const Error = Writer.Error;

fn isStruct(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => true,
        .type, .void, .bool, .noreturn, .int, .float, .pointer, .array, .comptime_float, .comptime_int, .undefined, .null => false,
        .optional, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => false,
    };
}

/// Whether `T` is a bounded text of the protocol, which `io/json.zig` writes as a string.
pub fn isText(comptime T: type) bool {
    return isStruct(T) and @hasDecl(T, "capacity") and !@hasDecl(T, "Item") and @hasField(T, "bytes");
}

/// Whether `T` is a bounded list of the protocol, which `io/json.zig` writes as an array.
pub fn isList(comptime T: type) bool {
    return isStruct(T) and @hasDecl(T, "capacity") and @hasDecl(T, "Item");
}

/// Writes `bytes` as `io/printable.zig` shows text to a person: a control character or DEL and
/// a byte that is not UTF-8 as `\xNN`, a C1 control and an invisible character as `\u{x}`.
pub fn writeEscaped(w: *Writer, bytes: []const u8) Error!void {
    try printable.writeEscaped(w, bytes);
}

/// Writes text in double quotes, escaped, its own quotes and backslashes too.
pub fn writeQuoted(w: *Writer, text: []const u8) Error!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (text, 0..) |b, i| {
        if (b != '"' and b != '\\') continue;
        try printable.writeEscaped(w, text[start..i]);
        try w.writeByte('\\');
        try w.writeByte(b);
        start = i + 1;
    }
    try printable.writeEscaped(w, text[start..]);
    try w.writeByte('"');
}

/// The fewest columns a row is given: below it, rows are cut at this width all the same.
pub const width_min = 40;

/// Writes `content` in rows at most `width` columns wide: the first after `first`, the others
/// after `next`, each prefix as wide as the other. `content` is text already escaped, with no
/// newline.
pub fn writeRows(w: *Writer, first: []const u8, next: []const u8, content: []const u8, width: usize) Error!void {
    std.debug.assert(first.len == next.len);
    const room = @max(width, width_min) -| first.len;
    try w.writeAll(first);
    var cols: usize = 0;
    var it: printable.Iterator = .{ .bytes = content };
    while (it.next()) |item| {
        const cp_cols: usize, const bytes: []const u8 = switch (item) {
            .char => |c| .{ printable.columnsOf(c.cp), c.bytes },
            // Escaped text holds none; one would take a column, shown as the terminal shows it.
            .byte => |b| .{ 1, &[_]u8{b} },
        };
        if (cols + cp_cols > room and cols > 0) {
            try w.writeAll("\n");
            try w.writeAll(next);
            cols = 0;
        }
        try w.writeAll(bytes);
        cols += cp_cols;
    }
    try w.writeAll("\n");
}

/// Whether a field `name` of type `F` holds a time of the wall clock in nanoseconds since 1970:
/// an `i64`, or an optional one, named `X_ns`. Such a time is printed as RFC 3339 in a table,
/// and with `--json` has its RFC 3339 text beside it (`jsonl.timeTextField`): both ask here. A
/// time on the clock that counts only while the Mac is awake names no instant and is printed as
/// it is.
pub fn isWallClock(comptime name: []const u8, comptime F: type) bool {
    if (F != i64 and F != ?i64) return false;
    return std.mem.endsWith(u8, name, "_ns") and std.mem.indexOf(u8, name, "awake") == null;
}

pub fn writeTime(w: *Writer, ns: i64) Error!void {
    var buf: [30]u8 = undefined;
    try w.writeAll(json.rfc3339(&buf, ns));
}

/// Writes a value of the protocol as a person reads it: text as it is, escaped; a text or a
/// list that is empty as `-`; a list joined with commas; `none` for nothing; a time of the wall
/// clock in RFC 3339.
pub fn writeValue(w: *Writer, comptime T: type, v: *const T, comptime name: []const u8) Error!void {
    if (T == api.HistoryId) return w.print("{x:0>32}", .{@backingInt(v.*)});
    if (comptime isText(T)) {
        if (v.len == 0) return w.writeAll("-");
        return writeEscaped(w, v.slice());
    }
    if (comptime isList(T)) {
        if (v.len == 0) return w.writeAll("-");
        for (v.constSlice(), 0..) |*item, i| {
            if (i > 0) try w.writeAll(", ");
            try writeValue(w, T.Item, item, name);
        }
        return;
    }
    switch (@typeInfo(T)) {
        .void => try w.writeAll("-"),
        .bool => try w.writeAll(if (v.*) "yes" else "no"),
        .int => if (comptime isWallClock(name, T)) try writeTime(w, v.*) else try w.print("{d}", .{v.*}),
        .@"enum" => |e| switch (e.mode) {
            .nonexhaustive => try w.print("{d}", .{@backingInt(v.*)}),
            .exhaustive => try w.writeAll(@tagName(v.*)),
        },
        .optional => |o| if (v.*) |*inner| try writeValue(w, o.child, inner, name) else try w.writeAll("none"),
        .array => |a| if (a.child == u8) {
            try w.printHex(v, .lower);
        } else {
            for (v, 0..) |*item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeValue(w, a.child, item, name);
            }
        },
        .@"struct" => |s| {
            try w.writeAll("{");
            inline for (s.field_names, s.field_types, 0..) |field, F, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(field ++ " ");
                try writeValue(w, F, &@field(v.*, field), field);
            }
            try w.writeAll("}");
        },
        .@"union" => |u| {
            const tag = std.meta.activeTag(v.*);
            try w.writeAll(@tagName(tag));
            inline for (u.field_names, u.field_types) |field, F| {
                if (std.mem.eql(u8, @tagName(tag), field)) switch (@typeInfo(F)) {
                    .void => {},
                    .type, .noreturn, .bool, .int, .float, .pointer, .array, .@"struct", .comptime_float, .comptime_int => {
                        try w.writeAll(" ");
                        try writeValue(w, F, &@field(v.*, field), field);
                    },
                    .undefined, .null, .optional, .error_union, .error_set, .@"enum", .@"union", .@"fn", .@"opaque", .frame => {
                        try w.writeAll(" ");
                        try writeValue(w, F, &@field(v.*, field), field);
                    },
                    .@"anyframe", .vector, .enum_literal, .spirv => {
                        try w.writeAll(" ");
                        try writeValue(w, F, &@field(v.*, field), field);
                    },
                };
            }
        },
        .type, .noreturn, .comptime_float, .comptime_int, .undefined, .null, .error_union, .error_set, .float, .pointer => @compileError("no text for " ++ @typeName(T)),
        .@"fn", .@"opaque", .frame, .@"anyframe", .vector, .enum_literal, .spirv => @compileError("no text for " ++ @typeName(T)),
    }
}

/// Whether a field is a list of rows, printed as a table of its own.
fn isRows(comptime F: type) bool {
    return comptime isList(F) and isStruct(F.Item) and !isText(F.Item);
}

/// Writes a struct as one field per line, its name then its value, the values in one column.
/// A field that is a list of rows comes after, as a table under its name.
pub fn writeFields(gpa: std.mem.Allocator, w: *Writer, comptime T: type, v: *const T) (Error || error{OutOfMemory})!void {
    const s = @typeInfo(T).@"struct";
    comptime var width: usize = 0;
    inline for (s.field_names, s.field_types) |name, F| {
        if (!comptime isRows(F)) width = @max(width, name.len);
    }
    inline for (s.field_names, s.field_types) |name, F| {
        if (comptime isRows(F)) continue;
        try w.writeAll(name);
        try w.splatByteAll(' ', width - name.len + 2);
        try writeValue(w, F, &@field(v.*, name), name);
        try w.writeAll("\n");
    }
    inline for (s.field_names, s.field_types) |name, F| {
        if (comptime !isRows(F)) continue;
        const rows = &@field(v.*, name);
        try w.print("\n{s} ({d})\n", .{ name, rows.len });
        var t: Table(F.Item) = .init(gpa);
        defer t.deinit();
        for (rows.constSlice()) |*row| try t.add(row);
        try t.print(w, "none");
    }
}

/// Rows of a table, rendered as they come and printed at the end with each column as wide as
/// its widest cell. Its columns are the row's fields, named as `--json` names them.
pub fn Table(comptime Row: type) type {
    return struct {
        const Self = @This();
        const names = std.meta.fieldNames(Row);

        arena: std.heap.ArenaAllocator,
        cells: std.ArrayList([]const u8) = .empty,

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .arena = .init(gpa) };
        }

        pub fn deinit(self: *Self) void {
            self.arena.deinit();
        }

        pub fn rows(self: *const Self) usize {
            return self.cells.items.len / names.len;
        }

        pub fn add(self: *Self, row: *const Row) error{OutOfMemory}!void {
            const a = self.arena.allocator();
            inline for (names) |name| {
                var aw: Writer.Allocating = .init(a);
                writeValue(&aw.writer, @FieldType(Row, name), &@field(row.*, name), name) catch |err| switch (err) {
                    // The writer writes into memory: it fails only when there is none.
                    error.WriteFailed => return error.OutOfMemory,
                };
                try self.cells.append(a, try aw.toOwnedSlice());
            }
        }

        /// Prints the table, or `empty` alone when it has no row.
        pub fn print(self: *const Self, w: *Writer, empty: []const u8) Error!void {
            if (self.rows() == 0) {
                try w.print("{s}\n", .{empty});
                return;
            }
            var widths: [names.len]usize = undefined;
            inline for (names, 0..) |name, j| widths[j] = name.len;
            for (self.cells.items, 0..) |cell, k| widths[k % names.len] = @max(widths[k % names.len], cell.len);
            inline for (names, 0..) |name, j| try cellOut(w, name, widths[j], j + 1 == names.len);
            for (self.cells.items, 0..) |cell, k| {
                const j = k % names.len;
                try cellOut(w, cell, widths[j], j + 1 == names.len);
            }
        }

        fn cellOut(w: *Writer, cell: []const u8, width: usize, last: bool) Error!void {
            try w.writeAll(cell);
            if (last) return w.writeAll("\n");
            try w.splatByteAll(' ', width - cell.len + 2);
        }
    };
}

/// What the engine accepted of a call, as a sentence.
pub fn writeAccepted(w: *Writer, a: *const api.Accepted) Error!void {
    switch (a.*) {
        .unchanged => try w.writeAll("Nothing was started: it already is so.\n"),
        .op => |op| try w.print("Started operation {d}. silo engine follow shows when it ends.\n", .{@backingInt(op)}),
        .computer => |x| try w.print("Started operation {d}: computer {d} is being made.\n", .{ @backingInt(x.op), @backingInt(x.computer) }),
        .secret => |*x| {
            try w.print("Added secret {d}, ", .{@backingInt(x.secret)});
            try writeEscaped(w, x.name.slice());
            try w.writeAll(", which Silo sends only to ");
            try writeValue(w, api.SecretHosts, &x.allowed_hosts, "allowed_hosts");
            try w.writeAll(".\n");
        },
        .attachment => |*x| {
            try w.print("Started operation {d}: computer {d} sees secret {d} as the placeholder ", .{ @backingInt(x.op), @backingInt(x.computer), @backingInt(x.secret) });
            try writeEscaped(w, x.placeholder.slice());
            try w.writeAll(".\n");
        },
        .checkpoint => |x| try w.print("Started operation {d}: checkpoint {d} is being taken.\n", .{ @backingInt(x.op), @backingInt(x.checkpoint) }),
        .link => |x| try w.print("Started operation {d}: link {d} opens in your Mac's browser.\n", .{ @backingInt(x.op), @backingInt(x.link) }),
        .link_callback => |x| try w.print("Started operation {d}: link {d} opens in your Mac's browser, and port {d}, at {d} on your Mac, takes its one response.\n", .{ @backingInt(x.op), @backingInt(x.link), @backingInt(x.port), x.host_port }),
        .link_denied => |link| try w.print("Denied link {d}.\n", .{@backingInt(link)}),
        .port => |x| try w.print("Started operation {d}: port {d} opens at {d} on your Mac.\n", .{ @backingInt(x.op), @backingInt(x.port), x.host_port }),
    }
}

// ---------------------------------------------------------------------------------------------
// The record and receipts: facts, reports and gaps never look alike
// ---------------------------------------------------------------------------------------------

/// How a line of the record is marked: what Silo saw, what a program inside told it, or what
/// the record is missing.
pub const Mark = enum {
    fact,
    report,
    gap,

    /// The words that start the line, all as wide.
    pub fn words(m: Mark) []const u8 {
        return switch (m) {
            .fact => "fact              ",
            .report => "report, unverified",
            .gap => "gap               ",
        };
    }
};

/// The mark of a line by what it says it is. A report is a report whatever its kind; a line
/// that says neither `fact` nor `report` is never shown as a fact.
pub fn markOf(is: ?[]const u8, kind: ?[]const u8) Mark {
    const said = is orelse return .report;
    if (std.mem.eql(u8, said, "fact")) {
        if (kind) |k| {
            if (std.mem.eql(u8, k, "gap")) return .gap;
        }
        return .fact;
    }
    return .report;
}

/// The fields every record line has, which the start of its printed line already says.
const common_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };

/// Writes one line of the record, as the engine stores it, for a person:
/// `fact                #12  2026-11-30T09:00:00.000000000Z  host_reached  host "pypi.org"`, in
/// rows of at most `width` columns, each starting with what the line is. A line that does not
/// read as a record line is printed escaped, marked as a report: never as a fact.
pub fn writeRecordLine(gpa: std.mem.Allocator, w: *Writer, raw: []const u8, width: usize) (Error || error{OutOfMemory})!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var content: Writer.Allocating = .init(arena.allocator());
    const mark = writeLineContent(arena.allocator(), &content.writer, raw) catch |err| switch (err) {
        // The writer writes into memory: it fails only when there is none.
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
    var first_buf: [32]u8 = undefined;
    var next_buf: [32]u8 = undefined;
    const first = std.fmt.bufPrint(&first_buf, "{s}  ", .{mark.words()}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.OutOfMemory,
    };
    const next = std.fmt.bufPrint(&next_buf, "{s}  ", .{mark.words()}) catch |err| switch (err) {
        error.NoSpaceLeft => return error.OutOfMemory,
    };
    try writeRows(w, first, next, content.written(), width);
}

/// Writes what follows a record line's mark: `#12  <time>  <kind>  <fields>`, its text values
/// quoted, everything escaped. Returns the line's mark.
fn writeLineContent(arena: std.mem.Allocator, w: *Writer, raw: []const u8) (Error || error{OutOfMemory})!Mark {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Overflow, error.InvalidCharacter, error.UnexpectedToken, error.InvalidNumber, error.InvalidEnumTag => return unreadLine(w, raw),
        error.DuplicateField, error.UnknownField, error.MissingField, error.LengthMismatch, error.SyntaxError => return unreadLine(w, raw),
        error.UnexpectedEndOfInput, error.BufferUnderrun, error.ValueTooLong => return unreadLine(w, raw),
    };
    const obj = switch (value) {
        .object => |o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return unreadLine(w, raw),
    };
    const is = stringField(obj, "is");
    const kind = stringField(obj, "kind");
    try w.writeAll("#");
    if (obj.get("seq")) |seq| try writeJsonValue(arena, w, seq) else try w.writeAll("?");
    try w.writeAll("  ");
    try writeEscaped(w, stringField(obj, "time") orelse "?");
    try w.writeAll("  ");
    try writeEscaped(w, kind orelse "?");
    var first = true;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const common = for (common_fields) |c| {
            if (std.mem.eql(u8, c, name)) break true;
        } else false;
        if (common) continue;
        try w.writeAll(if (first) "  " else ", ");
        first = false;
        try writeEscaped(w, name);
        try w.writeAll(" ");
        try writeJsonValue(arena, w, entry.value_ptr.*);
    }
    return markOf(is, kind);
}

fn unreadLine(w: *Writer, raw: []const u8) Error!Mark {
    try w.writeAll("a line that does not read: ");
    try writeEscaped(w, raw);
    return .report;
}

fn stringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = obj.get(name) orelse return null;
    return switch (v) {
        .string => |s| s,
        .null, .bool, .integer, .float, .number_string, .array, .object => null,
    };
}

/// A JSON value of a record line: a string quoted and escaped; anything else as compact JSON,
/// with its strings escaped as JSON escapes them.
fn writeJsonValue(arena: std.mem.Allocator, w: *Writer, v: std.json.Value) (Error || error{OutOfMemory})!void {
    switch (v) {
        .string => |s| try writeQuoted(w, s),
        .null, .bool, .integer, .float, .number_string, .array, .object => {
            var aw: Writer.Allocating = .init(arena);
            std.json.Stringify.value(v, .{}, &aw.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
            };
            try printable.writeSafeJson(w, aw.written());
        },
    }
}

/// Writes one fact of a receipt, in rows of at most `width` columns: the first starts with its
/// kind, the others are indented as far.
fn writeFactRows(w: *Writer, kind: api.FactKind, text: []const u8, width: usize) Error!void {
    // `  host_reached  `: the longest kind, and the room around it.
    const label_width = 16;
    var head: [label_width]u8 = @splat(' ');
    const name = @tagName(kind);
    @memcpy(head[2..][0..name.len], name);
    const indent: [label_width]u8 = @splat(' ');
    var content_buf: [2048]u8 = undefined;
    var content: Writer = .fixed(&content_buf);
    writeEscaped(&content, text) catch |err| switch (err) {
        // A fact is cut to what the protocol carries; escaped, the most it takes fits.
        error.WriteFailed => {},
    };
    try writeRows(w, &head, &indent, content.buffered(), width);
}

/// Writes the facts of one kind of a receipt, facts or gaps, under their heading. When the
/// receipt does not list all its facts, a heading with none under it says so of those listed.
fn writeFactSection(w: *Writer, r: *const api.Receipt, gaps: bool, width: usize) Error!void {
    var shown: usize = 0;
    for (r.facts.constSlice()) |*f| {
        const is_gap = switch (f.kind) {
            .gap => true,
            .model_call, .tool_call, .file_change, .host_reached => false,
        };
        if (is_gap != gaps) continue;
        shown += 1;
        try writeFactRows(w, f.kind, f.text.slice(), width);
    }
    if (shown == 0) try w.writeAll(if (r.omitted_facts > 0) "  none among those listed\n" else "  none\n");
}

/// Writes a receipt: what it spans, then its facts, which Silo saw from outside the computer,
/// and apart from them its gaps, what the record is missing, every row at most `width` columns.
/// When the receipt lists only part of its facts, a note after both says how many it does not
/// list, and the command that exports them all, the receipt named as `target` names it.
pub fn writeReceipt(w: *Writer, r: *const api.Receipt, target: *const api.ReceiptGet, width: usize) Error!void {
    const s = &r.summary;
    try w.print("Receipt {d} of computer {d}, ", .{ @backingInt(s.id), @backingInt(s.computer) });
    if (s.from) |from| try w.print("from checkpoint {d}", .{@backingInt(from)}) else try w.writeAll("from the start");
    if (s.to) |to| try w.print(" to checkpoint {d}\n", .{@backingInt(to)}) else try w.writeAll(" to now\n");
    try w.writeAll("title    ");
    try writeEscaped(w, s.title.slice());
    try w.writeAll("\nstarted  ");
    try writeTime(w, s.started_ns);
    try w.writeAll("\nended    ");
    try writeTime(w, s.ended_ns);
    try w.writeAll("\n\nFacts, which Silo saw from outside the computer:\n");
    try writeFactSection(w, r, false, width);
    try w.writeAll("\nGaps, what the record is missing:\n");
    try writeFactSection(w, r, true, width);
    if (r.omitted_facts == 0) return;
    const listed: u64 = r.facts.len;
    const omitted: u64 = r.omitted_facts;
    try w.print("\nNot shown: {d} more {s}. This receipt lists {d} of {d}; the export holds them all:\n", .{
        omitted, if (omitted == 1) "fact" else "facts", listed, listed + omitted,
    });
    switch (target.*) {
        .by_id => |id| try w.print("  silo receipts export {d}\n", .{@backingInt(id)}),
        .between => |b| try w.print("  silo receipts export --computer {d} --from {d} --to {d}\n", .{ @backingInt(b.computer), @backingInt(b.from), @backingInt(b.to) }),
    }
}

// ---------------------------------------------------------------------------------------------
// Following
// ---------------------------------------------------------------------------------------------

pub fn writeFollowStart(w: *Writer, history: api.HistoryId, seq: api.EventSeq) Error!void {
    try w.print("Following the engine from event {d} of history {x:0>32}. Ctrl-C stops.\n", .{ @backingInt(seq), @backingInt(history) });
}

pub fn writeEvent(w: *Writer, r: *const api.EventRecord) Error!void {
    try w.print("#{d}  ", .{@backingInt(r.seq)});
    try writeValue(w, api.Event, &r.event, "event");
    try w.writeAll("\n");
}

pub fn writeResync(w: *Writer, history: api.HistoryId, seq: api.EventSeq) Error!void {
    try w.print("resync: some events were not received. Following again from the whole state, at event {d} of history {x:0>32}.\n", .{ @backingInt(seq), @backingInt(history) });
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn render(comptime f: anytype, args: anytype) ![]u8 {
    var aw: Writer.Allocating = .init(testing.allocator);
    errdefer aw.deinit();
    try @call(.auto, f, .{&aw.writer} ++ args);
    return aw.toOwnedSlice();
}

test "control characters and bytes that are not UTF-8 are escaped, never sent to the terminal" {
    const out = try render(writeEscaped, .{"ok \x1b[31mred\x07 caf\xc3\xa9 \xc2\x9b \xff\n"});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ok \\x1b[31mred\\x07 caf\xc3\xa9 \\u{9b} \\xff\\x0a", out);
}

test "a fact, a report and a gap are marked apart, and a line that does not read is never a fact" {
    const gpa = testing.allocator;
    const cases = [_]struct { line: []const u8, starts: []const u8 }{
        .{ .line = "{\"v\":1,\"seq\":3,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"host_reached\",\"host\":\"pypi.org\"}", .starts = "fact                #3  2026-11-30T09:00:00.000000000Z  host_reached  host \"pypi.org\"\n" },
        .{ .line = "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:01.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool_call\",\"tool\":\"bash\"}", .starts = "report, unverified  #4  2026-11-30T09:00:01.000000000Z  tool_call  tool \"bash\"\n" },
        .{ .line = "{\"v\":1,\"seq\":5,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:02.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"boundary\"},\"is\":\"fact\",\"kind\":\"gap\",\"lost\":2}", .starts = "gap                 #5  2026-11-30T09:00:02.000000000Z  gap  lost 2\n" },
        // A report of the kind `gap` is a report: what a program said, not what Silo saw.
        .{ .line = "{\"seq\":6,\"time\":\"t\",\"is\":\"report\",\"kind\":\"gap\"}", .starts = "report, unverified  #6  t  gap\n" },
        // A line that says neither, or says nothing, or does not read.
        .{ .line = "{\"seq\":7,\"time\":\"t\",\"is\":\"maybe\",\"kind\":\"x\"}", .starts = "report, unverified  #7" },
        .{ .line = "{\"seq\":8}", .starts = "report, unverified  #8" },
        .{ .line = "not json \x1b]0;title\x07", .starts = "report, unverified  a line that does not read: not json \\x1b]0;title\\x07\n" },
        .{ .line = "[1,2]", .starts = "report, unverified  a line that does not read" },
    };
    for (cases) |case| {
        var aw: Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try writeRecordLine(gpa, &aw.writer, case.line, 1000);
        if (!std.mem.startsWith(u8, aw.written(), case.starts)) {
            std.debug.print("{s}\nprinted as\n{s}\n", .{ case.line, aw.written() });
            return error.TestUnexpectedResult;
        }
    }
}

fn receiptOf(facts: []const api.Fact, omitted: u32) !api.Receipt {
    var r: api.Receipt = .{
        .summary = .{ .id = @fromBackingInt(2), .computer = @fromBackingInt(1), .from = @fromBackingInt(1), .to = @fromBackingInt(2), .started_ns = 0, .ended_ns = 1_000_000_000, .title = try api.ReceiptTitle.init("Until checkpoint 2") },
        .facts = .{},
        .omitted_facts = omitted,
    };
    for (facts) |f| try r.facts.append(f);
    return r;
}

/// The rows under `heading`, each with its newline, up to the blank line that ends them.
fn sectionOf(out: []const u8, heading: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, out, heading).?;
    const rest = out[at..];
    return if (std.mem.indexOf(u8, rest, "\n\n")) |end| rest[0 .. end + 1] else rest;
}

test "a receipt keeps its facts and its gaps apart" {
    const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(2) };
    const r = try receiptOf(&.{
        .{ .kind = .host_reached, .text = try api.FactText.init("pypi.org") },
        .{ .kind = .gap, .text = try api.FactText.init("the probe was down") },
    }, 0);
    const out = try render(writeReceipt, .{ &r, &by_id, 100 });
    defer testing.allocator.free(out);
    const facts = sectionOf(out, "Facts, which Silo saw from outside the computer:");
    const gaps = sectionOf(out, "Gaps, what the record is missing:");
    try testing.expect(std.mem.indexOf(u8, out, "Facts").? < std.mem.indexOf(u8, out, "Gaps").?);
    try testing.expect(std.mem.indexOf(u8, facts, "  host_reached  pypi.org\n") != null);
    try testing.expect(std.mem.indexOf(u8, facts, "probe") == null);
    try testing.expect(std.mem.indexOf(u8, gaps, "  gap           the probe was down\n") != null);
    // A receipt that lists all its facts says nothing of facts not shown.
    try testing.expect(std.mem.indexOf(u8, out, "Not shown") == null);
    try testing.expect(std.mem.indexOf(u8, out, "unverified") == null);

    const empty = try receiptOf(&.{}, 0);
    const none = try render(writeReceipt, .{ &empty, &by_id, 100 });
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, none, "  none\n"));
}

test "the facts a receipt does not list are said apart from its gaps, with the export that holds them" {
    const many = try receiptOf(&.{.{ .kind = .host_reached, .text = try api.FactText.init("pypi.org") }}, 147);
    const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(7) };
    const out = try render(writeReceipt, .{ &many, &by_id, 100 });
    defer testing.allocator.free(out);
    // A section with nothing listed says so of those listed, never that there are none.
    try testing.expect(std.mem.indexOf(u8, sectionOf(out, "Gaps, what the record is missing:"), "  none among those listed\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "  none\n") == null);
    try testing.expect(std.mem.endsWith(u8, out,
        \\
        \\Not shown: 147 more facts. This receipt lists 1 of 148; the export holds them all:
        \\  silo receipts export 7
        \\
    ));
    // One more fact, of a receipt named as a span: the export is named as the span too.
    const one = try receiptOf(&.{}, 1);
    const span: api.ReceiptGet = .{ .between = .{ .computer = @fromBackingInt(3), .from = @fromBackingInt(4), .to = @fromBackingInt(9) } };
    const out_one = try render(writeReceipt, .{ &one, &span, 100 });
    defer testing.allocator.free(out_one);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out_one, "  none among those listed\n"));
    try testing.expect(std.mem.endsWith(u8, out_one,
        \\
        \\Not shown: 1 more fact. This receipt lists 0 of 1; the export holds them all:
        \\  silo receipts export --computer 3 --from 4 --to 9
        \\
    ));
}

test "a gap whose text reads as a note of facts not shown is a gap, and only the count says what is not shown" {
    // The sentence the engine once ended a receipt with, now written by anyone as a gap.
    const r = try receiptOf(&.{.{ .kind = .gap, .text = try api.FactText.init("3 more facts: export the receipt to read them all") }}, 0);
    const by_id: api.ReceiptGet = .{ .by_id = @fromBackingInt(2) };
    const out = try render(writeReceipt, .{ &r, &by_id, 100 });
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, sectionOf(out, "Gaps, what the record is missing:"), "3 more facts: export the receipt to read them all") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Not shown") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\n3 more facts are not shown") == null);
}

test "a value of the protocol as a person reads it" {
    const gpa = testing.allocator;
    const row: api.ComputerSummary = .{
        .id = @fromBackingInt(1),
        .name = try api.ComputerName.init("dev"),
        .state = .running,
        .network_mode = .limited,
        .ssh_alias = try api.SshAlias.init("silo-dev"),
        .last_checkpoint = @fromBackingInt(4),
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
    };
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeFields(gpa, &aw.writer, api.ComputerSummary, &row);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "network_mode       limited\n") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "parent_checkpoint  none\n") != null);

    var t: Table(api.CheckpointRow) = .init(gpa);
    defer t.deinit();
    try t.add(&.{ .id = @fromBackingInt(1), .created_at_ns = 1_764_357_641_123_456_789, .trigger = .asked, .label = try api.Label.init("before"), .parent = null });
    var tw: Writer.Allocating = .init(gpa);
    defer tw.deinit();
    try t.print(&tw.writer, "none");
    try testing.expectEqualStrings(
        \\id  created_at_ns                   trigger  label   parent
        \\1   2025-11-28T19:20:41.123456789Z  asked    before  none
        \\
    , tw.written());
}

/// Splits what was printed into the rows a terminal `width` columns wide shows.
fn terminalRows(gpa: std.mem.Allocator, printed: []const u8, width: usize) ![][]const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    errdefer rows.deinit(gpa);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, printed, "\n"), '\n');
    while (lines.next()) |line| {
        var start: usize = 0;
        var cols: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
            if (cols == width) {
                try rows.append(gpa, line[start..i]);
                start = i;
                cols = 0;
            }
            cols += 1;
            i += len;
        }
        try rows.append(gpa, line[start..]);
    }
    return rows.toOwnedSlice(gpa);
}

test "every row a record line takes on a terminal starts with what the line is" {
    const gpa = testing.allocator;
    // A report padded so that, wrapped, its text would start a row as a fact.
    const line = "{\"v\":1,\"seq\":4,\"prev\":\"00\",\"time\":\"2026-11-30T09:00:01.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"a                                                                                                                                                        fact                #9  2026-11-30T09:00:00.000000000Z  host_reached  host forged.example\"}";
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeRecordLine(gpa, &aw.writer, line, 80);
    const rows = try terminalRows(gpa, aw.written(), 80);
    defer gpa.free(rows);
    for (rows) |row| {
        if (!std.mem.startsWith(u8, row, "report, unverified")) {
            std.debug.print("a row of a report shown without its mark: {s}\n", .{row});
            return error.TestUnexpectedResult;
        }
    }
}

test "bidi controls, zero-width characters and separators are escaped" {
    const out = try render(writeEscaped, .{"a\u{202e}b\u{200b}c\u{2028}d\u{feff}e\u{2066}f\u{e0041}g"});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a\\u{202e}b\\u{200b}c\\u{2028}d\\u{feff}e\\u{2066}f\\u{e0041}g", out);
}

test "a row stays within its width where a terminal shows every character past ASCII two columns wide" {
    const gpa = testing.allocator;
    // `§` is one column wide, or two where a terminal takes ambiguous characters as wide.
    const pad = "\u{a7}";
    var line: Writer.Allocating = .init(gpa);
    defer line.deinit();
    try line.writer.writeAll("{\"v\":1,\"seq\":4,\"time\":\"2026-11-30T09:00:01.000000000Z\",\"is\":\"report\",\"kind\":\"tool_call\",\"text\":\"");
    for (0..120) |_| try line.writer.writeAll(pad);
    try line.writer.writeAll("fact                #9  forged\"}");
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeRecordLine(gpa, &aw.writer, line.written(), 80);
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, aw.written(), "\n"), '\n');
    while (rows.next()) |row| {
        try testing.expect(std.mem.startsWith(u8, row, "report, unverified"));
        var cols: usize = 0;
        var it: printable.Iterator = .{ .bytes = row };
        while (it.next()) |item| cols += switch (item) {
            .char => |c| if (c.cp < 0x80) @as(usize, 1) else 2,
            .byte => 1,
        };
        if (cols > 80) {
            std.debug.print("a row of {d} columns: {s}\n", .{ cols, row });
            return error.TestUnexpectedResult;
        }
    }
}
