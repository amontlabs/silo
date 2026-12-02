//! Reads JSON as it arrives, in pieces of any size, and says what it reads through events.
//!
//! The format decoders stand on this (`adapters-follow-formats`). The bytes come from a program
//! inside a computer or from a host, so nothing here trusts them: no allocation, a nesting depth
//! of at most `depth_max`, a number of at most `number_max` bytes, and an error instead of a
//! guess on anything that is not JSON. A string of any length passes in pieces and is never
//! held whole. Strings come out with their escapes resolved, so a key written `"mod\u0065l"` is
//! the key `model`, as it is for the host that reads the same bytes. A UTF-16 half alone
//! (`\ud800` with no low half after it, or a low half with no high one) is read as U+FFFD and
//! counted in `lone_halves`, so what comes out is valid UTF-8 where the escapes are concerned.
//! Readers differ on such a half: Go's reads it as U+FFFD; Python's and JavaScript's keep it in
//! a string that is not UTF-8; Rust's `serde_json` and Zig's `std.json` refuse the document. A
//! decoder that refused it would leave a request that some provider reads unread, so this one
//! reads on, and the count says that the call was written to be read in more than one way.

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

/// U+FFFD, the character a UTF-16 half alone is read as.
const replacement = "\u{FFFD}";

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

const NumberState = enum { start, minus, zero, int, dot, frac, e, e_sign, exp };

/// What a byte does to a number being read.
const NumberStep = union(enum) {
    /// The byte belongs to the number, which is then in this state.
    next: NumberState,
    /// The number ended before this byte.
    ended,
    /// The byte makes the number no number.
    refused,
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
    /// A high surrogate waiting for its low one; `high_set` says whether one waits.
    high: u16 = 0,
    high_set: bool = false,
    /// UTF-16 halves found alone, each read as U+FFFD.
    lone_halves: u32 = 0,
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
        const n = std.unicode.utf8Encode(cp, &buf) catch |err| switch (err) {
            // Never reached: a surrogate is read as U+FFFD before it gets here, and no escape
            // names a code point past U+10FFFF. Should one, it is read as U+FFFD too.
            error.Utf8CannotEncodeSurrogateHalf, error.CodepointTooLarge => {
                t.emitString(sink, replacement, false);
                return;
            },
        };
        t.emitString(sink, buf[0..n], false);
    }

    /// A UTF-16 half alone: read as U+FFFD, and counted.
    fn loneHalf(t: *Tokenizer, sink: anytype) void {
        t.lone_halves +|= 1;
        t.emitString(sink, replacement, false);
    }

    /// Closes the container on top with `]` (`object` false) or `}` (`object` true).
    fn close(t: *Tokenizer, sink: anytype, object: bool, after: usize) Error!void {
        if (t.depth == 0 or t.inObject() != object) return t.fail(error.Syntax);
        t.depth -= 1;
        t.at = after;
        sink.event(if (object) .object_end else .array_end);
        t.valueEnded();
    }

    /// Reads the start of a value at `c`; `i` is the index after `c`. Returns how many bytes
    /// back reading resumes: 1 for a number, whose first byte is read again as a number's.
    fn startValue(t: *Tokenizer, sink: anytype, c: u8, i: usize, may_close: bool) Error!usize {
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
                if (!may_close) return t.fail(error.Syntax);
                try t.close(sink, false, i);
            },
            '"' => {
                t.is_key = false;
                t.state = .string;
            },
            '-', '0'...'9' => {
                t.number_len = 0;
                t.number_state = .start;
                t.state = .number;
                return 1;
            },
            't' => t.startLiteral("true"),
            'f' => t.startLiteral("false"),
            'n' => t.startLiteral("null"),
            else => return t.fail(error.Syntax),
        }
        return 0;
    }

    /// Takes the next bytes of the document. Calls `sink.event(Event)` for what they complete.
    pub fn feed(t: *Tokenizer, bytes: []const u8, sink: anytype) Error!void {
        var i: usize = 0;
        while (i < bytes.len) {
            const c = bytes[i];
            t.stopped = i;
            switch (t.state) {
                .failed => return t.failure,
                .value => {
                    i += 1;
                    i -= try t.startValue(sink, c, i, false);
                },
                .array_first => {
                    i += 1;
                    i -= try t.startValue(sink, c, i, true);
                },
                .object_first, .object_key => |s| {
                    i += 1;
                    switch (c) {
                        ' ', '\t', '\n', '\r' => {},
                        '"' => {
                            t.is_key = true;
                            t.state = .string;
                        },
                        '}' => switch (s) {
                            .object_first => try t.close(sink, true, i),
                            else => return t.fail(error.Syntax),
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
                        '}' => try t.close(sink, true, i),
                        ']' => try t.close(sink, false, i),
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
                    t.unit(sink, t.hex_value);
                },
                .surrogate_backslash => {
                    if (c != '\\') {
                        // A high half alone, then the string goes on: read as U+FFFD.
                        t.high_set = false;
                        t.loneHalf(sink);
                        t.state = .string;
                        continue;
                    }
                    i += 1;
                    t.state = .surrogate_u;
                },
                .surrogate_u => {
                    if (c != 'u') {
                        // A high half alone, then another escape: read as U+FFFD, and the escape
                        // is read from its letter.
                        t.high_set = false;
                        t.loneHalf(sink);
                        t.state = .string_escape;
                        continue;
                    }
                    i += 1;
                    t.hex_count = 0;
                    t.hex_value = 0;
                    t.state = .string_unicode;
                },
                .number => switch (t.numberStep(c)) {
                    .next => |n| {
                        if (t.number_len == number_max) return t.fail(error.NumberTooLong);
                        t.number[t.number_len] = c;
                        t.number_len += 1;
                        t.number_state = n;
                        i += 1;
                    },
                    // The number ended before this byte, which is read again as what follows.
                    .ended => {
                        sink.event(.{ .number = t.number[0..t.number_len] });
                        t.valueEnded();
                    },
                    .refused => return t.fail(error.Syntax),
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

    /// A UTF-16 code unit of a `\u` escape, complete.
    fn unit(t: *Tokenizer, sink: anytype, u: u16) void {
        const low = u >= 0xDC00 and u <= 0xDFFF;
        if (t.high_set and low) {
            const cp: u21 = 0x10000 + ((@as(u21, t.high) - 0xD800) << 10) + (u - 0xDC00);
            t.high_set = false;
            t.emitCodepoint(sink, cp);
            t.state = .string;
            return;
        }
        // A half alone is not a character. Readers differ on it (see the top of this file), so
        // it stands for U+FFFD, and the rest of the document is read (`model-traffic-read`).
        if (t.high_set) {
            t.high_set = false;
            t.loneHalf(sink);
        }
        if (u >= 0xD800 and u <= 0xDBFF) {
            t.high = u;
            t.high_set = true;
            t.state = .surrogate_backslash;
        } else if (low) {
            t.loneHalf(sink);
            t.state = .string;
        } else {
            t.emitCodepoint(sink, u);
            t.state = .string;
        }
    }

    fn numberStep(t: *const Tokenizer, c: u8) NumberStep {
        return switch (t.number_state) {
            .start => switch (c) {
                '-' => .{ .next = .minus },
                '0' => .{ .next = .zero },
                '1'...'9' => .{ .next = .int },
                else => .refused,
            },
            .minus => switch (c) {
                '0' => .{ .next = .zero },
                '1'...'9' => .{ .next = .int },
                else => .refused,
            },
            .zero => switch (c) {
                '.' => .{ .next = .dot },
                'e', 'E' => .{ .next = .e },
                // A digit after a leading zero is not a number.
                '0'...'9' => .refused,
                else => .ended,
            },
            .int => switch (c) {
                '0'...'9' => .{ .next = .int },
                '.' => .{ .next = .dot },
                'e', 'E' => .{ .next = .e },
                else => .ended,
            },
            .dot => switch (c) {
                '0'...'9' => .{ .next = .frac },
                else => .refused,
            },
            .frac => switch (c) {
                '0'...'9' => .{ .next = .frac },
                'e', 'E' => .{ .next = .e },
                else => .ended,
            },
            .e => switch (c) {
                '+', '-' => .{ .next = .e_sign },
                '0'...'9' => .{ .next = .exp },
                else => .refused,
            },
            .e_sign => switch (c) {
                '0'...'9' => .{ .next = .exp },
                else => .refused,
            },
            .exp => switch (c) {
                '0'...'9' => .{ .next = .exp },
                else => .ended,
            },
        };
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
                    .start, .minus, .dot, .e, .e_sign => return t.fail(error.Syntax),
                }
                if (t.depth != 0) return t.fail(error.Syntax);
                sink.event(.{ .number = t.number[0..t.number_len] });
                t.state = .done;
            },
            .value, .array_first, .object_first, .object_key, .colon, .after_value => return t.fail(error.Syntax),
            .string, .string_escape, .string_unicode, .surrogate_backslash, .surrogate_u, .literal => return t.fail(error.Syntax),
        }
    }

    /// Whether a whole document was read.
    pub fn complete(t: *const Tokenizer) bool {
        return switch (t.state) {
            .done => true,
            else => false,
        };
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
const trace = @import("trace.zig");

test "a document read whole and in pieces gives the same events" {
    const doc =
        \\{"model":"claude-fable-5-2","n":[1,-2.5e+3,0],"ok":true,"none":null,"no":false,
        \\ "esc":"a\"b\\c\/d\u0041\n\ud83d\ude00é","mod\u0065l":"again","deep":{"a":[{"b":{}}]}, "empty":"" }
    ;
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(testing.allocator);
    try trace.traceOf(testing.allocator, doc, null, 0, &whole);
    try testing.expectEqualStrings("{ k<model> s<claude-fable-5-2> k<n> [ #1 #-2.5e+3 #0 ] k<ok> true k<none> null k<no> false " ++
        "k<esc> s<a\"b\\c/dA\n\u{1F600}é> k<model> s<again> k<deep> { k<a> [ { k<b> { } } ] } k<empty> s<> } ", whole.items);

    var prng = std.Random.DefaultPrng.init(4);
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(testing.allocator);
    for (0..300) |_| {
        try trace.traceOf(testing.allocator, doc, prng.random(), 5, &pieces);
        try testing.expectEqualStrings(whole.items, pieces.items);
    }
}

test "what is not JSON is refused, and a document cut short is not complete" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const bad = [_][]const u8{
        "{",  "}",  "[1,]",     "{\"a\":}",   "{\"a\" 1}", "{a:1}", "[1 2]", "01",   "-",           "1.",
        "1e", "+1", "\"a",      "\"\\x\"",    "\"\\u12\"", "tru",   "nulll", "[1]]", "{\"a\":1}{}", "\"a\nb\"",
        "",   "  ", "[\"a\",]", "{\"a\":1,}", "1 2",       "nan",   "'a'",   "[}",   "{]",          "{\"a\":1]",
        "]",
    };
    for (bad) |doc| {
        try testing.expectError(error.Syntax, trace.traceOf(testing.allocator, doc, null, 0, &out));
    }
    // Top-level scalars are documents.
    try trace.traceOf(testing.allocator, " 42 ", null, 0, &out);
    try testing.expectEqualStrings("#42 ", out.items);
    try trace.traceOf(testing.allocator, "-0.5", null, 0, &out);
    try testing.expectEqualStrings("#-0.5 ", out.items);
}

test "a UTF-16 half alone is read as U+FFFD, counted, and the document is read on" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const cases = [_]struct { []const u8, []const u8, u32 }{
        .{ "\"\\ud800\"", "s<\u{FFFD}> ", 1 },
        .{ "\"\\udc00\"", "s<\u{FFFD}> ", 1 },
        .{ "\"\\ud83dx\"", "s<\u{FFFD}x> ", 1 },
        .{ "\"\\ud800\\ud800\\udc00\"", "s<\u{FFFD}\u{10000}> ", 1 },
        .{ "\"\\ud800\\n\"", "s<\u{FFFD}\n> ", 1 },
        .{ "\"\\udc00\\ud800\"", "s<\u{FFFD}\u{FFFD}> ", 2 },
        .{ "\"\\ud83d\\ude00\"", "s<\u{1F600}> ", 0 },
        .{ "{\"system\":\"\\ud800\",\"model\":\"m\"}", "{ k<system> s<\u{FFFD}> k<model> s<m> } ", 1 },
    };
    var prng = std.Random.DefaultPrng.init(7);
    for (cases) |case| {
        for (0..40) |round| {
            const halves = try trace.traceCounting(testing.allocator, case[0], if (round == 0) null else prng.random(), 3, &out);
            try testing.expectEqualStrings(case[1], out.items);
            try testing.expectEqual(case[2], halves);
            // What comes out is UTF-8.
            try testing.expect(std.unicode.utf8ValidateSlice(out.items));
        }
    }
}

test "nesting past the limit and a number past its length are refused by name" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const at_limit: [depth_max]u8 = @splat('[');
    const closes: [depth_max]u8 = @splat(']');
    try trace.traceOf(testing.allocator, &(at_limit ++ closes), null, 0, &out);
    try testing.expectError(error.TooDeep, trace.traceOf(testing.allocator, &(at_limit ++ "[".*), null, 0, &out));
    const digits: [number_max]u8 = @splat('7');
    try trace.traceOf(testing.allocator, &digits, null, 0, &out);
    try testing.expectError(error.NumberTooLong, trace.traceOf(testing.allocator, &(digits ++ "7".*), null, 0, &out));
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
        try trace.traceOf(testing.allocator, doc, null, 0, &mine);
        try testing.expect(try trace.stdTrace(testing.allocator, doc, &theirs));
        try testing.expectEqualStrings(theirs.items, mine.items);
    }
}
