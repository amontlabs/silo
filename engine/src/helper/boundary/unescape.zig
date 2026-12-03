//! A reader's view of text: each escape replaced by the byte it stands for (`escaped.zig` says
//! which escapes, and why the boundary searches this view).

const std = @import("std");

pub const Options = struct {
    /// Whether line breaks, and the `data:` of an event stream's next line, are dropped. Not for
    /// a head, whose lines are its framing.
    lines: bool = true,
    /// Whether an escape whose byte starts another escape is read again with what follows it
    /// (`Unescaper.escapeAt`): the view of a second reader, searched besides the first's.
    nest: bool = false,
    /// The view of a reader of hex: each run of hex digits, in either case, read two digits to a
    /// byte from its first digit, and nothing else decoded (`secret-values-v2`: a value echoed
    /// in hex, whatever the case of its digits). A digit left alone before a byte that is no
    /// digit is a byte of the view as it is.
    hex: bool = false,
    /// With `hex`: each run read from its second digit, its first a byte as it is, so a value
    /// whose hex starts an odd number of digits into the run is read too.
    hex_odd: bool = false,
};

/// Turns text into its view as it arrives. `out.view(byte, from, to, escaped)` gets each byte of
/// the view, with the text's bytes `[from, to)` it came from.
pub const Unescaper = struct {
    opts: Options,
    buf: [buf_len]u8 = undefined,
    len: u8 = 0,
    /// Where `buf[0]` is in the text.
    start: u64 = 0,
    /// A line break was dropped since the last byte of the view.
    dropped: bool = false,
    /// What is pending starts a line: an event stream's `data:` may be dropped.
    line_start: bool = false,
    /// Bytes dropped since the last byte of the view. Past `dropped_max` a line break is a byte
    /// of the view again: what a match may span, and so what is held for it, stays bounded.
    dropped_run: u32 = 0,
    /// The text ended: no byte comes after `buf`.
    final: bool = false,
    /// The view of hex is inside a run of hex digits.
    in_run: bool = false,

    pub const dropped_max = 16;
    /// The most bytes of text one byte of the view is read from: an escape read again inside the
    /// view of another (a URL in JSON, JSON in JSON), or a numeric reference written with zeros
    /// before its digits, is read from at most this many.
    pub const buf_len = 48;
    /// The most bytes of text one byte of the view stands for, with what was dropped before it.
    pub const text_per_byte = buf_len + dropped_max;

    pub fn feed(u: *Unescaper, bytes: []const u8, out: anytype) void {
        if (u.opts.hex) return u.feedHex(bytes, out);
        var i: usize = 0;
        while (i < bytes.len) {
            if (u.len == 0 and !u.line_start) {
                // Bytes that start no escape and are no line break are the view as they are:
                // handed on in one run, which is most of any text.
                const n = plainRun(bytes[i..], u.opts.lines);
                if (n > 0) {
                    u.emitRun(bytes[i..][0..n], out);
                    i += n;
                    continue;
                }
            }
            u.buf[u.len] = bytes[i];
            u.len += 1;
            i += 1;
            u.resolve(out, false);
        }
    }

    /// How many bytes at the start of `b` start no escape and are no dropped byte.
    fn plainRun(b: []const u8, lines: bool) usize {
        const V = @Vector(16, u8);
        var i: usize = 0;
        while (i + 16 <= b.len) : (i += 16) {
            const v: V = b[i..][0..16].*;
            var hit = @intFromBool(v == @as(V, @splat('%'))) | @intFromBool(v == @as(V, @splat('\\'))) |
                @intFromBool(v == @as(V, @splat('&'))) | @intFromBool(v == @as(V, @splat(0)));
            if (lines) hit |= @intFromBool(v == @as(V, @splat('\r'))) | @intFromBool(v == @as(V, @splat('\n')));
            if (@reduce(.Or, hit) != 0) break;
        }
        while (i < b.len) : (i += 1) {
            switch (b[i]) {
                '%', '\\', '&', 0 => break,
                '\r', '\n' => if (lines) break,
                else => {},
            }
        }
        return i;
    }

    /// Hands `run` on as bytes of the view that came from no escape: in one call when the sink
    /// takes runs (`viewRun(bytes, from, dropped_before)`), else byte by byte.
    fn emitRun(u: *Unescaper, run: []const u8, out: anytype) void {
        if (@hasDecl(std.meta.Child(@TypeOf(out)), "viewRun")) {
            out.viewRun(run, u.start, u.dropped);
        } else {
            for (run, 0..) |b, k| out.view(b, u.start + k, u.start + k + 1, k == 0 and u.dropped);
        }
        u.dropped = false;
        u.dropped_run = 0;
        u.start += run.len;
    }

    /// The text ended: what is pending is what it is.
    pub fn finish(u: *Unescaper, out: anytype) void {
        if (u.opts.hex) {
            if (u.len > 0) u.emitRaw(out);
            return;
        }
        u.resolve(out, true);
    }

    /// `feed` for the view of hex. `buf[0]` holds a digit waiting for the one after it.
    fn feedHex(u: *Unescaper, bytes: []const u8, out: anytype) void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (u.len == 0) {
                var n: usize = 0;
                while (i + n < bytes.len and !std.ascii.isHex(bytes[i + n])) n += 1;
                if (n > 0) {
                    u.emitRun(bytes[i..][0..n], out);
                    u.in_run = false;
                    i += n;
                    continue;
                }
                if (u.opts.hex_odd and !u.in_run) {
                    // The run's first digit, as it is: the pairs start after it.
                    u.in_run = true;
                    out.view(bytes[i], u.start, u.start + 1, false);
                    u.start += 1;
                    i += 1;
                    continue;
                }
                u.in_run = true;
                u.buf[0] = bytes[i];
                u.len = 1;
                i += 1;
                continue;
            }
            if (hexByte(u.buf[0], bytes[i])) |v| {
                out.view(v, u.start, u.start + 2, true);
                u.len = 0;
                u.start += 2;
                i += 1;
            } else u.emitRaw(out);
        }
    }

    pub fn pending(u: *const Unescaper) bool {
        return u.len > 0;
    }

    const Step = union(enum) {
        more,
        raw,
        drop: struct { n: u8, newline: bool },
        decoded: struct { bytes: [4]u8, n_bytes: u8, used: u8 },
    };

    fn resolve(u: *Unescaper, out: anytype, final: bool) void {
        u.final = final;
        while (u.len > 0) {
            const step = u.classify();
            switch (step) {
                .more => {
                    if (!final) return;
                    if (u.line_start) {
                        u.line_start = false;
                        continue;
                    }
                    u.emitRaw(out);
                },
                .raw => u.emitRaw(out),
                .drop => |d| {
                    if (u.dropped_run + d.n > dropped_max) {
                        // Too many in a row: this one is a line break in the view.
                        out.view('\n', u.start, u.start + d.n, false);
                        u.dropped = false;
                        u.dropped_run = 0;
                    } else {
                        u.dropped = true;
                        u.dropped_run += d.n;
                    }
                    u.shift(d.n);
                    u.line_start = d.newline;
                },
                .decoded => |d| {
                    for (d.bytes[0..d.n_bytes]) |b| out.view(b, u.start, u.start + d.used, true);
                    u.dropped = false;
                    u.dropped_run = 0;
                    u.shift(d.used);
                },
            }
        }
    }

    fn emitRaw(u: *Unescaper, out: anytype) void {
        out.view(u.buf[0], u.start, u.start + 1, u.dropped);
        u.dropped = false;
        u.dropped_run = 0;
        u.shift(1);
    }

    fn shift(u: *Unescaper, n: u8) void {
        std.mem.copyForwards(u8, u.buf[0 .. u.len - n], u.buf[n..u.len]);
        u.len -= n;
        u.start += n;
    }

    fn classify(u: *Unescaper) Step {
        const b = u.buf[0..u.len];
        if (u.line_start) {
            const word = "data:";
            const n = @min(b.len, word.len);
            if (std.mem.eql(u8, b[0..n], word[0..n])) {
                if (b.len < word.len + 1) return .more;
                return .{ .drop = .{ .n = if (b[word.len] == ' ') word.len + 1 else word.len, .newline = false } };
            }
            u.line_start = false;
        }
        return escapeAt(b, u.opts.lines, u.final, u.opts.nest);
    }

    /// The escape at the start of `b`. `final`: no byte comes after `b`. With
    /// `nest`, an escape whose byte starts another escape (`%`, `\`, `&`: a URL inside JSON, JSON
    /// inside JSON or a URL, a reference inside either) is read once more with the bytes of the
    /// view after it, as the program's second reader reads them. Never a third time.
    fn escapeAt(b: []const u8, lines: bool, final: bool, nest: bool) Step {
        const first = escape1(b, lines, final);
        if (!nest) return first;
        const d = switch (first) {
            .decoded => |d| d,
            else => return first,
        };
        if (d.n_bytes != 1 or !(d.bytes[0] == '%' or d.bytes[0] == '\\' or d.bytes[0] == '&')) return first;
        // The view after the escape, byte by byte, with where each byte ends in `b`.
        var tmp: [buf_len]u8 = undefined;
        var ends: [buf_len]u8 = undefined;
        tmp[0] = d.bytes[0];
        ends[0] = d.used;
        var n: usize = 1;
        var pos: usize = d.used;
        var short = false;
        fill: while (n < tmp.len) {
            if (pos == b.len) {
                short = !final;
                break;
            }
            switch (escape1(b[pos..], false, final)) {
                .more => {
                    short = true;
                    break;
                },
                .raw => {
                    tmp[n] = b[pos];
                    pos += 1;
                    ends[n] = @intCast(pos);
                    n += 1;
                },
                .decoded => |e| {
                    if (n + e.n_bytes > tmp.len) break :fill;
                    pos += e.used;
                    for (e.bytes[0..e.n_bytes]) |x| {
                        tmp[n] = x;
                        ends[n] = @intCast(pos);
                        n += 1;
                    }
                },
                // A line break ends what a second reader takes as one escape.
                .drop => break,
            }
            // Enough is gathered once the second escape no longer waits for more.
            switch (escape1(tmp[0..n], false, false)) {
                .more => {},
                else => break,
            }
        }
        const inner = escape1(tmp[0..n], false, !short);
        switch (inner) {
            .decoded => |e| {
                if (e.used < 2) return first;
                // The second escape must end where a byte of the first view ends.
                if (e.used < n and ends[e.used] == ends[e.used - 1]) return first;
                return .{ .decoded = .{ .bytes = e.bytes, .n_bytes = e.n_bytes, .used = ends[e.used - 1] } };
            },
            // More text may finish it, and `b` has room for it.
            .more => return if (short and b.len < buf_len) .more else first,
            else => return first,
        }
    }

    /// One escape at the start of `b`, as a single reader reads it.
    fn escape1(b: []const u8, lines: bool, final: bool) Step {
        switch (b[0]) {
            // Text in UTF-16 or UTF-32 holds ASCII as its byte and zeros: dropped, the view reads
            // it as a reader told its charset does. No text a person writes holds a zero byte.
            0 => return .{ .drop = .{ .n = 1, .newline = false } },
            '\r', '\n' => if (lines) return .{ .drop = .{ .n = 1, .newline = b[0] == '\n' } },
            '%' => {
                if (b.len < 3) return .more;
                const v = hexByte(b[1], b[2]) orelse return .raw;
                if (v == 0x25) {
                    if (b.len < 5) return .more;
                    if (hexByte(b[3], b[4])) |w| return decoded1(w, 5);
                }
                return decoded1(v, 3);
            },
            '\\' => {
                if (b.len < 2) return .more;
                switch (b[1]) {
                    '/', '\\', '"', '\'' => return decoded1(b[1], 2),
                    'b' => return decoded1(0x08, 2),
                    'f' => return decoded1(0x0c, 2),
                    't' => return decoded1('\t', 2),
                    'n', 'r' => {
                        if (lines) return .{ .drop = .{ .n = 2, .newline = b[1] == 'n' } };
                        return decoded1(if (b[1] == 'n') '\n' else '\r', 2);
                    },
                    'x' => {
                        if (b.len < 4) return .more;
                        return decoded1(hexByte(b[2], b[3]) orelse return .raw, 4);
                    },
                    'u' => {
                        // JavaScript's `\u{1F600}`: one to six digits between braces.
                        if (b.len < 3) return .more;
                        if (b[2] == '{') {
                            // Any number of zeros before the digits, as JavaScript reads it, as
                            // far as one escape is held (`buf_len`); then at most six digits.
                            var cp: u32 = 0;
                            var digits: usize = 0;
                            var k: usize = 3;
                            while (k < b.len) : (k += 1) {
                                if (b[k] == '}') {
                                    if (k == 3 or cp > 0x10FFFF) return .raw;
                                    const point: u21 = @intCast(cp);
                                    const used: u8 = @intCast(k + 1);
                                    if ((point == '\n' or point == '\r') and lines) return .{ .drop = .{ .n = used, .newline = point == '\n' } };
                                    return utf8(point, used) orelse .raw;
                                }
                                const d = std.fmt.charToDigit(b[k], 16) catch return .raw;
                                if (digits > 0 or d != 0) digits += 1;
                                if (digits > 6) return .raw;
                                cp = cp * 16 + d;
                            }
                            return if (k + 1 > buf_len) .raw else .more;
                        }
                        if (b.len < 6) return .more;
                        const hi = hexByte(b[2], b[3]) orelse return .raw;
                        const lo = hexByte(b[4], b[5]) orelse return .raw;
                        const cp: u21 = (@as(u21, hi) << 8) | lo;
                        if ((cp == '\n' or cp == '\r') and lines) return .{ .drop = .{ .n = 6, .newline = cp == '\n' } };
                        return utf8(cp, 6) orelse .raw;
                    },
                    else => return .raw,
                }
            },
            '&' => return reference(b, final),
            else => {},
        }
        return .raw;
    }

    /// The HTML standard's names (13.5) for ASCII punctuation, and the five XML ones.
    const named = [_]struct { []const u8, u8 }{
        .{ "amp", '&' },      .{ "quot", '"' },   .{ "apos", '\'' },  .{ "lt", '<' },     .{ "gt", '>' },
        .{ "AMP", '&' },      .{ "QUOT", '"' },   .{ "LT", '<' },     .{ "GT", '>' },     .{ "sol", '/' },
        .{ "plus", '+' },     .{ "equals", '=' }, .{ "num", '#' },    .{ "percnt", '%' }, .{ "bsol", '\\' },
        .{ "lowbar", '_' },   .{ "period", '.' }, .{ "colon", ':' },  .{ "comma", ',' },  .{ "excl", '!' },
        .{ "quest", '?' },    .{ "commat", '@' }, .{ "dollar", '$' }, .{ "ast", '*' },    .{ "midast", '*' },
        .{ "lpar", '(' },     .{ "rpar", ')' },   .{ "lsqb", '[' },   .{ "lbrack", '[' }, .{ "rsqb", ']' },
        .{ "rbrack", ']' },   .{ "lcub", '{' },   .{ "lbrace", '{' }, .{ "rcub", '}' },   .{ "rbrace", '}' },
        .{ "verbar", '|' },   .{ "vert", '|' },   .{ "Hat", '^' },    .{ "grave", '`' },  .{ "semi", ';' },
        .{ "UnderBar", '_' }, .{ "Tab", '\t' },
    };

    /// A character reference, as the HTML standard's tokenizer reads one in text: a numeric one
    /// has any number of digits, zeros first included, and its `;` may be left out; a named one
    /// ends with its `;`.
    fn reference(b: []const u8, final: bool) Step {
        if (b.len < 2) return if (final) .raw else .more;
        if (b[1] == '#') {
            if (b.len < 3) return if (final) .raw else .more;
            const is_hex = b[2] == 'x' or b[2] == 'X';
            const base: u32 = if (is_hex) 16 else 10;
            const first: usize = if (is_hex) 3 else 2;
            var j = first;
            var cp: u32 = 0;
            while (j < b.len) : (j += 1) {
                const d = std.fmt.charToDigit(b[j], @intCast(base)) catch break;
                cp = @min(cp * base + d, 0x110000);
            }
            // The digits may go on in bytes not here yet; a reference longer than the view reads
            // is taken as it is.
            if (j == b.len and !final) return if (b.len < buf_len) .more else .raw;
            if (j == first) return .raw;
            var used = j;
            if (used < b.len and b[used] == ';') used += 1;
            const c: u21 = if (cp == 0 or cp > 0x10FFFF) 0xFFFD else @intCast(cp);
            return utf8(c, @intCast(used)) orelse .raw;
        }
        // A name is letters and digits, at most 8 of them, then `;`. Letters that start no name
        // of the table are no reference: known at once, so text with `&` in it is not held.
        var j: usize = 1;
        while (j < b.len and j < 10 and std.ascii.isAlphanumeric(b[j])) j += 1;
        if (!startsName(b[1..j])) return .raw;
        if (j == b.len) return if (!final and b.len < 10) .more else .raw;
        if (b[j] != ';' or j == 1) return .raw;
        const name = b[1..j];
        for (named) |e| {
            if (std.mem.eql(u8, name, e[0])) return decoded1(e[1], @intCast(j + 1));
        }
        return .raw;
    }

    fn startsName(letters: []const u8) bool {
        for (named) |e| {
            if (std.mem.startsWith(u8, e[0], letters)) return true;
        }
        return false;
    }

    fn decoded1(byte: u8, used: u8) Step {
        return .{ .decoded = .{ .bytes = .{ byte, 0, 0, 0 }, .n_bytes = 1, .used = used } };
    }

    fn utf8(cp: u21, used: u8) ?Step {
        if (cp >= 0xD800 and cp <= 0xDFFF) return null;
        var bytes: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &bytes) catch return null;
        return .{ .decoded = .{ .bytes = bytes, .n_bytes = @intCast(n), .used = used } };
    }

    fn hexByte(a: u8, b: u8) ?u8 {
        const hi = std.fmt.charToDigit(a, 16) catch return null;
        const lo = std.fmt.charToDigit(b, 16) catch return null;
        return hi * 16 + lo;
    }
};

const testing = std.testing;

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    spans: std.ArrayList([2]u64) = .empty,
    failed: bool = false,
    pub fn view(c: *Collect, b: u8, from: u64, to: u64, _: bool) void {
        c.out.append(testing.allocator, b) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
        c.spans.append(testing.allocator, .{ from, to }) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
    fn deinit(c: *Collect) void {
        c.out.deinit(testing.allocator);
        c.spans.deinit(testing.allocator);
    }
};

fn viewOf(text: []const u8, piece: usize, c: *Collect) void {
    var u: Unescaper = .{ .opts = .{ .nest = true } };
    var at: usize = 0;
    while (at < text.len) : (at += piece) u.feed(text[at..@min(text.len, at + piece)], c);
    u.finish(c);
}

test "an escape inside the view of another is read again, once, in pieces of any size" {
    const cases = [_]struct { []const u8, []const u8 }{
        // JSON in a URL, a URL in JSON, JSON in JSON, a URL three times, a reference in a URL.
        .{ "a%5C%2Fb %5Cu002Bc", "a/b +c" },
        .{ "a\\u00252Fb", "a/b" },
        .{ "a\\\\u002Bb \\\\/c \\\\\\\\d", "a+b /c \\d" },
        .{ "a%25252Fb", "a/b" },
        .{ "a&amp;#x2F;b %26%2347%3Bc", "a/b /c" },
        // `%25XX` is read in one go, so four percent-encodings come back in two reads.
        .{ "a%2525252Fb", "a/b" },
        // Not a third time.
        .{ "a\\\\\\\\/b", "a\\/b" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 2, 3, 7, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            viewOf(case[0], piece, &c);
            try testing.expectEqualStrings(case[1], c.out.items);
        }
    }
}

test "HTML references with zeros before their digits, without their ;, and by the standard's names" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "a&#x000000002F;b&#0000000043;c", "a/b+c" },
        .{ "a&#43b&#x2F;c&#61", "a+b/c=" },
        .{ "a&sol;b&plus;c&equals;d&lowbar;e&bsol;g", "a/b+c=d_e\\g" },
        .{ "&nosuch; &#; &#x; &", "&nosuch; &#; &#x; &" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 5, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            viewOf(case[0], piece, &c);
            try testing.expectEqualStrings(case[1], c.out.items);
        }
    }
}

test "a byte of the view names the bytes of text it came from, and never more than text_per_byte" {
    var c: Collect = .{};
    defer c.deinit();
    const text = "x%5Cu002By&#x" ++ "0000000000000000000000" ++ "2F;z";
    viewOf(text, 1, &c);
    try testing.expectEqualStrings("x+y/z", c.out.items);
    try testing.expectEqual([2]u64{ 1, 9 }, c.spans.items[1]);
    for (c.spans.items) |s| try testing.expect(s[1] - s[0] <= Unescaper.text_per_byte);
    // A reference longer than the view reads stays as it is.
    var long: Collect = .{};
    defer long.deinit();
    const zeros = "&#x" ++ "000000000000000000000000000000000000000000000000000000000000" ++ "2F;";
    viewOf(zeros, 3, &long);
    try testing.expectEqualStrings(zeros, long.out.items);
}

test "without nest the view is one reader's: a value with an escape's letters in it stays whole" {
    // A password `ab\ncd%2F` written in JSON. One reader reads it back as it is; a second reader
    // would turn its `\n` into a line break and its `%2F` into `/`. Both views are searched.
    const text = "{\"p\":\"ab\\\\ncd\\u00252F\"}";
    var one: Collect = .{};
    defer one.deinit();
    var u: Unescaper = .{ .opts = .{} };
    u.feed(text, &one);
    u.finish(&one);
    try testing.expect(std.mem.find(u8, one.out.items, "ab\\ncd%2F") != null);
    var two: Collect = .{};
    defer two.deinit();
    viewOf(text, 1, &two);
    try testing.expect(std.mem.find(u8, two.out.items, "ab\\ncd%2F") == null);
}

test "text in UTF-16 or UTF-32 reads as its ASCII in the view" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\xff\xfek\x00e\x00y\x00=\x00a\x00/\x00b\x00", "\xff\xfekey=a/b" },
        // An escape written in UTF-16 is not read: its bytes are not next to each other.
        .{ "\x00k\x00e\x00y\x00%\x002\x00F", "key%2F" },
        .{ "k\x00\x00\x00e\x00\x00\x00y\x00\x00\x00", "key" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 3, 64 }) |piece| {
            var c: Collect = .{};
            defer c.deinit();
            viewOf(case[0], piece, &c);
            try testing.expectEqualStrings(case[1], c.out.items);
        }
    }
}

test "a \\u{...} escape exactly buf_len bytes long decodes, fed in pieces of any size" {
    // `\u{`, 42 zeros, `41`, `}`: 48 bytes, as many as one escape may be read from.
    const text = "\\u{" ++ "000000000000000000000000000000000000000000" ++ "41}";
    comptime std.debug.assert(text.len == Unescaper.buf_len);
    for ([_]usize{ 1, 2, 5, 47, 48 }) |piece| {
        var c: Collect = .{};
        defer c.deinit();
        viewOf("x" ++ text ++ "y", piece, &c);
        try testing.expectEqualStrings("xAy", c.out.items);
    }
    // One byte longer stays as it is.
    const long = "\\u{" ++ "0000000000000000000000000000000000000000000" ++ "41}";
    var c: Collect = .{};
    defer c.deinit();
    viewOf(long, 1, &c);
    try testing.expectEqualStrings(long, c.out.items);
}
