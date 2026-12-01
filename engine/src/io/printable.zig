//! Which characters of a text are shown as they are, and which are written escaped: a text from
//! inside a computer, or from anyone, must never reach a terminal as a command to it, nor change
//! how the rest of a line reads. Control characters, DEL, the C1 controls, bytes that are not
//! UTF-8, and the characters that change how text is shown without being seen (bidi controls,
//! zero-width and other format characters, line and paragraph separators, tags) are escaped by
//! every writer of text the engine and its clients have: the JSON encoder and the receipts'
//! Markdown and JSON lines.

const std = @import("std");

/// Whether `cp` changes how a terminal shows text without being seen: a bidi control, a
/// zero-width or other format character, a line or paragraph separator, or a tag.
pub fn isInvisible(cp: u21) bool {
    return switch (cp) {
        0xad, 0x61c, 0x180e, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xfff9...0xfffb, 0xe0000...0xe007f => true,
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
/// cut to a size is never cut inside a character, which would leave it no UTF-8 at all.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    // A character holds at most three bytes after its first, each `10xxxxxx`: the cut moves back
    // to the start of the one it would split, and never further, past bytes that are no UTF-8.
    var back: usize = 0;
    while (back < 3 and end > 0 and text[end] & 0xc0 == 0x80) : (back += 1) end -= 1;
    return text[0..end];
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
    // Bytes that are no UTF-8 are cut where asked: they end no character. A run of bytes
    // `10xxxxxx` moves the cut back three bytes at most.
    try testing.expectEqualStrings("\xff\xff", cut("\xff\xff\xff", 2));
    try testing.expectEqualStrings("a\x80", cut("a\x80\x80\x80\x80\x80\x80", 5));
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
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeEscaped(&w, "a\x1b\xc2\x9b\u{202e}\xffb");
    try testing.expectEqualStrings("a\\x1b\\u{9b}\\u{202e}\\xffb", w.buffered());
    w = .fixed(&buf);
    try writeSafeJson(&w, "{\"t\":\"\xc2\x9b\u{202e}\x7f\xff\u{e0041}\"}");
    try testing.expectEqualStrings("{\"t\":\"\\u009b\\u202e\\u007f\\ufffd\\udb40\\udc41\"}", w.buffered());
}
