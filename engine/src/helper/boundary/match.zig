//! Finds the forms of secret values in a stream that arrives in pieces of any size.
//!
//! A `Set` is what is looked for on one host: the forms of every value sent to it, in one of two
//! ways.
//!
//! - `runs`: any `w` bytes in a row of a form are a match (`secret-values`: "a run of 12 or more
//!   of its characters"). A byte is covered when it lies in such a window.
//! - `whole`: only a whole form is a match. Nothing shorter is, so what a reply shows of a match
//!   tells nothing about a part of the value.
//!
//! A `Matcher` holds the state of one stream. It keeps the last `w - 1` bytes, so a form cut
//! anywhere by the pieces is found as in one piece, and it says from which position the stream
//! must be held back because a match could still cover it.

const std = @import("std");
const forms = @import("forms.zig");
const scan = @import("scan.zig");

pub const Form = forms.Form;

pub const Mode = enum { runs, whole };

/// Whether only whole values are matched.
pub fn isWhole(mode: Mode) bool {
    return switch (mode) {
        .whole => true,
        .runs => false,
    };
}

pub const SecretIn = struct {
    /// The bytes looked for: the value, or the part of it that nothing in the computer knows.
    value: []const u8,
    /// What replaces them, byte for byte.
    mask: []const u8,
    /// The value's public prefix left out of `value`, when it is: a removal that starts right
    /// after it, with it in the text, is recorded with it, as the whole value. At most 32 bytes.
    public: []const u8 = "",
};

pub const Options = struct {
    mode: Mode = .runs,
    /// How many bytes in a row make a match in `runs`; the length of the first window in `whole`.
    window: usize = 12,
};

pub const Set = struct {
    mode: Mode,
    w: u8,
    builts: []forms.Built,
    forms: []Form,
    table: scan.Table,
    /// The longest form.
    longest: usize,
    /// Each secret's public prefix, as `SecretIn.public` gives it.
    publics: [][]const u8 = &.{},

    pub const Error = error{
        OutOfMemory,
        ValueTooLong,
        ValueTooShort,
        MaskLengthDiffers,
        /// In `whole`, a form whose first window comes again later in it: two matches could then
        /// be under way in one form, which the matcher does not follow.
        ValueRepeatsItself,
        NoSecrets,
        TooManyWindows,
    };

    pub fn init(gpa: std.mem.Allocator, secrets: []const SecretIn, options: Options) Error!Set {
        if (secrets.len == 0) return error.NoSecrets;
        const builts = try gpa.alloc(forms.Built, secrets.len);
        var made: usize = 0;
        errdefer {
            for (builts[0..made]) |*b| b.deinit(gpa);
            gpa.free(builts);
        }
        var count: usize = 0;
        for (secrets, 0..) |s, i| {
            builts[i] = try forms.build(gpa, @intCast(i), s.value, s.mask, scan.window_min);
            made += 1;
            count += builts[i].forms.len;
        }
        const all = try gpa.alloc(Form, count);
        errdefer gpa.free(all);
        const texts = try gpa.alloc([]const u8, count);
        defer gpa.free(texts);
        var n: usize = 0;
        var shortest: usize = std.math.maxInt(usize);
        var longest: usize = 0;
        for (builts) |b| {
            for (b.forms) |f| {
                all[n] = f;
                texts[n] = f.text;
                shortest = @min(shortest, f.text.len);
                longest = @max(longest, f.text.len);
                n += 1;
            }
        }
        // One window length for the whole set: the one asked for, or the shortest form if that
        // is shorter.
        const w = std.math.clamp(@min(options.window, shortest), scan.window_min, scan.window_max);
        if (isWhole(options.mode)) {
            for (all) |f| {
                if (std.mem.findPos(u8, f.text, 1, f.text[0..w]) != null) return error.ValueRepeatsItself;
            }
        }
        const table = scan.Table.init(gpa, w, texts, switch (options.mode) {
            .runs => .every_window,
            .whole => .first_window,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyWindows => return error.TooManyWindows,
            // Every form is at least `window_min` long and `w` is no longer than the shortest:
            // a table that says otherwise is refused as one with too many windows.
            error.WindowOutOfRange, error.PatternShorterThanWindow => return error.TooManyWindows,
        };
        const publics = gpa.alloc([]const u8, secrets.len) catch |err| {
            var t = table;
            t.deinit(gpa);
            return err;
        };
        for (secrets, publics) |sec, *p| p.* = if (sec.public.len <= 32) sec.public else "";
        return .{ .mode = options.mode, .w = @intCast(w), .builts = builts, .forms = all, .table = table, .longest = longest, .publics = publics };
    }

    /// The length of the public prefix to record with a removal of `form` at `offset` that
    /// starts at `at`, given what the text holds before it.
    pub fn publicBefore(s: *const Set, form: u32, offset: u32, at: u64, byteAt: anytype) u32 {
        const f = s.forms[form];
        if (offset != 0) return 0;
        switch (f.kind) {
            .raw => {},
            else => return 0,
        }
        const p = s.publics[f.secret];
        if (p.len == 0 or at < p.len) return 0;
        for (p, 0..) |b, i| {
            const got = byteAt.byteAt(at - p.len + i) orelse return 0;
            if (got != b) return 0;
        }
        return @intCast(p.len);
    }

    pub fn deinit(s: *Set, gpa: std.mem.Allocator) void {
        gpa.free(s.publics);
        s.table.deinit(gpa);
        gpa.free(s.forms);
        for (s.builts) |*b| b.deinit(gpa);
        gpa.free(s.builts);
        s.* = undefined;
    }

    /// How many bytes of a stream a matcher of this set may ask to hold back, at most.
    pub fn holdMax(s: *const Set) usize {
        return switch (s.mode) {
            .runs => s.w,
            .whole => s.longest + 1,
        };
    }
};

/// A whole form being compared as its bytes arrive.
pub const Verifier = struct {
    active: bool = false,
    /// Where in the stream the form would start.
    start: u64 = 0,
    /// How many of its bytes matched so far.
    matched: u32 = 0,
};

fn commonPrefix(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) i += 1;
    return i;
}

pub const Matcher = struct {
    set: *const Set,
    /// How many bytes of the stream were taken.
    total: u64 = 0,
    /// The last bytes taken, at most `w - 1`, as they came.
    tail: [scan.window_max]u8 = undefined,
    tail_len: u8 = 0,
    /// One per form, used in `whole` only.
    verifiers: []Verifier,
    /// Forms whose core ended on the last byte taken: the next byte is the character after it.
    trail: [4]u32 = undefined,
    trail_len: u8 = 0,
    /// The last window matched in `runs`: where it ended, and which part of which form it was
    /// taken for. A value that repeats itself holds the same window at several places, and the
    /// window after this one is taken for the place after this one, so that a value met from
    /// its start is replaced by its mask from its start.
    last_end: u64 = std.math.maxInt(u64),
    last_pattern: u32 = 0,
    last_offset: u32 = 0,
    /// The last spans replaced. The base64 character beside a match is left alone when another
    /// match already replaced it: its byte is then a mask's, and holds nothing of a value.
    recent: [4]Span = @splat(.{}),
    recent_at: u8 = 0,

    const Span = struct { start: u64 = 0, end: u64 = 0 };

    fn noteMask(m: *Matcher, start: u64, len: u64) void {
        const last = &m.recent[m.recent_at];
        if (start <= last.end and start + len >= last.start) {
            last.start = @min(last.start, start);
            last.end = @max(last.end, start + len);
            return;
        }
        m.recent_at = (m.recent_at + 1) % @as(u8, m.recent.len);
        m.recent[m.recent_at] = .{ .start = start, .end = start + len };
    }

    fn isMasked(m: *const Matcher, at: u64) bool {
        for (m.recent) |span| {
            if (at >= span.start and at < span.end) return true;
        }
        return false;
    }

    pub fn init(set: *const Set, verifiers: []Verifier) Matcher {
        std.debug.assert(verifiers.len >= set.forms.len);
        for (verifiers) |*v| v.* = .{};
        return .{ .set = set, .verifiers = verifiers[0..set.forms.len] };
    }

    /// Takes the next bytes of the stream, and tells `sink` what they complete:
    ///
    /// - `sink.mask(at, form, offset, len)`: bytes `at` to `at + len` of the stream are
    ///   `set.forms[form].text[offset..][0..len]`, and are to be replaced by the same part of its
    ///   mask;
    /// - `sink.lead(at, form)` and `sink.trail(at, form)`: the byte at `at` is the base64
    ///   character before, or after, a core just matched.
    ///
    /// `at` is never before what `holdFrom` returned after the previous call, and never past
    /// the last byte of `run`.
    pub fn feed(m: *Matcher, run: []const u8, sink: anytype) void {
        if (run.len == 0) return;
        const set = m.set;
        const w: usize = set.w;
        const base = m.total;

        // The character after a core that ended on the previous piece's last byte.
        for (m.trail[0..m.trail_len]) |form| {
            if (!m.isMasked(base)) sink.trail(base, form);
        }
        m.trail_len = 0;

        if (isWhole(set.mode)) {
            for (m.verifiers, 0..) |*v, fi| {
                if (!v.active) continue;
                const text = set.forms[fi].text;
                const got = commonPrefix(text[v.matched..], run);
                v.matched += @intCast(got);
                if (v.matched == text.len) {
                    v.active = false;
                    m.whole(@intCast(fi), v.start, base + run.len, sink);
                } else if (got < run.len) {
                    v.active = false;
                }
            }
        }

        // Windows that start in the bytes kept from before and end in this piece.
        if (m.tail_len > 0) {
            var stitch: [2 * scan.window_max]u8 = undefined;
            const from_run = @min(run.len, w - 1);
            @memcpy(stitch[0..m.tail_len], m.tail[0..m.tail_len]);
            @memcpy(stitch[m.tail_len..][0..from_run], run[0..from_run]);
            var on: OnHit(@TypeOf(sink)) = .{ .m = m, .sink = sink, .run = run, .base = base, .origin = base - m.tail_len };
            set.table.scan(stitch[0 .. m.tail_len + from_run], &on);
        }
        // Windows that lie in this piece.
        var on: OnHit(@TypeOf(sink)) = .{ .m = m, .sink = sink, .run = run, .base = base, .origin = base };
        set.table.scan(run, &on);

        // Keep the last `w - 1` bytes for the next piece.
        const keep = w - 1;
        if (run.len >= keep) {
            @memcpy(m.tail[0..keep], run[run.len - keep ..]);
            m.tail_len = @intCast(keep);
        } else {
            const old = @min(m.tail_len, keep - run.len);
            std.mem.copyForwards(u8, m.tail[0..old], m.tail[m.tail_len - old .. m.tail_len]);
            @memcpy(m.tail[old..][0..run.len], run);
            m.tail_len = @intCast(old + run.len);
        }
        m.total = base + run.len;
    }

    fn OnHit(comptime Sink: type) type {
        return struct {
            m: *Matcher,
            sink: Sink,
            run: []const u8,
            /// The stream position of `run[0]`.
            base: u64,
            /// The stream position of index 0 of what is being scanned.
            origin: u64,

            pub fn hit(on: *@This(), end_index: usize, first: u32) void {
                const m = on.m;
                const set = m.set;
                const w: usize = set.w;
                const end = on.origin + end_index;
                const start = end + 1 - w;
                if (!isWhole(set.mode)) {
                    // The base64 character before a core that starts here, unless a match
                    // already replaced it.
                    var each: u32 = first + 1;
                    while (each != 0) {
                        const g = &set.table.grams[each - 1];
                        each = g.next;
                        const form = &set.forms[g.pattern];
                        if (g.offset == 0 and form.lead_bits != 0 and start > 0 and !m.isMasked(start - 1)) on.sink.lead(start - 1, g.pattern);
                    }
                    // Of the places this window is cut from, the one that follows the window
                    // before it, when there is one; else the first.
                    var chosen = &set.table.grams[first];
                    if (m.last_end +% 1 == end) {
                        var index: u32 = first + 1;
                        while (index != 0) {
                            const g = &set.table.grams[index - 1];
                            index = g.next;
                            if (g.pattern == m.last_pattern and g.offset == m.last_offset + 1) {
                                chosen = g;
                                break;
                            }
                        }
                    }
                    on.sink.mask(start, chosen.pattern, chosen.offset, @intCast(w));
                    m.noteMask(start, w);
                    m.last_end = end;
                    m.last_pattern = chosen.pattern;
                    m.last_offset = chosen.offset;
                }
                var index: u32 = first + 1;
                while (index != 0) {
                    const g = &set.table.grams[index - 1];
                    index = g.next;
                    switch (set.mode) {
                        .runs => {
                            const form = &set.forms[g.pattern];
                            if (g.offset + w == form.text.len and form.trail_bits != 0) m.after(g.pattern, end + 1, on.base + on.run.len, on.sink);
                        },
                        .whole => {
                            const text = set.forms[g.pattern].text;
                            const v = &m.verifiers[g.pattern];
                            // The rest of the form, as far as this piece goes.
                            const rest = on.run[@intCast(end + 1 - on.base)..];
                            const got = commonPrefix(text[w..], rest);
                            if (w + got == text.len) {
                                m.whole(g.pattern, start, on.base + on.run.len, on.sink);
                            } else if (got == rest.len) {
                                // A form's first window comes once in it, so no other match of
                                // this form is under way.
                                std.debug.assert(!v.active);
                                v.* = .{ .active = true, .start = start, .matched = @intCast(w + got) };
                            }
                        },
                    }
                }
            }
        };
    }

    /// A whole form matched from `start`: replace it and fix its two neighbours.
    fn whole(m: *Matcher, form_index: u32, start: u64, taken_end: u64, sink: anytype) void {
        const form = &m.set.forms[form_index];
        if (form.lead_bits != 0 and start > 0 and !m.isMasked(start - 1)) sink.lead(start - 1, form_index);
        sink.mask(start, form_index, 0, @intCast(form.text.len));
        m.noteMask(start, form.text.len);
        if (form.trail_bits != 0) m.after(form_index, start + form.text.len, taken_end, sink);
    }

    /// The character after a core: fixed now when it is in this piece, else when the next comes.
    fn after(m: *Matcher, form_index: u32, at: u64, taken_end: u64, sink: anytype) void {
        if (at < taken_end) {
            if (!m.isMasked(at)) sink.trail(at, form_index);
        } else if (m.trail_len < m.trail.len) {
            m.trail[m.trail_len] = form_index;
            m.trail_len += 1;
        }
    }

    /// The first position of the stream that a later call may still name. Everything before it
    /// is final.
    pub fn holdFrom(m: *const Matcher) u64 {
        // A window that ends later starts at most `w - 1` bytes back, and the character before
        // it is one more.
        var from = m.total -| m.set.w;
        for (m.verifiers) |v| {
            if (v.active) from = @min(from, v.start -| 1);
        }
        return from;
    }

    /// Whether the stream so far ends with what could be the start of a match. When it does not,
    /// no match can cover any byte taken so far.
    pub fn pending(m: *const Matcher) bool {
        const set = m.set;
        const w: usize = set.w;
        for (m.verifiers) |v| {
            if (v.active) return true;
        }
        var k: usize = 1;
        while (k <= m.tail_len) : (k += 1) {
            const suffix = m.tail[m.tail_len - k .. m.tail_len];
            for (set.forms) |f| {
                switch (set.mode) {
                    // A window that starts with these `k` bytes: they lie in the form with `w - k`
                    // more bytes after them.
                    .runs => if (std.mem.find(u8, f.text[0 .. f.text.len - (w - k)], suffix) != null) return true,
                    .whole => if (std.mem.eql(u8, f.text[0..k], suffix)) return true,
                }
            }
        }
        return false;
    }
};

const testing = std.testing;

/// Applies what a matcher says to a copy of the stream, the way a reply is changed.
const Patch = struct {
    set: *const Set,
    out: []u8,
    masks: usize = 0,

    pub fn mask(p: *Patch, at: u64, form: u32, offset: u32, len: u32) void {
        const f = &p.set.forms[form];
        @memcpy(p.out[@intCast(at)..][0..len], f.mask[offset..][0..len]);
        p.masks += 1;
    }
    pub fn lead(p: *Patch, at: u64, form: u32) void {
        if (forms.fixLead(&p.set.forms[form], p.out[@intCast(at)])) |c| p.out[@intCast(at)] = c;
    }
    pub fn trail(p: *Patch, at: u64, form: u32) void {
        if (forms.fixTrail(&p.set.forms[form], p.out[@intCast(at)])) |c| p.out[@intCast(at)] = c;
    }
};

fn runPieces(set: *const Set, stream: []const u8, out: []u8, rnd: std.Random, max_piece: usize) !void {
    const vs = try testing.allocator.alloc(Verifier, set.forms.len);
    defer testing.allocator.free(vs);
    var m = Matcher.init(set, vs);
    @memcpy(out, stream);
    var p: Patch = .{ .set = set, .out = out };
    var at: usize = 0;
    var held: u64 = 0;
    while (at < stream.len) {
        const n = @min(stream.len - at, 1 + rnd.uintLessThan(usize, max_piece));
        m.feed(stream[at..][0..n], &p);
        at += n;
        // What is final never moves back.
        try testing.expect(m.holdFrom() >= held);
        held = m.holdFrom();
    }
}

test "runs: a value cut anywhere by the pieces is replaced, and nothing else changes" {
    const value = "sk-ant-" ++ "api03-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP";
    const mask_ = comptime blk: {
        var m: [value.len]u8 = @splat('*');
        @memcpy(m[0..13], value[0..13]);
        break :blk m;
    };
    const secrets = [_]SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .runs });
    defer set.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 12), set.w);

    const stream = "{\"key\":\"" ++ value ++ "\",\"part\":\"" ++ value[20..34] ++ "\",\"short\":\"" ++ value[20..31] ++ "\"}";
    const want = "{\"key\":\"" ++ mask_ ++ "\",\"part\":\"" ++ mask_[20..34] ++ "\",\"short\":\"" ++ value[20..31] ++ "\"}";
    var prng = std.Random.DefaultPrng.init(1);
    var out: [stream.len]u8 = undefined;
    for (0..500) |_| {
        try runPieces(&set, stream, &out, prng.random(), 9);
        try testing.expectEqualStrings(want, &out);
    }
    // One byte at a time.
    try runPieces(&set, stream, &out, prng.random(), 1);
    try testing.expectEqualStrings(want, &out);
}

test "runs: a value that repeats itself is replaced by its mask from its start" {
    const value = "sk-ant-" ++ "api03-R3alV4lueR3alV4lueR3alV4lueR3alV4lue00";
    const mask_ = ("sk-ant-" ++ "api03-PLACEHOLDERc1xxxxxxxxxxxxxxxxxxxxxxxxx").*;
    const secrets = [_]SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .runs });
    defer set.deinit(testing.allocator);
    const stream = "x-api-key: " ++ value ++ "\r\n and again " ++ value ++ ".";
    const want = "x-api-key: " ++ mask_ ++ "\r\n and again " ++ mask_ ++ ".";
    var prng = std.Random.DefaultPrng.init(6);
    var out: [stream.len]u8 = undefined;
    for (0..300) |_| {
        try runPieces(&set, stream, &out, prng.random(), 9);
        try testing.expectEqualStrings(want, &out);
    }
}

test "whole: only the whole value is replaced, a part of it is left" {
    const value = "ghp" ++ "_0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R";
    const mask_ = ("ghp" ++ "_************************************").*;
    const secrets = [_]SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .whole });
    defer set.deinit(testing.allocator);

    const stream = "a " ++ value[0..30] ++ " b " ++ value ++ " c " ++ value[5..] ++ " d " ++ value ++ value;
    const want = "a " ++ value[0..30] ++ " b " ++ mask_ ++ " c " ++ value[5..] ++ " d " ++ mask_ ++ mask_;
    var prng = std.Random.DefaultPrng.init(2);
    var out: [stream.len]u8 = undefined;
    for (0..500) |_| {
        try runPieces(&set, stream, &out, prng.random(), 7);
        try testing.expectEqualStrings(want, &out);
    }
}

test "whole: a value whose first window comes again in it is refused" {
    const secrets = [_]SecretIn{.{ .value = "abcabcabcabcabcabcabcabc", .mask = "************************" }};
    try testing.expectError(error.ValueRepeatsItself, Set.init(testing.allocator, &secrets, .{ .mode = .whole }));
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .runs });
    set.deinit(testing.allocator);
}

test "base64 at every alignment and in both alphabets, cut anywhere, decodes to the mask" {
    const value = "TOPSECRET_ALPHA_99?>~~/+value-with-specials";
    const mask_ = "MASKMASKMASKMASKMASKMASKMASKMASKMASKMASKMAS".*;
    const secrets = [_]SecretIn{.{ .value = value, .mask = &mask_ }};
    var prng = std.Random.DefaultPrng.init(5);
    const rnd = prng.random();
    inline for (.{ Mode.runs, Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        var plain: [200]u8 = undefined;
        var want: [200]u8 = undefined;
        var enc: [300]u8 = undefined;
        var out: [300]u8 = undefined;
        var dec: [200]u8 = undefined;
        for (0..600) |round| {
            const before = rnd.uintLessThan(usize, 20);
            const after = rnd.uintLessThan(usize, 20);
            rnd.bytes(plain[0..before]);
            @memcpy(plain[before..][0..value.len], value);
            rnd.bytes(plain[before + value.len ..][0..after]);
            const n = before + value.len + after;
            @memcpy(want[0..n], plain[0..n]);
            @memcpy(want[before..][0..value.len], &mask_);
            const codec = switch (round % 4) {
                0 => std.base64.standard,
                1 => std.base64.standard_no_pad,
                2 => std.base64.url_safe,
                else => std.base64.url_safe_no_pad,
            };
            const text = codec.Encoder.encode(&enc, plain[0..n]);
            try runPieces(&set, text, out[0..text.len], rnd, 5);
            try codec.Decoder.decode(dec[0..n], out[0..text.len]);
            try testing.expectEqualSlices(u8, want[0..n], dec[0..n]);
        }
    }
}

test "pending says whether the end of the stream could still grow into a match" {
    const value = "0123456789abcdefghijklmnopqrstuv";
    const mask_ = "********************************".*;
    const secrets = [_]SecretIn{.{ .value = value, .mask = &mask_ }};
    inline for (.{ Mode.runs, Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        var vs: [8]Verifier = undefined;
        var m = Matcher.init(&set, &vs);
        var out: [64]u8 = undefined;
        var p: Patch = .{ .set = &set, .out = &out };
        m.feed("{\"a\":1}\n", &p);
        try testing.expect(!m.pending());
        m.feed("x 0123", &p);
        try testing.expect(m.pending());
        m.feed("!", &p);
        try testing.expect(!m.pending());
        // The end of the value is the start of nothing.
        m.feed("stuv", &p);
        try testing.expect(!m.pending());
        // A part from the middle starts a run, and starts no whole value.
        m.feed(" ghij", &p);
        try testing.expectEqual(mode == .runs, m.pending());
    }
}
