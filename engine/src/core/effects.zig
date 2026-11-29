//! Effects ask a driver to act (`engine-shape`). An effect has no return value: its result comes
//! back later as a driver result, an input like any other.

const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");

pub const SetupComputer = struct {
    computer: ids.ComputerId,
    name: api.ComputerName,
    network_mode: api.NetworkMode,
};
pub const CreateCheckpoint = struct {
    computer: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    label: ?api.Label,
};
pub const ForkComputer = struct {
    source: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    fork: ids.ComputerId,
    name: api.ComputerName,
};
pub const OpenLink = struct { link: ids.LinkId, computer: ids.ComputerId, url: api.Url };
pub const OpenPort = struct {
    port: ids.PortId,
    computer: ids.ComputerId,
    guest_port: u16,
    host_port: u16,
    kind: api.PortKind,
};
pub const OpenLinkAndCallback = struct { link: OpenLink, port: OpenPort };

pub const Effect = union(enum(u8)) {
    setup_computer: SetupComputer = 1,
    start_computer: api.ComputerRef = 2,
    stop_computer: api.ComputerRef = 3,
    pause_computer: api.ComputerRef = 4,
    resume_computer: api.ComputerRef = 5,
    drop_computer: api.ComputerRef = 6,
    update_network_mode: api.SetMode = 7,
    allow_host: api.HostChange = 8,
    revoke_host: api.HostChange = 9,
    attach_secret: api.Attach = 10,
    detach_secret: api.Detach = 11,
    delete_secret: api.SecretRef = 12,
    create_checkpoint: CreateCheckpoint = 13,
    restore_checkpoint: api.Restore = 14,
    fork_computer: ForkComputer = 15,
    open_link: OpenLink = 16,
    open_link_and_callback: OpenLinkAndCallback = 17,
    open_port: OpenPort = 18,
    close_port: api.PortRef = 19,
};

/// An effect under way, and the operation it belongs to.
pub const EffectRow = struct {
    id: ids.EffectId,
    op: ids.OperationId,
    effect: Effect,
};

/// The failures a driver may report. Each has its name in the protocol.
pub const DriverFailure = enum(u8) {
    failed = 1,
    disk_too_small = 2,
    unknown_checkpoint = 3,
    port_busy = 4,

    pub fn code(f: DriverFailure) api.ErrorCode {
        return switch (f) {
            .failed => .driver_failed,
            .disk_too_small => .disk_too_small,
            .unknown_checkpoint => .unknown_checkpoint,
            .port_busy => .port_busy,
        };
    }
};

pub const DriverOutcome = union(enum(u8)) {
    ok: void = 1,
    failed: DriverFailure = 2,
};

/// What a driver says about one effect. A result for an effect that is no longer under way, or
/// for another operation, changes nothing.
pub const DriverResult = struct {
    effect: ids.EffectId,
    op: ids.OperationId,
    outcome: DriverOutcome,
};
