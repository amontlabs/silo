//! The Mac's own frameworks, Security and CoreFoundation, opened at run time: the engine links
//! neither, and a build off a Mac needs neither. The Keychain (`keychain.zig`) and the identity
//! of a peer (`peer_auth.zig`) call them through `Frameworks`.

const std = @import("std");
const sys = @import("sys.zig");

pub const CFTypeRef = ?*const anyopaque;
pub const CFIndex = isize;
pub const OSStatus = i32;

pub const kCFStringEncodingUTF8: u32 = 0x08000100;
pub const kCFNumberSInt32Type: CFIndex = 3;

/// Opened once, under a lock, and kept: engines of one process (tests run several) never see a
/// table half filled.
var opened: ?Frameworks = null;
var opened_lock: sys.Mutex = .{};

pub fn frameworks() error{Unavailable}!*const Frameworks {
    opened_lock.lock();
    defer opened_lock.unlock();
    if (opened == null) opened = try Frameworks.open();
    return &opened.?;
}

/// Security.framework and CoreFoundation, opened at run time: the engine links neither, and a
/// build off a Mac needs neither.
pub const Frameworks = struct {
    cf: std.DynLib,
    sec: std.DynLib,

    CFRelease: *const fn (CFTypeRef) callconv(.c) void,
    CFDictionaryCreate: *const fn (CFTypeRef, [*]const CFTypeRef, [*]const CFTypeRef, CFIndex, *const anyopaque, *const anyopaque) callconv(.c) CFTypeRef,
    CFDictionaryGetValue: *const fn (CFTypeRef, CFTypeRef) callconv(.c) CFTypeRef,
    CFStringCreateWithBytes: *const fn (CFTypeRef, [*]const u8, CFIndex, u32, u8) callconv(.c) CFTypeRef,
    CFStringGetCString: *const fn (CFTypeRef, [*]u8, CFIndex, u32) callconv(.c) u8,
    CFDataCreate: *const fn (CFTypeRef, [*]const u8, CFIndex) callconv(.c) CFTypeRef,
    CFDataGetLength: *const fn (CFTypeRef) callconv(.c) CFIndex,
    CFDataGetBytePtr: *const fn (CFTypeRef) callconv(.c) ?[*]const u8,
    CFArrayGetCount: *const fn (CFTypeRef) callconv(.c) CFIndex,
    CFArrayGetValueAtIndex: *const fn (CFTypeRef, CFIndex) callconv(.c) CFTypeRef,
    CFGetTypeID: *const fn (CFTypeRef) callconv(.c) usize,
    CFArrayGetTypeID: *const fn () callconv(.c) usize,
    CFDictionaryGetTypeID: *const fn () callconv(.c) usize,
    CFDataGetTypeID: *const fn () callconv(.c) usize,
    CFStringGetTypeID: *const fn () callconv(.c) usize,
    kCFTypeDictionaryKeyCallBacks: *const anyopaque,
    kCFTypeDictionaryValueCallBacks: *const anyopaque,
    kCFBooleanTrue: *const CFTypeRef,

    SecItemAdd: *const fn (CFTypeRef, ?*CFTypeRef) callconv(.c) OSStatus,
    SecItemUpdate: *const fn (CFTypeRef, CFTypeRef) callconv(.c) OSStatus,
    SecItemDelete: *const fn (CFTypeRef) callconv(.c) OSStatus,
    SecItemCopyMatching: *const fn (CFTypeRef, *CFTypeRef) callconv(.c) OSStatus,
    kSecClass: *const CFTypeRef,
    kSecClassGenericPassword: *const CFTypeRef,
    kSecAttrService: *const CFTypeRef,
    kSecAttrAccount: *const CFTypeRef,
    kSecValueData: *const CFTypeRef,
    kSecAttrAccessible: *const CFTypeRef,
    kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: *const CFTypeRef,
    kSecUseDataProtectionKeychain: *const CFTypeRef,
    kSecMatchLimit: *const CFTypeRef,
    kSecMatchLimitAll: *const CFTypeRef,
    kSecMatchLimitOne: *const CFTypeRef,
    kSecReturnAttributes: *const CFTypeRef,
    kSecReturnData: *const CFTypeRef,

    SecCodeCopyGuestWithAttributes: *const fn (CFTypeRef, CFTypeRef, u32, *CFTypeRef) callconv(.c) OSStatus,
    SecCodeCopySigningInformation: *const fn (CFTypeRef, u32, *CFTypeRef) callconv(.c) OSStatus,
    SecCodeCheckValidity: *const fn (CFTypeRef, u32, CFTypeRef) callconv(.c) OSStatus,
    kSecGuestAttributeAudit: *const CFTypeRef,
    kSecCodeInfoTeamIdentifier: *const CFTypeRef,
    kSecCodeInfoIdentifier: *const CFTypeRef,
    kSecCodeInfoFlags: *const CFTypeRef,
    CFNumberGetValue: *const fn (CFTypeRef, CFIndex, *anyopaque) callconv(.c) u8,
    SecCodeCopySelf: *const fn (u32, *CFTypeRef) callconv(.c) OSStatus,
    kSecUseAuthenticationUI: *const CFTypeRef,
    kSecUseAuthenticationUIFail: *const CFTypeRef,
    CFDataCreateWithBytesNoCopy: *const fn (CFTypeRef, [*]const u8, CFIndex, CFTypeRef) callconv(.c) CFTypeRef,
    kCFAllocatorNull: *const CFTypeRef,
    SecCodeCopyPath: *const fn (CFTypeRef, u32, *CFTypeRef) callconv(.c) OSStatus,
    CFURLGetFileSystemRepresentation: *const fn (CFTypeRef, u8, [*]u8, CFIndex) callconv(.c) u8,
    CFNumberGetTypeID: *const fn () callconv(.c) usize,

    /// Opens both frameworks and finds every function and constant used. Nothing is asked of
    /// the Keychain or of any process: a test may call it.
    pub fn open() error{Unavailable}!Frameworks {
        if (!sys.is_darwin) return error.Unavailable;
        var f: Frameworks = undefined;
        f.cf = std.DynLib.open("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation") catch |err| switch (err) {
            else => return error.Unavailable,
        };
        errdefer f.cf.close();
        f.sec = std.DynLib.open("/System/Library/Frameworks/Security.framework/Security") catch |err| switch (err) {
            else => return error.Unavailable,
        };
        errdefer f.sec.close();
        const info = @typeInfo(Frameworks).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (comptime (std.mem.eql(u8, name, "cf") or std.mem.eql(u8, name, "sec"))) continue;
            const lib = if (comptime (std.mem.startsWith(u8, name, "kCF") or std.mem.startsWith(u8, name, "CF"))) &f.cf else &f.sec;
            @field(f, name) = lib.lookup(T, name) orelse return error.Unavailable;
        }
        return f;
    }

    pub fn close(f: *Frameworks) void {
        f.sec.close();
        f.cf.close();
    }

    pub fn string(f: *const Frameworks, text: []const u8) error{Unavailable}!CFTypeRef {
        return f.CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), kCFStringEncodingUTF8, 0) orelse error.Unavailable;
    }

    pub fn data(f: *const Frameworks, bytes: []const u8) error{Unavailable}!CFTypeRef {
        return f.CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse error.Unavailable;
    }

    pub fn dict(f: *const Frameworks, keys: []const CFTypeRef, values: []const CFTypeRef) error{Unavailable}!CFTypeRef {
        return f.CFDictionaryCreate(null, keys.ptr, values.ptr, @intCast(keys.len), f.kCFTypeDictionaryKeyCallBacks, f.kCFTypeDictionaryValueCallBacks) orelse error.Unavailable;
    }
};

test "on a Mac both frameworks open and every function and constant is found; nothing is asked of them" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var f = try Frameworks.open();
    defer f.close();
    const s = try f.string("silo");
    f.CFRelease(s);
}
