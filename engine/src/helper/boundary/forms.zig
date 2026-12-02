//! The forms of a secret's value that the boundary looks for (`secret-values`): the value as it
//! is, and the value inside base64 at each of the three byte alignments, in the standard and the
//! URL-safe alphabet.
//!
//! Base64 writes three bytes as four characters, so a value that starts one or two bytes into a
//! group of three is written with other characters than the same value at the start of a group.
//! For each alignment, all the characters that depend on the value alone make one string, here
//! called the core. The character before the core and the one after it mix bits of the value with
//! bits of its neighbours: `lead_bits` and `trail_bits` say how many.
//!
//! Each form has a mask of the same length, made the same way from the bytes that replace the
//! value, so a removal keeps the length of what it changes, and what decodes from a masked base64
//! text is the mask where the value was.

const std = @import("std");

pub const value_max = 4096;

pub const Kind = enum(u8) {
    raw,
    b64_0,
    b64_1,
    b64_2,
    b64url_0,
    b64url_1,
    b64url_2,
    /// The value with each space written `+`, as a form field writes it.
    plus,
    /// Not a form: a removal found in a reader's view of the text (`escaped.zig`).
    escaped,

    pub fn isBase64(k: Kind) bool {
        return switch (k) {
            .raw, .plus, .escaped => false,
            else => true,
        };
    }

    pub fn isUrl(k: Kind) bool {
        return switch (k) {
            .b64url_0, .b64url_1, .b64url_2 => true,
            else => false,
        };
    }

    pub fn name(k: Kind) []const u8 {
        return switch (k) {
            .raw => "as-it-is",
            .plus => "form-encoded",
            .escaped => "escaped",
            .b64_0, .b64_1, .b64_2 => "base64",
            .b64url_0, .b64url_1, .b64url_2 => "base64url",
        };
    }
};

pub const Form = struct {
    /// Which secret of the set this is a form of.
    secret: u32,
    kind: Kind,
    /// The bytes looked for.
    text: []const u8,
    /// What replaces them, byte for byte.
    mask: []const u8,
    /// How many low bits of the base64 character before `text` come from the value: 0, 2 or 4.
    lead_bits: u3 = 0,
    /// The same bits of the mask, to write in their place.
    lead_val: u6 = 0,
    /// How many high bits of the base64 character after `text` come from the value: 0, 2 or 4.
    trail_bits: u3 = 0,
    /// The same bits of the mask, already in their place in the character's six bits.
    trail_val: u6 = 0,
};

const std_chars = std.base64.standard_alphabet_chars;
const url_chars = std.base64.url_safe_alphabet_chars;

/// The six bits a base64 character stands for, in the standard or the URL-safe alphabet.
pub fn sextet(c: u8, url: bool) ?u6 {
    return switch (c) {
        'A'...'Z' => @intCast(c - 'A'),
        'a'...'z' => @intCast(c - 'a' + 26),
        '0'...'9' => @intCast(c - '0' + 52),
        '+' => if (url) null else 62,
        '/' => if (url) null else 63,
        '-' => if (url) 62 else null,
        '_' => if (url) 63 else null,
        else => null,
    };
}

pub fn char(s: u6, url: bool) u8 {
    return if (url) url_chars[s] else std_chars[s];
}

/// Where the core of `len` bytes that start `a` bytes into a group of three lies in the base64
/// of the whole: the first character that depends on those bytes alone, and the one after the
/// last.
fn coreRange(a: usize, len: usize) struct { start: usize, end: usize } {
    return .{ .start = (8 * a + 5) / 6, .end = (8 * (a + len)) / 6 };
}

/// The core of `bytes` at alignment `a`, written into `out`.
fn writeCore(bytes: []const u8, a: usize, url: bool, out: []u8) []u8 {
    const range = coreRange(a, bytes.len);
    const chars = if (url) url_chars else std_chars;
    var n: usize = 0;
    var c = range.start;
    while (c < range.end) : (c += 1) {
        // Character `c` holds bits 6c to 6c+5 of the padded stream, where the value starts at bit 8a.
        const bit = 6 * c - 8 * a;
        const byte = bit / 8;
        const shift: u4 = @intCast(bit % 8);
        const hi: u16 = bytes[byte];
        const lo: u16 = if (byte + 1 < bytes.len) bytes[byte + 1] else 0;
        const pair: u16 = (hi << 8) | lo;
        out[n] = chars[@as(u6, @truncate(pair >> (10 - shift)))];
        n += 1;
    }
    return out[0..n];
}

fn coreLen(a: usize, len: usize) usize {
    const range = coreRange(a, len);
    return if (range.end > range.start) range.end - range.start else 0;
}

/// The forms of one value, each with its mask. `mask` has the value's length. Forms shorter than
/// `min_len` are left out: a search for so few characters would find them by chance.
pub const Built = struct {
    forms: []Form,
    storage: []u8,

    pub fn deinit(b: *Built, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, b.storage);
        gpa.free(b.storage);
        gpa.free(b.forms);
        b.* = undefined;
    }
};

pub const BuildError = error{ OutOfMemory, ValueTooLong, MaskLengthDiffers, ValueTooShort };

pub fn build(gpa: std.mem.Allocator, secret: u32, value: []const u8, mask: []const u8, min_len: usize) BuildError!Built {
    if (value.len > value_max) return error.ValueTooLong;
    if (mask.len != value.len) return error.MaskLengthDiffers;
    if (value.len < min_len) return error.ValueTooShort;

    var size: usize = 2 * value.len;
    var count: usize = 1;
    // A value with a space: as a form field writes it, each space `+`.
    const has_space = std.mem.findScalar(u8, value, ' ') != null;
    if (has_space) {
        size += 2 * value.len;
        count += 1;
    }
    for (0..3) |a| {
        const n = coreLen(a, value.len);
        if (n < min_len) continue;
        size += 4 * n;
        count += 2;
    }
    const storage = try gpa.alloc(u8, size);
    errdefer gpa.free(storage);
    const list = try gpa.alloc(Form, count);
    errdefer gpa.free(list);

    var used: usize = 0;
    var i: usize = 0;
    @memcpy(storage[0..value.len], value);
    @memcpy(storage[value.len..][0..value.len], mask);
    list[i] = .{ .secret = secret, .kind = .raw, .text = storage[0..value.len], .mask = storage[value.len..][0..value.len] };
    used = 2 * value.len;
    i += 1;
    if (has_space) {
        const text = storage[used..][0..value.len];
        for (value, text) |c, *o| o.* = if (c == ' ') '+' else c;
        const m = storage[used + value.len ..][0..value.len];
        @memcpy(m, mask);
        list[i] = .{ .secret = secret, .kind = .plus, .text = text, .mask = m };
        used += 2 * value.len;
        i += 1;
    }

    const kinds = [2][3]Kind{ .{ .b64_0, .b64_1, .b64_2 }, .{ .b64url_0, .b64url_1, .b64url_2 } };
    for (0..2) |alphabet| {
        const url = alphabet == 1;
        for (0..3) |a| {
            const n = coreLen(a, value.len);
            if (n < min_len) continue;
            const text = writeCore(value, a, url, storage[used..][0..n]);
            used += n;
            const mask_core = writeCore(mask, a, url, storage[used..][0..n]);
            used += n;
            var form: Form = .{ .secret = secret, .kind = kinds[alphabet][a], .text = text, .mask = mask_core };
            // Before the core: with one byte before the value, the character holds the value's
            // first four bits; with two, its first two.
            switch (a) {
                0 => {},
                1 => {
                    form.lead_bits = 4;
                    form.lead_val = @intCast(mask[0] >> 4);
                },
                2 => {
                    form.lead_bits = 2;
                    form.lead_val = @intCast(mask[0] >> 6);
                },
                else => unreachable,
            }
            // After the core: what is left of the value's last byte, in the character's high bits.
            const last = mask[mask.len - 1];
            switch ((a + value.len) % 3) {
                0 => {},
                1 => {
                    form.trail_bits = 2;
                    form.trail_val = @as(u6, @intCast(last & 0x03)) << 4;
                },
                2 => {
                    form.trail_bits = 4;
                    form.trail_val = @as(u6, @intCast(last & 0x0f)) << 2;
                },
                else => unreachable,
            }
            list[i] = form;
            i += 1;
        }
    }
    std.debug.assert(i == count and used == size);
    return .{ .forms = list, .storage = storage };
}

/// The base64 character before a core, with the bits that came from the value replaced.
pub fn fixLead(form: *const Form, c: u8) ?u8 {
    if (form.lead_bits == 0) return null;
    const url = form.kind.isUrl();
    const s = sextet(c, url) orelse return null;
    const keep: u6 = if (form.lead_bits == 4) 0b110000 else 0b111100;
    return char((s & keep) | form.lead_val, url);
}

/// The base64 character after a core, with the bits that came from the value replaced.
pub fn fixTrail(form: *const Form, c: u8) ?u8 {
    if (form.trail_bits == 0) return null;
    const url = form.kind.isUrl();
    const s = sextet(c, url) orelse return null;
    const keep: u6 = if (form.trail_bits == 2) 0b001111 else 0b000011;
    return char((s & keep) | form.trail_val, url);
}

const testing = std.testing;

test "the core at each alignment is found in the base64 of any surroundings" {
    const value = "sk-ant-" ++ "api03-Zm9vYmFyYmF6cXV4-0123456789abcdefghij";
    const mask = "sk-ant-" ++ "api03-XXXXXXXXXXXXXXXX-XXXXXXXXXXXXXXXXXXXX";
    var built = try build(testing.allocator, 0, value, mask, 8);
    defer built.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 7), built.forms.len);

    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    var plain: [256]u8 = undefined;
    var enc: [400]u8 = undefined;
    for (0..2000) |_| {
        const before = rnd.uintLessThan(usize, 40);
        const after = rnd.uintLessThan(usize, 40);
        rnd.bytes(plain[0..before]);
        @memcpy(plain[before..][0..value.len], value);
        rnd.bytes(plain[before + value.len ..][0..after]);
        const all = plain[0 .. before + value.len + after];
        inline for (.{ std.base64.standard, std.base64.standard_no_pad, std.base64.url_safe, std.base64.url_safe_no_pad }, 0..) |codec, ci| {
            const text = codec.Encoder.encode(&enc, all);
            const url = ci >= 2;
            const kind: Kind = switch (before % 3) {
                0 => if (url) .b64url_0 else .b64_0,
                1 => if (url) .b64url_1 else .b64_1,
                else => if (url) .b64url_2 else .b64_2,
            };
            const form = for (built.forms) |*f| {
                if (f.kind == kind) break f;
            } else unreachable;
            const at = std.mem.find(u8, text, form.text) orelse return error.CoreNotFound;
            // The core starts where the value's own characters start.
            try testing.expectEqual((8 * before + 5) / 6, at);
        }
    }
}

test "masking a core and its two neighbours decodes to the mask where the value was" {
    const value = "ghp" ++ "_0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R";
    const mask = "ghp" ++ "_zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz";
    var built = try build(testing.allocator, 0, value, mask, 8);
    defer built.deinit(testing.allocator);

    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    var plain: [200]u8 = undefined;
    var want: [200]u8 = undefined;
    var enc: [300]u8 = undefined;
    var dec: [200]u8 = undefined;
    for (0..3000) |_| {
        const before = rnd.uintLessThan(usize, 30);
        const after = rnd.uintLessThan(usize, 30);
        rnd.bytes(plain[0..before]);
        @memcpy(plain[before..][0..value.len], value);
        rnd.bytes(plain[before + value.len ..][0..after]);
        const n = before + value.len + after;
        @memcpy(want[0..n], plain[0..n]);
        @memcpy(want[before..][0..mask.len], mask);

        const url = rnd.boolean();
        const codec = if (url) std.base64.url_safe_no_pad else std.base64.standard_no_pad;
        const text = @constCast(codec.Encoder.encode(&enc, plain[0..n]));
        const kind: Kind = switch (before % 3) {
            0 => if (url) .b64url_0 else .b64_0,
            1 => if (url) .b64url_1 else .b64_1,
            else => if (url) .b64url_2 else .b64_2,
        };
        const form = for (built.forms) |*f| {
            if (f.kind == kind) break f;
        } else unreachable;
        const at = std.mem.find(u8, text, form.text).?;
        @memcpy(text[at..][0..form.mask.len], form.mask);
        if (at > 0) {
            if (fixLead(form, text[at - 1])) |c| text[at - 1] = c;
        }
        const end = at + form.text.len;
        if (end < text.len) {
            if (fixTrail(form, text[end])) |c| text[end] = c;
        }
        try codec.Decoder.decode(dec[0..n], text);
        try testing.expectEqualSlices(u8, want[0..n], dec[0..n]);
    }
}

test "a value too short, too long, or with a mask of another length is refused" {
    try testing.expectError(error.ValueTooShort, build(testing.allocator, 0, "short", "xxxxx", 8));
    try testing.expectError(error.MaskLengthDiffers, build(testing.allocator, 0, "long-enough-value", "x", 8));
    const big = try testing.allocator.alloc(u8, value_max + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    try testing.expectError(error.ValueTooLong, build(testing.allocator, 0, big, big, 8));
}
