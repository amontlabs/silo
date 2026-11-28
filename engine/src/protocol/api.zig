//! The engine's protocol, version 1: the one definition of every message, call, reply, event and
//! named failure between the engine and its clients (`mvp-api`). The C interface and the `silo`
//! command are derived from it.
//!
//! Everything here is encoded by one codec (`encode`, `decodeInto`): little-endian integers,
//! enums by their tag, optionals by a presence byte, bounded text and lists by a length and then
//! only the used items. A reader refuses unknown tags, lengths over their bound and trailing bytes.

const std = @import("std");
const ids = @import("../core/ids.zig");

pub const SessionId = ids.SessionId;
pub const ComputerId = ids.ComputerId;
pub const SecretId = ids.SecretId;
pub const LinkId = ids.LinkId;
pub const PortId = ids.PortId;
pub const OperationId = ids.OperationId;
pub const EffectId = ids.EffectId;
pub const CheckpointId = ids.CheckpointId;
pub const ReceiptId = ids.ReceiptId;
pub const EventSeq = ids.EventSeq;
pub const HistoryId = ids.HistoryId;

/// The protocol version this definition describes.
pub const version: u16 = 1;
/// The versions a reader of this build accepts. Any other is refused with `version_unsupported`.
pub const versions_read = [_]u16{1};

// ---------------------------------------------------------------------------------------------
// Framing
// ---------------------------------------------------------------------------------------------

pub const magic = "SILO".*;
pub const header_size = 64;
pub const body_size_max = 65536;

pub const Kind = enum(u16) {
    hello = 1,
    welcome = 2,
    register = 3,
    registered = 4,
    request = 5,
    reply = 6,
    read = 7,
    state = 8,
    follow = 9,
    events = 10,
    resync = 11,
    error_msg = 12,
};

pub const Header = struct {
    version: u16,
    kind: Kind,
    body_size: u32,
    body_crc: u32,
    /// 0 before `registered`.
    session: u64,
    /// The request's number in its session; 0 for a message that is not a request.
    number: u64,
};

pub const HeaderError = error{
    BadMagic,
    VersionUnsupported,
    UnknownKind,
    BodyTooLarge,
    ReservedNotZero,
};

pub const FrameError = error{ BodyTooLarge, BodySizeMismatch, CrcMismatch };

/// What the transport does with a message that fails framing.
pub const FrameVerdict = union(enum) {
    /// Close the connection; nothing in the message reaches the core.
    close,
    /// Answer with this error, then close.
    refuse: ErrorCode,
};

pub fn headerVerdict(err: HeaderError) FrameVerdict {
    return switch (err) {
        error.BadMagic, error.UnknownKind, error.BodyTooLarge => .close,
        error.VersionUnsupported => .{ .refuse = .version_unsupported },
        error.ReservedNotZero => .{ .refuse = .invalid_input },
    };
}

pub fn frameVerdict(err: FrameError) FrameVerdict {
    return switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => .close,
    };
}

pub fn crc32c(bytes: []const u8) u32 {
    var crc = std.hash.crc.@"CRC-32/ISCSI".init();
    crc.update(bytes);
    return crc.final();
}

pub fn encodeHeader(header: Header, out: *[header_size]u8) void {
    @memset(out, 0);
    out[0..4].* = magic;
    std.mem.writeInt(u16, out[4..6], header.version, .little);
    std.mem.writeInt(u16, out[6..8], @backingInt(header.kind), .little);
    std.mem.writeInt(u32, out[8..12], header.body_size, .little);
    std.mem.writeInt(u32, out[12..16], header.body_crc, .little);
    std.mem.writeInt(u64, out[16..24], header.session, .little);
    std.mem.writeInt(u64, out[24..32], header.number, .little);
}

pub fn decodeHeader(bytes: *const [header_size]u8) HeaderError!Header {
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.BadMagic;
    const v = std.mem.readInt(u16, bytes[4..6], .little);
    if (std.mem.indexOfScalar(u16, &versions_read, v) == null) return error.VersionUnsupported;
    const kind = std.enums.fromInt(Kind, std.mem.readInt(u16, bytes[6..8], .little)) orelse
        return error.UnknownKind;
    const body_size = std.mem.readInt(u32, bytes[8..12], .little);
    if (body_size > body_size_max) return error.BodyTooLarge;
    for (bytes[32..64]) |b| {
        if (b != 0) return error.ReservedNotZero;
    }
    return .{
        .version = v,
        .kind = kind,
        .body_size = body_size,
        .body_crc = std.mem.readInt(u32, bytes[12..16], .little),
        .session = std.mem.readInt(u64, bytes[16..24], .little),
        .number = std.mem.readInt(u64, bytes[24..32], .little),
    };
}

/// Checks a body against the header that announced it.
pub fn checkFrame(header: Header, body: []const u8) FrameError!void {
    if (body.len > body_size_max) return error.BodyTooLarge;
    if (body.len != header.body_size) return error.BodySizeMismatch;
    if (crc32c(body) != header.body_crc) return error.CrcMismatch;
}

/// Where a call comes from. The transport sets it from the way the call arrived, never from what
/// the call says (`who-can-call-the-engine`).
pub const CallerOrigin = enum(u8) {
    host = 1,
    /// Reserved for calls from inside a computer, after MVP. Refused with `not_allowed` in MVP.
    computer = 2,
};

// ---------------------------------------------------------------------------------------------
// Named failures
// ---------------------------------------------------------------------------------------------

pub const ErrorCode = enum(u16) {
    engine_unreachable = 1,
    version_unsupported = 2,
    unauthenticated = 3,
    invalid_input = 4,
    session_evicted = 5,
    number_too_low = 6,
    content_differs = 7,
    source_full = 8,
    table_full = 9,
    record_behind = 10,
    outcome_unknown = 11,
    not_allowed = 12,
    already_set_up = 13,
    disk_too_small = 14,
    unknown_computer = 15,
    invalid_state = 16,
    operation_under_way = 17,
    cannot_drop_main = 18,
    computer_running = 19,
    invalid_host = 20,
    duplicate_secret_name = 21,
    empty_hosts = 22,
    unknown_secret = 23,
    unknown_checkpoint = 24,
    unknown_link = 25,
    port_busy = 26,
    expired = 27,
    unknown_port = 28,
    not_supported_in_mvp = 29,
    unknown_receipt = 30,
    write_failed = 31,
    state_damaged = 32,
    log_damaged = 33,
    driver_failed = 34,
};

// ---------------------------------------------------------------------------------------------
// Bounded values
// ---------------------------------------------------------------------------------------------

/// Text of at most `max` bytes, held in place. Bytes past `len` are always zero.
pub fn Text(comptime max: u16) type {
    return struct {
        const Self = @This();
        pub const capacity = max;
        pub const max_encoded_size = 2 + @as(usize, max);

        len: u16 = 0,
        bytes: [max]u8 = @splat(0),

        pub fn init(s: []const u8) error{TooLong}!Self {
            if (s.len > max) return error.TooLong;
            var out: Self = .{};
            @memcpy(out.bytes[0..s.len], s);
            out.len = @intCast(s.len);
            return out;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        /// The text, or null when its length is past its bound. For values not yet validated.
        pub fn checkedSlice(self: *const Self) ?[]const u8 {
            if (self.len > max) return null;
            return self.bytes[0..self.len];
        }

        pub fn eql(a: *const Self, b: *const Self) bool {
            return std.mem.eql(u8, a.slice(), b.slice());
        }

        pub fn encodeWire(self: *const Self, w: anytype) EncodeError!void {
            try writeInt(w, u16, self.len);
            try w.writeAll(self.slice());
        }

        pub fn decodeWire(out: *Self, r: *Reader) DecodeError!void {
            const len = try r.int(u16);
            if (len > max) return error.TooLong;
            out.* = .{};
            @memcpy(out.bytes[0..len], try r.take(len));
            out.len = len;
        }
    };
}

/// At most `max` items of `T`, held in place. Only the first `len` items are meaningful.
pub fn List(comptime T: type, comptime max: u16) type {
    return struct {
        const Self = @This();
        pub const capacity = max;
        pub const Item = T;
        pub const max_encoded_size = 2 + @as(usize, max) * maxEncodedSize(T);

        len: u16 = 0,
        items: [max]T = undefined,

        pub fn slice(self: *Self) []T {
            return self.items[0..self.len];
        }

        pub fn constSlice(self: *const Self) []const T {
            return self.items[0..self.len];
        }

        /// The items, or null when the length is past the bound. For values not yet validated.
        pub fn checkedSlice(self: *const Self) ?[]const T {
            if (self.len > max) return null;
            return self.items[0..self.len];
        }

        pub fn isFull(self: *const Self) bool {
            return self.len >= max;
        }

        pub fn append(self: *Self, item: T) error{Full}!void {
            if (self.len >= max) return error.Full;
            self.items[self.len] = item;
            self.len += 1;
        }

        /// Removes the item at `index`, keeping the order of the others.
        pub fn orderedRemove(self: *Self, index: usize) void {
            std.debug.assert(index < self.len);
            var i = index;
            while (i + 1 < self.len) : (i += 1) {
                self.items[i] = self.items[i + 1];
            }
            self.len -= 1;
        }

        pub fn encodeWire(self: *const Self, w: anytype) EncodeError!void {
            try writeInt(w, u16, self.len);
            for (self.constSlice()) |*item| try encode(w, T, item);
        }

        pub fn decodeWire(out: *Self, r: *Reader) DecodeError!void {
            const len = try r.int(u16);
            if (len > max) return error.TooLong;
            out.len = 0;
            for (0..len) |i| try decodeInto(T, r, &out.items[i]);
            out.len = len;
        }
    };
}

/// Text caps of the protocol. Validation refuses anything longer.
pub const Name = Text(32);
pub const SecretName = Text(63);
pub const Host = Text(253);
pub const EnvVar = Text(63);
pub const Label = Text(63);
pub const Url = Text(1024);
pub const Path = Text(1024);
pub const SecretValue = Text(4096);
pub const secret_hosts_max = 8;
pub const SecretHosts = List(Host, secret_hosts_max);

// ---------------------------------------------------------------------------------------------
// Words of the state
// ---------------------------------------------------------------------------------------------

pub const NetworkMode = enum(u8) { open = 1, limited = 2, closed = 3 };
pub const Role = enum(u8) { main = 1, fork = 2 };
pub const ComputerState = enum(u8) {
    setting_up = 1,
    stopped = 2,
    starting = 3,
    running = 4,
    stopping = 5,
    pausing = 6,
    paused = 7,
    resuming = 8,
    dropping = 9,
    restoring = 10,
};
pub const PortKind = enum(u8) { oneshot_callback = 1, forward = 2 };
pub const PortState = enum(u8) { opening = 1, open = 2, closing = 3 };
pub const LinkOutcome = enum(u8) { approved = 1, denied = 2, expired = 3 };
/// How an operation ended. A failure carries its name.
pub const OperationOutcome = union(enum(u8)) { done: void = 1, failed: ErrorCode = 2 };
pub const OperationKind = enum(u8) {
    setup = 1,
    start = 2,
    stop = 3,
    pause = 4,
    @"resume" = 5,
    drop = 6,
    set_mode = 7,
    allow_host = 8,
    revoke_host = 9,
    attach_secret = 10,
    detach_secret = 11,
    delete_secret = 12,
    create_checkpoint = 13,
    restore_checkpoint = 14,
    fork = 15,
    open_link = 16,
    open_port = 17,
    close_port = 18,
};
pub const ClientRole = enum(u8) { command = 1, app = 2, recorder = 3 };
pub const ExportFormat = enum(u8) { markdown = 1, jsonl = 2, bundle = 3 };

/// The rows a client sees. The engine's tables hold these same rows.
pub const ComputerRow = struct {
    id: ComputerId,
    name: Name,
    role: Role,
    state: ComputerState,
    network_mode: NetworkMode,
    last_checkpoint: ?CheckpointId,
    parent_checkpoint: ?CheckpointId,
    /// The operation that holds this computer, if any.
    op: ?OperationId,
    hosts: List(Host, 64),
};

pub const SecretRow = struct {
    id: SecretId,
    name: SecretName,
    hosts: SecretHosts,
};

pub const AttachmentRow = struct {
    secret: SecretId,
    computer: ComputerId,
    env_var: EnvVar,
};

pub const LinkRow = struct {
    id: LinkId,
    computer: ComputerId,
    url: Url,
    callback_port: ?u16,
    requested_awake_ns: u64,
};

pub const PortRow = struct {
    id: PortId,
    computer: ComputerId,
    guest_port: u16,
    host_port: u16,
    kind: PortKind,
    state: PortState,
};

pub const OperationRow = struct {
    id: OperationId,
    computer: ?ComputerId,
    kind: OperationKind,
};

// ---------------------------------------------------------------------------------------------
// Calls: nine groups, named by mechanism
// ---------------------------------------------------------------------------------------------

pub const Group = enum(u8) {
    engine = 1,
    computers = 2,
    network = 3,
    secrets = 4,
    checkpoints = 5,
    links = 6,
    ports = 7,
    record = 8,
    receipts = 9,
};

pub const ComputerRef = struct { computer: ComputerId };
pub const ComputerFilter = struct { computer: ?ComputerId };
pub const SecretRef = struct { secret: SecretId };
pub const LinkRef = struct { link: LinkId };
pub const PortRef = struct { port: PortId };
pub const SessionRef = struct { session: SessionId };

pub const Follow = struct { history: HistoryId, after: EventSeq };
pub const Setup = struct { name: Name, network_mode: NetworkMode };
pub const SetMode = struct { computer: ComputerId, mode: NetworkMode };
pub const HostChange = struct { computer: ComputerId, host: Host };
/// `value` travels only on the host socket and never enters the core (`mvp-api`).
pub const SecretAdd = struct { name: SecretName, allowed_hosts: SecretHosts, value: SecretValue };
pub const Attach = struct { secret: SecretId, computer: ComputerId, env_var: EnvVar };
pub const Detach = struct { secret: SecretId, computer: ComputerId };
pub const CheckpointCreate = struct { computer: ComputerId, label: ?Label };
pub const Restore = struct { computer: ComputerId, checkpoint: CheckpointId };
pub const Fork = struct { computer: ComputerId, checkpoint: CheckpointId, name: Name };
pub const Diff = struct { computer: ComputerId, from: CheckpointId, to: CheckpointId, after: ?u32 };
pub const CheckpointsQuery = struct { computer: ComputerId, after: ?CheckpointId };
pub const SecretsQuery = struct { after: ?SecretId };
pub const LinksQuery = struct { after: ?LinkId };
pub const PortOpen = struct { computer: ComputerId, guest_port: u16, kind: PortKind };
/// Which kinds of record lines a query returns: one bit per kind, all when null.
pub const RecordKind = enum(u6) {
    model_call = 0,
    tool_call = 1,
    file_change = 2,
    host_reached = 3,
    control = 4,
    gap = 5,
    report = 6,
};
/// Whether a query returns facts Silo saw, reports from inside the computer, or both.
pub const RecordIs = enum(u8) { all = 1, fact = 2, report = 3 };
pub const RecordQuery = struct {
    computer: ComputerId,
    since_ns: ?i64,
    until_ns: ?i64,
    kinds: ?u64,
    is: RecordIs,
    limit: ?u32,
    /// The line to continue after, from the previous page.
    after_seq: ?u64,
};
pub const ReceiptsList = struct { computer: ComputerId, since_ns: ?i64, until_ns: ?i64, after: ?ReceiptId };
pub const ReceiptBetween = struct { computer: ComputerId, from: CheckpointId, to: CheckpointId };
pub const ReceiptGet = union(enum(u8)) { by_id: ReceiptId = 1, between: ReceiptBetween = 2 };
pub const ReceiptExport = struct {
    receipt: ReceiptId,
    format: ExportFormat,
    include_record: bool,
    include_diffs: bool,
    dest_path: ?Path,
};

pub const EngineCall = union(enum(u8)) { status: void = 1, snapshot: void = 2, follow: Follow = 3 };
pub const ComputersCall = union(enum(u8)) {
    setup: Setup = 1,
    list: void = 2,
    get: ComputerRef = 3,
    start: ComputerRef = 4,
    stop: ComputerRef = 5,
    pause: ComputerRef = 6,
    @"resume": ComputerRef = 7,
    drop: ComputerRef = 8,
    ssh_info: ComputerRef = 9,
};
pub const NetworkCall = union(enum(u8)) {
    set_mode: SetMode = 1,
    allow_host: HostChange = 2,
    revoke_host: HostChange = 3,
    list_hosts: ComputerRef = 4,
};
pub const SecretsCall = union(enum(u8)) {
    add: SecretAdd = 1,
    list: SecretsQuery = 2,
    attach: Attach = 3,
    detach: Detach = 4,
    delete: SecretRef = 5,
};
pub const CheckpointsCall = union(enum(u8)) {
    create: CheckpointCreate = 1,
    list: CheckpointsQuery = 2,
    restore: Restore = 3,
    fork: Fork = 4,
    diff: Diff = 5,
};
pub const LinksCall = union(enum(u8)) { list_pending: LinksQuery = 1, approve: LinkRef = 2, deny: LinkRef = 3 };
pub const PortsCall = union(enum(u8)) { list: ComputerFilter = 1, open: PortOpen = 2, close: PortRef = 3 };
pub const RecordCall = union(enum(u8)) { query: RecordQuery = 1, head: ComputerRef = 2, verify: ComputerRef = 3 };
pub const ReceiptsCall = union(enum(u8)) {
    list: ReceiptsList = 1,
    get: ReceiptGet = 2,
    @"export": ReceiptExport = 3,
};

/// The body of a `request` or a `read`: the call, and the history its session belongs to. A
/// session of another history is refused as `session_evicted`, so a session id of a rebuilt
/// engine never stands for one of the history before.
pub const Request = struct {
    history: HistoryId,
    call: Call,
};

pub const Call = union(Group) {
    engine: EngineCall,
    computers: ComputersCall,
    network: NetworkCall,
    secrets: SecretsCall,
    checkpoints: CheckpointsCall,
    links: LinksCall,
    ports: PortsCall,
    record: RecordCall,
    receipts: ReceiptsCall,
};

/// How a call is carried: a read is answered from the state as of the last flushed input, a
/// stream follows events, and only a mutating call is an input of the core.
pub const CallKind = enum(u8) { read = 1, stream = 2, mutating = 3 };

pub fn callKind(call: *const Call) CallKind {
    return switch (call.*) {
        .engine => |c| switch (c) {
            .status, .snapshot => .read,
            .follow => .stream,
        },
        .computers => |c| switch (c) {
            .list, .get, .ssh_info => .read,
            .setup, .start, .stop, .pause, .@"resume", .drop => .mutating,
        },
        .network => |c| switch (c) {
            .list_hosts => .read,
            .set_mode, .allow_host, .revoke_host => .mutating,
        },
        .secrets => |c| switch (c) {
            .list => .read,
            .add, .attach, .detach, .delete => .mutating,
        },
        .checkpoints => |c| switch (c) {
            .list, .diff => .read,
            .create, .restore, .fork => .mutating,
        },
        .links => |c| switch (c) {
            .list_pending => .read,
            .approve, .deny => .mutating,
        },
        .ports => |c| switch (c) {
            .list => .read,
            .open, .close => .mutating,
        },
        .record => |c| switch (c) {
            .query => .stream,
            .head, .verify => .read,
        },
        .receipts => |c| switch (c) {
            .list, .get, .@"export" => .read,
        },
    };
}

// ---------------------------------------------------------------------------------------------
// Replies, events and other message bodies
// ---------------------------------------------------------------------------------------------

/// What an accepted mutating call returns. Each call fills the fields it names in `mvp-api`.
pub const Accepted = struct {
    op: ?OperationId = null,
    computer: ?ComputerId = null,
    secret: ?SecretId = null,
    checkpoint: ?CheckpointId = null,
    link: ?LinkId = null,
    port: ?PortId = null,
    host_port: ?u16 = null,
    /// `secrets.add`: the secret as the engine holds it.
    secret_name: ?SecretName = null,
    allowed_hosts: ?SecretHosts = null,
    /// `secrets.attach`: what the computer sees in place of the secret.
    placeholder: ?Placeholder = null,
};

pub const Placeholder = Text(40);

pub const Reply = union(enum(u8)) {
    accepted: Accepted = 1,
    refused: ErrorCode = 2,
};

/// The placeholder a computer sees in place of an attached secret. It names the secret and is not
/// secret itself.
pub fn placeholder(secret: SecretId) Placeholder {
    var out: Placeholder = .{};
    const written = std.fmt.bufPrint(&out.bytes, "silo-secret-{d}", .{@backingInt(secret)}) catch |err| switch (err) {
        // 40 bytes hold the prefix and any u64.
        error.NoSpaceLeft => return out,
    };
    out.len = @intCast(written.len);
    return out;
}

/// The digest of a secret's value that a `secrets.add` request carries into the core in place
/// of the value, so a repeat with another value is told apart. Keyed, so the digest on disk
/// tells nothing about the value without the key, which stays outside the engine's files.
pub fn secretValueDigest(key: *const [32]u8, value: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&out, value, key);
    return out;
}

// ---------------------------------------------------------------------------------------------
// Sealing: what the transport hands the core
// ---------------------------------------------------------------------------------------------

/// `secrets.add` as the core receives it: the value is replaced by its keyed digest.
pub const SealedSecretAdd = struct { name: SecretName, allowed_hosts: SecretHosts, value_digest: [32]u8 };
/// Its `add` has a tag of its own, so a body that was never sealed is refused, never read as
/// one that was.
pub const SealedSecretsCall = union(enum(u8)) {
    add: SealedSecretAdd = 6,
    list: SecretsQuery = 2,
    attach: Attach = 3,
    detach: Detach = 4,
    delete: SecretRef = 5,
};
/// A call as the core receives it: the same as `Call`, but a secret's value never in it.
pub const SealedCall = union(Group) {
    engine: EngineCall,
    computers: ComputersCall,
    network: NetworkCall,
    secrets: SealedSecretsCall,
    checkpoints: CheckpointsCall,
    links: LinksCall,
    ports: PortsCall,
    record: RecordCall,
    receipts: ReceiptsCall,
};
pub const SealedRequest = struct { history: HistoryId, call: SealedCall };

pub const SealError = FrameError || DecodeError || EncodeError;

/// What the transport holds after sealing a request: the sealed body for the core, and the
/// secret's value, when the call carries one, for the secret store and nothing else.
pub const Sealed = struct {
    body: []u8,
    secret_value: ?[]const u8,
};

/// Turns a request as it arrived into the body the core reads. The frame is checked; for
/// `secrets.add` the value is replaced by `secretValueDigest(key, value)`, and handed back apart
/// in `Sealed.secret_value`, pointing into `body_in`. This runs in the transport, outside the
/// core, so a secret's value never enters the core's code.
pub fn seal(key: *const [32]u8, header: Header, body_in: []const u8, out: []u8, scratch: *Request) SealError!Sealed {
    // Always wipe the decoded copy of any secret value, including on decode or encode errors.
    defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
    try checkFrame(header, body_in);
    try decodeAll(Request, body_in, scratch);
    var value: ?[]const u8 = null;
    const call: SealedCall = switch (scratch.call) {
        .engine => |c| .{ .engine = c },
        .computers => |c| .{ .computers = c },
        .network => |c| .{ .network = c },
        .secrets => |*c| .{
            .secrets = switch (c.*) {
                .add => |*a| blk: {
                    // The value is the last field of the request, so its bytes end the body.
                    value = body_in[body_in.len - a.value.len ..];
                    break :blk .{ .add = .{ .name = a.name, .allowed_hosts = a.allowed_hosts, .value_digest = secretValueDigest(key, a.value.slice()) } };
                },
                .list => |q| .{ .list = q },
                .attach => |q| .{ .attach = q },
                .detach => |q| .{ .detach = q },
                .delete => |q| .{ .delete = q },
            },
        },
        .checkpoints => |c| .{ .checkpoints = c },
        .links => |c| .{ .links = c },
        .ports => |c| .{ .ports = c },
        .record => |c| .{ .record = c },
        .receipts => |c| .{ .receipts = c },
    };
    const sealed: SealedRequest = .{ .history = scratch.history, .call = call };
    return .{ .body = try encodeToBuffer(SealedRequest, &sealed, out), .secret_value = value };
}

pub const CallRefused = struct { session: SessionId, number: u64, code: ErrorCode };
/// A new computer starts with no allowed host.
pub const ComputerAdded = struct {
    computer: ComputerId,
    name: Name,
    role: Role,
    state: ComputerState,
    network_mode: NetworkMode,
    parent_checkpoint: ?CheckpointId,
    op: ?OperationId,
};
pub const ComputerStateChanged = struct { computer: ComputerId, state: ComputerState };
pub const ComputerCheckpoint = struct { computer: ComputerId, checkpoint: CheckpointId };
pub const SecretAdded = struct { secret: SecretId, name: SecretName };
pub const SecretHost = struct { secret: SecretId, host: Host };
pub const LinkResolved = struct { link: LinkId, outcome: LinkOutcome };
pub const PortStateChanged = struct { port: PortId, state: PortState };
pub const OperationStarted = struct {
    op: OperationId,
    computer: ?ComputerId,
    kind: OperationKind,
    /// Whether the operation holds its computer until it finishes.
    holds_computer: bool,
};
pub const OperationFinished = struct { op: OperationId, outcome: OperationOutcome };

/// What happened. Every change of the state the clients see puts out one of these.
pub const Event = union(enum(u8)) {
    session_registered: SessionRef = 1,
    session_evicted: SessionRef = 2,
    call_refused: CallRefused = 3,
    computer_added: ComputerAdded = 4,
    computer_state: ComputerStateChanged = 5,
    computer_dropped: ComputerRef = 6,
    computer_checkpoint: ComputerCheckpoint = 7,
    network_mode: SetMode = 8,
    host_allowed: HostChange = 9,
    host_revoked: HostChange = 10,
    secret_added: SecretAdded = 11,
    secret_host: SecretHost = 12,
    secret_attached: Attach = 13,
    secret_detached: Detach = 14,
    secret_deleted: SecretRef = 15,
    link_requested: LinkRow = 16,
    link_resolved: LinkResolved = 17,
    port_opening: PortRow = 18,
    port_state: PortStateChanged = 19,
    port_closed: PortRef = 20,
    operation_started: OperationStarted = 21,
    operation_finished: OperationFinished = 22,
};

/// An event with its number. `ends_input` marks the last event of one input: a client applies
/// events only up to such a mark, so it never holds a state between two events of one input.
pub const EventRecord = struct {
    seq: EventSeq,
    ends_input: bool,
    event: Event,
};

pub const events_per_message_max = 48;

// ---------------------------------------------------------------------------------------------
// Replies to reads
// ---------------------------------------------------------------------------------------------

pub const RecorderState = enum(u8) { running = 1, behind = 2, stopped = 3 };
pub const EngineStatus = struct {
    version: u16,
    history: HistoryId,
    event_seq: EventSeq,
    recorder_acked_seq: EventSeq,
    recorder_state: RecorderState,
    computers_count: u16,
};

/// A computer without its hosts, which `network.list_hosts` gives.
pub const ComputerSummary = struct {
    id: ComputerId,
    name: Name,
    role: Role,
    state: ComputerState,
    network_mode: NetworkMode,
    ssh_alias: Text(64),
    last_checkpoint: ?CheckpointId,
    parent_checkpoint: ?CheckpointId,
    op: ?OperationId,
};
pub const ComputerList = struct { rows: List(ComputerSummary, 32) };
pub const SshInfo = struct {
    ssh_alias: Text(64),
    user: Text(32),
    config_installed: bool,
    ssh_command: Text(256),
};
pub const HostLists = struct {
    allowed: List(Host, 64),
    seen: List(Host, 64),
    denied: List(Host, 64),
};
pub const SecretSummary = struct {
    id: SecretId,
    name: SecretName,
    allowed_hosts: SecretHosts,
    attached_computers: List(ComputerId, 32),
};
/// A page of rows; `next` is what to pass as `after` for the next page, when there is one.
pub const SecretList = struct { rows: List(SecretSummary, 16), next: ?SecretId };
pub const CheckpointTrigger = enum(u8) { asked = 1, scheduled = 2, before_restore = 3, before_drop = 4 };
pub const CheckpointRow = struct {
    id: CheckpointId,
    created_at_ns: i64,
    trigger: CheckpointTrigger,
    label: ?Label,
    parent: ?CheckpointId,
};
pub const CheckpointList = struct { rows: List(CheckpointRow, 256), next: ?CheckpointId };
pub const DiffKind = enum(u8) { added = 1, removed = 2, changed = 3 };
pub const DiffRow = struct { path: Path, kind: DiffKind, size_before: ?u64, size_after: ?u64 };
pub const DiffList = struct { rows: List(DiffRow, 48), next: ?u32 };
pub const LinkList = struct { rows: List(LinkRow, 32), next: ?LinkId };
pub const PortList = struct { rows: List(PortRow, 128) };
pub const RecordHead = struct { seq: u64, hash: [32]u8, time_ns: i64 };
pub const RecordVerify = struct { ok: bool, checked_lines: u64, first_bad_seq: ?u64 };
/// A page of record lines, as JSONL text with `"v":1` on each line.
pub const RecordLines = struct { lines: Text(60000), next_seq: ?u64 };
pub const ReceiptSummary = struct {
    id: ReceiptId,
    computer: ComputerId,
    from: ?CheckpointId,
    to: ?CheckpointId,
    started_ns: i64,
    ended_ns: i64,
    title: Text(128),
};
pub const ReceiptList = struct { rows: List(ReceiptSummary, 128), next: ?ReceiptId };
pub const FactKind = enum(u8) { model_call = 1, tool_call = 2, file_change = 3, host_reached = 4, gap = 5 };
pub const Fact = struct { kind: FactKind, text: Text(512) };
/// A receipt: the facts Silo saw, kept apart from the agent's own summary, which is unverified.
pub const Receipt = struct {
    summary: ReceiptSummary,
    facts: List(Fact, 64),
    unverified_summary: ?Text(8192),
};
pub const Chunk = struct { index: u16, count: u16, bytes: Text(60000) };
pub const ExportResult = union(enum(u8)) { text: Chunk = 1, written: Path = 2 };

/// The answer to each read, named by its group and action.
pub const ReadReply = union(enum(u8)) {
    engine_status: EngineStatus = 1,
    computers_list: ComputerList = 2,
    computers_get: ComputerSummary = 3,
    computers_ssh_info: SshInfo = 4,
    network_list_hosts: HostLists = 5,
    secrets_list: SecretList = 6,
    checkpoints_list: CheckpointList = 7,
    checkpoints_diff: DiffList = 8,
    links_list_pending: LinkList = 9,
    ports_list: PortList = 10,
    record_query: RecordLines = 11,
    record_head: RecordHead = 12,
    record_verify: RecordVerify = 13,
    receipts_list: ReceiptList = 14,
    receipts_get: Receipt = 15,
    receipts_export: ExportResult = 16,
    refused: ErrorCode = 17,
};

/// The body of a `reply`: the reply to a mutating call, or the answer to a read.
pub const ReplyBody = union(enum(u8)) { call: Reply = 1, read: ReadReply = 2 };

pub const Hello = struct { versions: List(u16, 8), role: ClientRole };
pub const Welcome = struct { version: u16, history: HistoryId, last_event: EventSeq };
pub const Registered = struct { session: SessionId };
pub const Events = struct { history: HistoryId, records: List(EventRecord, events_per_message_max) };
pub const Resync = struct { history: HistoryId, last_event: EventSeq };
pub const StateChunk = struct {
    history: HistoryId,
    event_seq: EventSeq,
    index: u16,
    count: u16,
    bytes: Text(60000),
};
pub const ErrorMsg = struct { code: ErrorCode };

/// The body type of each kind of message.
pub fn Body(comptime kind: Kind) type {
    return switch (kind) {
        .hello => Hello,
        .welcome => Welcome,
        .register => void,
        .registered => Registered,
        .request, .read => Request,
        .reply => ReplyBody,
        .state => StateChunk,
        .follow => Follow,
        .events => Events,
        .resync => Resync,
        .error_msg => ErrorMsg,
    };
}

// ---------------------------------------------------------------------------------------------
// The codec
// ---------------------------------------------------------------------------------------------

pub const EncodeError = error{NoSpace};
pub const DecodeError = error{ Truncated, TrailingBytes, InvalidTag, TooLong, InvalidBool };

/// Writes into a fixed buffer.
pub const BufferWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn writeAll(self: *BufferWriter, bytes: []const u8) EncodeError!void {
        if (bytes.len > self.buf.len - self.pos) return error.NoSpace;
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn written(self: *const BufferWriter) []u8 {
        return self.buf[0..self.pos];
    }
};

/// Hashes what is written, for a digest of an encoding without holding it.
pub const HashWriter = struct {
    hasher: std.crypto.hash.sha2.Sha256 = .init(.{}),

    pub fn writeAll(self: *HashWriter, bytes: []const u8) EncodeError!void {
        self.hasher.update(bytes);
    }

    pub fn final(self: *HashWriter) [32]u8 {
        return self.hasher.finalResult();
    }
};

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn take(self: *Reader, n: usize) DecodeError![]const u8 {
        if (n > self.bytes.len - self.pos) return error.Truncated;
        const out = self.bytes[self.pos..][0..n];
        self.pos += n;
        return out;
    }

    pub fn int(self: *Reader, comptime T: type) DecodeError!T {
        const b = try self.take(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
    }

    /// Refuses bytes left after the value.
    pub fn finish(self: *const Reader) DecodeError!void {
        if (self.pos != self.bytes.len) return error.TrailingBytes;
    }
};

fn writeInt(w: anytype, comptime T: type, value: T) EncodeError!void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, value, .little);
    try w.writeAll(&b);
}

pub fn encode(w: anytype, comptime T: type, value: *const T) EncodeError!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try writeInt(w, u8, @intFromBool(value.*)),
        .int => try writeInt(w, T, value.*),
        .@"enum" => |e| try writeInt(w, e.tag_type, @backingInt(value.*)),
        .optional => |o| if (value.*) |*inner| {
            try writeInt(w, u8, 1);
            try encode(w, o.child, inner);
        } else {
            try writeInt(w, u8, 0);
        },
        .array => |a| if (a.child == u8) {
            try w.writeAll(value);
        } else {
            for (value) |*item| try encode(w, a.child, item);
        },
        .@"struct" => |s| if (@hasDecl(T, "encodeWire")) {
            try value.encodeWire(w);
        } else {
            inline for (s.field_names, s.field_types) |name, F| try encode(w, F, &@field(value.*, name));
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            const tag = std.meta.activeTag(value.*);
            try writeInt(w, @typeInfo(Tag).@"enum".tag_type, @backingInt(tag));
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name)) try encode(w, F, &@field(value.*, name));
            }
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => unsupported(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => unsupported(T),
        .enum_literal, .spirv => unsupported(T),
    }
}

pub fn decodeInto(comptime T: type, r: *Reader, out: *T) DecodeError!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => out.* = switch (try r.int(u8)) {
            0 => false,
            1 => true,
            2...255 => return error.InvalidBool,
        },
        .int => out.* = try r.int(T),
        .@"enum" => |e| out.* = std.enums.fromInt(T, try r.int(e.tag_type)) orelse return error.InvalidTag,
        .optional => |o| switch (try r.int(u8)) {
            0 => out.* = null,
            1 => {
                var inner: o.child = undefined;
                // A decoded copy can hold a secret's value: it is wiped on every way out.
                defer std.crypto.secureZero(u8, std.mem.asBytes(&inner));
                try decodeInto(o.child, r, &inner);
                out.* = inner;
            },
            2...255 => return error.InvalidTag,
        },
        .array => |a| if (a.child == u8) {
            @memcpy(out, try r.take(a.len));
        } else {
            for (out) |*item| try decodeInto(a.child, r, item);
        },
        .@"struct" => |s| if (@hasDecl(T, "decodeWire")) {
            try T.decodeWire(out, r);
        } else {
            inline for (s.field_names, s.field_types) |name, F| try decodeInto(F, r, &@field(out.*, name));
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            const tag = std.enums.fromInt(Tag, try r.int(@typeInfo(Tag).@"enum".tag_type)) orelse
                return error.InvalidTag;
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name)) {
                    var payload: F = undefined;
                    // A decoded copy can hold a secret's value: it is wiped on every way out.
                    defer std.crypto.secureZero(u8, std.mem.asBytes(&payload));
                    try decodeInto(F, r, &payload);
                    out.* = @unionInit(T, name, payload);
                }
            }
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => unsupported(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => unsupported(T),
        .enum_literal, .spirv => unsupported(T),
    }
}

/// Decodes a whole buffer as one `T`, refusing trailing bytes.
pub fn decodeAll(comptime T: type, bytes: []const u8, out: *T) DecodeError!void {
    var r: Reader = .{ .bytes = bytes };
    try decodeInto(T, &r, out);
    try r.finish();
}

/// Encodes `value` into `buf` and returns the bytes written.
pub fn encodeToBuffer(comptime T: type, value: *const T, buf: []u8) EncodeError![]u8 {
    var w: BufferWriter = .{ .buf = buf };
    try encode(&w, T, value);
    return w.written();
}

pub fn digest(comptime T: type, value: *const T) [32]u8 {
    var w: HashWriter = .{};
    encode(&w, T, value) catch |err| switch (err) {
        // A HashWriter has no end, so it never runs out of space.
        error.NoSpace => {},
    };
    return w.final();
}

/// The largest encoding of any value of `T`.
pub fn maxEncodedSize(comptime T: type) usize {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => @sizeOf(T),
        .@"enum" => |e| @sizeOf(e.tag_type),
        .optional => |o| 1 + maxEncodedSize(o.child),
        .array => |a| a.len * maxEncodedSize(a.child),
        .@"struct" => |s| if (@hasDecl(T, "max_encoded_size")) T.max_encoded_size else blk: {
            var total: usize = 0;
            for (s.field_types) |F| total += maxEncodedSize(F);
            break :blk total;
        },
        .@"union" => |u| blk: {
            var largest: usize = 0;
            for (u.field_types) |F| largest = @max(largest, maxEncodedSize(F));
            break :blk @sizeOf(@typeInfo(u.tag_type.?).@"enum".tag_type) + largest;
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => unsupported(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => unsupported(T),
        .enum_literal, .spirv => unsupported(T),
    };
}

fn unsupported(comptime T: type) noreturn {
    @compileError("the protocol codec has no encoding for " ++ @typeName(T));
}

comptime {
    for (std.enums.values(Kind)) |kind| {
        if (maxEncodedSize(Body(kind)) > body_size_max) {
            @compileError("a message body can exceed the frame limit: " ++ @tagName(kind));
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a header round-trips and its reserved bytes must be zero" {
    const h: Header = .{ .version = 1, .kind = .request, .body_size = 3, .body_crc = crc32c("abc"), .session = 7, .number = 9 };
    var bytes: [header_size]u8 = undefined;
    encodeHeader(h, &bytes);
    const back = try decodeHeader(&bytes);
    try testing.expectEqual(h, back);
    try checkFrame(back, "abc");
    try testing.expectError(error.CrcMismatch, checkFrame(back, "abd"));

    var bad = bytes;
    bad[40] = 1;
    try testing.expectError(error.ReservedNotZero, decodeHeader(&bad));
    try testing.expectEqual(FrameVerdict{ .refuse = .invalid_input }, headerVerdict(error.ReservedNotZero));

    bad = bytes;
    std.mem.writeInt(u16, bad[4..6], 2, .little);
    try testing.expectError(error.VersionUnsupported, decodeHeader(&bad));
    try testing.expectEqual(FrameVerdict{ .refuse = .version_unsupported }, headerVerdict(error.VersionUnsupported));

    bad = bytes;
    std.mem.writeInt(u32, bad[8..12], body_size_max + 1, .little);
    try testing.expectError(error.BodyTooLarge, decodeHeader(&bad));

    bad = bytes;
    bad[0] = 'X';
    try testing.expectError(error.BadMagic, decodeHeader(&bad));

    bad = bytes;
    std.mem.writeInt(u16, bad[6..8], 99, .little);
    try testing.expectError(error.UnknownKind, decodeHeader(&bad));
}

test "CRC-32C is the Castagnoli checksum" {
    try testing.expectEqual(@as(u32, 0xe3069283), crc32c("123456789"));
}

test "a call round-trips and unknown tags and trailing bytes are refused" {
    const call: Call = .{ .network = .{ .allow_host = .{
        .computer = ids.make(ComputerId, 3),
        .host = try Host.init("api.example.com"),
    } } };
    var buf: [512]u8 = undefined;
    const bytes = try encodeToBuffer(Call, &call, &buf);
    var back: Call = undefined;
    try decodeAll(Call, bytes, &back);
    try testing.expectEqualSlices(u8, bytes, try encodeToBuffer(Call, &back, buf[256..]));

    var longer: [513]u8 = undefined;
    @memcpy(longer[0..bytes.len], bytes);
    longer[bytes.len] = 0;
    try testing.expectError(error.TrailingBytes, decodeAll(Call, longer[0 .. bytes.len + 1], &back));

    var bad_group = buf;
    bad_group[0] = 42;
    try testing.expectError(error.InvalidTag, decodeAll(Call, bad_group[0..bytes.len], &back));

    try testing.expectError(error.Truncated, decodeAll(Call, bytes[0 .. bytes.len - 1], &back));
}

test "text longer than its bound is refused when read" {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], 3, .little);
    @memcpy(buf[2..5], "abc");
    var t: Text(2) = undefined;
    try testing.expectError(error.TooLong, decodeAll(Text(2), buf[0..5], &t));
    try testing.expectError(error.TooLong, Text(2).init("abc"));
}

test "every call has a kind" {
    const read: Call = .{ .computers = .list };
    try testing.expectEqual(CallKind.read, callKind(&read));
    const stream: Call = .{ .engine = .{ .follow = .{ .history = ids.make(HistoryId, 1), .after = ids.make(EventSeq, 0) } } };
    try testing.expectEqual(CallKind.stream, callKind(&stream));
    const mutating: Call = .{ .ports = .{ .close = .{ .port = ids.make(PortId, 1) } } };
    try testing.expectEqual(CallKind.mutating, callKind(&mutating));
}
