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

/// A program inside a computer asked to open a URL in your Mac's browser, as its helper reports
/// it. The helper says nothing of a callback port: the core reads it from the URL itself.
pub const AskedLink = struct {
    computer: ids.ComputerId,
    /// The generation of the helper that reports it.
    helper_gen: u32,
    url: api.Url,
};

/// A link once validated: `callback_port` is the loopback port of its `redirect_uri`, read from
/// the URL by `callbackPort`, when it has one.
pub const LinkRequested = struct {
    computer: ids.ComputerId,
    helper_gen: u32,
    url: api.Url,
    callback_port: ?u16,
};

/// The helper of generation `helper_gen` of `computer` is gone.
pub const ComputerExited = struct { computer: ids.ComputerId, helper_gen: u32 };

/// What a driver saw without being asked, as it reports it.
pub const RawObservation = union(enum(u8)) {
    link_requested: AskedLink = 1,
    /// A one-shot callback port forwarded its one response.
    port_finished: api.PortRef = 2,
    computer_exited: ComputerExited = 3,
};

/// What a driver saw without being asked, once validated.
pub const Observation = union(enum(u8)) {
    link_requested: LinkRequested = 1,
    port_finished: api.PortRef = 2,
    computer_exited: ComputerExited = 3,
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

/// A message as it arrived on the engine's socket, once the transport checked its frame and
/// sealed its body with `api.seal`: a secret's value never reaches the core, only its digest.
pub const Frame = struct {
    origin: api.CallerOrigin,
    header: api.Header,
    /// The `api.SealedRequest` of a request; empty for a register.
    sealed: []const u8,
};

pub const Raw = union(enum) {
    frame: Frame,
    driver: effects.DriverResult,
    observation: RawObservation,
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
        .observation => |*o| .{ .observation = try observed(o) },
        .clock => |c| .{ .clock = c },
    };
    try check(&body);
    return .{ .seal = .validated, .body = body };
}

fn observed(o: *const RawObservation) ValidationError!Observation {
    return switch (o.*) {
        .link_requested => |*l| .{ .link_requested = .{
            .computer = l.computer,
            .helper_gen = l.helper_gen,
            .url = l.url,
            .callback_port = try callbackPort(try text(&l.url)),
        } },
        .port_finished => |p| .{ .port_finished = p },
        .computer_exited => |e| .{ .computer_exited = e },
    };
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
    switch (frame.header.kind) {
        .register => {
            if (frame.header.session != 0 or frame.header.number != 0) return error.InvalidInput;
            if (frame.header.body_size != 0 or frame.sealed.len != 0) return error.InvalidInput;
            return .{ .register = .{ .origin = frame.origin } };
        },
        .request => {
            if (frame.header.session == 0 or frame.header.number == 0) return error.InvalidInput;
            var wire: api.SealedRequest = undefined;
            api.decodeAll(api.SealedRequest, frame.sealed, &wire) catch |err| switch (err) {
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.InvalidInput,
            };
            const call = mutation(&wire.call);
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

/// The core's form of a mutating call. A request holds nothing else: a read does not decode as
/// one (`api.MutationCall`).
fn mutation(wire: *const api.SealedCall) Call {
    return switch (wire.*) {
        .computers => |c| switch (c) {
            .setup => |a| .{ .computers_setup = a },
            .start => |a| .{ .computers_start = a },
            .stop => |a| .{ .computers_stop = a },
            .pause => |a| .{ .computers_pause = a },
            .@"resume" => |a| .{ .computers_resume = a },
            .drop => |a| .{ .computers_drop = a },
        },
        .network => |c| switch (c) {
            .set_mode => |a| .{ .network_set_mode = a },
            .allow_host => |a| .{ .network_allow_host = a },
            .revoke_host => |a| .{ .network_revoke_host = a },
        },
        .secrets => |c| switch (c) {
            .add => |*a| .{ .secrets_add = .{
                .name = a.name,
                .allowed_hosts = a.allowed_hosts,
                .value_digest = a.value_digest,
            } },
            .attach => |a| .{ .secrets_attach = a },
            .detach => |a| .{ .secrets_detach = a },
            .delete => |a| .{ .secrets_delete = a },
        },
        .checkpoints => |c| switch (c) {
            .create => |a| .{ .checkpoints_create = a },
            .restore => |a| .{ .checkpoints_restore = a },
            .fork => |a| .{ .checkpoints_fork = a },
        },
        .links => |c| switch (c) {
            .approve => |a| .{ .links_approve = a },
            .deny => |a| .{ .links_deny = a },
        },
        .ports => |c| switch (c) {
            .open => |a| .{ .ports_open = a },
            .close => |a| .{ .ports_close = a },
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
                const url = try text(&l.url);
                if (!validUrl(url)) return error.InvalidInput;
                // The port is the URL's, never one a computer names apart from it.
                if (try callbackPort(url) != l.callback_port) return error.InvalidInput;
            },
            .port_finished, .computer_exited => {},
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
    if (name.len == 0 or name.len > api.ComputerName.capacity) return false;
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

/// A URL to open in your Mac's browser (`link-channel-rule`): `https` to a public host, printable
/// ASCII with no space. The host is a name or address `validHost` takes, with an optional port.
pub fn validUrl(url: []const u8) bool {
    for (url) |c| {
        if (c <= 0x20 or c > 0x7e) return false;
    }
    if (!std.mem.startsWith(u8, url, "https://")) return false;
    const rest = url["https://".len..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    // Credentials in the URL are refused: they would be shown as part of the host.
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return false;
    const host = if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| blk: {
        _ = parsePort(authority[colon + 1 ..]) orelse return false;
        break :blk authority[0..colon];
    } else authority;
    return validHost(host);
}

/// The lowest callback port a link may name: below it are ports only a privileged program binds.
pub const callback_port_min: u16 = 1024;

/// The port of the loopback `redirect_uri` of `url`, read from its query; null when it has no
/// `redirect_uri`, or one to a public host. The query ends where a fragment starts, and a
/// parameter's name is read decoded. A loopback `redirect_uri` with no port, a port below
/// `callback_port_min`, a value that does not decode or holds a control byte, a second
/// `redirect_uri`, or a host that is neither `localhost`, `127.0.0.1`, `[::1]` nor a public host
/// (another spelling of this Mac, a private address) is refused: the link is never opened with a
/// callback the engine cannot bind, nor with one it would take for another machine's.
pub fn callbackPort(url: []const u8) ValidationError!?u16 {
    const end = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
    const before_fragment = url[0..end];
    const query_start = (std.mem.indexOfScalar(u8, before_fragment, '?') orelse return null) + 1;
    var params = std.mem.splitScalar(u8, before_fragment[query_start..], '&');
    var found: ?u16 = null;
    var seen = false;
    while (params.next()) |param| {
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse param.len;
        // Every parameter's name and value decode and hold no control byte, whatever its name:
        // what a browser and the engine read of the query is then the same text.
        var name_buf: [api.Url.capacity]u8 = undefined;
        const name = percentDecode(param[0..eq], &name_buf) orelse return error.InvalidInput;
        var buf: [api.Url.capacity]u8 = undefined;
        const value = if (eq == param.len) "" else percentDecode(param[eq + 1 ..], &buf) orelse return error.InvalidInput;
        if (holdsControl(name) or holdsControl(value)) return error.InvalidInput;
        if (!std.mem.eql(u8, name, "redirect_uri")) continue;
        // Two `redirect_uri` would let the browser and the engine read different ones.
        if (seen) return error.InvalidInput;
        seen = true;
        if (eq == param.len) return error.InvalidInput;
        for (value) |c| {
            if (c <= 0x20 or c > 0x7e) return error.InvalidInput;
        }
        found = try loopbackPort(value);
    }
    return found;
}

/// Whether `bytes` holds a control byte: one below a space, or delete.
fn holdsControl(bytes: []const u8) bool {
    for (bytes) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

/// The port of `uri` when it is `http` to `localhost`, `127.0.0.1` or `[::1]`; null for a URI to
/// a public host, or of another scheme.
fn loopbackPort(uri: []const u8) ValidationError!?u16 {
    const scheme = "http://";
    if (!std.ascii.startsWithIgnoreCase(uri, scheme)) return null;
    const rest = uri[scheme.len..];
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidInput;
    // The host ends at the port's colon: after a bracketed address's `]`, or at the last one.
    const host_end = if (std.mem.startsWith(u8, authority, "["))
        (std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidInput) + 1
    else
        std.mem.lastIndexOfScalar(u8, authority, ':') orelse authority.len;
    const host = authority[0..host_end];
    const port_text: ?[]const u8 = if (host_end == authority.len)
        null
    else if (authority[host_end] == ':')
        authority[host_end + 1 ..]
    else
        return error.InvalidInput;
    const loopbacks = [_][]const u8{ "localhost", "127.0.0.1", "[::1]" };
    for (loopbacks) |loopback| {
        if (std.ascii.eqlIgnoreCase(host, loopback)) {
            // A loopback `redirect_uri` with no port names port 80, which no computer is given.
            const port = parsePort(port_text orelse return error.InvalidInput) orelse return error.InvalidInput;
            if (port < callback_port_min) return error.InvalidInput;
            return port;
        }
    }
    // Any other host is a public one, or one that names this Mac or a machine near it in another
    // spelling: refused, never taken for another machine's.
    if (std.mem.startsWith(u8, host, "[")) return error.InvalidInput;
    var lower_buf: [api.Host.capacity]u8 = undefined;
    if (host.len > lower_buf.len) return error.InvalidInput;
    const lower = std.ascii.lowerString(&lower_buf, host);
    if (!validHost(lower)) return error.InvalidInput;
    return null;
}

/// A decimal port from 1 to 65535, with no sign, no leading zero and nothing else.
fn parsePort(digits: []const u8) ?u16 {
    if (digits.len == 0 or digits.len > 5 or digits[0] == '0') return null;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(u16, digits, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

/// `text` with each `%XX` decoded into `buf`; null for a `%` not followed by two hex digits.
fn percentDecode(text_in: []const u8, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text_in.len) : (len += 1) {
        if (len == buf.len) return null;
        if (text_in[i] == '%') {
            if (i + 3 > text_in.len) return null;
            const hi = std.fmt.charToDigit(text_in[i + 1], 16) catch |err| switch (err) {
                error.InvalidCharacter => return null,
            };
            const lo = std.fmt.charToDigit(text_in[i + 2], 16) catch |err| switch (err) {
                error.InvalidCharacter => return null,
            };
            buf[len] = hi * 16 + lo;
            i += 3;
        } else {
            buf[len] = text_in[i];
            i += 1;
        }
    }
    return buf[0..len];
}

/// A host a computer may reach: a lowercase DNS name or a public IPv4 address. Loopback,
/// private, link-local and other local names and addresses are refused, and so is anything with
/// a port, a wildcard or a trailing dot. An address is four decimal parts: a name's last label
/// starts with a letter, as every top-level domain does, so no form `inet_aton` reads as an
/// address (hex `0x7f.0x1`, octal `0177.1`, or fewer parts) passes as a name. A name has at
/// least two labels: one label is found by the Mac's search domains or its hosts file, never by
/// a public resolver, so it names this Mac or a machine near it (`router`, `broadcasthost`).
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
    if (labels < 2) return false;
    // A last label that starts with a digit reads as a number to `inet_aton` and the resolvers
    // built on it, in decimal, octal or hex: the name would be an address no check above saw.
    // Every label has a first byte: an empty one is refused above.
    const last_start = if (std.mem.lastIndexOfScalar(u8, host, '.')) |dot| dot + 1 else 0;
    return std.ascii.isLower(host[last_start]);
}

/// Whether `host` is four decimal parts naming an address IANA's special-purpose registry does
/// not mark as unreachable from the internet: not this network, private, shared, loopback,
/// link-local, IETF protocol assignments, documentation, benchmarking, multicast, reserved or
/// broadcast.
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
    const c = octets[2];
    if (a == 192 and b == 0 and (c == 0 or c == 2)) return false;
    if (a == 198 and (b == 18 or b == 19)) return false;
    if (a == 198 and b == 51 and c == 100) return false;
    if (a == 203 and b == 0 and c == 113) return false;
    return true;
}

test "a link's callback port is read from its loopback redirect_uri, never below 1024" {
    try std.testing.expectEqual(@as(?u16, 8085), try callbackPort("https://auth.example.com/a?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Fcb&state=s"));
    try std.testing.expectEqual(@as(?u16, 1455), try callbackPort("https://auth.example.com/a?redirect_uri=http://127.0.0.1:1455/auth/callback"));
    try std.testing.expectEqual(@as(?u16, 4000), try callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2F%5B%3A%3A1%5D%3A4000"));
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a?redirect_uri=https%3A%2F%2Fapp.example.com%2Fcb"));
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A80%2Fcb"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%2Fcb"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A99999"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http%3A%2F%2Flocalhost%3A8085&redirect_uri=http%3A%2F%2Flocalhost%3A9000"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=%zz"));
}

test "a link opens only https to a public host" {
    try std.testing.expect(validUrl("https://auth.example.com/authorize?x=1"));
    try std.testing.expect(validUrl("https://auth.example.com:8443/authorize"));
    try std.testing.expect(!validUrl("http://auth.example.com/authorize"));
    try std.testing.expect(!validUrl("https://localhost/authorize"));
    try std.testing.expect(!validUrl("https://192.168.1.4/authorize"));
    try std.testing.expect(!validUrl("https://user@auth.example.com/"));
    try std.testing.expect(!validUrl("https://auth.example.com:0/"));
    try std.testing.expect(!validUrl("file:///etc/passwd"));
}

test "a callback port is read only from the query, by the decoded name, and only of a canonical loopback" {
    // A fragment is never read as the query.
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a#x?redirect_uri=http://localhost:8085/"));
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a?x=1#redirect_uri=http://localhost:8085/"));
    // A name spelled with escapes is the same name.
    try std.testing.expectEqual(@as(?u16, 8085), try callbackPort("https://auth.example.com/a?redirect%5Furi=http://localhost:8085/"));
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http://localhost:8085/&redirect%5furi=http://localhost:9000/"));
    // Control bytes, once decoded, are refused.
    try std.testing.expectError(error.InvalidInput, callbackPort("https://auth.example.com/a?redirect_uri=http://localhost:8085/%0a"));
    // Other spellings of the loopback are refused, never taken for an outside host.
    for ([_][]const u8{ "127.1", "127.0.0.2", "0.0.0.0", "localhost.", "[::ffff:127.0.0.1]", "[0:0:0:0:0:0:0:1]", "2130706433" }) |host| {
        var buf: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://auth.example.com/a?redirect_uri=http://{s}:8085/", .{host});
        std.testing.expectError(error.InvalidInput, callbackPort(url)) catch |err| {
            std.debug.print("taken: {s}\n", .{host});
            return err;
        };
    }
}

test "a control byte is refused in any parameter of the query, named redirect_uri or not" {
    for ([_][]const u8{ "?foo%00bar=1", "?foo%0abar=1", "?foo=a%0db", "?foo=%7f", "?x%1f=1&redirect_uri=http://localhost:8085/" }) |query| {
        var buf: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://auth.example.com/a{s}", .{query});
        std.testing.expectError(error.InvalidInput, callbackPort(url)) catch |err| {
            std.debug.print("taken: {s}\n", .{query});
            return err;
        };
    }
    try std.testing.expectEqual(@as(?u16, null), try callbackPort("https://auth.example.com/a?foo=bar%20baz"));
}
