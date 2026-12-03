//! `silo-e2e-engine`: the engine's loop with a mock driver, for the Mac app's end-to-end tests.
//! It runs the real `loop.Engine` on the real socket of a data directory, so a client speaks
//! protocol v1 to it as to `silo-engine`; only the driver is `drivers.MockDriver`, which completes
//! every effect. It is built by `zig build e2e-engine` alone and never ships.
//!
//! ```
//! silo-e2e-engine --data <dir> [--exit-on-eof]
//! ```
//!
//! `--data` is required: the harness never falls back to `$SILO_DATA` or a directory under
//! `$HOME`, so a test can never reach the owner's data. SIGTERM and SIGINT stop it cleanly. It
//! prints `silo-e2e-engine: ready <dir>` on stderr once its socket listens. With `--exit-on-eof`
//! the end of standard input stops it too, so a test runner that dies leaves no harness behind;
//! without it, the engine keeps running at the end of standard input until a signal.
//!
//! A test drives what no client can on standard input, one command a line, and reads one answer a
//! line on standard output, `ok` or `err <reason>`:
//!
//! ```
//! link <computer> <url>                          a program inside asks to open a link
//! record <computer> fact|report <kind> <json>      a line of the computer's record from outside
//! stop                                             stop the engine cleanly
//! ```
//!
//! `stop` is answered `ok` before the engine stops. The data directory is free for another engine
//! only once the process has exited: a test that starts again on the same `--data` waits for the
//! exit, not for the answer.
//!
//! No call of the engine but `requestStop` may be made from another thread while its loop runs.
//! So a command waits for the loop to return between two of its turns, runs on the thread that
//! owns the loop, and lets the loop carry on: the connections, the state and the record are the
//! loop's own throughout.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const drivers = @import("drivers");
const recorder = @import("recorder");
const loop = @import("loop");

const api = engine.api;
const core = engine.core;
const sys = io.sys;
const json = io.json;

/// The longest command line taken, without its newline; a longer one is refused whole.
pub const line_max = 64 * 1024;

/// The deepest a payload nests, counting itself: far below what a line's writer holds and what
/// an export reads.
pub const payload_depth_max = 16;

/// Why a command was refused, as its answer names it.
pub const Refusal = enum {
    unknown_command,
    missing_argument,
    extra_argument,
    invalid_computer,
    invalid_is,
    invalid_kind,
    invalid_url,
    invalid_link,
    invalid_payload,
    reserved_field,
    secret_in_line,
    unknown_computer,
    observations_full,
    line_too_long,
    stopping,
    clock_failed,
    write_failed,
    out_of_memory,
};

// ---------------------------------------------------------------------------------------------
// The command line
// ---------------------------------------------------------------------------------------------

pub const Run = struct {
    data: []const u8,
    /// Stop at the end of standard input.
    exit_on_eof: bool = false,
};

/// What the program's arguments ask for.
pub const Args = union(enum) {
    run: Run,
    /// No `--data`: the harness has no default directory.
    missing_data,
    /// `--data` with nothing after it.
    data_without_dir,
    /// An argument the program does not take.
    unknown: []const u8,
};

/// Reads the arguments after the program's name, from `it`, which has `next() ?[]const u8`.
pub fn parseArgs(it: anytype) Args {
    var data: ?[]const u8 = null;
    var exit_on_eof = false;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--data")) {
            data = it.next() orelse return .data_without_dir;
        } else if (std.mem.eql(u8, arg, "--exit-on-eof")) {
            exit_on_eof = true;
        } else {
            return .{ .unknown = arg };
        }
    }
    return .{ .run = .{ .data = data orelse return .missing_data, .exit_on_eof = exit_on_eof } };
}

// ---------------------------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------------------------

pub const Link = struct {
    computer: u64,
    url: []const u8,
};

pub const Record = struct {
    computer: u64,
    is: recorder.Is,
    kind: []const u8,
    /// The line's own fields, as one JSON object.
    payload: []const u8,
};

pub const Command = union(enum) {
    /// A blank line: no answer.
    empty,
    stop,
    link: Link,
    record: Record,
};

pub const Parsed = union(enum) {
    command: Command,
    refused: Refusal,
};

/// The kinds of fact a computer's record takes from outside: what it did, seen from outside.
const fact_kinds = [_][]const u8{ "model_call", "tool_call", "file_change", "host_reached", "gap" };

/// The fields every record line carries, which a payload may not name again.
const reserved_fields = [_][]const u8{ "v", "seq", "prev", "time", "computer", "source", "is", "kind" };

/// The words of a command line, split on spaces, and what is left after them.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn skipSpaces(w: *Words) void {
        while (w.at < w.text.len and w.text[w.at] == ' ') w.at += 1;
    }

    fn next(w: *Words) ?[]const u8 {
        w.skipSpaces();
        if (w.at == w.text.len) return null;
        const start = w.at;
        while (w.at < w.text.len and w.text[w.at] != ' ') w.at += 1;
        return w.text[start..w.at];
    }

    fn rest(w: *Words) []const u8 {
        w.skipSpaces();
        return std.mem.trimEnd(u8, w.text[w.at..], " ");
    }
};

/// Reads one command line, without its newline. It reads no state: what depends on the engine,
/// as whether the computer exists, is decided when the command runs.
pub fn parseCommand(raw: []const u8) Parsed {
    const line = std.mem.trimEnd(u8, raw, "\r");
    var w: Words = .{ .text = line };
    const verb = w.next() orelse return .{ .command = .empty };
    if (std.mem.eql(u8, verb, "stop")) {
        if (w.next() != null) return .{ .refused = .extra_argument };
        return .{ .command = .stop };
    }
    if (std.mem.eql(u8, verb, "link")) {
        const computer = parseComputer(w.next() orelse return .{ .refused = .missing_argument }) orelse return .{ .refused = .invalid_computer };
        const url = w.next() orelse return .{ .refused = .missing_argument };
        if (!core.input.validUrl(url) or url.len > api.Url.capacity) return .{ .refused = .invalid_url };
        // The engine reads a callback port from the URL's `redirect_uri`, never from beside it.
        if (w.next() != null) return .{ .refused = .extra_argument };
        return .{ .command = .{ .link = .{ .computer = computer, .url = url } } };
    }
    if (std.mem.eql(u8, verb, "record")) {
        const computer = parseComputer(w.next() orelse return .{ .refused = .missing_argument }) orelse return .{ .refused = .invalid_computer };
        const is_word = w.next() orelse return .{ .refused = .missing_argument };
        const is: recorder.Is = if (std.mem.eql(u8, is_word, "fact")) .fact else if (std.mem.eql(u8, is_word, "report")) .report else return .{ .refused = .invalid_is };
        const kind = w.next() orelse return .{ .refused = .missing_argument };
        if (!validKind(is, kind)) return .{ .refused = .invalid_kind };
        const payload = w.rest();
        if (payload.len == 0) return .{ .refused = .missing_argument };
        return .{ .command = .{ .record = .{ .computer = computer, .is = is, .kind = kind, .payload = payload } } };
    }
    return .{ .refused = .unknown_command };
}

/// A number written in ASCII decimal digits only: `parseInt` alone also takes a sign and `_`.
fn parseDecimal(comptime T: type, word: []const u8) ?T {
    if (word.len == 0) return null;
    for (word) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(T, word, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => null,
    };
}

/// A computer's id: a decimal number above 0.
fn parseComputer(word: []const u8) ?u64 {
    const n = parseDecimal(u64, word) orelse return null;
    return if (n == 0) null else n;
}

/// A fact takes only the kinds a computer's record holds from outside; a report any lower-case
/// name, as a program inside names what it reports. Neither takes a kind the engine writes for
/// its own events.
fn validKind(is: recorder.Is, kind: []const u8) bool {
    switch (is) {
        .fact => {
            for (fact_kinds) |k| if (std.mem.eql(u8, k, kind)) return true;
            return false;
        },
        .report => return validName(kind) and !isEngineEvent(kind),
    }
}

/// Whether `kind` names one of the engine's events, as its own record lines do.
fn isEngineEvent(kind: []const u8) bool {
    for (std.meta.fieldNames(api.Event)) |name| {
        if (std.mem.eql(u8, name, kind)) return true;
    }
    return false;
}

/// A name of 1 to 64 lower-case letters, digits and `_`, starting with a letter.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isLower(name[0])) return false;
    for (name) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    }
    return true;
}

/// Why a payload, parsed, cannot be the fields of a record line, or null when it can: it must be
/// an object, name none of the fields every line carries, hold only names of letters, digits and
/// `_` as keys, only numbers a line holds exactly, and nest at most `payload_depth_max` deep.
pub fn checkPayload(v: *const std.json.Value) ?Refusal {
    const object = switch (v.*) {
        .object => |*o| o,
        .null, .bool, .integer, .float, .number_string, .string, .array => return .invalid_payload,
    };
    for (object.keys()) |k| {
        for (reserved_fields) |r| if (std.mem.eql(u8, r, k)) return .reserved_field;
    }
    return if (payloadValid(v, 1)) null else .invalid_payload;
}

/// Whether `v`, at nesting `depth` (the payload itself is 1), can be written to a line.
fn payloadValid(v: *const std.json.Value, depth: usize) bool {
    switch (v.*) {
        .null, .bool, .integer, .float, .string => return true,
        // A number past what a line holds exactly would be written changed.
        .number_string => return false,
        .array => |*a| {
            if (depth > payload_depth_max) return false;
            for (a.items) |*item| if (!payloadValid(item, depth + 1)) return false;
            return true;
        },
        .object => |*o| {
            if (depth > payload_depth_max) return false;
            for (o.keys(), o.values()) |k, *item| {
                if (!validKey(k) or !payloadValid(item, depth + 1)) return false;
            }
            return true;
        },
    }
}

/// Keys are kept to names: they are written as they are, never through the secret filter.
fn validKey(k: []const u8) bool {
    if (k.len == 0 or k.len > 64) return false;
    for (k) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    return true;
}

/// The fields of a payload, written after the ones every line carries. Every string value goes
/// through the record's filter, which takes a secret's value out as it does for the engine's own
/// lines.
const PayloadFields = struct {
    object: *const std.json.ObjectMap,
    filter: json.Filter,

    pub fn writeFields(f: PayloadFields, jw: *json.Stringify) json.Error!void {
        for (f.object.keys(), f.object.values()) |k, *v| {
            try jw.objectField(k);
            try writeValue(jw, v, f.filter);
        }
    }
};

fn writeValue(jw: *json.Stringify, v: *const std.json.Value, filter: json.Filter) json.Error!void {
    switch (v.*) {
        .null => try jw.write(null),
        .bool => |b| try jw.write(b),
        .integer => |i| try jw.write(i),
        .float => |x| try jw.write(x),
        // `checkPayload` refused it before the line was begun.
        .number_string => return error.WriteFailed,
        .string => |s| try json.writeString(jw, s, filter),
        .array => |*a| {
            try jw.beginArray();
            for (a.items) |*item| try writeValue(jw, item, filter);
            try jw.endArray();
        },
        .object => |*o| {
            try jw.beginObject();
            for (o.keys(), o.values()) |k, *item| {
                try jw.objectField(k);
                try writeValue(jw, item, filter);
            }
            try jw.endObject();
        },
    }
}

// ---------------------------------------------------------------------------------------------
// The harness
// ---------------------------------------------------------------------------------------------

/// A command handed to the thread that owns the loop, and its answer.
const Job = struct {
    what: union(enum) {
        link: Link,
        record: struct { computer: u64, is: recorder.Is, kind: []const u8, payload: *const std.json.Value },
    },
    /// Null when the command was done.
    refused: ?Refusal = null,
    done: std.atomic.Value(bool) = .init(false),

    fn finish(job: *Job, refused: ?Refusal) void {
        job.refused = refused;
        job.done.store(true, .release);
    }
};

/// What a command line is answered with.
pub const Reply = union(enum) {
    /// A blank line: nothing is written.
    silent,
    ok,
    refused: Refusal,
    /// `stop`: answered `ok`, then the engine is asked to stop and no command is read after it.
    stopped,
};

pub const Harness = struct {
    gpa: std.mem.Allocator,
    engine: *loop.Engine,
    mock: *drivers.MockDriver,
    /// Guards `job` and `closed`, between the thread that reads commands and the one that owns
    /// the loop. The engine is freed only with it held, after `closed` is set.
    gate: sys.Mutex = .{},
    job: ?*Job = null,
    /// Set before the engine is freed: no command reaches it after.
    closed: bool = false,
    /// Set by a signal or `stop`: the loop does not carry on once it returns.
    stopping: std.atomic.Value(bool) = .init(false),

    /// Starts the engine on `data` with `mock` as its driver. Its loop runs in `serve`.
    pub fn start(gpa: std.mem.Allocator, data: []const u8, mock: *drivers.MockDriver) (loop.StartError || error{OutOfMemory})!*Harness {
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        h.* = .{ .gpa = gpa, .engine = undefined, .mock = mock };
        h.engine = try loop.Engine.start(gpa, .{ .data = data, .driver = mock.driver() });
        return h;
    }

    /// Asks the harness to stop. It only stores and writes to the engine's wake pipe, so a
    /// signal handler may call it; the engine must not have been freed.
    pub fn requestStop(h: *Harness) void {
        h.stopping.store(true, .release);
        h.engine.requestStop();
    }

    /// Asks the harness to stop from a thread other than the loop's: nothing once it is closed.
    /// Whether it was asked.
    fn requestStopUnlessClosed(h: *Harness) bool {
        h.gate.lock();
        defer h.gate.unlock();
        if (h.closed) return false;
        h.requestStop();
        return true;
    }

    fn isClosed(h: *Harness) bool {
        h.gate.lock();
        defer h.gate.unlock();
        return h.closed;
    }

    /// Runs the loop until a stop is asked for, running each command between two of its turns.
    ///
    /// Each `run` after the first hands the effects still under way to the driver again, as the
    /// engine does after a restart. The mock driver answers them again, and the core ignores an
    /// answer to an effect no longer under way. The sink keeps a place for one answer to each
    /// operation that can be under way, so a pause with more than half of them under way and
    /// their answers not yet taken would fill it.
    pub fn serve(h: *Harness) loop.RunError!void {
        while (true) {
            try h.engine.run();
            if (h.stopping.load(.acquire)) return;
            if (h.takeJob()) |job| h.runJob(job);
            // A stop asked for while the loop was not running is seen here; one asked after this
            // makes the next run return at once.
            if (h.stopping.load(.acquire)) return;
        }
    }

    /// Takes the command waiting, if any, and lets the loop run again. The loop's stop flag is
    /// cleared under the gate: a command handed over after this asks for its own stop.
    fn takeJob(h: *Harness) ?*Job {
        h.gate.lock();
        defer h.gate.unlock();
        const job = h.job;
        h.job = null;
        h.engine.stop_requested.store(false, .release);
        return job;
    }

    /// Runs a command on the thread that owns the loop, while the loop is not running.
    fn runJob(h: *Harness, job: *Job) void {
        const st = h.engine.state();
        const computer = switch (job.what) {
            .link => |l| l.computer,
            .record => |r| r.computer,
        };
        if (!hasComputer(st, computer)) return job.finish(.unknown_computer);
        switch (job.what) {
            .link => |l| job.finish(h.observeLink(l)),
            .record => |r| job.finish(h.writeRecord(r.computer, r.is, r.kind, r.payload)),
        }
    }

    /// Hands the link to the engine as the driver's observation, once it passes the checks the
    /// engine makes of every input, so `ok` means the engine takes it. A secret's value in the
    /// URL is taken out by the engine, as for any driver.
    fn observeLink(h: *Harness, l: Link) ?Refusal {
        const url = api.Url.init(l.url) catch |err| switch (err) {
            error.TooLong => return .invalid_url,
        };
        // The program is inside the computer's current run: its helper's generation is the row's.
        const observation: core.input.RawObservation = .{ .link_requested = .{ .computer = @fromBackingInt(l.computer), .helper_gen = helperGenOf(h.engine.state(), l.computer), .url = url } };
        const raw: core.input.Raw = .{ .observation = observation };
        _ = core.input.validate(&raw) catch |err| switch (err) {
            error.InvalidInput, error.InvalidHost, error.VersionUnsupported => return .invalid_link,
        };
        h.mock.observe(observation) catch |err| switch (err) {
            error.Full => return .observations_full,
            error.NoSink => return .stopping,
        };
        return null;
    }

    /// Writes one line to the computer's record, through the engine's own scope of it, and makes
    /// it durable before the command is answered. String values have a secret's value taken out;
    /// a line that holds one anywhere else (a key, the kind, a number) is refused.
    fn writeRecord(h: *Harness, computer: u64, is: recorder.Is, kind: []const u8, payload: *const std.json.Value) ?Refusal {
        const recording = &h.engine.rt.recording;
        const fields: PayloadFields = .{ .object = &payload.object, .filter = recording.filter() };
        if (h.engine.rt.vault.appearsIn(kind)) return .secret_in_line;
        switch (h.holdsSecret(fields)) {
            .clear => {},
            .secret => return .secret_in_line,
            .out_of_memory => return .out_of_memory,
        }
        const scope = recording.scopeFor(computer) catch |err| switch (err) {
            error.OutOfMemory => return .out_of_memory,
            error.Damaged, error.VersionUnsupported, error.WriteFailed, error.ReadFailed, error.NameTooLong => return .write_failed,
        };
        const now = h.engine.ops.wallNs() catch |err| switch (err) {
            error.ClockFailed => return .clock_failed,
        };
        // A scope's lines never go back in time, even when the wall clock does.
        const time_ns = @max(now, scope.last_time_ns orelse now);
        scope.append(time_ns, kind, switch (is) {
            .fact => .{ .outside_fact = .boundary },
            .report => .{ .inside_report = .probe },
        }, fields) catch |err| switch (err) {
            error.OutOfMemory => return .out_of_memory,
            error.LineTooLong => return .line_too_long,
            error.WriteFailed => return .write_failed,
        };
        scope.commit() catch |err| switch (err) {
            error.OutOfMemory => return .out_of_memory,
            error.LineTooLong, error.WriteFailed => return .write_failed,
        };
        return null;
    }

    /// Whether `fields`, written as the line would hold them, still hold a secret's value.
    fn holdsSecret(h: *Harness, fields: PayloadFields) enum { clear, secret, out_of_memory } {
        var aw: std.Io.Writer.Allocating = .init(h.gpa);
        defer {
            std.crypto.secureZero(u8, aw.writer.buffer);
            aw.deinit();
        }
        var jw: json.Stringify = .{ .writer = &aw.writer };
        writeObject(&jw, fields) catch |err| switch (err) {
            error.WriteFailed => return .out_of_memory,
        };
        return if (h.engine.rt.vault.appearsIn(aw.written())) .secret else .clear;
    }

    /// Hands `job` to the thread that owns the loop and waits for its answer.
    fn submit(h: *Harness, job: *Job) ?Refusal {
        {
            h.gate.lock();
            defer h.gate.unlock();
            if (h.closed or h.stopping.load(.acquire)) return .stopping;
            h.job = job;
            // Under the gate: the engine is not freed before the gate is let go.
            h.engine.requestStop();
        }
        while (!job.done.load(.acquire)) sys.sleepMs(1);
        return job.refused;
    }

    /// Runs one command line, from the thread that reads them. A `stop` is only answered here:
    /// `control` asks the engine to stop once the answer is written.
    pub fn command(h: *Harness, line: []const u8) Reply {
        const cmd = switch (parseCommand(line)) {
            .command => |c| c,
            .refused => |r| return .{ .refused = r },
        };
        switch (cmd) {
            .empty => return .silent,
            .stop => return if (h.isClosed()) .{ .refused = .stopping } else .stopped,
            .link => |l| {
                var job: Job = .{ .what = .{ .link = l } };
                return answerOf(h.submit(&job));
            },
            .record => |r| {
                var parsed = std.json.parseFromSlice(std.json.Value, h.gpa, r.payload, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return .{ .refused = .out_of_memory },
                    else => return .{ .refused = .invalid_payload },
                };
                defer parsed.deinit();
                if (checkPayload(&parsed.value)) |refused| return .{ .refused = refused };
                var job: Job = .{ .what = .{ .record = .{ .computer = r.computer, .is = r.is, .kind = r.kind, .payload = &parsed.value } } };
                return answerOf(h.submit(&job));
            },
        }
    }

    /// Reads command lines from `in_fd` and answers each on `out_fd`, until `stop`, the end of
    /// the input, or an answer that cannot be written. With `exit_on_eof`, the end of the input
    /// stops the engine.
    pub fn control(h: *Harness, in_fd: sys.Fd, out_fd: sys.Fd, exit_on_eof: bool) void {
        const reader = h.gpa.create(LineReader) catch |err| switch (err) {
            error.OutOfMemory => {
                if (exit_on_eof) _ = h.requestStopUnlessClosed();
                return;
            },
        };
        defer h.gpa.destroy(reader);
        reader.* = .{ .fd = in_fd };
        while (reader.next()) |got| {
            const reply: Reply = switch (got) {
                .line => |l| h.command(l),
                .too_long => .{ .refused = .line_too_long },
            };
            var buf: [64]u8 = undefined;
            const text = switch (reply) {
                .silent => continue,
                .ok, .stopped => "ok\n",
                .refused => |r| std.fmt.bufPrint(&buf, "err {s}\n", .{@tagName(r)}) catch |err| switch (err) {
                    error.NoSpaceLeft => "err\n",
                },
            };
            // The answer to `stop` is written before the engine is asked to stop, so it is out
            // before the process can end.
            const written = if (sys.writeAll(out_fd, text)) |_| true else |err| switch (err) {
                error.WriteFailed => false,
            };
            switch (reply) {
                .stopped => {
                    _ = h.requestStopUnlessClosed();
                    return;
                },
                .silent, .ok, .refused => {},
            }
            if (!written) return;
        }
        if (exit_on_eof) _ = h.requestStopUnlessClosed();
    }

    /// Frees the engine, cleanly or as a crash, and answers a command still waiting. Commands
    /// that come after are refused: the harness itself stays until `destroy`.
    pub fn close(h: *Harness, how: enum { clean, crash }) void {
        h.gate.lock();
        defer h.gate.unlock();
        h.closed = true;
        h.stopping.store(true, .release);
        if (h.job) |job| job.finish(.stopping);
        h.job = null;
        switch (how) {
            .clean => h.engine.deinit(.clean),
            .crash => h.engine.deinit(.crash),
        }
    }

    /// Frees the harness, once no thread reads commands into it.
    pub fn destroy(h: *Harness) void {
        h.gpa.destroy(h);
    }
};

fn writeObject(jw: *json.Stringify, fields: PayloadFields) json.Error!void {
    try jw.beginObject();
    try fields.writeFields(jw);
    try jw.endObject();
}

fn answerOf(refused: ?Refusal) Reply {
    return if (refused) |r| .{ .refused = r } else .ok;
}

/// The generation of the helper `computer` runs under; 0 before its first start.
fn helperGenOf(st: *const core.State, computer: u64) u32 {
    for (st.computers.constSlice()) |*row| {
        if (@backingInt(row.id) == computer) return row.helper_gen;
    }
    return 0;
}

fn hasComputer(st: *const core.State, computer: u64) bool {
    for (st.computers.constSlice()) |*row| {
        if (@backingInt(row.id) == computer) return true;
    }
    return false;
}

/// Reads lines from a descriptor, each without its newline, waiting when the descriptor does
/// not. A line longer than `line_max` is skipped to its end and reported as too long; the last
/// line counts without a newline.
const LineReader = struct {
    fd: sys.Fd,
    /// A whole line of `line_max` bytes and its newline.
    buf: [line_max + 1]u8 = undefined,
    len: usize = 0,
    /// Bytes at the front of `buf` that the last line handed out held, dropped on the next read.
    used: usize = 0,
    eof: bool = false,

    const Got = union(enum) { line: []const u8, too_long };

    fn next(r: *LineReader) ?Got {
        if (r.used > 0) {
            std.mem.copyForwards(u8, r.buf[0 .. r.len - r.used], r.buf[r.used..r.len]);
            r.len -= r.used;
            r.used = 0;
        }
        var skipping = false;
        while (true) {
            if (std.mem.indexOfScalar(u8, r.buf[0..r.len], '\n')) |nl| {
                r.used = nl + 1;
                if (skipping) return .too_long;
                return .{ .line = r.buf[0..nl] };
            }
            if (r.eof) {
                if (skipping or r.len > line_max) {
                    r.len = 0;
                    return .too_long;
                }
                if (r.len == 0) return null;
                r.used = r.len;
                return .{ .line = r.buf[0..r.len] };
            }
            if (r.len == r.buf.len) {
                skipping = true;
                r.len = 0;
            }
            const rc = std.c.read(r.fd, r.buf[r.len..].ptr, r.buf.len - r.len);
            if (rc < 0) switch (std.c.errno(rc)) {
                .INTR => continue,
                .AGAIN => {
                    var pfd = [1]std.c.pollfd{.{ .fd = r.fd, .events = std.c.POLL.IN, .revents = 0 }};
                    _ = std.c.poll(&pfd, 1, -1);
                    continue;
                },
                else => {
                    r.eof = true;
                    continue;
                },
            };
            if (rc == 0) {
                r.eof = true;
                continue;
            }
            r.len += @intCast(rc);
        }
    }
};

// ---------------------------------------------------------------------------------------------
// The program
// ---------------------------------------------------------------------------------------------

/// The harness signals stop. Null before it starts and before its engine is freed; the handlers
/// are reset before then too, and the reader thread never takes these signals, so no handler
/// reaches a freed engine.
var signal_harness: ?*Harness = null;

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    if (signal_harness) |h| h.requestStop();
}

fn setStopSignals(handler: ?std.posix.Sigaction.handler_fn) void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
}

/// Resets SIGTERM and SIGINT to what they do by default, then forgets the harness.
fn releaseStopSignals() void {
    setStopSignals(std.posix.SIG.DFL);
    signal_harness = null;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch |err| switch (err) {
        error.NoSpaceLeft => return,
    };
    sys.writeAll(std.c.STDERR_FILENO, text) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

const usage = "usage: silo-e2e-engine --data <dir> [--exit-on-eof]";

pub fn main(init: std.process.Init.Minimal) u8 {
    var it = init.args.iterate();
    _ = it.next();
    const run = switch (parseArgs(&it)) {
        .run => |r| r,
        .missing_data => {
            say("silo-e2e-engine: --data is required\n" ++ usage, .{});
            return 2;
        },
        .data_without_dir => {
            say("silo-e2e-engine: --data needs a directory\n" ++ usage, .{});
            return 2;
        },
        .unknown => |arg| {
            say("silo-e2e-engine: unknown argument {s}\n" ++ usage, .{arg});
            return 2;
        },
    };

    var mock: drivers.MockDriver = .{};
    const gpa = std.heap.c_allocator;
    const h = Harness.start(gpa, run.data, &mock) catch |err| {
        say("silo-e2e-engine: {s}", .{@errorName(err)});
        return 1;
    };
    signal_harness = h;
    setStopSignals(onSignal);
    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ignore, null);

    // The reader thread starts with SIGTERM and SIGINT blocked, and keeps them so: only this
    // thread, which frees the engine, ever runs their handler.
    var stop_signals = std.posix.sigemptyset();
    std.posix.sigaddset(&stop_signals, .TERM);
    std.posix.sigaddset(&stop_signals, .INT);
    var old_mask = std.posix.sigemptyset();
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &stop_signals, &old_mask);
    const spawned = std.Thread.spawn(.{}, Harness.control, .{ h, std.c.STDIN_FILENO, std.c.STDOUT_FILENO, run.exit_on_eof });
    std.posix.sigprocmask(std.posix.SIG.SETMASK, &old_mask, null);
    const reader = spawned catch |err| {
        say("silo-e2e-engine: {s}", .{@errorName(err)});
        releaseStopSignals();
        h.close(.clean);
        return 1;
    };
    // The reader may be waiting on standard input when the engine stops; the process ends with
    // it. The harness is never freed for the same reason: the reader may still hold it.
    reader.detach();

    say("silo-e2e-engine: ready {s}", .{run.data});
    const result = h.serve();
    releaseStopSignals();
    if (result) |_| {
        h.close(.clean);
        return 0;
    } else |err| {
        say("silo-e2e-engine: {s}", .{@errorName(err)});
        h.close(.crash);
        return 1;
    }
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

const testing = std.testing;
const support = @import("support");
const client_mod = @import("client");

const ArgList = struct {
    args: []const []const u8,
    at: usize = 0,

    fn next(self: *ArgList) ?[]const u8 {
        if (self.at == self.args.len) return null;
        defer self.at += 1;
        return self.args[self.at];
    }
};

fn parsedArgs(args: []const []const u8) Args {
    var list: ArgList = .{ .args = args };
    return parseArgs(&list);
}

test "the arguments: --data is required, --exit-on-eof is taken, nothing else is" {
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d" } }, parsedArgs(&.{ "--data", "/d" }));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/e" } }, parsedArgs(&.{ "--data", "/d", "--data", "/e" }));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .exit_on_eof = true } }, parsedArgs(&.{ "--data", "/d", "--exit-on-eof" }));
    try testing.expectEqualDeep(Args{ .run = .{ .data = "/d", .exit_on_eof = true } }, parsedArgs(&.{ "--exit-on-eof", "--data", "/d" }));
    // No default directory, ever: not $SILO_DATA, not one under $HOME.
    try testing.expectEqualDeep(Args.missing_data, parsedArgs(&.{}));
    try testing.expectEqualDeep(Args.missing_data, parsedArgs(&.{"--exit-on-eof"}));
    try testing.expectEqualDeep(Args.data_without_dir, parsedArgs(&.{"--data"}));
    try testing.expectEqualDeep(Args{ .unknown = "--verbose" }, parsedArgs(&.{"--verbose"}));
    try testing.expectEqualDeep(Args{ .unknown = "/d" }, parsedArgs(&.{"/d"}));
    try testing.expectEqualDeep(Args{ .unknown = "-x" }, parsedArgs(&.{ "--data", "/d", "-x" }));
}

fn expectRefused(want: Refusal, line: []const u8) !void {
    switch (parseCommand(line)) {
        .refused => |r| try testing.expectEqual(want, r),
        .command => {
            std.debug.print("taken: {s}\n", .{line});
            return error.TestUnexpectedResult;
        },
    }
}

fn expectCommand(want: Command, line: []const u8) !void {
    switch (parseCommand(line)) {
        .command => |c| try testing.expectEqualDeep(want, c),
        .refused => |r| {
            std.debug.print("refused {s}: {s}\n", .{ @tagName(r), line });
            return error.TestUnexpectedResult;
        },
    }
}

test "commands: link, record, stop, blank lines" {
    try expectCommand(.empty, "");
    try expectCommand(.empty, "   \r");
    try expectCommand(.stop, "stop");
    try expectCommand(.stop, "stop\r");
    try expectCommand(.{ .link = .{ .computer = 1, .url = "https://login.example.com/?a=b" } }, "link 1 https://login.example.com/?a=b");
    try expectCommand(.{ .link = .{ .computer = 7, .url = "https://login.example.com/?redirect_uri=http://127.0.0.1:8080/cb" } }, "link 7 https://login.example.com/?redirect_uri=http://127.0.0.1:8080/cb");
    // Only `https` to a public host opens.
    try expectRefused(.invalid_url, "link 7 http://127.0.0.1:8080/cb");
    try expectCommand(.{ .record = .{ .computer = 2, .is = .fact, .kind = "model_call", .payload = "{\"model\": \"m\", \"tokens\": 3}" } }, "record 2 fact model_call {\"model\": \"m\", \"tokens\": 3}");
    try expectCommand(.{ .record = .{ .computer = 2, .is = .report, .kind = "agent_summary", .payload = "{}" } }, "record 2 report agent_summary {}  ");
    for (fact_kinds) |k| {
        var buf: [64]u8 = undefined;
        try expectCommand(.{ .record = .{ .computer = 3, .is = .fact, .kind = k, .payload = "{}" } }, try std.fmt.bufPrint(&buf, "record 3 fact {s} {{}}", .{k}));
    }
}

test "commands: what is malformed is refused by name" {
    try expectRefused(.unknown_command, "launch 1");
    try expectRefused(.unknown_command, "LINK 1 https://a.example");
    try expectRefused(.extra_argument, "stop now");
    try expectRefused(.missing_argument, "link");
    try expectRefused(.missing_argument, "link 1");
    try expectRefused(.invalid_computer, "link 0 https://a.example");
    try expectRefused(.invalid_computer, "link c1 https://a.example");
    try expectRefused(.invalid_computer, "link -1 https://a.example");
    try expectRefused(.invalid_url, "link 1 ftp://a.example");
    try expectRefused(.invalid_url, "link 1 https://");
    // A callback port is read from the URL, never given beside it.
    try expectRefused(.extra_argument, "link 1 https://a.example 8080");
    try expectRefused(.extra_argument, "link 1 https://a.example 80 81");
    try expectRefused(.missing_argument, "record 1");
    try expectRefused(.missing_argument, "record 1 fact");
    try expectRefused(.missing_argument, "record 1 fact gap");
    try expectRefused(.missing_argument, "record 1 fact gap   ");
    try expectRefused(.invalid_is, "record 1 rumour gap {}");
    // A fact takes only the kinds seen from outside, never one of the engine's own events.
    try expectRefused(.invalid_kind, "record 1 fact computer_added {}");
    try expectRefused(.invalid_kind, "record 1 fact note {}");
    try expectRefused(.invalid_kind, "record 1 report Summary {}");
    try expectRefused(.invalid_kind, "record 1 report 9lives {}");
    try expectRefused(.invalid_computer, "record x fact gap {}");
    const long_url = "https://a.example/" ++ @as([api.Url.capacity]u8, @splat('a'));
    try expectRefused(.invalid_url, "link 1 " ++ long_url);
}

test "commands: a report never takes the name of one of the engine's events" {
    for (std.meta.fieldNames(api.Event)) |name| {
        var buf: [128]u8 = undefined;
        try expectRefused(.invalid_kind, try std.fmt.bufPrint(&buf, "record 1 report {s} {{}}", .{name}));
    }
    try expectCommand(.{ .record = .{ .computer = 1, .is = .report, .kind = "computer_note", .payload = "{}" } }, "record 1 report computer_note {}");
}

test "commands: numbers are ASCII decimal digits only" {
    for ([_][]const u8{ "+1", "1_0", "0x1", "1e3", "１" }) |n| {
        var buf: [64]u8 = undefined;
        try expectRefused(.invalid_computer, try std.fmt.bufPrint(&buf, "link {s} https://a.example", .{n}));
        try expectRefused(.invalid_computer, try std.fmt.bufPrint(&buf, "record {s} fact gap {{}}", .{n}));
    }
    try expectRefused(.invalid_computer, "link 18446744073709551616 https://a.example");
    try expectCommand(.{ .link = .{ .computer = 18446744073709551615, .url = "https://a.example" } }, "link 18446744073709551615 https://a.example");
}

fn payloadVerdict(text: []const u8) !?Refusal {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    return checkPayload(&parsed.value);
}

test "payloads: an object of named fields, none of a line's own, numbers kept exactly" {
    try testing.expectEqual(@as(?Refusal, null), try payloadVerdict("{}"));
    try testing.expectEqual(@as(?Refusal, null), try payloadVerdict("{\"model\":\"m\",\"tokens\":3,\"cost\":0.5,\"ok\":true,\"none\":null,\"files\":[\"a\",{\"path\":\"b\"}]}"));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict("[]"));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict("\"text\""));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict("3"));
    for (reserved_fields) |r| {
        var buf: [64]u8 = undefined;
        try testing.expectEqual(@as(?Refusal, .reserved_field), try payloadVerdict(try std.fmt.bufPrint(&buf, "{{\"{s}\":1}}", .{r})));
    }
    // Nested, a line's own names are only names.
    try testing.expectEqual(@as(?Refusal, null), try payloadVerdict("{\"call\":{\"kind\":\"x\"}}"));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict("{\"a b\":1}"));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict("{\"\":1}"));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict("{\"a\":{\"b-c\":1}}"));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict("{\"n\":123456789012345678901234567890}"));
}

/// A payload of `objects` objects, each but the last holding the next, with an array of `arrays`
/// arrays inside the deepest.
fn nested(buf: []u8, objects: usize, arrays: usize) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (0..objects) |_| try w.writeAll("{\"a\":");
    for (0..arrays) |_| try w.writeAll("[");
    try w.writeAll("1");
    for (0..arrays) |_| try w.writeAll("]");
    for (0..objects) |_| try w.writeAll("}");
    return w.buffered();
}

test "payloads: nesting deeper than payload_depth_max is refused" {
    var buf: [4096]u8 = undefined;
    // The payload itself is the first level; the value 1 is no level.
    try testing.expectEqual(@as(?Refusal, null), try payloadVerdict(try nested(&buf, payload_depth_max, 0)));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict(try nested(&buf, payload_depth_max + 1, 0)));
    try testing.expectEqual(@as(?Refusal, null), try payloadVerdict(try nested(&buf, 1, payload_depth_max - 1)));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict(try nested(&buf, 1, payload_depth_max)));
    try testing.expectEqual(@as(?Refusal, .invalid_payload), try payloadVerdict(try nested(&buf, 8, 300)));
}

/// A pipe of the test: what one end writes, the other reads.
const Pipe = struct {
    read_fd: sys.Fd,
    write_fd: sys.Fd,

    fn make() !Pipe {
        var fds: [2]sys.Fd = undefined;
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    fn closeWrite(p: *Pipe) void {
        if (p.write_fd >= 0) sys.close(p.write_fd);
        p.write_fd = -1;
    }

    fn close(p: *Pipe) void {
        p.closeWrite();
        sys.close(p.read_fd);
    }
};

fn writeLater(fd: sys.Fd, bytes: []const u8) void {
    // The reader is already waiting on a descriptor that does not wait.
    sys.sleepMs(20);
    sys.writeAll(fd, bytes) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

/// Writes `bytes` and closes the pipe's writing end, so the reader sees its end.
fn writeAndClose(p: *Pipe, bytes: []const u8) void {
    writeLater(p.write_fd, bytes);
    p.closeWrite();
}

test "the line reader: lines, a blank one, one of line_max bytes, one too long, a last one without newline" {
    var p = try Pipe.make();
    defer p.close();
    // A descriptor that does not wait: the reader waits for it itself.
    try testing.expect(std.c.fcntl(p.read_fd, std.c.F.SETFL, @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) >= 0);
    const exact: [line_max]u8 = @splat('y');
    const text = "one\n\nthree\n" ++ exact ++ "\n" ++ @as([line_max + 1]u8, @splat('x')) ++ "\nafter\nlast";
    const writer = try std.Thread.spawn(.{}, writeLater, .{ p.write_fd, @as([]const u8, text) });
    const r = try testing.allocator.create(LineReader);
    defer testing.allocator.destroy(r);
    r.* = .{ .fd = p.read_fd };
    try testing.expectEqualStrings("one", r.next().?.line);
    try testing.expectEqualStrings("", r.next().?.line);
    try testing.expectEqualStrings("three", r.next().?.line);
    try testing.expectEqualSlices(u8, &exact, r.next().?.line);
    try testing.expectEqual(LineReader.Got.too_long, r.next().?);
    try testing.expectEqualStrings("after", r.next().?.line);
    writer.join();
    p.closeWrite();
    try testing.expectEqualStrings("last", r.next().?.line);
    try testing.expect(r.next() == null);
}

test "the line reader: a last line past line_max without newline is too long" {
    var p = try Pipe.make();
    defer p.close();
    const writer = try std.Thread.spawn(.{}, writeAndClose, .{ &p, @as([]const u8, &@as([line_max + 1]u8, @splat('z'))) });
    defer writer.join();
    const r = try testing.allocator.create(LineReader);
    defer testing.allocator.destroy(r);
    r.* = .{ .fd = p.read_fd };
    try testing.expectEqual(LineReader.Got.too_long, r.next().?);
    try testing.expect(r.next() == null);
}

/// Reads one answer line from `fd`, waiting at most 5 seconds.
fn readAnswer(fd: sys.Fd, buf: []u8) ![]const u8 {
    var len: usize = 0;
    while (true) {
        var pfd = [1]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&pfd, 1, 5000) <= 0) return error.Timeout;
        const rc = std.c.read(fd, buf[len..].ptr, 1);
        if (rc <= 0) return error.Closed;
        if (buf[len] == '\n') return buf[0..len];
        len += 1;
        if (len == buf.len) return error.TooLong;
    }
}

fn expectAnswer(cmds: *Pipe, answers: *Pipe, line: []const u8, want: []const u8) !void {
    try sys.writeAll(cmds.write_fd, line);
    var buf: [128]u8 = undefined;
    const got = try readAnswer(answers.read_fd, &buf);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("{s} answered {s}, not {s}\n", .{ std.mem.trimEnd(u8, line, "\n"), got, want });
        return error.TestUnexpectedResult;
    }
}

const Served = struct {
    h: *Harness,
    result: loop.RunError!void = {},

    fn run(s: *Served) void {
        s.result = s.h.serve();
    }
};

fn linkCount(cl: *client_mod.Client) bool {
    const p = switch (cl.snapshot() catch return false) {
        .ok => |p| p,
        .refused => return false,
    };
    defer testing.allocator.destroy(p);
    return p.links.len == 1;
}

fn firstIs(cl: *client_mod.Client, state: api.ComputerState) bool {
    const p = switch (cl.snapshot() catch return false) {
        .ok => |p| p,
        .refused => return false,
    };
    defer testing.allocator.destroy(p);
    return p.computers.len > 0 and p.computers.items[0].state == state;
}

fn firstStopped(cl: *client_mod.Client) bool {
    return firstIs(cl, .stopped);
}

fn firstRunning(cl: *client_mod.Client) bool {
    return firstIs(cl, .running);
}

/// A harness serving on a thread of the test, its commands written on one pipe and answered on
/// another, and a client of its engine.
const Rig = struct {
    tmp: support.TmpDir,
    mock: drivers.MockDriver = .{},
    h: *Harness,
    served: Served,
    loop_thread: std.Thread,
    cmds: Pipe,
    answers: Pipe,
    reader: std.Thread,
    cl: *client_mod.Client,

    fn start(r: *Rig, name: []const u8, exit_on_eof: bool) !void {
        r.tmp = try support.TmpDir.make(name);
        r.mock = .{};
        r.h = try Harness.start(testing.allocator, r.tmp.path(), &r.mock);
        r.served = .{ .h = r.h };
        r.loop_thread = try std.Thread.spawn(.{}, Served.run, .{&r.served});
        r.cmds = try Pipe.make();
        r.answers = try Pipe.make();
        r.reader = try std.Thread.spawn(.{}, Harness.control, .{ r.h, r.cmds.read_fd, r.answers.write_fd, exit_on_eof });
        r.cl = try client_mod.Client.open(testing.allocator, r.tmp.path(), .{});
    }

    fn setup(r: *Rig, name: []const u8) !u64 {
        return switch (try r.cl.call(&.{ .computers = .{ .setup = .{ .name = try api.ComputerName.init(name), .network_mode = .limited } } })) {
            .accepted => |a| @backingInt(a.computer.computer),
            .refused => error.TestUnexpectedResult,
        };
    }

    /// Starts the first computer once it is set up, and waits until it runs: only a computer
    /// that runs asks for a link.
    fn startComputer(r: *Rig, id: u64) !void {
        try support.waitFor(5000, r.cl, firstStopped);
        switch (try r.cl.call(&.{ .computers = .{ .start = .{ .computer = @fromBackingInt(id) } } })) {
            .accepted => {},
            .refused => return error.TestUnexpectedResult,
        }
        try support.waitFor(5000, r.cl, firstRunning);
    }

    fn expect(r: *Rig, line: []const u8, want: []const u8) !void {
        try expectAnswer(&r.cmds, &r.answers, line, want);
    }

    /// Waits for the loop to have returned, checks the state, and frees everything.
    fn finish(r: *Rig) !void {
        r.loop_thread.join();
        r.cmds.closeWrite();
        r.reader.join();
        const result = r.served.result;
        const held = r.h.engine.state().check();
        r.h.close(.clean);
        r.h.destroy();
        r.cmds.close();
        r.answers.close();
        r.tmp.remove();
        try held;
        try result;
    }
};

test "the harness: a real engine on its socket takes link, record and stop from its commands" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.start("e2e", false);
    const id = try rig.setup("main");
    var line_buf: [256]u8 = undefined;

    // A link a program inside a running computer asked for reaches the state, as a driver's
    // observation does.
    try rig.startComputer(id);
    try rig.expect(try std.fmt.bufPrint(&line_buf, "link {d} https://login.example.com/auth?redirect_uri=http://localhost:8123/cb\n", .{id}), "ok");
    try support.waitFor(5000, rig.cl, linkCount);

    // A line from outside, and a report from inside, are written to the computer's record and
    // made durable: the report names its source inside the computer.
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact model_call {{\"model\":\"m-e2e\",\"tokens\":3}}\n", .{id}), "ok");
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} report agent_summary {{\"text\":\"Fixed the tests.\"}}\n", .{id}), "ok");
    var found: sys.PathBuf = undefined;
    try testing.expect(try support.findInFiles(gpa, rig.tmp.path(), "\"kind\":\"model_call\",\"model\":\"m-e2e\",\"tokens\":3", &found) != null);
    try testing.expect(try support.findInFiles(gpa, rig.tmp.path(), "\"inside\":\"probe\"},\"is\":\"report\",\"kind\":\"agent_summary\"", &found) != null);

    // What depends on the engine is refused by it; the loop carries on after each command.
    try rig.expect("record 999 fact gap {}\n", "err unknown_computer");
    try rig.expect("link 999 https://a.example\n", "err unknown_computer");
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact gap {{\"seq\":1}}\n", .{id}), "err reserved_field");
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact gap not json\n", .{id}), "err invalid_payload");
    try rig.expect("\nlaunch\n", "err unknown_command");
    // The engine still answers calls on its socket.
    try testing.expect(linkCount(rig.cl));
    rig.cl.close();

    try rig.expect("stop\n", "ok");
    try rig.finish();
}

test "the harness: a secret's value never reaches the record through a command" {
    const gpa = testing.allocator;
    var rig: Rig = undefined;
    try rig.start("e2e-secret", false);
    const id = try rig.setup("main");
    var hosts: api.SecretHosts = .{};
    try hosts.append(try api.Host.init("api.github.com"));
    const word = "zqsecretword77";
    const digits = "8675309123";
    for ([_][]const u8{ word, digits }, [_][]const u8{ "word", "digits" }) |value, name| {
        switch (try rig.cl.call(&.{ .secrets = .{ .add = .{ .name = try api.SecretName.init(name), .allowed_hosts = hosts, .value = try api.SecretValue.init(value) } } })) {
            .accepted => {},
            .refused => return error.TestUnexpectedResult,
        }
    }
    rig.cl.close();
    var line_buf: [256]u8 = undefined;

    // In a string value it is taken out, and the line is written.
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact model_call {{\"prompt\":\"use {s} now\",\"model\":\"m-secret\"}}\n", .{ id, word }), "ok");
    var found: sys.PathBuf = undefined;
    try testing.expect(try support.findInFiles(gpa, rig.tmp.path(), "\"model\":\"m-secret\"", &found) != null);
    // Anywhere else it is refused, and nothing is written.
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact tool_call {{\"{s}\":1}}\n", .{ id, word }), "err secret_in_line");
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact tool_call {{\"call\":{{\"{s}\":1}}}}\n", .{ id, word }), "err secret_in_line");
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} report {s} {{}}\n", .{ id, word }), "err secret_in_line");
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact gap {{\"n\":{s}}}\n", .{ id, digits }), "err secret_in_line");
    try rig.expect(try std.fmt.bufPrint(&line_buf, "record {d} fact gap {{\"n\":[1{s}]}}\n", .{ id, digits }), "err secret_in_line");
    try testing.expect(try support.findInFiles(gpa, rig.tmp.path(), word, &found) == null);
    try testing.expect(try support.findInFiles(gpa, rig.tmp.path(), digits, &found) == null);

    try rig.expect("stop\n", "ok");
    try rig.finish();
}

test "the harness: with --exit-on-eof the end of the commands stops the engine" {
    var rig: Rig = undefined;
    try rig.start("e2e-eof", true);
    rig.cl.close();
    rig.cmds.closeWrite();
    // The loop returns by itself: `finish` would wait for ever otherwise.
    try rig.finish();
}

test "the harness: a command waiting when the engine closes is answered, never left waiting" {
    const gpa = testing.allocator;
    const tmp = try support.TmpDir.make("e2e-close");
    defer tmp.remove();
    var mock: drivers.MockDriver = .{};
    const h = try Harness.start(gpa, tmp.path(), &mock);
    defer h.destroy();
    var cmds = try Pipe.make();
    defer cmds.close();
    var answers = try Pipe.make();
    defer answers.close();
    const reader = try std.Thread.spawn(.{}, Harness.control, .{ h, cmds.read_fd, answers.write_fd, false });
    // The loop never runs: the command waits for it until the harness closes, or comes after.
    try sys.writeAll(cmds.write_fd, "record 1 fact gap {}\n");
    h.close(.clean);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("err stopping", try readAnswer(answers.read_fd, &buf));
    try expectAnswer(&cmds, &answers, "link 1 https://a.example\n", "err stopping");
    // A stop after the engine is freed never reaches it.
    try expectAnswer(&cmds, &answers, "stop\n", "err stopping");
    cmds.closeWrite();
    reader.join();
}
