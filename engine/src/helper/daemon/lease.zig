//! A computer's lease: the one file, written by the engine and read by the computer's helper, that
//! says which helper generation may run the computer, with which network policy, disk and
//! secrets (`computers-linux-main-on-a-mac`, rules 2, 3, 5, 10, 11 and 12).
//!
//! The lease is written whole and durably: a new file, flushed (`F_FULLFSYNC` on macOS), renamed
//! over the old one, and the directory flushed (`sys.writeFileAtomic`). A reader sees the old
//! lease or the new one, never half of one, and a lease the engine acted on survives a power cut.
//!
//! Its format is binary, little endian, and ends with a CRC-32 of everything before it:
//!
//!   magic "SILOLEAS" (8), version u16, flags u16 (bit 0: run), computer u64, generation u64,
//!   effect u64, fence_effect u64, disk u64, policy_epoch u64, mode u8, host count u8,
//!   secret count u8, a zero byte, each host as its length (u8) and bytes, each secret ref
//!   (u64), crc32 u32.
//!
//! A start being given up is recorded by its fence: `run = false` with the start's effect in
//! `fence_effect`, written and flushed before the engine reads the lock (rule 10). The fence is
//! never proof that the helper is gone: `isDead` says so only on a free lock, or on a lease that
//! says not to run while no start is being given up (`Dead == Free \/ (~lease.run /\ ~Giving)`).

const std = @import("std");
const io = @import("io");
const lock = @import("lock.zig");

const sys = io.sys;

/// The name of the lease file in a computer's folder.
pub const file_name = "lease";

pub const magic = "SILOLEAS".*;
pub const version: u16 = 1;

/// Hosts a limited computer may reach, at most.
pub const hosts_max = 32;
/// The longest host name DNS allows.
pub const host_len_max = 253;
/// Secrets attached to one computer, at most.
pub const secrets_max = 32;

/// The longest lease the format allows.
/// Magic, version, flags, six u64 fields, mode and three counts, the hosts, the secrets, the CRC.
pub const encoded_max = 8 + 2 + 2 + 8 * 6 + 4 + hosts_max * (1 + host_len_max) + secrets_max * 8 + 4;

/// A computer's network mode, from the narrowest to the widest.
pub const Mode = enum(u8) {
    closed = 0,
    limited = 1,
    open = 2,

    /// How much a mode lets through: a mode is narrower than another when its width is smaller.
    pub fn width(m: Mode) u8 {
        return switch (m) {
            .closed => 0,
            .limited => 1,
            .open => 2,
        };
    }
};

/// The hosts of a limited computer: names, each at most `host_len_max` bytes, kept in order.
pub const Hosts = struct {
    len: u8 = 0,
    lens: [hosts_max]u8 = @splat(0),
    names: [hosts_max][host_len_max]u8 = undefined,

    pub const AddError = error{ TooManyHosts, BadHost };

    pub fn add(h: *Hosts, name: []const u8) AddError!void {
        if (!validHost(name)) return error.BadHost;
        if (h.contains(name)) return;
        if (h.len >= hosts_max) return error.TooManyHosts;
        @memcpy(h.names[h.len][0..name.len], name);
        h.lens[h.len] = @intCast(name.len);
        h.len += 1;
    }

    pub fn get(h: *const Hosts, i: usize) []const u8 {
        return h.names[i][0..h.lens[i]];
    }

    pub fn contains(h: *const Hosts, name: []const u8) bool {
        var i: usize = 0;
        while (i < h.len) : (i += 1) {
            if (std.mem.eql(u8, h.get(i), name)) return true;
        }
        return false;
    }

    /// Whether every host of `h` is one of `other`.
    pub fn within(h: *const Hosts, other: *const Hosts) bool {
        var i: usize = 0;
        while (i < h.len) : (i += 1) {
            if (!other.contains(h.get(i))) return false;
        }
        return true;
    }
};

/// A host name as a lease holds it: 1 to 253 bytes of lowercase letters, digits, `-` and `.`.
pub fn validHost(name: []const u8) bool {
    if (name.len == 0 or name.len > host_len_max) return false;
    for (name) |b| {
        const ok = (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') or b == '-' or b == '.';
        if (!ok) return false;
    }
    return true;
}

/// A network policy: the mode, the hosts of a limited computer, and the epoch that names it. A
/// policy with a larger epoch is newer; epochs only grow.
pub const Policy = struct {
    epoch: u64 = 0,
    mode: Mode = .closed,
    hosts: Hosts = .{},

    /// Whether the policy lets a connection to `host` through.
    pub fn allows(p: *const Policy, host: []const u8) bool {
        return switch (p.mode) {
            .closed => false,
            .limited => p.hosts.contains(host),
            .open => true,
        };
    }

    /// Whether `p` lets through anything `other` does not.
    pub fn widerThan(p: *const Policy, other: *const Policy) bool {
        if (p.mode.width() != other.mode.width()) return p.mode.width() > other.mode.width();
        return switch (p.mode) {
            .closed, .open => false,
            .limited => !p.hosts.within(&other.hosts),
        };
    }
};

/// The newer of two policies, by epoch: what a helper that starts gvproxy again gives it
/// (`GvLease`: the newer of the epoch it applies and its lease file's).
pub fn newer(a: *const Policy, b: *const Policy) *const Policy {
    return if (b.epoch > a.epoch) b else a;
}

pub const Lease = struct {
    /// The computer's id: random, 64 bits, never 0, never given twice (rule 11, A3).
    computer: u64,
    /// The helper generation the lease names. A generation is started at most once.
    generation: u64 = 0,
    /// Whether the named helper may run the computer. False with `fence_effect` set: a start
    /// being given up, or given up.
    run: bool = false,
    /// The effect that wrote the lease last: an older command changes nothing (rule 3).
    effect: u64 = 0,
    /// The effect of the start a fence gives up; 0 when the lease holds no fence.
    fence_effect: u64 = 0,
    /// The effect of the restore whose disk swap the computer runs on (rule 5); 0: the first disk.
    disk: u64 = 0,
    policy: Policy = .{},
    secrets: [secrets_max]u64 = @splat(0),
    secret_count: u8 = 0,

    /// Whether the lease lets helper `generation` of `computer` run.
    pub fn names(l: *const Lease, computer: u64, generation: u64) bool {
        return l.run and l.computer == computer and l.generation == generation;
    }

    /// Whether the lease attaches the secret `ref`.
    pub fn attaches(l: *const Lease, ref: u64) bool {
        for (l.secrets[0..l.secret_count]) |s| {
            if (s == ref) return true;
        }
        return false;
    }

    /// The lease with a start's fence: not to run, with the effect of the start given up.
    pub fn fenced(l: Lease, start_effect: u64) Lease {
        var f = l;
        f.run = false;
        f.fence_effect = start_effect;
        if (start_effect > f.effect) f.effect = start_effect;
        return f;
    }
};

/// Whether a helper is proved gone: its lock is free, or the lease says not to run while no
/// start is being given up. The fence of a start being given up is never that proof: a helper
/// may still hold the lock under it, having read the lease before it was fenced.
pub fn isDead(lock_free: bool, lease_run: bool, giving_up: bool) bool {
    return lock_free or (!lease_run and !giving_up);
}

pub const DecodeError = error{ Truncated, BadMagic, BadVersion, BadChecksum, BadField, TooLong };

/// Encodes `l` into `buf`, which holds `encoded_max` bytes.
pub fn encode(l: *const Lease, buf: *[encoded_max]u8) []const u8 {
    var w: usize = 0;
    put(buf, &w, &magic);
    putInt(u16, buf, &w, version);
    putInt(u16, buf, &w, @intFromBool(l.run));
    putInt(u64, buf, &w, l.computer);
    putInt(u64, buf, &w, l.generation);
    putInt(u64, buf, &w, l.effect);
    putInt(u64, buf, &w, l.fence_effect);
    putInt(u64, buf, &w, l.disk);
    putInt(u64, buf, &w, l.policy.epoch);
    putInt(u8, buf, &w, @backingInt(l.policy.mode));
    putInt(u8, buf, &w, l.policy.hosts.len);
    putInt(u8, buf, &w, l.secret_count);
    putInt(u8, buf, &w, 0);
    var i: usize = 0;
    while (i < l.policy.hosts.len) : (i += 1) {
        const h = l.policy.hosts.get(i);
        putInt(u8, buf, &w, @intCast(h.len));
        put(buf, &w, h);
    }
    for (l.secrets[0..l.secret_count]) |s| putInt(u64, buf, &w, s);
    putInt(u32, buf, &w, std.hash.Crc32.hash(buf[0..w]));
    return buf[0..w];
}

fn put(buf: []u8, w: *usize, bytes: []const u8) void {
    @memcpy(buf[w.*..][0..bytes.len], bytes);
    w.* += bytes.len;
}

fn putInt(comptime T: type, buf: []u8, w: *usize, v: T) void {
    std.mem.writeInt(T, buf[w.*..][0..@sizeOf(T)], v, .little);
    w.* += @sizeOf(T);
}

/// A reader of bytes that fails, never stops, on a short input.
const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) DecodeError![]const u8 {
        if (n > r.bytes.len - r.at) return error.Truncated;
        const s = r.bytes[r.at..][0..n];
        r.at += n;
        return s;
    }

    fn int(r: *Reader, comptime T: type) DecodeError!T {
        const s = try r.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
};

/// Decodes a lease. Any byte out of place is an error: a lease the helper cannot read whole is
/// one it does not run under.
pub fn decode(bytes: []const u8) DecodeError!Lease {
    if (bytes.len > encoded_max) return error.TooLong;
    if (bytes.len < 4) return error.Truncated;
    const body = bytes[0 .. bytes.len - 4];
    const sum = std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little);
    var r: Reader = .{ .bytes = body };
    if (!std.mem.eql(u8, try r.take(8), &magic)) return error.BadMagic;
    if (try r.int(u16) != version) return error.BadVersion;
    if (std.hash.Crc32.hash(body) != sum) return error.BadChecksum;
    const flags = try r.int(u16);
    if (flags > 1) return error.BadField;
    var l: Lease = .{ .computer = try r.int(u64) };
    if (l.computer == 0) return error.BadField;
    l.run = flags == 1;
    l.generation = try r.int(u64);
    l.effect = try r.int(u64);
    l.fence_effect = try r.int(u64);
    l.disk = try r.int(u64);
    l.policy.epoch = try r.int(u64);
    l.policy.mode = switch (try r.int(u8)) {
        0 => .closed,
        1 => .limited,
        2 => .open,
        else => return error.BadField,
    };
    const host_count = try r.int(u8);
    const secret_count = try r.int(u8);
    if (try r.int(u8) != 0) return error.BadField;
    if (host_count > hosts_max or secret_count > secrets_max) return error.BadField;
    var i: usize = 0;
    while (i < host_count) : (i += 1) {
        const n = try r.int(u8);
        const name = try r.take(n);
        l.policy.hosts.add(name) catch |err| switch (err) {
            error.BadHost, error.TooManyHosts => return error.BadField,
        };
    }
    // A name given twice is a lease the engine never writes.
    if (l.policy.hosts.len != host_count) return error.BadField;
    i = 0;
    while (i < secret_count) : (i += 1) {
        const s = try r.int(u64);
        if (s == 0 or l.attaches(s)) return error.BadField;
        l.secrets[i] = s;
        l.secret_count += 1;
    }
    if (r.at != body.len) return error.BadField;
    return l;
}

pub const WriteError = sys.WriteError || error{NameTooLong};
pub const ReadError = sys.OpenError || sys.ReadError || DecodeError;

/// Writes the lease into `dir` durably: once this returns, a power cut keeps it.
pub fn write(dir: [:0]const u8, l: *const Lease) WriteError!void {
    var buf: [encoded_max]u8 = undefined;
    try sys.writeFileAtomic(dir, file_name, encode(l, &buf));
}

/// Reads the lease of `dir`.
pub fn read(dir: [:0]const u8) ReadError!Lease {
    var path_buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, file_name }) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };
    const fd = try sys.open(path, .read);
    defer sys.close(fd);
    var buf: [encoded_max + 1]u8 = undefined;
    const n = try sys.preadFull(fd, &buf, 0);
    if (n > encoded_max) return error.TooLong;
    return decode(buf[0..n]);
}

/// How a start being given up ended its first step.
pub const GiveUp = enum {
    /// The lock was free once the fence was flushed: the start may be recorded as failed.
    failed,
    /// A helper holds the lock under the fence: it may run the computer still. The engine sends
    /// it "stop", and kills it once the start's deadline has passed; only a free lock ends this.
    helper_may_live,
};

/// Gives up a start (rule 10): writes and flushes the fence, `run = false` with the start's
/// effect, and only then reads the lock. Returns the fenced lease through `out`.
pub fn giveUpStart(dir: [:0]const u8, current: *const Lease, start_effect: u64, out: *Lease) (WriteError || lock.ProbeError)!GiveUp {
    out.* = current.fenced(start_effect);
    try write(dir, out);
    var path_buf: sys.PathBuf = undefined;
    const lock_path = sys.pathZ(&path_buf, "{s}/{s}", .{ dir, lock.file_name }) catch |err| switch (err) {
        error.NameTooLong => return error.NameTooLong,
    };
    return if (try lock.probeFree(lock_path)) .failed else .helper_may_live;
}

/// A new computer id: 64 random bits, never 0 (rule 11, A3). No two histories give the same one,
/// even after the engine loses its record.
pub fn newComputerId() sys.EntropyError!u64 {
    while (true) {
        var b: [8]u8 = undefined;
        try sys.randomBytes(&b);
        const id = std.mem.readInt(u64, &b, .little);
        if (id != 0) return id;
    }
}

/// The folder of computer `id`, under the engine's computers directory.
pub fn folderName(buf: *[18]u8, id: u64) []const u8 {
    buf[0..2].* = "c-".*;
    hex16(buf[2..18], id);
    return buf;
}

/// `id` as 16 lowercase hex digits.
pub fn hex16(out: *[16]u8, id: u64) void {
    const digits = "0123456789abcdef";
    var v = id;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        out[i] = digits[@as(usize, @intCast(v & 0xf))];
        v >>= 4;
    }
}

const testing = std.testing;

fn sampleLease() !Lease {
    var l: Lease = .{ .computer = 0x1234_5678_9abc_def0, .generation = 3, .run = true, .effect = 9, .disk = 4 };
    l.policy = .{ .epoch = 7, .mode = .limited };
    try l.policy.hosts.add("api.example.com");
    try l.policy.hosts.add("h2");
    l.secrets[0] = 11;
    l.secrets[1] = 12;
    l.secret_count = 2;
    return l;
}

test "a lease reads back as it was written, and every cut or flipped byte is refused" {
    const l = try sampleLease();
    var buf: [encoded_max]u8 = undefined;
    const bytes = encode(&l, &buf);
    const back = try decode(bytes);
    try testing.expectEqual(l.computer, back.computer);
    try testing.expectEqual(l.generation, back.generation);
    try testing.expect(back.run);
    try testing.expectEqual(l.policy.epoch, back.policy.epoch);
    try testing.expect(back.policy.allows("h2"));
    try testing.expect(!back.policy.allows("h3"));
    try testing.expect(back.attaches(12));
    var n: usize = 0;
    while (n < bytes.len) : (n += 1) {
        try testing.expect(std.meta.isError(decode(bytes[0..n])));
        var copy = buf;
        copy[n] ^= 0x40;
        try testing.expect(std.meta.isError(decode(copy[0..bytes.len])));
    }
}

test "random bytes never pass as a lease and never stop the reader" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    var buf: [encoded_max + 8]u8 = undefined;
    var i: usize = 0;
    while (i < 20_000) : (i += 1) {
        const n = r.uintAtMost(usize, buf.len);
        r.bytes(buf[0..n]);
        // Half the inputs start as a lease does, so the reader goes past its magic.
        if (n >= 10 and r.boolean()) {
            @memcpy(buf[0..8], &magic);
            std.mem.writeInt(u16, buf[8..10], version, .little);
        }
        try testing.expect(std.meta.isError(decode(buf[0..n])));
    }
}

test "the fence of a start being given up is never proof that its helper is gone" {
    // A free lock is proof, whatever the lease says.
    try testing.expect(isDead(true, true, true));
    try testing.expect(isDead(true, false, true));
    // A fenced lease while the start is being given up is not.
    try testing.expect(!isDead(false, false, true));
    // A lease that says to run is not.
    try testing.expect(!isDead(false, true, false));
    // A lease that says not to run, with no start being given up, is.
    try testing.expect(isDead(false, false, false));
    const l = try sampleLease();
    const f = l.fenced(20);
    try testing.expect(!f.run);
    try testing.expectEqual(@as(u64, 20), f.fence_effect);
    try testing.expect(!f.names(l.computer, l.generation));
    try testing.expect(l.names(l.computer, l.generation));
    try testing.expect(!l.names(l.computer, l.generation + 1));
    try testing.expect(!l.names(l.computer + 1, l.generation));
}

test "a policy is wider than another only when it lets more through, and newer takes the epoch" {
    var closed: Policy = .{ .epoch = 5, .mode = .closed };
    var limited: Policy = .{ .epoch = 4, .mode = .limited };
    try limited.hosts.add("a");
    var limited2: Policy = .{ .epoch = 6, .mode = .limited };
    try limited2.hosts.add("a");
    try limited2.hosts.add("b");
    const open: Policy = .{ .epoch = 1, .mode = .open };
    try testing.expect(limited.widerThan(&closed));
    try testing.expect(!closed.widerThan(&limited));
    try testing.expect(limited2.widerThan(&limited));
    try testing.expect(!limited.widerThan(&limited2));
    try testing.expect(open.widerThan(&limited2));
    try testing.expectEqual(@as(u64, 5), newer(&limited, &closed).epoch);
    try testing.expectEqual(@as(u64, 5), newer(&closed, &limited).epoch);
    closed.epoch = 4;
    // At the same epoch the first is kept.
    try testing.expectEqual(Mode.limited, newer(&limited, &closed).mode);
    try testing.expectError(error.BadHost, limited.hosts.add("Bad Host"));
    try testing.expectError(error.BadHost, limited.hosts.add(""));
}

test "a computer id is never 0, and its folder holds all of it" {
    var seen: [64]u64 = undefined;
    for (&seen, 0..) |*s, i| {
        s.* = try newComputerId();
        try testing.expect(s.* != 0);
        for (seen[0..i]) |o| try testing.expect(o != s.*);
    }
    var buf: [18]u8 = undefined;
    try testing.expectEqualStrings("c-00000000000000ff", folderName(&buf, 0xff));
}

test "the longest lease the format allows is exactly encoded_max bytes" {
    var l: Lease = .{ .computer = 1, .secret_count = secrets_max };
    l.policy.mode = .limited;
    var name: [host_len_max]u8 = @splat('a');
    var i: usize = 0;
    while (i < hosts_max) : (i += 1) {
        name[0] = 'a' + @as(u8, @intCast(i % 26));
        name[1] = 'a' + @as(u8, @intCast(i / 26));
        try l.policy.hosts.add(&name);
    }
    for (&l.secrets, 1..) |*s, k| s.* = k;
    var buf: [encoded_max]u8 = undefined;
    const bytes = encode(&l, &buf);
    try testing.expectEqual(encoded_max, bytes.len);
    _ = try decode(bytes);
}
