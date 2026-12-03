//! Who is on the other end of the engine's socket (`who-can-call-the-engine-v2`): the peer's
//! audit token, as the kernel gives it (`LOCAL_PEERTOKEN`), never what a call says, and the
//! program it names: its path and how its code is signed. A program signed ad hoc, as every
//! development build is, is said to be `ad_hoc`, and never claims more.
//!
//! The engine records who called as a fact. The challenge below is the check every message after
//! the welcome carries: the engine reads the peer's token, sends a random nonce in its welcome,
//! and takes a message only when its header echoes the nonce and the token read again after it
//! arrived is the same, byte for byte, so a program that `exec`s another, or exits and leaves its
//! socket to another, after the first read is refused.

const std = @import("std");
const sys = @import("sys.zig");
const macos = @import("macos.zig");

const c = std.c;
const CFTypeRef = macos.CFTypeRef;

/// The kernel's audit token of a process: eight words, the fifth its user and the sixth its
/// process id.
pub const AuditToken = [8]u32;

/// How the peer's code is signed.
pub const Signing = enum {
    /// Its signature could not be read: an engine off a Mac, or a process gone.
    unknown,
    /// Not signed at all.
    unsigned,
    /// Signed ad hoc, with no identity: a development build. Nothing about who made it.
    ad_hoc,
    /// Signed, and its code checked valid against its signature: its team named when it has one
    /// (code of the system has none).
    signed,
    /// Signed, and its code does not check valid against its signature: changed since, or not
    /// what it says. Nothing it claims, its team included, is taken.
    invalid,

    pub fn name(s: Signing) []const u8 {
        return @tagName(s);
    }
};

pub const path_max = 1024;
pub const team_max = 32;
pub const identifier_max = 128;

/// What the engine knows of a peer, read from the kernel and the peer's code. Fixed in size:
/// reading it allocates nothing.
pub const Identity = struct {
    /// Whether the kernel gave a token: false off a Mac, and for a socket that is not a peer's.
    known: bool = false,
    token: AuditToken = @splat(0),
    pid: u32 = 0,
    path_buf: [path_max]u8 = undefined,
    path_len: u16 = 0,
    signing: Signing = .unknown,
    team_buf: [team_max]u8 = undefined,
    team_len: u8 = 0,
    identifier_buf: [identifier_max]u8 = undefined,
    identifier_len: u8 = 0,
    /// Whether the peer's code checked valid against its own signature when it was read.
    valid: bool = false,

    pub fn path(id: *const Identity) ?[]const u8 {
        return if (id.path_len == 0) null else id.path_buf[0..id.path_len];
    }

    pub fn team(id: *const Identity) ?[]const u8 {
        return if (id.team_len == 0) null else id.team_buf[0..id.team_len];
    }

    pub fn identifier(id: *const Identity) ?[]const u8 {
        return if (id.identifier_len == 0) null else id.identifier_buf[0..id.identifier_len];
    }

    pub fn setPath(id: *Identity, p: []const u8) void {
        const n = @min(p.len, path_max);
        @memcpy(id.path_buf[0..n], p[0..n]);
        id.path_len = @intCast(n);
    }

    pub fn setTeam(id: *Identity, t: []const u8) void {
        const n = @min(t.len, team_max);
        @memcpy(id.team_buf[0..n], t[0..n]);
        id.team_len = @intCast(n);
    }

    pub fn setIdentifier(id: *Identity, t: []const u8) void {
        const n = @min(t.len, identifier_max);
        @memcpy(id.identifier_buf[0..n], t[0..n]);
        id.identifier_len = @intCast(n);
    }
};

// ---------------------------------------------------------------------------------------------
// The challenge
// ---------------------------------------------------------------------------------------------

pub const nonce_size = 32;

/// A challenge sent to a peer: a random nonce, and the token read before it was sent.
pub const Challenge = struct {
    nonce: [nonce_size]u8,
    token: AuditToken,

    /// A challenge to the peer whose token is `token`. No nonce is made without the system's
    /// random bytes.
    pub fn begin(ops: *const sys.Sys, token: AuditToken) sys.EntropyError!Challenge {
        var ch: Challenge = .{ .nonce = undefined, .token = token };
        try ops.randomBytes(&ch.nonce);
        return ch;
    }

    /// Whether a call is taken: it echoes the nonce, and the peer's token read again after the
    /// call is the one read before the nonce was sent, byte for byte. A token that cannot be
    /// read again refuses the call.
    pub fn accepts(ch: *const Challenge, echoed: *const [nonce_size]u8, token_after: ?AuditToken) bool {
        const after = token_after orelse return false;
        const same_nonce = std.crypto.timing_safe.eql([nonce_size]u8, ch.nonce, echoed.*);
        const same_token = std.mem.eql(u32, &ch.token, &after);
        return same_nonce and same_token;
    }
};

// ---------------------------------------------------------------------------------------------
// The real machine
// ---------------------------------------------------------------------------------------------

/// `SOL_LOCAL` and `LOCAL_PEERTOKEN`, from `<sys/un.h>`.
const sol_local: c_int = 0;
const local_peertoken: c_int = 0x006;
/// `kSecCSSigningInformation` and `kSecCodeSignatureAdhoc`.
const signing_information: u32 = 1 << 1;
const signature_adhoc: u32 = 0x0002;

extern "c" fn proc_pidpath(pid: c_int, buf: [*]u8, size: u32) c_int;

/// The audit token of the peer of the Unix socket `fd`, or null off a Mac or when the kernel
/// gives none.
pub fn peerToken(fd: sys.Fd) ?AuditToken {
    if (comptime !sys.is_darwin) return null;
    var token: AuditToken = undefined;
    var len: c.socklen_t = @sizeOf(AuditToken);
    if (c.getsockopt(fd, sol_local, local_peertoken, std.mem.asBytes(&token), &len) != 0) return null;
    if (len != @sizeOf(AuditToken)) return null;
    return token;
}

/// What was read of a peer, kept by its audit token: the kernel gives every process, and every
/// program a process `exec`s, a token of its own, so an identity read once is the same for every
/// later connection of that token. A few are kept, the oldest given up first.
const Cache = struct {
    mutex: sys.Mutex = .{},
    entries: [16]Identity = @splat(.{}),
    next: usize = 0,
    hits: u64 = 0,

    fn get(self: *Cache, token: *const AuditToken, out: *Identity) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (&self.entries) |*e| if (e.known and std.mem.eql(u32, &e.token, token)) {
            out.* = e.*;
            self.hits += 1;
            return true;
        };
        return false;
    }

    fn put(self: *Cache, id: *const Identity) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.entries[self.next] = id.*;
        self.next = (self.next + 1) % self.entries.len;
    }
};

var cache: Cache = .{};

/// Fills `out` with what the kernel and the peer's code say of the peer of `fd`. What cannot be
/// read is left unknown: the identity never claims more than was read.
pub fn identify(fd: sys.Fd, out: *Identity) void {
    out.* = .{};
    const token = peerToken(fd) orelse return;
    if (cache.get(&token, out)) return;
    out.known = true;
    out.token = token;
    out.pid = token[5];
    readSigning(&token, out);
    // The path the code was loaded from, bound to the token; else the one the process id
    // names now, which a process that ended may have handed on.
    if (out.path_len == 0) if (comptime sys.is_darwin) {
        var buf: [4 * path_max]u8 = undefined;
        const n = proc_pidpath(@intCast(out.pid), &buf, buf.len);
        if (n > 0) out.setPath(buf[0..@intCast(n)]);
    };
    // Only what was read whole is kept: a reading Security.framework failed is tried again at
    // the next connection of the token, never handed out from the cache for good.
    switch (out.signing) {
        .unsigned, .ad_hoc, .signed, .invalid => cache.put(out),
        .unknown => {},
    }
}

/// How a peer's code is signed, from what its signature says and whether it checked valid.
pub fn classify(read: struct { has_identifier: bool, valid: bool, ad_hoc: bool }) Signing {
    if (!read.has_identifier) return .unsigned;
    if (!read.valid) return .invalid;
    if (read.ad_hoc) return .ad_hoc;
    return .signed;
}

/// How this process's own code is signed: what the Keychain asks of it before it keeps items
/// anywhere but where a signed build keeps them.
pub fn selfSigning() Signing {
    const f = macos.frameworks() catch return .unknown;
    var code: CFTypeRef = null;
    if (f.SecCodeCopySelf(0, &code) != 0 or code == null) return .unknown;
    defer f.CFRelease(code);
    var id: Identity = .{};
    signingOf(f, code, &id);
    return id.signing;
}

/// How the code of the process `token` names is signed, and the path it was loaded from,
/// through Security.framework.
fn readSigning(token: *const AuditToken, out: *Identity) void {
    const f = macos.frameworks() catch return;
    const token_data = f.data(std.mem.asBytes(token)) catch return;
    defer f.CFRelease(token_data);
    const attrs = f.dict(&.{f.kSecGuestAttributeAudit.*}, &.{token_data}) catch return;
    defer f.CFRelease(attrs);
    var code: CFTypeRef = null;
    if (f.SecCodeCopyGuestWithAttributes(null, attrs, 0, &code) != 0 or code == null) return;
    defer f.CFRelease(code);
    var url: CFTypeRef = null;
    if (f.SecCodeCopyPath(code, 0, &url) == 0 and url != null) {
        defer f.CFRelease(url);
        var buf: [4 * path_max]u8 = undefined;
        if (f.CFURLGetFileSystemRepresentation(url, 1, &buf, buf.len) != 0) out.setPath(std.mem.sliceTo(&buf, 0));
    }
    signingOf(f, code, out);
}

/// How the running code `code` is signed.
fn signingOf(f: *const macos.Frameworks, code: CFTypeRef, out: *Identity) void {
    // The running code's validity, as the kernel keeps it page by page: a dynamic check, which
    // never hashes the resources of a bundle again on the engine's one thread.
    out.valid = f.SecCodeCheckValidity(code, 0, null) == 0;
    var info: CFTypeRef = null;
    if (f.SecCodeCopySigningInformation(code, signing_information, &info) != 0 or info == null) return;
    defer f.CFRelease(info);
    const identifier_ref = f.CFDictionaryGetValue(info, f.kSecCodeInfoIdentifier.*);
    const has_identifier = identifier_ref != null and f.CFGetTypeID(identifier_ref) == f.CFStringGetTypeID();
    // One too long to keep is still an identifier: the code is signed.
    if (stringOf(f, identifier_ref)) |t| out.setIdentifier(t.slice());
    const flags_ref = f.CFDictionaryGetValue(info, f.kSecCodeInfoFlags.*);
    var flags: u32 = 0;
    const has_flags = flags_ref != null and f.CFGetTypeID(flags_ref) == f.CFNumberGetTypeID() and
        f.CFNumberGetValue(flags_ref, macos.kCFNumberSInt32Type, &flags) != 0;
    out.signing = classify(.{ .has_identifier = has_identifier, .valid = out.valid, .ad_hoc = has_flags and flags & signature_adhoc != 0 });
    switch (out.signing) {
        .signed => if (stringOf(f, f.CFDictionaryGetValue(info, f.kSecCodeInfoTeamIdentifier.*))) |t| out.setTeam(t.slice()),
        .unknown, .unsigned, .ad_hoc, .invalid => {},
    }
}

const Text = struct {
    buf: [identifier_max + 1]u8 = undefined,
    len: usize = 0,

    fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
};

fn stringOf(f: *const macos.Frameworks, ref: CFTypeRef) ?Text {
    if (ref == null or f.CFGetTypeID(ref) != f.CFStringGetTypeID()) return null;
    var t: Text = .{};
    if (f.CFStringGetCString(ref, &t.buf, t.buf.len, macos.kCFStringEncodingUTF8) == 0) return null;
    t.len = std.mem.indexOfScalar(u8, &t.buf, 0) orelse return null;
    return t;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a challenge takes a call only with its nonce echoed and the same token read again" {
    const token: AuditToken = .{ 1, 501, 20, 501, 20, 4242, 100000, 7 };
    var ch: Challenge = .{ .nonce = @splat(3), .token = token };
    var echoed = ch.nonce;
    try testing.expect(ch.accepts(&echoed, token));
    // A process that exec'd another, or a new process on the socket: another token.
    var other = token;
    other[7] += 1;
    try testing.expect(!ch.accepts(&echoed, other));
    try testing.expect(!ch.accepts(&echoed, null));
    echoed[0] ^= 1;
    try testing.expect(!ch.accepts(&echoed, token));
    ch = try Challenge.begin(&sys.real, token);
    try testing.expect(!std.mem.allEqual(u8, &ch.nonce, 0));
}

test "the peer of a socket pair of this process is this process, with its path, and its signing is said as read" {
    if (!sys.is_darwin) return error.SkipZigTest;
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    defer for (fds) |fd| sys.close(fd);
    var id: Identity = .{};
    identify(fds[0], &id);
    try testing.expect(id.known);
    try testing.expectEqual(@as(u32, @intCast(c.getpid())), id.pid);
    var self_buf: [4 * path_max]u8 = undefined;
    const n = proc_pidpath(c.getpid(), &self_buf, self_buf.len);
    try testing.expect(n > 0);
    try testing.expectEqualStrings(self_buf[0..@intCast(n)], id.path().?);
    // A test binary is signed ad hoc by the linker, or not at all: never with a team.
    switch (id.signing) {
        .ad_hoc, .unsigned, .unknown => try testing.expect(id.team() == null),
        .signed, .invalid => return error.TestUnexpectedResult,
    }
    // Read again: from what was kept for its token.
    const hits = cache.hits;
    var again: Identity = .{};
    identify(fds[1], &again);
    try testing.expectEqual(hits + 1, cache.hits);
    try testing.expectEqualStrings(id.path().?, again.path().?);
}

test "this process, a test signed by the linker, is signed ad hoc or not at all" {
    if (!sys.is_darwin) return error.SkipZigTest;
    switch (selfSigning()) {
        .ad_hoc, .unsigned => {},
        .unknown, .signed, .invalid => return error.TestUnexpectedResult,
    }
}

test "a peer's code is said signed only when it checks valid, and an identifier too long to keep is still an identifier" {
    try testing.expectEqual(Signing.unsigned, classify(.{ .has_identifier = false, .valid = true, .ad_hoc = false }));
    try testing.expectEqual(Signing.unsigned, classify(.{ .has_identifier = false, .valid = false, .ad_hoc = false }));
    try testing.expectEqual(Signing.invalid, classify(.{ .has_identifier = true, .valid = false, .ad_hoc = false }));
    try testing.expectEqual(Signing.invalid, classify(.{ .has_identifier = true, .valid = false, .ad_hoc = true }));
    try testing.expectEqual(Signing.ad_hoc, classify(.{ .has_identifier = true, .valid = true, .ad_hoc = true }));
    try testing.expectEqual(Signing.signed, classify(.{ .has_identifier = true, .valid = true, .ad_hoc = false }));
}
