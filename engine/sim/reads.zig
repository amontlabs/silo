//! Reads, as far as the core's state answers them (`read_agrees_with_state`). A read is answered
//! from the tables a client also holds, so the same read is answered here twice: from the
//! engine's state, and from the view of a client that applied every event. The two answers are
//! the same.
//!
//! The loop's own `answer` is not what is read here: the simulator is built with the protocol
//! and the core only. `answeredBy` classes every read of the protocol, as answered from the
//! core's tables or by the loop alone, and `answer` says what the tables give; a read added to
//! the protocol does not compile until it is classed in both. Only a read the tables answer is
//! a read the core's simulator makes, checks and counts.

const std = @import("std");
const engine = @import("engine");
const same = @import("same.zig");

const api = engine.api;
const core = engine.core;
const ids = core.ids;
const State = core.State;
const Projection = core.projection.Projection;

/// Who answers a read.
pub const Answerer = enum {
    /// The core's tables: the same answer from the engine's state and from what a client holds.
    core,
    /// The loop alone, from what the core's state does not hold: the record, the receipts, the
    /// catalog of checkpoints, the helper that runs a computer, or the whole state as the loop
    /// sends it. Nothing of such a read is checked here.
    server_only,
};

/// Who answers `call`. A read added to the protocol does not compile until it is classed here.
pub fn answeredBy(call: *const api.ReadCall) Answerer {
    return switch (call.*) {
        .engine => |*e| switch (e.*) {
            .status => .core,
            .snapshot => .server_only,
        },
        .computers => |*c| switch (c.*) {
            .list, .get => .core,
            .ssh_info => .server_only,
        },
        .network => |*n| switch (n.*) {
            .list_hosts => .core,
        },
        .secrets => |*s| switch (s.*) {
            .list => .core,
        },
        .checkpoints => |*c| switch (c.*) {
            .list, .diff => .server_only,
        },
        .links => |*l| switch (l.*) {
            .list_pending => .core,
        },
        .ports => |*p| switch (p.*) {
            .list => .core,
        },
        .record => |*r| switch (r.*) {
            .query, .head, .verify => .server_only,
        },
        .receipts => |*r| switch (r.*) {
            .list, .get, .@"export" => .server_only,
        },
    };
}

pub const Status = struct {
    history: ids.HistoryId,
    event_seq: u64,
    computers_count: u16,
};

pub const Answer = union(enum) {
    status: Status,
    computers: api.ComputerList,
    computer: api.ComputerSummary,
    hosts: @FieldType(api.HostLists, "allowed"),
    secrets: api.SecretList,
    links: api.LinkList,
    ports: api.PortList,
    refused: api.ErrorCode,
    /// The read is answered by something the core's state does not hold: the record, the
    /// receipts, the catalog of checkpoints, the helper that runs a computer, or the whole state
    /// as the loop sends it.
    outside_the_core,
};

fn lastEvent(comptime Root: type, root: *const Root) u64 {
    return if (Root == State) root.ring.last else ids.raw(root.seq);
}

fn summaryOf(row: *const api.ComputerRow) api.ComputerSummary {
    return .{
        .id = row.id,
        .name = row.name,
        .state = row.state,
        .network_mode = row.network_mode,
        .ssh_alias = .{},
        .last_checkpoint = row.last_checkpoint,
        .parent_computer = row.parent_computer,
        .parent_checkpoint = row.parent_checkpoint,
        .op = row.op,
    };
}

fn computerOf(comptime Root: type, root: *const Root, id: ids.ComputerId) ?*const api.ComputerRow {
    for (root.computers.constSlice()) |*row| {
        if (row.id == id) return row;
    }
    return null;
}

/// The answer to `call` from the tables of `root`: the engine's state, or what a client holds.
pub fn answer(comptime Root: type, root: *const Root, call: *const api.ReadCall, out: *Answer) void {
    switch (call.*) {
        .engine => |e| switch (e) {
            .status => out.* = .{ .status = .{
                .history = root.history,
                .event_seq = lastEvent(Root, root),
                .computers_count = root.computers.len,
            } },
            .snapshot => out.* = .outside_the_core,
        },
        .computers => |c| switch (c) {
            .list => {
                out.* = .{ .computers = .{ .rows = .{} } };
                for (root.computers.constSlice()) |*row| {
                    out.computers.rows.append(summaryOf(row)) catch |err| switch (err) {
                        // The list holds as many computers as the table (`core/limits.zig`).
                        error.Full => break,
                    };
                }
            },
            .get => |ref| out.* = if (computerOf(Root, root, ref.computer)) |row| .{ .computer = summaryOf(row) } else .{ .refused = .unknown_computer },
            .ssh_info => out.* = .outside_the_core,
        },
        .network => |n| switch (n) {
            .list_hosts => |ref| out.* = if (computerOf(Root, root, ref.computer)) |row| .{ .hosts = row.hosts } else .{ .refused = .unknown_computer },
        },
        .secrets => |s| switch (s) {
            .list => |query| {
                out.* = .{ .secrets = .{ .rows = .{}, .next = null } };
                const page = &out.secrets;
                for (root.secrets.constSlice()) |*row| {
                    if (query.after) |after| {
                        if (ids.raw(row.id) <= ids.raw(after)) continue;
                    }
                    if (page.rows.isFull()) {
                        page.next = page.rows.items[page.rows.len - 1].id;
                        break;
                    }
                    var attached: @FieldType(api.SecretSummary, "attached_computers") = .{};
                    for (root.attachments.constSlice()) |*a| {
                        if (a.secret != row.id) continue;
                        attached.append(a.computer) catch |err| switch (err) {
                            // A secret is attached at most once to each computer.
                            error.Full => break,
                        };
                    }
                    page.rows.appendAssumeCapacity(.{ .id = row.id, .name = row.name, .allowed_hosts = row.hosts, .attached_computers = attached });
                }
            },
        },
        .checkpoints => |c| switch (c) {
            .list, .diff => out.* = .outside_the_core,
        },
        .links => |l| switch (l) {
            .list_pending => |query| {
                out.* = .{ .links = .{ .rows = .{}, .next = null } };
                const page = &out.links;
                for (root.links.constSlice()) |*row| {
                    if (query.after) |after| {
                        if (ids.raw(row.id) <= ids.raw(after)) continue;
                    }
                    if (page.rows.isFull()) {
                        page.next = page.rows.items[page.rows.len - 1].id;
                        break;
                    }
                    page.rows.appendAssumeCapacity(row.*);
                }
            },
        },
        .ports => |p| switch (p) {
            .list => |filter| {
                if (filter.computer) |id| {
                    if (computerOf(Root, root, id) == null) {
                        out.* = .{ .refused = .unknown_computer };
                        return;
                    }
                }
                out.* = .{ .ports = .{ .rows = .{} } };
                for (root.ports.constSlice()) |*row| {
                    if (filter.computer) |id| {
                        if (row.computer != id) continue;
                    }
                    out.ports.rows.append(row.*) catch |err| switch (err) {
                        // The list holds as many ports as the table (`core/limits.zig`).
                        error.Full => break,
                    };
                }
            },
        },
        .record => |r| switch (r) {
            .query, .head, .verify => out.* = .outside_the_core,
        },
        .receipts => |r| switch (r) {
            .list, .get, .@"export" => out.* = .outside_the_core,
        },
    }
}

/// `read_agrees_with_state`: what is wrong with `call` answered from `view` against `call`
/// answered from `state`, or null when they agree. `from_state` and `from_view` hold the two
/// answers afterwards.
pub fn agrees(state: *const State, view: *const Projection, call: *const api.ReadCall, from_state: *Answer, from_view: *Answer) ?[]const u8 {
    answer(State, state, call, from_state);
    answer(Projection, view, call, from_view);
    if (!same.eql(Answer, from_state, from_view)) return "a read answered from what a client holds differs from the read answered from the state";
    // What the answer has to say of the state, whoever gave it.
    switch (from_state.*) {
        .status => |status| if (status.event_seq != state.ring.last or status.computers_count != state.computers.len) return "the engine's status tells another event or count than the state's",
        .computers => |*list| if (list.rows.len != state.computers.len) return "the list of computers leaves one out",
        .computer => |*row| if (computerOf(State, state, row.id) == null) return "a read gave a computer the state does not hold",
        .ports => |*list| for (list.rows.constSlice()) |*row| {
            if (computerOf(State, state, row.computer) == null) return "a read gave a port of a computer the state does not hold";
        },
        .secrets => |*page| if (page.next == null and page.rows.len > state.secrets.len) return "a read gave more secrets than the state holds",
        .links => |*page| if (page.next == null and page.rows.len > state.links.len) return "a read gave more links than the state holds",
        .hosts, .refused, .outside_the_core => {},
    }
    return null;
}

/// Whether `answer` gives something the tables hold for `call`.
pub fn answeredFromTheState(call: *const api.ReadCall, scratch: *Answer, state: *const State) bool {
    answer(State, state, call, scratch);
    return switch (scratch.*) {
        .outside_the_core => false,
        .status, .computers, .computer, .hosts, .secrets, .links, .ports, .refused => true,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;

test "a read from a client's view is the read from the state, and a view that differs is caught" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    core.invariants.fixture(state);
    const view = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(view);
    view.fill(state);
    const a = try testing.allocator.create(Answer);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(Answer);
    defer testing.allocator.destroy(b);

    const main = state.computers.items[0].id;
    const reads = [_]api.ReadCall{
        .{ .engine = .status },
        .{ .computers = .list },
        .{ .computers = .{ .get = .{ .computer = main } } },
        .{ .computers = .{ .get = .{ .computer = ids.make(ids.ComputerId, 99) } } },
        .{ .network = .{ .list_hosts = .{ .computer = main } } },
        .{ .secrets = .{ .list = .{ .after = null } } },
        .{ .links = .{ .list_pending = .{ .after = null } } },
        .{ .ports = .{ .list = .{ .computer = null } } },
        .{ .ports = .{ .list = .{ .computer = main } } },
    };
    for (&reads) |*call| {
        try testing.expectEqual(@as(?[]const u8, null), agrees(state, view, call, a, b));
        try testing.expect(answeredFromTheState(call, a, state));
        try testing.expectEqual(Answerer.core, answeredBy(call));
    }
    try testing.expect(!answeredFromTheState(&.{ .engine = .snapshot }, a, state));
    try testing.expectEqual(Answerer.server_only, answeredBy(&.{ .engine = .snapshot }));

    // Planted: the client's view names another state of main, holds one port less, and is one
    // event behind. Each read that shows it is caught.
    view.computers.items[0].state = .paused;
    try testing.expect(agrees(state, view, &reads[1], a, b) != null);
    try testing.expect(agrees(state, view, &reads[2], a, b) != null);
    view.fill(state);
    view.ports.len -= 1;
    try testing.expect(agrees(state, view, &reads[7], a, b) != null);
    view.fill(state);
    view.seq = ids.make(ids.EventSeq, state.ring.last - 1);
    try testing.expect(agrees(state, view, &reads[0], a, b) != null);
}

test "paging through secrets and links gives every row once" {
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    core.invariants.fixture(state);
    const a = try testing.allocator.create(Answer);
    defer testing.allocator.destroy(a);
    var seen: usize = 0;
    var after: ?ids.SecretId = null;
    var pages: usize = 0;
    while (pages <= state.secrets.len) : (pages += 1) {
        answer(State, state, &.{ .secrets = .{ .list = .{ .after = after } } }, a);
        seen += a.secrets.rows.len;
        after = a.secrets.next orelse break;
    }
    try testing.expectEqual(@as(usize, state.secrets.len), seen);
    // The attached secret names its computer, and the other names none.
    answer(State, state, &.{ .secrets = .{ .list = .{ .after = null } } }, a);
    try testing.expectEqual(@as(u16, 1), a.secrets.rows.items[0].attached_computers.len);
    try testing.expectEqual(@as(u16, 0), a.secrets.rows.items[1].attached_computers.len);
    answer(State, state, &.{ .links = .{ .list_pending = .{ .after = state.links.items[0].id } } }, a);
    try testing.expectEqual(@as(u16, 0), a.links.rows.len);
}

test "every read is answered from the tables exactly when it is classed as the core's" {
    const gen = @import("gen.zig");
    const state = try testing.allocator.create(State);
    defer testing.allocator.destroy(state);
    core.invariants.fixture(state);
    const view = try testing.allocator.create(Projection);
    defer testing.allocator.destroy(view);
    view.fill(state);
    const a = try testing.allocator.create(Answer);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(Answer);
    defer testing.allocator.destroy(b);
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var of_the_core: usize = 0;
    var of_the_loop: usize = 0;
    // One read of every action of every group, whatever it asks for.
    const groups = @typeInfo(api.ReadCall).@"union";
    inline for (groups.field_names, groups.field_types) |group, Group| {
        const actions = @typeInfo(Group).@"union";
        inline for (actions.field_names, actions.field_types) |action, Payload| {
            const call: api.ReadCall = @unionInit(api.ReadCall, group, @unionInit(Group, action, gen.arbitrary(Payload, r)));
            switch (answeredBy(&call)) {
                .core => {
                    of_the_core += 1;
                    try testing.expect(answeredFromTheState(&call, a, state));
                },
                // The tables give nothing for it, so the state and a view that differs agree on
                // it: holding such a read to `agrees` would check nothing.
                .server_only => {
                    of_the_loop += 1;
                    try testing.expect(!answeredFromTheState(&call, a, state));
                    view.computers.len = 0;
                    try testing.expect(agrees(state, view, &call, a, b) == null);
                    view.fill(state);
                },
            }
        }
    }
    try testing.expectEqual(@as(usize, 7), of_the_core);
    try testing.expectEqual(@as(usize, 10), of_the_loop);
}
