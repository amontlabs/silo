//! Readings written as text, so that two can be compared: what the tests and the fuzz targets
//! read a document, a stream or a call into. Nothing here ships in a reading of traffic.
//!
//! A sink here never stops on a failed allocation: it notes it in `failed`, and the reading that
//! drives it returns `error.OutOfMemory` once it is done.

const std = @import("std");
const json = @import("json.zig");
const facts = @import("facts.zig");

/// Writes every event of the tokenizer as text.
pub const Trace = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    in_string: bool = false,
    failed: bool = false,

    pub fn event(t: *Trace, ev: json.Event) void {
        t.write(ev) catch |err| switch (err) {
            error.OutOfMemory => t.failed = true,
        };
    }

    fn piece(t: *Trace, mark: []const u8, p: json.Piece) error{OutOfMemory}!void {
        if (!t.in_string) {
            try t.out.appendSlice(t.gpa, mark);
            t.in_string = true;
        }
        try t.out.appendSlice(t.gpa, p.bytes);
        if (p.last) {
            try t.out.appendSlice(t.gpa, "> ");
            t.in_string = false;
        }
    }

    fn write(t: *Trace, ev: json.Event) error{OutOfMemory}!void {
        switch (ev) {
            .object_begin => try t.out.appendSlice(t.gpa, "{ "),
            .object_end => try t.out.appendSlice(t.gpa, "} "),
            .array_begin => try t.out.appendSlice(t.gpa, "[ "),
            .array_end => try t.out.appendSlice(t.gpa, "] "),
            .true => try t.out.appendSlice(t.gpa, "true "),
            .false => try t.out.appendSlice(t.gpa, "false "),
            .null => try t.out.appendSlice(t.gpa, "null "),
            .number => |n| {
                try t.out.appendSlice(t.gpa, "#");
                try t.out.appendSlice(t.gpa, n);
                try t.out.append(t.gpa, ' ');
            },
            .key => |p| try t.piece("k<", p),
            .string => |p| try t.piece("s<", p),
        }
    }
};

/// Reads `doc` in pieces of at most `max_piece` bytes, or whole with no `rnd`, into the trace of
/// its events. Returns how many UTF-16 halves it found alone.
pub fn traceCounting(gpa: std.mem.Allocator, doc: []const u8, rnd: ?std.Random, max_piece: usize, out: *std.ArrayList(u8)) (json.Error || error{OutOfMemory})!u32 {
    out.clearRetainingCapacity();
    var t: Trace = .{ .out = out, .gpa = gpa };
    var tok: json.Tokenizer = .{};
    var at: usize = 0;
    while (at < doc.len) {
        const n = if (rnd) |r| @min(doc.len - at, 1 + r.uintLessThan(usize, max_piece)) else doc.len - at;
        try tok.feed(doc[at..][0..n], &t);
        at += n;
    }
    try tok.finish(&t);
    if (t.failed) return error.OutOfMemory;
    return tok.lone_halves;
}

pub fn traceOf(gpa: std.mem.Allocator, doc: []const u8, rnd: ?std.Random, max_piece: usize, out: *std.ArrayList(u8)) (json.Error || error{OutOfMemory})!void {
    _ = try traceCounting(gpa, doc, rnd, max_piece, out);
}

/// The trace std's own scanner gives for `doc`, for comparison. False when it refuses the
/// document.
pub fn stdTrace(gpa: std.mem.Allocator, doc: []const u8, out: *std.ArrayList(u8)) error{ OutOfMemory, ScannerToken }!bool {
    out.clearRetainingCapacity();
    var scanner = std.json.Scanner.initCompleteInput(gpa, doc);
    defer scanner.deinit();
    var in_string = false;
    // Whether the next string at each depth is a key: tracked the way the tokenizer does.
    var stack: std.ArrayList(bool) = .empty;
    defer stack.deinit(gpa);
    var expect_key = false;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun => return false,
        };
        const starts_string = switch (token) {
            .string, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => true,
            else => false,
        };
        if (starts_string and !in_string) {
            try out.appendSlice(gpa, if (expect_key) "k<" else "s<");
            in_string = true;
        }
        var ended_value = false;
        switch (token) {
            .object_begin => {
                try out.appendSlice(gpa, "{ ");
                try stack.append(gpa, true);
                expect_key = true;
            },
            .array_begin => {
                try out.appendSlice(gpa, "[ ");
                try stack.append(gpa, false);
                expect_key = false;
            },
            .object_end => {
                try out.appendSlice(gpa, "} ");
                _ = stack.pop();
                ended_value = true;
            },
            .array_end => {
                try out.appendSlice(gpa, "] ");
                _ = stack.pop();
                ended_value = true;
            },
            .true => {
                try out.appendSlice(gpa, "true ");
                ended_value = true;
            },
            .false => {
                try out.appendSlice(gpa, "false ");
                ended_value = true;
            },
            .null => {
                try out.appendSlice(gpa, "null ");
                ended_value = true;
            },
            .number => |n| {
                try out.append(gpa, '#');
                try out.appendSlice(gpa, n);
                try out.append(gpa, ' ');
                ended_value = true;
            },
            // A scanner of complete input gives none of these.
            .partial_number, .allocated_number, .allocated_string => return error.ScannerToken,
            .partial_string => |s| try out.appendSlice(gpa, s),
            .partial_string_escaped_1 => |s| try out.appendSlice(gpa, &s),
            .partial_string_escaped_2 => |s| try out.appendSlice(gpa, &s),
            .partial_string_escaped_3 => |s| try out.appendSlice(gpa, &s),
            .partial_string_escaped_4 => |s| try out.appendSlice(gpa, &s),
            .string => |s| {
                try out.appendSlice(gpa, s);
                try out.appendSlice(gpa, "> ");
                in_string = false;
                if (expect_key) {
                    expect_key = false;
                } else {
                    ended_value = true;
                }
            },
            .end_of_document => return true,
        }
        if (ended_value) expect_key = stack.items.len > 0 and stack.items[stack.items.len - 1];
    }
}

/// Writes each fact and each line of the program's account as one line of text, with each tool
/// call's input joined and written when the call ends. A line of the program's account starts
/// with `program.`, so a test shows on which side of the line each one is.
pub const Lines = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    inputs: [8]std.ArrayList(u8) = @splat(.empty),
    failed: bool = false,

    pub fn deinit(l: *Lines) void {
        for (&l.inputs) |*i| i.deinit(l.gpa);
    }

    pub fn fact(l: *Lines, f: facts.Fact) void {
        l.writeFact(f) catch |err| switch (err) {
            error.OutOfMemory => l.failed = true,
        };
    }

    pub fn account(l: *Lines, a: facts.Account) void {
        l.writeAccount(a) catch |err| switch (err) {
            error.OutOfMemory => l.failed = true,
        };
    }

    fn line(l: *Lines, text: []const u8) error{OutOfMemory}!void {
        try l.out.appendSlice(l.gpa, text);
        try l.out.append(l.gpa, '\n');
    }

    fn writeFact(l: *Lines, f: facts.Fact) error{OutOfMemory}!void {
        var buf: [1024]u8 = undefined;
        switch (f) {
            .tool_input => |v| {
                if (v.index < l.inputs.len) try l.inputs[v.index].appendSlice(l.gpa, v.bytes);
            },
            .tool_call_end => |index| {
                try l.out.print(l.gpa, "tool_input index={d}", .{index});
                if (index < l.inputs.len) {
                    try l.out.append(l.gpa, ' ');
                    try l.out.appendSlice(l.gpa, l.inputs[index].items);
                    l.inputs[index].clearRetainingCapacity();
                }
                try l.out.append(l.gpa, '\n');
            },
            else => if (facts.asText(&buf, f)) |text| try l.line(text),
        }
    }

    fn writeAccount(l: *Lines, a: facts.Account) error{OutOfMemory}!void {
        var buf: [1024]u8 = undefined;
        try l.out.appendSlice(l.gpa, "program.");
        try l.line(facts.accountText(&buf, a));
    }
};
