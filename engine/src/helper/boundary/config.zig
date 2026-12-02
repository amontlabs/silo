//! What the boundary is told: the computer it serves, the computer's network setting, the hosts
//! whose encrypted connections it ends, where it reaches each host, the one file of roots it
//! checks hosts against, and the computer's secrets.
//!
//! It is JSON. A secret's places are written as short texts: `header:x-api-key`,
//! `authorization:Bearer`, `basic-password`, `query:key`, `cookie:sid`, `path-segment`.
//!
//! The network setting and the attached secrets are the computer's policy, numbered by `epoch`
//! (`network-modes-v2`): the boundary is started with one, and handed each newer one as a whole
//! configuration of its own (`policy.zig`). Every string is copied into the configuration's own
//! memory, and the values of secrets are wiped when it is freed.

const std = @import("std");
const swap = @import("swap.zig");
const match = @import("match.zig");
const net = @import("net.zig");

pub const NetworkMode = enum { open, limited, closed };

/// A subscription sign-in of this computer on a model host: a credential of that account is the
/// computer's own (`foreign-credential-on-a-secret-host`).
pub const Subscription = struct { host: []const u8, account: []const u8 };

const File = struct {
    computer: []const u8,
    /// The policy's number: each change the engine makes to the computer's network setting or
    /// attached secrets has a higher one.
    epoch: u64 = 0,
    mode: NetworkMode = .open,
    allow: []const []const u8 = &.{},
    read: []const []const u8 = &.{},
    model_hosts: []const []const u8 = &.{},
    resolve: []const struct { host: []const u8, address: []const u8 } = &.{},
    roots: []const u8,
    secrets: []const struct {
        name: []const u8,
        computer: []const u8,
        placeholder: []const u8,
        value: []const u8 = "",
        hosts: []const []const u8 = &.{},
        places: []const []const u8 = &.{},
        /// How many leading bytes of the value are known to anyone, such as the 13 bytes every Anthropic API key starts with.
        known_prefix: usize = 0,
    } = &.{},
    subscriptions: []const Subscription = &.{},
    removal: match.Mode = .runs,
    window: usize = 12,
    /// A compressed reply with a length up to this is held whole and searched before any of it
    /// goes on, so a value in it is replaced and the reply is not cut.
    hold_whole_max: usize = 1024 * 1024,
    tls13_only_inside: bool = false,
};

pub const Resolve = struct { host: []const u8, address: net.Address };

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    computer: []const u8,
    epoch: u64,
    mode: NetworkMode,
    allow: []const []const u8,
    read: []const []const u8,
    model_hosts: []const []const u8,
    resolve: []const Resolve,
    roots: [:0]const u8,
    secrets: []const swap.Secret,
    known_prefix: []const usize,
    subscriptions: []const Subscription,
    removal: match.Mode,
    window: usize,
    hold_whole_max: usize,
    tls13_only_inside: bool,

    /// Frees the configuration, with every secret's value wiped first.
    pub fn deinit(self: *Config) void {
        for (self.secrets) |s| std.crypto.secureZero(u8, @constCast(s.value));
        self.arena.deinit();
    }

    /// Whether the secret is this computer's, with a value it holds.
    pub fn holds(self: *const Config, s: swap.Secret) bool {
        return s.value.len > 0 and std.mem.eql(u8, s.computer, self.computer);
    }

    pub fn inList(list: []const []const u8, host: []const u8) bool {
        for (list) |h| {
            if (std.ascii.eqlIgnoreCase(h, host)) return true;
        }
        return false;
    }

    /// Whether a secret of this computer may go to `host`: such a host is always read.
    pub fn hostGetsSecret(self: *const Config, host: []const u8) bool {
        for (self.secrets) |s| {
            if (!self.holds(s)) continue;
            if (inList(s.hosts, host)) return true;
        }
        return false;
    }

    pub fn isRead(self: *const Config, host: []const u8) bool {
        return inList(self.read, host) or inList(self.model_hosts, host) or self.hostGetsSecret(host);
    }

    pub fn addressOf(self: *const Config, host: []const u8) ?net.Address {
        for (self.resolve) |r| {
            if (std.ascii.eqlIgnoreCase(r.host, host)) return r.address;
        }
        return null;
    }
};

pub const Error = error{ OutOfMemory, BadConfig, BadPlace, BadAddress };

fn parsePlace(text: []const u8) Error!swap.Place {
    if (std.mem.eql(u8, text, "basic-password")) return .basic_password;
    if (std.mem.eql(u8, text, "path-segment")) return .path_segment;
    const colon = std.mem.findScalar(u8, text, ':') orelse return error.BadPlace;
    const kind = text[0..colon];
    const arg = text[colon + 1 ..];
    if (arg.len == 0) return error.BadPlace;
    if (std.mem.eql(u8, kind, "header")) return .{ .header = arg };
    if (std.mem.eql(u8, kind, "authorization")) return .{ .authorization = arg };
    if (std.mem.eql(u8, kind, "query")) return .{ .query = arg };
    if (std.mem.eql(u8, kind, "cookie")) return .{ .cookie = arg };
    return error.BadPlace;
}

pub fn parse(gpa: std.mem.Allocator, text: []const u8) Error!Config {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    // Every string copied: a value never stays in the caller's text, which the caller wipes.
    const file = std.json.parseFromSliceLeaky(File, a, text, .{ .ignore_unknown_fields = false, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadConfig,
    };
    const resolve = try a.alloc(Resolve, file.resolve.len);
    for (file.resolve, resolve) |r, *out| {
        out.* = .{ .host = r.host, .address = net.Address.parse(r.address) orelse return error.BadAddress };
    }
    const secrets = try a.alloc(swap.Secret, file.secrets.len);
    const known = try a.alloc(usize, file.secrets.len);
    for (file.secrets, secrets, known) |s, *out, *k| {
        const places = try a.alloc(swap.Place, s.places.len);
        for (s.places, places) |p, *place| place.* = try parsePlace(p);
        out.* = .{ .name = s.name, .computer = s.computer, .placeholder = s.placeholder, .value = s.value, .hosts = s.hosts, .places = places };
        k.* = s.known_prefix;
    }
    // Everything is allocated before the arena is handed over: an allocation after would grow
    // the copy left behind, and what it took would never be freed.
    const roots = try a.dupeSentinel(u8, file.roots, 0);
    return .{
        .arena = arena,
        .computer = file.computer,
        .epoch = file.epoch,
        .mode = file.mode,
        .allow = file.allow,
        .read = file.read,
        .model_hosts = file.model_hosts,
        .resolve = resolve,
        .roots = roots,
        .secrets = secrets,
        .known_prefix = known,
        .subscriptions = file.subscriptions,
        .removal = file.removal,
        .window = file.window,
        .hold_whole_max = file.hold_whole_max,
        .tls13_only_inside = file.tls13_only_inside,
    };
}

test "a configuration is read, with its secrets' places" {
    const text =
        \\{"computer":"c1","mode":"limited","allow":["github.com"],"read":["registry.npmjs.org"],
        \\ "model_hosts":["api.anthropic.com"],"resolve":[{"host":"api.anthropic.com","address":"127.0.0.1:9443"}],
        \\ "roots":"/tmp/roots.pem","removal":"whole",
        \\ "secrets":[{"name":"anthropic","computer":"c1","placeholder":"sk-ant-
    ++ "api03-ph\",\"value\":\"sk-ant-" ++ "api03-real\",\n" ++
        \\   "hosts":["api.anthropic.com"],"places":["header:x-api-key","authorization:Bearer","basic-password","query:key","cookie:sid","path-segment"],"known_prefix":13}]}
    ;
    var cfg = try parse(std.testing.allocator, text);
    defer cfg.deinit();
    try std.testing.expectEqual(NetworkMode.limited, cfg.mode);
    try std.testing.expectEqual(match.Mode.whole, cfg.removal);
    try std.testing.expectEqual(@as(usize, 6), cfg.secrets[0].places.len);
    try std.testing.expectEqualStrings("x-api-key", cfg.secrets[0].places[0].header);
    try std.testing.expect(cfg.isRead("api.anthropic.com") and cfg.isRead("registry.npmjs.org") and !cfg.isRead("github.com"));
    try std.testing.expectEqual(@as(u16, 9443), cfg.addressOf("API.anthropic.com").?.port);
    try std.testing.expectError(error.BadConfig, parse(std.testing.allocator, "{\"computer\":1}"));
    try std.testing.expectError(error.BadPlace, parse(std.testing.allocator, "{\"computer\":\"c\",\"roots\":\"r\",\"secrets\":[{\"name\":\"n\",\"computer\":\"c\",\"placeholder\":\"p\",\"places\":[\"body\"]}]}"));
}
