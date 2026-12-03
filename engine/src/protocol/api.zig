//! The engine's protocol, version 2: the one definition of every message, call, reply, event and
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

/// The limits this build's tables are made with (`core/limits.zig`), chosen when building. The
/// whole state travels as its tables, so an engine and a client hold as many rows only when they
/// are built with the same one.
pub const limits_profile = @import("build_options").limits_profile;

/// The protocol version this definition describes. Version 3: a `welcome` carries the nonce every
/// later message echoes in its header, and the states, events and outcomes of a helper's
/// generation and policy numbers. Version 2 had none of them.
pub const version: u16 = 3;
/// The versions a reader of this build accepts. Any other is refused with `version_unsupported`.
pub const versions_read = [_]u16{3};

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
    /// The nonce the engine's `welcome` gave this connection, echoed by every message after it
    /// (`who-can-call-the-engine-v2`); zero in a `hello` and in what the engine sends.
    nonce: [nonce_size]u8 = @splat(0),
};

/// The size of the nonce a `welcome` gives and every later message of the connection echoes.
pub const nonce_size = 32;

pub const HeaderError = error{
    BadMagic,
    VersionUnsupported,
    UnknownKind,
    BodyTooLarge,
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
    };
}

pub fn frameVerdict(err: FrameError) FrameVerdict {
    return switch (err) {
        error.BodyTooLarge, error.BodySizeMismatch, error.CrcMismatch => .close,
    };
}

/// Slicing-by-8 CRC32C tables (Castagnoli, reflected polynomial `0x82F6_3B78`). Kept local here
/// because `protocol` has no dependency on `helper/storage`, which keeps its own table for the
/// same reason.
const crc32c_tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(50_000);
    const poly: u32 = 0x82F6_3B78;
    var t: [8][256]u32 = undefined;
    for (&t[0], 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = (c >> 1) ^ ((c & 1) * poly);
        e.* = c;
    }
    for (1..8) |k| {
        for (0..256) |i| {
            const prev = t[k - 1][i];
            t[k][i] = (prev >> 8) ^ t[0][prev & 0xFF];
        }
    }
    break :blk t;
};

pub fn crc32c(bytes: []const u8) u32 {
    var c: u32 = 0xFFFF_FFFF;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const lo = std.mem.readInt(u32, bytes[i..][0..4], .little) ^ c;
        const hi = std.mem.readInt(u32, bytes[i + 4 ..][0..4], .little);
        c = crc32c_tables[7][lo & 0xFF] ^
            crc32c_tables[6][(lo >> 8) & 0xFF] ^
            crc32c_tables[5][(lo >> 16) & 0xFF] ^
            crc32c_tables[4][lo >> 24] ^
            crc32c_tables[3][hi & 0xFF] ^
            crc32c_tables[2][(hi >> 8) & 0xFF] ^
            crc32c_tables[1][(hi >> 16) & 0xFF] ^
            crc32c_tables[0][hi >> 24];
    }
    while (i < bytes.len) : (i += 1) {
        c = crc32c_tables[0][(c ^ bytes[i]) & 0xFF] ^ (c >> 8);
    }
    return ~c;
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
    out[32..64].* = header.nonce;
}

pub fn decodeHeader(bytes: *const [header_size]u8) HeaderError!Header {
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.BadMagic;
    const v = std.mem.readInt(u16, bytes[4..6], .little);
    if (std.mem.indexOfScalar(u16, &versions_read, v) == null) return error.VersionUnsupported;
    const kind = std.enums.fromInt(Kind, std.mem.readInt(u16, bytes[6..8], .little)) orelse
        return error.UnknownKind;
    const body_size = std.mem.readInt(u32, bytes[8..12], .little);
    if (body_size > body_size_max) return error.BodyTooLarge;
    return .{
        .version = v,
        .kind = kind,
        .body_size = body_size,
        .body_crc = std.mem.readInt(u32, bytes[12..16], .little),
        .session = std.mem.readInt(u64, bytes[16..24], .little),
        .number = std.mem.readInt(u64, bytes[24..32], .little),
        .nonce = bytes[32..64].*,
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

/// A number never names two failures: 13 and 18 name nothing.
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
    disk_too_small = 14,
    unknown_computer = 15,
    invalid_state = 16,
    operation_under_way = 17,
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

/// What a bounded text holds. Two texts of different kinds are different types, whatever their
/// bounds, so a host is never passed where a secret's name is expected.
pub const TextKind = enum {
    computer_name,
    secret_name,
    host,
    env_var,
    label,
    url,
    path,
    secret_value,
    placeholder,
    ssh_alias,
    ssh_user,
    ssh_command,
    record_lines,
    receipt_title,
    fact,
    chunk,
};

/// Text of kind `kind`, of at most `max` bytes, held in place. Bytes past `len` are always zero.
pub fn Text(comptime max: u16, comptime kind: TextKind) type {
    return struct {
        const Self = @This();
        pub const capacity = max;
        pub const text_kind: TextKind = kind;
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

        /// Adds an item to a list the caller knows has room.
        pub fn appendAssumeCapacity(self: *Self, item: T) void {
            std.debug.assert(self.len < max);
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

/// The texts of the protocol, each with its bound. Validation refuses anything longer.
pub const ComputerName = Text(32, .computer_name);
pub const SecretName = Text(63, .secret_name);
pub const Host = Text(253, .host);
pub const EnvVar = Text(63, .env_var);
pub const Label = Text(63, .label);
pub const Url = Text(1024, .url);
pub const Path = Text(1024, .path);
pub const SecretValue = Text(4096, .secret_value);
/// What a computer sees in place of an attached secret.
pub const Placeholder = Text(40, .placeholder);
pub const SshAlias = Text(64, .ssh_alias);
pub const SshUser = Text(32, .ssh_user);
pub const SshCommand = Text(256, .ssh_command);
/// A page of record lines.
pub const RecordText = Text(60000, .record_lines);
pub const ReceiptTitle = Text(128, .receipt_title);
pub const FactText = Text(512, .fact);
/// One part of an answer sent in several messages: the whole state, or an export's text.
pub const ChunkBytes = Text(60000, .chunk);
pub const secret_hosts_max = 8;
pub const SecretHosts = List(Host, secret_hosts_max);

// ---------------------------------------------------------------------------------------------
// Words of the state
// ---------------------------------------------------------------------------------------------

pub const NetworkMode = enum(u8) { open = 1, limited = 2, closed = 3 };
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
    /// The engine does not know whether the computer runs: a start or a stop gave up on its
    /// deadline. It stays so until its helper is seen gone, or a stop proves it.
    not_observed = 11,
};
pub const PortKind = enum(u8) { oneshot_callback = 1, forward = 2 };
pub const PortState = enum(u8) { opening = 1, open = 2, closing = 3 };
/// `cancelled`: the computer that asked stopped, was restored, exited or was closed before the
/// link was answered.
pub const LinkOutcome = enum(u8) { approved = 1, denied = 2, expired = 3, cancelled = 4 };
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
    name: ComputerName,
    state: ComputerState,
    network_mode: NetworkMode,
    last_checkpoint: ?CheckpointId,
    /// The computer this one was forked from and the checkpoint of it the fork was made from; both
    /// null for a computer set up from nothing. The source may be dropped since.
    parent_computer: ?ComputerId,
    parent_checkpoint: ?CheckpointId,
    /// The operation that holds this computer, if any.
    op: ?OperationId,
    hosts: List(Host, 64),
    /// The generation of the helper last launched for this computer: each start launches the
    /// next. What a helper of another generation says of the computer changes nothing.
    helper_gen: u32,
    /// The number of the last policy you asked for: its network mode, hosts and attached
    /// secrets. Each change takes the next.
    policy_epoch: u64,
    /// The number of the last policy the computer's helper confirmed it applies.
    acked_epoch: u64,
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
    /// The awake time a one-shot port closes at, whatever it forwarded by then.
    expires_awake_ns: u64,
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
pub const Setup = struct { name: ComputerName, network_mode: NetworkMode };
pub const SetMode = struct { computer: ComputerId, mode: NetworkMode };
pub const HostChange = struct { computer: ComputerId, host: Host };
/// `value` travels only on the host socket and never enters the core (`mvp-api`).
pub const SecretAdd = struct { name: SecretName, allowed_hosts: SecretHosts, value: SecretValue };
pub const Attach = struct { secret: SecretId, computer: ComputerId, env_var: EnvVar };
pub const Detach = struct { secret: SecretId, computer: ComputerId };
pub const CheckpointCreate = struct { computer: ComputerId, label: ?Label };
pub const Restore = struct { computer: ComputerId, checkpoint: CheckpointId };
pub const Fork = struct { computer: ComputerId, checkpoint: CheckpointId, name: ComputerName };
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
    /// The computer whose record is read, or the engine's own record when null.
    computer: ?ComputerId,
    since_ns: ?i64,
    until_ns: ?i64,
    kinds: ?u64,
    is: RecordIs,
    limit: ?u32,
    /// The line to continue after, from the previous page.
    after_seq: ?u64,
};
pub const ReceiptsList = struct { computer: ComputerId, since_ns: ?i64, until_ns: ?i64, after: ?ReceiptId };
/// The span from `from` to `to`, a checkpoint taken of `computer`. `from` is a checkpoint taken
/// of `computer` before `to`, or one taken of a computer `computer` was forked from, at any
/// depth, at or before the checkpoint that fork was made from.
pub const ReceiptBetween = struct { computer: ComputerId, from: CheckpointId, to: CheckpointId };
pub const ReceiptGet = union(enum(u8)) { by_id: ReceiptId = 1, between: ReceiptBetween = 2 };
pub const ReceiptExport = struct {
    /// The receipt exported: one named by its id, or the span between two checkpoints.
    target: ReceiptGet,
    format: ExportFormat,
    include_record: bool,
    include_diffs: bool,
    dest_path: ?Path,
};

// A call is a mutating call or a read, and each has a type of its own: a `request` carries a
// `MutationCall` and a `read` a `ReadCall`, so neither can hold the other once it is decoded.
// Each keeps the number of its group and of its action, so the bytes of a call are the same
// whichever of the two types wrote them, and bytes of the other kind are refused as an unknown
// tag.

pub const EngineRead = union(enum(u8)) { status: void = 1, snapshot: void = 2 };
pub const ComputersMutation = union(enum(u8)) {
    setup: Setup = 1,
    start: ComputerRef = 4,
    stop: ComputerRef = 5,
    pause: ComputerRef = 6,
    @"resume": ComputerRef = 7,
    drop: ComputerRef = 8,
};
pub const ComputersRead = union(enum(u8)) { list: void = 2, get: ComputerRef = 3, ssh_info: ComputerRef = 9 };
pub const NetworkMutation = union(enum(u8)) { set_mode: SetMode = 1, allow_host: HostChange = 2, revoke_host: HostChange = 3 };
pub const NetworkRead = union(enum(u8)) { list_hosts: ComputerRef = 4 };
pub const SecretsMutation = union(enum(u8)) { add: SecretAdd = 1, attach: Attach = 3, detach: Detach = 4, delete: SecretRef = 5 };
pub const SecretsRead = union(enum(u8)) { list: SecretsQuery = 2 };
pub const CheckpointsMutation = union(enum(u8)) { create: CheckpointCreate = 1, restore: Restore = 3, fork: Fork = 4 };
pub const CheckpointsRead = union(enum(u8)) { list: CheckpointsQuery = 2, diff: Diff = 5 };
pub const LinksMutation = union(enum(u8)) { approve: LinkRef = 2, deny: LinkRef = 3 };
pub const LinksRead = union(enum(u8)) { list_pending: LinksQuery = 1 };
pub const PortsMutation = union(enum(u8)) { open: PortOpen = 2, close: PortRef = 3 };
pub const PortsRead = union(enum(u8)) { list: ComputerFilter = 1 };
/// A null computer reads the engine's own record, which holds every event.
pub const RecordRead = union(enum(u8)) { query: RecordQuery = 1, head: ComputerFilter = 2, verify: ComputerFilter = 3 };
pub const ReceiptsRead = union(enum(u8)) {
    list: ReceiptsList = 1,
    get: ReceiptGet = 2,
    @"export": ReceiptExport = 3,
};

/// A call that changes the state: the only kind that is an input of the core.
pub const MutationCall = union(enum(u8)) {
    computers: ComputersMutation = 2,
    network: NetworkMutation = 3,
    secrets: SecretsMutation = 4,
    checkpoints: CheckpointsMutation = 5,
    links: LinksMutation = 6,
    ports: PortsMutation = 7,
};

/// A call answered from the state as of the last flushed input, which it never changes.
pub const ReadCall = union(enum(u8)) {
    engine: EngineRead = 1,
    computers: ComputersRead = 2,
    network: NetworkRead = 3,
    secrets: SecretsRead = 4,
    checkpoints: CheckpointsRead = 5,
    links: LinksRead = 6,
    ports: PortsRead = 7,
    record: RecordRead = 8,
    receipts: ReceiptsRead = 9,
};

/// The body of a `request`: the mutating call, and the history its session belongs to. A session
/// of another history is refused as `session_evicted`, so a session id of a rebuilt engine never
/// stands for one of the history before.
pub const Request = struct {
    history: HistoryId,
    call: MutationCall,
};

/// The body of a `read`: the read, and the history the caller believes the engine is in.
pub const Read = struct {
    history: HistoryId,
    call: ReadCall,
};

comptime {
    // Both halves of a group carry the group's number, and no action's number or name is in
    // both: bytes written as one half never read as the other.
    for (.{ MutationCall, ReadCall }) |Half| {
        const half = @typeInfo(Half).@"union";
        for (half.field_names) |group| {
            if (@backingInt(@field(half.tag_type.?, group)) != @backingInt(@field(Group, group))) {
                @compileError("a group's number differs from `Group`: " ++ group);
            }
        }
    }
    const reads = @typeInfo(ReadCall).@"union";
    const mutations = @typeInfo(MutationCall).@"union";
    for (mutations.field_names, mutations.field_types) |group, Mutations| {
        const Reads = reads.field_types[std.mem.indexOfScalar(u8, &groupNumbers(ReadCall), @backingInt(@field(Group, group))).?];
        const m = @typeInfo(Mutations).@"union";
        const r = @typeInfo(Reads).@"union";
        for (m.field_names) |action| {
            for (r.field_names) |read| {
                if (std.mem.eql(u8, action, read) or @backingInt(@field(m.tag_type.?, action)) == @backingInt(@field(r.tag_type.?, read))) {
                    @compileError("an action is both a mutating call and a read: " ++ group ++ "." ++ action);
                }
            }
        }
    }
}

/// The group numbers of a half of the calls, in the order of its fields.
fn groupNumbers(comptime Half: type) [@typeInfo(Half).@"union".field_names.len]u8 {
    const u = @typeInfo(Half).@"union";
    var out: [u.field_names.len]u8 = undefined;
    for (u.field_names, 0..) |name, i| out[i] = @backingInt(@field(u.tag_type.?, name));
    return out;
}

// ---------------------------------------------------------------------------------------------
// Replies, events and other message bodies
// ---------------------------------------------------------------------------------------------

pub const ComputerAccepted = struct { op: OperationId, computer: ComputerId };
pub const SecretAccepted = struct { secret: SecretId, name: SecretName, allowed_hosts: SecretHosts };
pub const AttachmentAccepted = struct { op: OperationId, secret: SecretId, computer: ComputerId, placeholder: Placeholder };
pub const CheckpointAccepted = struct { op: OperationId, checkpoint: CheckpointId };
pub const LinkAccepted = struct { op: OperationId, link: LinkId };
pub const LinkCallbackAccepted = struct { op: OperationId, link: LinkId, port: PortId, host_port: u16 };
pub const PortAccepted = struct { op: OperationId, port: PortId, host_port: u16 };

/// What an accepted mutating call returns: what its call names in `mvp-api`, and nothing else.
pub const Accepted = union(enum(u8)) {
    /// The state already is what the call asks for: nothing was started.
    unchanged: void = 1,
    /// An operation was started, and nothing else is new.
    op: OperationId = 2,
    /// `computers.setup` and `checkpoints.fork`: the new computer.
    computer: ComputerAccepted = 3,
    /// `secrets.add`: the secret as the engine holds it.
    secret: SecretAccepted = 4,
    /// `secrets.attach`: what the computer sees in place of the secret.
    attachment: AttachmentAccepted = 5,
    /// `checkpoints.create`: the checkpoint being made.
    checkpoint: CheckpointAccepted = 6,
    /// `links.approve` of a link with no callback.
    link: LinkAccepted = 7,
    /// `links.approve` of a link with a callback: the port on your Mac that takes it.
    link_callback: LinkCallbackAccepted = 8,
    /// `links.deny`.
    link_denied: LinkId = 9,
    /// `ports.open`.
    port: PortAccepted = 10,
};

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
    var mac: std.crypto.auth.hmac.sha2.HmacSha256 = .init(key);
    // The state holds the value's last bytes, all of a short one, and the key: wiped once done.
    defer std.crypto.secureZero(u8, std.mem.asBytes(&mac));
    mac.update(value);
    mac.final(&out);
    return out;
}

// ---------------------------------------------------------------------------------------------
// Sealing: what the transport hands the core
// ---------------------------------------------------------------------------------------------

/// `secrets.add` as the core receives it: the value is replaced by its keyed digest.
pub const SealedSecretAdd = struct { name: SecretName, allowed_hosts: SecretHosts, value_digest: [32]u8 };
/// Its `add` has a tag of its own, so a body that was never sealed is refused, never read as
/// one that was.
pub const SealedSecretsMutation = union(enum(u8)) {
    add: SealedSecretAdd = 6,
    attach: Attach = 3,
    detach: Detach = 4,
    delete: SecretRef = 5,
};
/// A mutating call as the core receives it: the same as `MutationCall`, but a secret's value
/// never in it.
pub const SealedCall = union(enum(u8)) {
    computers: ComputersMutation = 2,
    network: NetworkMutation = 3,
    secrets: SealedSecretsMutation = 4,
    checkpoints: CheckpointsMutation = 5,
    links: LinksMutation = 6,
    ports: PortsMutation = 7,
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
        .computers => |c| .{ .computers = c },
        .network => |c| .{ .network = c },
        .secrets => |*c| .{
            .secrets = switch (c.*) {
                .add => |*a| blk: {
                    // The value is the last field of the request, so its bytes end the body.
                    value = body_in[body_in.len - a.value.len ..];
                    break :blk .{ .add = .{ .name = a.name, .allowed_hosts = a.allowed_hosts, .value_digest = secretValueDigest(key, a.value.slice()) } };
                },
                .attach => |q| .{ .attach = q },
                .detach => |q| .{ .detach = q },
                .delete => |q| .{ .delete = q },
            },
        },
        .checkpoints => |c| .{ .checkpoints = c },
        .links => |c| .{ .links = c },
        .ports => |c| .{ .ports = c },
    };
    const sealed: SealedRequest = .{ .history = scratch.history, .call = call };
    return .{ .body = try encodeToBuffer(SealedRequest, &sealed, out), .secret_value = value };
}

pub const CallRefused = struct { session: SessionId, number: u64, code: ErrorCode };
/// A new computer starts with no allowed host.
pub const ComputerAdded = struct {
    computer: ComputerId,
    name: ComputerName,
    state: ComputerState,
    network_mode: NetworkMode,
    parent_computer: ?ComputerId,
    parent_checkpoint: ?CheckpointId,
    op: ?OperationId,
};
pub const ComputerStateChanged = struct { computer: ComputerId, state: ComputerState };
/// A computer is now at `checkpoint`: one just taken of it (`taken`), or one it went back to.
/// `parent` is the checkpoint it was at before, null when it was at none: of a checkpoint just
/// taken, the checkpoint it descends from. `label` is the text a checkpoint just taken was asked
/// for with; one gone back to has none here, as it had its own when it was taken.
pub const ComputerCheckpoint = struct {
    computer: ComputerId,
    checkpoint: CheckpointId,
    parent: ?CheckpointId,
    taken: bool,
    label: ?Label,
};
pub const SecretAdded = struct { secret: SecretId, name: SecretName };
pub const SecretHost = struct { secret: SecretId, host: Host };
// An event about a computer names it, even when its row is named another way: the record files
// the event under its computer from the event alone, though the events that first told of the
// row may have left the ring.
pub const LinkResolved = struct { link: LinkId, outcome: LinkOutcome, computer: ComputerId };
pub const PortStateChanged = struct { port: PortId, state: PortState, computer: ComputerId };
pub const PortClosed = struct { port: PortId, computer: ComputerId };
/// A computer's helper generation or policy numbers changed.
pub const ComputerEpochs = struct { computer: ComputerId, helper_gen: u32, policy_epoch: u64, acked_epoch: u64 };
pub const OperationStarted = struct {
    op: OperationId,
    computer: ?ComputerId,
    kind: OperationKind,
    /// Whether the operation holds its computer until it finishes.
    holds_computer: bool,
};
/// `computer` is the computer the operation was about, as `operation_started` told.
pub const OperationFinished = struct { op: OperationId, outcome: OperationOutcome, computer: ?ComputerId };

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
    port_closed: PortClosed = 20,
    operation_started: OperationStarted = 21,
    operation_finished: OperationFinished = 22,
    computer_epochs: ComputerEpochs = 23,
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
    name: ComputerName,
    state: ComputerState,
    network_mode: NetworkMode,
    ssh_alias: SshAlias,
    last_checkpoint: ?CheckpointId,
    parent_computer: ?ComputerId,
    parent_checkpoint: ?CheckpointId,
    op: ?OperationId,
};
pub const ComputerList = struct { rows: List(ComputerSummary, 32) };
pub const SshInfo = struct {
    ssh_alias: SshAlias,
    user: SshUser,
    config_installed: bool,
    ssh_command: SshCommand,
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
pub const RecordLines = struct { lines: RecordText, next_seq: ?u64 };
pub const ReceiptSummary = struct {
    id: ReceiptId,
    computer: ComputerId,
    from: ?CheckpointId,
    to: ?CheckpointId,
    started_ns: i64,
    ended_ns: i64,
    title: ReceiptTitle,
};
pub const ReceiptList = struct { rows: List(ReceiptSummary, 128), next: ?ReceiptId };
pub const FactKind = enum(u8) { model_call = 1, tool_call = 2, file_change = 3, host_reached = 4, gap = 5 };
pub const Fact = struct { kind: FactKind, text: FactText };
/// A receipt: the facts Silo saw, oldest first, as many as `facts` holds.
pub const Receipt = struct {
    summary: ReceiptSummary,
    facts: List(Fact, 64),
    /// How many facts of the receipt come after those `facts` holds, at most `maxInt(u32)`: an
    /// export holds them all.
    omitted_facts: u32 = 0,
};
pub const Chunk = struct { index: u16, count: u16, bytes: ChunkBytes };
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
/// `nonce`: what every later message of the connection echoes in its header. The engine takes
/// a message only with it, from the peer whose audit token it read before sending it.
pub const Welcome = struct { version: u16, history: HistoryId, last_event: EventSeq, nonce: [nonce_size]u8 };
pub const Registered = struct { session: SessionId };
pub const Events = struct { history: HistoryId, records: List(EventRecord, events_per_message_max) };
pub const Resync = struct { history: HistoryId, last_event: EventSeq };
pub const StateChunk = struct {
    history: HistoryId,
    event_seq: EventSeq,
    index: u16,
    count: u16,
    bytes: ChunkBytes,
};
pub const ErrorMsg = struct { code: ErrorCode };

/// The body type of each kind of message.
pub fn Body(comptime kind: Kind) type {
    return switch (kind) {
        .hello => Hello,
        .welcome => Welcome,
        .register => void,
        .registered => Registered,
        .request => Request,
        .read => Read,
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
            const tag = tagOf(T, value);
            try writeInt(w, @typeInfo(Tag).@"enum".tag_type, @backingInt(tag));
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name)) try encode(w, F, constCaseOf(T, name, value));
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
                // Decoded in place, never through a copy: a copy would take its size of the
                // caller's stack, and could leave a secret's value behind on it.
                out.* = @as(o.child, undefined);
                // Part of a value that failed to decode can be part of a secret's value.
                errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
                try decodeInto(o.child, r, someOf(T, out));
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
            // Part of a value that failed to decode can be part of a secret's value.
            errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
            inline for (u.field_names, u.field_types) |name, F| {
                if (tag == @field(Tag, name)) {
                    // Decoded in place, never through a copy: a copy of each case would take
                    // its size of the caller's stack, all of them at once in a debug build.
                    out.* = @unionInit(T, name, undefined);
                    try decodeInto(F, r, caseOf(T, name, out));
                }
            }
        },
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => unsupported(T),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => unsupported(T),
        .enum_literal, .spirv => unsupported(T),
    }
}

// A debug build reads a union's case, or takes a pointer to its payload or to an optional's
// value, by loading the whole union or optional onto the stack: up to a frame's body of it.
// Done in a function of its own, never inlined, that copy is gone once the function returns,
// so copies never add up along a chain of calls or across the cases of one function, and a
// call fits the stack of a thread an app starts (512 KiB on macOS).

/// The case `u` holds.
pub noinline fn tagOf(comptime T: type, u: *const T) std.meta.Tag(T) {
    return std.meta.activeTag(u.*);
}

/// The payload of the case `name` of `u`, which holds that case.
pub noinline fn caseOf(comptime T: type, comptime name: []const u8, u: *T) *@FieldType(T, name) {
    return &@field(u.*, name);
}

/// The payload of the case `name` of `u`, which holds that case.
pub noinline fn constCaseOf(comptime T: type, comptime name: []const u8, u: *const T) *const @FieldType(T, name) {
    return &@field(u.*, name);
}

/// The value `opt` holds; it holds one.
noinline fn someOf(comptime T: type, opt: *T) *@typeInfo(T).optional.child {
    return &opt.*.?;
}

/// Decodes a whole buffer as one `T`, refusing trailing bytes. On a refusal `out` is wiped: what
/// was decoded of it can hold a secret's value.
pub fn decodeAll(comptime T: type, bytes: []const u8, out: *T) DecodeError!void {
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(out));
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
    const h: Header = .{ .version = version, .kind = .request, .body_size = 3, .body_crc = crc32c("abc"), .session = 7, .number = 9 };
    var bytes: [header_size]u8 = undefined;
    encodeHeader(h, &bytes);
    const back = try decodeHeader(&bytes);
    try testing.expectEqual(h, back);
    try checkFrame(back, "abc");
    try testing.expectError(error.CrcMismatch, checkFrame(back, "abd"));

    // The nonce a message echoes travels in the header's last 32 bytes.
    var echoed = h;
    echoed.nonce = @splat(9);
    encodeHeader(echoed, &bytes);
    try testing.expectEqual(echoed, try decodeHeader(&bytes));
    encodeHeader(h, &bytes);

    var bad = bytes;

    // Version 1, of before computers were peers, and a later one.
    for ([_]u16{ 1, 2, 4 }) |other| {
        bad = bytes;
        std.mem.writeInt(u16, bad[4..6], other, .little);
        try testing.expectError(error.VersionUnsupported, decodeHeader(&bad));
    }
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
    const call: MutationCall = .{ .network = .{ .allow_host = .{
        .computer = ids.make(ComputerId, 3),
        .host = try Host.init("api.example.com"),
    } } };
    var buf: [512]u8 = undefined;
    const bytes = try encodeToBuffer(MutationCall, &call, &buf);
    var back: MutationCall = undefined;
    try decodeAll(MutationCall, bytes, &back);
    try testing.expectEqualSlices(u8, bytes, try encodeToBuffer(MutationCall, &back, buf[256..]));

    var longer: [513]u8 = undefined;
    @memcpy(longer[0..bytes.len], bytes);
    longer[bytes.len] = 0;
    try testing.expectError(error.TrailingBytes, decodeAll(MutationCall, longer[0 .. bytes.len + 1], &back));

    var bad_group = buf;
    bad_group[0] = 42;
    try testing.expectError(error.InvalidTag, decodeAll(MutationCall, bad_group[0..bytes.len], &back));

    try testing.expectError(error.Truncated, decodeAll(MutationCall, bytes[0 .. bytes.len - 1], &back));
}

test "a whole buffer refused for its trailing bytes leaves nothing of what it decoded" {
    var hosts: SecretHosts = .{};
    try hosts.append(try Host.init("api.github.com"));
    const req: Request = .{ .history = @fromBackingInt(7), .call = .{ .secrets = .{ .add = .{
        .name = try SecretName.init("github"),
        .allowed_hosts = hosts,
        .value = try SecretValue.init("ghp_TRAILING_value"),
    } } } };
    var buf: [1024]u8 = undefined;
    const bytes = try encodeToBuffer(Request, &req, &buf);
    buf[bytes.len] = 0;
    var out: Request = undefined;
    try testing.expectError(error.TrailingBytes, decodeAll(Request, buf[0 .. bytes.len + 1], &out));
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&out), 0));
    // A value cut short is wiped too, and decodes whole once it is.
    try testing.expectError(error.Truncated, decodeAll(Request, bytes[0 .. bytes.len - 3], &out));
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&out), 0));
    try decodeAll(Request, bytes, &out);
    try testing.expectEqualStrings("ghp_TRAILING_value", out.call.secrets.add.value.slice());
}

test "a secret's digest is its keyed HMAC-SHA256" {
    const key: [32]u8 = @splat(9);
    var expected: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected, "ghp_value", &key);
    try testing.expectEqualSlices(u8, &expected, &secretValueDigest(&key, "ghp_value"));
}

test "text longer than its bound is refused when read" {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], 3, .little);
    @memcpy(buf[2..5], "abc");
    var t: Text(2, .label) = undefined;
    try testing.expectError(error.TooLong, decodeAll(Text(2, .label), buf[0..5], &t));
    try testing.expectError(error.TooLong, Text(2, .label).init("abc"));
}

test "texts of the same bound and different kinds are different types" {
    comptime {
        for ([_]type{ SecretName, EnvVar, Label }) |A| {
            for ([_]type{ SecretName, EnvVar, Label }) |B| {
                if ((A == B) != (A.text_kind == B.text_kind)) @compileError("two kinds of text share a type");
            }
        }
        if (Url == Path or RecordText == ChunkBytes) @compileError("two kinds of text share a type");
    }
    // The bytes on the wire do not carry the kind: only the type does.
    const name = try SecretName.init("TOKEN");
    const env_var = try EnvVar.init("TOKEN");
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    try testing.expectEqualSlices(u8, try encodeToBuffer(SecretName, &name, &a), try encodeToBuffer(EnvVar, &env_var, &b));
}

test "a read never decodes as a mutating call, nor a mutating call as a read" {
    var buf: [512]u8 = undefined;
    // A read keeps the bytes protocol v1 gives it: its group, then its action.
    const list: ReadCall = .{ .computers = .list };
    const list_bytes = try encodeToBuffer(ReadCall, &list, &buf);
    try testing.expectEqualSlices(u8, &.{ @backingInt(Group.computers), 2 }, list_bytes);
    var mutation: MutationCall = undefined;
    try testing.expectError(error.InvalidTag, decodeAll(MutationCall, list_bytes, &mutation));

    const close: MutationCall = .{ .ports = .{ .close = .{ .port = ids.make(PortId, 1) } } };
    const close_bytes = try encodeToBuffer(MutationCall, &close, &buf);
    try testing.expectEqualSlices(u8, &.{ @backingInt(Group.ports), 3 }, close_bytes[0..2]);
    var read: ReadCall = undefined;
    try testing.expectError(error.InvalidTag, decodeAll(ReadCall, close_bytes, &read));

    // A group with no mutating call, and the stream that has a message of its own, are no call.
    try testing.expectError(error.InvalidTag, decodeAll(MutationCall, &.{ @backingInt(Group.record), 2 }, &mutation));
    try testing.expectError(error.InvalidTag, decodeAll(ReadCall, &.{ @backingInt(Group.engine), 3 }, &read));
}

test "an accepted reply holds what its call names and nothing else" {
    var buf: [512]u8 = undefined;
    const started: Reply = .{ .accepted = .{ .op = ids.make(OperationId, 7) } };
    const bytes = try encodeToBuffer(Reply, &started, &buf);
    // The reply's case, the shape of what was accepted, then the operation.
    try testing.expectEqual(@as(usize, 1 + 1 + 8), bytes.len);
    var back: Reply = undefined;
    try decodeAll(Reply, bytes, &back);
    try testing.expectEqual(ids.make(OperationId, 7), back.accepted.op);
}

test "crc32c matches CRC-32/ISCSI across all lengths and alignments" {
    try testing.expectEqual(@as(u32, 0xE306_9283), crc32c("123456789"));
    var buf: [64]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    for (0..buf.len + 1) |len| {
        var ref = std.hash.crc.@"CRC-32/ISCSI".init();
        ref.update(buf[0..len]);
        try testing.expectEqual(ref.final(), crc32c(buf[0..len]));
    }
}
