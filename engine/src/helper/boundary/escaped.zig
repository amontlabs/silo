//! What a reader of the text gets, searched as well as the bytes as they are (`secret-values`).
//!
//! A host that sends back what it was sent often writes it in another form: the URL it was sent,
//! percent-encoded, in a redirect (the swap itself percent-encodes a value in a query or a path);
//! a string in JSON with `/` written `\/` or `+` written `+`; an attribute in HTML with
//! `&#x2F;`; a long line of an event stream cut into several `data:` lines. Each writer picks
//! which bytes it escapes, so no list of forms covers them all. The program decodes them all the
//! same way. So the search also runs over a view of the text where each escape is replaced by the
//! byte it stands for:
//!
//! - `%XX` in either case, and `%25XX` (a URL encoded twice);
//! - JSON's `\/`, `\\`, `\"`, `\'`, `\b`, `\f`, `\t`, `\uXXXX`, and `\xXX`;
//! - HTML's `&amp;`, `&quot;`, `&apos;`, `&lt;`, `&gt;`, `&#NN;` and `&#xHH;`;
//! - with `lines`: line breaks, as they are or as `\n` and `\r`, and the `data:` that starts an
//!   event stream's next line, are dropped.
//!
//! A program often reads twice: JSON in a URL's query (an OAuth `state`), a JSON document held in
//! a string of another, a percent-encoded URL in JSON or HTML. So a second view is searched too,
//! with `nest`: an escape whose byte starts another escape (`%`, `\`, `&`) is read again with the
//! bytes of the first view after it. It is a second view and not the only one: a value with
//! `\n` or `%2F` in it, written once, reads back whole in the first view only. HTML references
//! are read as the HTML standard reads them: any number of digits, `;` optional after a number,
//! and the standard's names for ASCII punctuation (`&sol;`, `&plus;`, `&equals;` and others).
//! Zero bytes are dropped, so text in UTF-16 or UTF-32 reads as its ASCII.
//!
//! `+` is not read as a space: base64 values hold `+`. A value with a space is searched with its
//! spaces written `+` as one more form (`forms.zig`).
//!
//! Each byte of the view knows the bytes of the text it came from, and whether it came from an
//! escape or follows a dropped line break. A match with no such byte is the value as it is, which
//! the search of the bytes as they are already handles.

const std = @import("std");
const match = @import("match.zig");
const redact = @import("redact.zig");
const forms = @import("forms.zig");

const unescape = @import("unescape.zig");
pub const Options = unescape.Options;
pub const Unescaper = unescape.Unescaper;

/// Which bytes of the last `ring_bits` of the view came from an escape. A form is at most
/// `forms.value_max` bytes of value written in base64, under 5,500 bytes.
const ring_bits = 8192;

/// Searches the view of text that arrives in pieces, and is never changed: a reply that streams.
pub const Detector = struct {
    un: Unescaper,
    det: redact.Detector,
    escapes: std.StaticBitSet(ring_bits) = .empty,
    /// Bytes of the view so far.
    pos: u64 = 0,
    batch: [1024]u8 = undefined,
    batch_len: usize = 0,
    /// A match that holds at least one byte from an escape: the value reached the program in
    /// another form than as it is.
    found_escaped: bool = false,
    found_any: bool = false,

    pub fn init(gpa: std.mem.Allocator, set: *const match.Set, opts: Options) error{OutOfMemory}!Detector {
        return .{ .un = .{ .opts = opts }, .det = try redact.Detector.init(gpa, set) };
    }

    pub fn deinit(d: *Detector, gpa: std.mem.Allocator) void {
        std.crypto.secureZero(u8, &d.batch);
        d.det.deinit(gpa);
    }

    pub fn feed(d: *Detector, bytes: []const u8) void {
        d.un.feed(bytes, d);
        d.flush();
    }

    pub fn finish(d: *Detector) void {
        d.un.finish(d);
        d.flush();
    }

    /// Whether the end of what was given could be the start of a match, in the view or in an
    /// escape not yet whole.
    pub fn pending(d: *const Detector) bool {
        return d.un.pending() or d.det.pending();
    }

    /// Whether anything was found in the view, the value as it is included.
    pub fn foundAny(d: *const Detector) bool {
        return d.found_any;
    }

    pub fn view(d: *Detector, b: u8, from: u64, to: u64, escaped: bool) void {
        _ = from;
        _ = to;
        d.escapes.setValue(@intCast((d.pos + d.batch_len) % ring_bits), escaped);
        d.batch[d.batch_len] = b;
        d.batch_len += 1;
        if (d.batch_len == d.batch.len) d.flush();
    }

    /// Bytes of the view that came from no escape, the first after a dropped byte or not.
    pub fn viewRun(d: *Detector, run: []const u8, from: u64, dropped: bool) void {
        _ = from;
        var rest = run;
        var first = dropped;
        while (rest.len > 0) {
            const n = @min(rest.len, d.batch.len - d.batch_len);
            const p: usize = @intCast((d.pos + d.batch_len) % ring_bits);
            if (p + n <= ring_bits) {
                d.escapes.setRangeValue(.{ .start = p, .end = p + n }, false);
            } else {
                d.escapes.setRangeValue(.{ .start = p, .end = ring_bits }, false);
                d.escapes.setRangeValue(.{ .start = 0, .end = p + n - ring_bits }, false);
            }
            if (first) d.escapes.set(p);
            first = false;
            @memcpy(d.batch[d.batch_len..][0..n], rest[0..n]);
            d.batch_len += n;
            rest = rest[n..];
            if (d.batch_len == d.batch.len) d.flush();
        }
    }

    fn flush(d: *Detector) void {
        if (d.batch_len == 0) return;
        d.det.feed(d.batch[0..d.batch_len]);
        d.pos += d.batch_len;
        std.crypto.secureZero(u8, d.batch[0..d.batch_len]);
        d.batch_len = 0;
        if (d.det.found.count() > 0) d.found_any = true;
        if (d.det.found.more > 0) d.found_escaped = true;
        for (d.det.found.slice()) |r| {
            if (d.spanEscaped(r.at, r.len)) d.found_escaped = true;
        }
        // Checked: forgotten, so a reply that holds the value as it is many times is not taken
        // for one that holds more than the list can say.
        d.det.found = .{};
    }

    fn spanEscaped(d: *const Detector, at: u64, len: u32) bool {
        // Too far back to tell: counted as escaped, which cuts rather than lets go.
        if (d.pos - at > ring_bits) return true;
        var i: u64 = at;
        while (i < at + len) : (i += 1) {
            if (d.escapes.isSet(@intCast(i % ring_bits))) return true;
        }
        return false;
    }
};

/// Replaces, in `text`, every match of the view that holds a byte from an escape: the bytes of
/// the text it came from are written `*`, line breaks left where they are. The value as it is is
/// left to `redact.redactWhole`, which runs after.
pub fn redactWhole(gpa: std.mem.Allocator, set: *const match.Set, text: []u8, removals: *redact.Removals, opts: Options) error{OutOfMemory}!void {
    var v: View = .{ .gpa = gpa };
    defer v.deinit();
    var un: Unescaper = .{ .opts = opts };
    un.feed(text, &v);
    un.finish(&v);
    if (v.failed) return error.OutOfMemory;
    // Nothing escaped in the text: the view is the text, and the plain search covers it.
    if (std.mem.findScalar(bool, v.escaped.items, true) == null) return;
    const verifiers = try gpa.alloc(match.Verifier, set.forms.len);
    defer gpa.free(verifiers);
    var m = match.Matcher.init(set, verifiers);
    var sink: InPlace = .{ .set = set, .gpa = gpa };
    defer sink.regions.deinit(gpa);
    m.feed(v.bytes.items, &sink);
    if (sink.failed) return error.OutOfMemory;
    // A region of overlapping matches is one value: written `*` whole when any byte of it came
    // from an escape, or left whole to the plain search when none did.
    for (sink.regions.items) |reg| {
        const span = v.escaped.items[@intCast(reg.at)..@intCast(reg.end)];
        if (std.mem.findScalar(bool, span, true) == null) continue;
        const from = v.from.items[@intCast(reg.at)];
        const to = v.to.items[@intCast(reg.end - 1)];
        for (text[from..to]) |*c| {
            if (c.* != '\r' and c.* != '\n') c.* = '*';
        }
        removals.noteEscaped(reg.secret, from, to - from);
    }
}

const View = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    from: std.ArrayList(u32) = .empty,
    to: std.ArrayList(u32) = .empty,
    escaped: std.ArrayList(bool) = .empty,
    failed: bool = false,

    pub fn view(v: *View, b: u8, from: u64, to: u64, escaped: bool) void {
        v.bytes.append(v.gpa, b) catch {
            v.failed = true;
            return;
        };
        v.from.append(v.gpa, @intCast(from)) catch {
            v.failed = true;
        };
        v.to.append(v.gpa, @intCast(to)) catch {
            v.failed = true;
        };
        v.escaped.append(v.gpa, escaped) catch {
            v.failed = true;
        };
    }

    fn deinit(v: *View) void {
        std.crypto.secureZero(u8, v.bytes.items);
        v.bytes.deinit(v.gpa);
        v.from.deinit(v.gpa);
        v.to.deinit(v.gpa);
        v.escaped.deinit(v.gpa);
    }
};

const InPlace = struct {
    set: *const match.Set,
    gpa: std.mem.Allocator,
    regions: std.ArrayList(Region) = .empty,
    failed: bool = false,

    const Region = struct { secret: u32, at: u64, end: u64 };

    pub fn mask(p: *InPlace, at: u64, form: u32, offset: u32, len: u32) void {
        _ = offset;
        const secret = p.set.forms[form].secret;
        const end = at + len;
        if (p.regions.items.len > 0) {
            const last = &p.regions.items[p.regions.items.len - 1];
            if (last.secret == secret and at <= last.end and end >= last.at) {
                last.at = @min(last.at, at);
                last.end = @max(last.end, end);
                return;
            }
        }
        p.regions.append(p.gpa, .{ .secret = secret, .at = at, .end = end }) catch {
            p.failed = true;
        };
    }
    pub fn lead(_: *InPlace, _: u64, _: u32) void {}
    pub fn trail(_: *InPlace, _: u64, _: u32) void {}
};

/// The three searches of text held whole, in the order that keeps it readable: the two views
/// first, so an escaped value is written `*` whole, then the bytes as they are.
pub fn redactAll(gpa: std.mem.Allocator, set: *const match.Set, text: []u8, removals: *redact.Removals, opts: Options) error{OutOfMemory}!void {
    var one = opts;
    one.nest = false;
    try redactWhole(gpa, set, text, removals, one);
    var two = opts;
    two.nest = true;
    try redactWhole(gpa, set, text, removals, two);
    var hex = opts;
    hex.hex = true;
    try redactWhole(gpa, set, text, removals, hex);
    hex.hex_odd = true;
    try redactWhole(gpa, set, text, removals, hex);
    try redact.redactWhole(gpa, set, text, removals);
}

const testing = std.testing;

const b64_value = "q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=";

fn removedIn(text: []const u8, mode: match.Mode, opts: Options) !struct { out: []u8, count: u64 } {
    const mask: [b64_value.len]u8 = @splat('*');
    var set = try match.Set.init(testing.allocator, &.{.{ .value = b64_value, .mask = &mask }}, .{ .mode = mode });
    defer set.deinit(testing.allocator);
    const copy = try testing.allocator.dupe(u8, text);
    var removals: redact.Removals = .{};
    try redactAll(testing.allocator, &set, copy, &removals, opts);
    return .{ .out = copy, .count = removals.count() };
}

test "every encoding of the value a reader decodes is removed, in both modes" {
    const cases = [_][]const u8{
        // The swap's own percent-encoding, and others' choices of it.
        "Location: /v2?key=q7Yb%2F3kZ%2BRf0aN2u%2FVx8%2BLp1Hc4e%2FWm6%2BJt9Gs5Q0dE%3D",
        "Location: /v2?key=q7Yb%2f3kZ%2bRf0aN2u%2fVx8%2bLp1Hc4e%2fWm6%2bJt9Gs5Q0dE%3d",
        "next=q7Yb%252F3kZ%252BRf0aN2u%252FVx8%252BLp1Hc4e%252FWm6%252BJt9Gs5Q0dE%253D",
        "/q7Yb/3kZ%2BRf0aN2u/Vx8%2BLp1Hc4e/Wm6%2BJt9Gs5Q0dE%3D",
        // JSON writers.
        "{\"k\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}",
        "{\"k\":\"q7Yb/3kZ\\u002BRf0aN2u/Vx8\\u002BLp1Hc4e/Wm6\\u002BJt9Gs5Q0dE=\"}",
        "{\"k\":\"q7Yb\\u002f3kZ\\u002bRf0aN2u\\u002fVx8\\u002bLp1Hc4e\\u002fWm6\\u002bJt9Gs5Q0dE\\u003d\"}",
        "var k = 'q7Yb\\x2F3kZ\\x2BRf0aN2u\\x2FVx8\\x2BLp1Hc4e\\x2FWm6\\x2BJt9Gs5Q0dE\\x3D';",
        // HTML.
        "<a href=\"/x?k=q7Yb&#x2F;3kZ&#43;Rf0aN2u&#x2f;Vx8&#43;Lp1Hc4e&#47;Wm6&#43;Jt9Gs5Q0dE&#61;\">",
        // An event stream that cut the line.
        "data: {\"k\":\"q7Yb/3kZ+Rf0aN2u/V\ndata: x8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=\"}\n\n",
        "data: {\"k\":\"q7Yb/3kZ+Rf0aN2u/V\r\ndata:x8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=\"}\r\n\r\n",
    };
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        for (cases) |text| {
            const r = try removedIn(text, mode, .{});
            defer testing.allocator.free(r.out);
            try testing.expect(r.count > 0);
            // Nothing of the value is left for a reader: decoded again, no run of 12 remains.
            var dec: Collect = .{};
            defer dec.out.deinit(testing.allocator);
            var un: Unescaper = .{ .opts = .{} };
            un.feed(r.out, &dec);
            un.finish(&dec);
            for (0..b64_value.len - 11) |i| {
                try testing.expect(std.mem.find(u8, dec.out.items, b64_value[i..][0..12]) == null);
            }
        }
    }
}

test "JSON stays JSON: an escaped value is written `*` whole, escapes included" {
    const r = try removedIn("{\"k\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}", .runs, .{});
    defer testing.allocator.free(r.out);
    const parsed = try std.json.parseFromSlice(struct { k: []const u8 }, testing.allocator, r.out, .{});
    defer parsed.deinit();
    for (parsed.value.k) |c| try testing.expectEqual(@as(u8, '*'), c);
}

test "text with no escape is left to the plain search, and a head keeps its lines" {
    const r = try removedIn("X-A: q7Yb/3kZ+Rf0aN2u/Vx8+L\r\nX-B: p1Hc4e/Wm6+Jt9Gs5Q0dE=\r\n", .whole, .{ .lines = false });
    defer testing.allocator.free(r.out);
    // Split over two header lines, the whole value is no longer one string a reader gets.
    try testing.expectEqual(@as(u64, 0), r.count);
    const clean = try removedIn("{\"k\":\"nothing\\/to\\u0020see %41%42\"}", .whole, .{});
    defer testing.allocator.free(clean.out);
    try testing.expectEqual(@as(u64, 0), clean.count);
}

test "the streaming view finds an escaped value in pieces of any size, and holds while it could" {
    const mask: [b64_value.len]u8 = @splat('*');
    var set = try match.Set.init(testing.allocator, &.{.{ .value = b64_value, .mask = &mask }}, .{ .mode = .whole });
    defer set.deinit(testing.allocator);
    const text = "{\"k\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}";
    var prng = std.Random.DefaultPrng.init(5);
    for (0..200) |_| {
        var d = try Detector.init(testing.allocator, &set, .{});
        defer d.deinit(testing.allocator);
        var at: usize = 0;
        while (at < text.len) {
            const n = @min(text.len - at, 1 + prng.random().uintLessThan(usize, 9));
            d.feed(text[at..][0..n]);
            at += n;
            if (at > 7 and at < 60 and !d.found_escaped) try testing.expect(d.pending());
        }
        d.finish();
        try testing.expect(d.found_escaped);
    }
    // The value as it is: found, and not counted as escaped.
    var d = try Detector.init(testing.allocator, &set, .{});
    defer d.deinit(testing.allocator);
    d.feed("{\"k\":\"" ++ b64_value ++ "\"}");
    d.finish();
    try testing.expect(d.foundAny() and !d.found_escaped);
}

const Collect = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,
    pub fn view(c: *Collect, b: u8, _: u64, _: u64, _: bool) void {
        c.out.append(testing.allocator, b) catch |err| switch (err) {
            error.OutOfMemory => c.failed = true,
        };
    }
};
