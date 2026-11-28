//! What the engine writes to the record: every event goes to the engine's scope, and every event
//! about a computer also to that computer's scope. Each line names its event by number, so after
//! a stop the events a scope missed are written again from the ring, once.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const recorder = @import("recorder");
const datadir = @import("datadir.zig");
const secret_vault = @import("secret_vault.zig");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const json = io.json;

const OpInfo = struct { computer: ?u64, kind: api.OperationKind };

pub const Recording = struct {
    gpa: std.mem.Allocator,
    dir: *const datadir.DataDir,
    redactor: recorder.Redactor,
    engine_scope: recorder.Scope,
    computers: std.AutoArrayHashMapUnmanaged(u64, *recorder.Scope) = .empty,
    links: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    ports: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    ops: std.AutoHashMapUnmanaged(u64, OpInfo) = .empty,
    labels: std.AutoHashMapUnmanaged(u64, api.Label) = .empty,

    pub const OpenError = recorder.OpenError;
    pub const WriteError = error{ WriteFailed, OutOfMemory };

    pub fn open(gpa: std.mem.Allocator, dir: *const datadir.DataDir, vault: *const secret_vault.Vault) OpenError!Recording {
        const redactor: recorder.Redactor = .{ .ctx = vault, .redact_fn = redactWithVault };
        var buf: sys.PathBuf = undefined;
        var self: Recording = .{
            .gpa = gpa,
            .dir = dir,
            .redactor = redactor,
            .engine_scope = try recorder.Scope.open(gpa, try dir.sub(&buf, "record/engine"), 0, redactor),
        };
        errdefer self.close();
        const names = sys.listDir(gpa, try dir.sub(&buf, "record")) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer sys.freeNames(gpa, names);
        for (names) |name| {
            const id = computerOfScope(name) orelse continue;
            _ = try self.scopeFor(id);
        }
        return self;
    }

    pub fn close(self: *Recording) void {
        self.engine_scope.close();
        for (self.computers.values()) |s| {
            s.close();
            self.gpa.destroy(s);
        }
        self.computers.deinit(self.gpa);
        self.links.deinit(self.gpa);
        self.ports.deinit(self.gpa);
        self.ops.deinit(self.gpa);
        self.labels.deinit(self.gpa);
    }

    fn redactWithVault(ctx: *const anyopaque, gpa: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]u8 {
        const vault: *const secret_vault.Vault = @ptrCast(@alignCast(ctx));
        return vault.redact(gpa, line);
    }

    pub fn scopeFor(self: *Recording, computer: u64) OpenError!*recorder.Scope {
        if (self.computers.get(computer)) |s| return s;
        var rel_buf: [32]u8 = undefined;
        const rel = std.fmt.bufPrint(&rel_buf, "record/c{d}", .{computer}) catch return error.NameTooLong;
        var buf: sys.PathBuf = undefined;
        const scope = try self.gpa.create(recorder.Scope);
        errdefer self.gpa.destroy(scope);
        scope.* = try recorder.Scope.open(self.gpa, try self.dir.sub(&buf, rel), computer, self.redactor);
        errdefer scope.close();
        try self.computers.put(self.gpa, computer, scope);
        return scope;
    }

    /// The scope of a computer whose record exists, without making one.
    pub fn existingScope(self: *const Recording, computer: u64) ?*recorder.Scope {
        return self.computers.get(computer);
    }

    /// Learns the live links, ports, operations and checkpoint labels from the state, after a
    /// start, then writes every event of the ring a scope has not written yet.
    pub fn catchUp(self: *Recording, state: *const core.State) (WriteError || OpenError)!void {
        for (state.links.constSlice()) |*l| try self.links.put(self.gpa, @backingInt(l.id), @backingInt(l.computer));
        for (state.ports.constSlice()) |*p| try self.ports.put(self.gpa, @backingInt(p.id), @backingInt(p.computer));
        for (state.operations.constSlice()) |*o| {
            try self.ops.put(self.gpa, @backingInt(o.id), .{ .computer = if (o.computer) |c| @backingInt(c) else null, .kind = o.kind });
        }
        for (state.effects.constSlice()) |*e| try self.noteEffect(e);
        if (state.ring.last == 0) return;
        var seq = state.ring.oldest();
        // An input's events are written together: start at the first event of an input.
        while (seq <= state.ring.last) {
            var end = seq;
            while (end < state.ring.last) : (end += 1) {
                const r = state.ring.get(end) orelse break;
                if (r.ends_input) break;
            }
            try self.recordInput(state, seq, end, true);
            seq = end + 1;
        }
    }

    /// Remembers the label of a checkpoint asked for, so its line can carry it.
    pub fn noteEffect(self: *Recording, row: *const core.EffectRow) WriteError!void {
        switch (row.effect) {
            .create_checkpoint => |e| if (e.label) |l| try self.labels.put(self.gpa, @backingInt(e.checkpoint), l),
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
            .restore_checkpoint, .fork_computer, .open_link, .open_link_and_callback, .open_port, .close_port => {},
        }
    }

    /// Writes the events `first..last` of one input and makes them durable.
    pub fn record(self: *Recording, state: *const core.State, first: u64, last: u64) (WriteError || OpenError)!void {
        if (first == 0) return;
        try self.recordInput(state, first, last, false);
    }

    /// The number of the last engine event `scope` holds, 0 when it holds none.
    pub fn lastEngineEvent(scope: *const recorder.Scope) u64 {
        const line = scope.last_line orelse return 0;
        const needle = "\"source\":{\"engine_event\":";
        const at = std.mem.indexOf(u8, line, needle) orelse return 0;
        const rest = line[at + needle.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '}') orelse return 0;
        return parseU64(rest[0..end]) orelse 0;
    }

    fn recordInput(self: *Recording, state: *const core.State, first: u64, last: u64, catching_up: bool) (WriteError || OpenError)!void {
        // The operation this input finished, if any: a checkpoint's line says which operation
        // made it.
        var finished: ?OpInfo = null;
        var seq = first;
        while (seq <= last) : (seq += 1) {
            const r = state.ring.get(seq) orelse continue;
            switch (r.event) {
                .operation_finished => |e| finished = self.ops.get(@backingInt(e.op)),
                .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .operation_started => {},
            }
        }
        const now = sys.wallNs();
        var touched: std.ArrayList(*recorder.Scope) = .empty;
        defer touched.deinit(self.gpa);
        seq = first;
        while (seq <= last) : (seq += 1) {
            const r = state.ring.get(seq) orelse continue;
            const computer = self.computerOf(&r.event);
            if (computer) |c| {
                const scope = try self.scopeFor(c);
                if (!catching_up or lastEngineEvent(scope) < seq) {
                    try self.writeEvent(scope, now, seq, &r.event, finished);
                    try addTouched(self.gpa, &touched, scope);
                }
            }
            if (!catching_up or lastEngineEvent(&self.engine_scope) < seq) {
                try self.writeEvent(&self.engine_scope, now, seq, &r.event, finished);
                try addTouched(self.gpa, &touched, &self.engine_scope);
            }
            try self.learn(&r.event);
        }
        for (touched.items) |s| s.commit() catch |err| switch (err) {
            error.WriteFailed, error.LineTooLong => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn addTouched(gpa: std.mem.Allocator, list: *std.ArrayList(*recorder.Scope), s: *recorder.Scope) error{OutOfMemory}!void {
        for (list.items) |t| if (t == s) return;
        try list.append(gpa, s);
    }

    fn writeEvent(self: *Recording, scope: *recorder.Scope, now: i64, seq: u64, event: *const api.Event, finished: ?OpInfo) WriteError!void {
        const Fields = struct {
            event: *const api.Event,
            finished: ?OpInfo,
            labels: *const std.AutoHashMapUnmanaged(u64, api.Label),

            pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
                try writeEventFields(jw, f.event);
                switch (f.event.*) {
                    .computer_checkpoint => |e| {
                        const kind: ?api.OperationKind = if (f.finished) |o| o.kind else null;
                        try jw.objectField("taken");
                        try jw.write(if (kind) |k| takes(k) else false);
                        try jw.objectField("label");
                        if (f.labels.get(@backingInt(e.checkpoint))) |*l| try jw.write(l.slice()) else try jw.write(null);
                    },
                    .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
                }
            }
        };
        scope.append(now, .fact, @tagName(std.meta.activeTag(event.*)), .{ .engine_event = seq }, Fields{
            .event = event,
            .finished = finished,
            .labels = &self.labels,
        }) catch |err| switch (err) {
            error.WriteFailed, error.LineTooLong => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn learn(self: *Recording, event: *const api.Event) error{OutOfMemory}!void {
        switch (event.*) {
            .link_requested => |*e| try self.links.put(self.gpa, @backingInt(e.id), @backingInt(e.computer)),
            .link_resolved => |e| _ = self.links.remove(@backingInt(e.link)),
            .port_opening => |e| try self.ports.put(self.gpa, @backingInt(e.id), @backingInt(e.computer)),
            .port_closed => |e| _ = self.ports.remove(@backingInt(e.port)),
            .operation_started => |e| try self.ops.put(self.gpa, @backingInt(e.op), .{ .computer = if (e.computer) |c| @backingInt(c) else null, .kind = e.kind }),
            .operation_finished => |e| _ = self.ops.remove(@backingInt(e.op)),
            .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .computer_checkpoint, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .port_state => {},
        }
    }

    /// The computer an event is about, if any.
    fn computerOf(self: *const Recording, event: *const api.Event) ?u64 {
        return switch (event.*) {
            .session_registered, .session_evicted, .call_refused => null,
            .secret_added, .secret_host, .secret_deleted => null,
            .computer_added => |e| @backingInt(e.computer),
            .computer_state => |e| @backingInt(e.computer),
            .computer_dropped => |e| @backingInt(e.computer),
            .computer_checkpoint => |e| @backingInt(e.computer),
            .network_mode => |e| @backingInt(e.computer),
            .host_allowed, .host_revoked => |e| @backingInt(e.computer),
            .secret_attached => |e| @backingInt(e.computer),
            .secret_detached => |e| @backingInt(e.computer),
            .link_requested => |e| @backingInt(e.computer),
            .link_resolved => |e| self.links.get(@backingInt(e.link)),
            .port_opening => |e| @backingInt(e.computer),
            .port_state => |e| self.ports.get(@backingInt(e.port)),
            .port_closed => |e| self.ports.get(@backingInt(e.port)),
            .operation_started => |e| if (e.computer) |c| @backingInt(c) else null,
            .operation_finished => |e| if (self.ops.get(@backingInt(e.op))) |o| o.computer else null,
        };
    }
};

/// Whether an operation of this kind takes a checkpoint, rather than going back to one.
fn takes(kind: api.OperationKind) bool {
    return switch (kind) {
        .create_checkpoint => true,
        .setup, .start, .stop, .pause, .@"resume", .drop, .set_mode, .allow_host, .revoke_host => false,
        .attach_secret, .detach_secret, .delete_secret, .restore_checkpoint, .fork, .open_link, .open_port, .close_port => false,
    };
}

/// The id of the computer whose scope directory is `name` (`c<id>`), or null.
pub fn computerOfScope(name: []const u8) ?u64 {
    if (name.len < 2 or name[0] != 'c') return null;
    const id = parseU64(name[1..]) orelse return null;
    if (id == 0) return null;
    return id;
}

/// The name an event's field takes in a record line: `computer` and `kind` already name the
/// line's scope and the event, so the event's own are `computer_id`, `operation_kind` and
/// `port_kind`.
fn lineFieldName(comptime name: []const u8, comptime T: type) []const u8 {
    if (std.mem.eql(u8, name, "computer")) return "computer_id";
    if (std.mem.eql(u8, name, "kind")) {
        if (T == api.OperationKind) return "operation_kind";
        if (T == api.PortKind) return "port_kind";
        @compileError("an event's field `kind` needs a name of its own in the record");
    }
    for ([_][]const u8{ "v", "seq", "prev", "time", "source", "is" }) |common| {
        if (std.mem.eql(u8, name, common)) @compileError("an event's field collides with a record line's: " ++ name);
    }
    return name;
}

/// An event's own fields, after `kind`, named as `lineFieldName` says.
pub fn writeEventFields(jw: *json.Stringify, event: *const api.Event) json.Error!void {
    const u = @typeInfo(api.Event).@"union";
    const tag = std.meta.activeTag(event.*);
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(api.Event, name)) {
            const payload = &@field(event.*, name);
            const s = @typeInfo(F).@"struct";
            inline for (s.field_names, s.field_types) |fname, FT| {
                try jw.objectField(comptime lineFieldName(fname, FT));
                try json.write(jw, FT, &@field(payload.*, fname));
            }
        }
    }
}

/// A decimal number, or null for anything else.
pub fn parseU64(text: []const u8) ?u64 {
    return std.fmt.parseInt(u64, text, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}
