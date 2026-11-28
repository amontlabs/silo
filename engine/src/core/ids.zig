//! A distinct type for each kind of id. An id comes from a counter that only grows: it is never a
//! position in a table, and a removed row's id never names another row.

pub const SessionId = enum(u64) { _ };
pub const ComputerId = enum(u64) { _ };
pub const SecretId = enum(u64) { _ };
pub const LinkId = enum(u64) { _ };
pub const PortId = enum(u64) { _ };
pub const OperationId = enum(u64) { _ };
pub const EffectId = enum(u64) { _ };
pub const CheckpointId = enum(u64) { _ };
pub const ReceiptId = enum(u64) { _ };

/// The number of an event in its history. Events are numbered 1, 2, 3, ...; 0 is the state
/// before the first event.
pub const EventSeq = enum(u64) { _ };

/// The history a state and its events belong to. A rebuilt engine starts a new history, so a
/// client that missed the rebuild can tell its events apart.
pub const HistoryId = enum(u128) { _ };

pub fn raw(id: anytype) @typeInfo(@TypeOf(id)).@"enum".tag_type {
    return @backingInt(id);
}

pub fn make(comptime Id: type, value: @typeInfo(Id).@"enum".tag_type) Id {
    return @fromBackingInt(@intCast(value));
}
