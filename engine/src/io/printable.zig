//! Which characters of a text are shown as they are, and which are written escaped: a text from
//! inside a computer, or from anyone, must never reach a terminal as a command to it, nor change
//! how the rest of a line reads. Control characters, DEL, the C1 controls, bytes that are not
//! UTF-8, and the characters that change how text is shown without being seen (every
//! default-ignorable character, bidi controls, variation selectors and tags among them, and the
//! line and paragraph separators) are escaped by every writer of text the engine and its clients
//! have: the JSON encoder, the receipts' Markdown and JSON lines, and the command's text.

const std = @import("std");

/// Whether `cp` changes how a terminal shows text without being seen: every character Unicode
/// names `Default_Ignorable_Code_Point` (bidi controls, zero-width and other format characters,
/// variation selectors, the Hangul fillers that show as a blank, tags and the planes kept for
/// more of them), the line and paragraph separators, and the interlinear annotation marks.
pub fn isInvisible(cp: u21) bool {
    return switch (cp) {
        0xad,
        0x34f,
        0x61c,
        0x115f...0x1160,
        0x17b4...0x17b5,
        0x180b...0x180f,
        0x200b...0x200f,
        0x2028...0x202e,
        0x2060...0x206f,
        0x3164,
        0xfe00...0xfe0f,
        0xfeff,
        0xffa0,
        0xfff0...0xfffb,
        0x1bca0...0x1bca3,
        0x1d173...0x1d17a,
        0xe0000...0xe0fff,
        => true,
        else => false,
    };
}

/// Whether `cp` is written as it is: printable ASCII, or a character past the C1 controls that
/// is shown as itself.
pub fn isShown(cp: u21) bool {
    if (cp >= 0x20 and cp < 0x7f) return true;
    return cp >= 0xa0 and !isInvisible(cp);
}

/// The characters of a text: each a code point that decodes, with its bytes, or one byte that
/// does not.
pub const Iterator = struct {
    bytes: []const u8,
    at: usize = 0,

    pub const Item = union(enum) {
        char: struct { cp: u21, bytes: []const u8 },
        byte: u8,
    };

    pub fn next(self: *Iterator) ?Item {
        if (self.at >= self.bytes.len) return null;
        const b = self.bytes[self.at];
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            self.at += 1;
            return .{ .byte = b };
        };
        if (self.at + len > self.bytes.len) {
            self.at += 1;
            return .{ .byte = b };
        }
        const seq = self.bytes[self.at..][0..len];
        const cp = std.unicode.utf8Decode(seq) catch {
            self.at += 1;
            return .{ .byte = b };
        };
        self.at += len;
        return .{ .char = .{ .cp = cp, .bytes = seq } };
    }
};

/// Writes `cp` as JSON writes a character escaped: `\uXXXX`, or a pair of them past U+FFFF.
pub fn writeJsonEscape(w: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    if (cp < 0x10000) return w.print("\\u{x:0>4}", .{cp});
    const v = cp - 0x10000;
    try w.print("\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) });
}

/// Writes text that is already JSON, or JSON lines, with every character that must not reach a
/// terminal escaped as `\uXXXX`, and every byte that is not UTF-8 as U+FFFD. Valid JSON holds
/// them only in its strings, where the escape means the same character: the JSON means what it
/// meant. A newline, which ends a JSON line, stays.
pub fn writeSafeJson(w: *std.Io.Writer, json: []const u8) std.Io.Writer.Error!void {
    var it: Iterator = .{ .bytes = json };
    while (it.next()) |item| switch (item) {
        .byte => try w.writeAll("\\ufffd"),
        .char => |c| {
            if (isShown(c.cp) or c.cp == '\t' or c.cp == '\n') {
                try w.writeAll(c.bytes);
            } else if (c.cp < 0x20) {
                // Valid JSON holds a control character only between its values, as white space;
                // a newline ends a line of JSON lines, and stays.
                try w.writeByte(' ');
            } else try writeJsonEscape(w, c.cp);
        },
    };
}

/// Writes text for a person: as it is, but a control character or DEL as `\xNN`, another
/// character not shown as `\u{x}`, and a byte that is not UTF-8 as `\xNN`.
pub fn writeEscaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var it: Iterator = .{ .bytes = text };
    while (it.next()) |item| switch (item) {
        .byte => |b| try w.print("\\x{x:0>2}", .{b}),
        .char => |c| {
            if (isShown(c.cp)) {
                try w.writeAll(c.bytes);
            } else if (c.cp < 0x80) {
                try w.print("\\x{x:0>2}", .{c.cp});
            } else try w.print("\\u{{{x}}}", .{c.cp});
        },
    };
}

/// The longest start of `text` of at most `max` bytes that ends where a character ends: a text
/// cut to a size is never cut inside a character, which would leave it no UTF-8 at all. Bytes
/// that are no UTF-8 end no character and are cut where asked.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    // A character holds at most four bytes, so only its first byte in the last three before the
    // cut can start one the cut splits. The cut moves back to it when it does, and never for a
    // byte `10xxxxxx` after the cut, which starts nothing.
    var i = max;
    while (i > 0 and max - i < 3) {
        i -= 1;
        const b = text[i];
        if (b & 0xc0 == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(b) catch break;
        return if (i + len > max) text[0..i] else text[0..max];
    }
    return text[0..max];
}

/// Whether every character of `text` is one `isShown` shows as it is, the newline, or with
/// `tab` the tab: text a writer of this file wrote shows a terminal nothing it must not.
pub fn allShown(text: []const u8, tab: bool) bool {
    var it: Iterator = .{ .bytes = text };
    while (it.next()) |item| switch (item) {
        .byte => return false,
        .char => |c| if (!(isShown(c.cp) or c.cp == '\n' or (tab and c.cp == '\t'))) return false,
    };
    return true;
}

/// The columns a terminal may take to show `cp`, at most: 2 for every character past ASCII,
/// which may be wide, or of ambiguous width in a terminal that shows those wide. A row measured
/// so never takes more than it was given, on any terminal.
pub fn columnsOf(cp: u21) usize {
    return if (cp < 0x80) 1 else 2;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a text cut to a size ends where a character ends" {
    try testing.expectEqualStrings("ab", cut("ab", 5));
    try testing.expectEqualStrings("a", cut("a\u{e9}", 2));
    try testing.expectEqualStrings("a\u{e9}", cut("a\u{e9}b", 3));
    try testing.expectEqualStrings("", cut("\u{1f600}", 3));
    try testing.expectEqualStrings("\u{1f600}", cut("\u{1f600}x", 4));
    // Bytes that are no UTF-8 are cut where asked: they end no character.
    try testing.expectEqualStrings("\xff\xff", cut("\xff\xff\xff", 2));
    try testing.expectEqualStrings("a\x80\x80\x80\x80", cut("a\x80\x80\x80\x80\x80\x80", 5));
    // A byte `10xxxxxx` right after the cut starts no character: the character before it is
    // whole, and stays.
    try testing.expectEqualStrings("a\u{1f600}", cut("a\u{1f600}\x80", 5));
    try testing.expectEqualStrings("ab", cut("ab\x80", 2));
    try testing.expectEqualStrings("a\u{e9}", cut("a\u{e9}\xbf\xbf", 3));
    // Each cut inside a character of four bytes, and each cut before it.
    const text = "a\u{1f600}\x80";
    for ([_][2]usize{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 4, 1 }, .{ 5, 5 } }) |c| {
        try testing.expectEqualStrings(text[0..c[1]], cut(text, c[0]));
    }
}

test "a text cut to fit ends between two characters" {
    try testing.expectEqualStrings("ab", cut("ab", 2));
    try testing.expectEqualStrings("a", cut("ab", 1));
    // Two, three and four bytes: each cut inside, and each cut after it.
    for ([_][]const u8{ "é", "€", "𝄞" }) |c| {
        var buf: [5]u8 = undefined;
        buf[0] = 'a';
        @memcpy(buf[1..][0..c.len], c);
        const text = buf[0 .. 1 + c.len];
        for (1..c.len + 1) |at| try testing.expectEqualStrings("a", cut(text, at));
        try testing.expectEqualStrings(text, cut(text, text.len));
    }
}

test "what is shown as it is, and what is escaped" {
    for ([_]u21{ 'a', ' ', '~', 0xa0, 0xe9, 0x1f600, 0x4e2d }) |cp| try testing.expect(isShown(cp));
    for ([_]u21{ 0, 0x1b, '\n', 0x7f, 0x80, 0x9b, 0x9f, 0xad, 0x200b, 0x202e, 0x2028, 0x2066, 0xfeff, 0xe0041 }) |cp| try testing.expect(!isShown(cp));
    // Every `Default_Ignorable_Code_Point`, at each end of its range: a blank that is a letter
    // (U+3164, U+FFA0) and a variation selector past the tags (U+E0168) among them.
    for ([_]u21{ 0x34f, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b, 0x180f, 0x3164, 0xfe00, 0xfe0f, 0xffa0, 0xfff0, 0xfff8, 0x1bca0, 0x1bca3, 0x1d173, 0x1d17a, 0xe0000, 0xe0100, 0xe0168, 0xe01ef, 0xe0fff }) |cp| try testing.expect(!isShown(cp));
    // And the characters next to them are shown.
    for ([_]u21{ 0x34e, 0x350, 0x115e, 0x1161, 0x17b3, 0x17b6, 0x180a, 0x1810, 0x3163, 0x3165, 0xfdff, 0xfe10, 0xff9f, 0xffa1, 0xffef, 0xfffc, 0x1bc9f, 0x1bca4, 0x1d172, 0x1d17b, 0xdffff, 0xe1000 }) |cp| try testing.expect(isShown(cp));
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeEscaped(&w, "a\x1b\xc2\x9b\u{202e}\xffb");
    try testing.expectEqualStrings("a\\x1b\\u{9b}\\u{202e}\\xffb", w.buffered());
    w = .fixed(&buf);
    try writeSafeJson(&w, "{\"t\":\"\xc2\x9b\u{202e}\x7f\xff\u{e0041}\"}");
    try testing.expectEqualStrings("{\"t\":\"\\u009b\\u202e\\u007f\\ufffd\\udb40\\udc41\"}", w.buffered());
    w = .fixed(&buf);
    try writeEscaped(&w, "a\u{3164}b\u{e0168}");
    try testing.expectEqualStrings("a\\u{3164}b\\u{e0168}", w.buffered());
    try testing.expect(allShown("a\n\u{e9}", false));
    try testing.expect(!allShown("a\tb", false));
    try testing.expect(allShown("a\tb", true));
    for ([_][]const u8{ "\x1b", "\xff", "\u{3164}", "\u{e0168}", "\r" }) |t| try testing.expect(!allShown(t, true));
}
