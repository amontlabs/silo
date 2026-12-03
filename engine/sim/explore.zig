//! The exhaustive search: every state the core reaches within a bound, breadth first, and every
//! law on every transition between them.
//!
//! A random history meets what chance brings. The search leaves nothing to chance within its
//! bound: from each state it holds it makes every move of `enumerate` (every call on every row,
//! every answer a driver may give to every operation under way, every observation, the clock),
//! checks the laws on the transition, and keeps the state it reaches if it is a new one. It
//! starts from several states at once (`Root`), so that what takes many steps to build is within
//! a few moves of a start.
//!
//! Two states are one when they differ only by what no later input can tell apart (`Canon`): the
//! numbers of their ids, their sessions but for whether their table is full, their events, the
//! clock but for how old each link is. Without that every path would lead to a state of its own,
//! and no state would be met twice.
//!
//! The search holds a bounded number of states, so it says how far it is complete
//! (`Report.complete_depth`): every state within that many moves of a start is held, and every
//! move from each of them was made. Deeper, it holds only the states it met before its bound.
//!
//! What a session remembers is left out of what tells two states apart, so the search holds the
//! sessions' own laws by sending calls again (`sendAgain`): each call that leads to a new state,
//! and one in `refused_again_stride` of the calls refused with each failure.

const std = @import("std");
const engine = @import("engine");
const same = @import("same.zig");
const laws = @import("laws.zig");
const reads = @import("reads.zig");
const coverage = @import("coverage.zig");
const Bench = @import("bench.zig").Bench;

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const input = core.input;
const limits = core.limits;
const State = core.State;
const Projection = core.projection.Projection;
const Follower = core.projection.Follower;

const host = "pypi.org";
const env_vars = [_][]const u8{ "TOKEN", "OTHER" };
const guest_port: u16 = 3000;
const callback_port: u16 = 8085;
const url = "https://example.com/auth";
/// A link whose `redirect_uri` names `callback_port` on the Mac's loopback.
const callback_url = "https://example.com/auth?redirect_uri=http://localhost:8085/cb";
/// One move of the clock: half the time a link waits, so two moves take a link past its time.
const tick_ns: u64 = limits.link_ttl_ns / 2;

fn text(comptime T: type, s: []const u8) T {
    return T.init(s) catch |err| switch (err) {
        error.TooLong => .{},
    };
}

fn numbered(comptime T: type, comptime prefix: []const u8, n: u64) T {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, prefix ++ "{d}", .{n}) catch |err| switch (err) {
        error.NoSpaceLeft => prefix,
    };
    return text(T, s);
}

// ---------------------------------------------------------------------------------------------
// When two states are one
// ---------------------------------------------------------------------------------------------

/// How the search reads each field of the state to tell two states apart.
const Reading = enum {
    /// Read, with every id replaced by the place of its row.
    read,
    /// Not read: no later input can tell two states apart by it, but for what `Canon` says.
    left_out,
};

/// A field added to the state does not compile until it is read or left out here.
const readings: std.enums.EnumFieldStruct(std.meta.FieldEnum(State), Reading, null) = .{
    // One search is one history.
    .history = .left_out,
    // The number of an input, like the number of an id, only counts.
    .last_input = .left_out,
    // Only how old each link is matters, and that is read with the link.
    .awake_ns = .left_out,
    // An id is told apart from another only by being the same or not.
    .next = .left_out,
    // A session's last call changes nothing for its next one; the search sends calls again to
    // hold the session's own laws. Whether the table is full is read apart: a register then
    // pushes a session out.
    .sessions = .left_out,
    .computers = .read,
    .secrets = .read,
    .attachments = .read,
    .links = .read,
    .ports = .read,
    .operations = .read,
    .failed_checkpoints = .read,
    // A digest is only ever kept beside its secret, and the core never reads it.
    .secret_digests = .left_out,
    .computer_marks = .read,
    .holders = .read,
    // What was said is past: the events decide nothing.
    .ring = .left_out,
};

/// Reads a state into a hash, as `readings` says.
const Canon = struct {
    state: *const State,
    hasher: std.hash.Wyhash = .init(0xca_0e),
    /// The checkpoints the state names, lowest first.
    checkpoints: [checkpoints_max]u64 = undefined,
    named: usize = 0,

    const checkpoints_max = 2 * limits.computers + limits.operations + limits.failed_checkpoints;
    const gone: u16 = std.math.maxInt(u16);

    fn hash(state: *const State) u64 {
        var c: Canon = .{ .state = state };
        // A checkpoint is told apart from another only by being the same or not, so each is
        // read as its place among those the state names.
        for (state.computers.constSlice()) |*row| {
            if (row.last_checkpoint) |id| c.name(id);
            if (row.parent_checkpoint) |id| c.name(id);
        }
        for (state.operations.constSlice()) |*op| {
            switch (op.work) {
                .fork => |*w| c.name(w.checkpoint),
                .restore => |w| c.name(w.checkpoint),
                .create_checkpoint => |*w| c.name(w.checkpoint),
                .setup, .control, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret => {},
                .delete_secret, .open_link, .bind_callback, .open_port, .close_port => {},
            }
        }
        for (state.failed_checkpoints.constSlice()) |id| c.name(id);
        std.mem.sort(u64, c.checkpoints[0..c.named], {}, std.sort.asc(u64));
        const info = @typeInfo(State).@"struct";
        inline for (info.field_names, info.field_types) |field_name, F| {
            switch (comptime @field(readings, field_name)) {
                .read => c.value(F, &@field(state, field_name)),
                .left_out => {},
            }
        }
        // Whether a checkpoint was made that the state no longer names: a restore of it is
        // accepted.
        c.put(&.{@intFromBool(state.next.checkpoint - 1 > c.named)});
        // Whether the table of sessions is full: a register then pushes one out.
        c.put(&.{@intFromBool(state.sessions.len == limits.sessions)});
        return c.hasher.final();
    }

    fn name(c: *Canon, id: ids.CheckpointId) void {
        for (c.checkpoints[0..c.named]) |known| {
            if (known == ids.raw(id)) return;
        }
        c.checkpoints[c.named] = ids.raw(id);
        c.named += 1;
    }

    fn put(c: *Canon, bytes: []const u8) void {
        c.hasher.update(bytes);
    }

    fn place(c: *Canon, at: ?usize) void {
        const n: u16 = if (at) |i| @intCast(i) else gone;
        c.put(std.mem.asBytes(&n));
    }

    fn placeIn(c: *Canon, list: anytype, id: anytype) void {
        for (list.constSlice(), 0..) |*row, i| {
            if (row.id == id) return c.place(i);
        }
        c.place(null);
    }

    fn noReading(comptime T: type) noreturn {
        @compileError("the search has no way to read a " ++ @typeName(T));
    }

    fn value(c: *Canon, comptime T: type, v: *const T) void {
        switch (T) {
            ids.ComputerId => return c.placeIn(&c.state.computers, v.*),
            ids.SecretId => return c.placeIn(&c.state.secrets, v.*),
            ids.PortId => return c.placeIn(&c.state.ports, v.*),
            ids.OperationId => return c.placeIn(&c.state.operations, v.*),
            // An approved link has left its table: its number is in no later input.
            ids.LinkId => return c.placeIn(&c.state.links, v.*),
            // An effect is its operation's.
            ids.EffectId => return,
            ids.CheckpointId => {
                for (c.checkpoints[0..c.named], 0..) |known, i| {
                    if (known == ids.raw(v.*)) return c.place(i);
                }
                return c.place(null);
            },
            // A link is read with how old it is, in moves of the clock, up to the age at which
            // its time has passed.
            api.LinkRow => {
                c.value(ids.ComputerId, &v.computer);
                c.value(?u16, &v.callback_port);
                const age: u8 = @intCast(@min((c.state.awake_ns -| v.requested_awake_ns) / tick_ns, 2));
                return c.put(&.{age});
            },
            else => {},
        }
        if (comptime @import("gen.zig").isId(T)) noReading(T);
        switch (@typeInfo(T)) {
            .void => {},
            .bool => c.put(&.{@intFromBool(v.*)}),
            .int => c.put(std.mem.asBytes(v)),
            .@"enum" => c.put(std.mem.asBytes(&@backingInt(v.*))),
            .optional => |o| if (v.*) |*inner| {
                c.put(&.{1});
                c.value(o.child, inner);
            } else c.put(&.{0}),
            .@"struct" => |s| if (comptime core.meta.isText(T)) {
                switch (T.text_kind) {
                    // The search gives every new computer and secret a name no other has, and
                    // one label and one URL to all: none tells two states apart.
                    .computer_name, .secret_name, .label, .url => {},
                    .host, .env_var => {
                        c.place(v.len);
                        c.put(v.slice());
                    },
                    .path, .secret_value, .placeholder, .ssh_alias, .ssh_user, .ssh_command => noReading(T),
                    .record_lines, .receipt_title, .fact, .chunk => noReading(T),
                }
            } else if (comptime core.meta.isList(T)) {
                c.place(v.len);
                for (v.constSlice()) |*item| c.value(T.Item, item);
            } else {
                inline for (s.field_names, s.field_types) |field_name, F| c.value(F, &@field(v.*, field_name));
            },
            .@"union" => |u| {
                const Tag = u.tag_type orelse noReading(T);
                const tag = std.meta.activeTag(v.*);
                c.put(std.mem.asBytes(&@backingInt(tag)));
                inline for (u.field_names, u.field_types) |field_name, F| {
                    if (tag == @field(Tag, field_name)) c.value(F, &@field(v.*, field_name));
                }
            },
            .array, .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noReading(T),
            .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noReading(T),
            .enum_literal, .spirv => noReading(T),
        }
    }
};

// ---------------------------------------------------------------------------------------------
// Where the search starts
// ---------------------------------------------------------------------------------------------

/// The states the search starts from. Each is built by calls and answers, as any state is.
pub const Root = enum {
    /// Nothing is set up.
    empty,
    /// One computer is set up, and stopped.
    one_stopped,
    /// One computer runs. Its first checkpoint was made, its second failed, its third was made,
    /// and it went back to the first.
    one_restored,
    /// A computer and a fork made from its checkpoint, both stopped. A secret is attached to
    /// both, and the fork has an open port and a pending link.
    computer_and_fork,
    /// A computer is stopped, and a fork made from its checkpoint is paused.
    fork_paused,
    /// A computer runs, with a port open on the callback's number and links pending, half their
    /// time gone: one short of a full table, up to three.
    links_and_ports,
    /// A computer, with operations under way on its mode, a host, a port, a secret and a
    /// checkpoint: one short of a full table, up to five. Two links wait for an answer, so that
    /// two more operations can be asked for at once.
    crowded,
    /// Nothing is set up, and the table of sessions is full. One session was pushed out of it
    /// already, and the search's own was used last: a register pushes another out.
    sessions_full,
};

const BuildError = Bench.Error || error{RootNotBuilt};

fn accepted(reply: api.Reply) BuildError!api.Accepted {
    return switch (reply) {
        .accepted => |a| a,
        .refused => error.RootNotBuilt,
    };
}

fn setUp(b: *Bench) BuildError!ids.ComputerId {
    _ = try accepted(try b.call(.{ .computers_setup = .{ .name = text(api.ComputerName, "main"), .network_mode = .limited } }));
    try b.drive(.ok);
    return b.state.computers.items[0].id;
}

fn addSecret(b: *Bench) BuildError!ids.SecretId {
    var hosts: api.SecretHosts = .{};
    hosts.appendAssumeCapacity(text(api.Host, host));
    _ = try accepted(try b.call(.{ .secrets_add = .{ .name = text(api.SecretName, "token"), .allowed_hosts = hosts, .value_digest = @splat(0) } }));
    return b.state.secrets.items[b.state.secrets.len - 1].id;
}

fn build(root: Root, b: *Bench) BuildError!void {
    switch (root) {
        .empty => {},
        .one_stopped => _ = try setUp(b),
        .one_restored => {
            const base = try setUp(b);
            for ([_]core.effects.DriverOutcome{ .ok, .{ .failed = .disk_too_small }, .ok }) |outcome| {
                _ = try accepted(try b.call(.{ .checkpoints_create = .{ .computer = base, .label = null } }));
                try b.drive(outcome);
            }
            _ = try accepted(try b.call(.{ .checkpoints_restore = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1) } }));
            // Its save, then its swap.
            try b.drive(.ok);
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = base } }));
            try b.drive(.ok);
        },
        .computer_and_fork => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .checkpoints_create = .{ .computer = base, .label = null } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .checkpoints_fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = text(api.ComputerName, "fork") } }));
            try b.drive(.ok);
            const fork = b.state.computers.items[1].id;
            const secret = try addSecret(b);
            for ([_]ids.ComputerId{ base, fork }) |computer| {
                _ = try accepted(try b.call(.{ .secrets_attach = .{ .secret = secret, .computer = computer, .env_var = text(api.EnvVar, env_vars[0]) } }));
                try b.drive(.ok);
            }
            // The fork runs: a port forwards into it, and a program inside it asks for a link.
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = fork } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .ports_open = .{ .computer = fork, .guest_port = guest_port, .kind = .oneshot_callback } }));
            try b.drive(.ok);
            try b.observe(.{ .link_requested = .{ .computer = fork, .helper_gen = 1, .url = text(api.Url, url) } });
        },
        .fork_paused => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .checkpoints_create = .{ .computer = base, .label = null } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .checkpoints_fork = .{ .computer = base, .checkpoint = ids.make(ids.CheckpointId, 1), .name = text(api.ComputerName, "fork") } }));
            try b.drive(.ok);
            const fork = b.state.computers.items[1].id;
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = fork } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .computers_pause = .{ .computer = fork } }));
            try b.drive(.ok);
        },
        .links_and_ports => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = base } }));
            try b.drive(.ok);
            _ = try accepted(try b.call(.{ .ports_open = .{ .computer = base, .guest_port = callback_port, .kind = .oneshot_callback } }));
            try b.drive(.ok);
            for (0..@min(limits.links - 1, 3)) |i| {
                try b.observe(.{ .link_requested = .{ .computer = base, .helper_gen = 1, .url = text(api.Url, if (i == 0) callback_url else url) } });
            }
            try b.tick(tick_ns);
        },
        .crowded => {
            const base = try setUp(b);
            _ = try accepted(try b.call(.{ .computers_start = .{ .computer = base } }));
            try b.drive(.ok);
            const secret = try addSecret(b);
            const calls = [_]input.Call{
                .{ .network_set_mode = .{ .computer = base, .mode = .open } },
                .{ .network_allow_host = .{ .computer = base, .host = text(api.Host, host) } },
                .{ .ports_open = .{ .computer = base, .guest_port = guest_port, .kind = .oneshot_callback } },
                .{ .secrets_attach = .{ .secret = secret, .computer = base, .env_var = text(api.EnvVar, env_vars[0]) } },
                .{ .checkpoints_create = .{ .computer = base, .label = null } },
            };
            for (calls[0..@min(limits.operations - 1, calls.len)]) |call| _ = try accepted(try b.call(call));
            for (0..2) |_| try b.observe(.{ .link_requested = .{ .computer = base, .helper_gen = 1, .url = text(api.Url, url) } });
        },
        .sessions_full => {
            // The search's session is the first of the table. Others fill it.
            for (1..limits.sessions) |_| try b.apply(&.{ .register = .{ .origin = .host } });
            // The search's session is used, so it is no longer the one used longest ago: one
            // more register pushes out the session registered after it.
            _ = try b.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 1) } });
            try b.apply(&.{ .register = .{ .origin = .host } });
            if (b.state.sessions.len != limits.sessions or b.state.sessions.items[0].id != b.session) return error.RootNotBuilt;
        },
    }
}

// ---------------------------------------------------------------------------------------------
// What the search looks for on the way
// ---------------------------------------------------------------------------------------------

/// Interleavings that take several steps to set up, each told from the one transition that
/// ends it. The search says how often it met each.
pub const Race = enum {
    /// A setup failed: the computer is gone, and nothing of it stays.
    failed_setup_leaves_nothing,
    /// A fork's making failed: the fork is gone.
    failed_fork_leaves_nothing,
    /// A fork was dropped while it had an attached secret: it went with it. A computer that is
    /// dropped is stopped, and its stop already ended its ports and links.
    drop_takes_its_secrets,
    /// A drop was refused while a fork was being made from the computer.
    drop_refused_while_forked_from,
    /// A port forwarded its response while it was being opened, and closed once opened.
    port_finished_before_it_opened,
    /// A port forwarded its response while it was being closed, and closed though closing failed.
    port_finished_while_its_closing_failed,
    /// A restore or a fork of a checkpoint whose creation failed was refused.
    failed_checkpoint_refused,
    /// A restore or a fork of a checkpoint still being made was refused.
    checkpoint_being_made_refused,
    /// A fork's first checkpoint names the one the fork was made from as its parent.
    fork_first_checkpoint_names_its_origin,
    /// A computer went back to an older checkpoint, which names the one it left as its parent.
    restore_names_the_checkpoint_left,
    /// A restore failed: the computer is in the state it was in, at the checkpoint it was at.
    failed_restore_changes_nothing,
    /// A secret's deletion was asked while it was attached: its attachments went with the call.
    deleted_secret_takes_its_attachments,
    /// A link's callback was refused: its port was taken.
    callback_port_busy,
    /// A link was approved after its time had passed, while it was still pending: refused.
    approval_after_its_time_refused,
    /// A new link pushed the oldest out of a full table, or of its computer's full share.
    full_links_push_the_oldest_out,
    /// A call was refused because no operation had room.
    no_room_for_an_operation,
    /// A computer was set up from nothing beside another set up from nothing.
    second_computer_set_up,
    /// A computer that a fork was made from was dropped, and the fork stays, naming it.
    source_dropped_while_its_fork_stays,
    /// A register pushed the session used longest ago out of a full table.
    register_pushed_a_session_out,
    /// A call of a session that was pushed out of the table was refused.
    evicted_session_refused,
};

/// Whether a search of this build meets `race`. A table of the size `prod` gives it does not
/// fill within the search's bound, so what only a full table shows is met with `tiny` limits.
pub fn raceIsMet(race: Race) bool {
    return switch (race) {
        .approval_after_its_time_refused, .full_links_push_the_oldest_out, .no_room_for_an_operation => switch (api.limits_profile) {
            .tiny => true,
            .prod => false,
        },
        .failed_setup_leaves_nothing, .failed_fork_leaves_nothing, .drop_takes_its_secrets => true,
        .drop_refused_while_forked_from, .port_finished_before_it_opened, .port_finished_while_its_closing_failed => true,
        .failed_checkpoint_refused, .checkpoint_being_made_refused, .fork_first_checkpoint_names_its_origin => true,
        .restore_names_the_checkpoint_left, .failed_restore_changes_nothing, .deleted_secret_takes_its_attachments => true,
        .callback_port_busy, .register_pushed_a_session_out, .evicted_session_refused => true,
        .second_computer_set_up, .source_dropped_while_its_fork_stays => true,
    };
}

const Races = std.EnumArray(Race, u64);

fn met(races: *Races, race: Race) void {
    races.getPtr(race).* += 1;
}

fn belongsTo(list: anytype, computer: ids.ComputerId) bool {
    for (list.constSlice()) |*row| {
        if (row.computer == computer) return true;
    }
    return false;
}

fn noteRaces(t: *const laws.Transition, races: *Races) void {
    const before = t.before;
    if (laws.endedOperation(t)) |op| {
        const failed = switch ((laws.resultOf(t) orelse return).outcome) {
            .ok => false,
            .failed, .gave_up => true,
        };
        switch (op.work) {
            .setup => if (failed) met(races, .failed_setup_leaves_nothing),
            .fork => if (failed) met(races, .failed_fork_leaves_nothing),
            .control => |w| switch (w.control) {
                .drop => if (!failed) {
                    if (belongsTo(&before.attachments, w.computer)) met(races, .drop_takes_its_secrets);
                    for (t.after.computers.constSlice()) |*c| {
                        if (c.parent_computer == w.computer) {
                            met(races, .source_dropped_while_its_fork_stays);
                            break;
                        }
                    }
                },
                .start, .stop, .pause, .@"resume" => {},
            },
            .restore => |w| if (failed) {
                met(races, .failed_restore_changes_nothing);
            } else if (laws.rowOf(&before.computers, w.computer)) |was| {
                if (was.last_checkpoint) |left| {
                    if (ids.raw(left) > ids.raw(w.checkpoint)) met(races, .restore_names_the_checkpoint_left);
                }
            },
            .create_checkpoint => |*w| if (!failed) {
                if (laws.rowOf(&before.computers, w.computer)) |was| {
                    if (was.last_checkpoint == null and was.parent_checkpoint != null) met(races, .fork_first_checkpoint_names_its_origin);
                }
            },
            .open_port => |*w| if (w.port_finished and !failed) met(races, .port_finished_before_it_opened),
            .bind_callback => |*w| if (w.port_finished and !failed) met(races, .port_finished_before_it_opened),
            .close_port => |w| if (w.port_finished and failed) met(races, .port_finished_while_its_closing_failed),
            .set_mode, .delete_secret, .allow_host, .revoke_host, .attach_secret, .detach_secret, .open_link => {},
        }
    }
    if (laws.carriedOut(t)) |r| {
        const reply = laws.replyOf(t) orelse return;
        if (laws.refusedWith(reply, &.{.table_full}) and before.operations.len == limits.operations) met(races, .no_room_for_an_operation);
        const asked: ?ids.CheckpointId = switch (r.call) {
            .checkpoints_restore => |a| a.checkpoint,
            .checkpoints_fork => |*a| a.checkpoint,
            .computers_drop => |a| blk: {
                if (laws.refusedWith(reply, &.{.operation_under_way})) {
                    for (before.operations.constSlice()) |*op| {
                        switch (op.work) {
                            .fork => |*w| if (w.source == a.computer) met(races, .drop_refused_while_forked_from),
                            .setup, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
                            .detach_secret, .delete_secret, .create_checkpoint, .open_link, .bind_callback => {},
                            .open_port, .close_port => {},
                        }
                    }
                }
                break :blk null;
            },
            .secrets_delete => |a| blk: {
                if (reply.* == .accepted) {
                    for (before.attachments.constSlice()) |*at| {
                        if (at.secret == a.secret) {
                            met(races, .deleted_secret_takes_its_attachments);
                            break;
                        }
                    }
                }
                break :blk null;
            },
            .links_approve => blk: {
                if (laws.refusedWith(reply, &.{.port_busy})) met(races, .callback_port_busy);
                if (laws.refusedWith(reply, &.{.expired})) met(races, .approval_after_its_time_refused);
                break :blk null;
            },
            .computers_setup => blk: {
                if (reply.* == .accepted) {
                    for (before.computers.constSlice()) |*c| {
                        if (c.parent_computer == null) {
                            met(races, .second_computer_set_up);
                            break;
                        }
                    }
                }
                break :blk null;
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume => null,
            .network_set_mode, .network_allow_host, .network_revoke_host, .secrets_add, .secrets_attach => null,
            .secrets_detach, .checkpoints_create, .links_deny, .ports_open, .ports_close => null,
        };
        if (asked) |checkpoint| {
            if (laws.refusedWith(reply, &.{.unknown_checkpoint})) {
                for (before.failed_checkpoints.constSlice()) |failed| {
                    if (failed == checkpoint) met(races, .failed_checkpoint_refused);
                }
                for (before.operations.constSlice()) |*op| {
                    switch (op.work) {
                        .create_checkpoint => |*w| if (w.checkpoint == checkpoint) met(races, .checkpoint_being_made_refused),
                        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
                        .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port => {},
                    }
                }
            }
        }
    }
}

/// The races told from an input that is no call the core carried out.
fn noteSessionsAndLinks(t: *const laws.Transition, races: *Races) void {
    const before = t.before;
    switch (t.input.*) {
        .observation => |o| switch (o) {
            .link_requested => |*l| if (t.out.changed) {
                var share: usize = 0;
                for (before.links.constSlice()) |*link| {
                    if (link.computer == l.computer) share += 1;
                }
                if (before.links.len == limits.links or share == limits.links_per_computer) met(races, .full_links_push_the_oldest_out);
            },
            .port_finished, .computer_exited => {},
        },
        .register => |r| switch (r.origin) {
            .host => if (before.sessions.len == limits.sessions and t.after.sessions.len == limits.sessions) met(races, .register_pushed_a_session_out),
            .computer => {},
        },
        // A session that was given and that the table no longer holds.
        .request => |*r| if (!t.out.changed and r.history == before.history and laws.rowOf(&before.sessions, r.session) == null and ids.raw(r.session) < before.next.session) {
            const reply = laws.replyOf(t) orelse return;
            if (laws.refusedWith(reply, &.{.session_evicted})) met(races, .evicted_session_refused);
        },
        .driver, .clock => {},
    }
}

// ---------------------------------------------------------------------------------------------
// The search
// ---------------------------------------------------------------------------------------------

pub const Options = struct {
    /// The most states the search holds. It stops taking new ones there, and still makes every
    /// move from each state it holds. It holds every start at least.
    states_max: usize = 12_000,
};

/// Of the calls refused with one failure, one in this many is sent again, the first of them
/// among those. A refused call leads to no new state, so nothing else sends it again.
pub const refused_again_stride: u64 = 32;

pub const Found = struct {
    law: laws.Law,
    detail: []const u8,
    /// How many moves from a start the failing move is.
    depth: usize,
    /// The state the failing move was made from, and which of its moves it is; null when the
    /// state itself fails, with no move.
    node: usize,
    move: ?usize,
};

pub const Report = struct {
    /// States the search held, each one of a kind.
    states: usize = 0,
    /// Moves made from them, each a transition of the core held to every law.
    transitions: u64 = 0,
    /// Moves that led to a state the search already held.
    met_again: u64 = 0,
    /// States it reached and could not hold: the bound was met.
    left_out: u64 = 0,
    /// How far the search is complete: every state within this many moves of a start is held,
    /// and every move from each of them was made. It is `max_depth` when the bound was never
    /// met: the search then held every state there is.
    complete_depth: usize = 0,
    /// The most moves from a start to a state it held. Past `complete_depth`, it held only the
    /// states it met before its bound.
    max_depth: usize = 0,
    /// Steps made beyond the moves: calls sent again, and every state settled.
    probes: u64 = 0,
    /// Calls sent again: those that led to a new state, and some of those that were refused.
    sent_again: u64 = 0,
    /// Calls the core carried out and refused, by the failure it refused them with, and how
    /// many of them were sent again.
    refused: std.EnumArray(api.ErrorCode, u64) = .initFill(0),
    refused_again: std.EnumArray(api.ErrorCode, u64) = .initFill(0),
    cov: coverage.Coverage = .{},
    races: Races = .initFill(0),
    found: ?Found = null,
};

const Node = struct {
    start: usize,
    len: u32,
    parent: u32,
    /// Which move of its parent led here.
    move: u16,
    depth: u16,
};

const no_parent: u32 = std.math.maxInt(u32);

pub fn Explorer(comptime core_fault: core.Planted) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        options: Options,
        report: Report = .{},

        /// The state a move is made on, and the state the moves of one node start from.
        state: *State,
        base: *State,
        back: *State,
        before: *laws.Before,
        after: *laws.Before,
        base_view: *Projection,
        follower: *Follower,
        out: core.Outputs = .{},
        moves: std.ArrayList(input.Body) = .empty,
        probe: *input.Body,
        answer_a: *reads.Answer,
        answer_b: *reads.Answer,
        encoded: []u8,
        saved_a: []u8,
        saved_b: []u8,

        nodes: std.ArrayList(Node) = .empty,
        bytes: std.ArrayList(u8) = .empty,
        seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
        /// The state moves are being made from, and the move being made.
        at_node: usize = 0,
        at_move: ?usize = null,
        /// How many moves from a start the first state left out was.
        cut_depth: ?usize = null,

        pub fn init(gpa: std.mem.Allocator, options: Options) !*Self {
            if (options.states_max < std.enums.values(Root).len) return error.InvalidOptions;
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            errdefer arena_state.deinit();
            const arena = arena_state.allocator();
            const e = try arena.create(Self);
            e.* = .{
                .gpa = gpa,
                .arena = undefined,
                .options = options,
                .state = try arena.create(State),
                .base = try arena.create(State),
                .back = try arena.create(State),
                .before = try arena.create(laws.Before),
                .after = try arena.create(laws.Before),
                .base_view = try arena.create(Projection),
                .follower = try arena.create(Follower),
                .probe = try arena.create(input.Body),
                .answer_a = try arena.create(reads.Answer),
                .answer_b = try arena.create(reads.Answer),
                .encoded = try arena.alloc(u8, comptime api.maxEncodedSize(State)),
                .saved_a = try arena.alloc(u8, core.codec.state_size_max),
                .saved_b = try arena.alloc(u8, core.codec.state_size_max),
            };
            e.arena = arena_state;
            return e;
        }

        pub fn deinit(e: *Self) void {
            const gpa = e.gpa;
            e.moves.deinit(gpa);
            e.nodes.deinit(gpa);
            e.bytes.deinit(gpa);
            e.seen.deinit(gpa);
            var arena = e.arena;
            arena.deinit();
        }

        fn fail(e: *Self, law: laws.Law, detail: []const u8, depth: usize) void {
            if (e.report.found == null) e.report.found = .{ .law = law, .detail = detail, .depth = depth, .node = e.at_node, .move = e.at_move };
        }

        /// Applies one input to `e.state`, and holds the transition from `before` to every law
        /// read from one transition.
        fn step(e: *Self, body: *const input.Body, before: *const laws.Before, depth: usize) !?laws.Transition {
            const in = try input.fromLog(body);
            try core.applyPlanted(core_fault, e.state, &in, &e.out);
            const t: laws.Transition = .{ .before = before, .after = e.state, .input = body, .out = &e.out };
            if (laws.checkTransition(&t, &e.report.cov.laws)) |broken| {
                e.fail(broken.law, broken.detail, depth);
                return null;
            }
            return t;
        }

        /// Holds `e.state` as a new node, if it is a state the search does not hold yet. Gives
        /// whether it is new.
        fn hold(e: *Self, parent: u32, move: usize, depth: usize) !bool {
            const entry = try e.seen.getOrPut(e.gpa, Canon.hash(e.state));
            if (entry.found_existing) {
                e.report.met_again += 1;
                return false;
            }
            if (e.nodes.items.len >= e.options.states_max) {
                // The bound is met: the state is not held, and is counted each time it is met.
                _ = e.seen.remove(entry.key_ptr.*);
                // States are held in the order of their depth, so every state closer to a start
                // than the first one left out is held.
                if (e.cut_depth == null) e.cut_depth = depth;
                e.report.left_out += 1;
                return false;
            }
            const encoded = try api.encodeToBuffer(State, e.state, e.encoded);
            try e.nodes.append(e.gpa, .{ .start = e.bytes.items.len, .len = @intCast(encoded.len), .parent = parent, .move = @intCast(move), .depth = @intCast(depth) });
            try e.bytes.appendSlice(e.gpa, encoded);
            e.report.max_depth = @max(e.report.max_depth, depth);
            return true;
        }

        /// What only a new state is held to: it is saved and read back the same, and each read
        /// answered from what a client holds of it is the read answered from it.
        fn checkNew(e: *Self, depth: usize) !void {
            if (laws.tablesReadBack(e.state, e.back, e.saved_b, 0)) |detail| return e.fail(.saved_state_round_trips, detail, depth);
            const saved = try core.codec.encodeState(e.state, 1, e.saved_a);
            if (laws.readsBack(saved, 1, e.state, e.back, e.saved_b)) |detail| return e.fail(.saved_state_round_trips, detail, depth);
            e.report.cov.checked(.saved_state_round_trips);

            const view = e.follower.view();
            const computer = if (e.state.computers.len > 0) e.state.computers.items[0].id else ids.make(ids.ComputerId, 1);
            const asked = [_]api.ReadCall{
                .{ .engine = .status },
                .{ .computers = .list },
                .{ .computers = .{ .get = .{ .computer = computer } } },
                .{ .network = .{ .list_hosts = .{ .computer = computer } } },
                .{ .secrets = .{ .list = .{ .after = null } } },
                .{ .links = .{ .list_pending = .{ .after = null } } },
                .{ .ports = .{ .list = .{ .computer = null } } },
                .{ .ports = .{ .list = .{ .computer = computer } } },
            };
            for (&asked) |*call| {
                // Each is a read the core's tables answer.
                const bucket = coverage.reads.indexOf(call) orelse return error.ReadNotOfTheCore;
                if (reads.agrees(e.state, view, call, e.answer_a, e.answer_b)) |detail| return e.fail(.read_agrees_with_state, detail, depth);
                e.report.cov.checked(.read_agrees_with_state);
                e.report.cov.reads[bucket] += 1;
            }
        }

        /// A call the search just made, sent again: the same call, the same number with other
        /// content, an older number, and a number that skips one. Each is held to the laws, the
        /// law of repeats among them, and none changes the state.
        fn sendAgain(e: *Self, request: *const input.Request, depth: usize) !void {
            e.report.sent_again += 1;
            const other: input.Call = .{ .computers_start = .{ .computer = ids.make(ids.ComputerId, std.math.maxInt(u32)) } };
            const sends = [_]struct { number: u64, other_content: bool }{
                .{ .number = request.number, .other_content = false },
                .{ .number = request.number, .other_content = true },
                .{ .number = request.number - 1, .other_content = false },
                .{ .number = request.number + 2, .other_content = false },
            };
            for (sends) |send| {
                // A request carries no number 0.
                if (send.number == 0) continue;
                var again = request.*;
                again.number = send.number;
                if (send.other_content) {
                    again.call = other;
                    again.content_hash = api.digest(input.Call, &other);
                }
                e.probe.* = .{ .request = again };
                laws.snapshot(e.after, e.state);
                e.report.probes += 1;
                const t = try e.step(e.probe, e.after, depth) orelse return;
                if (t.out.changed) return e.fail(.repeated_call_does_nothing_twice, "a call sent again changed the state", depth);
            }
        }

        /// The faults stop on `e.state`: every driver answers, then the clock ticks while the
        /// core asks. Each liveness law holds within its number.
        fn settle(e: *Self, depth: usize) !void {
            // A liveness law is counted when it had something to bring to an end.
            const under_way = e.state.operations.len != 0;
            const pending = e.state.links.len != 0;
            var answers: usize = 0;
            while (e.state.operations.len > 0 and answers < laws.bounds.drain_answers) : (answers += 1) {
                const op = &e.state.operations.items[0];
                e.probe.* = .{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .ok } };
                laws.snapshot(e.after, e.state);
                e.report.probes += 1;
                _ = try e.step(e.probe, e.after, depth) orelse return;
            }
            if (laws.operationsEnded(e.state)) |detail| return e.fail(.operations_end_once_drivers_answer, detail, depth);
            if (under_way) e.report.cov.checked(.operations_end_once_drivers_answer);
            const awake = e.state.awake_ns + limits.link_ttl_ns;
            var ticks: usize = 0;
            while (ticks < laws.bounds.expiry_ticks) : (ticks += 1) {
                e.probe.* = .{ .clock = .{ .awake_ns = awake } };
                laws.snapshot(e.after, e.state);
                e.report.probes += 1;
                _ = try e.step(e.probe, e.after, depth) orelse return;
                const due = e.out.deadline_awake_ns orelse break;
                if (due > awake) break;
            }
            if (laws.linksResolved(e.state)) |detail| return e.fail(.links_resolve_once_their_time_passed, detail, depth);
            if (pending) e.report.cov.checked(.links_resolve_once_their_time_passed);
        }

        /// Counts a call the core carried out and refused with `code`, and gives whether it is
        /// one the search sends again: one in `refused_again_stride` of those refused with that
        /// failure, the first among them.
        fn againDue(e: *Self, code: api.ErrorCode) bool {
            e.report.refused.getPtr(code).* += 1;
            const sent = e.report.refused_again.getPtr(code);
            if (sent.* * refused_again_stride >= e.report.refused.get(code)) return false;
            sent.* += 1;
            return true;
        }

        /// Runs the search from every root.
        pub fn run(e: *Self) !*const Report {
            for (std.enums.values(Root)) |root| {
                var b = try Bench.init(e.gpa);
                defer b.deinit();
                try build(root, &b);
                same.copyState(e.state, b.state);
                if (try e.hold(no_parent, @backingInt(root), 0)) {
                    same.project(e.base_view, e.state);
                    e.follower.resetTo(e.base_view);
                    try e.checkNew(0);
                }
            }

            var head: usize = 0;
            while (head < e.nodes.items.len and e.report.found == null) : (head += 1) {
                const node = e.nodes.items[head];
                try e.load(head);
                e.at_node = head;
                e.at_move = null;
                // Every state the search holds settles once the faults stop.
                same.copyState(e.state, e.base);
                try e.settle(node.depth);
                if (e.report.found != null) break;
                same.rewindState(e.state, e.base);

                try enumerate(e.gpa, e.base, &e.moves);
                for (e.moves.items, 0..) |*body, index| {
                    const depth = node.depth + 1;
                    e.at_move = index;
                    e.report.transitions += 1;
                    const t = try e.step(body, e.before, depth) orelse break;
                    e.report.cov.record(&t);
                    noteRaces(&t, &e.report.races);
                    noteSessionsAndLinks(&t, &e.report.races);
                    // A client that gets every event of the move shows the state it leaves.
                    e.follower.resetTo(e.base_view);
                    if (laws.follow(e.follower, &t)) |detail| e.fail(.client_follows_every_event, detail, depth);
                    e.follower.view().check() catch |err| e.fail(.state_holds_its_invariants, @errorName(err), depth);
                    if (e.report.found != null) break;
                    if (t.out.events != null) e.report.cov.checked(.client_follows_every_event);

                    const new = try e.hold(@intCast(head), index, depth);
                    if (new) try e.checkNew(depth);
                    if (e.report.found != null) break;
                    switch (body.*) {
                        // A call the core carried out is sent again when it led to a new state,
                        // or when it was refused and is one of those the search sends again.
                        .request => |*r| if (t.out.changed) {
                            const refused: ?api.ErrorCode = if (laws.replyOf(&t)) |reply| laws.refusalOf(reply) else null;
                            const again = if (refused) |code| e.againDue(code) else false;
                            if (new or again) try e.sendAgain(r, depth);
                        },
                        .register, .driver, .observation, .clock => {},
                    }
                    if (e.report.found != null) break;
                    same.rewindState(e.state, e.base);
                }
            }
            e.report.states = e.nodes.items.len;
            // Complete as far as the last depth before the first state left out; with none left
            // out, as far as the search went.
            e.report.complete_depth = if (e.cut_depth) |cut| cut - 1 else e.report.max_depth;
            return &e.report;
        }

        /// Makes the state of node `index` the one moves start from.
        fn load(e: *Self, index: usize) !void {
            const node = e.nodes.items[index];
            api.decodeAll(State, e.bytes.items[node.start..][0..node.len], e.base) catch |err| switch (err) {
                error.Truncated, error.TrailingBytes, error.InvalidTag, error.TooLong, error.InvalidBool => return error.NodeDamaged,
            };
            laws.snapshot(e.before, e.base);
            same.project(e.base_view, e.base);
            same.copyState(e.state, e.base);
        }

        /// Prints how much the search covered.
        pub fn printSummary(e: *const Self) void {
            const report = &e.report;
            std.debug.print("explore: {d} states, {d} transitions between them, {d} of which met a state again and {d} a state past the bound\n", .{
                report.states,
                report.transitions,
                report.met_again,
                report.left_out,
            });
            if (report.left_out == 0) {
                std.debug.print("explore: complete: every state there is from the starts is held, the deepest {d} moves from a start, and every move from each was made\n", .{report.max_depth});
            } else {
                std.debug.print("explore: complete to {d} moves from a start: every state that close is held, and every move from each was made; the deepest state held is {d} moves from a start\n", .{ report.complete_depth, report.max_depth });
            }
            var refused_again: u64 = 0;
            for (std.enums.values(api.ErrorCode)) |code| refused_again += report.refused_again.get(code);
            std.debug.print("explore: {d} more steps of calls sent again and of settling; {d} calls sent again, {d} of them refused calls\n", .{ report.probes, report.sent_again, refused_again });
            for (std.enums.values(Race)) |race| {
                if (raceIsMet(race)) std.debug.print("  {s}: {d}\n", .{ @tagName(race), report.races.get(race) });
            }
        }

        /// Prints what the search found, and the moves that lead to it from a start.
        pub fn printFound(e: *Self) !void {
            const found = e.report.found orelse return;
            std.debug.print("explore: {s}: {s}\n  the law: {s}\n", .{ @tagName(found.law), found.detail, laws.registry.get(found.law).says });
            var path: std.ArrayList(u32) = .empty;
            defer path.deinit(e.gpa);
            var at: u32 = @intCast(found.node);
            while (at != no_parent) : (at = e.nodes.items[at].parent) try path.append(e.gpa, at);
            std.mem.reverse(u32, path.items);
            std.debug.print("  from the start `{s}`\n", .{@tagName(std.enums.values(Root)[e.nodes.items[path.items[0]].move])});
            for (path.items[1..]) |child| {
                const node = e.nodes.items[child];
                try e.load(node.parent);
                try enumerate(e.gpa, e.base, &e.moves);
                std.debug.print("  {d}. ", .{node.depth});
                same.print(input.Body, &e.moves.items[node.move]);
                std.debug.print("\n", .{});
            }
            try e.load(found.node);
            try enumerate(e.gpa, e.base, &e.moves);
            if (found.move) |move| {
                std.debug.print("  {d}. ", .{found.depth});
                same.print(input.Body, &e.moves.items[move]);
                std.debug.print("\n", .{});
            } else {
                std.debug.print("  then every driver answers and the clock ticks\n", .{});
            }
        }
    };
}

// ---------------------------------------------------------------------------------------------
// Every move from a state
// ---------------------------------------------------------------------------------------------

const Moves = struct {
    gpa: std.mem.Allocator,
    list: *std.ArrayList(input.Body),
    state: *const State,
    number: u64,

    fn add(m: *Moves, body: input.Body) !void {
        try m.list.append(m.gpa, body);
    }

    fn callAs(m: *Moves, origin: api.CallerOrigin, history: ids.HistoryId, session: ids.SessionId, number: u64, c: input.Call) !void {
        try m.add(.{ .request = .{
            .origin = origin,
            .history = history,
            .session = session,
            .number = number,
            .content_hash = api.digest(input.Call, &c),
            .call = c,
        } });
    }

    /// A call of the search's session, under its next number.
    fn call(m: *Moves, origin: api.CallerOrigin, c: input.Call) !void {
        try m.callAs(origin, m.state.history, m.state.sessions.items[0].id, m.number, c);
    }

    /// A computer the state does not hold.
    fn nowhere(m: *const Moves) ids.ComputerId {
        return ids.make(ids.ComputerId, m.state.next.computer);
    }

    /// A session the table does not hold: the first that was given and pushed out, or else the
    /// next one, never given.
    fn sessionNotHeld(m: *const Moves) ids.SessionId {
        var raw: u64 = 1;
        while (raw < m.state.next.session) : (raw += 1) {
            if (laws.rowOf(&m.state.sessions, ids.make(ids.SessionId, raw)) == null) break;
        }
        return ids.make(ids.SessionId, raw);
    }

    /// The calls the core refuses before it reads them: one from inside a computer, one of a
    /// session the table does not hold, and one of a session of another history.
    fn callsOfNoSession(m: *Moves) !void {
        const start: input.Call = .{ .computers_start = .{ .computer = m.nowhere() } };
        try m.call(.computer, start);
        try m.callAs(.host, m.state.history, m.sessionNotHeld(), 1, start);
        try m.callAs(.host, ids.make(ids.HistoryId, ids.raw(m.state.history) + 1), m.state.sessions.items[0].id, m.number, start);
    }

    /// Every call of `kind` the search makes: on every row it can name, and for each table one
    /// call on a row the state does not hold. A call added to the core does not compile until it
    /// has its moves here.
    fn calls(m: *Moves, comptime kind: coverage.CallKind) !void {
        const state = m.state;
        const the_host = text(api.Host, host);
        var hosts: api.SecretHosts = .{};
        hosts.appendAssumeCapacity(the_host);
        switch (kind) {
            // A name no computer has, beside any other computer, and the name a computer has. The
            // state is read without its names, so neither answer may hang on which text a name is.
            .computers_setup => {
                try m.call(.host, .{ .computers_setup = .{ .name = numbered(api.ComputerName, "c", state.next.computer), .network_mode = .limited } });
                if (state.computers.len > 0) try m.call(.host, .{ .computers_setup = .{ .name = state.computers.items[0].name, .network_mode = .limited } });
            },
            .computers_start, .computers_stop, .computers_pause, .computers_resume, .computers_drop => {
                if (kind == .computers_start) try m.call(.host, .{ .computers_start = .{ .computer = m.nowhere() } });
                for (state.computers.constSlice()) |*c| try m.call(.host, @unionInit(input.Call, @tagName(kind), .{ .computer = c.id }));
            },
            .network_set_mode => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_set_mode = .{ .computer = c.id, .mode = nextMode(c.network_mode) } });
            },
            .network_allow_host => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_allow_host = .{ .computer = c.id, .host = the_host } });
            },
            .network_revoke_host => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .network_revoke_host = .{ .computer = c.id, .host = the_host } });
            },
            .secrets_add => {
                try m.call(.host, .{ .secrets_add = .{ .name = numbered(api.SecretName, "s", state.next.secret), .allowed_hosts = hosts, .value_digest = @splat(0) } });
                // No host, and a name another secret has.
                try m.call(.host, .{ .secrets_add = .{ .name = numbered(api.SecretName, "none", state.next.secret), .allowed_hosts = .{}, .value_digest = @splat(0) } });
                if (state.secrets.len > 0) try m.call(.host, .{ .secrets_add = .{ .name = state.secrets.items[0].name, .allowed_hosts = hosts, .value_digest = @splat(0) } });
            },
            .secrets_attach => for (state.secrets.constSlice()) |*s| {
                for (state.computers.constSlice()) |*c| {
                    for (env_vars) |env_var| {
                        try m.call(.host, .{ .secrets_attach = .{ .secret = s.id, .computer = c.id, .env_var = text(api.EnvVar, env_var) } });
                    }
                }
            },
            .secrets_detach => for (state.secrets.constSlice()) |*s| {
                for (state.computers.constSlice()) |*c| try m.call(.host, .{ .secrets_detach = .{ .secret = s.id, .computer = c.id } });
            },
            .secrets_delete => {
                try m.call(.host, .{ .secrets_delete = .{ .secret = ids.make(ids.SecretId, state.next.secret) } });
                for (state.secrets.constSlice()) |*s| try m.call(.host, .{ .secrets_delete = .{ .secret = s.id } });
            },
            .checkpoints_create => for (state.computers.constSlice()) |*c| {
                try m.call(.host, .{ .checkpoints_create = .{ .computer = c.id, .label = null } });
            },
            .checkpoints_restore => for (state.computers.constSlice()) |*c| {
                const checkpoints = checkpointsFor(state, c);
                for (checkpoints.constSlice()) |checkpoint| try m.call(.host, .{ .checkpoints_restore = .{ .computer = c.id, .checkpoint = checkpoint } });
            },
            .checkpoints_fork => {
                for (state.computers.constSlice()) |*c| {
                    const checkpoints = checkpointsFor(state, c);
                    for (checkpoints.constSlice()) |checkpoint| {
                        try m.call(.host, .{ .checkpoints_fork = .{ .computer = c.id, .checkpoint = checkpoint, .name = numbered(api.ComputerName, "f", state.next.computer) } });
                    }
                }
                // A name another computer has.
                if (state.computers.len > 0) {
                    const first = &state.computers.items[0];
                    try m.call(.host, .{ .checkpoints_fork = .{ .computer = first.id, .checkpoint = checkpointsFor(state, first).items[0], .name = first.name } });
                }
            },
            .links_approve => for (state.links.constSlice()) |*link| {
                try m.call(.host, .{ .links_approve = .{ .link = link.id } });
            },
            .links_deny => {
                try m.call(.host, .{ .links_deny = .{ .link = ids.make(ids.LinkId, state.next.link) } });
                for (state.links.constSlice()) |*link| try m.call(.host, .{ .links_deny = .{ .link = link.id } });
            },
            .ports_open => {
                for (state.computers.constSlice()) |*c| {
                    try m.call(.host, .{ .ports_open = .{ .computer = c.id, .guest_port = guest_port, .kind = .oneshot_callback } });
                }
                // A kind of port the engine does not open yet.
                if (state.computers.len > 0) {
                    try m.call(.host, .{ .ports_open = .{ .computer = state.computers.items[0].id, .guest_port = guest_port + 1, .kind = .forward } });
                }
            },
            .ports_close => {
                try m.call(.host, .{ .ports_close = .{ .port = ids.make(ids.PortId, state.next.port) } });
                for (state.ports.constSlice()) |*port| try m.call(.host, .{ .ports_close = .{ .port = port.id } });
            },
        }
    }

    /// Every observation of `kind` the search makes: of every row, and of one the state does not
    /// hold. An observation added to the core does not compile until it has its moves here.
    fn observations(m: *Moves, comptime kind: std.meta.Tag(input.Observation)) !void {
        const state = m.state;
        switch (kind) {
            // Of the computer's current helper and of the one before it, with a callback or not.
            .link_requested => {
                const plain = text(api.Url, url);
                const callback = text(api.Url, callback_url);
                for (state.computers.constSlice()) |*c| {
                    for ([_]u32{ c.helper_gen, c.helper_gen -| 1 }) |helper_gen| {
                        try m.add(.{ .observation = .{ .link_requested = .{ .computer = c.id, .helper_gen = helper_gen, .url = plain, .callback_port = null } } });
                        try m.add(.{ .observation = .{ .link_requested = .{ .computer = c.id, .helper_gen = helper_gen, .url = callback, .callback_port = callback_port } } });
                    }
                }
                try m.add(.{ .observation = .{ .link_requested = .{ .computer = m.nowhere(), .helper_gen = 1, .url = plain, .callback_port = null } } });
            },
            // The current helper of each computer exits, or the one before it.
            .computer_exited => {
                for (state.computers.constSlice()) |*c| {
                    try m.add(.{ .observation = .{ .computer_exited = .{ .computer = c.id, .helper_gen = c.helper_gen } } });
                    if (c.helper_gen > 0) try m.add(.{ .observation = .{ .computer_exited = .{ .computer = c.id, .helper_gen = c.helper_gen - 1 } } });
                }
                try m.add(.{ .observation = .{ .computer_exited = .{ .computer = m.nowhere(), .helper_gen = 1 } } });
            },
            .port_finished => {
                try m.add(.{ .observation = .{ .port_finished = .{ .port = ids.make(ids.PortId, state.next.port) } } });
                for (state.ports.constSlice()) |*port| try m.add(.{ .observation = .{ .port_finished = .{ .port = port.id } } });
            },
        }
    }

    /// Every answer a driver may give to every operation under way, and answers that end
    /// nothing. A way to answer added to the core does not compile until it has its moves here.
    fn results(m: *Moves) !void {
        const state = m.state;
        for (state.operations.constSlice()) |*op| {
            inline for (comptime std.enums.values(std.meta.Tag(core.effects.DriverOutcome))) |outcome| {
                switch (outcome) {
                    .ok => try m.add(.{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .ok } }),
                    .gave_up => try m.add(.{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .gave_up } }),
                    .failed => for (std.enums.values(core.effects.DriverFailure)) |failure| {
                        try m.add(.{ .driver = .{ .effect = op.effect, .op = op.id, .outcome = .{ .failed = failure } } });
                    },
                }
            }
        }
        try m.add(.{ .driver = .{ .effect = ids.make(ids.EffectId, state.next.effect), .op = ids.make(ids.OperationId, state.next.operation), .outcome = .ok } });
        if (state.operations.len > 0) {
            const op = &state.operations.items[0];
            try m.add(.{ .driver = .{ .effect = op.effect, .op = ids.make(ids.OperationId, state.next.operation), .outcome = .ok } });
        }
    }
};

fn nextMode(mode: api.NetworkMode) api.NetworkMode {
    return switch (mode) {
        .open => .limited,
        .limited => .closed,
        .closed => .open,
    };
}

/// Whether the core may take `checkpoint` for one that exists.
fn mayExist(state: *const State, checkpoint: u64) bool {
    for (state.failed_checkpoints.constSlice()) |failed| {
        if (ids.raw(failed) == checkpoint) return false;
    }
    for (state.operations.constSlice()) |*op| {
        switch (op.work) {
            .create_checkpoint => |*w| if (ids.raw(w.checkpoint) == checkpoint) return false,
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port => {},
        }
    }
    return true;
}

/// The checkpoints a restore or a fork of `computer` is tried with: the one it is at, another
/// that may exist, and one the core has to refuse.
fn checkpointsFor(state: *const State, computer: *const api.ComputerRow) api.List(ids.CheckpointId, 3) {
    var out: api.List(ids.CheckpointId, 3) = .{};
    const at = computer.last_checkpoint orelse computer.parent_checkpoint;
    if (at) |checkpoint| out.appendAssumeCapacity(checkpoint);
    var raw: u64 = 1;
    while (raw < state.next.checkpoint) : (raw += 1) {
        if (at) |checkpoint| {
            if (ids.raw(checkpoint) == raw) continue;
        }
        if (mayExist(state, raw)) {
            out.appendAssumeCapacity(ids.make(ids.CheckpointId, raw));
            break;
        }
    }
    // One whose creation failed, or one being made, or one never handed out.
    var refused: u64 = state.next.checkpoint;
    for (state.operations.constSlice()) |*op| {
        switch (op.work) {
            .create_checkpoint => |*w| refused = ids.raw(w.checkpoint),
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret => {},
            .detach_secret, .delete_secret, .open_link, .bind_callback, .open_port, .close_port => {},
        }
    }
    if (state.failed_checkpoints.len > 0) refused = ids.raw(state.failed_checkpoints.items[0]);
    out.appendAssumeCapacity(ids.make(ids.CheckpointId, refused));
    return out;
}

/// Every move the search makes from `state`: the inputs of every kind. Each list of kinds is
/// walked whole, and each kind is handled by a switch with no other case: a kind of input, a
/// call (`coverage.CallKind` holds the core's calls to those of `api.MutationCall`), an
/// observation or a driver's answer added to the core does not compile until it has its moves.
fn enumerate(gpa: std.mem.Allocator, state: *const State, list: *std.ArrayList(input.Body)) !void {
    list.clearRetainingCapacity();
    const session = &state.sessions.items[0];
    var m: Moves = .{ .gpa = gpa, .list = list, .state = state, .number = if (session.last) |last| last.number + 1 else 1 };
    inline for (comptime std.enums.values(std.meta.Tag(input.Body))) |kind| {
        switch (kind) {
            // Sessions, from your Mac and from inside a computer.
            .register => {
                try m.add(.{ .register = .{ .origin = .host } });
                try m.add(.{ .register = .{ .origin = .computer } });
            },
            .request => {
                try m.callsOfNoSession();
                inline for (comptime std.enums.values(coverage.CallKind)) |call| try m.calls(call);
            },
            .driver => try m.results(),
            .observation => inline for (comptime std.enums.values(std.meta.Tag(input.Observation))) |seen| try m.observations(seen),
            // The clock: one move on, and a reading older than the last.
            .clock => {
                try m.add(.{ .clock = .{ .awake_ns = state.awake_ns + tick_ns } });
                if (state.awake_ns > 0) try m.add(.{ .clock = .{ .awake_ns = state.awake_ns - 1 } });
            },
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "the search holds thousands of states, every law holds on every move, and every race is met" {
    const e = try Explorer(.none).init(testing.allocator, .{});
    defer e.deinit();
    const report = try e.run();
    if (report.found != null) {
        try e.printFound();
        return error.TestUnexpectedResult;
    }
    // Thousands of states, each one of a kind, and every move from each of them.
    try testing.expectEqual(e.options.states_max, report.states);
    try testing.expect(report.transitions > 800_000);
    try testing.expect(report.met_again > 500_000 and report.left_out > 0);
    // Complete to two moves from a start, and it holds states one move deeper: the bound was
    // met among those.
    try testing.expectEqual(@as(usize, 2), report.complete_depth);
    try testing.expectEqual(@as(usize, 3), report.max_depth);
    try testing.expect(report.probes > 50_000);
    for (std.enums.values(Race)) |race| {
        if (raceIsMet(race) and report.races.get(race) == 0) {
            std.debug.print("explore: never met: {s}\n", .{@tagName(race)});
            return error.TestUnexpectedResult;
        }
    }
    // Every law read from one transition met a move that is one of its cases, and the one that
    // reads every state was counted on every move.
    for (laws.transition_laws) |entry| {
        if (report.cov.laws.get(entry.law) == 0) {
            std.debug.print("explore: no move was a case of: {s}\n", .{@tagName(entry.law)});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(report.cov.laws.get(.state_holds_its_invariants) >= report.transitions);
    // A law of calls is counted once for each call it speaks of, and for no other move: the law
    // of sessions for each register from your Mac, the laws of accepted and of refused calls for
    // each call the core carried out, one or the other.
    try testing.expectEqual(report.states, report.cov.laws.get(.sessions_evict_the_one_used_longest_ago));
    var accepted_calls: u64 = 0;
    var refused_calls: u64 = 0;
    for (std.enums.values(coverage.CallKind)) |kind| {
        accepted_calls += report.cov.calls.get(kind).get(.accepted);
        refused_calls += report.cov.calls.get(kind).get(.refused);
    }
    try testing.expectEqual(accepted_calls, report.cov.laws.get(.accepted_call_does_what_it_answers));
    try testing.expectEqual(refused_calls, report.cov.laws.get(.refused_call_changes_only_its_session));
    try testing.expectEqual(accepted_calls + refused_calls, report.cov.laws.get(.call_is_refused_for_a_reason_that_holds));
    try testing.expectEqual(refused_calls, sumOf(&report.refused));

    // Every failure a call was refused with: a call refused with it was sent again.
    for (std.enums.values(api.ErrorCode)) |code| {
        if (report.refused.get(code) != 0 and report.refused_again.get(code) == 0) {
            std.debug.print("explore: no call refused with {s} was sent again\n", .{@tagName(code)});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(report.refused_again.get(.unknown_computer) > 100);
    try testing.expect(report.refused.get(.unknown_computer) > refused_again_stride * (report.refused_again.get(.unknown_computer) - 1));
    try testing.expect(report.sent_again > report.states);

    // Every cell of the moves table, every event, the eviction of a session among them, every
    // effect, every way a call is accepted and every end of every operation: all that a history
    // can meet of these lists, the search met.
    var cov = report.cov;
    try testing.expect(cov.events.get(.session_evicted) > 0);
    var missing: usize = 0;
    inline for (.{ coverage.Family.cells, .events, .effects, .works, .failures, .accepted, .failed }) |family| {
        var i: usize = 0;
        while (coverage.bucketAt(&cov, family, i)) |bucket| : (i += 1) {
            if (bucket.tracked and bucket.hits.* == 0) {
                std.debug.print("explore: never met: {s}\n", .{bucket.name.slice()});
                missing += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), missing);
}

test "planted in the core: the search finds a repeat that runs again, and one with other content that is not refused" {
    inline for (.{ core.Planted.repeat_runs_again, core.Planted.content_differs_ignored }) |fault| {
        const e = try Explorer(fault).init(testing.allocator, .{ .states_max = 200 });
        defer e.deinit();
        const report = try e.run();
        const found = report.found orelse return error.TestUnexpectedResult;
        try testing.expectEqual(laws.Law.repeated_call_does_nothing_twice, found.law);
        try testing.expectEqual(@as(usize, 1), found.depth);
    }
}

test "the search says how far it is complete, and a bound it never meets leaves it complete" {
    // A bound met among the states one move from a start: complete to no move at all.
    const small = try Explorer(.none).init(testing.allocator, .{ .states_max = 40 });
    defer small.deinit();
    const cut = try small.run();
    try testing.expect(cut.found == null and cut.left_out > 0);
    try testing.expectEqual(@as(usize, 40), cut.states);
    try testing.expectEqual(@as(usize, 0), cut.complete_depth);
    try testing.expectEqual(@as(usize, 1), cut.max_depth);
    // Fewer states than there are starts hold not even those.
    try testing.expectError(error.InvalidOptions, Explorer(.none).init(testing.allocator, .{ .states_max = std.enums.values(Root).len - 1 }));
}

test "the search pushes sessions out of a full table, uses one that was pushed out, and sends refused calls again" {
    // Few states are enough: the start whose table of sessions is full is one of them, and each
    // start refuses calls.
    const e = try Explorer(.none).init(testing.allocator, .{ .states_max = 60 });
    defer e.deinit();
    const report = try e.run();
    if (report.found != null) {
        try e.printFound();
        return error.TestUnexpectedResult;
    }
    // A register from the start with a full table pushed a session out, and the law of sessions
    // read it; a call of the session pushed out before was refused.
    try testing.expect(report.races.get(.register_pushed_a_session_out) > 0);
    try testing.expect(report.races.get(.evicted_session_refused) > 0);
    try testing.expect(report.cov.events.get(.session_evicted) > 0);
    try testing.expect(report.cov.stress.get(.session_evicted) > 0);
    try testing.expect(report.cov.refused.get(.session_evicted) > 0);
    try testing.expect(report.cov.laws.get(.sessions_evict_the_one_used_longest_ago) > 0);
    // Refused calls were sent again, and each time the law of repeats read the four sends.
    var refused_again: u64 = 0;
    for (std.enums.values(api.ErrorCode)) |code| refused_again += report.refused_again.get(code);
    try testing.expect(refused_again > 0);
    try testing.expect(report.refused_again.get(.unknown_computer) > 0);
    try testing.expect(report.cov.laws.get(.repeated_call_does_nothing_twice) >= 3 * report.sent_again);
}

test "planted: a core that runs a repeat again is found by a refused call sent again" {
    // From the start where nothing is set up, with no state to lead to, every call but a setup
    // and a new secret is refused: the search finds the fault with a refused call.
    const e = try Explorer(.repeat_runs_again).init(testing.allocator, .{ .states_max = std.enums.values(Root).len });
    defer e.deinit();
    const report = try e.run();
    const found = report.found orelse return error.TestUnexpectedResult;
    try testing.expectEqual(laws.Law.repeated_call_does_nothing_twice, found.law);
    try testing.expectEqual(@as(usize, 0), report.sent_again - sumOf(&report.refused_again));
}

fn sumOf(counts: *const std.EnumArray(api.ErrorCode, u64)) u64 {
    var sum: u64 = 0;
    for (std.enums.values(api.ErrorCode)) |code| sum += counts.get(code);
    return sum;
}

test "two states that differ only by the numbers of their ids are one state" {
    const gpa = testing.allocator;
    var plain = try Bench.init(gpa);
    defer plain.deinit();
    _ = try setUp(&plain);

    // The same, after a setup that failed, a call that was refused and a tick: other ids, other
    // events, another clock.
    var other = try Bench.init(gpa);
    defer other.deinit();
    _ = try accepted(try other.call(.{ .computers_setup = .{ .name = text(api.ComputerName, "main"), .network_mode = .limited } }));
    try other.drive(.{ .failed = .failed });
    _ = try other.call(.{ .computers_start = .{ .computer = ids.make(ids.ComputerId, 9) } });
    try other.tick(5 * tick_ns);
    _ = try setUp(&other);
    try testing.expect(other.state.computers.items[0].id != plain.state.computers.items[0].id);
    try testing.expectEqual(Canon.hash(plain.state), Canon.hash(other.state));

    // Another state of the computer, another mode, one more secret or an older link: another.
    const base = Canon.hash(plain.state);
    plain.state.computers.items[0].network_mode = .open;
    try testing.expect(base != Canon.hash(plain.state));
    plain.state.computers.items[0].network_mode = .limited;
    // A computer that runs, and then one that runs and has a link pending.
    _ = try accepted(try plain.call(.{ .computers_start = .{ .computer = plain.state.computers.items[0].id } }));
    try plain.drive(.ok);
    const running = Canon.hash(plain.state);
    try testing.expect(base != running);
    try plain.observe(.{ .link_requested = .{ .computer = plain.state.computers.items[0].id, .helper_gen = plain.state.computers.items[0].helper_gen, .url = text(api.Url, url) } });
    const with_link = Canon.hash(plain.state);
    try testing.expect(running != with_link);
    try plain.tick(plain.state.awake_ns + tick_ns);
    try testing.expect(with_link != Canon.hash(plain.state));
    // A checkpoint that was made and that nothing names any more is still one a restore finds.
    _ = try accepted(try other.call(.{ .checkpoints_create = .{ .computer = other.state.computers.items[0].id, .label = null } }));
    try other.drive(.ok);
    const at_first = Canon.hash(other.state);
    other.state.computers.items[0].last_checkpoint = null;
    try testing.expect(at_first != Canon.hash(other.state));
    try testing.expect(Canon.hash(other.state) != base);
}

test "every start of the search is built, and every one is a state of its own" {
    var hashes: [std.enums.values(Root).len]u64 = undefined;
    for (std.enums.values(Root), 0..) |root, i| {
        var b = try Bench.init(testing.allocator);
        defer b.deinit();
        try build(root, &b);
        try b.state.check();
        hashes[i] = Canon.hash(b.state);
        for (hashes[0..i]) |earlier| try testing.expect(earlier != hashes[i]);
    }
}
