//! The secret values a helper holds for its computer (`secrets-held-outside`): the boundary
//! swaps a placeholder for a value only for a secret the lease attaches (NoUnauthorizedSecretSwap),
//! takes a value only when its digest is the one the engine gave (DigestCheck), and wipes a value
//! once the lease no longer attaches its secret (ValueWiped).

const std = @import("std");
const lease = @import("lease.zig");

pub const value_max = 4096;
pub const Digest = [32]u8;

pub fn digestOf(value: []const u8) Digest {
    var d: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &d, .{});
    return d;
}

pub fn Vault(comptime cap: usize) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            ref: u64 = 0,
            len: usize = 0,
            value: [value_max]u8 = undefined,
        };

        slots: [cap]Slot = @splat(.{}),

        pub const PutError = error{ NotAttached, DigestMismatch, Full, TooLong };

        /// Takes the value of secret `ref`, which `l` must attach and whose digest must be `digest`.
        pub fn put(v: *Self, l: *const lease.Lease, ref: u64, value: []const u8, digest: Digest) PutError!void {
            if (ref == 0 or !l.attaches(ref)) return error.NotAttached;
            if (value.len > value_max) return error.TooLong;
            if (!std.crypto.timing_safe.eql(Digest, digestOf(value), digest)) return error.DigestMismatch;
            const slot = v.find(ref) orelse v.find(0) orelse return error.Full;
            std.crypto.secureZero(u8, &slot.value);
            @memcpy(slot.value[0..value.len], value);
            slot.len = value.len;
            slot.ref = ref;
        }

        fn find(v: *Self, ref: u64) ?*Slot {
            for (&v.slots) |*s| {
                if (s.ref == ref) return s;
            }
            return null;
        }

        /// The value of `ref`, for the boundary's swap: only while `l` attaches it.
        pub fn get(v: *Self, l: *const lease.Lease, ref: u64) ?[]const u8 {
            if (ref == 0 or !l.attaches(ref)) return null;
            const s = v.find(ref) orelse return null;
            return s.value[0..s.len];
        }

        pub fn holds(v: *const Self, ref: u64) bool {
            if (ref == 0) return false;
            for (&v.slots) |*s| {
                if (s.ref == ref) return true;
            }
            return false;
        }

        /// Wipes every value `l` no longer attaches; returns how many.
        pub fn retain(v: *Self, l: *const lease.Lease) usize {
            var n: usize = 0;
            for (&v.slots) |*s| {
                if (s.ref == 0 or l.attaches(s.ref)) continue;
                std.crypto.secureZero(u8, &s.value);
                s.ref = 0;
                s.len = 0;
                n += 1;
            }
            return n;
        }

        pub fn wipeAll(v: *Self) void {
            for (&v.slots) |*s| {
                std.crypto.secureZero(u8, &s.value);
                s.ref = 0;
                s.len = 0;
            }
        }
    };
}

const testing = std.testing;

test "a value is taken only for an attached secret with its digest, and wiped once detached" {
    var l: lease.Lease = .{ .computer = 1 };
    l.secrets[0] = 5;
    l.secret_count = 1;
    var v: Vault(2) = .{};
    try testing.expectError(error.NotAttached, v.put(&l, 6, "x", digestOf("x")));
    try testing.expectError(error.DigestMismatch, v.put(&l, 5, "x", digestOf("y")));
    try v.put(&l, 5, "value", digestOf("value"));
    try testing.expectEqualStrings("value", v.get(&l, 5).?);
    try testing.expect(v.get(&l, 6) == null);
    l.secret_count = 0;
    try testing.expect(v.get(&l, 5) == null);
    try testing.expectEqual(@as(usize, 1), v.retain(&l));
    try testing.expect(!v.holds(5));
    for (v.slots) |s| for (s.value[0..5]) |b| try testing.expectEqual(@as(u8, 0), b);
}
