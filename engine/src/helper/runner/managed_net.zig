//! A managed computer's network: its boundary, Silo's resolver, the hand-off socket gvproxy
//! passes connections through, and gvproxy itself under its guard (`open-limited-or-closed`,
//! `secrets-held-outside`).
//!
//! The boundary is told the computer's policy and its attached secrets as one configuration, a
//! number of its own each time either changes: the engine's policy epoch says which network
//! setting is in force, and the boundary's own count only grows, as it requires. Each value of a
//! secret is written into the configuration's text once, read into the configuration's own
//! memory, and the text wiped; the configuration wipes its values when it is freed.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const boundary = @import("boundary");
const adapters = @import("helper_adapters");

const c = std.c;
const sys = io.sys;
const lease = daemon.lease;
const gvproxy = daemon.gvproxy;
const relay = boundary.relay;
const config = boundary.config;

pub const Fd = sys.Fd;

/// The hosts whose model calls the boundary reads, whatever the policy.
pub const model_hosts = [_][]const u8{ "api.anthropic.com", "api.openai.com", "chatgpt.com", "generativelanguage.googleapis.com" };

/// Where a secret's placeholder is swapped for its value: the places the providers' own
/// programs put a key.
pub const secret_places = [_][]const u8{ "authorization:Bearer", "header:x-api-key", "header:x-goog-api-key", "header:api-key", "basic-password", "query:key" };

/// The connections gvproxy's supervisor tracks at once.
pub const conns_cap = 256;
pub const Supervisor = gvproxy.Supervisor(conns_cap);

/// How long a narrowing waits for the connections it cut to leave before the helper ends the
/// computer's network instead.
pub const apply_timeout_ms: i64 = 5000;

/// One secret as the boundary is told it.
pub const Secret = struct {
    id: u64,
    name: []const u8,
    placeholder: []const u8,
    value: []const u8,
    hosts: []const []const u8,
};

/// How gvproxy runs: its program, its guard, and a stand-in's arguments in tests.
pub const Gvproxy = struct {
    program: [:0]const u8,
    /// The guard's program: `silo-helper` itself, run with `guard_flag`.
    guard: [:0]const u8,
    guard_flag: ?[:0]const u8 = "--gvproxy-guard",
    /// Arguments in place of gvproxy's, for a program that stands in for it.
    argv: ?[*:null]const ?[*:0]const u8 = null,
    /// Computers sharing the Mac's budget.
    computers: u32 = 1,
};

pub const StartError = error{ OutOfMemory, BadPath, RecordFailed, BoundaryFailed, ResolverFailed, HandoffFailed, LinkFailed, LifelineFailed, GvproxyFailed };

pub const Net = struct {
    gpa: std.mem.Allocator,
    computer_text: [16]u8,
    roots: []const u8,
    record: boundary.record.Record = undefined,
    record_open: bool = false,
    decoders: adapters.decoders_adapter.Adapter = undefined,
    shared: ?*relay.Shared = null,
    resolver: boundary.dns.Resolver = undefined,
    dns: boundary.dns.Server = undefined,
    dns_running: bool = false,
    handoff: relay.HandoffListener = undefined,
    handoff_running: bool = false,
    /// The boundary's own count of configurations: only grows.
    epoch: u64 = 0,
    /// The computer's end of the link, which libkrun takes; -1 once handed over.
    krun_link: Fd = -1,
    /// gvproxy's end of the link, kept for every start of gvproxy.
    gv_link: Fd = -1,
    /// The read end of the engine's lifeline, which the guard watches.
    lifeline_read: Fd = -1,
    /// The write end of a lifeline the helper made itself, until the engine takes it.
    lifeline_write: ?Fd = null,
    supervisor: ?Supervisor = null,
    dns_text: [32:0]u8 = @splat(0),
    handoff_path: sys.PathBuf = @splat(0),
    log_path: sys.PathBuf = @splat(0),
    mutex: sys.Mutex = .{},

    /// Starts the boundary with `policy` and `secrets`, Silo's resolver and the hand-off socket
    /// in `dir`, and gvproxy when `gv` is given. `lifeline` is the engine's: without one, the
    /// helper makes its own and keeps its write end for `takeLifeline`.
    pub fn start(n: *Net, dir: []const u8, policy: *const lease.Policy, secrets: []const Secret, gv: ?Gvproxy, lifeline: ?Fd, leased: *const lease.Policy, applied: *lease.Policy) StartError!void {
        var record_path: sys.PathBuf = undefined;
        const rp = sys.pathZ(&record_path, "{s}/boundary.log", .{dir}) catch return error.BadPath;
        n.record = boundary.record.Record.open(n.gpa, rp, &n.computer_text) catch return error.RecordFailed;
        n.record_open = true;
        n.epoch += 1;
        const cfg = configOf(n.gpa, &n.computer_text, n.roots, n.epoch, policy, secrets) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadConfig, error.BadPlace, error.BadAddress => return error.BoundaryFailed,
        };
        var seed: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        authoritySeed(dir, &seed) catch return error.BoundaryFailed;
        n.shared = relay.Shared.init(n.gpa, cfg, &n.record, seed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TlsSetupFailed, error.BadSecrets, error.KeyFailed, error.TooLong, error.BadHost => return error.BoundaryFailed,
        };
        const shared = n.shared orelse return error.BoundaryFailed;
        n.decoders = adapters.decoders_adapter.Adapter.init(n.gpa);
        shared.decoders = n.decoders.decoders();
        n.resolver = shared.resolver();
        n.dns = .{ .resolver = &n.resolver };
        n.dns.start() catch return error.ResolverFailed;
        n.dns_running = true;
        const hp = sys.pathZ(&n.handoff_path, "{s}/handoff.sock", .{dir}) catch return error.BadPath;
        n.handoff.start(shared, hp, .{}) catch return error.HandoffFailed;
        n.handoff_running = true;

        const g = gv orelse return;
        var link: [2]Fd = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.DGRAM, 0, &link) != 0) return error.LinkFailed;
        for (link) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        n.krun_link = link[0];
        n.gv_link = link[1];
        if (lifeline) |fd| {
            n.lifeline_read = fd;
        } else {
            var p: [2]Fd = undefined;
            if (c.pipe(&p) != 0) return error.LifelineFailed;
            for (p) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            n.lifeline_read = p[0];
            n.lifeline_write = p[1];
        }
        _ = std.fmt.bufPrint(&n.dns_text, "127.0.0.1:{d}", .{n.dns.port}) catch return error.BadPath;
        const lp = sys.pathZ(&n.log_path, "{s}/gvproxy.log", .{dir}) catch return error.BadPath;
        n.supervisor = Supervisor.init(.{
            .program = g.program.ptr,
            .handoff = hp.ptr,
            .link = n.gv_link,
            .guard = .{ .engine_line = n.lifeline_read, .program = g.guard.ptr, .flag = if (g.guard_flag) |f| f.ptr else null },
            .argv = g.argv,
            .dns_upstream = &n.dns_text,
            .log_file = lp.ptr,
            .budget = gvproxy.Budget.forComputers(g.computers),
        });
        const sup = &(n.supervisor orelse return error.GvproxyFailed);
        _ = sup.start(applied, leased) catch return error.GvproxyFailed;
    }

    /// The computer's end of the link, for libkrun; null without gvproxy. libkrun owns it once
    /// the machine is built.
    pub fn takeKrunLink(n: *Net) ?Fd {
        if (n.krun_link < 0) return null;
        defer n.krun_link = -1;
        return n.krun_link;
    }

    /// The write end of the lifeline the helper made, once: closing it ends gvproxy.
    pub fn takeLifeline(n: *Net) ?Fd {
        n.mutex.lock();
        defer n.mutex.unlock();
        defer n.lifeline_write = null;
        return n.lifeline_write;
    }

    pub const ApplyError = error{ OutOfMemory, Refused, TimedOut, Failed };

    /// Tells the boundary the policy and secrets in force, as a new configuration: every
    /// connection it no longer allows is cut, and every value it detached wiped, before it
    /// returns. `TimedOut`: connections cut did not leave in time.
    pub fn applyBoundary(n: *Net, policy: *const lease.Policy, secrets: []const Secret) ApplyError!void {
        const shared = n.shared orelse return error.Failed;
        n.epoch += 1;
        const cfg = configOf(n.gpa, &n.computer_text, n.roots, n.epoch, policy, secrets) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadConfig, error.BadPlace, error.BadAddress => return error.Refused,
        };
        shared.policies.apply(cfg, apply_timeout_ms) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadSecrets => return error.Refused,
            error.NotNewer => return error.Failed,
            error.TimedOut => return error.TimedOut,
        };
    }

    /// gvproxy's change for a new policy: started again when it crosses `closed` and the rest.
    pub fn applyGvproxy(n: *Net, applied: *lease.Policy, p: *const lease.Policy) error{Failed}!void {
        const sup = if (n.supervisor) |*s| s else return;
        _ = sup.applyPolicy(applied, p) catch return error.Failed;
    }

    /// Ends gvproxy, and with it the computer's network.
    pub fn killGvproxy(n: *Net) void {
        const sup = if (n.supervisor) |*s| s else return;
        _ = sup.killNow() catch |err| switch (err) {
            // The child is already gone, or cannot be signalled: nothing more to end here.
            error.WaitFailed, error.KillFailed => {},
        };
    }

    /// What gvproxy's supervisor saw since the last tick: when gvproxy ended by itself, it is
    /// started again with the newer of `applied` and the lease's policy (GvLease). True when the
    /// policy the helper applies changed in the restart.
    pub fn tick(n: *Net, dir: [:0]const u8, applied: *lease.Policy) bool {
        const sup = if (n.supervisor) |*s| s else return false;
        const ended = sup.poll() catch return false;
        if (ended == null and sup.pid != null) return false;
        const before = applied.epoch;
        // A lease that cannot be read restarts gvproxy with what the helper applies.
        const now = lease.read(dir) catch lease.Lease{ .computer = 0, .policy = applied.* };
        _ = sup.start(applied, &now.policy) catch return false;
        return applied.epoch != before;
    }

    /// Whether gvproxy runs now.
    pub fn gvproxyRunning(n: *Net) bool {
        const sup = if (n.supervisor) |*s| s else return false;
        return sup.pid != null;
    }

    /// Stops gvproxy, the hand-off socket, the resolver and the boundary, and frees them.
    pub fn stop(n: *Net) void {
        n.killGvproxy();
        n.supervisor = null;
        if (n.handoff_running) n.handoff.stop();
        n.handoff_running = false;
        if (n.dns_running) n.dns.stop();
        n.dns_running = false;
        if (n.shared) |s| freeShared(n.gpa, s);
        n.shared = null;
        if (n.record_open) sys.close(n.record.fd);
        n.record_open = false;
        for ([_]*Fd{ &n.krun_link, &n.gv_link, &n.lifeline_read }) |fd| {
            if (fd.* >= 0) sys.close(fd.*);
            fd.* = -1;
        }
        if (n.lifeline_write) |fd| sys.close(fd);
        n.lifeline_write = null;
    }
};

/// Frees what `relay.Shared.init` made, once no connection is served: the policies, the
/// authority, every certificate made for a host, and the two TLS contexts.
fn freeShared(gpa: std.mem.Allocator, s: *relay.Shared) void {
    s.policies.deinit();
    s.authority.deinit(gpa);
    for (s.leaves.items) |leaf| {
        gpa.free(leaf.der);
        // A replaced certificate shares its host's name with the one that took its place.
        if (leaf.made != std.math.minInt(i64)) gpa.free(leaf.host);
    }
    s.leaves.deinit(gpa);
    boundary.tls.stls_ctx_free(s.server_ctx);
    boundary.tls.stls_ctx_free(s.client_ctx);
    gpa.destroy(s);
}

/// The seed of the authority the boundary signs its certificates with: the computer's own, kept
/// in its folder, so the computer trusts the same authority on every start.
fn authoritySeed(dir: []const u8, out: *[32]u8) error{ BadPath, ReadFailed, WriteFailed, EntropyFailed }!void {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/authority.seed", .{dir}) catch return error.BadPath;
    if (sys.open(path, .read)) |fd| {
        defer sys.close(fd);
        const n = sys.readFull(fd, out) catch return error.ReadFailed;
        if (n == out.len) return;
    } else |err| switch (err) {
        error.NotFound => {},
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.ReadFailed,
    }
    sys.randomBytes(out) catch return error.EntropyFailed;
    var dir_buf: sys.PathBuf = undefined;
    const d = sys.pathZ(&dir_buf, "{s}", .{dir}) catch return error.BadPath;
    sys.writeFileAtomic(d, "authority.seed", out) catch return error.WriteFailed;
}

/// Writes JSON text into `buf`, or only counts it when `buf` is null.
const Out = struct {
    buf: ?[]u8,
    n: usize = 0,

    fn put(o: *Out, bytes: []const u8) void {
        if (o.buf) |b| @memcpy(b[o.n..][0..bytes.len], bytes);
        o.n += bytes.len;
    }

    fn str(o: *Out, s: []const u8) void {
        o.put("\"");
        const hex = "0123456789abcdef";
        for (s) |ch| switch (ch) {
            '"' => o.put("\\\""),
            '\\' => o.put("\\\\"),
            0...0x1f, 0x7f => o.put(&.{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0xf] }),
            else => o.put(&.{ch}),
        };
        o.put("\"");
    }

    fn strs(o: *Out, list: []const []const u8) void {
        o.put("[");
        for (list, 0..) |s, i| {
            if (i > 0) o.put(",");
            o.str(s);
        }
        o.put("]");
    }

    fn hosts(o: *Out, h: *const lease.Hosts) void {
        o.put("[");
        var i: usize = 0;
        while (i < h.len) : (i += 1) {
            if (i > 0) o.put(",");
            o.str(h.get(i));
        }
        o.put("]");
    }

    fn number(o: *Out, v: u64) void {
        var b: [20]u8 = undefined;
        const t = std.fmt.bufPrint(&b, "{d}", .{v}) catch |err| switch (err) {
            // A u64 has at most 20 digits.
            error.NoSpaceLeft => return,
        };
        o.put(t);
    }
};

fn writeConfig(o: *Out, computer: []const u8, roots: []const u8, epoch: u64, policy: *const lease.Policy, secrets: []const Secret) void {
    o.put("{\"computer\":");
    o.str(computer);
    o.put(",\"epoch\":");
    o.number(epoch);
    o.put(",\"mode\":");
    o.str(switch (policy.mode) {
        .closed => "closed",
        .limited => "limited",
        .open => "open",
    });
    o.put(",\"allow\":");
    switch (policy.mode) {
        .limited => o.hosts(&policy.hosts),
        .closed, .open => o.put("[]"),
    }
    o.put(",\"model_hosts\":");
    o.strs(&model_hosts);
    o.put(",\"roots\":");
    o.str(roots);
    o.put(",\"secrets\":[");
    for (secrets, 0..) |s, i| {
        if (i > 0) o.put(",");
        o.put("{\"name\":");
        o.str(s.name);
        o.put(",\"computer\":");
        o.str(computer);
        o.put(",\"placeholder\":");
        o.str(s.placeholder);
        o.put(",\"value\":");
        o.str(s.value);
        o.put(",\"hosts\":");
        o.strs(s.hosts);
        o.put(",\"places\":");
        o.strs(&secret_places);
        o.put("}");
    }
    o.put("]}");
}

/// The boundary's configuration for `policy` and `secrets`. The text that held the values is
/// wiped before it is freed.
pub fn configOf(gpa: std.mem.Allocator, computer: []const u8, roots: []const u8, epoch: u64, policy: *const lease.Policy, secrets: []const Secret) config.Error!config.Config {
    var count: Out = .{ .buf = null };
    writeConfig(&count, computer, roots, epoch, policy, secrets);
    const text = try gpa.alloc(u8, count.n);
    defer {
        std.crypto.secureZero(u8, text);
        gpa.free(text);
    }
    var o: Out = .{ .buf = text };
    writeConfig(&o, computer, roots, epoch, policy, secrets);
    return config.parse(gpa, text);
}

const testing = std.testing;

test "a configuration holds the policy, the model hosts and each secret's places, and parses back" {
    var p: lease.Policy = .{ .epoch = 3, .mode = .limited };
    try p.hosts.add("github.com");
    try p.hosts.add("api.anthropic.com");
    const hosts = [_][]const u8{"api.anthropic.com"};
    const secrets = [_]Secret{.{ .id = 5, .name = "an \"anthropic\" key", .placeholder = "silo-secret-0000000000000005", .value = "sk-ant-\\real\x01", .hosts = &hosts }};
    var cfg = try configOf(testing.allocator, "00000000000000aa", "/etc/ssl/cert.pem", 9, &p, &secrets);
    defer cfg.deinit();
    try testing.expectEqual(@as(u64, 9), cfg.epoch);
    try testing.expectEqual(config.NetworkMode.limited, cfg.mode);
    try testing.expectEqual(@as(usize, 2), cfg.allow.len);
    try testing.expectEqualStrings("github.com", cfg.allow[0]);
    try testing.expectEqual(model_hosts.len, cfg.model_hosts.len);
    try testing.expectEqualStrings("/etc/ssl/cert.pem", cfg.roots);
    try testing.expectEqual(@as(usize, 1), cfg.secrets.len);
    try testing.expectEqualStrings("an \"anthropic\" key", cfg.secrets[0].name);
    try testing.expectEqualStrings("sk-ant-\\real\x01", cfg.secrets[0].value);
    try testing.expectEqualStrings("00000000000000aa", cfg.secrets[0].computer);
    try testing.expectEqual(secret_places.len, cfg.secrets[0].places.len);
    try testing.expectEqualStrings("Bearer", cfg.secrets[0].places[0].authorization);
    try testing.expect(cfg.isRead("api.anthropic.com"));
    // Open and closed name no hosts.
    const open: lease.Policy = .{ .epoch = 4, .mode = .open };
    var cfg2 = try configOf(testing.allocator, "00000000000000aa", "/r", 10, &open, &.{});
    defer cfg2.deinit();
    try testing.expectEqual(config.NetworkMode.open, cfg2.mode);
    try testing.expectEqual(@as(usize, 0), cfg2.allow.len);
}

test "the authority's seed is made once and read back on every later start" {
    const dir = try daemon.lock.TestDir.make();
    defer dir.remove();
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    try authoritySeed(dir.path(), &a);
    try authoritySeed(dir.path(), &b);
    try testing.expectEqualSlices(u8, &a, &b);
    var buf: sys.PathBuf = undefined;
    const p = try sys.pathZ(&buf, "{s}/authority.seed", .{dir.path()});
    const info = try sys.stat(p);
    try testing.expect(!info.sharedWithOthers());
    try sys.unlink(p);
}
