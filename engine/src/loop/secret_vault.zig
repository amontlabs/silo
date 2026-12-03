//! The real values of secrets (`secret-values-v2`): in the engine's memory while it runs, and in
//! the Keychain across restarts, never anywhere else.
//!
//! A value arrives only on the host's `secrets.add` call. The server takes it out of the call
//! before the core sees the call, the runtime writes its Keychain item before the call's slot is
//! flushed, and the vault keeps it once the core has accepted the secret. It is never in the
//! core's state, an event, the log, a saved state, the record, a receipt or an export.
//!
//! The vault holds three kinds of value, each searched for in every text the engine writes or
//! hands out:
//!
//! - `live`: the value of a secret the state holds, handed to the driver for its computers;
//! - `tombstone`: the value of a secret deleted since, never handed out again, still taken out
//!   of what the engine writes until it is erased, once you say the secret is revoked;
//! - `orphan`: a value the Keychain gave back at start with no secret of the state to own it: of
//!   a lost history, of an add that did not finish, or that is not the value its secret was
//!   added with (`DigestCheck`). Searched for, never handed out.
//!
//! Every entry is wiped when the engine stops, and every buffer a value passed through is wiped
//! after use.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");

const api = engine.api;
const limits = engine.core.limits;
const keychain = io.keychain;

pub const Kind = enum { live, tombstone, orphan };

pub const Entry = struct {
    used: bool,
    kind: Kind,
    /// The secret whose value it is; for an orphan, no secret of the state (`orphan_id`).
    id: api.SecretId,
    len: u16,
    bytes: [api.SecretValue.capacity]u8,
    /// The forms of the value the vault looks for, made once when the value is kept: a text is
    /// read for them without encoding every value again for each text. Written only while the
    /// entry is used, and wiped with the value.
    forms: Forms,
};

/// The secret an orphan's placeholder names: none, as no secret is numbered 0.
const orphan_id: api.SecretId = @fromBackingInt(0);

pub const Vault = struct {
    gpa: std.mem.Allocator,
    /// Fixed backing slab for the vault's first `limits.secrets` entries, allocated once so
    /// `value` slices into them never move.
    base: []Entry,
    /// True when the vault allocated `base` itself and frees it on `deinit`.
    owns_base: bool = true,
    /// Every entry, each allocated once and never moved: `value` hands out slices into them.
    /// `entries.items[0..base.len]` point into `base`; any beyond were added by `reserve`.
    entries: std.ArrayList(*Entry),

    /// Allocates and zeroes a reusable base slab of `limits.secrets` entries.
    pub fn allocBase(gpa: std.mem.Allocator) error{OutOfMemory}![]Entry {
        const base = try gpa.alloc(Entry, limits.secrets);
        @memset(std.mem.sliceAsBytes(base), 0xAA);
        for (base) |*e| {
            e.used = false;
            e.len = 0;
            std.crypto.secureZero(u8, &e.bytes);
        }
        return base;
    }

    /// A vault with room for a value of each secret the state can hold.
    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Vault {
        return initWithBase(gpa, null);
    }

    /// Like `init`, optionally reusing a caller-owned `base` slab of length `limits.secrets`.
    /// `allocBase` and `wipe` poison `kind`, `id`, and `forms` with `0xAA` and zero `bytes`, so
    /// reused entries start with the same uninitialized metadata pattern as fresh safe-mode memory.
    pub fn initWithBase(gpa: std.mem.Allocator, base_opt: ?[]Entry) error{OutOfMemory}!Vault {
        const owns_base = base_opt == null;
        const base = if (base_opt) |b| b else try allocBase(gpa);
        errdefer if (owns_base) gpa.free(base);
        std.debug.assert(base.len == limits.secrets);
        var entries: std.ArrayList(*Entry) = .empty;
        errdefer entries.deinit(gpa);
        try entries.ensureTotalCapacity(gpa, base.len);
        for (base) |*e| {
            std.debug.assert(!e.used);
            entries.appendAssumeCapacity(e);
        }
        return .{ .gpa = gpa, .base = base, .owns_base = owns_base, .entries = entries };
    }

    fn addEntry(self: *Vault) error{OutOfMemory}!void {
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        const e = try self.gpa.create(Entry);
        e.used = false;
        e.len = 0;
        std.crypto.secureZero(u8, &e.bytes);
        self.entries.appendAssumeCapacity(e);
    }

    pub fn deinit(self: *Vault) void {
        for (self.entries.items, 0..) |e, i| {
            if (e.used) wipe(e);
            if (i >= self.base.len) self.gpa.destroy(e);
        }
        self.entries.deinit(self.gpa);
        if (self.owns_base) self.gpa.free(self.base);
    }

    fn wipe(e: *Entry) void {
        if (e.used) e.forms.wipe();
        std.crypto.secureZero(u8, &e.bytes);
        @memset(std.mem.asBytes(&e.kind), 0xAA);
        @memset(std.mem.asBytes(&e.id), 0xAA);
        @memset(std.mem.asBytes(&e.forms), 0xAA);
        e.len = 0;
        e.used = false;
    }

    /// Makes sure one more value can be kept without allocating: called before an input that
    /// may add a secret is applied, so that once it is durable its value always has a place.
    pub fn reserve(self: *Vault) error{OutOfMemory}!void {
        for (self.entries.items) |e| if (!e.used) return;
        try self.addEntry();
    }

    /// Frees the entries past the vault's first `limits.secrets` that hold no value: a room
    /// `reserve` made for an add that did not happen. It allocates nothing.
    pub fn trim(self: *Vault) void {
        var i = self.entries.items.len;
        while (i > self.base.len) {
            i -= 1;
            const e = self.entries.items[i];
            if (e.used) continue;
            _ = self.entries.swapRemove(i);
            self.gpa.destroy(e);
        }
    }

    fn free(self: *Vault) ?*Entry {
        for (self.entries.items) |e| if (!e.used) return e;
        return null;
    }

    fn find(self: *const Vault, id: api.SecretId) ?*Entry {
        for (self.entries.items) |e| {
            if (!e.used or e.id != id) continue;
            switch (e.kind) {
                .live => return e,
                .tombstone, .orphan => {},
            }
        }
        return null;
    }

    pub fn has(self: *const Vault, id: api.SecretId) bool {
        return self.find(id) != null;
    }

    fn keep(self: *Vault, kind: Kind, id: api.SecretId, bytes: []const u8) error{ Full, TooLong }!void {
        if (bytes.len > api.SecretValue.capacity) return error.TooLong;
        const e = self.free() orelse return error.Full;
        e.used = true;
        e.kind = kind;
        e.id = id;
        @memcpy(e.bytes[0..bytes.len], bytes);
        e.len = @intCast(bytes.len);
        e.forms.fill(e.bytes[0..bytes.len]);
    }

    /// Keeps `value` as the live value of `id`. A value already kept for `id` stays: a repeated
    /// `secrets.add` does nothing twice. The vault holds at most `limits.secrets` live values.
    pub fn put(self: *Vault, id: api.SecretId, bytes: []const u8) error{ Full, TooLong }!void {
        if (self.find(id) != null) return;
        if (self.count() >= limits.secrets) return error.Full;
        return self.keep(.live, id, bytes);
    }

    /// Keeps `value` to search for only: a tombstone of `id`, or an orphan when `id` is null.
    /// A value already searched for is kept once.
    pub fn putSearched(self: *Vault, id: ?api.SecretId, bytes: []const u8) error{ OutOfMemory, TooLong }!void {
        if (bytes.len > api.SecretValue.capacity) return error.TooLong;
        if (bytes.len == 0) return;
        for (self.entries.items) |e| {
            if (e.used and std.mem.eql(u8, e.bytes[0..e.len], bytes)) return;
        }
        try self.reserve();
        self.keep(if (id == null) .orphan else .tombstone, id orelse orphan_id, bytes) catch |err| switch (err) {
            error.Full => return error.OutOfMemory,
            error.TooLong => return error.TooLong,
        };
    }

    /// The secret `id` was deleted: its value is never handed out again, and stays searched for
    /// as a tombstone until it is erased (`secret-values-v2`).
    /// A value another entry already holds is searched for once: the tombstone is not kept twice,
    /// so a value added and deleted again and again holds one entry.
    /// Returns the value of the tombstone made, valid until it is erased: null when `id` had no
    /// live value, or when another entry already searches for it.
    pub fn bury(self: *Vault, id: api.SecretId) ?[]const u8 {
        const e = self.find(id) orelse return null;
        for (self.entries.items) |other| {
            if (other == e or !other.used) continue;
            if (std.mem.eql(u8, other.bytes[0..other.len], e.bytes[0..e.len])) {
                wipe(e);
                return null;
            }
        }
        e.kind = .tombstone;
        return e.bytes[0..e.len];
    }

    /// Wipes every value kept for `id`, live or a tombstone.
    pub fn remove(self: *Vault, id: api.SecretId) void {
        for (self.entries.items) |e| {
            if (!e.used or e.id != id) continue;
            switch (e.kind) {
                .live, .tombstone => wipe(e),
                .orphan => {},
            }
        }
    }

    /// Wipes the tombstone of `id`: you said its secret is revoked, so the value is no longer
    /// searched for. A live value is never erased this way.
    pub fn erase(self: *Vault, id: api.SecretId) void {
        for (self.entries.items) |e| {
            if (!e.used or e.id != id) continue;
            switch (e.kind) {
                .tombstone => wipe(e),
                .live, .orphan => {},
            }
        }
    }

    /// The live value kept for `id`, for the driver that hands it to a computer's boundary.
    /// Valid until the secret is deleted.
    pub fn value(self: *const Vault, id: api.SecretId) ?[]const u8 {
        const e = self.find(id) orelse return null;
        return e.bytes[0..e.len];
    }

    /// The live values held.
    pub fn count(self: *const Vault) usize {
        var n: usize = 0;
        for (self.entries.items) |e| {
            if (!e.used) continue;
            switch (e.kind) {
                .live => n += 1,
                .tombstone, .orphan => {},
            }
        }
        return n;
    }

    /// Every value searched for: live, tombstones and orphans.
    pub fn searched(self: *const Vault) usize {
        var n: usize = 0;
        for (self.entries.items) |e| n += @intFromBool(e.used);
        return n;
    }

    /// Whether every secret of `secrets` has its live value here (`VaultGate`). While one has
    /// none, the engine cannot tell what to take out of text from a computer.
    pub fn completeFor(self: *const Vault, secrets: []const api.SecretRow) bool {
        for (secrets) |*s| if (!self.has(s.id)) return false;
        return true;
    }

    /// Whether any value searched for appears in `text`: as it is, as JSON writes it inside a
    /// string, or in base64, standard or URL-safe, padded or not.
    pub fn appearsIn(self: *const Vault, text: []const u8) bool {
        for (self.entries.items) |e| {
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
        for (self.entries.items) |e| {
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

// ---------------------------------------------------------------------------------------------
// Keychain items
// ---------------------------------------------------------------------------------------------

/// What a Keychain item of Silo's holds: a version byte, the kind, `itemDigest` of its account
/// and value, then the value.
pub const ItemKind = enum { live, tombstone };
const item_version: u8 = 2;
const item_head = 2 + 32;
pub const item_max = item_head + api.SecretValue.capacity;

pub fn encodeItem(buf: *[item_max]u8, kind: ItemKind, digest: *const [32]u8, v: []const u8) []const u8 {
    buf[0] = item_version;
    buf[1] = switch (kind) {
        .live => 1,
        .tombstone => 2,
    };
    buf[2..item_head].* = digest.*;
    @memcpy(buf[item_head..][0..v.len], v);
    return buf[0 .. item_head + v.len];
}

pub const Item = struct { kind: ItemKind, digest: [32]u8, value: []const u8 };

/// The digest an item holds: `api.secretValueDigest`, with the data directory's seal key, of
/// the item's account and its value. A value moved to another account, of another secret or
/// another history, no longer matches (`DigestCheck`).
pub fn itemDigest(seal_key: *const [32]u8, account: []const u8, v: []const u8) [32]u8 {
    var buf: [keychain.account_max + 1 + api.SecretValue.capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    @memcpy(buf[0..account.len], account);
    buf[account.len] = 0;
    @memcpy(buf[account.len + 1 ..][0..v.len], v);
    return api.secretValueDigest(seal_key, buf[0 .. account.len + 1 + v.len]);
}

/// Whether `value` is the one the core recorded for its secret: the core keeps, beside each
/// secret, the digest `api.seal` made of the value `secrets.add` carried. An item whose value is
/// not that one, though its own digest holds, is never handed out as the secret's value.
pub fn coreRecorded(seal_key: *const [32]u8, core_digest: *const [32]u8, v: []const u8) bool {
    return std.crypto.timing_safe.eql([32]u8, core_digest.*, api.secretValueDigest(seal_key, v));
}

/// The account an item of `history` is set aside under, once it is known to belong to no
/// secret: named by a digest of its value, which no secret's account parses as, so it is
/// searched for at every start and never taken for a secret's.
pub fn asideAccount(buf: *[keychain.account_max]u8, history: u128, v: []const u8) []const u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(v, &h, .{});
    defer std.crypto.secureZero(u8, &h);
    return std.fmt.bufPrint(buf, "h{x:0>32}:q{x}", .{ history, h[0..16] }) catch |err| switch (err) {
        // Never: 1 + 32 + 2 + 32 bytes.
        error.NoSpaceLeft => @panic("an account name is longer than keychain.account_max"),
    };
}

/// The item `data` holds, or null when it is not one Silo wrote.
pub fn decodeItem(data: []const u8) ?Item {
    if (data.len < item_head or data.len > item_max or data[0] != item_version) return null;
    const kind: ItemKind = switch (data[1]) {
        1 => .live,
        2 => .tombstone,
        else => return null,
    };
    return .{ .kind = kind, .digest = data[2..item_head].*, .value = data[item_head..] };
}

/// The account that names a secret's item: the history's 128-bit id and the secret's number, so
/// that no two histories ever share an item, even when both number a secret 1 (`KcUnique`).
pub fn accountOf(buf: *[keychain.account_max]u8, history: u128, id: api.SecretId) []const u8 {
    return std.fmt.bufPrint(buf, "h{x:0>32}:s{d}", .{ history, @backingInt(id) }) catch |err| switch (err) {
        // Never: 1 + 32 + 2 + 20 bytes at most.
        error.NoSpaceLeft => @panic("an account name is longer than keychain.account_max"),
    };
}

pub const Account = struct { history: u128, id: api.SecretId };

/// The history and secret an account names, or null when it is not one Silo makes.
pub fn parseAccount(text: []const u8) ?Account {
    if (text.len < 1 + 32 + 3 or text[0] != 'h' or text[33] != ':' or text[34] != 's') return null;
    const history = std.fmt.parseInt(u128, text[1..33], 16) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return null,
    };
    const id = std.fmt.parseInt(u64, text[35..], 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => return null,
    };
    if (id == 0) return null;
    return .{ .history = history, .id = @fromBackingInt(id) };
}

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

test "a deleted secret's value is never handed out again and is still searched for, until it is erased" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    const id: api.SecretId = @fromBackingInt(3);
    try v.put(id, "ghp_tombstoned_value");
    const rows = [_]api.SecretRow{.{ .id = id, .name = try api.SecretName.init("t"), .hosts = .{} }};
    try std.testing.expect(v.completeFor(&rows));
    try std.testing.expectEqualStrings("ghp_tombstoned_value", v.bury(id).?);
    try std.testing.expect(v.value(id) == null);
    try std.testing.expect(!v.has(id));
    try std.testing.expectEqual(@as(usize, 0), v.count());
    try std.testing.expect(v.appearsIn("sent ghp_tombstoned_value away"));
    // A state that still held the secret would find its value missing.
    try std.testing.expect(!v.completeFor(&rows));
    v.erase(id);
    try std.testing.expect(!v.appearsIn("sent ghp_tombstoned_value away"));
    try std.testing.expectEqual(@as(usize, 0), v.searched());
}

test "an orphan is searched for, named by no secret, kept once, and never erased by a secret's number" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    try v.putSearched(null, "of-a-lost-history");
    try v.putSearched(null, "of-a-lost-history");
    try std.testing.expectEqual(@as(usize, 1), v.searched());
    try std.testing.expectEqual(@as(usize, 0), v.count());
    const r = try v.redact(std.testing.allocator, "a of-a-lost-history b");
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("a silo-secret-0 b", r);
    v.erase(@fromBackingInt(0));
    v.remove(@fromBackingInt(0));
    try std.testing.expectEqual(@as(usize, 1), v.searched());
    // More values searched for than the state holds secrets: the vault grows.
    for (0..limits.secrets + 2) |i| {
        var buf: [16]u8 = undefined;
        try v.putSearched(@fromBackingInt(i + 1), try std.fmt.bufPrint(&buf, "tomb-{d}", .{i}));
    }
    try std.testing.expectEqual(@as(usize, limits.secrets + 3), v.searched());
    try v.reserve();
    try v.put(@fromBackingInt(99), "live");
    try std.testing.expectEqualStrings("live", v.value(@fromBackingInt(99)).?);
}

test "a Keychain item and its account read back as written, and anything else is not Silo's" {
    var buf: [item_max]u8 = undefined;
    const digest: [32]u8 = @splat(7);
    const data = encodeItem(&buf, .tombstone, &digest, "the-value");
    const item = decodeItem(data).?;
    try std.testing.expectEqual(ItemKind.tombstone, item.kind);
    try std.testing.expectEqualStrings("the-value", item.value);
    try std.testing.expectEqualSlices(u8, &digest, &item.digest);
    try std.testing.expect(decodeItem(data[0..10]) == null);
    var bad = buf;
    bad[1] = 9;
    try std.testing.expect(decodeItem(bad[0..data.len]) == null);
    var acc_buf: [keychain.account_max]u8 = undefined;
    const acc = accountOf(&acc_buf, 0xabc, @fromBackingInt(12));
    try std.testing.expectEqualStrings("h00000000000000000000000000000abc:s12", acc);
    const parsed = parseAccount(acc).?;
    try std.testing.expectEqual(@as(u128, 0xabc), parsed.history);
    try std.testing.expectEqual(@as(u64, 12), @backingInt(parsed.id));
    for ([_][]const u8{ "", "h1:s1", "x00000000000000000000000000000abc:s12", "h00000000000000000000000000000abc:s0", "h00000000000000000000000000000abc:sx" }) |t| {
        try std.testing.expect(parseAccount(t) == null);
    }
}

test "a value added and deleted again and again is searched for in one entry" {
    var v = try Vault.init(std.testing.allocator);
    defer v.deinit();
    for (1..limits.secrets + 3) |i| {
        try v.reserve();
        try v.put(@fromBackingInt(i), "same-value-every-time");
        _ = v.bury(@fromBackingInt(i));
        v.trim();
    }
    try std.testing.expectEqual(@as(usize, 1), v.searched());
    try std.testing.expectEqual(@as(usize, limits.secrets), v.entries.items.len);
    try std.testing.expect(v.appearsIn("x same-value-every-time y"));
}
