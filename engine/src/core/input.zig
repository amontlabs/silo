//! The one way into the core (`engine-inputs`). Calls, driver results, observations and the
//! clock all pass `validate`, which caps every field and returns an `Input`, the only type the
//! core accepts. This is the only file that builds an `Input`; the source check refuses any other.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const effects = @import("effects.zig");

/// What `secrets.add` brings into the core: everything but the secret's value, which stays with
/// the transport and the secret store and is never part of an input, the state or an event.
pub const SecretMeta = struct {
    name: api.SecretName,
    allowed_hosts: api.SecretHosts,
    /// `api.secretValueDigest` of the value, made by the transport with a key the engine's
    /// files never hold. It tells a repeat with another value apart, and reveals nothing.
    value_digest: [32]u8,
};

/// A mutating call, by group and action.
pub const Call = union(enum(u8)) {
    computers_setup: api.Setup = 1,
    computers_start: api.ComputerRef = 2,
    computers_stop: api.ComputerRef = 3,
    computers_pause: api.ComputerRef = 4,
    computers_resume: api.ComputerRef = 5,
    computers_drop: api.ComputerRef = 6,
    network_set_mode: api.SetMode = 7,
    network_allow_host: api.HostChange = 8,
    network_revoke_host: api.HostChange = 9,
    secrets_add: SecretMeta = 10,
    secrets_attach: api.Attach = 11,
    secrets_detach: api.Detach = 12,
    secrets_delete: api.SecretRef = 13,
    checkpoints_create: api.CheckpointCreate = 14,
    checkpoints_restore: api.Restore = 15,
    checkpoints_fork: api.Fork = 16,
    links_approve: api.LinkRef = 17,
    links_deny: api.LinkRef = 18,
    ports_open: api.PortOpen = 19,
    ports_close: api.PortRef = 20,
};

pub const Register = struct { origin: api.CallerOrigin };

pub const Request = struct {
    origin: api.CallerOrigin,
    /// The history the caller's session belongs to.
    history: ids.HistoryId,
    session: ids.SessionId,
    number: u64,
    /// SHA-256 of the call as the core holds it, so a repeat with other content is told apart.
    content_hash: [32]u8,
    call: Call,
};

/// A program inside a computer asked to open a URL in your Mac's browser. `callback_port` is the
/// loopback port of its `redirect_uri`, when it has one.
pub const LinkRequested = struct {
    computer: ids.ComputerId,
    url: api.Url,
    callback_port: ?u16,
};

/// What a driver saw without being asked.
pub const Observation = union(enum(u8)) {
    link_requested: LinkRequested = 1,
    /// A one-shot callback port forwarded its one response.
    port_finished: api.PortRef = 2,
};

pub const Clock = struct { awake_ns: u64 };

pub const Body = union(enum(u8)) {
    register: Register = 1,
    request: Request = 2,
    driver: effects.DriverResult = 3,
    observation: Observation = 4,
    clock: Clock = 5,
};

const Seal = enum(u8) { validated = 1 };

/// A validated input. Only `validate` and `fromLog` build one.
pub const Input = struct {
    seal: Seal,
    body: Body,
};

/// A message as it arrived on the engine's socket.
pub const Frame = struct {
    origin: api.CallerOrigin,
    header: api.Header,
    body: []const u8,
    /// For `secrets.add` only: the keyed digest of the secret's value, made by the transport
    /// before the value goes to the secret store.
    secret_digest: ?[32]u8 = null,
};

pub const Raw = union(enum) {
    frame: Frame,
    driver: effects.DriverResult,
    observation: Observation,
    clock: Clock,
};

pub const ValidationError = error{
    InvalidInput,
    InvalidHost,
    VersionUnsupported,
};

/// The named failure a client is told for a refused input.
pub fn refusal(err: ValidationError) api.ErrorCode {
    return switch (err) {
        error.InvalidInput => .invalid_input,
        error.InvalidHost => .invalid_host,
        error.VersionUnsupported => .version_unsupported,
    };
}

pub fn validate(raw: *const Raw) ValidationError!Input {
    const body: Body = switch (raw.*) {
        .frame => |*frame| try fromFrame(frame),
        .driver => |d| .{ .driver = d },
        .observation => |o| .{ .observation = o },
        .clock => |c| .{ .clock = c },
    };
    try check(&body);
    return .{ .seal = .validated, .body = body };
}

/// Builds the input a slot of the engine's log holds. The slot passed `validate` when it was
/// written; it passes the same checks again.
pub fn fromLog(body: *const Body) ValidationError!Input {
    try check(body);
    return .{ .seal = .validated, .body = body.* };
}

fn fromFrame(frame: *const Frame) ValidationError!Body {
    if (std.mem.indexOfScalar(u16, &api.versions_read, frame.header.version) == null) {
        return error.VersionUnsupported;
    }
    api.checkFrame(frame.header, frame.body) catch |err| switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => return error.InvalidInput,
    };
    switch (frame.header.kind) {
        .register => {
            if (frame.header.session != 0 or frame.header.number != 0) return error.InvalidInput;
            if (frame.body.len != 0) return error.InvalidInput;
            return .{ .register = .{ .origin = frame.origin } };
        },
        .request => {
            if (frame.header.session == 0 or frame.header.number == 0) return error.InvalidInput;
            var wire: api.Request = undefined;
            api.decodeAll(api.Request, frame.body, &wire) catch |err| switch (err) {
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.InvalidInput,
            };
            const call = try mutation(&wire.call, frame.secret_digest);
            return .{ .request = .{
                .origin = frame.origin,
                .history = wire.history,
                .session = ids.make(ids.SessionId, frame.header.session),
                .number = frame.header.number,
                .content_hash = api.digest(Call, &call),
                .call = call,
            } };
        },
        .hello, .welcome, .registered, .reply, .read, .state, .follow, .events, .resync, .error_msg => return error.InvalidInput,
    }
}

/// The core's form of a mutating call. A read or a stream is not an input.
fn mutation(wire: *const api.Call, secret_digest: ?[32]u8) ValidationError!Call {
    const adds_secret = switch (wire.*) {
        .secrets => |c| switch (c) {
            .add => true,
            .list, .attach, .detach, .delete => false,
        },
        .engine, .computers, .network, .checkpoints, .links, .ports, .record, .receipts => false,
    };
    // The digest comes with `secrets.add` and with nothing else.
    if (adds_secret != (secret_digest != null)) return error.InvalidInput;
    return switch (wire.*) {
        .engine => |c| switch (c) {
            .status, .snapshot, .follow => error.InvalidInput,
        },
        .computers => |c| switch (c) {
            .setup => |a| .{ .computers_setup = a },
            .start => |a| .{ .computers_start = a },
            .stop => |a| .{ .computers_stop = a },
            .pause => |a| .{ .computers_pause = a },
            .@"resume" => |a| .{ .computers_resume = a },
            .drop => |a| .{ .computers_drop = a },
            .list, .get, .ssh_info => error.InvalidInput,
        },
        .network => |c| switch (c) {
            .set_mode => |a| .{ .network_set_mode = a },
            .allow_host => |a| .{ .network_allow_host = a },
            .revoke_host => |a| .{ .network_revoke_host = a },
            .list_hosts => error.InvalidInput,
        },
        .secrets => |c| switch (c) {
            .add => |*a| .{ .secrets_add = .{
                .name = a.name,
                .allowed_hosts = a.allowed_hosts,
                .value_digest = secret_digest orelse return error.InvalidInput,
            } },
            .attach => |a| .{ .secrets_attach = a },
            .detach => |a| .{ .secrets_detach = a },
            .delete => |a| .{ .secrets_delete = a },
            .list => error.InvalidInput,
        },
        .checkpoints => |c| switch (c) {
            .create => |a| .{ .checkpoints_create = a },
            .restore => |a| .{ .checkpoints_restore = a },
            .fork => |a| .{ .checkpoints_fork = a },
            .list, .diff => error.InvalidInput,
        },
        .links => |c| switch (c) {
            .approve => |a| .{ .links_approve = a },
            .deny => |a| .{ .links_deny = a },
            .list_pending => error.InvalidInput,
        },
        .ports => |c| switch (c) {
            .open => |a| .{ .ports_open = a },
            .close => |a| .{ .ports_close = a },
            .list => error.InvalidInput,
        },
        .record => |c| switch (c) {
            .query, .head, .verify => error.InvalidInput,
        },
        .receipts => |c| switch (c) {
            .list, .get, .@"export" => error.InvalidInput,
        },
    };
}

fn check(body: *const Body) ValidationError!void {
    switch (body.*) {
        .register => {},
        .request => |*r| {
            if (ids.raw(r.session) == 0 or r.number == 0) return error.InvalidInput;
            try checkCall(&r.call);
        },
        .driver => |d| {
            if (ids.raw(d.effect) == 0 or ids.raw(d.op) == 0) return error.InvalidInput;
        },
        .observation => |*o| switch (o.*) {
            .link_requested => |*l| {
                if (!validUrl(try text(&l.url))) return error.InvalidInput;
                if (l.callback_port) |port| {
                    if (port == 0) return error.InvalidInput;
                }
            },
            .port_finished => {},
        },
        .clock => {},
    }
}

/// The bytes of a text field, refusing a length past its bound before anything reads it.
fn text(t: anytype) ValidationError![]const u8 {
    return t.checkedSlice() orelse error.InvalidInput;
}

fn checkCall(call: *const Call) ValidationError!void {
    switch (call.*) {
        .computers_setup => |*a| try checkName(try text(&a.name)),
        .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {},
        .network_set_mode => {},
        .network_allow_host, .network_revoke_host => |*a| {
            if (!validHost(try text(&a.host))) return error.InvalidHost;
        },
        .secrets_add => |*a| {
            if (!validSecretName(try text(&a.name))) return error.InvalidInput;
            const hosts = a.allowed_hosts.checkedSlice() orelse return error.InvalidInput;
            for (hosts, 0..) |*host, i| {
                if (!validHost(try text(host))) return error.InvalidHost;
                for (hosts[0..i]) |*earlier| {
                    if (earlier.eql(host)) return error.InvalidInput;
                }
            }
        },
        .secrets_attach => |*a| {
            if (!validEnvVar(try text(&a.env_var))) return error.InvalidInput;
        },
        .secrets_detach, .secrets_delete => {},
        .checkpoints_create => |*a| if (a.label) |*label| {
            if (!validLabel(try text(label))) return error.InvalidInput;
        },
        .checkpoints_restore => |a| {
            if (ids.raw(a.checkpoint) == 0) return error.InvalidInput;
        },
        .checkpoints_fork => |*a| {
            if (ids.raw(a.checkpoint) == 0) return error.InvalidInput;
            try checkName(try text(&a.name));
        },
        .links_approve, .links_deny => {},
        .ports_open => |a| {
            if (a.guest_port == 0) return error.InvalidInput;
        },
        .ports_close => {},
    }
}

fn checkName(name: []const u8) ValidationError!void {
    if (!validComputerName(name)) return error.InvalidInput;
}

/// A computer's name: 1 to 32 bytes of lowercase letters, digits and `-`, starting with a letter.
pub fn validComputerName(name: []const u8) bool {
    if (name.len == 0 or name.len > api.Name.capacity) return false;
    if (!std.ascii.isLower(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    }
    return true;
}

/// A secret's name: 1 to 63 bytes of letters, digits, `_`, `-` and `.`.
pub fn validSecretName(name: []const u8) bool {
    if (name.len == 0 or name.len > api.SecretName.capacity) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
    }
    return true;
}

/// An environment variable: an uppercase letter or `_`, then uppercase letters, digits and `_`.
pub fn validEnvVar(name: []const u8) bool {
    if (name.len == 0 or name.len > api.EnvVar.capacity) return false;
    if (!(std.ascii.isUpper(name[0]) or name[0] == '_')) return false;
    for (name) |c| {
        if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    }
    return true;
}

/// A label: printable ASCII.
pub fn validLabel(label: []const u8) bool {
    for (label) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// A URL to open in your Mac's browser: `http` or `https`, printable ASCII with no space.
pub fn validUrl(url: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else
        return false;
    if (rest.len == 0) return false;
    for (url) |c| {
        if (c <= 0x20 or c > 0x7e) return false;
    }
    return true;
}

/// A host a computer may reach: a lowercase DNS name or a public IPv4 address. Loopback,
/// private, link-local and other local names and addresses are refused, and so is anything with
/// a port, a wildcard or a trailing dot.
pub fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > api.Host.capacity) return false;
    if (std.mem.eql(u8, host, "localhost")) return false;
    if (std.mem.endsWith(u8, host, ".localhost") or std.mem.endsWith(u8, host, ".local")) return false;
    var all_numeric = true;
    var labels: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |label| {
        labels += 1;
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        var numeric = true;
        for (label) |c| {
            if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
            if (!std.ascii.isDigit(c)) numeric = false;
        }
        if (!numeric) all_numeric = false;
    }
    if (all_numeric) return publicIpv4(host);
    // A name whose last label is a number reads as an address: refuse it.
    const last = host[(std.mem.lastIndexOfScalar(u8, host, '.') orelse 0)..];
    for (last) |c| {
        if (std.ascii.isLower(c)) return true;
    }
    return false;
}

fn publicIpv4(host: []const u8) bool {
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |label| {
        if (count == 4) return false;
        if (label.len > 1 and label[0] == '0') return false;
        octets[count] = std.fmt.parseInt(u8, label, 10) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return false,
        };
        count += 1;
    }
    if (count != 4) return false;
    const a = octets[0];
    const b = octets[1];
    if (a == 0 or a == 10 or a == 127 or a >= 224) return false;
    if (a == 169 and b == 254) return false;
    if (a == 172 and b >= 16 and b <= 31) return false;
    if (a == 192 and b == 168) return false;
    if (a == 100 and b >= 64 and b <= 127) return false;
    return true;
}
