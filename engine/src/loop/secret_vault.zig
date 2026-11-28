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

    /// Whether `text` holds the value of a secret, as it is.
    pub fn holdsValue(secret: []const u8, text: []const u8) bool {
        return secret.len > 0 and std.mem.indexOf(u8, text, secret) != null;
    }

    pub fn count(self: *const Vault) usize {
        var n: usize = 0;
        for (self.entries) |*e| n += @intFromBool(e.used);
        return n;
    }

    /// Whether any value kept here appears in `text`: as it is, as JSON writes it inside a
    /// string, or in base64.
    pub fn appearsIn(self: *const Vault, text: []const u8) bool {
        for (self.entries) |*e| {
            if (!e.used or e.len == 0) continue;
            var forms: Forms = undefined;
            forms.fill(e.bytes[0..e.len]);
            defer forms.wipe();
            for (forms.slices()) |form| {
                if (form.len > 0 and std.mem.indexOf(u8, text, form) != null) return true;
            }
        }
        return false;
    }

    /// A copy of `text` with every form of every value replaced by the secret's placeholder.
    pub fn redact(self: *const Vault, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
        var out = try gpa.dupe(u8, text);
        // Every copy may hold a value: each is wiped before it is freed, on every way out.
        errdefer {
            std.crypto.secureZero(u8, out);
            gpa.free(out);
        }
        for (self.entries) |*e| {
            if (!e.used or e.len == 0) continue;
            var forms: Forms = undefined;
            forms.fill(e.bytes[0..e.len]);
            defer forms.wipe();
            const placeholder = api.placeholder(e.id);
            const ph = placeholder.slice();
            for (forms.slices()) |form| {
                if (form.len == 0 or std.mem.indexOf(u8, out, form) == null) continue;
                const size = std.mem.replacementSize(u8, out, form, ph);
                const next = try gpa.alloc(u8, size);
                _ = std.mem.replace(u8, out, form, ph, next);
                std.crypto.secureZero(u8, out);
                gpa.free(out);
                out = next;
            }
        }
        return out;
    }
};

/// The forms of one value that are looked for.
const Forms = struct {
    raw: []const u8,
    json_buf: [api.SecretValue.capacity * 6]u8,
    json_len: usize,
    b64_buf: [std.base64.standard.Encoder.calcSize(api.SecretValue.capacity)]u8,
    b64_len: usize,

    fn fill(f: *Forms, v: []const u8) void {
        f.raw = v;
        var w: std.Io.Writer = .fixed(&f.json_buf);
        std.json.Stringify.encodeJsonStringChars(v, .{}, &w) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        f.json_len = w.end;
        f.b64_len = std.base64.standard.Encoder.encode(&f.b64_buf, v).len;
    }

    fn slices(f: *const Forms) [3][]const u8 {
        return .{ f.raw, f.json_buf[0..f.json_len], f.b64_buf[0..f.b64_len] };
    }

    fn wipe(f: *Forms) void {
        std.crypto.secureZero(u8, &f.json_buf);
        std.crypto.secureZero(u8, &f.b64_buf);
    }
};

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
