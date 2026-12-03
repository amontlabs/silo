//! The JSON of the helper's control socket (`control.zig`): a strict reader and a writer of the
//! few shapes its frames take, with no allocator and no copy of a string anywhere but the
//! caller's buffers, which the caller wipes.
//!
//! A frame's strings can hold a secret's value. `std.json` decodes `\uXXXX` through a small
//! temporary of its own and coerces `"22"` to a number and `[47,97]` to a string; this reader
//! does neither. It reads:
//!
//! - an integer as plain decimal digits, no sign, no leading zero, no fraction, within its type;
//! - a string as a JSON string, decoded straight into the scratch, valid UTF-8 with no lone
//!   surrogate;
//! - a list of strings as an array of strings;
//! - an enum as the string of its name;
//! - `void` as `{}`;
//! - a struct as an object of exactly its fields, each once, any with a default optional;
//! - a tagged union as an object of one key, its tag, whose value is the payload.
//!
//! Nothing may follow the value but blanks.

const std = @import("std");

pub const Error = error{Invalid};

/// The scratch's alignment: the lists of strings are kept there.
pub const scratch_align = @alignOf([]const u8);

/// Reads `input` as one `T`. Every string and list it returns lies in `scratch`.
pub fn parse(comptime T: type, input: []const u8, scratch: []align(scratch_align) u8) Error!T {
    var p: Parser = .{ .in = input, .scratch = scratch, .high = scratch.len };
    p.blanks();
    const v = try p.value(T);
    p.blanks();
    if (p.i != p.in.len) return error.Invalid;
    return v;
}

const Parser = struct {
    in: []const u8,
    i: usize = 0,
    scratch: []align(scratch_align) u8,
    /// The strings' bytes grow up from the start of the scratch.
    low: usize = 0,
    /// The lists' slices grow down from its end.
    high: usize,

    fn blanks(p: *Parser) void {
        while (p.i < p.in.len and (p.in[p.i] == ' ' or p.in[p.i] == '\t' or p.in[p.i] == '\r')) p.i += 1;
    }

    fn take(p: *Parser, ch: u8) Error!void {
        p.blanks();
        if (p.i >= p.in.len or p.in[p.i] != ch) return error.Invalid;
        p.i += 1;
    }

    /// Whether the next byte, after blanks, is `ch`; taken when it is.
    fn takeIf(p: *Parser, ch: u8) bool {
        p.blanks();
        if (p.i < p.in.len and p.in[p.i] == ch) {
            p.i += 1;
            return true;
        }
        return false;
    }

    fn value(p: *Parser, comptime T: type) Error!T {
        p.blanks();
        switch (@typeInfo(T)) {
            .int => return p.int(T),
            .void => {
                try p.take('{');
                try p.take('}');
            },
            .@"enum" => {
                const name = try p.string();
                return std.meta.stringToEnum(T, name) orelse error.Invalid;
            },
            .pointer => |ptr| {
                if (ptr.child == u8) return p.string();
                if (ptr.child == []const u8) return p.strings();
                @compileError("no JSON form for " ++ @typeName(T));
            },
            .@"struct" => return p.object(T),
            .@"union" => return p.tagged(T),
            else => @compileError("no JSON form for " ++ @typeName(T)),
        }
    }

    fn int(p: *Parser, comptime T: type) Error!T {
        const start = p.i;
        while (p.i < p.in.len and p.in[p.i] >= '0' and p.in[p.i] <= '9') p.i += 1;
        const digits = p.in[start..p.i];
        if (digits.len == 0) return error.Invalid;
        if (digits.len > 1 and digits[0] == '0') return error.Invalid;
        // A fraction or an exponent makes it no integer.
        if (p.i < p.in.len and (p.in[p.i] == '.' or p.in[p.i] == 'e' or p.in[p.i] == 'E')) return error.Invalid;
        var v: T = 0;
        for (digits) |d| {
            v = std.math.mul(T, v, 10) catch return error.Invalid;
            v = std.math.add(T, v, d - '0') catch return error.Invalid;
        }
        return v;
    }

    fn put(p: *Parser, b: u8) Error!void {
        if (p.low >= p.high) return error.Invalid;
        p.scratch[p.low] = b;
        p.low += 1;
    }

    fn hex4(p: *Parser) Error!u16 {
        if (p.in.len - p.i < 4) return error.Invalid;
        var v: u16 = 0;
        // Part of a secret's character while it is read: wiped on every way out.
        defer std.crypto.secureZero(u8, std.mem.asBytes(&v));
        for (p.in[p.i..][0..4]) |h| {
            const d: u16 = switch (h) {
                '0'...'9' => h - '0',
                'a'...'f' => h - 'a' + 10,
                'A'...'F' => h - 'A' + 10,
                else => return error.Invalid,
            };
            v = v * 16 + d;
        }
        p.i += 4;
        const out = v;
        return out;
    }

    /// A JSON string, decoded into the scratch: its bytes, there.
    fn string(p: *Parser) Error![]const u8 {
        try p.take('"');
        const start = p.low;
        while (true) {
            if (p.i >= p.in.len) return error.Invalid;
            const b = p.in[p.i];
            p.i += 1;
            switch (b) {
                '"' => break,
                '\\' => try p.escape(),
                0...0x1f => return error.Invalid,
                else => try p.put(b),
            }
        }
        const s = p.scratch[start..p.low];
        if (!std.unicode.utf8ValidateSlice(s)) return error.Invalid;
        return s;
    }

    fn escape(p: *Parser) Error!void {
        if (p.i >= p.in.len) return error.Invalid;
        const e = p.in[p.i];
        p.i += 1;
        switch (e) {
            '"', '\\', '/' => try p.put(e),
            'b' => try p.put(0x08),
            'f' => try p.put(0x0c),
            'n' => try p.put('\n'),
            'r' => try p.put('\r'),
            't' => try p.put('\t'),
            'u' => {
                var cp: u21 = try p.hex4();
                // The code point is a secret's while it is decoded: wiped once written.
                defer std.crypto.secureZero(u21, (&cp)[0..1]);
                if (cp >= 0xdc00 and cp <= 0xdfff) return error.Invalid;
                if (cp >= 0xd800 and cp <= 0xdbff) {
                    if (p.in.len - p.i < 2 or p.in[p.i] != '\\' or p.in[p.i + 1] != 'u') return error.Invalid;
                    p.i += 2;
                    var lo: u21 = try p.hex4();
                    defer std.crypto.secureZero(u21, (&lo)[0..1]);
                    if (lo < 0xdc00 or lo > 0xdfff) return error.Invalid;
                    cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                }
                try p.utf8(cp);
            },
            else => return error.Invalid,
        }
    }

    /// Writes `cp` as UTF-8 straight into the scratch.
    fn utf8(p: *Parser, cp: u21) Error!void {
        if (cp < 0x80) {
            try p.put(@intCast(cp));
        } else if (cp < 0x800) {
            try p.put(@intCast(0xc0 | (cp >> 6)));
            try p.put(@intCast(0x80 | (cp & 0x3f)));
        } else if (cp < 0x10000) {
            try p.put(@intCast(0xe0 | (cp >> 12)));
            try p.put(@intCast(0x80 | ((cp >> 6) & 0x3f)));
            try p.put(@intCast(0x80 | (cp & 0x3f)));
        } else {
            try p.put(@intCast(0xf0 | (cp >> 18)));
            try p.put(@intCast(0x80 | ((cp >> 12) & 0x3f)));
            try p.put(@intCast(0x80 | ((cp >> 6) & 0x3f)));
            try p.put(@intCast(0x80 | (cp & 0x3f)));
        }
    }

    /// An array of strings. Its slices are kept from the end of the scratch down, one below the
    /// other, and put back in order once the array ends.
    fn strings(p: *Parser) Error![]const []const u8 {
        try p.take('[');
        const S = []const u8;
        const top = p.high;
        var n: usize = 0;
        if (!p.takeIf(']')) {
            while (true) {
                const s = try p.string();
                if (p.high - p.low < @sizeOf(S)) return error.Invalid;
                p.high -= @sizeOf(S);
                const slot: *S = @ptrCast(@alignCast(&p.scratch[p.high]));
                slot.* = s;
                n += 1;
                if (p.takeIf(']')) break;
                try p.take(',');
            }
        }
        const base: [*]S = @ptrCast(@alignCast(p.scratch[p.high..top].ptr));
        const list = base[0..n];
        std.mem.reverse(S, list);
        return list;
    }

    /// The longest key a frame's shapes name.
    const key_max = 32;

    /// A key, copied out of the scratch into `buf`: the value read next is decoded where the
    /// key was, and must never change the key it is compared with. A key is a name, never a
    /// secret; one longer than any name is refused.
    fn key(p: *Parser, buf: *[key_max]u8) Error![]const u8 {
        p.blanks();
        const mark = p.low;
        const k = try p.string();
        if (k.len > key_max) return error.Invalid;
        @memcpy(buf[0..k.len], k);
        p.low = mark;
        try p.take(':');
        return buf[0..k.len];
    }

    fn object(p: *Parser, comptime T: type) Error!T {
        const info = @typeInfo(T).@"struct";
        const names = info.field_names;
        var seen: [names.len]bool = @splat(false);
        var r: T = undefined;
        try p.take('{');
        if (!p.takeIf('}')) {
            while (true) {
                var kb: [key_max]u8 = undefined;
                defer std.crypto.secureZero(u8, &kb);
                const k = try p.key(&kb);
                var known = false;
                inline for (names, info.field_types, 0..) |name, FT, idx| {
                    if (std.mem.eql(u8, k, name)) {
                        if (seen[idx]) return error.Invalid;
                        seen[idx] = true;
                        known = true;
                        @field(r, name) = try p.value(FT);
                    }
                }
                if (!known) return error.Invalid;
                if (p.takeIf('}')) break;
                try p.take(',');
            }
        }
        inline for (names, info.field_types, info.field_attrs, 0..) |name, FT, attrs, idx| {
            if (!seen[idx]) {
                @field(r, name) = attrs.defaultValue(FT) orelse return error.Invalid;
            }
        }
        return r;
    }

    fn tagged(p: *Parser, comptime T: type) Error!T {
        const info = @typeInfo(T).@"union";
        try p.take('{');
        var kb: [key_max]u8 = undefined;
        defer std.crypto.secureZero(u8, &kb);
        const k = try p.key(&kb);
        var r: ?T = null;
        inline for (info.field_names, info.field_types) |name, FT| {
            if (std.mem.eql(u8, k, name)) r = @unionInit(T, name, try p.value(FT));
        }
        try p.take('}');
        return r orelse error.Invalid;
    }
};

pub const WriteError = error{ TooLong, BadText };

/// Writes `v` as one JSON line into `out`: the line, there.
pub fn writeLine(out: []u8, v: anytype) WriteError![]const u8 {
    var w: Writer = .{ .out = out };
    try w.value(@TypeOf(v), v);
    try w.byte('\n');
    return out[0..w.len];
}

const Writer = struct {
    out: []u8,
    len: usize = 0,

    fn byte(w: *Writer, b: u8) WriteError!void {
        if (w.len >= w.out.len) return error.TooLong;
        w.out[w.len] = b;
        w.len += 1;
    }

    fn raw(w: *Writer, s: []const u8) WriteError!void {
        for (s) |b| try w.byte(b);
    }

    fn value(w: *Writer, comptime T: type, v: T) WriteError!void {
        switch (@typeInfo(T)) {
            .int => try w.int(v),
            .void => try w.raw("{}"),
            .@"enum" => try w.string(@tagName(v)),
            .pointer => |ptr| {
                if (ptr.child == u8) return w.string(v);
                if (ptr.child == []const u8) {
                    try w.byte('[');
                    for (v, 0..) |s, i| {
                        if (i > 0) try w.byte(',');
                        try w.string(s);
                    }
                    return w.byte(']');
                }
                @compileError("no JSON form for " ++ @typeName(T));
            },
            .@"struct" => |info| {
                try w.byte('{');
                var first = true;
                inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attrs| {
                    // A field that holds its default is left out, so a frame that uses none of
                    // the optional fields is the one an older reader takes.
                    if (!isDefault(FT, @field(v, name), attrs.defaultValue(FT))) {
                        if (!first) try w.byte(',');
                        first = false;
                        try w.string(name);
                        try w.byte(':');
                        try w.value(FT, @field(v, name));
                    }
                }
                try w.byte('}');
            },
            .@"union" => |info| {
                const Tag = info.tag_type orelse @compileError("no JSON form for an untagged union");
                try w.byte('{');
                inline for (info.field_names, info.field_types) |name, FT| {
                    if (v == @field(Tag, name)) {
                        try w.string(name);
                        try w.byte(':');
                        try w.value(FT, @field(v, name));
                    }
                }
                try w.byte('}');
            },
            else => @compileError("no JSON form for " ++ @typeName(T)),
        }
    }

    /// Whether `v` is the field's default: an integer equal to it, or a text or list that is
    /// empty as it is.
    fn isDefault(comptime FT: type, v: FT, default: ?FT) bool {
        const d = default orelse return false;
        return switch (@typeInfo(FT)) {
            .int => v == d,
            .pointer => |ptr| if (ptr.child == u8) std.mem.eql(u8, v, d) else v.len == 0 and d.len == 0,
            else => false,
        };
    }

    fn int(w: *Writer, v: anytype) WriteError!void {
        var digits: [20]u8 = undefined;
        var n: usize = 0;
        var rest: u64 = v;
        while (true) {
            digits[n] = '0' + @as(u8, @intCast(rest % 10));
            n += 1;
            rest /= 10;
            if (rest == 0) break;
        }
        while (n > 0) {
            n -= 1;
            try w.byte(digits[n]);
        }
    }

    /// A string, each byte written straight to `out`: escaped when JSON needs it. Text that is
    /// not UTF-8 has no JSON form.
    fn string(w: *Writer, s: []const u8) WriteError!void {
        if (!std.unicode.utf8ValidateSlice(s)) return error.BadText;
        try w.byte('"');
        for (s) |b| switch (b) {
            '"' => try w.raw("\\\""),
            '\\' => try w.raw("\\\\"),
            '\n' => try w.raw("\\n"),
            '\r' => try w.raw("\\r"),
            '\t' => try w.raw("\\t"),
            0...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                try w.raw("\\u00");
                try w.byte("0123456789abcdef"[b >> 4]);
                try w.byte("0123456789abcdef"[b & 0xf]);
            },
            else => try w.byte(b),
        };
        try w.byte('"');
    }
};

const testing = std.testing;

const Shape = union(enum) {
    a: struct { n: u16, s: []const u8, l: []const []const u8 = &.{} },
    b: void,
    e: struct { m: enum { x, y } },
};

test "every shape is written and read back the same" {
    var out: [512]u8 = undefined;
    var scratch: [512]u8 align(scratch_align) = undefined;
    const l = [_][]const u8{ "one", "t\"w\\o", "" };
    const v: Shape = .{ .a = .{ .n = 65535, .s = "q\x01\n\xc3\xa9", .l = &l } };
    const line = try writeLine(&out, v);
    try testing.expectEqualStrings("{\"a\":{\"n\":65535,\"s\":\"q\\u0001\\n\xc3\xa9\",\"l\":[\"one\",\"t\\\"w\\\\o\",\"\"]}}\n", line);
    const r = try parse(Shape, line[0 .. line.len - 1], &scratch);
    try testing.expectEqual(@as(u16, 65535), r.a.n);
    try testing.expectEqualStrings("q\x01\n\xc3\xa9", r.a.s);
    try testing.expectEqual(@as(usize, 3), r.a.l.len);
    for (l, r.a.l) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(Shape.b, try parse(Shape, " { \"b\" : { } } ", &scratch));
    try testing.expectEqual(@as(@TypeOf(r.a.n), 7), (try parse(Shape, "{\"a\":{\"s\":\"\",\"n\":7}}", &scratch)).a.n);
    try testing.expectEqualStrings("{\"e\":{\"m\":\"y\"}}\n", try writeLine(&out, Shape{ .e = .{ .m = .y } }));
    try testing.expectError(error.BadText, writeLine(&out, Shape{ .a = .{ .n = 1, .s = "\xff" } }));
}

test "what is not exactly a shape is refused" {
    var scratch: [64]u8 align(scratch_align) = undefined;
    const bad = [_][]const u8{
        "",                                            "{}",                                   "{\"b\":{}",                            "{\"b\":{}}x",
        "{\"b\":{},\"b\":{}}",                         "{\"c\":{}}",                           "{\"b\":null}",                         "{\"a\":{\"n\":\"1\",\"s\":\"\"}}",
        "{\"a\":{\"n\":1,\"s\":[1]}}",                 "{\"a\":{\"n\":1}}",                    "{\"a\":{\"n\":1,\"n\":1,\"s\":\"\"}}", "{\"a\":{\"n\":65536,\"s\":\"\"}}",
        "{\"a\":{\"n\":-1,\"s\":\"\"}}",               "{\"a\":{\"n\":1e2,\"s\":\"\"}}",       "{\"a\":{\"n\":00,\"s\":\"\"}}",        "{\"a\":{\"n\":1,\"s\":\"\\x\"}}",
        "{\"a\":{\"n\":1,\"s\":\"\\udc00\"}}",         "{\"a\":{\"n\":1,\"s\":\"\\ud800x\"}}", "{\"e\":{\"m\":\"z\"}}",                "{\"e\":{\"m\":0}}",
        "{\"a\":{\"n\":1,\"s\":\"\",\"l\":[\"a\",]}}",
    };
    for (bad) |b| {
        _ = parse(Shape, b, &scratch) catch continue;
        std.debug.print("taken: {s}\n", .{b});
        return error.TestUnexpectedResult;
    }
    // A scratch too small for the strings refuses rather than cuts.
    var tiny: [8]u8 align(scratch_align) = undefined;
    try testing.expectError(error.Invalid, parse(Shape, "{\"a\":{\"n\":1,\"s\":\"123456789\"}}", &tiny));
}

test "a value that spells another field's or tag's name is that value, nothing else" {
    var scratch: [256]u8 align(scratch_align) = undefined;
    const Two = union(enum) {
        a: struct { s: []const u8, t: []const u8 = "" },
        b: void,
    };
    // The field `s` holds "t", the name of the field after it.
    const r = try parse(Two, "{\"a\":{\"s\":\"t\",\"t\":\"x\"}}", &scratch);
    try testing.expectEqualStrings("t", r.a.s);
    try testing.expectEqualStrings("x", r.a.t);
    // A payload whose first string spells the next tag.
    try testing.expectEqualStrings("b", (try parse(Two, "{\"a\":{\"s\":\"b\"}}", &scratch)).a.s);
}

test "a field with a default is written whole and read back, and may be left out" {
    const Attach = union(enum) {
        attach: struct { id: u64, value: []const u8, epoch: u64 = 0, name: []const u8 = "", placeholder: []const u8 = "" },
        detach: struct { id: u64, epoch: u64 = 0 },
    };
    var scratch: [128]u8 align(scratch_align) = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    var out: [192]u8 = undefined;
    defer std.crypto.secureZero(u8, &out);
    const v: Attach = .{ .attach = .{ .id = 3, .value = "s\"k", .epoch = std.math.maxInt(u64), .name = "N\n", .placeholder = "\xc3\xa9" } };
    const line = try writeLine(&out, v);
    try testing.expectEqualStrings("{\"attach\":{\"id\":3,\"value\":\"s\\\"k\",\"epoch\":18446744073709551615,\"name\":\"N\\n\",\"placeholder\":\"\xc3\xa9\"}}\n", line);
    const r = try parse(Attach, line[0 .. line.len - 1], &scratch);
    try testing.expectEqual(std.math.maxInt(u64), r.attach.epoch);
    try testing.expectEqualStrings("N\n", r.attach.name);
    try testing.expectEqualStrings("\xc3\xa9", r.attach.placeholder);
    // Fields at their defaults are not written: a frame without optional fields is the old shape.
    try testing.expectEqualStrings("{\"attach\":{\"id\":3,\"value\":\"v\"}}\n", try writeLine(&out, Attach{ .attach = .{ .id = 3, .value = "v" } }));
    try testing.expectEqualStrings("{\"attach\":{\"id\":3,\"value\":\"v\",\"name\":\"n\"}}\n", try writeLine(&out, Attach{ .attach = .{ .id = 3, .value = "v", .name = "n" } }));
    try testing.expectEqualStrings("{\"attach\":{\"id\":3,\"value\":\"v\",\"epoch\":1,\"placeholder\":\"p\"}}\n", try writeLine(&out, Attach{ .attach = .{ .id = 3, .value = "v", .epoch = 1, .placeholder = "p" } }));
    try testing.expectEqualStrings("{\"detach\":{\"id\":3}}\n", try writeLine(&out, Attach{ .detach = .{ .id = 3 } }));
    try testing.expectEqualStrings("{\"detach\":{\"id\":3,\"epoch\":5}}\n", try writeLine(&out, Attach{ .detach = .{ .id = 3, .epoch = 5 } }));
    // Each of them reads back as it was written.
    for ([_]Attach{
        .{ .attach = .{ .id = 3, .value = "v" } },
        .{ .attach = .{ .id = 3, .value = "v", .name = "n" } },
        .{ .attach = .{ .id = 3, .value = "v", .epoch = 1, .placeholder = "p" } },
        .{ .detach = .{ .id = 3, .epoch = 5 } },
        .{ .detach = .{ .id = 3 } },
    }) |want| {
        const l = try writeLine(&out, want);
        const got = try parse(Attach, l[0 .. l.len - 1], &scratch);
        try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .attach => |a| {
                try testing.expectEqual(a.epoch, got.attach.epoch);
                try testing.expectEqualStrings(a.name, got.attach.name);
                try testing.expectEqualStrings(a.placeholder, got.attach.placeholder);
                try testing.expectEqualStrings(a.value, got.attach.value);
            },
            .detach => |d| try testing.expectEqual(d.epoch, got.detach.epoch),
        }
    }
    const old = try parse(Attach, "{\"attach\":{\"id\":3,\"value\":\"v\"}}", &scratch);
    try testing.expectEqual(@as(u64, 0), old.attach.epoch);
    try testing.expectEqualStrings("", old.attach.name);
    try testing.expectEqualStrings("", old.attach.placeholder);
    try testing.expectEqual(@as(u64, 0), (try parse(Attach, "{\"detach\":{\"id\":3}}", &scratch)).detach.epoch);
    try testing.expectEqual(@as(u64, 8), (try parse(Attach, "{\"detach\":{\"epoch\":8,\"id\":3}}", &scratch)).detach.epoch);
    // A default does not excuse a field that is wrong, or twice, or too big.
    const bad = [_][]const u8{
        "{\"detach\":{\"id\":3,\"epoch\":\"8\"}}",
        "{\"detach\":{\"id\":3,\"epoch\":1,\"epoch\":2}}",
        "{\"detach\":{\"id\":3,\"epoch\":18446744073709551616}}",
        "{\"attach\":{\"id\":3,\"value\":\"v\",\"name\":7}}",
        "{\"attach\":{\"id\":3,\"value\":\"v\",\"placeholder\":\"\\ud800\"}}",
        "{\"attach\":{\"id\":3,\"epoch\":1}}",
    };
    for (bad) |b| try testing.expectError(error.Invalid, parse(Attach, b, &scratch));
    try testing.expect(std.mem.indexOf(u8, &scratch, "\xff") == null);
}
