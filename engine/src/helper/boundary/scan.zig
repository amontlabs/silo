//! Finds, in a stream of bytes, every window of `w` bytes that is one of a set of windows.
//!
//! The set is cut from patterns: every window of each pattern, or only its first. Each position
//! of the haystack costs one multiply and one bit test, on the window's last four bytes. A set
//! bit is checked against the windows themselves, so a wrong hit costs time and is never reported.
//! The table is built once, when the secrets of a host are known, and is read-only afterwards.

const std = @import("std");

pub const window_min = 8;
pub const window_max = 24;

pub const Gram = struct {
    bytes: [window_max]u8,
    /// The pattern the window is cut from, and where in it.
    pattern: u32,
    offset: u32,
    /// The next window with the same bytes, cut from another place: index + 1, or 0.
    next: u32 = 0,
};

pub const Which = enum {
    /// Every window of every pattern: a match is any `w` bytes in a row of a pattern.
    every_window,
    /// The first window of every pattern: a match is the start of a whole pattern.
    first_window,
};

pub const Table = struct {
    w: u8,
    grams: []Gram,
    /// Open addressing over the hash of a window: gram index + 1, or 0.
    slots: []u32,
    /// One bit per hash of a window's last four bytes.
    filter: []u64,
    filter_shift: u6,

    pub const Error = error{ OutOfMemory, WindowOutOfRange, PatternShorterThanWindow, TooManyWindows };

    pub fn init(gpa: std.mem.Allocator, w: usize, patterns: []const []const u8, which: Which) Error!Table {
        if (w < window_min or w > window_max) return error.WindowOutOfRange;
        var count: usize = 0;
        for (patterns) |p| {
            if (p.len < w) return error.PatternShorterThanWindow;
            count += switch (which) {
                .every_window => p.len - w + 1,
                .first_window => 1,
            };
        }
        if (count > 1 << 24) return error.TooManyWindows;

        const grams = try gpa.alloc(Gram, count);
        errdefer gpa.free(grams);
        const slot_count = std.math.ceilPowerOfTwo(usize, @max(16, count * 2)) catch return error.TooManyWindows;
        const slots = try gpa.alloc(u32, slot_count);
        errdefer gpa.free(slots);
        @memset(slots, 0);
        // About 32 bits per window, so a random position passes the filter about once in 32.
        const filter_bits = std.math.ceilPowerOfTwo(usize, std.math.clamp(count * 32, 1 << 12, 1 << 24)) catch return error.TooManyWindows;
        const filter = try gpa.alloc(u64, filter_bits / 64);
        errdefer gpa.free(filter);
        @memset(filter, 0);

        var t: Table = .{
            .w = @intCast(w),
            .grams = grams,
            .slots = slots,
            .filter = filter,
            .filter_shift = @intCast(32 - std.math.log2_int(usize, filter_bits)),
        };
        var n: u32 = 0;
        for (patterns, 0..) |p, pi| {
            const last = switch (which) {
                .every_window => p.len - w,
                .first_window => 0,
            };
            var off: usize = 0;
            while (off <= last) : (off += 1) {
                var g: Gram = .{ .bytes = @splat(0), .pattern = @intCast(pi), .offset = @intCast(off) };
                @memcpy(g.bytes[0..w], p[off..][0..w]);
                grams[n] = g;
                t.insert(n);
                n += 1;
            }
        }
        return t;
    }

    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(Gram, t.grams);
        gpa.free(t.grams);
        gpa.free(t.slots);
        gpa.free(t.filter);
        t.* = undefined;
    }

    fn filterIndex(t: *const Table, last4: u32) u32 {
        return (last4 *% 0x9E3779B1) >> @intCast(t.filter_shift);
    }

    fn slotOf(t: *const Table, window: []const u8) usize {
        return @intCast(std.hash.Wyhash.hash(0x51105110, window) & (t.slots.len - 1));
    }

    fn insert(t: *Table, index: u32) void {
        const g = &t.grams[index];
        const window = g.bytes[0..t.w];
        const f = t.filterIndex(std.mem.readInt(u32, window[t.w - 4 ..][0..4], .little));
        t.filter[f >> 6] |= @as(u64, 1) << @intCast(f & 63);
        var slot = t.slotOf(window);
        while (true) : (slot = (slot + 1) & (t.slots.len - 1)) {
            const held = t.slots[slot];
            if (held == 0) {
                t.slots[slot] = index + 1;
                return;
            }
            const first = &t.grams[held - 1];
            if (std.mem.eql(u8, first.bytes[0..t.w], window)) {
                // The same bytes cut from another place: chained behind the first.
                var tail = first;
                while (tail.next != 0) tail = &t.grams[tail.next - 1];
                tail.next = index + 1;
                return;
            }
        }
    }

    /// The first gram whose bytes are `window`, if any. The others follow by `next`.
    pub fn lookup(t: *const Table, window: []const u8) ?u32 {
        std.debug.assert(window.len == t.w);
        var slot = t.slotOf(window);
        while (true) : (slot = (slot + 1) & (t.slots.len - 1)) {
            const held = t.slots[slot];
            if (held == 0) return null;
            if (std.mem.eql(u8, t.grams[held - 1].bytes[0..t.w], window)) return held - 1;
        }
    }

    fn check(t: *const Table, hay: []const u8, i: usize, sink: anytype) void {
        if (t.lookup(hay[i + 1 - t.w .. i + 1])) |g| sink.hit(i, g);
    }

    /// Calls `sink.hit(end, gram)` for every window of `hay` that is in the set, in order. `end`
    /// is the index in `hay` of the window's last byte, and `gram` the first gram with its bytes.
    pub fn scan(t: *const Table, hay: []const u8, sink: anytype) void {
        const w: usize = t.w;
        if (hay.len < w) return;
        const shift: u5 = @intCast(t.filter_shift);
        const filter = t.filter;
        var i: usize = w - 1;
        while (i < hay.len) : (i += 1) {
            const last4 = std.mem.readInt(u32, hay[i - 3 ..][0..4], .little);
            const f = (last4 *% 0x9E3779B1) >> shift;
            if ((filter[f >> 6] >> @intCast(f & 63)) & 1 == 0) continue;
            // The rare path is kept out of the loop: inlined, it slows every position.
            @call(.never_inline, check, .{ t, hay, i, sink });
        }
    }
};

const testing = std.testing;

const Collect = struct {
    ends: std.ArrayList(usize) = .empty,
    grams: std.ArrayList(u32) = .empty,
    failed: bool = false,

    fn hit(c: *Collect, end: usize, gram: u32) void {
        c.ends.append(testing.allocator, end) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
        c.grams.append(testing.allocator, gram) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }

    fn deinit(c: *Collect) void {
        c.ends.deinit(testing.allocator);
        c.grams.deinit(testing.allocator);
    }
};

test "every window of a pattern is found where it lies, and nothing else" {
    const pattern = "0123456789abcdefghijklmnopqrstuvwxyz";
    var t = try Table.init(testing.allocator, 12, &.{pattern}, .every_window);
    defer t.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, pattern.len - 11), t.grams.len);

    const hay = "xx" ++ pattern[5..20] ++ "yy" ++ pattern ++ "zz";
    var c: Collect = .{};
    defer c.deinit();
    t.scan(hay, &c);
    // 15 bytes of the pattern hold 4 windows, the whole pattern 25.
    try testing.expectEqual(@as(usize, 4 + 25), c.ends.items.len);
    try testing.expectEqual(@as(usize, 2 + 11), c.ends.items[0]);
    try testing.expectEqual(@as(u32, 5), t.grams[c.grams.items[0]].offset);
    try testing.expectEqual(@as(usize, 2 + 15 + 2 + 11), c.ends.items[4]);
    try testing.expectEqual(@as(u32, 0), t.grams[c.grams.items[4]].offset);
}

test "the scan agrees with a plain search on random haystacks" {
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    const alphabet = "ab";
    var pattern: [40]u8 = undefined;
    for (&pattern) |*b| b.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
    var t = try Table.init(testing.allocator, 8, &.{&pattern}, .every_window);
    defer t.deinit(testing.allocator);

    var hay: [600]u8 = undefined;
    for (0..300) |_| {
        for (&hay) |*b| b.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        var c: Collect = .{};
        defer c.deinit();
        t.scan(&hay, &c);
        var want: usize = 0;
        var i: usize = 7;
        while (i < hay.len) : (i += 1) {
            if (std.mem.find(u8, &pattern, hay[i - 7 .. i + 1]) != null) {
                try testing.expect(want < c.ends.items.len);
                try testing.expectEqual(i, c.ends.items[want]);
                want += 1;
            }
        }
        try testing.expectEqual(want, c.ends.items.len);
    }
}

test "the first window only, and windows out of range" {
    var t = try Table.init(testing.allocator, 12, &.{ "aaaaaaaaaaaaaaaaaaaaaaaa", "the-second-pattern-here" }, .first_window);
    defer t.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), t.grams.len);
    try testing.expectError(error.WindowOutOfRange, Table.init(testing.allocator, 4, &.{"abcdefgh"}, .every_window));
    try testing.expectError(error.PatternShorterThanWindow, Table.init(testing.allocator, 12, &.{"abcdefgh"}, .every_window));
}
