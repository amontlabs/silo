//! What holds of every state between two inputs, and of every state a client shows
//! (`engine-states-and-failures`). `checkState` and `checkProjection` fail, by name, on a state
//! of which it does not hold. A saved state that fails is refused as damaged, and the simulator
//! holds every state it reaches to it.
//!
//! The first part is read from the types. Every field of the state is classed below, and every
//! id written in a row has a rule that says what it has to be: the row's own id, the id of a row
//! the state holds now, or an id that was handed out. A field or an id added to the state does
//! not compile until it is classed here. The second part is what the types cannot say: the names
//! and ports that are unique, the operation that holds each computer, the room kept for what an
//! operation under way will add.
//!
//! Each failure has a violation planted for it (`Planted`), and the test at the end shows the
//! check catches every one (`check-must-catch-a-fault`).

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const state_mod = @import("state.zig");
const events = @import("events.zig");
const effects = @import("effects.zig");
const moves = @import("moves.zig");
const meta = @import("meta.zig");
const checked = @import("checked.zig");
const projection_mod = @import("projection.zig");

const State = state_mod.State;
const Projection = projection_mod.Projection;
const Operation = state_mod.Operation;
const Touch = state_mod.Touch;

pub const InvariantError = error{
    /// An id is 0, which names nothing.
    IdZero,
    /// The rows of a table are not in the order their ids were handed out, so two may share one.
    IdsOutOfOrder,
    /// An id was never handed out: its counter has not reached it.
    IdNotIssued,
    /// A list of ids names one twice.
    IdListedTwice,
    /// A row names a row the state does not hold.
    RowMissing,
    /// Two computers, or two secrets, have one name.
    NameNotUnique,
    /// A list of hosts names one twice.
    HostNotUnique,
    /// A secret is attached twice to one computer, or two are attached under one name.
    AttachmentNotUnique,
    /// Two ports hold one port of your Mac.
    HostPortNotUnique,
    /// A port holds a port of your Mac that is neither one the engine gives nor its callback's.
    HostPortOutOfRange,
    /// Two ports of one computer forward one of its ports.
    GuestPortNotUnique,
    /// A computer and the operation that holds it do not name each other, or the computer is
    /// not in the state that operation puts it in.
    ComputerHeldWrongly,
    /// An operation is under way on a computer that is being made or dropped.
    OperationRacesSetupOrDrop,
    /// Two operations under way work on the same host, attachment, secret or port.
    OperationsRace,
    /// What an operation under way will do can no longer be done, or has no room.
    OperationCannotFinish,
    /// A port is not in the state the operation on it puts it in.
    PortStateMismatch,
    /// The ring's events are not numbered one after the other up to its last, or its last
    /// event does not end an input.
    RingDamaged,
    /// A row was written at a time, or by an input, after the state's own.
    FromTheFuture,
    /// A counter, the clock or the number of the last input or event is lower than it was.
    WentBackwards,
    /// A computer names a source computer without the checkpoint it was forked from, or the
    /// other way round, or names a source that is not older than itself: a computer set up from
    /// nothing names neither, and a fork names both, and a computer that was there before it.
    ParentCheckpointWrong,
    /// An operation under way restores or forks a checkpoint that failed, or that another
    /// operation is still making.
    CheckpointUnusable,
    /// A computer's helper confirmed a policy you never asked for, or an operation carries a
    /// policy number or helper generation its computer has not reached.
    EpochAhead,
    /// A computer that does not run holds a pending link or an open port, or a closed one holds
    /// a pending link, or a computer holds more of them than its share.
    RunOutlived,
    /// The digests of the secrets' values are not one per secret, in the secrets' order.
    DigestMismatch,
    /// The marks of the computers are not one per computer, in the computers' order.
    MarkMismatch,
    /// A computer an attachment, or one under way, gives a secret's value is not among the
    /// secret's holders, or one is listed twice.
    HolderMissing,
};

// ---------------------------------------------------------------------------------------------
// What every field and every id is
// ---------------------------------------------------------------------------------------------

/// What a field of the state, or of what a client shows, is.
const FieldKind = enum {
    /// One value that names no row.
    scalar,
    /// The next id of each kind.
    counters,
    /// A table of rows, or a list of ids.
    table,
    /// The ring of recent events.
    ring,
};

fn Fields(comptime Root: type) type {
    return std.enums.EnumFieldStruct(std.meta.FieldEnum(Root), FieldKind, null);
}

const state_fields: Fields(State) = .{
    .history = .scalar,
    .last_input = .scalar,
    .awake_ns = .scalar,
    .next = .counters,
    .sessions = .table,
    .computers = .table,
    .secrets = .table,
    .attachments = .table,
    .links = .table,
    .ports = .table,
    .operations = .table,
    .failed_checkpoints = .table,
    .secret_digests = .table,
    .computer_marks = .table,
    .holders = .table,
    .ring = .ring,
};

const projection_fields: Fields(Projection) = .{
    .history = .scalar,
    .seq = .scalar,
    .computers = .table,
    .secrets = .table,
    .attachments = .table,
    .links = .table,
    .ports = .table,
    .operations = .table,
};

/// What an id written in a row has to be.
const IdRule = enum {
    /// The row's own id: not 0, handed out, and after the id of the row before it.
    key,
    /// The id of a row the state holds now.
    live,
    /// An id that was handed out. The row it named may be gone.
    issued,
    /// What was said in the past: its ids may name rows since removed, and none is checked.
    past,
};

const Rule = struct { path: []const u8, rule: IdRule };

const state_rules = [_]Rule{
    .{ .path = "sessions.id", .rule = .key },
    .{ .path = "sessions.last", .rule = .past },
    .{ .path = "computers.id", .rule = .key },
    .{ .path = "computers.last_checkpoint", .rule = .issued },
    // A fork's source may be dropped while the fork stays.
    .{ .path = "computers.parent_computer", .rule = .issued },
    .{ .path = "computers.parent_checkpoint", .rule = .issued },
    .{ .path = "computers.op", .rule = .live },
    .{ .path = "secrets.id", .rule = .key },
    .{ .path = "attachments.secret", .rule = .live },
    .{ .path = "attachments.computer", .rule = .live },
    .{ .path = "links.id", .rule = .key },
    .{ .path = "links.computer", .rule = .live },
    .{ .path = "ports.id", .rule = .key },
    .{ .path = "ports.computer", .rule = .live },
    .{ .path = "operations.id", .rule = .key },
    // An operation that goes on to its next step takes a new effect: effects are issued and
    // never shared, but not in the order of their operations.
    .{ .path = "operations.effect", .rule = .issued },
    .{ .path = "operations.work.setup.computer", .rule = .live },
    .{ .path = "operations.work.fork.source", .rule = .live },
    .{ .path = "operations.work.fork.checkpoint", .rule = .issued },
    .{ .path = "operations.work.fork.fork", .rule = .live },
    .{ .path = "operations.work.control.computer", .rule = .live },
    .{ .path = "operations.work.control.save.checkpoint", .rule = .issued },
    .{ .path = "operations.work.restore.computer", .rule = .live },
    .{ .path = "operations.work.restore.checkpoint", .rule = .issued },
    .{ .path = "operations.work.restore.save.checkpoint", .rule = .issued },
    .{ .path = "operations.work.set_mode.change.computer", .rule = .live },
    .{ .path = "operations.work.allow_host.change.computer", .rule = .live },
    .{ .path = "operations.work.revoke_host.change.computer", .rule = .live },
    .{ .path = "operations.work.attach_secret.change.secret", .rule = .live },
    .{ .path = "operations.work.attach_secret.change.computer", .rule = .live },
    // A narrowing is in force from the call on: the secret may be deleted since.
    .{ .path = "operations.work.detach_secret.change.secret", .rule = .issued },
    .{ .path = "operations.work.detach_secret.change.computer", .rule = .live },
    .{ .path = "operations.work.delete_secret.secret", .rule = .live },
    // A computer that held the secret may be dropped while it is being wiped.
    .{ .path = "operations.work.delete_secret.holders", .rule = .issued },
    .{ .path = "operations.work.create_checkpoint.computer", .rule = .live },
    .{ .path = "operations.work.create_checkpoint.checkpoint", .rule = .issued },
    // An approved link has left the table of pending links.
    .{ .path = "operations.work.open_link.link", .rule = .issued },
    .{ .path = "operations.work.open_link.computer", .rule = .live },
    .{ .path = "operations.work.bind_callback.link.link", .rule = .issued },
    .{ .path = "operations.work.bind_callback.link.computer", .rule = .live },
    .{ .path = "operations.work.bind_callback.port.port", .rule = .live },
    .{ .path = "operations.work.bind_callback.port.computer", .rule = .live },
    .{ .path = "operations.work.open_port.port.port", .rule = .live },
    .{ .path = "operations.work.open_port.port.computer", .rule = .live },
    .{ .path = "operations.work.close_port.port", .rule = .live },
    .{ .path = "operations.work.close_port.computer", .rule = .live },
    .{ .path = "failed_checkpoints", .rule = .issued },
    .{ .path = "secret_digests.id", .rule = .key },
    .{ .path = "computer_marks.id", .rule = .key },
    .{ .path = "holders.secret", .rule = .live },
    .{ .path = "holders.computer", .rule = .live },
};

const projection_rules = [_]Rule{
    .{ .path = "computers.id", .rule = .key },
    .{ .path = "computers.last_checkpoint", .rule = .issued },
    // A fork's source may be dropped while the fork stays.
    .{ .path = "computers.parent_computer", .rule = .issued },
    .{ .path = "computers.parent_checkpoint", .rule = .issued },
    .{ .path = "computers.op", .rule = .live },
    .{ .path = "secrets.id", .rule = .key },
    .{ .path = "attachments.secret", .rule = .live },
    .{ .path = "attachments.computer", .rule = .live },
    .{ .path = "links.id", .rule = .key },
    .{ .path = "links.computer", .rule = .live },
    .{ .path = "ports.id", .rule = .key },
    .{ .path = "ports.computer", .rule = .live },
    .{ .path = "operations.id", .rule = .key },
    .{ .path = "operations.computer", .rule = .live },
};

/// Where the rows an id names are kept, and the counter that hands it out.
const IdHome = struct { Id: type, table: ?[]const u8, counter: ?[]const u8 };

const id_homes = [_]IdHome{
    .{ .Id = ids.SessionId, .table = "sessions", .counter = "session" },
    .{ .Id = ids.ComputerId, .table = "computers", .counter = "computer" },
    .{ .Id = ids.SecretId, .table = "secrets", .counter = "secret" },
    .{ .Id = ids.LinkId, .table = "links", .counter = "link" },
    .{ .Id = ids.PortId, .table = "ports", .counter = "port" },
    .{ .Id = ids.OperationId, .table = "operations", .counter = "operation" },
    // An effect is part of its operation's row, and checkpoints are kept on disk.
    .{ .Id = ids.EffectId, .table = null, .counter = "effect" },
    .{ .Id = ids.CheckpointId, .table = null, .counter = "checkpoint" },
    // A receipt is read from the record: no state holds one.
    .{ .Id = ids.ReceiptId, .table = null, .counter = null },
};

/// The ids that name no row: a history, and the number of an event.
const ids_of_no_row = [_]type{ ids.HistoryId, ids.EventSeq };

fn homeOf(comptime T: type) ?IdHome {
    for (id_homes) |home| {
        if (home.Id == T) return home;
    }
    return null;
}

fn ruleIndex(comptime rules: []const Rule, comptime path: []const u8) ?usize {
    for (rules, 0..) |rule, i| {
        if (std.mem.eql(u8, rule.path, path)) return i;
    }
    return null;
}

fn noRuleFor(comptime T: type, comptime path: []const u8) noreturn {
    @compileError("`" ++ path ++ "` holds a " ++ @typeName(T) ++ ", which no rule of the invariants reads");
}

/// Walks the type of a row and marks the rule of every id in it. An id with no rule does not
/// compile.
fn cover(comptime rules: []const Rule, comptime T: type, comptime path: []const u8, comptime seen: []bool) void {
    if (ruleIndex(rules, path)) |i| {
        seen[i] = true;
        return;
    }
    if (homeOf(T) != null) @compileError("no rule says what the id at `" ++ path ++ "` has to be");
    switch (@typeInfo(T)) {
        .void, .bool, .int, .@"enum" => {},
        .optional => |o| cover(rules, o.child, path, seen),
        // No rule reaches inside an array, so none may hold an id.
        .array => |a| {
            var none: [0]bool = .{};
            cover(&.{}, a.child, path, &none);
        },
        .@"struct" => |s| if (meta.isList(T)) {
            cover(rules, T.Item, path, seen);
        } else if (!meta.isText(T)) {
            for (s.field_names, s.field_types) |name, F| cover(rules, F, path ++ "." ++ name, seen);
        },
        .@"union" => |u| for (u.field_names, u.field_types) |name, F| cover(rules, F, path ++ "." ++ name, seen),
        .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => noRuleFor(T, path),
        .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => noRuleFor(T, path),
        .enum_literal, .spirv => noRuleFor(T, path),
    }
}

/// Refuses, when compiling, a field that is not classed as what it is, an id with no rule, and
/// a rule that names no id.
fn gate(comptime Root: type, comptime fields: Fields(Root), comptime rules: []const Rule) void {
    var seen: [rules.len]bool = @splat(false);
    const info = @typeInfo(Root).@"struct";
    for (info.field_names, info.field_types) |name, F| {
        switch (@field(fields, name)) {
            .table => {
                if (!meta.isList(F)) @compileError("`" ++ name ++ "` is classed as a table and is not one");
                cover(rules, F, name, &seen);
            },
            .scalar => {
                if (meta.isList(F)) @compileError("`" ++ name ++ "` is a table and is classed as one value");
                var none: [0]bool = .{};
                cover(&.{}, F, name, &none);
            },
            .counters => if (F != state_mod.Counters) @compileError("`" ++ name ++ "` is not the counters"),
            .ring => if (F != events.Ring) @compileError("`" ++ name ++ "` is not the ring"),
        }
    }
    for (seen, rules) |was_seen, rule| {
        if (!was_seen) @compileError("a rule of the invariants names no id: " ++ rule.path);
    }
}

comptime {
    @setEvalBranchQuota(200_000);
    gate(State, state_fields, &state_rules);
    gate(Projection, projection_fields, &projection_rules);
    // Every kind of id is classed: it names rows, or it names none.
    for (@typeInfo(ids).@"struct".decl_names) |name| {
        const decl = @field(ids, name);
        if (@TypeOf(decl) != type) continue;
        var classed = homeOf(decl) != null;
        for (ids_of_no_row) |T| {
            if (T == decl) classed = true;
        }
        if (!classed) @compileError("the invariants do not say where the rows of " ++ name ++ " are");
    }
    // Every counter hands out one kind of id, and every table an id names is a table.
    for (@typeInfo(state_mod.Counters).@"struct".field_names) |counter| {
        var owners: usize = 0;
        for (id_homes) |home| {
            if (home.counter) |c| {
                if (std.mem.eql(u8, c, counter)) owners += 1;
            }
        }
        if (owners != 1) @compileError("the counter `" ++ counter ++ "` is not the counter of one kind of id");
    }
    for (id_homes) |home| {
        if (home.table) |table| {
            if (!@hasField(State, table)) @compileError("no table `" ++ table ++ "` in the state");
        }
        if (home.counter) |counter| {
            if (!@hasField(state_mod.Counters, counter)) @compileError("no counter `" ++ counter ++ "`");
        }
    }
}

/// Reads every id of the rows of `Root` against its rule.
fn Walker(comptime Root: type, comptime rules: []const Rule) type {
    return struct {
        const Self = @This();

        root: *const Root,
        /// The last id read under each `key` rule: the id of the row before.
        last_key: [rules.len]u64 = @splat(0),

        fn walk(self: *Self, comptime T: type, comptime path: []const u8, value: *const T) InvariantError!void {
            if (comptime ruleIndex(rules, path)) |index| return self.apply(T, index, value);
            switch (@typeInfo(T)) {
                .void, .bool, .int, .@"enum", .array => {},
                .optional => |o| if (value.*) |*inner| try self.walk(o.child, path, inner),
                .@"struct" => |s| if (comptime meta.isList(T)) {
                    for (value.constSlice()) |*item| try self.walk(T.Item, path, item);
                } else if (comptime !meta.isText(T)) {
                    inline for (s.field_names, s.field_types) |name, F| try self.walk(F, path ++ "." ++ name, &@field(value.*, name));
                },
                .@"union" => |u| {
                    const tag = std.meta.activeTag(value.*);
                    inline for (u.field_names, u.field_types) |name, F| {
                        if (tag == @field(checked.present(u.tag_type), name)) try self.walk(F, path ++ "." ++ name, &@field(value.*, name));
                    }
                },
                .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => comptime noRuleFor(T, path),
                .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => comptime noRuleFor(T, path),
                .enum_literal, .spirv => comptime noRuleFor(T, path),
            }
        }

        /// Applies a rule to what it names: an id, an id that may be absent, or a list of ids.
        fn apply(self: *Self, comptime T: type, comptime index: usize, value: *const T) InvariantError!void {
            switch (comptime rules[index].rule) {
                .past => {},
                .key, .live, .issued => switch (@typeInfo(T)) {
                    .@"enum" => try self.id(T, index, value.*),
                    .optional => |o| if (value.*) |inner| try self.id(o.child, index, inner),
                    .@"struct" => for (value.constSlice()) |item| try self.id(T.Item, index, item),
                    .void, .bool, .int, .@"union", .array => comptime noRuleFor(T, rules[index].path),
                    .type, .noreturn, .float, .pointer, .comptime_float, .comptime_int, .undefined, .null => comptime noRuleFor(T, rules[index].path),
                    .error_union, .error_set, .@"fn", .@"opaque", .frame, .@"anyframe", .vector => comptime noRuleFor(T, rules[index].path),
                    .enum_literal, .spirv => comptime noRuleFor(T, rules[index].path),
                },
            }
        }

        fn id(self: *Self, comptime Id: type, comptime index: usize, value: Id) InvariantError!void {
            const home = comptime homeOf(Id) orelse noRuleFor(Id, rules[index].path);
            const raw = ids.raw(value);
            if (raw == 0) return error.IdZero;
            switch (comptime rules[index].rule) {
                .past => {},
                .key => {
                    if (raw <= self.last_key[index]) return error.IdsOutOfOrder;
                    self.last_key[index] = raw;
                    try self.issued(home, raw);
                },
                .issued => try self.issued(home, raw),
                .live => {
                    const table = comptime home.table orelse noRuleFor(Id, rules[index].path);
                    if (state_mod.indexOf(&@field(self.root, table), value) == null) return error.RowMissing;
                },
            }
        }

        /// What a client shows has no counters: there, an id that is not 0 may have been handed
        /// out.
        fn issued(self: *const Self, comptime home: IdHome, raw: u64) InvariantError!void {
            if (comptime @hasField(Root, "next")) {
                if (comptime home.counter) |counter| {
                    if (raw >= @field(self.root.next, counter)) return error.IdNotIssued;
                }
            }
        }
    };
}

fn checkRows(comptime Root: type, comptime fields: Fields(Root), comptime rules: []const Rule, root: *const Root) InvariantError!void {
    var walker: Walker(Root, rules) = .{ .root = root };
    const info = @typeInfo(Root).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        switch (comptime @field(fields, name)) {
            .table => try walker.walk(F, name, &@field(root, name)),
            .scalar, .counters, .ring => {},
        }
    }
}

// ---------------------------------------------------------------------------------------------
// What the types cannot say
// ---------------------------------------------------------------------------------------------

fn hostsUnique(hosts: []const api.Host) InvariantError!void {
    for (hosts, 0..) |*host, i| {
        for (hosts[0..i]) |*earlier| {
            if (earlier.eql(host)) return error.HostNotUnique;
        }
    }
}

fn checkComputers(computers: []const api.ComputerRow) InvariantError!void {
    for (computers, 0..) |*c, i| {
        // A computer set up from nothing names no source, and a fork names the computer and the
        // checkpoint it was made from. Its source was made before it, so has an older id: no
        // computer descends from itself, through any number of forks.
        if ((c.parent_computer == null) != (c.parent_checkpoint == null)) return error.ParentCheckpointWrong;
        if (c.parent_computer) |source| {
            if (ids.raw(source) >= ids.raw(c.id)) return error.ParentCheckpointWrong;
        }
        for (computers[0..i]) |*earlier| {
            if (earlier.name.eql(&c.name)) return error.NameNotUnique;
        }
        try hostsUnique(c.hosts.constSlice());
    }
}

fn checkSecrets(secrets: []const api.SecretRow) InvariantError!void {
    for (secrets, 0..) |*s, i| {
        for (secrets[0..i]) |*earlier| {
            if (earlier.name.eql(&s.name)) return error.NameNotUnique;
        }
        try hostsUnique(s.hosts.constSlice());
    }
}

fn checkAttachments(attachments: []const api.AttachmentRow) InvariantError!void {
    for (attachments, 0..) |*a, i| {
        for (attachments[0..i]) |*earlier| {
            if (earlier.computer != a.computer) continue;
            if (earlier.secret == a.secret or earlier.env_var.eql(&a.env_var)) return error.AttachmentNotUnique;
        }
    }
}

fn checkPorts(ports: []const api.PortRow) InvariantError!void {
    const first: u32 = limits.host_port_first;
    for (ports, 0..) |*p, i| {
        // A callback's port is the one of its `redirect_uri`, on your Mac as in the computer;
        // any other is one the engine gave, from the first on.
        const given = p.host_port >= first and p.host_port < first + limits.ports;
        if (!given and p.host_port != p.guest_port) return error.HostPortOutOfRange;
        for (ports[0..i]) |*earlier| {
            if (earlier.host_port == p.host_port) return error.HostPortNotUnique;
            if (earlier.computer == p.computer and earlier.guest_port == p.guest_port) return error.GuestPortNotUnique;
        }
    }
}

fn checkFailedCheckpoints(state: *const State) InvariantError!void {
    const failed = state.failed_checkpoints.constSlice();
    for (failed, 0..) |checkpoint, i| {
        for (failed[0..i]) |earlier| {
            if (earlier == checkpoint) return error.IdListedTwice;
        }
    }
}

/// The state a computer is in while `op` holds it, when `op` is one that holds it and the
/// computer is one it can hold.
fn held(c: *const api.ComputerRow, op: *const Operation) bool {
    return switch (op.work) {
        .setup => c.parent_computer == null and c.parent_checkpoint == null and settingUp(c.state),
        // The fork names the computer and the checkpoint its making reads.
        .fork => |*w| settingUp(c.state) and c.parent_computer == w.source and c.parent_checkpoint == w.checkpoint,
        .control => |w| switch (moves.step(w.control, w.before)) {
            .moves => |m| c.state == m.during,
            .refused => false,
        },
        .restore => |w| restoring(c.state) and moves.observedAndSettled(w.before),
        .create_checkpoint => moves.observedAndSettled(c.state),
        .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => false,
        .open_link, .bind_callback, .open_port, .close_port => false,
    };
}

fn settingUp(state: api.ComputerState) bool {
    return switch (state) {
        .setting_up => true,
        .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .restoring, .not_observed => false,
    };
}

fn restoring(state: api.ComputerState) bool {
    return switch (state) {
        .restoring => true,
        .setting_up, .stopped, .starting, .running, .stopping, .pausing, .paused, .resuming, .dropping, .not_observed => false,
    };
}

/// Each computer and the operation that holds it name each other, and a computer no operation
/// holds is in a state it stays in.
fn checkHolds(state: *const State) InvariantError!void {
    for (state.computers.constSlice()) |*c| {
        var holder: ?*const Operation = null;
        for (state.operations.constSlice()) |*op| {
            const computer = op.holds() orelse continue;
            if (computer != c.id) continue;
            if (holder != null) return error.ComputerHeldWrongly;
            holder = op;
        }
        const op = holder orelse {
            if (c.op != null or !moves.settled(c.state)) return error.ComputerHeldWrongly;
            continue;
        };
        const named = c.op orelse return error.ComputerHeldWrongly;
        if (named != op.id or !held(c, op)) return error.ComputerHeldWrongly;
    }
}

/// The computers an operation works on, the one it reads to make a fork included.
fn computersOf(touch: Touch) [2]?ids.ComputerId {
    return switch (touch) {
        .computer, .network_mode, .restore, .link => |id| .{ id, null },
        .fork => |f| .{ f.fork, f.source },
        .host => |h| .{ h.computer, null },
        .attach => |a| .{ a.computer, null },
        .detach => |d| .{ d.computer, null },
        .checkpoint_being_made => |c| .{ c.computer, null },
        .port => |p| .{ p.computer, null },
        .secret => .{ null, null },
    };
}

/// Whether an attachment under way, of `secret` to `computer`, as `env_var` when it attaches,
/// races with what `other` works on.
fn attachmentRaces(other: Touch, secret: ids.SecretId, computer: ids.ComputerId, env_var: ?*const api.EnvVar) bool {
    switch (other) {
        .attach => |a| {
            if (a.secret == secret and a.computer == computer) return true;
            const name = env_var orelse return false;
            return a.computer == computer and a.env_var.eql(name);
        },
        .detach => |d| return d.secret == secret and d.computer == computer,
        .secret => |id| return id == secret,
        .computer, .fork, .network_mode, .host, .checkpoint_being_made, .restore, .link, .port => return false,
    }
}

/// Whether two operations under way work on the same host, attachment, secret, mode,
/// checkpoint or port. Two that hold the same computer are told by `checkHolds`.
fn races(a: Touch, b: Touch) bool {
    switch (a) {
        .host => |x| switch (b) {
            .host => |y| return x.computer == y.computer and x.host.eql(y.host),
            .computer, .fork, .network_mode, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port => return false,
        },
        .network_mode => |x| switch (b) {
            .network_mode => |y| return x == y,
            .computer, .fork, .host, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port => return false,
        },
        .attach => |x| return attachmentRaces(b, x.secret, x.computer, x.env_var),
        .detach => |x| return attachmentRaces(b, x.secret, x.computer, null),
        .secret => |x| switch (b) {
            .secret => |y| return x == y,
            .attach => |y| return y.secret == x,
            .detach => |y| return y.secret == x,
            .computer, .fork, .network_mode, .host, .checkpoint_being_made, .restore, .link, .port => return false,
        },
        .checkpoint_being_made => |x| switch (b) {
            .checkpoint_being_made => |y| return x.checkpoint == y.checkpoint,
            .computer, .fork, .network_mode, .host, .attach, .detach, .secret, .restore, .link, .port => return false,
        },
        .port => |x| switch (b) {
            .port => |y| return x.port == y.port,
            .computer, .fork, .network_mode, .host, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link => return false,
        },
        .computer, .fork, .restore, .link => return false,
    }
}

fn computerOf(state: *const State, id: ids.ComputerId) InvariantError!*const api.ComputerRow {
    const index = state_mod.indexOf(&state.computers, id) orelse return error.RowMissing;
    return &state.computers.items[index];
}

fn hostListed(c: *const api.ComputerRow, host: *const api.Host) bool {
    for (c.hosts.constSlice()) |*h| {
        if (h.eql(host)) return true;
    }
    return false;
}

/// Fails when `checkpoint` failed, or another operation under way is still making it: such a
/// checkpoint is never restored or forked.
fn checkpointUsable(state: *const State, checkpoint: ids.CheckpointId) InvariantError!void {
    for (state.failed_checkpoints.constSlice()) |failed| {
        if (failed == checkpoint) return error.CheckpointUnusable;
    }
    for (state.operations.constSlice()) |*op| {
        if (op.making()) |made| {
            if (made == checkpoint) return error.CheckpointUnusable;
        }
    }
}

/// No operation works on a computer being made or dropped but the one that makes or drops it,
/// no two work on the same thing, and each can still do what it was started to do.
fn checkOperations(state: *const State) InvariantError!void {
    const operations = state.operations.constSlice();
    var attaches: usize = 0;
    for (operations, 0..) |*op, i| {
        if (ids.raw(op.effect) == 0) return error.IdZero;
        for (operations[0..i]) |*earlier| {
            if (earlier.effect == op.effect) return error.IdListedTwice;
        }
        const touch = state_mod.touches(&op.work);
        const holds = op.holds();
        for (computersOf(touch)) |maybe| {
            const id = maybe orelse continue;
            if (holds) |own| {
                if (own == id) continue;
            }
            if (moves.beingMadeOrDropped((try computerOf(state, id)).state)) return error.OperationRacesSetupOrDrop;
        }
        for (operations[0..i]) |*earlier| {
            if (races(touch, state_mod.touches(&earlier.work))) return error.OperationsRace;
        }
        switch (op.work) {
            .allow_host => |*w| {
                const c = try computerOf(state, w.change.computer);
                if (hostListed(c, &w.change.host)) return error.OperationCannotFinish;
                // Every host being allowed has its room.
                var allows: usize = 0;
                for (operations) |*other| {
                    switch (state_mod.touches(&other.work)) {
                        .host => |h| if (h.allows and h.computer == w.change.computer) {
                            allows += 1;
                        },
                        .computer, .fork, .network_mode, .attach, .detach, .secret, .checkpoint_being_made, .restore, .link, .port => {},
                    }
                }
                if (c.hosts.len + allows > limits.allowed_hosts_per_computer) return error.OperationCannotFinish;
            },
            // A narrowing is in force from its call on: the host and the attachment are gone.
            .revoke_host => |*w| if (hostListed(try computerOf(state, w.change.computer), &w.change.host)) return error.OperationCannotFinish,
            .attach_secret => |*w| {
                attaches += 1;
                for (state.attachments.constSlice()) |*row| {
                    if (row.computer != w.change.computer) continue;
                    if (row.secret == w.change.secret or row.env_var.eql(&w.change.env_var)) return error.OperationCannotFinish;
                }
            },
            .detach_secret => |w| if (state_mod.indexOfAttachment(state, w.change.secret, w.change.computer) != null) return error.OperationCannotFinish,
            .restore => |w| try checkpointUsable(state, w.checkpoint),
            .fork => |*w| try checkpointUsable(state, w.checkpoint),
            .setup, .control, .set_mode, .delete_secret, .create_checkpoint => {},
            .open_link, .bind_callback, .open_port, .close_port => {},
        }
    }
    // Every attachment under way has its room.
    if (state.attachments.len + attaches > limits.secret_attachments) return error.OperationCannotFinish;
}

/// Whether an operation that opens a port names it as its row has it.
fn opens(o: *const effects.OpenPort, p: *const api.PortRow) bool {
    return o.computer == p.computer and o.guest_port == p.guest_port and o.host_port == p.host_port and o.kind == p.kind;
}

/// A port is opening while an operation opens it, closing while one closes it, and open
/// otherwise, and the operation on it names the port as it is.
fn checkPortStates(state: *const State) InvariantError!void {
    for (state.ports.constSlice()) |*p| {
        var opening: usize = 0;
        var closing: usize = 0;
        for (state.operations.constSlice()) |*op| {
            switch (op.work) {
                .bind_callback => |*w| if (w.port.port == p.id) {
                    if (!opens(&w.port, p)) return error.PortStateMismatch;
                    opening += 1;
                },
                .open_port => |*w| if (w.port.port == p.id) {
                    if (!opens(&w.port, p)) return error.PortStateMismatch;
                    opening += 1;
                },
                .close_port => |w| if (w.port == p.id) {
                    if (w.computer != p.computer) return error.PortStateMismatch;
                    closing += 1;
                },
                .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host => {},
                .attach_secret, .detach_secret, .delete_secret, .create_checkpoint, .open_link => {},
            }
        }
        const as_it_is = switch (p.state) {
            .opening => opening == 1 and closing == 0,
            .open => opening == 0 and closing == 0,
            .closing => opening == 0 and closing == 1,
        };
        if (!as_it_is) return error.PortStateMismatch;
    }
}

/// The policy numbers and helper generations only an accepted call hands out: no helper
/// confirmed a policy past the last one asked for, and no operation names one not handed out.
fn checkEpochs(state: *const State) InvariantError!void {
    for (state.computers.constSlice()) |*c| {
        if (c.acked_epoch > c.policy_epoch) return error.EpochAhead;
    }
    for (state.operations.constSlice()) |*op| {
        const computer, const epoch = switch (op.work) {
            .set_mode => |w| .{ w.change.computer, w.epoch },
            .allow_host, .revoke_host => |*w| .{ w.change.computer, w.epoch },
            .attach_secret => |*w| .{ w.change.computer, w.epoch },
            .detach_secret => |w| .{ w.change.computer, w.epoch },
            .control => |w| {
                if (w.helper_gen > (try computerOf(state, w.computer)).helper_gen) return error.EpochAhead;
                continue;
            },
            .setup, .fork, .restore, .delete_secret, .create_checkpoint => continue,
            .open_link, .bind_callback, .open_port, .close_port => continue,
        };
        const c = try computerOf(state, computer);
        if (epoch == 0 or epoch > c.policy_epoch) return error.EpochAhead;
    }
}

/// What a computer's run holds for programs inside it ends with the run: a pending link and an
/// open port belong to a computer that listens, a pending link to one that is not closed, and
/// none holds more than its share (`NoListenerAfterStop`).
fn checkRuns(state: *const State) InvariantError!void {
    for (state.links.constSlice()) |*link| {
        const c = try computerOf(state, link.computer);
        if (!moves.listens(c.state)) return error.RunOutlived;
        switch (c.network_mode) {
            .closed => return error.RunOutlived,
            .open, .limited => {},
        }
    }
    for (state.ports.constSlice()) |*p| {
        switch (p.state) {
            .open => if (!moves.listens((try computerOf(state, p.computer)).state)) return error.RunOutlived,
            // An operation under way opens or closes it, and closes it once it ends.
            .opening, .closing => {},
        }
    }
    for (state.computers.constSlice()) |*c| {
        var links: usize = 0;
        for (state.links.constSlice()) |*link| {
            if (link.computer == c.id) links += 1;
        }
        var ports: usize = 0;
        for (state.ports.constSlice()) |*p| {
            if (p.computer == c.id) ports += 1;
        }
        if (links > limits.links_per_computer or ports > limits.ports_per_computer) return error.RunOutlived;
    }
}

/// One mark per computer, in order; its policy numbers ones handed out, and an exit kept only
/// for a computer an operation holds.
fn checkMarks(state: *const State) InvariantError!void {
    if (state.computer_marks.len != state.computers.len) return error.MarkMismatch;
    for (state.computers.constSlice(), state.computer_marks.constSlice()) |*c, *m| {
        if (c.id != m.id) return error.MarkMismatch;
        if (m.done_max > c.policy_epoch) return error.EpochAhead;
        if (m.whole > c.policy_epoch) return error.EpochAhead;
        // No helper generation is ahead of the last one given out.
        if (c.helper_gen > m.last_helper_gen) return error.EpochAhead;
        for (m.failed.constSlice(), 0..) |f, i| {
            if (f <= m.whole or f > c.policy_epoch) return error.EpochAhead;
            if (i > 0 and m.failed.items[i - 1] >= f) return error.EpochAhead;
        }
        if (m.failed_beyond) |b| {
            if (b.low <= m.whole or b.low > b.high or b.high > c.policy_epoch) return error.EpochAhead;
            if (m.failed.len > 0 and b.low <= m.failed.items[m.failed.len - 1]) return error.EpochAhead;
        }
        if (m.helper_exited and c.op == null) return error.ComputerHeldWrongly;
    }
}

/// Whether `computer` runs no helper and none is starting: stopped, being made or dropped.
fn holdsNothing(state: *const State, computer: ids.ComputerId) bool {
    const i = state_mod.indexOf(&state.computers, computer) orelse return true;
    return switch (state.computers.items[i].state) {
        // A restore launches its helper with the secrets once its swap is done.
        .stopped, .setting_up, .dropping, .restoring => true,
        .starting, .running, .stopping, .pausing, .paused, .resuming, .not_observed => false,
    };
}

fn holderListed(state: *const State, secret: ids.SecretId, computer: ids.ComputerId) bool {
    for (state.holders.constSlice()) |*h| {
        if (h.secret == secret and h.computer == computer) return true;
    }
    return false;
}

/// Every computer a secret is attached to, or being attached to, holds it.
fn checkHolders(state: *const State) InvariantError!void {
    const holders = state.holders.constSlice();
    for (holders, 0..) |*h, i| {
        for (holders[0..i]) |*earlier| {
            if (earlier.secret == h.secret and earlier.computer == h.computer) return error.HolderMissing;
        }
    }
    // A computer that is stopped holds no value: its next start hands them out again.
    for (state.attachments.constSlice()) |*a| {
        if (holdsNothing(state, a.computer)) continue;
        if (!holderListed(state, a.secret, a.computer)) return error.HolderMissing;
    }
    for (state.operations.constSlice()) |*op| switch (op.work) {
        .attach_secret => |*w| if (!holdsNothing(state, w.change.computer) and !holderListed(state, w.change.secret, w.change.computer)) return error.HolderMissing,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .detach_secret => {},
        .delete_secret, .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => {},
    };
}

fn checkDigests(state: *const State) InvariantError!void {
    if (state.secret_digests.len != state.secrets.len) return error.DigestMismatch;
    for (state.secrets.constSlice(), state.secret_digests.constSlice()) |*secret, *d| {
        if (secret.id != d.id) return error.DigestMismatch;
    }
}

fn checkClocks(state: *const State) InvariantError!void {
    for (state.links.constSlice()) |*link| {
        if (link.requested_awake_ns > state.awake_ns) return error.FromTheFuture;
    }
    for (state.sessions.constSlice()) |*session| {
        if (session.last_input > state.last_input) return error.FromTheFuture;
    }
}

fn checkRing(ring: *const events.Ring) InvariantError!void {
    if (ring.last > events.seq_max) return error.RingDamaged;
    if (ring.last == 0) return;
    var seq = ring.oldest();
    while (seq <= ring.last) : (seq += 1) {
        if (ids.raw(ring.slots[checked.ringSlot(seq, events.capacity)].seq) != seq) return error.RingDamaged;
    }
    // A state is taken between two inputs: its last event ends one.
    if (!ring.slots[checked.ringSlot(ring.last, events.capacity)].ends_input) return error.RingDamaged;
}

/// Fails unless everything that holds of a state between two inputs holds of `state`.
pub fn checkState(state: *const State) InvariantError!void {
    // A counter at 0 would hand out the id that names nothing.
    inline for (@typeInfo(state_mod.Counters).@"struct".field_names) |counter| {
        if (@field(state.next, counter) == 0) return error.IdZero;
    }
    try checkRows(State, state_fields, &state_rules, state);
    try checkComputers(state.computers.constSlice());
    try checkSecrets(state.secrets.constSlice());
    try checkAttachments(state.attachments.constSlice());
    try checkPorts(state.ports.constSlice());
    try checkFailedCheckpoints(state);
    try checkHolds(state);
    try checkOperations(state);
    try checkPortStates(state);
    try checkEpochs(state);
    try checkRuns(state);
    try checkDigests(state);
    try checkMarks(state);
    try checkHolders(state);
    try checkClocks(state);
    try checkRing(&state.ring);
}

/// Whether everything that holds of a state between two inputs holds of `state`.
pub fn stateHolds(state: *const State) bool {
    return passed(checkState(state));
}

/// Whether everything that holds of a state a client shows holds of `view`.
pub fn projectionHolds(view: *const Projection) bool {
    return passed(checkProjection(view));
}

/// Whether a check passed, whatever its failure: for a caller that only asks whether a state
/// holds.
fn passed(result: InvariantError!void) bool {
    result catch |err| switch (err) {
        error.IdZero, error.IdsOutOfOrder, error.IdNotIssued, error.IdListedTwice, error.RowMissing => return false,
        error.NameNotUnique, error.HostNotUnique, error.AttachmentNotUnique => return false,
        error.HostPortNotUnique, error.HostPortOutOfRange, error.GuestPortNotUnique => return false,
        error.ComputerHeldWrongly, error.OperationRacesSetupOrDrop, error.OperationsRace, error.OperationCannotFinish => return false,
        error.PortStateMismatch, error.RingDamaged, error.FromTheFuture, error.WentBackwards => return false,
        error.ParentCheckpointWrong, error.CheckpointUnusable => return false,
        error.EpochAhead, error.RunOutlived, error.DigestMismatch, error.MarkMismatch, error.HolderMissing => return false,
    };
    return true;
}

/// The state of a computer while an operation of `kind` holds it, as a client can tell.
fn shownHeld(c: *const api.ComputerRow, kind: api.OperationKind) bool {
    const during: api.ComputerState = switch (kind) {
        .setup => if (c.parent_computer == null and c.parent_checkpoint == null) .setting_up else return false,
        .fork => if (c.parent_computer != null and c.parent_checkpoint != null) .setting_up else return false,
        .start => .starting,
        .stop => .stopping,
        .pause => .pausing,
        .@"resume" => .resuming,
        .drop => .dropping,
        .restore_checkpoint => .restoring,
        .create_checkpoint => return moves.observedAndSettled(c.state),
        .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => return false,
        .open_link, .open_port, .close_port => return false,
    };
    return c.state == during;
}

/// Fails unless everything that holds of a state a client shows holds of `view`. A client is
/// told less than the engine knows: of an operation, only its kind and its computer.
pub fn checkProjection(view: *const Projection) InvariantError!void {
    try checkRows(Projection, projection_fields, &projection_rules, view);
    try checkComputers(view.computers.constSlice());
    try checkSecrets(view.secrets.constSlice());
    try checkAttachments(view.attachments.constSlice());
    try checkPorts(view.ports.constSlice());
    for (view.computers.constSlice()) |*c| {
        var holder: ?*const api.OperationRow = null;
        for (view.operations.constSlice()) |*op| {
            const computer = op.computer orelse continue;
            if (computer != c.id) continue;
            if (!state_mod.holdsComputer(op.kind)) {
                if (moves.beingMadeOrDropped(c.state)) return error.OperationRacesSetupOrDrop;
                continue;
            }
            if (holder != null) return error.ComputerHeldWrongly;
            holder = op;
        }
        const op = holder orelse {
            if (c.op != null or !moves.settled(c.state)) return error.ComputerHeldWrongly;
            continue;
        };
        const named = c.op orelse return error.ComputerHeldWrongly;
        if (named != op.id or !shownHeld(c, op.kind)) return error.ComputerHeldWrongly;
    }
}

/// Where a state stands in its history: what only ever grows.
pub const Marks = struct {
    history: ids.HistoryId,
    last_input: u64,
    awake_ns: u64,
    last_event: u64,
    next: state_mod.Counters,
};

pub fn marksOf(state: *const State) Marks {
    return .{
        .history = state.history,
        .last_input = state.last_input,
        .awake_ns = state.awake_ns,
        .last_event = state.ring.last,
        .next = state.next,
    };
}

/// Fails unless `after` is the state `before` was taken of, or a later one of its history: no
/// counter, clock or number went back. A state of another history starts over, and passes.
pub fn checkFollows(before: *const Marks, after: *const State) InvariantError!void {
    const now = marksOf(after);
    if (now.history != before.history) return;
    if (now.last_input < before.last_input or now.awake_ns < before.awake_ns or now.last_event < before.last_event) {
        return error.WentBackwards;
    }
    inline for (@typeInfo(state_mod.Counters).@"struct".field_names) |counter| {
        if (@field(now.next, counter) < @field(before.next, counter)) return error.WentBackwards;
    }
}

// ---------------------------------------------------------------------------------------------
// Planted violations
// ---------------------------------------------------------------------------------------------

/// A violation planted on purpose in the state `fixture` builds, to show the checks catch it.
/// None exists in the engine: they are made by `plant`, which only tests call.
pub const Planted = enum {
    id_zero,
    two_rows_with_one_id,
    id_past_its_counter,
    checkpoint_failed_twice,
    attachment_of_no_computer,
    attachment_of_no_secret,
    port_of_no_computer,
    link_of_no_computer,
    /// What a port opened on a computer whose setup then failed left behind.
    operation_on_no_port,
    operation_on_no_computer,
    computer_held_by_no_operation,
    two_secrets_with_one_name,
    two_computers_with_one_name,
    host_allowed_twice,
    two_secrets_under_one_variable,
    two_ports_on_one_host_port,
    host_port_not_given,
    two_ports_on_one_guest_port,
    held_computer_names_no_operation,
    computer_between_states_with_no_operation,
    operation_on_a_computer_being_dropped,
    two_operations_on_one_host,
    host_already_allowed,
    port_open_while_being_opened,
    ring_ends_inside_an_input,
    link_from_the_future,
    counter_went_back,
    fork_with_no_parent,
    setup_with_a_parent,
    fork_of_itself,
    fork_of_a_computer_never_made,
    two_forks_of_each_other,
    fork_made_from_another_source,
    fork_made_from_another_checkpoint,
    restore_of_a_failed_checkpoint,
    restore_of_a_checkpoint_being_made,
    acked_past_the_policy,
    operation_of_a_policy_not_asked,
    link_of_a_stopped_computer,
    port_open_on_a_stopped_computer,
    link_of_a_closed_computer,
    secret_without_its_digest,
    computer_without_its_mark,
    attachment_with_no_holder,
    exit_kept_of_a_computer_not_held,
    restore_of_its_own_save_being_taken,
    two_operations_with_one_effect,
};

/// The failure each planted violation is caught as.
pub fn caughtAs(fault: Planted) InvariantError {
    return switch (fault) {
        .id_zero => error.IdZero,
        .two_rows_with_one_id => error.IdsOutOfOrder,
        .id_past_its_counter, .fork_of_a_computer_never_made => error.IdNotIssued,
        .checkpoint_failed_twice, .two_operations_with_one_effect => error.IdListedTwice,
        .attachment_of_no_computer, .attachment_of_no_secret, .port_of_no_computer, .link_of_no_computer => error.RowMissing,
        .operation_on_no_port, .operation_on_no_computer, .computer_held_by_no_operation => error.RowMissing,
        .two_secrets_with_one_name, .two_computers_with_one_name => error.NameNotUnique,
        .host_allowed_twice => error.HostNotUnique,
        .two_secrets_under_one_variable => error.AttachmentNotUnique,
        .two_ports_on_one_host_port => error.HostPortNotUnique,
        .host_port_not_given => error.HostPortOutOfRange,
        .two_ports_on_one_guest_port => error.GuestPortNotUnique,
        .held_computer_names_no_operation, .computer_between_states_with_no_operation => error.ComputerHeldWrongly,
        .operation_on_a_computer_being_dropped => error.OperationRacesSetupOrDrop,
        .two_operations_on_one_host => error.OperationsRace,
        .host_already_allowed => error.OperationCannotFinish,
        .port_open_while_being_opened => error.PortStateMismatch,
        .ring_ends_inside_an_input => error.RingDamaged,
        .link_from_the_future => error.FromTheFuture,
        .counter_went_back => error.WentBackwards,
        .fork_with_no_parent, .setup_with_a_parent, .fork_of_itself, .two_forks_of_each_other => error.ParentCheckpointWrong,
        .fork_made_from_another_source, .fork_made_from_another_checkpoint => error.ComputerHeldWrongly,
        .restore_of_a_failed_checkpoint, .restore_of_a_checkpoint_being_made, .restore_of_its_own_save_being_taken => error.CheckpointUnusable,
        .acked_past_the_policy, .operation_of_a_policy_not_asked => error.EpochAhead,
        .link_of_a_stopped_computer, .port_open_on_a_stopped_computer, .link_of_a_closed_computer => error.RunOutlived,
        .secret_without_its_digest => error.DigestMismatch,
        .computer_without_its_mark => error.MarkMismatch,
        .attachment_with_no_holder => error.HolderMissing,
        .exit_kept_of_a_computer_not_held => error.ComputerHeldWrongly,
    };
}

fn fixtureText(comptime T: type, comptime text: []const u8) T {
    var out: T = .{};
    @memcpy(out.bytes[0..text.len], text);
    out.len = text.len;
    return out;
}

fn fixtureHosts(comptime List: type, comptime hosts: []const []const u8) List {
    var out: List = .{};
    inline for (hosts) |host| out.appendAssumeCapacity(fixtureText(api.Host, host));
    return out;
}

fn fixtureEvent(ring: *events.Ring, seq: u64, session: u64) void {
    ring.slots[checked.ringSlot(seq, events.capacity)] = .{
        .seq = ids.make(ids.EventSeq, seq),
        .ends_input = true,
        .event = .{ .session_registered = .{ .session = ids.make(ids.SessionId, session) } },
    };
    ring.last = seq;
}

/// Builds, in place, a state that holds every kind of row and of which every invariant holds:
/// a running computer set up from nothing, a fork of it being started and a stopped one, two
/// secrets, one attached, a link, a port open and one being opened, and four operations under way.
pub fn fixture(state: *State) void {
    const base = ids.make(ids.ComputerId, 1);
    const starting = ids.make(ids.ComputerId, 2);
    const stopped = ids.make(ids.ComputerId, 3);
    const github = ids.make(ids.SecretId, 1);
    const npm = ids.make(ids.SecretId, 2);
    const first_checkpoint = ids.make(ids.CheckpointId, 1);
    const opening: effects.OpenPort = .{
        .port = ids.make(ids.PortId, 2),
        .computer = base,
        .guest_port = 3000,
        .host_port = limits.host_port_first + 1,
        .kind = .oneshot_callback,
    };

    state.init(ids.make(ids.HistoryId, 1));
    state.last_input = 20;
    state.awake_ns = 1000;
    state.next = .{ .session = 3, .computer = 4, .secret = 3, .link = 2, .port = 3, .operation = 5, .effect = 5, .checkpoint = 5 };

    state.sessions.appendAssumeCapacity(.{
        .id = ids.make(ids.SessionId, 1),
        .last = .{ .number = 1, .content_hash = @splat(0), .reply = .{ .refused = .invalid_state } },
        .last_input = 5,
    });
    state.sessions.appendAssumeCapacity(.{ .id = ids.make(ids.SessionId, 2), .last = null, .last_input = 7 });

    state.computers.appendAssumeCapacity(.{
        .id = base,
        .name = fixtureText(api.ComputerName, "main"),
        .state = .running,
        .network_mode = .limited,
        .last_checkpoint = first_checkpoint,
        .parent_computer = null,
        .parent_checkpoint = null,
        .op = null,
        .hosts = fixtureHosts(@FieldType(api.ComputerRow, "hosts"), &.{"pypi.org"}),
        .helper_gen = 1,
        .policy_epoch = 3,
        .acked_epoch = 2,
    });
    state.computers.appendAssumeCapacity(.{
        .id = starting,
        .name = fixtureText(api.ComputerName, "fork"),
        .state = .starting,
        .network_mode = .limited,
        .last_checkpoint = null,
        .parent_computer = base,
        .parent_checkpoint = first_checkpoint,
        .op = ids.make(ids.OperationId, 1),
        .hosts = .{},
        .helper_gen = 1,
        .policy_epoch = 0,
        .acked_epoch = 0,
    });
    state.computers.appendAssumeCapacity(.{
        .id = stopped,
        .name = fixtureText(api.ComputerName, "other"),
        .state = .stopped,
        .network_mode = .closed,
        .last_checkpoint = null,
        .parent_computer = base,
        .parent_checkpoint = first_checkpoint,
        .op = null,
        .hosts = .{},
        .helper_gen = 0,
        .policy_epoch = 1,
        .acked_epoch = 0,
    });

    state.secrets.appendAssumeCapacity(.{
        .id = github,
        .name = fixtureText(api.SecretName, "github"),
        .hosts = fixtureHosts(api.SecretHosts, &.{"api.github.com"}),
    });
    state.secrets.appendAssumeCapacity(.{
        .id = npm,
        .name = fixtureText(api.SecretName, "npm"),
        .hosts = fixtureHosts(api.SecretHosts, &.{"registry.npmjs.org"}),
    });
    state.secret_digests.appendAssumeCapacity(.{ .id = github, .value_digest = @splat(1) });
    state.secret_digests.appendAssumeCapacity(.{ .id = npm, .value_digest = @splat(2) });
    state.attachments.appendAssumeCapacity(.{ .secret = github, .computer = base, .env_var = fixtureText(api.EnvVar, "GITHUB_TOKEN") });

    state.links.appendAssumeCapacity(.{
        .id = ids.make(ids.LinkId, 1),
        .computer = base,
        .url = fixtureText(api.Url, "https://example.com/auth"),
        .callback_port = null,
        .requested_awake_ns = 500,
    });

    state.ports.appendAssumeCapacity(.{
        .id = ids.make(ids.PortId, 1),
        .computer = base,
        .guest_port = 8080,
        .host_port = limits.host_port_first,
        .kind = .oneshot_callback,
        .state = .open,
        .expires_awake_ns = 5000,
    });
    state.ports.appendAssumeCapacity(.{
        .id = opening.port,
        .computer = opening.computer,
        .guest_port = opening.guest_port,
        .host_port = opening.host_port,
        .kind = opening.kind,
        .state = .opening,
        .expires_awake_ns = 5000,
    });

    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 1),
        .effect = ids.make(ids.EffectId, 1),
        .work = .{ .control = .{ .control = .start, .computer = starting, .before = .stopped, .helper_gen = 1, .policy_epoch = 0, .save = null } },
    });
    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 2),
        .effect = ids.make(ids.EffectId, 2),
        .work = .{ .open_port = .{ .port = opening, .port_finished = false, .helper_gen = 1 } },
    });
    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 3),
        .effect = ids.make(ids.EffectId, 3),
        .work = .{ .allow_host = .{ .change = .{ .computer = base, .host = fixtureText(api.Host, "crates.io") }, .epoch = 3 } },
    });
    state.operations.appendAssumeCapacity(.{
        .id = ids.make(ids.OperationId, 4),
        .effect = ids.make(ids.EffectId, 4),
        .work = .{ .attach_secret = .{ .change = .{ .secret = npm, .computer = stopped, .env_var = fixtureText(api.EnvVar, "NPM_TOKEN") }, .epoch = 1 } },
    });

    state.failed_checkpoints.appendAssumeCapacity(ids.make(ids.CheckpointId, 2));
    for ([_]ids.ComputerId{ base, starting, stopped }) |id| {
        var mark: state_mod.ComputerMark = .init(id);
        for (state.computers.constSlice()) |*c| {
            if (c.id == id) mark.last_helper_gen = c.helper_gen;
        }
        state.computer_marks.appendAssumeCapacity(mark);
    }
    // The secret attached to the base computer, and the one being attached to the stopped one.
    state.holders.appendAssumeCapacity(.{ .secret = github, .computer = base });
    state.holders.appendAssumeCapacity(.{ .secret = npm, .computer = stopped });
    fixtureEvent(&state.ring, 1, 1);
    fixtureEvent(&state.ring, 2, 2);
}

/// Puts `fork` back to being made, by `op`, which reads `source` at `checkpoint`.
fn makeForkFrom(fork: *api.ComputerRow, op: *Operation, source: ids.ComputerId, checkpoint: ids.CheckpointId) void {
    fork.state = .setting_up;
    op.work = .{ .fork = .{ .source = source, .checkpoint = checkpoint, .fork = fork.id, .name = fork.name } };
}

/// Plants `fault` in a state `fixture` built.
pub fn plant(state: *State, fault: Planted) void {
    const nowhere = ids.make(ids.ComputerId, 99);
    const computers = state.computers.slice();
    const ports = state.ports.slice();
    const operations = state.operations.slice();
    switch (fault) {
        .id_zero => state.secrets.items[0].id = ids.make(ids.SecretId, 0),
        .two_rows_with_one_id => computers[2].id = computers[1].id,
        .id_past_its_counter => state.next.port = 2,
        .checkpoint_failed_twice => state.failed_checkpoints.appendAssumeCapacity(state.failed_checkpoints.items[0]),
        .attachment_of_no_computer => state.attachments.items[0].computer = nowhere,
        .attachment_of_no_secret => state.attachments.items[0].secret = ids.make(ids.SecretId, 99),
        .port_of_no_computer => ports[0].computer = nowhere,
        .link_of_no_computer => state.links.items[0].computer = nowhere,
        .operation_on_no_port => state.ports.len = 1,
        .operation_on_no_computer => operations[2].work.allow_host.change.computer = nowhere,
        .computer_held_by_no_operation => computers[2].op = ids.make(ids.OperationId, 99),
        .two_secrets_with_one_name => state.secrets.items[1].name = state.secrets.items[0].name,
        .two_computers_with_one_name => computers[2].name = computers[1].name,
        .host_allowed_twice => computers[0].hosts.appendAssumeCapacity(computers[0].hosts.items[0]),
        .two_secrets_under_one_variable => state.attachments.appendAssumeCapacity(.{
            .secret = state.secrets.items[1].id,
            .computer = computers[0].id,
            .env_var = state.attachments.items[0].env_var,
        }),
        .two_ports_on_one_host_port => ports[1].host_port = ports[0].host_port,
        .host_port_not_given => ports[0].host_port = 80,
        .two_ports_on_one_guest_port => ports[1].guest_port = ports[0].guest_port,
        .held_computer_names_no_operation => computers[1].op = null,
        .computer_between_states_with_no_operation => computers[2].state = .stopping,
        .operation_on_a_computer_being_dropped => {
            // The fork is being dropped, by the operation that holds it, while a secret is
            // still being attached to it.
            computers[1].state = .dropping;
            operations[0].work.control.control = .drop;
            operations[3].work.attach_secret.change.computer = computers[1].id;
            operations[3].work.attach_secret.epoch = 0;
            computers[1].policy_epoch = 0;
        },
        .two_operations_on_one_host => {
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = operations[2].work,
            });
            state.next.operation = 6;
            state.next.effect = 6;
        },
        .host_already_allowed => computers[0].hosts.appendAssumeCapacity(operations[2].work.allow_host.change.host),
        .port_open_while_being_opened => ports[1].state = .open,
        .ring_ends_inside_an_input => state.ring.slots[checked.ringSlot(state.ring.last, events.capacity)].ends_input = false,
        .link_from_the_future => state.links.items[0].requested_awake_ns = state.awake_ns + 1,
        .counter_went_back => state.next.checkpoint -= 1,
        .fork_with_no_parent => computers[2].parent_checkpoint = null,
        .setup_with_a_parent => computers[0].parent_checkpoint = computers[1].parent_checkpoint,
        .fork_of_itself => computers[2].parent_computer = computers[2].id,
        .fork_of_a_computer_never_made => computers[2].parent_computer = nowhere,
        .two_forks_of_each_other => {
            computers[1].parent_computer = computers[2].id;
            computers[2].parent_computer = computers[1].id;
        },
        // The fork being started is being made instead, by an operation that reads another
        // computer, or another checkpoint, than the ones its row names.
        .fork_made_from_another_source => makeForkFrom(&computers[1], &operations[0], computers[2].id, checked.present(computers[1].parent_checkpoint)),
        .fork_made_from_another_checkpoint => makeForkFrom(&computers[1], &operations[0], checked.present(computers[1].parent_computer), ids.make(ids.CheckpointId, 3)),
        .restore_of_a_failed_checkpoint => {
            // The fork being started is being restored instead, to the checkpoint that failed.
            computers[1].state = .restoring;
            operations[0].work = .{ .restore = .{ .computer = computers[1].id, .checkpoint = state.failed_checkpoints.items[0], .before = .stopped, .save = .{ .checkpoint = ids.make(ids.CheckpointId, 4), .taken = true }, .helper_gen = 1 } };
        },
        .restore_of_a_checkpoint_being_made => {
            // The base computer is taking checkpoint 4, and the fork being started is being restored to it.
            const making = ids.make(ids.CheckpointId, 4);
            state.operations.appendAssumeCapacity(.{
                .id = ids.make(ids.OperationId, 5),
                .effect = ids.make(ids.EffectId, 5),
                .work = .{ .create_checkpoint = .{ .computer = computers[0].id, .checkpoint = making, .label = null, .trigger = .asked } },
            });
            state.next.operation = 6;
            state.next.effect = 6;
            computers[0].op = ids.make(ids.OperationId, 5);
            computers[1].state = .restoring;
            operations[0].work = .{ .restore = .{ .computer = computers[1].id, .checkpoint = making, .before = .stopped, .save = .{ .checkpoint = ids.make(ids.CheckpointId, 3), .taken = true }, .helper_gen = 1 } };
        },
        .restore_of_its_own_save_being_taken => {
            // The fork being started is being restored instead, to the save it is still taking.
            const save = ids.make(ids.CheckpointId, 4);
            computers[1].state = .restoring;
            operations[0].work = .{ .restore = .{ .computer = computers[1].id, .checkpoint = save, .before = .stopped, .save = .{ .checkpoint = save, .taken = false }, .helper_gen = 1 } };
        },
        .acked_past_the_policy => computers[0].acked_epoch = computers[0].policy_epoch + 1,
        .operation_of_a_policy_not_asked => operations[2].work.allow_host.epoch = computers[0].policy_epoch + 1,
        .link_of_a_stopped_computer => state.links.items[0].computer = computers[2].id,
        .port_open_on_a_stopped_computer => ports[0].computer = computers[2].id,
        .link_of_a_closed_computer => computers[0].network_mode = .closed,
        .secret_without_its_digest => state.secret_digests.len = 1,
        .computer_without_its_mark => state.computer_marks.len = 2,
        .attachment_with_no_holder => state.holders.orderedRemove(0),
        .exit_kept_of_a_computer_not_held => state.computer_marks.items[0].helper_exited = true,
        .two_operations_with_one_effect => operations[1].effect = operations[0].effect,
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

/// What the simulator does after every step: the state holds, and nothing went back.
fn checkAfter(before: *const Marks, state: *const State) InvariantError!void {
    try checkState(state);
    try checkFollows(before, state);
}

test "the fixture holds, and so does what a client sees of it" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    fixture(state);
    try checkState(state);
    try checkFollows(&marksOf(state), state);
    const view = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(view);
    view.fill(state);
    try checkProjection(view);
    // A new history holds too, with every table empty.
    state.init(ids.make(ids.HistoryId, 2));
    try checkState(state);
    view.fill(state);
    try checkProjection(view);
}

test "every planted violation is caught, by its name" {
    const base = try testing.allocator.create(State);
    defer testing.allocator.destroy(base);
    fixture(base);
    const before = marksOf(base);
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    for (std.enums.values(Planted)) |fault| {
        state.* = base.*;
        plant(state, fault);
        testing.expectError(caughtAs(fault), checkAfter(&before, state)) catch |err| {
            std.debug.print("planted {s}\n", .{@tagName(fault)});
            return err;
        };
    }
}

test "every failure of the checks has a violation planted for it" {
    for (@typeInfo(InvariantError).error_set.error_names.?) |name| {
        var planted = false;
        for (std.enums.values(Planted)) |fault| {
            if (std.mem.eql(u8, @errorName(caughtAs(fault)), name)) planted = true;
        }
        if (!planted) {
            std.debug.print("no violation is planted for {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "what a client sees is held to the same: every violation planted in it is caught" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    fixture(state);
    const base = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(base);
    base.fill(state);
    const view = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(view);
    const Fault = enum { id_zero, two_rows_with_one_id, attachment_of_no_computer, computer_names_no_operation, fork_of_itself, two_forks_of_each_other, fork_with_no_parent, two_ports_on_one_host_port, held_computer_names_no_operation, held_computer_in_another_state, operation_on_a_computer_being_dropped };
    for (std.enums.values(Fault)) |fault| {
        view.copyFrom(base);
        const expected: InvariantError = switch (fault) {
            .id_zero => blk: {
                view.links.items[0].id = ids.make(ids.LinkId, 0);
                break :blk error.IdZero;
            },
            .two_rows_with_one_id => blk: {
                view.operations.items[1].id = view.operations.items[0].id;
                break :blk error.IdsOutOfOrder;
            },
            .attachment_of_no_computer => blk: {
                view.attachments.items[0].computer = ids.make(ids.ComputerId, 99);
                break :blk error.RowMissing;
            },
            .computer_names_no_operation => blk: {
                view.computers.items[2].op = ids.make(ids.OperationId, 99);
                break :blk error.RowMissing;
            },
            .fork_of_itself => blk: {
                view.computers.items[2].parent_computer = view.computers.items[2].id;
                break :blk error.ParentCheckpointWrong;
            },
            .two_forks_of_each_other => blk: {
                view.computers.items[1].parent_computer = view.computers.items[2].id;
                view.computers.items[2].parent_computer = view.computers.items[1].id;
                break :blk error.ParentCheckpointWrong;
            },
            .fork_with_no_parent => blk: {
                view.computers.items[2].parent_checkpoint = null;
                break :blk error.ParentCheckpointWrong;
            },
            .two_ports_on_one_host_port => blk: {
                view.ports.items[1].host_port = view.ports.items[0].host_port;
                break :blk error.HostPortNotUnique;
            },
            .held_computer_names_no_operation => blk: {
                view.computers.items[1].op = null;
                break :blk error.ComputerHeldWrongly;
            },
            .held_computer_in_another_state => blk: {
                view.computers.items[1].state = .stopping;
                break :blk error.ComputerHeldWrongly;
            },
            .operation_on_a_computer_being_dropped => blk: {
                view.computers.items[1].state = .dropping;
                view.operations.items[0].kind = .drop;
                view.operations.items[3].computer = view.computers.items[1].id;
                break :blk error.OperationRacesSetupOrDrop;
            },
        };
        testing.expectError(expected, checkProjection(view)) catch |err| {
            std.debug.print("planted in the view: {s}\n", .{@tagName(fault)});
            return err;
        };
    }
}

test "an operation holds its computer exactly when its kind says so" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    fixture(state);
    for (state.operations.constSlice()) |*op| {
        try testing.expectEqual(state_mod.holdsComputer(op.kind()), op.holds() != null);
    }
}
