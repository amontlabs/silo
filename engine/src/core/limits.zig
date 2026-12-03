//! Every limit of the core, in one place. The core's tables are built from these numbers, and
//! the checks below refuse limits that cannot work together.
//!
//! A build chooses one of two profiles (`zig build -Dlimits_profile=...`). `prod` is what ships.
//! `tiny` keeps every rule and shrinks every table, so that a short run fills them: a table
//! answers `table_full`, the ring of events wraps, sessions are evicted and links expire within
//! a few inputs.

const std = @import("std");
const api = @import("../protocol/api.zig");

/// The numbers a profile chooses. Every other limit is the same in both, or made from these.
const Sizes = struct {
    sessions: comptime_int,
    computers: comptime_int,
    secrets: comptime_int,
    secret_attachments: comptime_int,
    links: comptime_int,
    links_per_computer: comptime_int,
    ports: comptime_int,
    ports_per_computer: comptime_int,
    operations: comptime_int,
    events: comptime_int,
    link_expiries_per_tick: comptime_int,
    failed_checkpoints: comptime_int,
    read_events_max: comptime_int,
    link_ttl_ns: comptime_int,
};

const sizes: Sizes = switch (api.limits_profile) {
    .prod => .{
        .sessions = 64,
        .computers = 32,
        .secrets = 128,
        .secret_attachments = 256,
        .links = 64,
        .links_per_computer = 8,
        .ports = 128,
        .ports_per_computer = 8,
        .operations = 128,
        .events = 4096,
        .link_expiries_per_tick = 32,
        .failed_checkpoints = 64,
        .read_events_max = 128,
        .link_ttl_ns = 10 * 60 * 1_000_000_000,
    },
    .tiny => .{
        .sessions = 4,
        .computers = 3,
        .secrets = 4,
        .secret_attachments = 6,
        .links = 4,
        .links_per_computer = 3,
        .ports = 4,
        .ports_per_computer = 3,
        .operations = 6,
        .events = 32,
        .link_expiries_per_tick = 2,
        .failed_checkpoints = 3,
        .read_events_max = 16,
        .link_ttl_ns = 60 * 1_000_000_000,
    },
};

pub const sessions: comptime_int = sizes.sessions;
pub const computers: comptime_int = sizes.computers;
/// The protocol's own bound: a computer's row travels with its hosts.
pub const allowed_hosts_per_computer = 64;
pub const secrets: comptime_int = sizes.secrets;
pub const secret_attachments: comptime_int = sizes.secret_attachments;
pub const links: comptime_int = sizes.links;
pub const ports: comptime_int = sizes.ports;
/// The most links one computer has pending, and ports it holds: a computer that stops cancels
/// and closes all of them in the one input that stops it.
pub const links_per_computer: comptime_int = sizes.links_per_computer;
pub const ports_per_computer: comptime_int = sizes.ports_per_computer;
/// Operations under way. Each holds the one effect it issued, so there are as many effects.
pub const operations: comptime_int = sizes.operations;
/// The ring of recent events.
pub const events: comptime_int = sizes.events;

/// The most links one tick of the clock expires. When more are due, the core asks for the
/// clock again at once.
pub const link_expiries_per_tick: comptime_int = sizes.link_expiries_per_tick;
/// The events of the inputs that put out the most, each at its worst. One input's events
/// always fit in one `events` message.
pub const events_worst = struct {
    /// A tick of the clock, loop by loop: the links it expires, one event each; the binds and
    /// closes it ends whose wait passed and that are no longer wanted, at most four events each
    /// (the bind's link expired, its port closed or its close started, and its end); and the
    /// one-shot ports it closes, two events each (the port closing, its close started), no more
    /// than the effects one input puts out. Effects asked again tell nothing.
    pub const tick = link_expiries_per_tick + 4 * waits_ended_per_tick + 2 * effects_per_input_max;
    /// A `secrets.add`: the secret and each of its hosts, and its operation.
    pub const secret_added = 2 + api.secret_hosts_max;
    /// The end of a run, as the end of the operation that held its computer, or its helper's
    /// exit: the computer's state, the checkpoint it is at, its helper generation, the
    /// operation's end; each of its links cancelled; and each of its ports, an open one closed,
    /// or one whose close waited ended with that close, two events.
    pub const run_ended = 4 + links_per_computer + 2 * ports_per_computer;
    /// A `secrets.delete`: each attachment of the secret, at most one per computer, and its
    /// operation.
    pub const secret_deleted = 1 + computers;
};
/// The most events one input can put out: the worst of `events_worst`.
pub const events_per_input_max = @max(@max(events_worst.tick, events_worst.secret_added), @max(events_worst.run_ended, events_worst.secret_deleted));
/// Checkpoints whose creation failed, kept so a restore or a fork of one is refused.
pub const failed_checkpoints: comptime_int = sizes.failed_checkpoints;
/// The most effects one input can put out: a tick of the clock asks again for what waited, and
/// closes ports whose time passed, up to this many.
pub const effects_per_input_max = 2;
/// The most binds and closes one tick of the clock ends because their wait passed and they are
/// no longer wanted. When more are due, the core asks for the clock again at once.
pub const waits_ended_per_tick = 1;
/// The most times a failed bind is asked again, and the wait before the first new try of any
/// effect, which doubles at each one. A narrowing or a deletion is asked until it holds.
pub const retries_max = 6;
pub const retry_first_ns: u64 = 1_000_000_000;
/// The longest wait before a narrowing or a deletion is asked again: they are asked until they
/// hold, never given up.
pub const retry_wait_max_ns: u64 = 30_000_000_000;
/// The most failed policy changes kept of one computer by number; past them, the lowest and the
/// highest of those let go are kept.
pub const policy_failures_kept: comptime_int = 4;
/// The most computers that may hold one secret's value: each, at most once.
pub const holders: comptime_int = secrets * computers;
/// The most events one read of the ring hands out.
pub const read_events_max: comptime_int = sizes.read_events_max;

/// How long a link waits for your answer, in awake time.
pub const link_ttl_ns: u64 = sizes.link_ttl_ns;
/// The first host port given to a port; ports take the lowest free one from here.
pub const host_port_first: u16 = 49152;

/// The size of one slot of the engine's log. One input fills one slot.
pub const log_slot_size = 4096;

comptime {
    if (@FieldType(api.ComputerRow, "hosts").capacity != allowed_hosts_per_computer) {
        @compileError("the protocol's host list and the core's limit differ");
    }
    if (events < 2 * events_per_input_max) @compileError("the ring must hold two inputs' events");
    if (events_per_input_max > api.events_per_message_max) @compileError("one input's events must fit in one message");
    if (events_per_input_max < 2 + api.secret_hosts_max) @compileError("a secret and its hosts must fit in one input");
    if (read_events_max < events_per_input_max) @compileError("a read must hold one whole input");
    for (.{ events_worst.tick, events_worst.secret_added, events_worst.run_ended, events_worst.secret_deleted }) |worst| {
        if (events_per_input_max < worst) @compileError("an input's events at their worst must fit in one input");
    }
    if (links_per_computer > links or ports_per_computer > ports) @compileError("a computer cannot hold more than the table");
    if (read_events_max > events) @compileError("a read cannot hold more than the ring");
    if (@as(u32, host_port_first) + ports > std.math.maxInt(u16)) @compileError("host ports overflow");
    if (secret_attachments < secrets) @compileError("every secret needs room for one attachment");
    // A read answers with every row of these tables in one message.
    if (computers > @FieldType(api.ComputerList, "rows").capacity) @compileError("`computers.list` cannot hold every computer");
    if (computers > @FieldType(api.SecretSummary, "attached_computers").capacity) @compileError("a secret's row cannot hold every computer");
    if (ports > @FieldType(api.PortList, "rows").capacity) @compileError("`ports.list` cannot hold every port");
    if (sessions == 0 or computers == 0 or secrets == 0 or links == 0 or ports == 0 or operations == 0) {
        @compileError("a table with no row can hold nothing");
    }
}
