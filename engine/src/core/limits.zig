//! Every limit of the core, in one place. The core's tables are built from these numbers, and
//! the checks below refuse limits that cannot work together.

const std = @import("std");
const api = @import("../protocol/api.zig");

pub const sessions = 64;
pub const computers = 32;
pub const allowed_hosts_per_computer = 64;
pub const secrets = 128;
pub const secret_attachments = 256;
pub const links = 64;
pub const ports = 128;
pub const operations = 128;
pub const effects = 256;
/// The ring of recent events.
pub const events = 4096;

/// The most links one tick of the clock expires. When more are due, the core asks for the
/// clock again at once.
pub const link_expiries_per_tick = 32;
/// The most events one input can put out: a tick of the clock and its expiries, or a
/// `secrets.add` and its hosts. One input's events always fit in one `events` message.
pub const events_per_input_max = link_expiries_per_tick + 8;
/// Checkpoints whose creation failed, kept so a restore or a fork of one is refused.
pub const failed_checkpoints = 64;
/// The most effects one input can put out.
pub const effects_per_input_max = 1;
/// The most events one read of the ring hands out.
pub const read_events_max = 128;

/// How long a link waits for your answer, in awake time.
pub const link_ttl_ns: u64 = 10 * 60 * 1_000_000_000;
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
    if (read_events_max > events) @compileError("a read cannot hold more than the ring");
    if (effects < operations) @compileError("every operation needs room for its effect");
    if (@as(u32, host_port_first) + ports > std.math.maxInt(u16)) @compileError("host ports overflow");
    if (secret_attachments < secrets) @compileError("every secret needs room for one attachment");
}
