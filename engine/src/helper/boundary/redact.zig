//! Removes secret values from a reply as it passes, without changing its length or its framing
//! (`secret-values`).
//!
//! A reply's bytes are of two kinds. Content is what the host sent as the body. Framing is what
//! HTTP adds around it, such as the size line of each chunk. A value can be cut by framing, so
//! the search runs over the content alone, and what it finds is replaced in place, in the bytes
//! as they came. Framing bytes pass as they are and stay where they were.
//!
//! The `Redactor` holds back the bytes a match could still cover: the last 12 content bytes when
//! any 12 bytes in a row count, and the whole of a value being compared when only whole values
//! count. Everything before is handed on at once.
//!
//! The `Detector` is the same search over bytes that are not forwarded themselves: the decoded
//! copy of a compressed reply, or the body of a request, where placeholders are looked for.

const std = @import("std");
const forms = @import("forms.zig");
const match = @import("match.zig");
const unescape = @import("unescape.zig");

pub const Set = match.Set;

/// One removal, for the record. It names the secret and never holds a byte of its value.
pub const Removal = struct {
    secret: u32,
    kind: forms.Kind,
    /// Where in the content, and how many bytes.
    at: u64,
    len: u32,
};

pub const Removals = struct {
    list: [max]Removal = undefined,
    len: usize = 0,
    /// Removals past `max`, counted and not listed.
    more: u64 = 0,

    pub const max = 32;

    pub fn slice(r: *const Removals) []const Removal {
        return r.list[0..r.len];
    }

    pub fn count(r: *const Removals) u64 {
        return r.len + r.more;
    }

    /// Notes a removal found in a reader's view of the text: `len` bytes of the text at `at`.
    pub fn noteEscaped(r: *Removals, secret: u32, at: u64, len: u32) void {
        r.note(secret, .escaped, at, len);
    }

    /// Notes that `len` bytes at `at` were found. Windows that touch or overlap are one removal.
    /// A value in base64 with no `+`, `/`, `-` or `_` in it reads the same in both alphabets:
    /// found as both, it is one removal.
    fn note(r: *Removals, secret: u32, kind: forms.Kind, at: u64, len: u32) void {
        if (r.len > 0) {
            const last = &r.list[r.len - 1];
            if (last.secret == secret and last.kind.isBase64() == kind.isBase64() and at >= last.at and at <= last.at + last.len) {
                last.len = @intCast(@max(last.at + last.len, at + len) - last.at);
                return;
            }
        }
        if (r.len == max) {
            r.more += 1;
            return;
        }
        r.list[r.len] = .{ .secret = secret, .kind = kind, .at = at, .len = len };
        r.len += 1;
    }
};

/// A run of held content bytes: where it starts in the content, and where it lies in the buffer.
const Extent = struct { at: u64, off: u32, len: u32 };

pub const Redactor = struct {
    set: *const Set,
    m: match.Matcher,
    /// The same search over two readers' views of the content (`escaped.zig`): one reader's, and
    /// a second one's that reads an escape again inside the first's view. A value written with
    /// escapes is replaced by `*` over every byte it was written with, escapes included.
    views: [view_count]View,
    /// The last content bytes before the piece being searched, as they came: to tell whether a
    /// value's public prefix stood before a removal (`match.Set.publicBefore`).
    recent: [32]u8 = undefined,
    recent_len: usize = 0,
    /// The piece being searched, and where it starts in the content.
    piece: []const u8 = &.{},
    piece_at: u64 = 0,
    /// The bytes not handed on yet, framing and content, in the order they came.
    buf: []u8,
    len: usize = 0,
    extents: []Extent,
    n_ext: usize = 0,
    finished: bool = false,
    removals: Removals = .{},
    /// A byte the matcher named was no longer held. `holdFrom` holds every byte a match can
    /// reach, so this does not happen; if it did, the reply is cut.
    lost: bool = false,

    pub const Error = error{
        /// More is held back than the buffer takes: the reply's framing is made to hold content
        /// back without end. The reply is cut.
        HeldTooMuch,
    };

    const ViewByte = struct { from: u64, to: u64, escaped: bool };

    /// The readers whose views are searched: one reader's, a second that reads an escape again
    /// inside the first's view, and a reader of hex.
    const view_count = 4;
    const view_options = [view_count]unescape.Options{ .{}, .{ .nest = true }, .{ .hex = true }, .{ .hex = true, .hex_odd = true } };

    /// One reader's view of the content and its search.
    const View = struct {
        un: unescape.Unescaper,
        vm: match.Matcher,
        /// For the last `map.len` bytes of the view: the content they came from.
        map: []ViewByte,
        total: u64 = 0,
        batch: [512]u8 = undefined,
        len: usize = 0,

        fn init(set: *const Set, verifiers: []match.Verifier, map: []ViewByte, opts: unescape.Options) View {
            return .{ .un = .{ .opts = opts }, .vm = match.Matcher.init(set, verifiers), .map = map };
        }

        fn wipe(v: *View) void {
            std.crypto.secureZero(u8, &v.batch);
            std.crypto.secureZero(u8, &v.un.buf);
        }
    };

    /// What one view's unescaper gives, for that view.
    const ViewFeed = struct {
        r: *Redactor,
        v: *View,
        pub fn view(f: *ViewFeed, b: u8, from: u64, to: u64, escaped: bool) void {
            const v = f.v;
            v.map[@intCast((v.total + v.len) & (v.map.len - 1))] = .{ .from = from, .to = to, .escaped = escaped };
            v.batch[v.len] = b;
            v.len += 1;
            if (v.len == v.batch.len) f.r.flushView(v);
        }
        pub fn viewRun(f: *ViewFeed, run: []const u8, from: u64, dropped: bool) void {
            const v = f.v;
            const m = v.map.len - 1;
            var k: usize = 0;
            while (k < run.len) {
                const n = @min(run.len - k, v.batch.len - v.len);
                for (0..n) |j| {
                    const at = from + k + j;
                    v.map[@intCast((v.total + v.len + j) & m)] = .{ .from = at, .to = at + 1, .escaped = dropped and k + j == 0 };
                }
                @memcpy(v.batch[v.len..][0..n], run[k..][0..n]);
                v.len += n;
                k += n;
                if (v.len == v.batch.len) f.r.flushView(v);
            }
        }
    };

    /// `feed_max` is the most bytes given between two calls of `consume`.
    pub fn init(gpa: std.mem.Allocator, set: *const Set, feed_max: usize) error{OutOfMemory}!Redactor {
        // What the view may hold back, in bytes of content: each byte of the view stands for at
        // most `text_per_byte`, and an escape may be under way.
        const hold = set.holdMax() * unescape.Unescaper.text_per_byte + unescape.Unescaper.buf_len;
        // Each held content byte may come with its own framing, at most `framing_per_byte`.
        const buf = try gpa.alloc(u8, feed_max + hold * (1 + framing_per_byte));
        errdefer gpa.free(buf);
        const extents = try gpa.alloc(Extent, hold + 2);
        errdefer gpa.free(extents);
        const n = set.forms.len;
        const verifiers = try gpa.alloc(match.Verifier, (1 + view_count) * n);
        errdefer gpa.free(verifiers);
        const map_len = std.math.ceilPowerOfTwoAssert(usize, set.holdMax() + 600);
        const maps = try gpa.alloc(ViewByte, view_count * map_len);
        var views: [view_count]View = undefined;
        for (&views, view_options, 0..) |*v, opts, k| v.* = View.init(set, verifiers[(1 + k) * n ..][0..n], maps[k * map_len ..][0..map_len], opts);
        return .{
            .set = set,
            .m = match.Matcher.init(set, verifiers[0..n]),
            .views = views,
            .buf = buf,
            .extents = extents,
        };
    }

    /// The most framing the redactor accepts between two content bytes it holds: a chunk's
    /// ending and the next chunk's size line.
    pub const framing_per_byte = 32;

    pub fn deinit(r: *Redactor, gpa: std.mem.Allocator) void {
        // What is still held may be a value, or part of one.
        std.crypto.secureZero(u8, r.buf);
        for (&r.views) |*v| v.wipe();
        gpa.free(r.buf);
        gpa.free(r.extents);
        gpa.free(r.m.verifiers.ptr[0 .. (1 + view_count) * r.set.forms.len]);
        gpa.free(r.views[0].map.ptr[0 .. view_count * r.views[0].map.len]);
        r.* = undefined;
    }

    /// Starts again for another reply on the same connection.
    pub fn reset(r: *Redactor) void {
        std.crypto.secureZero(u8, r.buf[0..r.len]);
        r.m = match.Matcher.init(r.set, r.m.verifiers);
        for (&r.views, view_options) |*v, opts| {
            v.wipe();
            v.* = View.init(r.set, v.vm.verifiers, v.map, opts);
        }
        r.recent_len = 0;
        r.len = 0;
        r.n_ext = 0;
        r.finished = false;
        r.removals = .{};
        r.lost = false;
    }

    /// Takes bytes of framing: they are forwarded as they are, after everything before them.
    pub fn framing(r: *Redactor, bytes: []const u8) Error!void {
        if (bytes.len > r.buf.len - r.len) return error.HeldTooMuch;
        @memcpy(r.buf[r.len..][0..bytes.len], bytes);
        r.len += bytes.len;
    }

    /// Takes bytes of content.
    pub fn content(r: *Redactor, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        if (bytes.len > r.buf.len - r.len) return error.HeldTooMuch;
        const off: u32 = @intCast(r.len);
        @memcpy(r.buf[r.len..][0..bytes.len], bytes);
        r.len += bytes.len;
        const at = r.m.total;
        if (r.n_ext > 0 and r.extents[r.n_ext - 1].off + r.extents[r.n_ext - 1].len == off) {
            r.extents[r.n_ext - 1].len += @intCast(bytes.len);
        } else {
            if (r.n_ext == r.extents.len) return error.HeldTooMuch;
            r.extents[r.n_ext] = .{ .at = at, .off = off, .len = @intCast(bytes.len) };
            r.n_ext += 1;
        }
        // The search reads the bytes as they came; the changes go to the copy in `buf`.
        r.piece = bytes;
        r.piece_at = at;
        r.m.feed(bytes, r);
        for (&r.views) |*v| {
            var f: ViewFeed = .{ .r = r, .v = v };
            v.un.feed(bytes, &f);
            r.flushView(v);
        }
        r.release();
        if (r.lost) return error.HeldTooMuch;
        // What the next piece's search may look back at.
        const keep_old = @min(r.recent_len, r.recent.len -| bytes.len);
        std.mem.copyForwards(u8, r.recent[0..keep_old], r.recent[r.recent_len - keep_old .. r.recent_len]);
        const take = @min(bytes.len, r.recent.len - keep_old);
        @memcpy(r.recent[keep_old..][0..take], bytes[bytes.len - take ..]);
        r.recent_len = keep_old + take;
        r.piece = &.{};
    }

    /// The content byte at `q` as it came, when the current piece or the bytes before it hold it.
    pub fn byteAt(r: *const Redactor, q: u64) ?u8 {
        if (q >= r.piece_at) {
            const i = q - r.piece_at;
            return if (i < r.piece.len) r.piece[@intCast(i)] else null;
        }
        const back = r.piece_at - q;
        if (back > r.recent_len) return null;
        return r.recent[r.recent_len - @as(usize, @intCast(back))];
    }

    /// Nothing more comes: everything held is final.
    pub fn finish(r: *Redactor) void {
        for (&r.views) |*v| {
            var f: ViewFeed = .{ .r = r, .v = v };
            v.un.finish(&f);
            r.flushView(v);
        }
        r.finished = true;
        r.n_ext = 0;
    }

    fn flushView(r: *Redactor, v: *View) void {
        if (v.len == 0) return;
        var sink: ViewSink = .{ .r = r, .v = v };
        const n = v.len;
        v.vm.feed(v.batch[0..n], &sink);
        v.total += n;
        v.len = 0;
        std.crypto.secureZero(u8, v.batch[0..n]);
    }

    /// The first content byte a view's search may still name.
    fn viewFloor(r: *const Redactor) u64 {
        var floor: u64 = std.math.maxInt(u64);
        for (&r.views) |*v| {
            if (v.un.pending()) floor = @min(floor, v.un.start);
            const vh = v.vm.holdFrom();
            if (vh < v.total) floor = @min(floor, v.map[@intCast(vh & (v.map.len - 1))].from);
        }
        return floor;
    }

    /// Forgets the extents before the first position that can still change.
    fn release(r: *Redactor) void {
        const from = @min(r.m.holdFrom(), r.viewFloor());
        var drop: usize = 0;
        while (drop < r.n_ext) : (drop += 1) {
            const e = &r.extents[drop];
            if (e.at + e.len > from) {
                if (e.at < from) {
                    const cut: u32 = @intCast(from - e.at);
                    e.at += cut;
                    e.off += cut;
                    e.len -= cut;
                }
                break;
            }
        }
        if (drop > 0) {
            std.mem.copyForwards(Extent, r.extents[0 .. r.n_ext - drop], r.extents[drop..r.n_ext]);
            r.n_ext -= drop;
        }
    }

    /// The bytes that can be forwarded now. They stay valid until `consume`.
    pub fn ready(r: *const Redactor) []const u8 {
        if (r.finished or r.n_ext == 0) return r.buf[0..r.len];
        return r.buf[0..r.extents[0].off];
    }

    /// Says that the first `n` bytes of `ready` were forwarded.
    pub fn consume(r: *Redactor, n: usize) void {
        std.debug.assert(n <= r.ready().len);
        const held = r.len - n;
        std.mem.copyForwards(u8, r.buf[0..held], r.buf[n..r.len]);
        // What is still held may be part of a value: the copy it left behind is wiped. The rest
        // of what was vacated held bytes that were forwarded, and needs no wiping.
        std.crypto.secureZero(u8, r.buf[@max(held, n)..r.len]);
        r.len = held;
        for (r.extents[0..r.n_ext]) |*e| e.off -= @intCast(n);
    }

    /// Where the content byte at `at` lies in `buf`, when it is still held.
    fn locate(r: *Redactor, at: u64) ?*u8 {
        var i = r.n_ext;
        while (i > 0) {
            i -= 1;
            const e = r.extents[i];
            if (at >= e.at and at < e.at + e.len) return &r.buf[e.off + @as(usize, @intCast(at - e.at))];
        }
        return null;
    }

    // What the matcher calls.

    pub fn mask(r: *Redactor, at: u64, form: u32, offset: u32, len: u32) void {
        const f = &r.set.forms[form];
        for (0..len) |i| {
            // A byte the matcher names is always held: `holdFrom` said so before it was let go.
            const p = r.locate(at + i) orelse {
                r.lost = true;
                continue;
            };
            p.* = f.mask[offset + i];
        }
        const public = r.set.publicBefore(form, offset, at, r);
        r.removals.note(f.secret, f.kind, at - public, len + public);
    }

    pub fn lead(r: *Redactor, at: u64, form: u32) void {
        const p = r.locate(at) orelse return;
        if (forms.fixLead(&r.set.forms[form], p.*)) |c| p.* = c;
    }

    pub fn trail(r: *Redactor, at: u64, form: u32) void {
        const p = r.locate(at) orelse return;
        if (forms.fixTrail(&r.set.forms[form], p.*)) |c| p.* = c;
    }

    /// What the view's search calls. A match with no byte from an escape is the value as it is,
    /// which `m` replaces; one with such a byte is written `*` over the content it came from,
    /// line breaks left where they are.
    const ViewSink = struct {
        r: *Redactor,
        v: *View,

        pub fn mask(s: *ViewSink, at: u64, form: u32, offset: u32, len: u32) void {
            _ = offset;
            const r = s.r;
            const map = s.v.map;
            const m = map.len - 1;
            var any = false;
            var i = at;
            while (i < at + len) : (i += 1) {
                if (map[@intCast(i & m)].escaped) any = true;
            }
            if (!any) return;
            const from = map[@intCast(at & m)].from;
            const to = map[@intCast((at + len - 1) & m)].to;
            var c = from;
            while (c < to) : (c += 1) {
                // Held: `viewFloor` kept every byte from the first the view could still name.
                const p = r.locate(c) orelse continue;
                if (p.* != '\r' and p.* != '\n') p.* = '*';
            }
            r.removals.note(r.set.forms[form].secret, .escaped, from, @intCast(to - from));
        }
        pub fn lead(_: *ViewSink, _: u64, _: u32) void {}
        pub fn trail(_: *ViewSink, _: u64, _: u32) void {}
    };
};

/// Searches bytes that are read and not forwarded themselves.
pub const Detector = struct {
    set: *const Set,
    m: match.Matcher,
    found: Removals = .{},

    pub fn init(gpa: std.mem.Allocator, set: *const Set) error{OutOfMemory}!Detector {
        const verifiers = try gpa.alloc(match.Verifier, set.forms.len);
        return .{ .set = set, .m = match.Matcher.init(set, verifiers) };
    }

    pub fn deinit(d: *Detector, gpa: std.mem.Allocator) void {
        gpa.free(d.m.verifiers);
        d.* = undefined;
    }

    pub fn reset(d: *Detector) void {
        d.m = match.Matcher.init(d.set, d.m.verifiers);
        d.found = .{};
    }

    pub fn feed(d: *Detector, bytes: []const u8) void {
        d.m.feed(bytes, d);
    }

    /// Whether what was read so far ends with what could be the start of a match.
    pub fn pending(d: *const Detector) bool {
        return d.m.pending();
    }

    pub fn mask(d: *Detector, at: u64, form: u32, offset: u32, len: u32) void {
        _ = offset;
        const f = &d.set.forms[form];
        d.found.note(f.secret, f.kind, at, len);
    }
    pub fn lead(_: *Detector, _: u64, _: u32) void {}
    pub fn trail(_: *Detector, _: u64, _: u32) void {}
};

/// Replaces every match in `text` in place, as one piece: a reply's headers, read whole.
pub fn redactWhole(gpa: std.mem.Allocator, set: *const Set, text: []u8, removals: *Removals) error{OutOfMemory}!void {
    const verifiers = try gpa.alloc(match.Verifier, set.forms.len);
    defer gpa.free(verifiers);
    const original = try gpa.dupe(u8, text);
    defer {
        std.crypto.secureZero(u8, original);
        gpa.free(original);
    }
    var m = match.Matcher.init(set, verifiers);
    var sink: InPlace = .{ .set = set, .text = text, .removals = removals };
    m.feed(original, &sink);
}

const InPlace = struct {
    set: *const Set,
    text: []u8,
    removals: *Removals,

    pub fn mask(p: *InPlace, at: u64, form: u32, offset: u32, len: u32) void {
        const f = &p.set.forms[form];
        @memcpy(p.text[@intCast(at)..][0..len], f.mask[offset..][0..len]);
        const public = p.set.publicBefore(form, offset, at, p);
        p.removals.note(f.secret, f.kind, at - public, len + public);
    }
    pub fn byteAt(p: *const InPlace, q: u64) ?u8 {
        return if (q < p.text.len) p.text[@intCast(q)] else null;
    }
    pub fn lead(p: *InPlace, at: u64, form: u32) void {
        if (forms.fixLead(&p.set.forms[form], p.text[@intCast(at)])) |c| p.text[@intCast(at)] = c;
    }
    pub fn trail(p: *InPlace, at: u64, form: u32) void {
        if (forms.fixTrail(&p.set.forms[form], p.text[@intCast(at)])) |c| p.text[@intCast(at)] = c;
    }
};

const testing = std.testing;

/// Sends `wire` through a redactor in pieces. `is_content[i]` says whether byte `i` is content.
/// Returns what came out, and checks that nothing is forwarded while a match could cover it.
fn through(set: *const Set, wire: []const u8, is_content: []const bool, rnd: std.Random, max_piece: usize, out: *std.ArrayList(u8), removals: ?*Removals) !void {
    var r = try Redactor.init(testing.allocator, set, 64);
    defer r.deinit(testing.allocator);
    out.clearRetainingCapacity();
    var at: usize = 0;
    while (at < wire.len) {
        // A piece of bytes of one kind.
        var n: usize = 1;
        const limit = @min(wire.len - at, 1 + rnd.uintLessThan(usize, @min(max_piece, 64)));
        while (n < limit and is_content[at + n] == is_content[at]) n += 1;
        if (is_content[at]) try r.content(wire[at..][0..n]) else try r.framing(wire[at..][0..n]);
        at += n;
        if (rnd.boolean()) {
            const ready = r.ready();
            const take = if (ready.len == 0) 0 else rnd.uintAtMost(usize, ready.len);
            try out.appendSlice(testing.allocator, ready[0..take]);
            r.consume(take);
        }
    }
    r.finish();
    try out.appendSlice(testing.allocator, r.ready());
    r.consume(r.ready().len);
    if (removals) |dst| dst.* = r.removals;
}

test "a value cut by chunk framing is replaced, and the framing stays where it was" {
    const value = "sk-ant-" ++ "api03-abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP";
    const mask_ = comptime blk: {
        var m: [value.len]u8 = @splat('#');
        @memcpy(m[0..13], value[0..13]);
        break :blk m;
    };
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var prng = std.Random.DefaultPrng.init(21);
    const rnd = prng.random();
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);

        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(testing.allocator);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(testing.allocator);
        var kinds: std.ArrayList(bool) = .empty;
        defer kinds.deinit(testing.allocator);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);

        const body = "{\"token\":\"" ++ value ++ "\",\"n\":1}";
        const clean = "{\"token\":\"" ++ mask_ ++ "\",\"n\":1}";
        for (0..300) |_| {
            wire.clearRetainingCapacity();
            want.clearRetainingCapacity();
            kinds.clearRetainingCapacity();
            // The body in chunks of 1 to 9 bytes, each with its size line and its ending.
            var at: usize = 0;
            while (at < body.len) {
                const n = @min(body.len - at, 1 + rnd.uintLessThan(usize, 9));
                var line: [8]u8 = undefined;
                const head = std.fmt.bufPrint(&line, "{x}\r\n", .{n}) catch unreachable;
                try wire.appendSlice(testing.allocator, head);
                try want.appendSlice(testing.allocator, head);
                try kinds.appendNTimes(testing.allocator, false, head.len);
                try wire.appendSlice(testing.allocator, body[at..][0..n]);
                try want.appendSlice(testing.allocator, clean[at..][0..n]);
                try kinds.appendNTimes(testing.allocator, true, n);
                try wire.appendSlice(testing.allocator, "\r\n");
                try want.appendSlice(testing.allocator, "\r\n");
                try kinds.appendNTimes(testing.allocator, false, 2);
                at += n;
            }
            try wire.appendSlice(testing.allocator, "0\r\n\r\n");
            try want.appendSlice(testing.allocator, "0\r\n\r\n");
            try kinds.appendNTimes(testing.allocator, false, 5);

            var removals: Removals = .{};
            try through(&set, wire.items, kinds.items, rnd, 40, &out, &removals);
            try testing.expectEqualStrings(want.items, out.items);
            try testing.expectEqual(@as(u64, 1), removals.count());
            try testing.expectEqual(@as(u64, 10), removals.list[0].at);
            try testing.expectEqual(@as(u32, value.len), removals.list[0].len);
        }
    }
}

test "a reply with no value in it comes out byte for byte" {
    const value = "ghp" ++ "_0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R";
    const mask_: [value.len]u8 = @splat('x');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var prng = std.Random.DefaultPrng.init(22);
    const rnd = prng.random();
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var wire: [3000]u8 = undefined;
        var kinds: [3000]bool = undefined;
        for (0..200) |_| {
            // Bytes from the value's own alphabet, so partial matches start all the time.
            for (&wire) |*b| b.* = value[rnd.uintLessThan(usize, value.len)];
            for (&kinds) |*k| k.* = rnd.uintLessThan(u8, 8) != 0;
            var removals: Removals = .{};
            try through(&set, &wire, &kinds, rnd, 64, &out, &removals);
            try testing.expectEqualSlices(u8, &wire, out.items);
            try testing.expectEqual(@as(u64, 0), removals.count());
        }
    }
}

test "nothing of a value is forwarded before the whole of it was seen" {
    const value = "0123456789abcdefghijklmnopqrstuvwxyz";
    const mask_: [value.len]u8 = @splat('-');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try Set.init(testing.allocator, &secrets, .{ .mode = mode });
        defer set.deinit(testing.allocator);
        var r = try Redactor.init(testing.allocator, &set, 64);
        defer r.deinit(testing.allocator);
        try r.content("head ");
        // The value one byte at a time: at no moment do the bytes ready to go hold 12 of its
        // bytes in a row, or in `whole` any of it.
        var seen: std.ArrayList(u8) = .empty;
        defer seen.deinit(testing.allocator);
        for (value) |b| {
            try r.content(&.{b});
            try seen.appendSlice(testing.allocator, r.ready());
            r.consume(r.ready().len);
            var i: usize = 0;
            while (i + 12 <= value.len) : (i += 1) {
                try testing.expect(std.mem.find(u8, seen.items, value[i..][0..12]) == null);
            }
        }
        try r.content(" tail");
        r.finish();
        try seen.appendSlice(testing.allocator, r.ready());
        try testing.expectEqualStrings("head " ++ mask_ ++ " tail", seen.items);
    }
}

test "headers read whole: a value in a header is replaced in place" {
    const value = "ghp" ++ "_0a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R";
    const mask_: [value.len]u8 = @splat('x');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .runs });
    defer set.deinit(testing.allocator);
    var head = ("HTTP/1.1 200 OK\r\nx-echo-token: " ++ value ++ "\r\ncontent-length: 2\r\n\r\n").*;
    var removals: Removals = .{};
    try redactWhole(testing.allocator, &set, &head, &removals);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nx-echo-token: " ++ mask_ ++ "\r\ncontent-length: 2\r\n\r\n", &head);
    try testing.expectEqual(@as(u64, 1), removals.count());
}

test "framing made to hold content back without end is refused" {
    const value = "0123456789abcdefghijklmnopqrstuvwxyz";
    const mask_: [value.len]u8 = @splat('-');
    const secrets = [_]match.SecretIn{.{ .value = value, .mask = &mask_ }};
    var set = try Set.init(testing.allocator, &secrets, .{ .mode = .whole });
    defer set.deinit(testing.allocator);
    var r = try Redactor.init(testing.allocator, &set, 16);
    defer r.deinit(testing.allocator);
    // The start of the value keeps everything after it held; framing then piles up.
    try r.content(value[0..20]);
    var failed = false;
    for (0..10_000) |_| {
        r.framing("1;padding-padding-padding-padding\r\n") catch {
            failed = true;
            break;
        };
    }
    try testing.expect(failed);
}
