//! Effects ask a driver to act (`engine-shape`). An effect has no return value: its result comes
//! back later as a driver result, an input like any other.

const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");

pub const SetupComputer = struct {
    computer: ids.ComputerId,
    name: api.ComputerName,
    network_mode: api.NetworkMode,
};
pub const CreateCheckpoint = struct {
    computer: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    label: ?api.Label,
    /// Why it is taken: asked for, or the save a restore or a drop takes first.
    trigger: api.CheckpointTrigger,
};
/// A start launches the helper of generation `helper_gen`, with the policy numbered
/// `policy_epoch`, which it reads whole from the computer's lease.
pub const StartComputer = struct { computer: ids.ComputerId, helper_gen: u32, policy_epoch: u64 };

/// How often an effect was asked again, up to `limits.retries_max`, and the awake time before
/// which it is not: a failed one waits longer at each try, up to `limits.retry_wait_max_ns`.
pub const Retry = struct {
    tries: u8 = 0,
    /// Null while the effect is out with its driver.
    wait_until: ?u64 = null,
};
/// A restore swaps the computer's disk for `checkpoint`'s, once `save` holds where it was. The
/// swap is this effect's own: its id marks it on disk, so it runs once.
pub const RestoreCheckpoint = struct {
    computer: ids.ComputerId,
    checkpoint: ids.CheckpointId,
    save: ids.CheckpointId,
    /// The generation of the helper the computer runs under once restored.
    helper_gen: u32,
};
/// A change of a computer's policy, and the number it takes. The helper confirms the number
/// once it applies it.
pub fn Policy(comptime Change: type) type {
    return struct {
        change: Change,
        epoch: u64,
        /// Whether the change narrows what the computer may do: in force from the call on, and
        /// asked again until applied.
        narrowing: bool = false,
        retry: Retry = .{},
    };
}
/// The secret is wiped from every helper that held it: the effect ends once each of `holders`
/// confirmed.
pub const DeleteSecret = struct {
    secret: ids.SecretId,
    holders: api.List(ids.ComputerId, limits.computers),
    retry: Retry = .{},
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
pub const Effect = union(enum(u8)) {
    setup_computer: SetupComputer = 1,
    start_computer: StartComputer = 2,
    stop_computer: api.ComputerRef = 3,
    pause_computer: api.ComputerRef = 4,
    resume_computer: api.ComputerRef = 5,
    drop_computer: api.ComputerRef = 6,
    update_network_mode: Policy(api.SetMode) = 7,
    allow_host: Policy(api.HostChange) = 8,
    revoke_host: Policy(api.HostChange) = 9,
    attach_secret: Policy(api.Attach) = 10,
    detach_secret: Policy(api.Detach) = 11,
    delete_secret: DeleteSecret = 12,
    create_checkpoint: CreateCheckpoint = 13,
    restore_checkpoint: RestoreCheckpoint = 14,
    fork_computer: ForkComputer = 15,
    open_link: OpenLink = 16,
    // 17 named an effect that opened a link and its callback port together: the port is now
    // bound first, by `open_port`, and the link opened only once it is.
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
    /// The driver gave up on its deadline and cannot tell whether the effect took place.
    gave_up: void = 3,
};

/// What a driver says about one effect. A result for an effect that is no longer under way, or
/// for another operation, changes nothing.
pub const DriverResult = struct {
    effect: ids.EffectId,
    op: ids.OperationId,
    outcome: DriverOutcome,
};
