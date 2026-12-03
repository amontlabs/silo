//! Wave 3D's in-process reproducers, on a copy of the prototype with the patch series applied
//! (`build.zig`). Each states what must hold; the end-to-end script `wave3d_e2e.py` shows the
//! same faults failing on the prototype as it is. No value here is real.

const std = @import("std");
const proto = @import("../boundary.zig");
const guard = proto.guard;
const decode = proto.decode;
const match = proto.match;
const redact = proto.redact;
const unescape = proto.unescape;

const testing = std.testing;
const gpa = testing.allocator;

extern fn silo_bench_compress(kind: c_int, in: [*]const u8, in_len: usize, out: [*]u8, out_cap: usize, flush_every: usize) usize;

fn compress(kind: c_int, plain: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, plain.len + plain.len / 2 + 4096);
    defer gpa.free(out);
    const n = silo_bench_compress(kind, plain.ptr, plain.len, out.ptr, out.len, 0);
    if (n == 0) return error.CompressFailed;
    return gpa.dupe(u8, out[0..n]);
}

fn firstRun(bytes: []const u8, needle: []const u8, w: usize) ?usize {
    var i: usize = 0;
    while (i + w <= needle.len) : (i += 1) {
        if (std.mem.find(u8, bytes, needle[i..][0..w])) |at| return at;
    }
    return null;
}

const Null = struct {
    pub fn plain(_: *Null, _: []const u8) void {}
};

const value = "echo_" ++ "9fK2mQ7xT4vB8nL1pW6zR3yH5jD0sGcE+a/U=A";

fn relay(set: *const match.Set, coding: decode.Coding, coded: []const u8, piece: usize, forwarded: *std.ArrayList(u8)) !guard.Cut {
    var r = try guard.Relay.init(gpa, set, coding, 1 << 30, 1 << 20);
    defer r.deinit(gpa);
    var sink: Null = .{};
    var at: usize = 0;
    while (at < coded.len) {
        const n = @min(piece, coded.len - at);
        try r.take(gpa, coded[at..][0..n], true, &sink);
        at += n;
        switch (r.decide(at == coded.len)) {
            .send => |k| {
                try forwarded.appendSlice(gpa, r.heldBytes()[0..k]);
                r.sent(k);
            },
            .cut => |why| return why,
            .held_too_much => return error.HeldTooMuch,
        }
    }
    return .none;
}

fn echoBody() ![]u8 {
    var prng = std.Random.DefaultPrng.init(31);
    var noise: [24 * 1024]u8 = undefined;
    prng.random().bytes(&noise);
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(gpa, "{\"token\":\"" ++ value ++ "\",\"blob\":\"");
    for (0..3) |_| try body.appendSlice(gpa, &noise);
    try body.appendSlice(gpa, "\"}\n");
    return body.toOwnedSlice(gpa);
}

test "a zstd frame cut short inside its last block is cut, and none of that block goes" {
    const mask: [value.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .runs });
    defer set.deinit(gpa);
    const body = try echoBody();
    defer gpa.free(body);
    const coded = try compress(4, body);
    defer gpa.free(coded);
    // The literals hold the value as it is: the program reads it in the bytes it gets.
    try testing.expect(std.mem.find(u8, coded, value) != null);
    for ([_]usize{ 16384, 4096, 777, 1 }) |piece| {
        for ([_]usize{ 1, 100, 2000 }) |short| {
            var forwarded: std.ArrayList(u8) = .empty;
            defer forwarded.deinit(gpa);
            const cut = try relay(&set, .zstd, coded[0 .. coded.len - short], piece, &forwarded);
            try testing.expect(cut != .none);
            try testing.expectEqual(@as(?usize, null), firstRun(forwarded.items, value, 12));
        }
    }
}

test "the value in bytes a decoder steps over is found: a zstd skippable frame, a gzip name" {
    const mask: [value.len]u8 = @splat('*');
    var set = try match.Set.init(gpa, &.{.{ .value = value, .mask = &mask }}, .{ .mode = .whole });
    defer set.deinit(gpa);
    var clean_list: std.ArrayList(u8) = .empty;
    defer clean_list.deinit(gpa);
    for (0..20) |_| try clean_list.appendSlice(gpa, "{\"ok\":true,\"items\":[1,2,3]}\n");
    const clean = clean_list.items;
    const z = try compress(4, clean);
    defer gpa.free(z);
    const g = try compress(1, clean);
    defer gpa.free(g);
    // A skippable frame (RFC 8878, 3.1.2) before a clean frame.
    var skip: std.ArrayList(u8) = .empty;
    defer skip.deinit(gpa);
    try skip.appendSlice(gpa, "\x50\x2a\x4d\x18");
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, value.len + 6, .little);
    try skip.appendSlice(gpa, &len);
    try skip.appendSlice(gpa, "token=" ++ value);
    try skip.appendSlice(gpa, z);
    // A gzip member with FNAME (RFC 1952, 2.3.1): the flag, then the name and a zero after the
    // ten bytes of the header.
    var named: std.ArrayList(u8) = .empty;
    defer named.deinit(gpa);
    try named.appendSlice(gpa, g[0..10]);
    named.items[3] |= 0x08;
    try named.appendSlice(gpa, "export-" ++ value ++ ".json\x00");
    try named.appendSlice(gpa, g[10..]);
    const cases = [_]struct { decode.Coding, []const u8 }{ .{ .zstd, skip.items }, .{ .gzip, named.items } };
    for (cases) |case| {
        for ([_]usize{ 16384, 64, 1 }) |piece| {
            var forwarded: std.ArrayList(u8) = .empty;
            defer forwarded.deinit(gpa);
            try testing.expectEqual(guard.Cut.value_found, try relay(&set, case[0], case[1], piece, &forwarded));
            try testing.expectEqual(@as(?usize, null), firstRun(forwarded.items, value, 12));
        }
        // The same replies with no value pass whole.
    }
    for ([_]struct { decode.Coding, []const u8 }{ .{ .zstd, z }, .{ .gzip, g } }) |case| {
        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(gpa);
        try testing.expectEqual(guard.Cut.none, try relay(&set, case[0], case[1], 777, &forwarded));
        try testing.expectEqualSlices(u8, case[1], forwarded.items);
    }
}

const View = struct {
    out: std.ArrayList(u8) = .empty,
    failed: bool = false,
    pub fn view(v: *View, b: u8, _: u64, _: u64, _: bool) void {
        v.out.append(gpa, b) catch {
            v.failed = true;
        };
    }
};

test "the streaming redactor replaces an escaped value, framing between any two bytes, in both modes" {
    const b64 = "q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=";
    const texts = [_][]const u8{
        "{\"k\":\"q7Yb\\/3kZ+Rf0aN2u\\/Vx8+Lp1Hc4e\\/Wm6+Jt9Gs5Q0dE=\"}",
        "Location: /x?key=q7Yb%2F3kZ%2BRf0aN2u%2FVx8%2BLp1Hc4e%2FWm6%2BJt9Gs5Q0dE%3D&y=1",
        "data: {\"k\":\"q7Yb/3kZ+Rf0aN2u/Vx8+L\ndata: p1Hc4e/Wm6+Jt9Gs5Q0dE=\"}\n\n",
        "<a href=\"?k=q7Yb&#x2F;3kZ&#43;Rf0aN2u&#x2F;Vx8&#43;Lp1Hc4e&#x2F;Wm6&#43;Jt9Gs5Q0dE&#61;\">",
    };
    const mask: [b64.len]u8 = @splat('#');
    var prng = std.Random.DefaultPrng.init(77);
    const rnd = prng.random();
    inline for (.{ match.Mode.runs, match.Mode.whole }) |mode| {
        var set = try match.Set.init(gpa, &.{.{ .value = b64, .mask = &mask }}, .{ .mode = mode });
        defer set.deinit(gpa);
        for (texts) |text| {
            for (0..100) |_| {
                var r = try redact.Redactor.init(gpa, &set, 64);
                defer r.deinit(gpa);
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(gpa);
                var content: std.ArrayList(u8) = .empty;
                defer content.deinit(gpa);
                var at: usize = 0;
                while (at < text.len) {
                    const n = @min(text.len - at, 1 + rnd.uintLessThan(usize, 12));
                    // Chunk framing between pieces, which the search steps over.
                    try r.framing("\r\n5\r\n");
                    try r.content(text[at..][0..n]);
                    at += n;
                    const ready = r.ready();
                    try out.appendSlice(gpa, ready);
                    r.consume(ready.len);
                }
                r.finish();
                try out.appendSlice(gpa, r.ready());
                r.consume(r.ready().len);
                try testing.expect(r.removals.count() > 0);
                // The content as the program gets it, framing taken out, read as a reader reads it.
                var i: usize = 0;
                while (i < out.items.len) {
                    if (std.mem.startsWith(u8, out.items[i..], "\r\n5\r\n")) {
                        i += 5;
                        continue;
                    }
                    try content.append(gpa, out.items[i]);
                    i += 1;
                }
                try testing.expectEqual(text.len, content.items.len);
                var v: View = .{};
                defer v.out.deinit(gpa);
                var un: unescape.Unescaper = .{ .opts = .{} };
                un.feed(content.items, &v);
                un.finish(&v);
                try testing.expectEqual(@as(?usize, null), firstRun(v.out.items, b64, 12));
                try testing.expectEqual(@as(?usize, null), firstRun(content.items, b64, 12));
            }
        }
    }
}

test "a reply with no escaped value goes through the streaming redactor unchanged" {
    const b64 = "q7Yb/3kZ+Rf0aN2u/Vx8+Lp1Hc4e/Wm6+Jt9Gs5Q0dE=";
    const mask: [b64.len]u8 = @splat('#');
    var set = try match.Set.init(gpa, &.{.{ .value = b64, .mask = &mask }}, .{ .mode = .whole });
    defer set.deinit(gpa);
    const text = "{\"url\":\"https:\\/\\/example.com\\/a%2Fb?x=%41&y=\\u0042\",\"html\":\"&amp;&#x2F;\"}\ndata: x\ndata: y\n\n";
    var r = try redact.Redactor.init(gpa, &set, 64);
    defer r.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var at: usize = 0;
    while (at < text.len) : (at += 7) {
        try r.content(text[at..@min(text.len, at + 7)]);
        try out.appendSlice(gpa, r.ready());
        r.consume(r.ready().len);
    }
    r.finish();
    try out.appendSlice(gpa, r.ready());
    try testing.expectEqualStrings(text, out.items);
    try testing.expectEqual(@as(u64, 0), r.removals.count());
}
