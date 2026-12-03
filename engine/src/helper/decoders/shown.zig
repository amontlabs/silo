//! A text from inside a computer, written into a line of text without changing how the line
//! reads: what a program wrote as a model's name, an id or a tag must never end a line, start
//! another, or reach a terminal as a command to it. Control characters, DEL, the C1 controls,
//! bytes that are not UTF-8, and the characters that change how text is shown without being seen
//! (every default-ignorable character, bidi controls, variation selectors and tags among them,
//! the line and paragraph separators) are written escaped. The list of those characters is the
//! one of `io/printable.zig`, which this module cannot import: it imports nothing. The escapes
//! are Silo's own and not those of `printable.writeEscaped` byte for byte: a character is
//! `\uXXXX` (`\u{X}` past U+FFFF), a byte that is not UTF-8 is `\xNN`, and the backslash is
//! `\\`, so that an escape in the output is always the writer's.
//!
//! An escaped control byte takes six bytes of the line (`\uXXXX`; a byte that is not UTF-8 takes
//! four, `\xNN`), so the buffer a caller of `facts.asText` or `facts.accountText` gives must hold
//! the longest line with each of its texts six times as long: about 1.9 KB for a tool call with
//! its kind, id and name, which fits the 2048 bytes `trace.zig` gives. A line that does not fit
//! is written as a notice, never cut.

const std = @import("std");

/// Whether `cp` changes how a terminal shows text without being seen. The list is the one of
/// `io/printable.zig`.
fn isInvisible(cp: u21) bool {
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

/// Whether `cp` is written as it is.
fn isShown(cp: u21) bool {
    if (cp == '\\') return false;
    if (cp >= 0x20 and cp < 0x7f) return true;
    return cp >= 0xa0 and !isInvisible(cp);
}

/// `{f}` writes the text as it is, with each byte that is not shown escaped: `\\` for a
/// backslash, `\xNN` for a byte that is not UTF-8, `\uXXXX` for a character, `\u{X}` past U+FFFF.
pub const Shown = struct {
    text: []const u8,

    pub fn format(s: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var at: usize = 0;
        while (at < s.text.len) {
            const b = s.text[at];
            const len = std.unicode.utf8ByteSequenceLength(b) catch {
                try w.print("\\x{x:0>2}", .{b});
                at += 1;
                continue;
            };
            if (at + len > s.text.len) {
                try w.print("\\x{x:0>2}", .{b});
                at += 1;
                continue;
            }
            const seq = s.text[at..][0..len];
            const cp = std.unicode.utf8Decode(seq) catch {
                try w.print("\\x{x:0>2}", .{b});
                at += 1;
                continue;
            };
            at += len;
            if (cp == '\\') {
                try w.writeAll("\\\\");
            } else if (isShown(cp)) {
                try w.writeAll(seq);
            } else if (cp < 0x10000) {
                try w.print("\\u{x:0>4}", .{cp});
            } else {
                try w.print("\\u{{{x}}}", .{cp});
            }
        }
    }
};

const testing = std.testing;

fn shown(buf: []u8, text: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{f}", .{Shown{ .text = text }});
}

test "a text is written as it is, or escaped where it could change a line" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("plain é 😀 \\\\", try shown(&buf, "plain é 😀 \\"));
    try testing.expectEqualStrings("a\\u000ab\\u000d\\u001b\\u007f", try shown(&buf, "a\nb\r\x1b\x7f"));
    try testing.expectEqualStrings("\\u0085\\u202e\\u200b\\ufeff\\u{e0041}", try shown(&buf, "\u{85}\u{202e}\u{200b}\u{feff}\u{e0041}"));
    try testing.expectEqualStrings("\\xff\\xc3\\xe2\\x82", try shown(&buf, "\xff\xc3\xe2\x82"));
}
