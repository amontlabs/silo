//! The answers to reads (`mvp-api`). A read is answered with `state` messages whose bytes, put
//! together, are one answer: the protocol codec's encoding of the type below for the call, or
//! text for the calls that answer with text. A read that is refused gets a `reply` with its named
//! failure instead. The root of the `answers` module, shared by the engine and its client.

const std = @import("std");
const engine = @import("engine");

const api = engine.api;
const core = engine.core;
const limits = core.limits;

pub const Projection = core.projection.Projection;

/// `engine.status`.
pub const Status = struct {
    version: u16,
    history: api.HistoryId,
    last_event: api.EventSeq,
    last_input: u64,
    /// The number of the last save of the state.
    save: u64,
    /// Inputs replayed from the log when the engine started.
    replayed: u64,
    dropped_torn_tail: bool,
    sessions: u16,
    computers: u16,
    secrets: u16,
    /// Secrets whose value the engine holds in memory. A secret added before the engine last
    /// started has no value until it is added again.
    secret_values_held: u16,
    operations: u16,
    effects: u16,
    links: u16,
    ports: u16,
    /// Effects failed because the helper that carries them out does not exist yet.
    driver_unavailable: u64,
};

/// `engine.snapshot`: the whole state the clients see.
pub const Snapshot = Projection;
/// `computers.list`.
pub const Computers = api.List(api.ComputerRow, limits.computers);
/// `computers.get`.
pub const Computer = api.ComputerRow;
/// `network.list_hosts`.
pub const Hosts = api.List(api.Host, limits.allowed_hosts_per_computer);
/// `secrets.list`: names and hosts, never values.
pub const Secrets = struct {
    secrets: api.List(api.SecretRow, limits.secrets),
    attachments: api.List(api.AttachmentRow, limits.secret_attachments),
};
/// `links.list_pending`.
pub const Links = api.List(api.LinkRow, limits.links);
/// `ports.list`.
pub const Ports = api.List(api.PortRow, limits.ports);

pub const checkpoints_max = 4096;
pub const CheckpointRow = struct {
    checkpoint: api.CheckpointId,
    label: ?api.Label,
    /// When the checkpoint was taken, in nanoseconds since 1970.
    time_ns: i64,
};
/// `checkpoints.list`, oldest first.
pub const Checkpoints = api.List(CheckpointRow, checkpoints_max);

pub const RecordHead = struct {
    seq: u64,
    hash: [32]u8,
    segment: u32,
};
/// `record.head`: absent for a computer whose record has no line yet.
pub const Head = ?RecordHead;

pub const VerifyOutcome = enum(u8) { intact = 1, damaged = 2, version_unsupported = 3, torn_tail = 4 };
/// `record.verify`.
pub const Verify = struct {
    outcome: VerifyOutcome,
    segments: u32,
    lines: u64,
    head: ?RecordHead,
    bad_segment: ?u32,
    bad_offset: ?u64,
};

/// The calls answered with text rather than with an encoded value: `record.query` (one stored
/// line per line), `receipts.list` and `receipts.get` (JSON), and `receipts.export` (the exported
/// text, or for a bundle the `Bundle` below).
pub const Bundle = struct {
    receipt_md: []const u8,
    record_jsonl: []const u8,
    diffs_json: []const u8,

    /// Three lengths, then the three texts.
    pub fn encode(self: Bundle, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const total = 24 + self.receipt_md.len + self.record_jsonl.len + self.diffs_json.len;
        const out = try gpa.alloc(u8, total);
        std.mem.writeInt(u64, out[0..8], self.receipt_md.len, .little);
        std.mem.writeInt(u64, out[8..16], self.record_jsonl.len, .little);
        std.mem.writeInt(u64, out[16..24], self.diffs_json.len, .little);
        var at: usize = 24;
        for ([_][]const u8{ self.receipt_md, self.record_jsonl, self.diffs_json }) |part| {
            @memcpy(out[at..][0..part.len], part);
            at += part.len;
        }
        return out;
    }

    /// Reads a bundle; the texts point into `bytes`.
    pub fn decode(bytes: []const u8) error{Damaged}!Bundle {
        if (bytes.len < 24) return error.Damaged;
        var lens: [3]u64 = undefined;
        for (&lens, 0..) |*l, i| l.* = std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little);
        var at: usize = 24;
        var parts: [3][]const u8 = undefined;
        for (lens, 0..) |l, i| {
            if (l > bytes.len - at) return error.Damaged;
            const n: usize = @intCast(l);
            parts[i] = bytes[at..][0..n];
            at += n;
        }
        if (at != bytes.len) return error.Damaged;
        return .{ .receipt_md = parts[0], .record_jsonl = parts[1], .diffs_json = parts[2] };
    }
};

/// The most bytes one answer may hold.
pub const answer_size_max: usize = 64 << 20;
/// The bytes one `state` message carries.
pub const chunk_size = @FieldType(api.StateChunk, "bytes").capacity;

test "a bundle round-trips" {
    const b: Bundle = .{ .receipt_md = "# r", .record_jsonl = "{}\n", .diffs_json = "[]" };
    const bytes = try b.encode(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    const back = try Bundle.decode(bytes);
    try std.testing.expectEqualStrings("{}\n", back.record_jsonl);
}
