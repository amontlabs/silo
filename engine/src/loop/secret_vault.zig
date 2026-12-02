//! The real values of secrets, held only in the engine's memory (`secret-values`, `mvp-api`).
//!
//! A value arrives only on the host's `secrets.add` call. The server takes it out of the call
//! before the core sees the call, and keeps it here once the core has accepted the secret. It is
//! never in the core's state, an event, the log, a saved state, the record, a receipt or an
//! export. A value is wiped when its secret is deleted and when the engine stops, and every buffer
//! it passed through is wiped after use.

const std = @import("std");
const engine = @import("engine");

const api = engine.api;
const limits = engine.core.limits;

const Entry = struct {
    used: bool,
    id: api.SecretId,
    len: u16,
    bytes: [api.SecretValue.capacity]u8,
    /// The forms of the value the vault looks for, made once when the value is kept: a text is
    /// read for them without encoding every value again for each text. Written only while the
    /// entry is used, and wiped with the value.
    forms: Forms,
};

pub const Vault = struct {
    gpa: std.mem.Allocator,
    entries: *[limits.secrets]Entry,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Vault {
        const entries = try gpa.create([limits.secrets]Entry);
        for (entries) |*e| {
            e.used = false;
            e.len = 0;
            std.crypto.secureZero(u8, &e.bytes);
        }
        return .{ .gpa = gpa, .entries = entries };
    }

    pub fn deinit(self: *Vault) void {
        for (self.entries) |*e| wipe(e);
        self.gpa.destroy(self.entries);
    }

    fn wipe(e: *Entry) void {
        if (e.used) e.forms.wipe();
        std.crypto.secureZero(u8, &e.bytes);
        e.len = 0;
        e.used = false;
    }

    fn find(self: *const Vault, id: api.SecretId) ?*Entry {
        for (self.entries) |*e| {
            if (e.used and e.id == id) return e;
        }
        return null;
    }

    pub fn has(self: *const Vault, id: api.SecretId) bool {
        return self.find(id) != null;
    }

    /// Keeps `value` for `id`. A value already kept for `id` stays: a repeated `secrets.add`
    /// does nothing twice.
    pub fn put(self: *Vault, id: api.SecretId, bytes: []const u8) error{ Full, TooLong }!void {
        if (bytes.len > api.SecretValue.capacity) return error.TooLong;
        if (self.find(id) != null) return;
        for (self.entries) |*e| {
            if (!e.used) {
                e.used = true;
                e.id = id;
                @memcpy(e.bytes[0..bytes.len], bytes);
                e.len = @intCast(bytes.len);
                e.forms.fill(e.bytes[0..bytes.len]);
                return;
            }
        }
        return error.Full;
    }

    pub fn remove(self: *Vault, id: api.SecretId) void {
        if (self.find(id)) |e| wipe(e);
    }

    /// The value kept for `id`, for the driver that hands it to a computer's boundary. Valid
    /// until the secret is removed.
    pub fn value(self: *const Vault, id: api.SecretId) ?[]const u8 {
        const e = self.find(id) orelse return null;
        return e.bytes[0..e.len];
    }

    pub fn count(self: *const Vault) usize {
        var n: usize = 0;
        for (self.entries) |*e| n += @intFromBool(e.used);
        return n;
    }

    /// Whether any value kept here appears in `text`: as it is, as JSON writes it inside a
    /// string, or in base64, standard or URL-safe, padded or not.
    pub fn appearsIn(self: *const Vault, text: []const u8) bool {
        for (self.entries) |*e| {
            if (!e.used or e.len == 0) continue;
            if (e.forms.foundIn(text)) return true;
        }
        return false;
    }

    /// A copy of `text` with every byte that a form of a value covers replaced. Matches that
    /// overlap, one starting inside another, make one run, replaced by one placeholder: that of
    /// the secret whose match in the run is longest, the first of them on a tie. Matches that
    /// only touch stay two. So no byte of a value is ever left, even of one that starts inside
    /// another's match, and a placeholder already written is never searched again.
    pub fn redact(self: *const Vault, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
        // Only the forms found in `text` are kept, each a copy wiped before it is freed.
        var present: std.ArrayList(Present) = .empty;
        defer {
            for (present.items) |p| {
                std.crypto.secureZero(u8, p.form);
                gpa.free(p.form);
            }
            present.deinit(gpa);
        }
        for (self.entries) |*e| {
            if (!e.used or e.len == 0) continue;
            for (e.forms.slices()) |form| {
                if (form.len == 0 or std.mem.indexOf(u8, text, form) == null) continue;
                const copy = try gpa.dupe(u8, form);
                present.append(gpa, .{ .form = copy, .id = e.id }) catch |err| {
                    std.crypto.secureZero(u8, copy);
                    gpa.free(copy);
                    return err;
                };
            }
        }
        // The size of the copy first, then the copy: a buffer that may hold a value is never
        // grown, which would leave the old one freed and not wiped.
        var size: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (runAt(present.items, text, i)) |run| {
                size += api.placeholder(run.id).slice().len;
                i = run.end;
            } else {
                size += 1;
                i += 1;
            }
        }
        const out = try gpa.alloc(u8, size);
        var o: usize = 0;
        i = 0;
        while (i < text.len) {
            if (runAt(present.items, text, i)) |run| {
                const ph = api.placeholder(run.id);
                const bytes = ph.slice();
                @memcpy(out[o..][0..bytes.len], bytes);
                o += bytes.len;
                i = run.end;
            } else {
                out[o] = text[i];
                o += 1;
                i += 1;
            }
        }
        std.debug.assert(o == size);
        return out;
    }
};

/// A form of a value found in a text, and the secret whose value it is.
const Present = struct { form: []u8, id: api.SecretId };

/// The longest form that starts at `at`, if any.
fn longestAt(present: []const Present, text: []const u8, at: usize) ?Present {
    var best: ?Present = null;
    for (present) |p| {
        if (!std.mem.startsWith(u8, text[at..], p.form)) continue;
        if (best) |b| if (b.form.len >= p.form.len) continue;
        best = p;
    }
    return best;
}

const Run = struct { end: usize, id: api.SecretId };

/// The run of matches that starts at `at`, when a form starts there: it reaches as far as any
/// match that starts inside it, and is named by its longest match.
fn runAt(present: []const Present, text: []const u8, at: usize) ?Run {
    const first = longestAt(present, text, at) orelse return null;
    var end = at + first.form.len;
    var best = first;
    var j = at + 1;
    while (j < end) : (j += 1) {
        const p = longestAt(present, text, j) orelse continue;
        end = @max(end, j + p.form.len);
        if (p.form.len > best.form.len) best = p;
    }
    return .{ .end = end, .id = best.id };
}

/// The forms of one value that are looked for.
/// Every form of one value the vault looks for: as it is, as JSON writes it inside a string, and in
/// base64. Wiped after use.
pub const Forms = struct {
    raw: []const u8,
    json_buf: [api.SecretValue.capacity * 6]u8,
    json_len: usize,
    /// In base64, standard and URL-safe, padded and not: a URL or a token carries a value in
    /// any of them.
    b64_bufs: [b64_codecs.len][std.base64.standard.Encoder.calcSize(api.SecretValue.capacity)]u8,
    b64_lens: [b64_codecs.len]usize,

    const b64_codecs = .{ std.base64.standard, std.base64.standard_no_pad, std.base64.url_safe, std.base64.url_safe_no_pad };

    pub fn fill(f: *Forms, v: []const u8) void {
        f.raw = v;
        var w: std.Io.Writer = .fixed(&f.json_buf);
        std.json.Stringify.encodeJsonStringChars(v, .{}, &w) catch |err| switch (err) {
            // Never: a byte is at most six in JSON, `\u00XX`, and the buffer holds six for each.
            error.WriteFailed => @panic("a value's JSON form is longer than six bytes for each of its own"),
        };
        f.json_len = w.end;
        inline for (b64_codecs, 0..) |codec, i| f.b64_lens[i] = codec.Encoder.encode(&f.b64_bufs[i], v).len;
    }

    pub fn slices(f: *const Forms) [2 + b64_codecs.len][]const u8 {
        var out: [2 + b64_codecs.len][]const u8 = undefined;
        out[0] = f.raw;
        out[1] = f.json_buf[0..f.json_len];
        for (&f.b64_bufs, f.b64_lens, out[2..]) |*buf, len, *o| o.* = buf[0..len];
        return out;
    }

    /// Whether any form is in `text`. An empty value is in none.
    pub fn foundIn(f: *const Forms, text: []const u8) bool {
        for (f.slices()) |form| {
            if (form.len > 0 and std.mem.indexOf(u8, text, form) != null) return true;
        }
        return false;
    }

    /// Wipes what `fill` wrote, and only that: the rest of each buffer never held a byte of a
    /// value, and wiping all 46 KiB of it would cost far more than the search it served.
    pub fn wipe(f: *Forms) void {
        std.crypto.secureZero(u8, f.json_buf[0..f.json_len]);
        for (&f.b64_bufs, f.b64_lens) |*buf, len| std.crypto.secureZero(u8, buf[0..len]);
    }
};

test "a value in base64 of every alphabet, padded or not, is found and redacted" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(2);
    // 13 bytes: base64 pads them, and their base64 holds `+` and `/`, which the URL-safe alphabet
    // writes `-` and `_`. So the four forms differ, and a text that holds one unpadded holds no
    // other form: each is found by its own.
    const value = "\xfb\xefTOPSECRET?>";
    try v.put(id, value);
    const codecs = .{ std.base64.standard, std.base64.standard_no_pad, std.base64.url_safe, std.base64.url_safe_no_pad };
    var all: [4][32]u8 = undefined;
    var lens: [4]usize = undefined;
    inline for (codecs, 0..) |codec, i| lens[i] = codec.Encoder.encode(&all[i], value).len;
    for (0..4) |i| for (0..i) |j| try std.testing.expect(!std.mem.eql(u8, all[i][0..lens[i]], all[j][0..lens[j]]));
    try std.testing.expect(std.mem.indexOf(u8, all[2][0..lens[2]], all[1][0..lens[1]]) == null);
    try std.testing.expect(std.mem.indexOf(u8, all[0][0..lens[0]], all[3][0..lens[3]]) == null);
    inline for (codecs) |codec| {
        var buf: [64]u8 = undefined;
        const encoded = codec.Encoder.encode(&buf, value);
        var text_buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "https://x.test/cb?t={s}&n=1", .{encoded});
        try std.testing.expect(v.appearsIn(text));
        const r = try v.redact(std.testing.allocator, text);
        defer std.testing.allocator.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, encoded) == null);
        try std.testing.expect(std.mem.indexOf(u8, r, "silo-secret-2") != null);
    }
}

test "a value is kept once, found in its forms, redacted and wiped" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(4);
    try v.put(id, "tok\"en-1");
    try v.put(id, "other");
    try std.testing.expectEqualStrings("tok\"en-1", v.value(id).?);
    try std.testing.expect(v.appearsIn("x tok\\\"en-1 y"));
    try std.testing.expect(v.appearsIn("dG9rImVuLTE="));
    try std.testing.expect(!v.appearsIn("nothing here"));
    const r = try v.redact(std.testing.allocator, "a tok\"en-1 b");
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a silo-secret-4 b", r);
    v.remove(id);
    try std.testing.expect(v.value(id) == null);
    try std.testing.expectEqual(@as(usize, 0), v.count());
}

test "a value inside a longer one is never left in part" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    // The shorter value is kept first, so it is found first.
    try v.put(@fromBackingInt(1), "abc");
    try v.put(@fromBackingInt(2), "abcdef");
    const r = try v.redact(std.testing.allocator, "x abcdef y abc z");
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("x silo-secret-2 y silo-secret-1 z", r);
}

test "every form looked for is found and redacted whole, and a value is wiped when removed" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(7);
    try v.put(id, "pa\nss\"wd");
    // As it is; as JSON writes it, inside a request body; and in base64, alone or inside the
    // base64 of a longer text that it starts a multiple of three bytes into, as in a `Basic`
    // credential (the base64 of `user:password`) whose `user:` is three bytes. With a `user:` of
    // another length, the value's base64 is not in the credential's, and it is not found there.
    for ([_][]const u8{
        "raw pa\nss\"wd end",
        "{\"body\":\"pa\\nss\\\"wd\"}",
        "token cGEKc3Mid2Q= end",
        "Authorization: Basic YWI6cGEKc3Mid2Q=",
    }) |text| {
        try std.testing.expect(v.appearsIn(text));
        const r = try v.redact(gpa, text);
        defer gpa.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "silo-secret-7") != null);
        try std.testing.expect(!v.appearsIn(r));
    }
    // The base64 of a value cased otherwise is another text.
    try std.testing.expect(!v.appearsIn("cGEKc3MiD2Q="));

    // Removed: every byte it was kept in is zero, and it is found nowhere.
    const e = v.find(id).?;
    v.remove(id);
    try std.testing.expect(std.mem.allEqual(u8, &e.bytes, 0));
    try std.testing.expectEqual(@as(u16, 0), e.len);
    try std.testing.expect(!v.appearsIn("raw pa\nss\"wd end"));
    // Kept again after its removal: the new value.
    try v.put(id, "second");
    try std.testing.expectEqualStrings("second", v.value(id).?);
}

test "an empty value is never looked for, and the longest value is found in every form" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    try v.put(@fromBackingInt(1), "");
    try std.testing.expectEqualStrings("", v.value(@fromBackingInt(1)).?);
    try std.testing.expect(!v.appearsIn("anything at all"));
    const same = try v.redact(gpa, "anything at all");
    defer gpa.free(same);
    try std.testing.expectEqualStrings("anything at all", same);

    // The longest value, of bytes JSON writes six for each: its JSON form fills its buffer.
    const long: [api.SecretValue.capacity]u8 = @splat(0x01);
    try v.put(@fromBackingInt(2), &long);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try std.json.Stringify.encodeJsonStringChars(&long, .{}, &aw.writer);
    try std.testing.expectEqual(long.len * 6, aw.written().len);
    try std.testing.expect(v.appearsIn(aw.written()));
    const r = try v.redact(gpa, aw.written());
    defer gpa.free(r);
    try std.testing.expectEqualStrings("silo-secret-2", r);

    const too_long: [api.SecretValue.capacity + 1]u8 = @splat('a');
    try std.testing.expectError(error.TooLong, v.put(@fromBackingInt(3), &too_long));
    try std.testing.expect(!v.has(@fromBackingInt(3)));
}

test "a full vault refuses one more value, and a removed one makes room" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    for (0..limits.secrets) |i| try v.put(@fromBackingInt(i + 1), "v");
    try std.testing.expectError(error.Full, v.put(@fromBackingInt(limits.secrets + 1), "v"));
    // One kept already is no new value.
    try v.put(@fromBackingInt(1), "other");
    try std.testing.expectEqualStrings("v", v.value(@fromBackingInt(1)).?);
    // The last value kept, which every profile of the limits has.
    v.remove(@fromBackingInt(limits.secrets));
    try v.put(@fromBackingInt(limits.secrets + 1), "v");
    try std.testing.expectEqual(@as(usize, limits.secrets), v.count());
}

test "two values in one text, one in the other's forms, are both redacted" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    try v.put(@fromBackingInt(1), "token");
    try v.put(@fromBackingInt(2), "dG9rZW4");
    // The second is the base64 of the first, unpadded: where it stands alone, both match it
    // whole, and the first secret's placeholder takes it, as on every tie.
    const r = try v.redact(gpa, "a token b dG9rZW4= c dG9rZW4 d");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("a silo-secret-1 b silo-secret-1 c silo-secret-1 d", r);
}

test "a value that starts inside another's match is redacted whole, with no byte of either left" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    const Case = struct { values: []const []const u8, text: []const u8, want: []const u8 };
    for ([_]Case{
        // The second starts inside the first and runs past its end.
        .{ .values = &.{ "ab", "bcdefgh" }, .text = "x abcdefgh y", .want = "x silo-secret-2 y" },
        // A chain, each starting inside the one before: one run, named by its longest value.
        .{ .values = &.{ "ab", "bcd", "def" }, .text = "abcdef", .want = "silo-secret-2" },
        .{ .values = &.{ "abcd", "cdef", "efgh" }, .text = "abcdefgh!", .want = "silo-secret-1!" },
        // A value that overlaps itself.
        .{ .values = &.{"aa"}, .text = "aaa", .want = "silo-secret-1" },
    }) |case| {
        for (case.values, 1..) |value, i| try v.put(@fromBackingInt(i), value);
        defer for (1..case.values.len + 1) |i| v.remove(@fromBackingInt(i));
        const r = try v.redact(gpa, case.text);
        defer gpa.free(r);
        try std.testing.expectEqualStrings(case.want, r);
    }
}

test "every byte of every match is replaced, and no other byte" {
    const gpa = std.testing.allocator;
    var v = try Vault.init(gpa);
    defer v.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..3000) |_| {
        // Values and a text of `a` and `b` alone: a placeholder holds neither, and the other
        // forms of such a value start with `Y`, which the text never holds.
        var values: [3][4]u8 = undefined;
        var lens: [3]usize = undefined;
        for (&values, &lens, 1..) |*value, *len, i| {
            len.* = r.intRangeAtMost(usize, 1, 4);
            for (value[0..len.*]) |*c| c.* = if (r.boolean()) 'a' else 'b';
            try v.put(@fromBackingInt(i), value[0..len.*]);
        }
        defer for (1..values.len + 1) |i| v.remove(@fromBackingInt(i));
        var text_buf: [24]u8 = undefined;
        const text = text_buf[0..r.uintAtMost(usize, text_buf.len)];
        for (text) |*c| c.* = if (r.boolean()) 'a' else 'b';
        var covered: [24]bool = @splat(false);
        for (values, lens) |value, len| {
            for (0..text.len) |at| {
                if (std.mem.startsWith(u8, text[at..], value[0..len])) @memset(covered[at..][0..len], true);
            }
        }
        const out = try v.redact(gpa, text);
        defer gpa.free(out);
        var kept: usize = 0;
        for (out) |c| kept += @intFromBool(c == 'a' or c == 'b');
        try std.testing.expectEqual(std.mem.count(bool, covered[0..text.len], &.{false}), kept);
    }
}
