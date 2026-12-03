//! What a client holds: the state it sees, at one event number of one history
//! (`numbered-events`). A client starts from `fill`, the whole state at the engine's last event,
//! and then applies each event after it, in order. It never applies an event that does not
//! directly follow the last one it holds.

const std = @import("std");
const api = @import("../protocol/api.zig");
const ids = @import("ids.zig");
const limits = @import("limits.zig");
const state_mod = @import("state.zig");
const meta = @import("meta.zig");
const invariants = @import("invariants.zig");
const checked = @import("checked.zig");

pub const Projection = struct {
    history: ids.HistoryId,
    seq: ids.EventSeq,
    computers: api.List(api.ComputerRow, limits.computers),
    secrets: api.List(api.SecretRow, limits.secrets),
    attachments: api.List(api.AttachmentRow, limits.secret_attachments),
    links: api.List(api.LinkRow, limits.links),
    ports: api.List(api.PortRow, limits.ports),
    operations: api.List(api.OperationRow, limits.operations),

    /// The whole state the clients see, at the engine's last event. In place: it is too large
    /// for the stack.
    pub fn fill(self: *Projection, state: *const state_mod.State) void {
        self.history = state.history;
        self.seq = state.lastEvent();
        self.computers = state.computers;
        self.secrets = state.secrets;
        self.attachments = state.attachments;
        self.links = state.links;
        self.ports = state.ports;
        self.operations.len = 0;
        // Both tables have `limits.operations` rows.
        for (state.operations.constSlice()) |*op| {
            self.operations.appendAssumeCapacity(.{ .id = op.id, .computer = op.computer(), .kind = op.kind() });
        }
    }

    /// Makes this projection equal `other`, copying only the rows in use.
    pub fn copyFrom(self: *Projection, other: *const Projection) void {
        self.history = other.history;
        self.seq = other.seq;
        self.computers.len = other.computers.len;
        for (other.computers.constSlice(), self.computers.items[0..other.computers.len]) |*from, *to| {
            meta.copyRow(api.ComputerRow, to, from);
        }
        self.secrets.len = other.secrets.len;
        for (other.secrets.constSlice(), self.secrets.items[0..other.secrets.len]) |*from, *to| {
            meta.copyRow(api.SecretRow, to, from);
        }
        meta.copyList(&self.attachments, &other.attachments);
        meta.copyList(&self.links, &other.links);
        meta.copyList(&self.ports, &other.ports);
        meta.copyList(&self.operations, &other.operations);
    }

    /// Fails unless everything that holds of a state a client shows holds of this one
    /// (`invariants.zig`).
    pub fn check(self: *const Projection) invariants.InvariantError!void {
        return invariants.checkProjection(self);
    }

    pub const ApplyError = error{
        /// The event does not directly follow the last one applied.
        Gap,
        /// The event names a row this client does not hold.
        UnknownRow,
        TableFull,
    };

    /// Applies one event. A client goes through `Follower`, which applies an input's events
    /// only once they have all arrived.
    pub fn apply(self: *Projection, record: *const api.EventRecord) ApplyError!void {
        // An event past the last number there can be follows nothing.
        const next = checked.add(u64, ids.raw(self.seq), 1) catch |err| switch (err) {
            error.Overflow => return error.Gap,
        };
        if (ids.raw(record.seq) != next) return error.Gap;
        try self.applyEvent(&record.event);
        self.seq = record.seq;
    }

    fn applyEvent(self: *Projection, event: *const api.Event) ApplyError!void {
        switch (event.*) {
            .session_registered, .session_evicted, .call_refused => {},
            .computer_added => |*e| try append(&self.computers, .{
                .id = e.computer,
                .name = e.name,
                .state = e.state,
                .network_mode = e.network_mode,
                .last_checkpoint = null,
                .parent_computer = e.parent_computer,
                .parent_checkpoint = e.parent_checkpoint,
                .op = e.op,
                .hosts = .{},
                .helper_gen = 0,
                .policy_epoch = 0,
                .acked_epoch = 0,
            }),
            .computer_state => |e| (try self.computer(e.computer)).state = e.state,
            .computer_dropped => |e| {
                try remove(&self.computers, e.computer);
                removeWhere(&self.attachments, e.computer);
                removeWhere(&self.links, e.computer);
                removeWhere(&self.ports, e.computer);
            },
            .computer_checkpoint => |e| (try self.computer(e.computer)).last_checkpoint = e.checkpoint,
            .computer_epochs => |e| {
                const c = try self.computer(e.computer);
                c.helper_gen = e.helper_gen;
                c.policy_epoch = e.policy_epoch;
                c.acked_epoch = e.acked_epoch;
            },
            .network_mode => |e| (try self.computer(e.computer)).network_mode = e.mode,
            .host_allowed => |*e| try append(&(try self.computer(e.computer)).hosts, e.host),
            .host_revoked => |*e| {
                const c = try self.computer(e.computer);
                for (c.hosts.constSlice(), 0..) |*h, i| {
                    if (h.eql(&e.host)) {
                        c.hosts.orderedRemove(i);
                        return;
                    }
                }
                return error.UnknownRow;
            },
            .secret_added => |*e| try append(&self.secrets, .{ .id = e.secret, .name = e.name, .hosts = .{} }),
            .secret_host => |*e| {
                const i = state_mod.indexOf(&self.secrets, e.secret) orelse return error.UnknownRow;
                try append(&self.secrets.items[i].hosts, e.host);
            },
            .secret_attached => |*e| try append(&self.attachments, .{ .secret = e.secret, .computer = e.computer, .env_var = e.env_var }),
            .secret_detached => |e| {
                const i = self.attachment(e.secret, e.computer) orelse return error.UnknownRow;
                self.attachments.orderedRemove(i);
            },
            .secret_deleted => |e| {
                try remove(&self.secrets, e.secret);
                var i: usize = 0;
                while (i < self.attachments.len) {
                    if (self.attachments.items[i].secret == e.secret) {
                        self.attachments.orderedRemove(i);
                    } else {
                        i += 1;
                    }
                }
            },
            .link_requested => |*e| try append(&self.links, e.*),
            .link_resolved => |e| try remove(&self.links, e.link),
            .port_opening => |e| try append(&self.ports, e),
            .port_state => |e| {
                const i = state_mod.indexOf(&self.ports, e.port) orelse return error.UnknownRow;
                self.ports.items[i].state = e.state;
            },
            .port_closed => |e| try remove(&self.ports, e.port),
            .operation_started => |e| {
                try append(&self.operations, .{ .id = e.op, .computer = e.computer, .kind = e.kind });
                if (e.holds_computer) {
                    if (e.computer) |id| (try self.computer(id)).op = e.op;
                }
            },
            .operation_finished => |e| {
                const i = state_mod.indexOf(&self.operations, e.op) orelse return error.UnknownRow;
                const computer_id = self.operations.items[i].computer;
                self.operations.orderedRemove(i);
                if (computer_id) |id| {
                    if (state_mod.indexOf(&self.computers, id)) |ci| {
                        if (self.computers.items[ci].op) |held| {
                            if (held == e.op) self.computers.items[ci].op = null;
                        }
                    }
                }
            },
        }
    }

    fn computer(self: *Projection, id: ids.ComputerId) ApplyError!*api.ComputerRow {
        const i = state_mod.indexOf(&self.computers, id) orelse return error.UnknownRow;
        return &self.computers.items[i];
    }

    fn attachment(self: *const Projection, secret: ids.SecretId, computer_id: ids.ComputerId) ?usize {
        for (self.attachments.constSlice(), 0..) |*row, i| {
            if (row.secret == secret and row.computer == computer_id) return i;
        }
        return null;
    }
};

/// A client following the engine: its view, and the events of an input it has started to
/// receive. The events of one input are held apart until the last of them arrives, then applied
/// together to a second copy of the view, which becomes the view only if every one of them
/// applies. The view never holds part of an input, even when an event fails.
pub const Follower = struct {
    views: [2]Projection,
    /// Which of `views` the client shows.
    shown: u1,
    staged: api.List(api.EventRecord, limits.events_per_input_max),

    pub const ReceiveError = Projection.ApplyError || error{
        /// The event belongs to another history than the view.
        HistoryMismatch,
    };

    /// The state the client shows.
    pub fn view(self: *const Follower) *const Projection {
        return &self.views[self.shown];
    }

    /// Starts again from the whole state.
    pub fn reset(self: *Follower, state: *const state_mod.State) void {
        self.shown = 0;
        self.views[0].fill(state);
        self.staged.len = 0;
    }

    /// Starts again from the whole state as the engine sent it.
    pub fn resetTo(self: *Follower, whole: *const Projection) void {
        self.shown = 0;
        self.views[0].copyFrom(whole);
        self.staged.len = 0;
    }

    /// Takes the next event of `history`. A failure leaves the view as it was; the client then
    /// starts again from the whole state.
    pub fn receive(self: *Follower, history: ids.HistoryId, record: *const api.EventRecord) ReceiveError!void {
        const shown = self.view();
        if (history != shown.history) return error.HistoryMismatch;
        const expected = checked.add(u64, ids.raw(shown.seq), @as(u64, self.staged.len) + 1) catch |err| switch (err) {
            error.Overflow => return error.Gap,
        };
        if (ids.raw(record.seq) != expected) return error.Gap;
        try append(&self.staged, record.*);
        if (!record.ends_input) return;
        const hidden_index = 1 - self.shown;
        const hidden = &self.views[hidden_index];
        hidden.copyFrom(shown);
        // The events stay staged until they all applied, so a failure keeps nothing.
        for (self.staged.constSlice()) |*staged| try hidden.apply(staged);
        self.staged.len = 0;
        self.shown = hidden_index;
    }
};

fn append(list: anytype, item: @TypeOf(list.*).Item) Projection.ApplyError!void {
    list.append(item) catch |err| switch (err) {
        error.Full => return error.TableFull,
    };
}

fn remove(list: anytype, id: anytype) Projection.ApplyError!void {
    const i = state_mod.indexOf(list, id) orelse return error.UnknownRow;
    list.orderedRemove(i);
}

fn removeWhere(list: anytype, computer_id: ids.ComputerId) void {
    var i: usize = 0;
    while (i < list.len) {
        if (list.items[i].computer == computer_id) {
            list.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

/// A digest of what a client sees, to compare two projections.
pub fn digest(p: *const Projection) [32]u8 {
    return api.digest(Projection, p);
}
