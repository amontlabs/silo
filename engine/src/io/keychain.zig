//! Where the engine keeps the values of secrets across restarts (`secret-values-v2`): items of
//! the macOS Keychain, each named by an account the caller makes unique and holding bytes the
//! caller encodes. `Keychain` is the interface; `system` is the Mac's data protection Keychain,
//! and `Memory` holds items in the engine's memory, for tests and the loop's simulator, with the
//! Keychain's failures planted on demand. No test reaches `system`: only `silo-engine` names it.
//!
//! Every item is a generic password of the service `service`, made in the data protection
//! Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so a locked screen does not
//! stop an engine that restarts and the item never leaves this Mac. A Keychain that is locked
//! (`errSecInteractionNotAllowed`) is `Locked`, which a caller may try again; any other refusal is
//! `Unavailable`. An item not found is no failure: `remove` of it does nothing, and `list` leaves
//! it out. No call ever shows a dialog (`kSecUseAuthenticationUIFail`): one that would is
//! refused, and the engine's one thread never waits on a person.
//!
//! The data protection Keychain refuses a program signed without the entitlement it asks for
//! (`errSecMissingEntitlement`). A development build, signed ad hoc, then keeps its items in the
//! login Keychain, and `store` says so, which the engine records as a fact. A build signed with
//! an identity is never moved there: the refusal is `Unavailable`.

const std = @import("std");
const sys = @import("sys.zig");

/// The service of every item of Silo's.
pub const service = "dev.silo.engine.secret";
/// The longest account name, and the most bytes an item holds.
pub const account_max = 96;
pub const data_max = 4096;

pub const Error = error{ Locked, Unavailable };

/// Where a Keychain keeps its items.
pub const Store = enum {
    /// In the engine's memory: tests and the loop's simulator.
    memory,
    /// The Mac's data protection Keychain.
    data_protection,
    /// The login Keychain, for a development build the data protection Keychain refused.
    login,
};
pub const ListError = Error || error{OutOfMemory};

/// An item read back. Both slices are the caller's to free with `freeItems`, which wipes them.
pub const Item = struct {
    account: []u8,
    data: []u8,
};

pub const Keychain = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Makes the item `account` hold `data`, in place of what it held.
        put: *const fn (ctx: *anyopaque, account: []const u8, data: []const u8) Error!void,
        /// Removes the item `account`, if there is one.
        remove: *const fn (ctx: *anyopaque, account: []const u8) Error!void,
        /// Every item of `service`, in no order.
        list: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) ListError![]Item,
        /// Where the items are kept, as the calls so far found.
        store: *const fn (ctx: *anyopaque) Store,
    };

    pub fn store(k: *const Keychain) Store {
        return k.vtable.store(k.ctx);
    }

    pub fn put(k: *const Keychain, account: []const u8, data: []const u8) Error!void {
        if (account.len == 0 or account.len > account_max or data.len > data_max) return error.Unavailable;
        return k.vtable.put(k.ctx, account, data);
    }

    pub fn remove(k: *const Keychain, account: []const u8) Error!void {
        return k.vtable.remove(k.ctx, account);
    }

    pub fn list(k: *const Keychain, gpa: std.mem.Allocator) ListError![]Item {
        return k.vtable.list(k.ctx, gpa);
    }
};

pub fn freeItems(gpa: std.mem.Allocator, items: []Item) void {
    for (items) |it| {
        std.crypto.secureZero(u8, it.data);
        gpa.free(it.data);
        gpa.free(it.account);
    }
    gpa.free(items);
}

// ---------------------------------------------------------------------------------------------
// In memory
// ---------------------------------------------------------------------------------------------

/// Items held in memory, under a lock, as long as the value lives: a test that stops and starts
/// an engine keeps one across both. `locked` makes every call `Locked`, and `refuse_writes`
/// makes `put` and `remove` `Unavailable`, as a Keychain that refuses them.
pub const Memory = struct {
    gpa: std.mem.Allocator,
    mutex: sys.Mutex = .{},
    items: std.StringArrayHashMapUnmanaged([]u8) = .empty,
    locked: bool = false,
    refuse_writes: bool = false,
    /// Where it says it keeps its items, for tests of what the engine does with that.
    said_store: Store = .memory,
    /// Calls made, of each kind, for tests that count them.
    puts: u64 = 0,
    removes: u64 = 0,
    lists: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Memory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Memory) void {
        var it = m.items.iterator();
        while (it.next()) |e| {
            std.crypto.secureZero(u8, e.value_ptr.*);
            m.gpa.free(e.value_ptr.*);
            m.gpa.free(e.key_ptr.*);
        }
        m.items.deinit(m.gpa);
    }

    pub fn keychain(m: *Memory) Keychain {
        return .{ .ctx = m, .vtable = &memory_vtable };
    }

    /// The bytes item `account` holds, or null; for tests. Valid until the item changes.
    pub fn get(m: *Memory, account: []const u8) ?[]const u8 {
        m.mutex.lock();
        defer m.mutex.unlock();
        return m.items.get(account);
    }

    pub fn count(m: *Memory) usize {
        m.mutex.lock();
        defer m.mutex.unlock();
        return m.items.count();
    }

    fn put(ctx: *anyopaque, account: []const u8, data: []const u8) Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.mutex.lock();
        defer m.mutex.unlock();
        if (m.locked) return error.Locked;
        if (m.refuse_writes) return error.Unavailable;
        const copy = m.gpa.dupe(u8, data) catch |err| switch (err) {
            error.OutOfMemory => return error.Unavailable,
        };
        errdefer m.gpa.free(copy);
        m.items.ensureUnusedCapacity(m.gpa, 1) catch |err| switch (err) {
            error.OutOfMemory => return error.Unavailable,
        };
        if (m.items.getPtr(account)) |old| {
            std.crypto.secureZero(u8, old.*);
            m.gpa.free(old.*);
            old.* = copy;
        } else {
            const key = m.gpa.dupe(u8, account) catch |err| switch (err) {
                error.OutOfMemory => return error.Unavailable,
            };
            m.items.putAssumeCapacity(key, copy);
        }
        m.puts += 1;
    }

    fn remove(ctx: *anyopaque, account: []const u8) Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.mutex.lock();
        defer m.mutex.unlock();
        if (m.locked) return error.Locked;
        if (m.refuse_writes) return error.Unavailable;
        m.removes += 1;
        const kv = m.items.fetchSwapRemove(account) orelse return;
        std.crypto.secureZero(u8, kv.value);
        m.gpa.free(kv.value);
        m.gpa.free(kv.key);
    }

    fn list(ctx: *anyopaque, gpa: std.mem.Allocator) ListError![]Item {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.mutex.lock();
        defer m.mutex.unlock();
        if (m.locked) return error.Locked;
        m.lists += 1;
        const out = try gpa.alloc(Item, m.items.count());
        var made: usize = 0;
        errdefer freeItems(gpa, out[0..made]);
        var it = m.items.iterator();
        while (it.next()) |e| {
            const account = try gpa.dupe(u8, e.key_ptr.*);
            errdefer gpa.free(account);
            out[made] = .{ .account = account, .data = try gpa.dupe(u8, e.value_ptr.*) };
            made += 1;
        }
        return out;
    }

    fn storeOf(ctx: *anyopaque) Store {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        return m.said_store;
    }

    const memory_vtable: Keychain.VTable = .{ .put = put, .remove = remove, .list = list, .store = storeOf };
};

// ---------------------------------------------------------------------------------------------
// The Mac's Keychain
// ---------------------------------------------------------------------------------------------

/// The Mac's data protection Keychain. Off a Mac, every call is `Unavailable`.
pub const system: Keychain = .{ .ctx = &system_ctx, .vtable = &system_vtable };

var system_ctx: u8 = 0;

const system_vtable: Keychain.VTable = .{ .put = System.put, .remove = System.remove, .list = System.list, .store = System.storeOf };

const macos = @import("macos.zig");
const peer_auth = @import("peer_auth.zig");
const CFTypeRef = macos.CFTypeRef;
const OSStatus = macos.OSStatus;
const Frameworks = macos.Frameworks;

const errSecSuccess: OSStatus = 0;
const errSecItemNotFound: OSStatus = -25300;
const errSecDuplicateItem: OSStatus = -25299;
const errSecInteractionNotAllowed: OSStatus = -25308;
const errSecMissingEntitlement: OSStatus = -34018;

fn statusError(status: OSStatus) Error {
    return if (status == errSecInteractionNotAllowed) error.Locked else error.Unavailable;
}

const System = struct {
    /// Whether items go to the data protection Keychain. A development build, signed ad hoc, that
    /// it refuses (`errSecMissingEntitlement`) keeps its items in the login Keychain instead,
    /// from then on. Only the engine's one thread calls the Keychain.
    var data_protection = true;

    fn storeOf(_: *anyopaque) Store {
        return if (data_protection) .data_protection else .login;
    }

    /// A refusal of the data protection Keychain for want of an entitlement, which the calls
    /// below take as a sign to use the login Keychain.
    const Inner = Error || error{MissingEntitlement};

    fn innerError(status: OSStatus) Inner {
        if (status == errSecMissingEntitlement and data_protection) return error.MissingEntitlement;
        return statusError(status);
    }

    /// Runs `op`, and once more on the login Keychain when the data protection Keychain refused
    /// the program for want of an entitlement.
    fn retried(comptime T: type, comptime op: anytype, args: anytype) (Error || error{OutOfMemory})!T {
        return @call(.auto, op, args) catch |err| switch (err) {
            error.MissingEntitlement => {
                // A build signed with an identity is never moved out of the data protection
                // Keychain: its refusal is said as it is.
                if (!fallbackAllowed(peer_auth.selfSigning())) return error.Unavailable;
                data_protection = false;
                return @call(.auto, op, args) catch |again| switch (again) {
                    error.MissingEntitlement => error.Unavailable,
                    else => |e| e,
                };
            },
            else => |e| e,
        };
    }

    fn frameworks() Error!*const Frameworks {
        return macos.frameworks();
    }

    /// The query that names the items of Silo's in the data protection Keychain: the item
    /// `account`, or every item when it is null, with `extra_keys` and `extra_values`.
    fn query(f: *const Frameworks, account: CFTypeRef, svc: CFTypeRef, extra_keys: []const CFTypeRef, extra_values: []const CFTypeRef) Error!CFTypeRef {
        var keys: [8]CFTypeRef = undefined;
        var values: [8]CFTypeRef = undefined;
        keys[0..2].* = .{ f.kSecClass.*, f.kSecAttrService.* };
        values[0..2].* = .{ f.kSecClassGenericPassword.*, svc };
        var n: usize = 2;
        // Never a dialog: a call that would show one is refused.
        keys[n] = f.kSecUseAuthenticationUI.*;
        values[n] = f.kSecUseAuthenticationUIFail.*;
        n += 1;
        if (data_protection) {
            keys[n] = f.kSecUseDataProtectionKeychain.*;
            values[n] = f.kCFBooleanTrue.*;
            n += 1;
        }
        if (account != null) {
            keys[n] = f.kSecAttrAccount.*;
            values[n] = account;
            n += 1;
        }
        @memcpy(keys[n..][0..extra_keys.len], extra_keys);
        @memcpy(values[n..][0..extra_values.len], extra_values);
        n += extra_keys.len;
        return f.dict(keys[0..n], values[0..n]);
    }

    fn put(_: *anyopaque, account: []const u8, bytes: []const u8) Error!void {
        return retried(void, putOnce, .{ account, bytes }) catch |err| switch (err) {
            error.OutOfMemory => error.Unavailable,
            error.Locked, error.Unavailable => |e| e,
        };
    }

    fn remove(_: *anyopaque, account: []const u8) Error!void {
        return retried(void, removeOnce, .{account}) catch |err| switch (err) {
            error.OutOfMemory => error.Unavailable,
            error.Locked, error.Unavailable => |e| e,
        };
    }

    fn list(_: *anyopaque, gpa: std.mem.Allocator) ListError![]Item {
        return retried([]Item, listOnce, .{gpa});
    }

    fn putOnce(account: []const u8, bytes: []const u8) Inner!void {
        const f = try frameworks();
        const svc = try f.string(service);
        defer f.CFRelease(svc);
        const acc = try f.string(account);
        defer f.CFRelease(acc);
        // The bytes are not copied: the caller's buffer, which it wipes, is the only copy.
        const value = f.CFDataCreateWithBytesNoCopy(null, bytes.ptr, @intCast(bytes.len), f.kCFAllocatorNull.*) orelse return error.Unavailable;
        defer f.CFRelease(value);
        const add = try query(f, acc, svc, &.{ f.kSecValueData.*, f.kSecAttrAccessible.* }, &.{ value, f.kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly.* });
        defer f.CFRelease(add);
        const status = f.SecItemAdd(add, null);
        if (status == errSecSuccess) return;
        if (status != errSecDuplicateItem) return innerError(status);
        const match = try query(f, acc, svc, &.{}, &.{});
        defer f.CFRelease(match);
        const change = try f.dict(&.{f.kSecValueData.*}, &.{value});
        defer f.CFRelease(change);
        const updated = f.SecItemUpdate(match, change);
        if (updated != errSecSuccess) return innerError(updated);
    }

    fn removeOnce(account: []const u8) Inner!void {
        const f = try frameworks();
        const svc = try f.string(service);
        defer f.CFRelease(svc);
        const acc = try f.string(account);
        defer f.CFRelease(acc);
        const match = try query(f, acc, svc, &.{}, &.{});
        defer f.CFRelease(match);
        const status = f.SecItemDelete(match);
        if (status != errSecSuccess and status != errSecItemNotFound) return innerError(status);
    }

    /// The accounts of every item first, then each item's bytes, one at a time: the Keychain
    /// does not hand out the bytes of every item in one answer.
    fn listOnce(gpa: std.mem.Allocator) (Inner || error{OutOfMemory})![]Item {
        const f = try frameworks();
        const svc = try f.string(service);
        defer f.CFRelease(svc);
        const all = try query(f, null, svc, &.{ f.kSecMatchLimit.*, f.kSecReturnAttributes.* }, &.{ f.kSecMatchLimitAll.*, f.kCFBooleanTrue.* });
        defer f.CFRelease(all);
        var found: CFTypeRef = null;
        const status = f.SecItemCopyMatching(all, &found);
        if (status == errSecItemNotFound) return gpa.alloc(Item, 0);
        if (status != errSecSuccess) return innerError(status);
        defer f.CFRelease(found);
        if (found == null or f.CFGetTypeID(found) != f.CFArrayGetTypeID()) return error.Unavailable;
        const n: usize = @intCast(f.CFArrayGetCount(found));
        var out: std.ArrayList(Item) = .empty;
        errdefer {
            for (out.items) |it| {
                std.crypto.secureZero(u8, it.data);
                gpa.free(it.data);
                gpa.free(it.account);
            }
            out.deinit(gpa);
        }
        for (0..n) |i| {
            const attrs = f.CFArrayGetValueAtIndex(found, @intCast(i));
            if (attrs == null or f.CFGetTypeID(attrs) != f.CFDictionaryGetTypeID()) return error.Unavailable;
            const acc = f.CFDictionaryGetValue(attrs, f.kSecAttrAccount.*);
            if (acc == null or f.CFGetTypeID(acc) != f.CFStringGetTypeID()) continue;
            var name_buf: [account_max + 1]u8 = undefined;
            // An account longer than Silo makes is not Silo's.
            if (f.CFStringGetCString(acc, &name_buf, name_buf.len, macos.kCFStringEncodingUTF8) == 0) continue;
            const name = std.mem.sliceTo(&name_buf, 0);
            const one = try query(f, acc, svc, &.{ f.kSecMatchLimit.*, f.kSecReturnData.* }, &.{ f.kSecMatchLimitOne.*, f.kCFBooleanTrue.* });
            defer f.CFRelease(one);
            var bytes_ref: CFTypeRef = null;
            const got = f.SecItemCopyMatching(one, &bytes_ref);
            if (got == errSecItemNotFound) continue;
            if (got != errSecSuccess) return innerError(got);
            defer f.CFRelease(bytes_ref);
            if (bytes_ref == null or f.CFGetTypeID(bytes_ref) != f.CFDataGetTypeID()) return error.Unavailable;
            const len: usize = @intCast(f.CFDataGetLength(bytes_ref));
            if (len > data_max) return error.Unavailable;
            const ptr = f.CFDataGetBytePtr(bytes_ref) orelse return error.Unavailable;
            const account = try gpa.dupe(u8, name);
            errdefer gpa.free(account);
            const copy = try gpa.dupe(u8, ptr[0..len]);
            errdefer {
                std.crypto.secureZero(u8, copy);
                gpa.free(copy);
            }
            try out.append(gpa, .{ .account = account, .data = copy });
        }
        return out.toOwnedSlice(gpa);
    }
};

/// Whether a program signed as `signing` may keep its items in the login Keychain when the data
/// protection Keychain refuses it: only a development build, signed ad hoc.
pub fn fallbackAllowed(signing: peer_auth.Signing) bool {
    return switch (signing) {
        .ad_hoc => true,
        .unknown, .unsigned, .signed, .invalid => false,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "the Keychain in memory keeps, replaces, removes and lists items, and its planted failures are named" {
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    const k = m.keychain();
    try k.put("a", "one");
    try k.put("b", "two");
    try k.put("a", "three");
    try testing.expectEqualStrings("three", m.get("a").?);
    try k.remove("b");
    try k.remove("b");
    const items = try k.list(testing.allocator);
    defer freeItems(testing.allocator, items);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("a", items[0].account);
    m.locked = true;
    try testing.expectError(error.Locked, k.put("c", "x"));
    try testing.expectError(error.Locked, k.list(testing.allocator));
    m.locked = false;
    m.refuse_writes = true;
    try testing.expectError(error.Unavailable, k.put("c", "x"));
    try testing.expectError(error.Unavailable, k.put("", "x"));
}

test "the account and data limits hold for every Keychain" {
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    const k = m.keychain();
    const long: [account_max + 1]u8 = @splat('a');
    try testing.expectError(error.Unavailable, k.put(&long, "x"));
    const big: [data_max + 1]u8 = @splat(0);
    try testing.expectError(error.Unavailable, k.put("a", &big));
}

test "only a build signed ad hoc keeps its items in the login Keychain, and a Keychain in memory says where it keeps them" {
    try testing.expect(fallbackAllowed(.ad_hoc));
    for ([_]peer_auth.Signing{ .unknown, .unsigned, .signed, .invalid }) |s| try testing.expect(!fallbackAllowed(s));
    var m: Memory = .init(testing.allocator);
    defer m.deinit();
    try testing.expectEqual(Store.memory, m.keychain().store());
    m.said_store = .login;
    try testing.expectEqual(Store.login, m.keychain().store());
}
