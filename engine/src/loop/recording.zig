//! What the engine writes to the record: every event goes to the engine's scope, and every event
//! about a computer also to that computer's scope. Each line names its event by number and
//! history, so after a stop the events a scope missed are written again from the ring, once.
//!
//! Each history has a directory of its own, `record/h<history>/`, holding `engine/` and
//! `c<id>/`: a rebuilt engine starts a new history, and never mixes its computers, checkpoints
//! or receipts with those of the history before, whose ids may be the same.
//!
//! Text the engine does not choose (names, hosts, labels, URLs) passes through the secret vault
//! on its way into a line, one string value at a time: a secret's value is replaced by its
//! placeholder, and the line's keys, numbers and hashes are never touched.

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

/// The most segment files of computers' scopes held open at once; the others are opened again
/// when they are next written.
pub const open_scopes_max = 16;

pub const Recording = struct {
    gpa: std.mem.Allocator,
    dir: *const datadir.DataDir,
    vault: *const secret_vault.Vault,
    history: u128,
    /// `record/h<history>`.
    root: sys.PathBuf,
    root_len: usize,
    engine_scope: recorder.Scope,
    computers: std.AutoArrayHashMapUnmanaged(u64, *recorder.Scope) = .empty,
    /// When each computer's scope was last written, to close the least used.
    used: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    tick: u64 = 0,
    links: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    ports: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    ops: std.AutoHashMapUnmanaged(u64, OpInfo) = .empty,
    labels: std.AutoHashMapUnmanaged(u64, api.Label) = .empty,
    /// The checkpoint each `create_checkpoint` operation under way makes, so its label goes when
    /// the operation ends, whether it made it or failed.
    checkpoint_ops: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// The size past which each scope begins a new segment.
    segment_size_max: u64 = recorder.segment_size_max_default,

    pub const Options = struct {
        /// A segment is closed and the next one begun past this size: small, for a test that
        /// rotates segments often.
        segment_size_max: u64 = recorder.segment_size_max_default,
    };

    pub const OpenError = recorder.OpenError;
    pub const WriteError = error{ WriteFailed, OutOfMemory };
    pub const CatchUpError = WriteError || OpenError || error{RecordAheadOfEngine};

    pub fn rootZ(self: *const Recording) [:0]const u8 {
        return self.root[0..self.root_len :0];
    }

    pub fn open(gpa: std.mem.Allocator, dir: *const datadir.DataDir, vault: *const secret_vault.Vault, history: u128) OpenError!Recording {
        return openWithOptions(gpa, dir, vault, history, .{});
    }

    pub fn openWithOptions(gpa: std.mem.Allocator, dir: *const datadir.DataDir, vault: *const secret_vault.Vault, history: u128, opts: Options) OpenError!Recording {
        var self: Recording = .{
            .gpa = gpa,
            .dir = dir,
            .vault = vault,
            .history = history,
            .root = undefined,
            .root_len = 0,
            .engine_scope = undefined,
            .segment_size_max = opts.segment_size_max,
        };
        const ops = dir.ops;
        var rel_buf: [48]u8 = undefined;
        const rel = std.fmt.bufPrint(&rel_buf, "record/h{x:0>32}", .{history}) catch |err| switch (err) {
            error.NoSpaceLeft => return error.NameTooLong,
        };
        self.root_len = (try dir.sub(&self.root, rel)).len;
        // The history's directory is made when it is not there, and its entry flushed into
        // `record` whether it was made now or found: an entry that a run before this one made,
        // and stopped before it flushed, reads from the system's cache as if it were durable,
        // and a crash would take it with every line in it.
        const found = if (ops.stat(self.rootZ())) |_| true else |err| switch (err) {
            error.NotFound => false,
            error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
        };
        if (!found) try ops.mkdirPrivate(self.rootZ());
        var rbuf: sys.PathBuf = undefined;
        try datadir.flushNewDir(ops, try dir.sub(&rbuf, "record"), self.rootZ(), !found);
        var buf: sys.PathBuf = undefined;
        self.engine_scope = try recorder.Scope.openWithSys(gpa, ops, try sys.pathZ(&buf, "{s}/engine", .{self.rootZ()}), 0);
        self.engine_scope.segment_size_max = self.segment_size_max;
        errdefer self.close();
        const names = ops.listDir(gpa, self.rootZ()) catch |err| switch (err) {
            error.NotFound, error.AccessDenied, error.OpenFailed, error.AlreadyExists => return error.ReadFailed,
            error.NameTooLong => return error.NameTooLong,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer sys.freeNames(gpa, names);
        for (names) |name| {
            const id = computerOfScope(name) orelse continue;
            const scope = try self.scopeFor(id);
            // Scopes are opened to learn where they stop; their files are opened again when
            // they are written.
            scope.closeFd();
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
        self.used.deinit(self.gpa);
        self.links.deinit(self.gpa);
        self.ports.deinit(self.gpa);
        self.ops.deinit(self.gpa);
        self.labels.deinit(self.gpa);
        self.checkpoint_ops.deinit(self.gpa);
    }

    fn filterText(ctx: *const anyopaque, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]u8 {
        const vault: *const secret_vault.Vault = @ptrCast(@alignCast(ctx));
        if (!vault.appearsIn(text)) return null;
        return try vault.redact(gpa, text);
    }

    /// The filter every string value of a line passes through.
    pub fn filter(self: *const Recording) json.Filter {
        return .{ .ctx = self.vault, .filter_fn = filterText, .gpa = self.gpa };
    }

    pub fn scopeFor(self: *Recording, computer: u64) OpenError!*recorder.Scope {
        if (self.computers.get(computer)) |s| return s;
        var buf: sys.PathBuf = undefined;
        const p = try sys.pathZ(&buf, "{s}/c{d}", .{ self.rootZ(), computer });
        const scope = try self.gpa.create(recorder.Scope);
        errdefer self.gpa.destroy(scope);
        scope.* = try recorder.Scope.openWithSys(self.gpa, self.dir.ops, p, computer);
        scope.segment_size_max = self.segment_size_max;
        errdefer scope.close();
        try self.computers.put(self.gpa, computer, scope);
        return scope;
    }

    /// The scope of a computer whose record exists in this history, without making one.
    pub fn existingScope(self: *const Recording, computer: u64) ?*recorder.Scope {
        return self.computers.get(computer);
    }

    /// Learns the live links, ports, operations and checkpoint labels from the state, after a
    /// start, then writes every event of the ring a scope has not written yet. A record that
    /// holds an event the state does not, of this history, stops the engine: the engine lost
    /// an input its record saw, and does not carry on as if it had not.
    pub fn catchUp(self: *Recording, state: *const core.State, wall_ns: i64) CatchUpError!void {
        if (self.engine_scope.last_engine_event > state.ring.last) return error.RecordAheadOfEngine;
        for (self.computers.values()) |s| {
            if (s.last_engine_event > state.ring.last) return error.RecordAheadOfEngine;
        }
        for (state.links.constSlice()) |*l| try self.links.put(self.gpa, @backingInt(l.id), @backingInt(l.computer));
        for (state.ports.constSlice()) |*p| try self.ports.put(self.gpa, @backingInt(p.id), @backingInt(p.computer));
        for (state.operations.constSlice()) |*o| {
            try self.ops.put(self.gpa, @backingInt(o.id), .{ .computer = if (o.computer()) |c| @backingInt(c) else null, .kind = o.kind() });
            try self.noteEffect(&o.effectRow());
        }
        if (state.ring.last == 0) return;
        var seq = state.ring.oldest();
        // An input's events are written together: start at the first event of an input.
        while (seq <= state.ring.last) {
            var end = seq;
            while (end < state.ring.last) : (end += 1) {
                const r = state.ring.get(end) orelse break;
                if (r.ends_input) break;
            }
            try self.recordInput(state, .{ .first = seq, .last = end }, true, wall_ns);
            seq = end + 1;
        }
    }

    /// Remembers the label of a checkpoint asked for, so its line can carry it.
    pub fn noteEffect(self: *Recording, row: *const core.EffectRow) WriteError!void {
        switch (row.effect) {
            .create_checkpoint => |e| if (e.label) |l| {
                try self.labels.put(self.gpa, @backingInt(e.checkpoint), l);
                try self.checkpoint_ops.put(self.gpa, @backingInt(row.op), @backingInt(e.checkpoint));
            },
            .setup_computer, .start_computer, .stop_computer, .pause_computer, .resume_computer, .drop_computer => {},
            .update_network_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
            .restore_checkpoint, .fork_computer, .open_link, .open_link_and_callback, .open_port, .close_port => {},
        }
    }

    /// Writes the events one input put out, at the wall time its slot of the log holds, and
    /// makes them durable.
    pub fn record(self: *Recording, state: *const core.State, range: core.EventRange, wall_ns: i64) (WriteError || OpenError)!void {
        try self.recordInput(state, range, false, wall_ns);
    }

    /// The number of the last engine event `scope` holds, 0 when it holds none.
    pub fn lastEngineEvent(scope: *const recorder.Scope) u64 {
        return scope.last_engine_event;
    }

    fn recordInput(self: *Recording, state: *const core.State, range: core.EventRange, catching_up: bool, wall_ns: i64) (WriteError || OpenError)!void {
        const first = range.first;
        const last = range.last;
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
        self.tick += 1;
        var touched: std.ArrayList(*recorder.Scope) = .empty;
        defer touched.deinit(self.gpa);
        var dropped: std.ArrayList(u64) = .empty;
        defer dropped.deinit(self.gpa);
        seq = first;
        while (seq <= last) : (seq += 1) {
            const r = state.ring.get(seq) orelse continue;
            const computer = self.computerOf(&r.event);
            if (computer) |c| {
                const scope = try self.scopeFor(c);
                try self.used.put(self.gpa, c, self.tick);
                if (!catching_up or scope.last_engine_event < seq) {
                    try self.writeEvent(scope, wall_ns, seq, &r.event, finished);
                    try addTouched(self.gpa, &touched, scope);
                }
            }
            if (!catching_up or self.engine_scope.last_engine_event < seq) {
                try self.writeEvent(&self.engine_scope, wall_ns, seq, &r.event, finished);
                try addTouched(self.gpa, &touched, &self.engine_scope);
            }
            switch (r.event) {
                .computer_dropped => |e| try dropped.append(self.gpa, @backingInt(e.computer)),
                .computer_checkpoint => |e| _ = self.labels.remove(@backingInt(e.checkpoint)),
                .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
            }
            try self.learn(&r.event);
        }
        for (touched.items) |s| s.commit() catch |err| switch (err) {
            error.WriteFailed, error.LineTooLong => return error.WriteFailed,
            error.OutOfMemory => return error.OutOfMemory,
        };
        // A dropped computer's record is only read from now on: its file is closed.
        for (dropped.items) |c| {
            if (self.computers.get(c)) |s| s.closeFd();
            _ = self.used.remove(c);
        }
        self.boundOpenFiles();
    }

    /// Closes the files of the scopes written longest ago, past `open_scopes_max`.
    fn boundOpenFiles(self: *Recording) void {
        var open_files: usize = 0;
        for (self.computers.values()) |s| open_files += @intFromBool(s.fd >= 0);
        while (open_files > open_scopes_max) : (open_files -= 1) {
            var oldest: ?*recorder.Scope = null;
            var oldest_tick: u64 = std.math.maxInt(u64);
            for (self.computers.keys(), self.computers.values()) |c, s| {
                if (s.fd < 0) continue;
                const t = self.used.get(c) orelse 0;
                if (t < oldest_tick) {
                    oldest_tick = t;
                    oldest = s;
                }
            }
            (oldest orelse return).closeFd();
        }
    }

    fn addTouched(gpa: std.mem.Allocator, list: *std.ArrayList(*recorder.Scope), s: *recorder.Scope) error{OutOfMemory}!void {
        for (list.items) |t| if (t == s) return;
        try list.append(gpa, s);
    }

    fn writeEvent(self: *Recording, scope: *recorder.Scope, wall_ns: i64, seq: u64, event: *const api.Event, finished: ?OpInfo) WriteError!void {
        const Fields = struct {
            event: *const api.Event,
            finished: ?OpInfo,
            labels: *const std.AutoHashMapUnmanaged(u64, api.Label),
            filter: json.Filter,

            pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
                try writeEventFields(jw, f.event, f.filter);
                switch (f.event.*) {
                    .computer_checkpoint => |e| {
                        const kind: ?api.OperationKind = if (f.finished) |o| o.kind else null;
                        try jw.objectField("taken");
                        try jw.write(if (kind) |k| takes(k) else false);
                        try jw.objectField("label");
                        if (f.labels.get(@backingInt(e.checkpoint))) |*l| try json.writeString(jw, l.slice(), f.filter) else try jw.write(null);
                    },
                    .session_registered, .session_evicted, .call_refused, .computer_added, .computer_state, .computer_dropped, .network_mode, .host_allowed, .host_revoked, .secret_added, .secret_host, .secret_attached, .secret_detached, .secret_deleted, .link_requested, .link_resolved, .port_opening, .port_state, .port_closed, .operation_started, .operation_finished => {},
                }
            }
        };
        scope.append(wall_ns, .fact, @tagName(std.meta.activeTag(event.*)), .{ .engine_event = .{ .seq = seq, .history = self.history } }, Fields{
            .event = event,
            .finished = finished,
            .labels = &self.labels,
            .filter = self.filter(),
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
            .operation_finished => |e| {
                _ = self.ops.remove(@backingInt(e.op));
                if (self.checkpoint_ops.fetchRemove(@backingInt(e.op))) |kv| _ = self.labels.remove(kv.value);
            },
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

/// An event's own fields, after `kind`, named as `lineFieldName` says, their string values
/// through `filter`.
pub fn writeEventFields(jw: *json.Stringify, event: *const api.Event, filter: ?json.Filter) json.Error!void {
    const u = @typeInfo(api.Event).@"union";
    const tag = std.meta.activeTag(event.*);
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(api.Event, name)) {
            const payload = &@field(event.*, name);
            const s = @typeInfo(F).@"struct";
            inline for (s.field_names, s.field_types) |fname, FT| {
                try jw.objectField(comptime lineFieldName(fname, FT));
                try json.writeFiltered(jw, FT, &@field(payload.*, fname), filter);
            }
        }
    }
}

/// A decimal number as the engine writes one: digits only, with no sign and no leading zero; null
/// for anything else, so no two names read as one number.
pub fn parseU64(text: []const u8) ?u64 {
    if (text.len == 0 or (text.len > 1 and text[0] == '0')) return null;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(u64, text, 10) catch |err| switch (err) {
        error.Overflow => null,
        // Every byte is a digit.
        error.InvalidCharacter => null,
    };
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const SimSys = io.sim_sys.SimSys;

/// A line's own field, for lines a test writes.
const Note = struct {
    n: u64,

    pub fn writeFields(f: @This(), jw: *json.Stringify) json.Error!void {
        try jw.objectField("n");
        try jw.write(f.n);
    }
};

const test_history: u128 = 0x5eed;

test "a history's directory found after a stop is made durable before a line is written in it" {
    var sim: SimSys = .init(testing.allocator, .{});
    defer sim.deinit();
    const ops = sim.ops();
    var vault = try secret_vault.Vault.init(testing.allocator);
    defer vault.deinit();
    {
        // A run makes the history's directory, and stops before its entry is flushed.
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        sim.op_calls = .initFill(0);
        sim.fault = .{ .at = 1, .op = .flush_dir, .effect = .fail };
        try testing.expectError(error.WriteFailed, Recording.open(testing.allocator, &dir, &vault, test_history));
        sim.fault = null;
    }
    {
        // The next run, on the same machine, finds the directory, writes a line and commits it.
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var rec = try Recording.open(testing.allocator, &dir, &vault, test_history);
        defer rec.close();
        try rec.engine_scope.append(1_764_288_000_000_000_000, .fact, "note", .{ .outside = "test" }, Note{ .n = 1 });
        try rec.engine_scope.commit();
    }
    // The machine stops: what was committed is there after it.
    sim.crash();
    sim.restart();
    {
        var dir = try datadir.openWithSys(&ops, "/data");
        defer dir.release();
        var rec = try Recording.open(testing.allocator, &dir, &vault, test_history);
        defer rec.close();
        try testing.expectEqual(@as(?u64, 1), if (rec.engine_scope.head()) |h| h.seq else null);
        try testing.expectEqual(recorder.Outcome.intact, (try rec.engine_scope.verify()).outcome);
    }
    try sim.expectNoLeaks();
}
