//! Reads JSON as it arrives, in pieces of any size, and says what it reads through events.
//!
//! The format parsers stand on this (`adapters-follow-formats`). The bytes come from a program
//! inside a computer or from a host, so nothing here trusts them: no allocation, a nesting depth
//! of at most `depth_max`, a number of at most `number_max` bytes, and an error instead of a
//! guess on anything that is not JSON. A string of any length passes in pieces and is never
//! held whole. Strings come out with their escapes resolved, so a key written `"mod\u0065l"` is
//! the key `model`, as it is for the host that reads the same bytes.

const std = @import("std");

pub const depth_max = 128;
pub const number_max = 64;

pub const Error = error{
    /// Not JSON.
    Syntax,
    /// Nested deeper than `depth_max`.
    TooDeep,
    /// A number longer than `number_max` bytes.
    NumberTooLong,
};

pub const Piece = struct {
    /// Bytes of the string, escapes resolved. Valid during the call only.
    bytes: []const u8,
    /// Whether the string ends with this piece.
    last: bool,
};

pub const Event = union(enum) {
    object_begin,
    object_end,
    array_begin,
    array_end,
    /// A piece of an object's key.
    key: Piece,
    /// A piece of a string value.
    string: Piece,
    /// A number, as it is written.
    number: []const u8,
    true,
    false,
    null,
};

const State = enum {
    /// Before a value.
    value,
    /// After `[`: a value, or `]`.
    array_first,
    /// After `{`: a key, or `}`.
    object_first,
    /// After `,` in an object: a key.
    object_key,
    /// After a key: `:`.
    colon,
    /// After a value: `,`, the container's end, or the end of the document.
    after_value,
    string,
    string_escape,
    string_unicode,
    /// After a high surrogate: the `\` of the low one.
    surrogate_backslash,
    /// After that `\`: the `u`.
    surrogate_u,
    number,
    literal,
    /// The document's one value is read: only white space may follow.
    done,
    failed,
};

pub const Tokenizer = struct {
    state: State = .value,
    /// One bit per open container, set for an object.
    stack: [depth_max / 8]u8 = @splat(0),
    depth: u16 = 0,
    /// Whether the string being read is a key.
    is_key: bool = false,
    /// The hex digits of a `\u` escape read so far, and their value.
    hex_count: u3 = 0,
    hex_value: u16 = 0,
    /// A high surrogate waiting for its low one.
    high: u16 = 0,
    number: [number_max]u8 = undefined,
    number_len: u8 = 0,
    number_state: NumberState = .start,
    literal: []const u8 = "",
    literal_at: u8 = 0,
    failure: Error = error.Syntax,
    /// During an event that opens or closes a container: the index, in the bytes being fed, of
    /// its opening byte, or of the byte after its closing one. So a sink can take a value's
    /// bytes as they are written.
    at: usize = 0,
    /// After a feed that failed: the index of the byte it failed on.
    stopped: usize = 0,

    const NumberState = enum { start, minus, zero, int, dot, frac, e, e_sign, exp };

    fn fail(t: *Tokenizer, err: Error) Error {
        t.state = .failed;
        t.failure = err;
        return err;
    }

    fn push(t: *Tokenizer, object: bool) Error!void {
        if (t.depth == depth_max) return t.fail(error.TooDeep);
        const byte = t.depth / 8;
        const bit: u3 = @intCast(t.depth % 8);
        if (object) t.stack[byte] |= @as(u8, 1) << bit else t.stack[byte] &= ~(@as(u8, 1) << bit);
        t.depth += 1;
    }

    fn inObject(t: *const Tokenizer) bool {
        const top = t.depth - 1;
        return (t.stack[top / 8] >> @intCast(top % 8)) & 1 == 1;
    }

    /// What follows a value that just ended.
    fn valueEnded(t: *Tokenizer) void {
        t.state = if (t.depth == 0) .done else .after_value;
    }

    fn emitString(t: *Tokenizer, sink: anytype, bytes: []const u8, last: bool) void {
        if (t.is_key) sink.event(.{ .key = .{ .bytes = bytes, .last = last } }) else sink.event(.{ .string = .{ .bytes = bytes, .last = last } });
    }

    fn emitCodepoint(t: *Tokenizer, sink: anytype, cp: u21) void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        t.emitString(sink, buf[0..n], false);
    }

    /// Takes the next bytes of the document. Calls `sink.event(Event)` for what they complete.
    pub fn feed(t: *Tokenizer, bytes: []const u8, sink: anytype) Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            const c = bytes[i];
            t.stopped = i;
            switch (t.state) {
                .failed => return t.failure,
                .value, .array_first => {
                    i += 1;
                    switch (c) {
                        ' ', '\t', '\n', '\r' => {},
                        '{' => {
                            try t.push(true);
                            t.state = .object_first;
                            t.at = i - 1;
                            sink.event(.object_begin);
                        },
                        '[' => {
                            try t.push(false);
                            t.state = .array_first;
                            t.at = i - 1;
                            sink.event(.array_begin);
                        },
                        ']' => {
                            if (t.state != .array_first) return t.fail(error.Syntax);
                            t.depth -= 1;
                            t.at = i;
                            sink.event(.array_end);
                            t.valueEnded();
                        },
                        '"' => {
                            t.is_key = false;
                            t.state = .string;
                        },
                        '-', '0'...'9' => {
                            t.number_len = 0;
                            t.number_state = .start;
                            t.state = .number;
                            i -= 1;
                        },
                        't' => t.startLiteral("true"),
                        'f' => t.startLiteral("false"),
                        'n' => t.startLiteral("null"),
                        else => return t.fail(error.Syntax),
                    }
                },
                .object_first, .object_key => {
                    i += 1;
                    switch (c) {
                        ' ', '\t', '\n', '\r' => {},
                        '"' => {
                            t.is_key = true;
                            t.state = .string;
                        },
                        '}' => {
                            if (t.state != .object_first) return t.fail(error.Syntax);
                            t.depth -= 1;
                            t.at = i;
                            sink.event(.object_end);
                            t.valueEnded();
                        },
                        else => return t.fail(error.Syntax),
                    }
                },
                .colon => {
                    i += 1;
                    switch (c) {
                        ' ', '\t', '\n', '\r' => {},
                        ':' => t.state = .value,
                        else => return t.fail(error.Syntax),
                    }
                },
                .after_value => {
                    i += 1;
                    switch (c) {
                        ' ', '\t', '\n', '\r' => {},
                        ',' => t.state = if (t.inObject()) .object_key else .value,
                        '}' => {
                            if (!t.inObject()) return t.fail(error.Syntax);
                            t.depth -= 1;
                            t.at = i;
                            sink.event(.object_end);
                            t.valueEnded();
                        },
                        ']' => {
                            if (t.inObject()) return t.fail(error.Syntax);
                            t.depth -= 1;
                            t.at = i;
                            sink.event(.array_end);
                            t.valueEnded();
                        },
                        else => return t.fail(error.Syntax),
                    }
                },
                .done => {
                    i += 1;
                    switch (c) {
                        ' ', '\t', '\n', '\r' => {},
                        else => return t.fail(error.Syntax),
                    }
                },
                .string => {
                    // As many plain bytes as there are, in one piece.
                    var j = i;
                    while (j < bytes.len) : (j += 1) {
                        const b = bytes[j];
                        if (b == '"' or b == '\\' or b < 0x20) break;
                    }
                    if (j == bytes.len) {
                        if (j > i) t.emitString(sink, bytes[i..j], false);
                        i = j;
                        continue;
                    }
                    switch (bytes[j]) {
                        '"' => {
                            t.emitString(sink, bytes[i..j], true);
                            if (t.is_key) t.state = .colon else t.valueEnded();
                        },
                        '\\' => {
                            if (j > i) t.emitString(sink, bytes[i..j], false);
                            t.state = .string_escape;
                        },
                        // A control character is never written raw inside a string. What came
                        // before it is told first, so that what is told of a broken document does
                        // not depend on how its bytes were cut.
                        else => {
                            if (j > i) t.emitString(sink, bytes[i..j], false);
                            t.stopped = j;
                            return t.fail(error.Syntax);
                        },
                    }
                    i = j + 1;
                },
                .string_escape => {
                    i += 1;
                    const out: u8 = switch (c) {
                        '"' => '"',
                        '\\' => '\\',
                        '/' => '/',
                        'b' => 0x08,
                        'f' => 0x0c,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'u' => {
                            t.hex_count = 0;
                            t.hex_value = 0;
                            t.state = .string_unicode;
                            continue;
                        },
                        else => return t.fail(error.Syntax),
                    };
                    t.emitString(sink, &.{out}, false);
                    t.state = .string;
                },
                .string_unicode => {
                    i += 1;
                    const d: u16 = switch (c) {
                        '0'...'9' => c - '0',
                        'a'...'f' => c - 'a' + 10,
                        'A'...'F' => c - 'A' + 10,
                        else => return t.fail(error.Syntax),
                    };
                    t.hex_value = (t.hex_value << 4) | d;
                    t.hex_count += 1;
                    if (t.hex_count < 4) continue;
                    const unit = t.hex_value;
                    if (t.high != 0) {
                        // The second half of a pair, or not: a half alone is not a character.
                        if (unit < 0xDC00 or unit > 0xDFFF) return t.fail(error.Syntax);
                        const cp: u21 = 0x10000 + ((@as(u21, t.high) - 0xD800) << 10) + (unit - 0xDC00);
                        t.high = 0;
                        t.emitCodepoint(sink, cp);
                        t.state = .string;
                    } else if (unit >= 0xD800 and unit <= 0xDBFF) {
                        t.high = unit;
                        t.state = .surrogate_backslash;
                    } else if (unit >= 0xDC00 and unit <= 0xDFFF) {
                        return t.fail(error.Syntax);
                    } else {
                        t.emitCodepoint(sink, unit);
                        t.state = .string;
                    }
                },
                .surrogate_backslash => {
                    i += 1;
                    if (c != '\\') return t.fail(error.Syntax);
                    t.state = .surrogate_u;
                },
                .surrogate_u => {
                    i += 1;
                    if (c != 'u') return t.fail(error.Syntax);
                    t.hex_count = 0;
                    t.hex_value = 0;
                    t.state = .string_unicode;
                },
                .number => {
                    const next: ?NumberState = switch (t.number_state) {
                        .start => switch (c) {
                            '-' => .minus,
                            '0' => .zero,
                            '1'...'9' => .int,
                            else => null,
                        },
                        .minus => switch (c) {
                            '0' => .zero,
                            '1'...'9' => .int,
                            else => return t.fail(error.Syntax),
                        },
                        .zero => switch (c) {
                            '.' => .dot,
                            'e', 'E' => .e,
                            // A digit after a leading zero is not a number.
                            '0'...'9' => return t.fail(error.Syntax),
                            else => null,
                        },
                        .int => switch (c) {
                            '0'...'9' => .int,
                            '.' => .dot,
                            'e', 'E' => .e,
                            else => null,
                        },
                        .dot => switch (c) {
                            '0'...'9' => .frac,
                            else => return t.fail(error.Syntax),
                        },
                        .frac => switch (c) {
                            '0'...'9' => .frac,
                            'e', 'E' => .e,
                            else => null,
                        },
                        .e => switch (c) {
                            '+', '-' => .e_sign,
                            '0'...'9' => .exp,
                            else => return t.fail(error.Syntax),
                        },
                        .e_sign => switch (c) {
                            '0'...'9' => .exp,
                            else => return t.fail(error.Syntax),
                        },
                        .exp => switch (c) {
                            '0'...'9' => .exp,
                            else => null,
                        },
                    };
                    if (next) |n| {
                        if (t.number_len == number_max) return t.fail(error.NumberTooLong);
                        t.number[t.number_len] = c;
                        t.number_len += 1;
                        t.number_state = n;
                        i += 1;
                    } else {
                        // The number ended before this byte, which is read again as what follows.
                        sink.event(.{ .number = t.number[0..t.number_len] });
                        t.valueEnded();
                    }
                },
                .literal => {
                    i += 1;
                    if (c != t.literal[t.literal_at]) return t.fail(error.Syntax);
                    t.literal_at += 1;
                    if (t.literal_at == t.literal.len) {
                        switch (t.literal[0]) {
                            't' => sink.event(.true),
                            'f' => sink.event(.false),
                            else => sink.event(.null),
                        }
                        t.valueEnded();
                    }
                },
            }
        }
    }

    fn startLiteral(t: *Tokenizer, comptime text: []const u8) void {
        t.literal = text;
        t.literal_at = 1;
        t.state = .literal;
    }

    /// Says that the document ended. A document cut short is an error.
    pub fn finish(t: *Tokenizer, sink: anytype) Error!void {
        switch (t.state) {
            .done => {},
            .failed => return t.failure,
            .number => {
                // A number at the top level ends with the document.
                switch (t.number_state) {
                    .zero, .int, .frac, .exp => {},
                    else => return t.fail(error.Syntax),
                }
                if (t.depth != 0) return t.fail(error.Syntax);
                sink.event(.{ .number = t.number[0..t.number_len] });
                t.state = .done;
            },
            else => return t.fail(error.Syntax),
        }
    }

    /// Whether a whole document was read.
    pub fn complete(t: *const Tokenizer) bool {
        return t.state == .done;
    }
};

/// A number's text as an unsigned count, when it is one: digits only, and no larger than a u64.
pub fn count(text: []const u8) ?u64 {
    if (text.len == 0 or text.len > 20) return null;
    var n: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        n = std.math.mul(u64, n, 10) catch return null;
        n = std.math.add(u64, n, c - '0') catch return null;
    }
    return n;
}

const testing = std.testing;

/// Writes every event as text, so that two readings can be compared.
pub const Trace = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    in_string: bool = false,

    pub fn event(t: *Trace, ev: Event) void {
        t.write(ev) catch @panic("OOM");
    }

    fn write(t: *Trace, ev: Event) !void {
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
            .key, .string => |p| {
                if (!t.in_string) {
                    try t.out.appendSlice(t.gpa, if (ev == .key) "k<" else "s<");
                    t.in_string = true;
                }
                try t.out.appendSlice(t.gpa, p.bytes);
                if (p.last) {
                    try t.out.appendSlice(t.gpa, "> ");
                    t.in_string = false;
                }
            },
        }
    }
};

/// Reads `doc` in pieces of at most `max_piece` bytes and returns the trace of its events.
pub fn traceOf(gpa: std.mem.Allocator, doc: []const u8, rnd: ?std.Random, max_piece: usize, out: *std.ArrayList(u8)) Error!void {
    out.clearRetainingCapacity();
    var trace: Trace = .{ .out = out, .gpa = gpa };
    var t: Tokenizer = .{};
    var at: usize = 0;
    while (at < doc.len) {
        const n = if (rnd) |r| @min(doc.len - at, 1 + r.uintLessThan(usize, max_piece)) else doc.len - at;
        try t.feed(doc[at..][0..n], &trace);
        at += n;
    }
    try t.finish(&trace);
}

test "a document read whole and in pieces gives the same events" {
    const doc =
        \\{"model":"claude-fable-5-2","n":[1,-2.5e+3,0],"ok":true,"none":null,"no":false,
        \\ "esc":"a\"b\\c\/d\u0041\n\ud83d\ude00é","mod\u0065l":"again","deep":{"a":[{"b":{}}]}, "empty":"" }
    ;
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(testing.allocator);
    try traceOf(testing.allocator, doc, null, 0, &whole);
    try testing.expectEqualStrings("{ k<model> s<claude-fable-5-2> k<n> [ #1 #-2.5e+3 #0 ] k<ok> true k<none> null k<no> false " ++
        "k<esc> s<a\"b\\c/dA\n\u{1F600}é> k<model> s<again> k<deep> { k<a> [ { k<b> { } } ] } k<empty> s<> } ", whole.items);

    var prng = std.Random.DefaultPrng.init(4);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(testing.allocator);
    for (0..300) |_| {
        try traceOf(testing.allocator, doc, prng.random(), 5, &pieces);
        try testing.expectEqualStrings(whole.items, pieces.items);
    }
}

test "what is not JSON is refused, and a document cut short is not complete" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const bad = [_][]const u8{
        "{",           "}",        "[1,]",         "{\"a\":}", "{\"a\" 1}", "{a:1}",       "[1 2]",       "01",  "-",     "1.",
        "1e",          "+1",       "\"a",          "\"\\x\"",  "\"\\u12\"", "\"\\ud800\"", "\"\\udc00\"", "tru", "nulll", "[1]]",
        "{\"a\":1}{}", "\"a\nb\"", "\"\\ud83dx\"", "",         "  ",        "[\"a\",]",    "{\"a\":1,}",  "1 2", "nan",   "'a'",
    };
    for (bad) |doc| {
        try testing.expectError(error.Syntax, traceOf(testing.allocator, doc, null, 0, &out));
    }
    // Top-level scalars are documents.
    try traceOf(testing.allocator, " 42 ", null, 0, &out);
    try testing.expectEqualStrings("#42 ", out.items);
    try traceOf(testing.allocator, "-0.5", null, 0, &out);
    try testing.expectEqualStrings("#-0.5 ", out.items);
}

test "nesting past the limit and a number past its length are refused by name" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const at_limit: [depth_max]u8 = @splat('[');
    const closes: [depth_max]u8 = @splat(']');
    try traceOf(testing.allocator, &(at_limit ++ closes), null, 0, &out);
    try testing.expectError(error.TooDeep, traceOf(testing.allocator, &(at_limit ++ "[".*), null, 0, &out));
    const digits: [number_max]u8 = @splat('7');
    try traceOf(testing.allocator, &digits, null, 0, &out);
    try testing.expectError(error.NumberTooLong, traceOf(testing.allocator, &(digits ++ "7".*), null, 0, &out));
}

test "a count is digits that fit a u64" {
    try testing.expectEqual(@as(?u64, 0), count("0"));
    try testing.expectEqual(@as(?u64, 18446744073709551615), count("18446744073709551615"));
    try testing.expectEqual(@as(?u64, null), count("18446744073709551616"));
    try testing.expectEqual(@as(?u64, null), count("-1"));
    try testing.expectEqual(@as(?u64, null), count("1.0"));
    try testing.expectEqual(@as(?u64, null), count("1e3"));
    try testing.expectEqual(@as(?u64, null), count(""));
}

/// The trace std's own scanner gives for `doc`, for comparison. Null when it refuses the document.
pub fn stdTrace(gpa: std.mem.Allocator, doc: []const u8, out: *std.ArrayList(u8)) !bool {
    out.clearRetainingCapacity();
    var scanner = std.json.Scanner.initCompleteInput(gpa, doc);
    defer scanner.deinit();
    var in_string = false;
    // Whether the next string at each depth is a key: tracked the way the tokenizer does.
    var stack: std.ArrayList(u8) = .empty;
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
                try stack.append(gpa, 'o');
                expect_key = true;
            },
            .array_begin => {
                try out.appendSlice(gpa, "[ ");
                try stack.append(gpa, 'a');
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
            .partial_number, .allocated_number, .allocated_string => unreachable,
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
        if (ended_value) expect_key = stack.items.len > 0 and stack.items[stack.items.len - 1] == 'o';
    }
}

test "the tokenizer and std's scanner read the same documents the same way" {
    const docs = [_][]const u8{
        "{\"a\":[1,2,{\"b\":null}],\"c\":\"x\\ny\\u00e9\\ud83d\\ude00\",\"d\":-1.5e-7,\"\":{}}",
        "[]",
        "[[[[\"deep\"]]]]",
        "\"just a string\"",
        "{\"k\":\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"}",
        "  [ true , false , null ]  ",
    };
    var mine: std.ArrayList(u8) = .empty;
    defer mine.deinit(testing.allocator);
    var theirs: std.ArrayList(u8) = .empty;
    defer theirs.deinit(testing.allocator);
    for (docs) |doc| {
        try traceOf(testing.allocator, doc, null, 0, &mine);
        try testing.expect(try stdTrace(testing.allocator, doc, &theirs));
        try testing.expectEqualStrings(theirs.items, mine.items);
    }
}
