//! The helper driver: the driver that carries out every effect with the helpers of the Mac
//! (`computers-linux-main-on-a-mac`). It sets up each computer's folder, its disk and its lease,
//! launches the computer's `silo-helper` (by `posix_spawn`, or as a launchd job), talks to it
//! over its control socket (`{data}/h/<hex16>.sock`), takes checkpoints, restores and forks with
//! the storage of a stopped computer, writes the managed SSH entries, and opens sign-in links in
//! the browser.
//!
//! - **The engine never waits.** `issue` copies what the effect needs out of the engine's state
//!   (`EngineView`), on the engine's thread and only while `issue` runs, then hands the job to a
//!   worker thread and returns. A secret's value is copied into the job and wiped from it once
//!   the job ends, however it ends.
//! - **One effect, one request.** An effect issued again while its job is queued or under way is
//!   the same request: it is not queued twice. A job run again after a restart finds its work
//!   done and answers the same: a lease that already names the generation and a helper that
//!   reports it booted, a disk already cloned, a checkpoint already in the chain, a swap whose
//!   effect the lease already holds.
//! - **One computer at a time.** Jobs that write a computer's lease or touch its folder hold the
//!   computer's stripe lock, so two workers never write one lease from two reads of it.
//! - **A helper is running while it holds its lock.** Whether a command can reach a helper is
//!   asked of its socket; whether a helper is gone is asked of its lock, never of a socket that
//!   refused or a process that ended.
//! - **What a helper says unasked** (`link_requested`, `port_finished`) reaches the sink from
//!   whichever connection it comes on. The monitor keeps one connection to each running helper,
//!   opened with `ping`, and probes each helper's lock: once it is free, the helper's exit reaches
//!   the sink as `computer_exited`. A helper the driver stops itself is no longer watched first:
//!   its end is the stop's result.
//! - **Teardown.** `attach(null)` stops and joins every worker and the monitor before it returns:
//!   no call into the sink can race the engine freeing it. Jobs still queued are dropped, their
//!   secrets wiped: the engine issues them again when it starts.

const std = @import("std");
const engine = @import("engine");
const io = @import("io");
const helper_daemon = @import("helper_daemon");
const storage = @import("storage");
const ssh = @import("ssh");
const signin = @import("signin");
const driver_mod = @import("driver.zig");

const core = engine.core;
const api = engine.api;
const sys = io.sys;
const socket = io.socket;
const c = std.c;
const lease_mod = helper_daemon.lease;
const lock_mod = helper_daemon.lock;
const control = helper_daemon.control;
const control_json = helper_daemon.control_json;
const launchd = helper_daemon.launchd;
const spawn = helper_daemon.spawn;

const EffectRow = driver_mod.EffectRow;
const Sink = driver_mod.Sink;
const EngineView = driver_mod.EngineView;
const Outcome = core.effects.DriverOutcome;
const Lease = lease_mod.Lease;

/// How a helper is started.
pub const LaunchMode = enum {
    /// `posix_spawn` by the engine, which holds the write end of the helper's lifeline: for
    /// development and the tests.
    direct,
    /// A launchd job of the user's GUI domain, from a plist in the computer's folder.
    launchd,
};

/// What the driver is built with. Every path is borrowed for the driver's whole life.
pub const Config = struct {
    /// The engine's data directory: `{data}/computers/c-<hex16>/` holds each computer, and
    /// `{data}/h/` the helpers' sockets.
    data_dir: []const u8,
    /// `silo-helper`, by its full path.
    helper_bin: []const u8,
    libkrun_path: []const u8 = "",
    gvproxy_path: []const u8 = "",
    kernel_path: []const u8 = "",
    /// The disk every computer set up from nothing starts from.
    base_disk_path: []const u8,
    launch_mode: LaunchMode = .direct,
    /// The program launchd jobs are asked through.
    launchctl_path: []const u8 = launchd.launchctl,
    /// The name of the managed SSH entries file, under `{data}/ssh/`.
    ssh_config_name: []const u8 = "config",
    /// The `silo` program the SSH entries run as their proxy.
    silo_bin: []const u8 = "/usr/local/bin/silo",
    /// The user each SSH entry logs in as, in the computer.
    ssh_user: []const u8 = "silo",
    /// The user's own SSH settings, `~/.ssh/config`: read to tell whether they include Silo's
    /// entries, never written by the driver. Null: they are taken as not including them.
    user_ssh_config: ?[]const u8 = null,
    /// What opens a link in the browser; null for `/usr/bin/open`, run with no shell. A test
    /// gives its own, so that no test opens a browser.
    opener_runner: ?signin.opener.Runner = null,
    /// How long a start waits for its helper to report it booted.
    start_timeout_ms: u32 = 60_000,
    /// How long one command, or a stop, waits for its helper.
    cmd_timeout_ms: u32 = 10_000,
    /// How long a fork made by a running source's helper may take: a clone, its deltas laid
    /// over it and the login scrub of the whole disk.
    fork_timeout_ms: u32 = 120_000,
    /// How often a launchd helper whose lifeline the engine does not hold is asked for one.
    lifeline_retry_ms: u32 = 500,
    /// How often a wait looks again.
    poll_ms: u32 = 50,
    /// Worker threads, from 1 to `workers_max`.
    workers: u8 = 4,
};

pub const workers_max = 8;
/// Every operation under way has one effect: the queue holds all of them.
const queue_capacity = core.limits.operations;
/// Helpers the monitor watches at once: during a restore's swap, two of one computer.
const watch_max = 2 * core.limits.computers;
/// Stripes of the per-computer locks: two computers may share one, which only serializes them.
const stripes_len = 64;
/// The longest line the monitor reads from a helper: a sign-in link with its escapes.
const line_max = 16 * 1024;
const secret_value_max = @typeInfo(@FieldType(api.SecretValue, "bytes")).array.len;

/// The prefixes of login tokens a fork's disk is scrubbed of: the storage's one list.
pub const scrub_tokens = storage.scrub.login_token_prefixes;

/// A computer's mode and hosts, as the engine holds them with an effect's change in.
const PolicyCopy = struct {
    /// The number of the computer's last policy, as the engine holds it.
    epoch: u64,
    mode: api.NetworkMode,
    hosts: api.List(api.Host, 64),
    /// The change did not fit the list of hosts.
    overflow: bool = false,
};

/// A secret as a helper is given it. `value` is wiped when the job ends.
const SecretCopy = struct {
    id: u64,
    name: api.SecretName,
    hosts: api.SecretHosts,
    value: [secret_value_max]u8,
    len: usize,
    /// The vault held no value of it: it is leased, and not handed to the helper.
    missing: bool,
};

const NameCopy = struct { id: u64, name: api.ComputerName };

/// What a restore leaves its computer as.
const Restart = enum { none, run, pause };

/// What a job copied out of the engine's state when it was issued.
const Snapshot = struct {
    policy: ?PolicyCopy = null,
    /// The secrets attached to the computer, or the one an `attach_secret` hands over.
    secrets: []SecretCopy = &.{},
    /// Every computer the engine holds, for the SSH entries.
    names: ?[]NameCopy = null,
    /// The order of the snapshot among those of the SSH entries: an older one never overwrites
    /// the file a newer one wrote.
    names_seq: u64 = 0,
    link_url: ?api.Url = null,
    restart: Restart = .none,
    /// The computer whose port a `close_port` closes.
    port_computer: ?u64 = null,
};

const Job = struct {
    row: EffectRow,
    snap: Snapshot = .{},

    fn deinit(job: *Job, gpa: std.mem.Allocator) void {
        for (job.snap.secrets) |*s| std.crypto.secureZero(u8, &s.value);
        gpa.free(job.snap.secrets);
        if (job.snap.names) |n| gpa.free(n);
        gpa.destroy(job);
    }
};

/// A helper the monitor watches.
const Watched = struct {
    used: bool = false,
    computer: u64 = 0,
    generation: u32 = 0,
    /// The helper's process, when this driver spawned it and has not reaped it.
    pid: ?c.pid_t = null,
    /// The write end of the helper's lifeline: once closed, gvproxy ends (`GvKill`). The engine
    /// makes it for a helper it spawns, and takes it from a launchd helper over its socket.
    lifeline: ?sys.Fd = null,
    /// The awake time before which the monitor does not ask the helper for its lifeline again.
    /// A helper hands over a fresh one each time it starts gvproxy, after a line that ended, so
    /// one it refused while gvproxy started is asked again.
    lifeline_next_ns: u64 = 0,
    /// The monitor's connection, opened with `ping`, and what it read of a line so far.
    fd: ?sys.Fd = null,
    len: usize = 0,
};

/// What a command to a helper came to.
const Asked = union(enum) {
    ok,
    err: control.ErrCode,
    status: struct { generation: u64, phase: control.Phase },
    /// No helper listens on the computer's socket.
    absent,
    /// The connection failed or timed out, or the reply did not read.
    lost,
};

/// Whether a computer's helper holds its lock.
const Life = enum { gone, alive, unknown };

/// A job given up because the driver is being let go: the engine issues it again.
const Stopping = error{Stopping};

pub const HelperDriver = struct {
    gpa: std.mem.Allocator,
    config: Config,

    mutex: sys.Mutex = .{},
    cond: c.pthread_cond_t = .{},
    queue: [queue_capacity]*Job = undefined,
    queue_head: usize = 0,
    queue_len: usize = 0,
    /// The effects queued or under way.
    busy: [queue_capacity + workers_max]?core.ids.EffectId = @splat(null),
    sink: ?*Sink = null,
    stopping: std.atomic.Value(bool) = .init(false),
    workers: [workers_max]?std.Thread = @splat(null),
    clients: [workers_max]?*control.Client = @splat(null),
    monitor: ?std.Thread = null,

    /// The engine's view, on the engine's thread, while it is attached.
    view: ?EngineView = null,
    names_seq: u64 = 0,

    watch_mutex: sys.Mutex = .{},
    /// Held while a lifeline is claimed; taken before `watch_mutex`, never after it.
    lifeline_mutex: sys.Mutex = .{},
    watched: [watch_max]Watched = @splat(.{}),
    lines: [watch_max][line_max]u8 = undefined,
    scratch: [4 * line_max]u8 align(control_json.scratch_align) = undefined,

    stripes: [stripes_len]sys.Mutex = @splat(.{}),
    ssh_mutex: sys.Mutex = .{},
    ssh_written: u64 = 0,

    exec: signin.opener.Exec = .{},

    /// Results the sink had no room for.
    dropped: std.atomic.Value(u64) = .init(0),
    /// Things the helpers said unasked that the sink had no room for, or that did not read.
    events_dropped: std.atomic.Value(u64) = .init(0),
    /// Writes of the SSH entries that failed: the next change of the computers writes them again.
    ssh_failures: std.atomic.Value(u64) = .init(0),
    /// Attached secrets a start could not hand its helper: the vault held no value of them.
    secrets_missing: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: std.mem.Allocator, config: Config) error{OutOfMemory}!*HelperDriver {
        const self = try gpa.create(HelperDriver);
        self.* = .{ .gpa = gpa, .config = config };
        return self;
    }

    /// Frees the driver once the engine let it go: every lifeline and every monitor connection
    /// is closed.
    pub fn deinit(self: *HelperDriver) void {
        self.detach();
        self.watch_mutex.lock();
        for (&self.watched) |*w| releaseWatched(w);
        self.watch_mutex.unlock();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    pub fn driver(self: *HelperDriver) driver_mod.Driver {
        return .{ .ctx = self, .issue_fn = issue, .name = "helper", .attach_fn = attach, .view_fn = setView, .ssh_info_fn = sshInfo, .ssh_alias_fn = sshAlias, .supports_diff = true };
    }

    /// The alias of the computer named `name`, its name when ssh takes it as a host: a
    /// computer whose name ssh cannot take has no entry (`writeSsh`).
    fn sshAlias(ctx: *anyopaque, computer: core.ids.ComputerId, name: []const u8) ?api.SshAlias {
        _ = ctx;
        _ = computer;
        if (!ssh.names.validAlias(name)) return null;
        return api.SshAlias.init(name) catch null;
    }

    /// How a Mac reaches the computer named `name`: its alias, its user, and the command, which
    /// names Silo's entries file unless the user's settings include it first.
    fn sshInfo(ctx: *anyopaque, computer: core.ids.ComputerId, name: []const u8) ?api.SshInfo {
        const self: *HelperDriver = @ptrCast(@alignCast(ctx));
        const alias = sshAlias(ctx, computer, name) orelse return null;
        var entries_buf: sys.PathBuf = undefined;
        const entries = sys.pathZ(&entries_buf, "{s}/ssh/{s}", .{ self.config.data_dir, self.config.ssh_config_name }) catch |err| switch (err) {
            error.NameTooLong => return null,
        };
        const installed = self.includesEntries(entries);
        var cmd_buf: [256]u8 = undefined;
        const cmd = (if (installed)
            std.fmt.bufPrint(&cmd_buf, "ssh {s}", .{name})
        else
            std.fmt.bufPrint(&cmd_buf, "ssh -F \"{s}\" {s}", .{ entries, name })) catch |err| switch (err) {
            error.NoSpaceLeft => return null,
        };
        return .{
            .ssh_alias = alias,
            .user = api.SshUser.init(self.config.ssh_user) catch return null,
            .config_installed = installed,
            .ssh_command = api.SshCommand.init(cmd) catch return null,
        };
    }

    /// Whether the user's SSH settings include `entries` as their first setting, so it applies
    /// to every host. Settings that cannot be read include nothing.
    fn includesEntries(self: *HelperDriver, entries: []const u8) bool {
        const user = self.config.user_ssh_config orelse return false;
        var buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&buf, "{s}", .{user}) catch |err| switch (err) {
            error.NameTooLong => return false,
        };
        const where = ssh.include.state(self.gpa, path, entries) catch |err| switch (err) {
            else => return false,
        };
        return switch (where) {
            .first => true,
            .absent, .misplaced => false,
        };
    }

    /// Whether the monitor watches a helper of `computer`, and of which generation.
    pub fn watching(self: *HelperDriver, computer: u64) ?u32 {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        for (&self.watched) |*w| if (w.used and w.computer == computer) return w.generation;
        return null;
    }

    // -----------------------------------------------------------------------------------------
    // The engine's side
    // -----------------------------------------------------------------------------------------

    fn of(ctx: *anyopaque) *HelperDriver {
        return @ptrCast(@alignCast(ctx));
    }

    fn attach(ctx: *anyopaque, sink: ?*Sink) void {
        const self = of(ctx);
        if (sink) |s| self.start(s) else self.detach();
    }

    fn start(self: *HelperDriver, sink: *Sink) void {
        self.detach();
        self.stopping.store(false, .release);
        self.sink = sink;
        const n: usize = @min(@max(self.config.workers, 1), workers_max);
        for (0..n) |i| {
            const client = self.gpa.create(control.Client) catch |err| switch (err) {
                error.OutOfMemory => break,
            };
            client.* = .{ .fd = -1 };
            self.clients[i] = client;
            self.workers[i] = std.Thread.spawn(.{}, workerMain, .{ self, client }) catch |err| switch (err) {
                error.SystemResources, error.ThreadQuotaExceeded, error.LockedMemoryLimitExceeded, error.OutOfMemory, error.Unexpected => {
                    self.gpa.destroy(client);
                    self.clients[i] = null;
                    break;
                },
            };
        }
        self.monitor = std.Thread.spawn(.{}, monitorMain, .{self}) catch |err| switch (err) {
            error.SystemResources, error.ThreadQuotaExceeded, error.LockedMemoryLimitExceeded, error.OutOfMemory, error.Unexpected => null,
        };
    }

    /// Stops every thread and waits for it: once this returns, nothing calls into the sink.
    fn detach(self: *HelperDriver) void {
        self.mutex.lock();
        self.stopping.store(true, .release);
        _ = c.pthread_cond_broadcast(&self.cond);
        self.mutex.unlock();
        for (&self.workers) |*t| if (t.*) |th| {
            th.join();
            t.* = null;
        };
        if (self.monitor) |th| th.join();
        self.monitor = null;
        for (&self.clients) |*cl| if (cl.*) |client| {
            self.gpa.destroy(client);
            cl.* = null;
        };
        // What is still queued is let go: the engine issues it again when it starts.
        self.mutex.lock();
        while (self.queue_len > 0) {
            const job = self.queue[self.queue_head];
            self.queue_head = (self.queue_head + 1) % queue_capacity;
            self.queue_len -= 1;
            job.deinit(self.gpa);
        }
        self.busy = @splat(null);
        self.sink = null;
        self.mutex.unlock();
        // The monitor's connections end with it; its helpers keep their places.
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        for (&self.watched) |*w| if (w.fd) |fd| {
            sys.close(fd);
            w.fd = null;
            w.len = 0;
        };
    }

    /// Takes the engine's view, or lets it go with null. With a view, every computer the engine
    /// holds as running or paused is watched, so that a helper that ended while no engine ran is
    /// seen gone.
    fn setView(ctx: *anyopaque, view: ?EngineView) void {
        const self = of(ctx);
        self.view = view;
        const v = view orelse return;
        for (v.state().computers.constSlice()) |*row| {
            const adopt = switch (row.state) {
                .running, .paused, .pausing, .resuming, .not_observed => true,
                .setting_up, .stopped, .starting, .stopping, .dropping, .restoring => false,
            };
            if (adopt) self.watch(@backingInt(row.id), row.helper_gen, null, null);
        }
    }

    fn issue(ctx: *anyopaque, row: *const EffectRow, sink: *Sink) void {
        const self = of(ctx);
        self.mutex.lock();
        const known = self.isBusy(row.id);
        const running = self.sink != null and !self.stopping.load(.acquire) and self.workers[0] != null;
        self.mutex.unlock();
        if (known) return;
        if (!running) return self.completeNow(sink, row, .{ .failed = .failed });
        const job = self.snapshot(row) catch |err| switch (err) {
            error.OutOfMemory, error.NoView => return self.completeNow(sink, row, .{ .failed = .failed }),
        };
        self.mutex.lock();
        // Only the engine's thread issues: nothing made the effect busy since the look above.
        if (self.queue_len == queue_capacity or !self.markBusy(row.id)) {
            self.mutex.unlock();
            job.deinit(self.gpa);
            return self.completeNow(sink, row, .{ .failed = .failed });
        }
        self.queue[(self.queue_head + self.queue_len) % queue_capacity] = job;
        self.queue_len += 1;
        _ = c.pthread_cond_signal(&self.cond);
        self.mutex.unlock();
    }

    fn completeNow(self: *HelperDriver, sink: *Sink, row: *const EffectRow, outcome: Outcome) void {
        sink.complete(row, outcome) catch |err| switch (err) {
            error.Full => {
                _ = self.dropped.fetchAdd(1, .monotonic);
            },
        };
    }

    fn isBusy(self: *const HelperDriver, id: core.ids.EffectId) bool {
        for (self.busy) |b| if (b) |e| if (e == id) return true;
        return false;
    }

    fn markBusy(self: *HelperDriver, id: core.ids.EffectId) bool {
        for (&self.busy) |*b| if (b.* == null) {
            b.* = id;
            return true;
        };
        return false;
    }

    fn unmarkBusy(self: *HelperDriver, id: core.ids.EffectId) void {
        for (&self.busy) |*b| if (b.*) |e| if (e == id) {
            b.* = null;
        };
    }

    // -----------------------------------------------------------------------------------------
    // Snapshots: on the engine's thread, while `issue` runs
    // -----------------------------------------------------------------------------------------

    const SnapError = error{ OutOfMemory, NoView };

    fn snapshot(self: *HelperDriver, row: *const EffectRow) SnapError!*Job {
        const job = try self.gpa.create(Job);
        job.* = .{ .row = row.* };
        errdefer job.deinit(self.gpa);
        switch (row.effect) {
            .stop_computer, .pause_computer, .resume_computer, .detach_secret, .delete_secret, .create_checkpoint, .open_link => return job,
            .setup_computer, .start_computer, .drop_computer, .update_network_mode, .allow_host, .revoke_host => {},
            .attach_secret, .restore_checkpoint, .fork_computer, .open_port, .close_port => {},
        }
        const v = self.view orelse return error.NoView;
        const st = v.state();
        switch (row.effect) {
            .stop_computer, .pause_computer, .resume_computer, .detach_secret, .delete_secret, .create_checkpoint, .open_link => {},
            .setup_computer => try self.snapNames(job, st, null),
            .drop_computer => |e| try self.snapNames(job, st, e.computer),
            .start_computer => |e| {
                job.snap.policy = policyOf(st, e.computer);
                try self.snapSecrets(job, v, st, e.computer);
            },
            .update_network_mode => |e| {
                job.snap.policy = policyOf(st, e.change.computer);
                if (job.snap.policy) |*p| p.mode = e.change.mode;
            },
            .allow_host => |*e| {
                job.snap.policy = policyOf(st, e.change.computer);
                if (job.snap.policy) |*p| addHost(p, &e.change.host);
            },
            .revoke_host => |*e| {
                job.snap.policy = policyOf(st, e.change.computer);
                if (job.snap.policy) |*p| removeHost(p, &e.change.host);
            },
            .attach_secret => |e| {
                const one = try self.gpa.alloc(SecretCopy, 1);
                job.snap.secrets = one;
                fillSecret(&one[0], v, st, e.change.secret);
                if (one[0].missing) _ = self.secrets_missing.fetchAdd(1, .monotonic);
            },
            .restore_checkpoint => |e| {
                job.snap.policy = policyOf(st, e.computer);
                try self.snapSecrets(job, v, st, e.computer);
                job.snap.restart = restartOf(st, row.op);
            },
            .fork_computer => |e| {
                job.snap.policy = policyOf(st, e.fork) orelse policyOf(st, e.source);
                try self.snapNames(job, st, null);
            },
            .open_port => job.snap.link_url = linkOf(st, row.op),
            .close_port => |e| job.snap.port_computer = portComputer(st, row.op, e.port),
        }
        return job;
    }

    /// Every computer the engine holds, but `without`, one being dropped.
    fn snapNames(self: *HelperDriver, job: *Job, st: *const core.State, without: ?core.ids.ComputerId) SnapError!void {
        var n: usize = 0;
        const names = try self.gpa.alloc(NameCopy, st.computers.len);
        // Held whole until it is cut to its length, so that it is freed whole.
        job.snap.names = names;
        for (st.computers.constSlice()) |*row| {
            if (without) |w| if (row.id == w) continue;
            names[n] = .{ .id = @backingInt(row.id), .name = row.name };
            n += 1;
        }
        if (n != names.len) job.snap.names = try self.gpa.realloc(names, n);
        self.names_seq += 1;
        job.snap.names_seq = self.names_seq;
    }

    fn snapSecrets(self: *HelperDriver, job: *Job, v: EngineView, st: *const core.State, computer: core.ids.ComputerId) SnapError!void {
        var n: usize = 0;
        for (st.attachments.constSlice()) |*a| n += @intFromBool(a.computer == computer);
        const secrets = try self.gpa.alloc(SecretCopy, n);
        job.snap.secrets = secrets;
        var i: usize = 0;
        for (st.attachments.constSlice()) |*a| {
            if (a.computer != computer) continue;
            fillSecret(&secrets[i], v, st, a.secret);
            if (secrets[i].missing) _ = self.secrets_missing.fetchAdd(1, .monotonic);
            i += 1;
        }
    }

    // -----------------------------------------------------------------------------------------
    // Workers
    // -----------------------------------------------------------------------------------------

    fn workerMain(self: *HelperDriver, client: *control.Client) void {
        while (self.next()) |job| {
            const outcome: ?Outcome = self.run(client, job) catch |err| switch (err) {
                error.Stopping => null,
            };
            if (outcome) |o| {
                if (self.sink) |s| s.complete(&job.row, o) catch |err| switch (err) {
                    error.Full => {
                        _ = self.dropped.fetchAdd(1, .monotonic);
                    },
                };
            }
            self.mutex.lock();
            self.unmarkBusy(job.row.id);
            self.mutex.unlock();
            job.deinit(self.gpa);
        }
    }

    /// The next job, or null once the driver is let go.
    fn next(self: *HelperDriver) ?*Job {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (self.stopping.load(.acquire)) return null;
            if (self.queue_len > 0) {
                const job = self.queue[self.queue_head];
                self.queue_head = (self.queue_head + 1) % queue_capacity;
                self.queue_len -= 1;
                return job;
            }
            switch (c.pthread_cond_wait(&self.cond, &self.mutex.inner)) {
                .SUCCESS => {},
                // A wait that fails waits a moment instead, then looks again.
                else => {
                    self.mutex.unlock();
                    sys.sleepMs(self.config.poll_ms);
                    self.mutex.lock();
                },
            }
        }
    }

    fn stopped(self: *const HelperDriver) bool {
        return self.stopping.load(.acquire);
    }

    fn run(self: *HelperDriver, client: *control.Client, job: *Job) Stopping!Outcome {
        const row = &job.row;
        return switch (row.effect) {
            .setup_computer => |*e| self.setup(job, e),
            .start_computer => |e| self.startComputer(client, job, e),
            .stop_computer => |e| self.stopComputer(client, @backingInt(e.computer), row.id),
            .pause_computer => |e| self.simple(client, @backingInt(e.computer), .pause),
            .resume_computer => |e| self.simple(client, @backingInt(e.computer), .@"resume"),
            .drop_computer => |e| self.drop(client, job, @backingInt(e.computer)),
            .update_network_mode => |e| self.applyPolicy(client, job, @backingInt(e.change.computer), e.epoch, e.narrowing),
            .allow_host => |e| self.applyPolicy(client, job, @backingInt(e.change.computer), e.epoch, e.narrowing),
            .revoke_host => |e| self.applyPolicy(client, job, @backingInt(e.change.computer), e.epoch, e.narrowing),
            .attach_secret => |e| self.attachSecret(client, job, @backingInt(e.change.computer), e.epoch),
            .detach_secret => |e| self.detachSecret(client, row.id, @backingInt(e.change.computer), @backingInt(e.change.secret), e.epoch),
            .delete_secret => |*e| self.deleteSecret(client, e),
            .create_checkpoint => |e| self.checkpoint(client, @backingInt(e.computer), @backingInt(e.checkpoint)),
            .restore_checkpoint => |e| self.restoreCheckpoint(client, job, e),
            .fork_computer => |*e| self.forkComputer(client, job, e),
            .open_link => |*e| self.openLink(e),
            .open_port => |*e| self.openPort(client, job, e),
            .close_port => |e| self.closePort(client, job, @backingInt(e.port)),
        };
    }

    fn computerDir(self: *const HelperDriver, buf: *sys.PathBuf, id: u64) ?[:0]const u8 {
        var name: [18]u8 = undefined;
        return sys.pathZ(buf, "{s}/computers/{s}", .{ self.config.data_dir, lease_mod.folderName(&name, id) }) catch null;
    }

    /// `{data}/computers/`, `{data}/h/` and the computer's folder, each private to the user.
    fn makeDirs(self: *const HelperDriver, dir: [:0]const u8) error{Failed}!void {
        var buf: sys.PathBuf = undefined;
        for ([_][]const u8{ "computers", "h" }) |sub| {
            const p = sys.pathZ(&buf, "{s}/{s}", .{ self.config.data_dir, sub }) catch return error.Failed;
            sys.mkdirPrivate(p) catch return error.Failed;
        }
        sys.mkdirPrivate(dir) catch return error.Failed;
    }

    /// The job's policy in the lease, numbered `epoch`, unless the lease holds a newer one.
    fn leasePolicy(self: *const HelperDriver, l: *Lease, job: *const Job, epoch: u64) error{BadPolicy}!void {
        _ = self;
        const p = job.snap.policy orelse return;
        if (p.overflow) return error.BadPolicy;
        if (epoch < l.policy.epoch) return;
        var policy: lease_mod.Policy = .{ .epoch = epoch, .mode = leaseMode(p.mode) };
        for (p.hosts.constSlice()) |*h| policy.hosts.add(h.slice()) catch return error.BadPolicy;
        l.policy = policy;
    }

    /// The secrets attached to the computer, as the lease names them.
    fn leaseSecrets(self: *const HelperDriver, l: *Lease, secrets: []const SecretCopy) error{TooMany}!void {
        _ = self;
        if (secrets.len > lease_mod.secrets_max) return error.TooMany;
        l.secrets = @splat(0);
        l.secret_count = 0;
        for (secrets) |*s| {
            if (l.attaches(s.id)) continue;
            l.secrets[l.secret_count] = s.id;
            l.secret_count += 1;
        }
    }

    /// Writes the SSH entries of the computers the job saw, unless a later job wrote them.
    fn refreshSsh(self: *HelperDriver, job: *const Job) void {
        const names = job.snap.names orelse return;
        self.ssh_mutex.lock();
        defer self.ssh_mutex.unlock();
        if (job.snap.names_seq <= self.ssh_written) return;
        self.writeSsh(names) catch |err| switch (err) {
            else => {
                _ = self.ssh_failures.fetchAdd(1, .monotonic);
                return;
            },
        };
        self.ssh_written = job.snap.names_seq;
    }

    fn writeSsh(self: *HelperDriver, names: []const NameCopy) !void {
        const paths = try self.gpa.alloc([2]sys.PathBuf, names.len);
        defer self.gpa.free(paths);
        const entries = try self.gpa.alloc(ssh.config.Entry, names.len);
        defer self.gpa.free(entries);
        var n: usize = 0;
        for (names) |*name| {
            const alias = name.name.slice();
            // A computer whose name ssh cannot take as a host has no entry.
            if (!ssh.names.validAlias(alias)) continue;
            var dir_buf: sys.PathBuf = undefined;
            const dir = self.computerDir(&dir_buf, name.id) orelse return error.NameTooLong;
            entries[n] = .{
                .alias = alias,
                .user = self.config.ssh_user,
                .identity_file = try sys.pathZ(&paths[n][0], "{s}/ssh/id_ed25519", .{dir}),
                .known_hosts_file = try sys.pathZ(&paths[n][1], "{s}/ssh/known_hosts", .{dir}),
                .computer = name.id,
            };
            n += 1;
        }
        var ssh_buf: sys.PathBuf = undefined;
        const ssh_dir = try sys.pathZ(&ssh_buf, "{s}/ssh", .{self.config.data_dir});
        const text = try self.gpa.alloc(u8, ssh.config.text_max);
        defer self.gpa.free(text);
        try ssh.config.writeManaged(self.gpa, ssh_dir, self.config.ssh_config_name, text, .{ .silo = self.config.silo_bin, .data_dir = self.config.data_dir }, entries[0..n], null);
    }

    fn stripe(self: *HelperDriver, computer: u64) *sys.Mutex {
        return &self.stripes[computer % stripes_len];
    }

    // --- setup and drop

    fn setup(self: *HelperDriver, job: *Job, e: *const core.effects.SetupComputer) Outcome {
        const id: u64 = @backingInt(e.computer);
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        self.makeDirs(dir) catch return failed;
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ dir, storage.chain.disk_name }) catch return failed;
        if (!exists(disk)) {
            var base_buf: sys.PathBuf = undefined;
            const base = sys.pathZ(&base_buf, "{s}", .{self.config.base_disk_path}) catch return failed;
            var tmp_buf: sys.PathBuf = undefined;
            const tmp = sys.pathZ(&tmp_buf, "{s}/disk.raw.tmp", .{dir}) catch return failed;
            cloneFile(base, tmp) catch |err| return switch (err) {
                error.NoSpace => .{ .failed = .disk_too_small },
                error.Failed => failed,
            };
            sys.rename(tmp, disk) catch return failed;
            sys.flushDir(dir) catch return failed;
        }
        // A lease already there is this setup's own, from a try before a restart.
        if (readLease(dir)) |_| {} else |err| switch (err) {
            error.NotFound => {
                var l: Lease = .{ .computer = id, .effect = @backingInt(job.row.id) };
                l.policy.mode = leaseMode(e.network_mode);
                lease_mod.write(dir, &l) catch return failed;
            },
            error.Damaged => return failed,
        }
        self.provideSsh(dir, null, id) catch return failed;
        self.refreshSsh(job);
        return .ok;
    }

    /// Gives the computer in `dir` what its managed SSH entry names: `ssh/id_ed25519`, the key
    /// `ssh` signs in with, copied from `from` (a source's folder) or else from beside the base
    /// disk; and, for a computer set up from the base (`from` null), `ssh/known_hosts` pinning
    /// the host key `prep-base.sh` saved beside it, as `silo-<id>`, the entry's HostKeyAlias. A
    /// fork pins nothing here: it makes its own host keys at its first boot, and the helper pins
    /// them at the first SSH connection. A file already there is kept, also one another writer
    /// puts there between the check and the write, and a file missing beside the base, as on a
    /// disk made for tests, gives nothing.
    fn provideSsh(self: *const HelperDriver, dir: [:0]const u8, from: ?[:0]const u8, id: u64) error{Failed}!void {
        var ssh_buf: sys.PathBuf = undefined;
        const ssh_dir = sys.pathZ(&ssh_buf, "{s}/ssh", .{dir}) catch return error.Failed;
        sys.mkdirPrivate(ssh_dir) catch return error.Failed;
        var have_buf: sys.PathBuf = undefined;
        if (!exists(sys.pathZ(&have_buf, "{s}/{s}", .{ ssh_dir, ssh_identity }) catch return error.Failed)) {
            var src_buf: sys.PathBuf = undefined;
            const key = if (from) |f| blk: {
                const p = sys.pathZ(&src_buf, "{s}/ssh/{s}", .{ f, ssh_identity }) catch return error.Failed;
                break :blk try readOptional(self.gpa, p) orelse try self.readBeside(ssh_identity);
            } else try self.readBeside(ssh_identity);
            if (key) |k| {
                defer self.gpa.free(k);
                _ = sys.writeFileNew(ssh_dir, ssh_identity, k) catch return error.Failed;
            }
        }
        if (from != null) return;
        if (exists(sys.pathZ(&have_buf, "{s}/known_hosts", .{ssh_dir}) catch return error.Failed)) return;
        const text = try self.readBeside(base_host_key) orelse return;
        defer self.gpa.free(text);
        var line: [ssh_file_max + 64]u8 = undefined;
        const pinned = knownHostsLine(&line, id, text) orelse return;
        _ = sys.writeFileNew(ssh_dir, "known_hosts", pinned) catch return error.Failed;
    }

    /// The file `name` beside the base disk, or null when there is none.
    fn readBeside(self: *const HelperDriver, name: []const u8) error{Failed}!?[]u8 {
        const base_dir = std.fs.path.dirname(self.config.base_disk_path) orelse ".";
        var buf: sys.PathBuf = undefined;
        return readOptional(self.gpa, sys.pathZ(&buf, "{s}/{s}", .{ base_dir, name }) catch return error.Failed);
    }

    fn drop(self: *HelperDriver, client: *control.Client, job: *Job, id: u64) Stopping!Outcome {
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        // A job whose helper ended on its own is still loaded: it goes with its computer.
        self.bootout(id);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        removeTree(self.gpa, dir, 4) catch return failed;
        var sock_buf: [socket.path_len_max + 1]u8 = undefined;
        if (control.socketPath(&sock_buf, self.config.data_dir, id)) |p| {
            sys.unlink(p) catch return failed;
        } else |err| switch (err) {
            error.PathTooLong, error.BadPath => {},
        }
        self.refreshSsh(job);
        return .ok;
    }

    // --- start and stop

    fn startComputer(self: *HelperDriver, client: *control.Client, job: *Job, e: core.effects.StartComputer) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        var l = readLease(dir) catch |err| switch (err) {
            error.NotFound => Lease{ .computer = id },
            error.Damaged => return failed,
        };
        l.computer = id;
        l.generation = e.helper_gen;
        l.run = true;
        l.fence_effect = 0;
        l.effect = @max(l.effect, @backingInt(job.row.id));
        self.leasePolicy(&l, job, e.policy_epoch) catch return failed;
        self.leaseSecrets(&l, job.snap.secrets) catch return failed;
        lease_mod.write(dir, &l) catch return failed;
        return self.bootAndHand(client, job, dir, &l, @backingInt(job.row.id), .run);
    }

    /// Launches the helper the lease names, unless it already runs, waits until it reports it
    /// booted, hands it the attached secrets, and watches it. A start that does not boot in its
    /// time is given up (rule 10).
    fn bootAndHand(self: *HelperDriver, client: *control.Client, job: *Job, dir: [:0]const u8, l: *const Lease, effect: u64, restart: Restart) Stopping!Outcome {
        const id = l.computer;
        const gen: u32 = std.math.cast(u32, l.generation) orelse return failed;
        var pid: ?c.pid_t = null;
        var lifeline: ?sys.Fd = null;
        const booted = switch (try self.ask(client, id, .status)) {
            .status => |s| s.generation == l.generation and phaseBooted(s.phase),
            .ok, .err, .absent, .lost => false,
        };
        if (!booted) {
            const launched = self.launch(dir, id, gen) catch return self.giveUp(dir, l, effect, null);
            pid = launched.pid;
            lifeline = launched.lifeline;
            const waited = self.waitBooted(client, id, l.generation, &pid) catch |err| switch (err) {
                error.Stopping => {
                    // The driver is let go before the helper booted: the helper it launched is
                    // ended, and the start, issued again, launches another.
                    abandonLaunch(pid, lifeline);
                    return error.Stopping;
                },
            };
            switch (waited) {
                .booted => {},
                .timed_out => {
                    if (lifeline) |fd| sys.close(fd);
                    return self.giveUp(dir, l, effect, pid);
                },
            }
        }
        // The helper booted: from here on it is watched, whatever comes of the rest.
        self.watch(id, gen, pid, lifeline);
        // A launchd helper hands its lifeline over before the start is done: a narrowing relies
        // on the engine holding it. One that gives none is not started.
        switch (self.config.launch_mode) {
            .direct => {},
            .launchd => if (!self.ensureLifeline(id, gen)) {
                const still: ?c.pid_t = switch (try self.stopHelper(client, id)) {
                    .stopped => null,
                    .still_running => pid,
                };
                return self.giveUp(dir, l, effect, still);
            },
        }
        // Every secret attached is handed to it before the start is done.
        for (job.snap.secrets) |*s| {
            if (s.missing) continue;
            const asked = try self.askSecret(client, id, s, l.policy.epoch);
            switch (asked) {
                .ok => {},
                .err, .status, .absent, .lost => {
                    // A computer that runs without a secret it was given is not started: its
                    // helper is stopped, and the start given up. One that would not stop is
                    // killed by the give-up.
                    const still: ?c.pid_t = switch (try self.stopHelper(client, id)) {
                        .stopped => null,
                        .still_running => pid,
                    };
                    return self.giveUp(dir, l, effect, still);
                },
            }
        }
        switch (restart) {
            .none, .run => {},
            .pause => switch (try self.ask(client, id, .pause)) {
                .ok => {},
                .err, .status, .absent, .lost => return self.unpaused(client, dir, id, gen),
            },
        }
        return .ok;
    }

    /// A restore of a paused computer whose new helper did not pause: the computer is never left
    /// running as if paused. Its helper is stopped, and its exit, of the generation the swap
    /// launched, reaches the sink before the restore's result: the swap ran, and the core lands
    /// the computer stopped.
    fn unpaused(self: *HelperDriver, client: *control.Client, dir: [:0]const u8, id: u64, gen: u32) Stopping!Outcome {
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        if (readLease(dir)) |current| {
            var l = current;
            l.run = false;
            lease_mod.write(dir, &l) catch return .gave_up;
        } else |err| switch (err) {
            error.NotFound, error.Damaged => return .gave_up,
        }
        const sink = self.sink orelse return .gave_up;
        sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(id), .helper_gen = gen } }) catch |err| switch (err) {
            // An exit always has its place.
            error.Full => return .gave_up,
        };
        return .ok;
    }

    /// Gives up a start (rule 10): the fence is flushed, then the lock read. A free lock fails
    /// the start; a helper that holds it may still run, and is killed.
    fn giveUp(self: *HelperDriver, dir: [:0]const u8, l: *const Lease, effect: u64, pid: ?c.pid_t) Outcome {
        var fenced: Lease = undefined;
        const how = lease_mod.giveUpStart(dir, l, effect, &fenced) catch return .gave_up;
        switch (how) {
            .failed => {
                if (pid) |p| reapQuietly(p);
                return failed;
            },
            .helper_may_live => {
                self.kill(l.computer, pid);
                return .gave_up;
            },
        }
    }

    const Booted = enum { booted, timed_out };

    fn waitBooted(self: *HelperDriver, client: *control.Client, id: u64, generation: u64, pid: *?c.pid_t) Stopping!Booted {
        const deadline = deadlineIn(self.config.start_timeout_ms);
        while (true) {
            if (self.stopped()) return error.Stopping;
            switch (try self.ask(client, id, .status)) {
                .status => |s| if (s.generation == generation and phaseBooted(s.phase)) return .booted,
                .ok, .err, .absent, .lost => {},
            }
            // A child that ended is reaped: whether its helper is gone is the lock's to say.
            if (pid.*) |p| {
                if (spawn.reap(p)) |ended| {
                    if (ended != null) pid.* = null;
                } else |err| switch (err) {
                    error.WaitFailed => pid.* = null,
                }
            }
            if (passed(deadline)) return .timed_out;
            sys.sleepMs(self.config.poll_ms);
        }
    }

    const Stop = enum { stopped, still_running };

    /// Stops the computer's helper and waits until its lock is free; kills it once its time
    /// passed. A helper that holds its lock after that is watched again.
    fn stopHelper(self: *HelperDriver, client: *control.Client, id: u64) Stopping!Stop {
        const w = self.unwatch(id);
        switch (self.life(id)) {
            .gone => {
                if (w) |old| self.forget(old);
                return .stopped;
            },
            .alive, .unknown => {},
        }
        switch (try self.ask(client, id, .stop)) {
            .ok, .err, .status, .absent, .lost => {},
        }
        if (try self.waitGone(id, self.config.cmd_timeout_ms)) {
            if (w) |old| self.forget(old);
            self.bootout(id);
            return .stopped;
        }
        self.kill(id, if (w) |old| old.pid else null);
        if (try self.waitGone(id, self.config.cmd_timeout_ms)) {
            if (w) |old| self.forget(old);
            self.bootout(id);
            return .stopped;
        }
        if (w) |old| self.watch(old.computer, old.generation, old.pid, old.lifeline);
        return .still_running;
    }

    /// Lets go of what a helper that is gone left: its lifeline, and its process once reaped.
    fn forget(self: *HelperDriver, w: Watched) void {
        _ = self;
        if (w.lifeline) |fd| sys.close(fd);
        if (w.pid) |p| reapQuietly(p);
    }

    fn waitGone(self: *HelperDriver, id: u64, ms: u32) Stopping!bool {
        const deadline = deadlineIn(ms);
        while (true) {
            if (self.stopped()) return error.Stopping;
            switch (self.life(id)) {
                .gone => return true,
                .alive, .unknown => {},
            }
            if (passed(deadline)) return false;
            sys.sleepMs(self.config.poll_ms);
        }
    }

    fn stopComputer(self: *HelperDriver, client: *control.Client, id: u64, effect: core.ids.EffectId) Stopping!Outcome {
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        // The lease no longer lets the generation run: a helper of it that launchd starts late
        // exits before it boots.
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        if (readLease(dir)) |current| {
            var l = current;
            l.run = false;
            l.effect = @max(l.effect, @backingInt(effect));
            lease_mod.write(dir, &l) catch return failed;
        } else |err| switch (err) {
            error.NotFound => {},
            error.Damaged => return failed,
        }
        return .ok;
    }

    fn simple(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command) Stopping!Outcome {
        return switch (try self.ask(client, id, cmd)) {
            .ok => .ok,
            .err, .status, .absent => failed,
            .lost => .gave_up,
        };
    }

    // --- policy and secrets

    /// Writes the policy the job copied into the lease, numbered `epoch` unless the lease holds
    /// a newer one, and hands it to the running helper. A narrowing the helper did not apply
    /// ends its gvproxy (`GvKill`).
    fn applyPolicy(self: *HelperDriver, client: *control.Client, job: *Job, id: u64, epoch: u64, narrowing: bool) Stopping!Outcome {
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        var l = readLease(dir) catch return failed;
        self.leasePolicy(&l, job, epoch) catch return failed;
        l.effect = @max(l.effect, @backingInt(job.row.id));
        lease_mod.write(dir, &l) catch return failed;
        var hosts: [lease_mod.hosts_max][]const u8 = undefined;
        for (0..l.policy.hosts.len) |i| hosts[i] = l.policy.hosts.get(i);
        const cmd: control.Command = .{ .apply_policy = .{ .epoch = l.policy.epoch, .mode = l.policy.mode, .hosts = hosts[0..l.policy.hosts.len] } };
        const asked = try self.ask(client, id, cmd);
        const outcome: Outcome = switch (asked) {
            .ok => return .ok,
            .err, .status => failed,
            .absent, .lost => switch (self.life(id)) {
                // A stopped computer reads its lease whole when it starts.
                .gone => return .ok,
                .alive, .unknown => .gave_up,
            },
        };
        if (narrowing) self.cutLifeline(id);
        return outcome;
    }

    fn attachSecret(self: *HelperDriver, client: *control.Client, job: *Job, id: u64, epoch: u64) Stopping!Outcome {
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        const s = if (job.snap.secrets.len == 1) &job.snap.secrets[0] else return failed;
        if (s.missing) return failed;
        defer std.crypto.secureZero(u8, &s.value);
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        var l = readLease(dir) catch return failed;
        if (!l.attaches(s.id)) {
            if (l.secret_count == lease_mod.secrets_max) return failed;
            l.secrets[l.secret_count] = s.id;
            l.secret_count += 1;
        }
        l.effect = @max(l.effect, @backingInt(job.row.id));
        lease_mod.write(dir, &l) catch return failed;
        return switch (try self.askSecret(client, id, s, epoch)) {
            .ok => .ok,
            .err, .status => failed,
            .absent, .lost => switch (self.life(id)) {
                // Handed to the helper when the computer starts.
                .gone => .ok,
                .alive, .unknown => .gave_up,
            },
        };
    }

    fn askSecret(self: *HelperDriver, client: *control.Client, id: u64, s: *SecretCopy, epoch: u64) Stopping!Asked {
        defer std.crypto.secureZero(u8, &s.value);
        var hosts: [api.secret_hosts_max][]const u8 = undefined;
        for (s.hosts.constSlice(), 0..) |*h, i| hosts[i] = h.slice();
        const ph = api.placeholder(@fromBackingInt(s.id));
        return self.ask(client, id, .{ .attach_secret = .{
            .id = s.id,
            .epoch = epoch,
            .name = s.name.slice(),
            .placeholder = ph.slice(),
            .hosts = hosts[0..s.hosts.len],
            .value = s.value[0..s.len],
        } });
    }

    fn detachSecret(self: *HelperDriver, client: *control.Client, effect: core.ids.EffectId, id: u64, secret: u64, epoch: u64) Stopping!Outcome {
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        var l = readLease(dir) catch |err| switch (err) {
            error.NotFound => return .ok,
            error.Damaged => return failed,
        };
        unleaseSecret(&l, secret);
        l.effect = @max(l.effect, @backingInt(effect));
        lease_mod.write(dir, &l) catch return failed;
        return switch (try self.ask(client, id, .{ .detach_secret = .{ .id = secret, .epoch = epoch } })) {
            .ok => .ok,
            .err, .status => failed,
            .absent, .lost => switch (self.life(id)) {
                .gone => .ok,
                .alive, .unknown => .gave_up,
            },
        };
    }

    /// Wipes the secret from every holder: done only once each running holder confirmed, and a
    /// holder whose helper is gone holds nothing.
    fn deleteSecret(self: *HelperDriver, client: *control.Client, e: *const core.effects.DeleteSecret) Stopping!Outcome {
        const secret: u64 = @backingInt(e.secret);
        var outcome: Outcome = .ok;
        for (e.holders.constSlice()) |holder| {
            const id: u64 = @backingInt(holder);
            const m = self.stripe(id);
            m.lock();
            defer m.unlock();
            var dir_buf: sys.PathBuf = undefined;
            if (self.computerDir(&dir_buf, id)) |dir| {
                if (readLease(dir)) |current| {
                    var l = current;
                    unleaseSecret(&l, secret);
                    lease_mod.write(dir, &l) catch |err| switch (err) {
                        error.WriteFailed, error.NameTooLong => outcome = worse(outcome, failed),
                    };
                } else |err| switch (err) {
                    error.NotFound => {},
                    error.Damaged => outcome = worse(outcome, failed),
                }
            }
            switch (try self.ask(client, id, .{ .wipe_secret = .{ .id = secret } })) {
                .ok => {},
                .err, .status => outcome = worse(outcome, failed),
                .absent, .lost => switch (self.life(id)) {
                    .gone => {},
                    .alive, .unknown => outcome = worse(outcome, .gave_up),
                },
            }
        }
        return outcome;
    }

    // --- checkpoints, restores and forks

    fn checkpoint(self: *HelperDriver, client: *control.Client, id: u64, checkpoint_id: u64) Stopping!Outcome {
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        switch (try self.ask(client, id, .{ .checkpoint = .{ .id = checkpoint_id } })) {
            .ok => return .ok,
            .err, .status => return failed,
            .absent, .lost => switch (self.life(id)) {
                .gone => {},
                .alive, .unknown => return .gave_up,
            },
        }
        // The computer is stopped: its store is the driver's to open.
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        return self.takeStopped(dir, checkpoint_id);
    }

    fn takeStopped(self: *HelperDriver, dir: [:0]const u8, checkpoint_id: u64) Outcome {
        var posix = storage.io.PosixStorageIo.init(dir) catch return failed;
        defer posix.deinit();
        const s = posix.storage();
        _ = storage.restore.recover(s) catch |err| return storageFailure(err);
        const chain = storage.chain.Chain.load(s) catch |err| return storageFailure(err);
        // Taken before a restart: the same request, the same answer.
        if (std.mem.indexOfScalar(u64, chain.deltaIds(), checkpoint_id) != null) return .ok;
        var store = storage.Store.init(self.gpa, s, .{}, .{ .kept = chain.deltaIds() }) catch |err| return storageFailure(err);
        defer store.deinit();
        store.moment(checkpoint_id) catch |err| return storageFailure(err);
        const taken = store.flushDisk() catch |err| return storageFailure(err);
        if (std.mem.indexOfScalar(u64, taken, checkpoint_id) == null) return failed;
        return .ok;
    }

    fn restoreCheckpoint(self: *HelperDriver, client: *control.Client, job: *Job, e: core.effects.RestoreCheckpoint) Stopping!Outcome {
        const id: u64 = @backingInt(e.computer);
        const m = self.stripe(id);
        m.lock();
        defer m.unlock();
        switch (try self.stopHelper(client, id)) {
            .stopped => {},
            .still_running => return .gave_up,
        }
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return failed;
        var l = readLease(dir) catch return failed;
        const effect: u64 = @backingInt(job.row.id);
        const save: u64 = @backingInt(e.save);
        // The swap is this effect's own: once the lease holds it, it ran. Between the swap and
        // the lease, the marker says whose swap it is, so that a restart does not run it again.
        if (l.disk != effect) {
            const mine = if (readRestoreMark(dir)) |mark| mark.effect == effect and mark.save == save else false;
            if (!mine) markRestore(dir, effect, save) catch return failed;
            const swapped = self.swap(dir, @backingInt(e.checkpoint), save, mine);
            switch (swapped) {
                .ok => {},
                .failed, .gave_up => return swapped,
            }
        }
        l.disk = effect;
        l.effect = @max(l.effect, effect);
        l.generation = e.helper_gen;
        l.fence_effect = 0;
        l.run = switch (job.snap.restart) {
            .none => false,
            .run, .pause => true,
        };
        self.leasePolicy(&l, job, if (job.snap.policy) |p| p.epoch else l.policy.epoch) catch return failed;
        self.leaseSecrets(&l, job.snap.secrets) catch return failed;
        lease_mod.write(dir, &l) catch return failed;
        var mark_buf: sys.PathBuf = undefined;
        const mark = sys.pathZ(&mark_buf, "{s}/{s}", .{ dir, restore_mark_name }) catch return failed;
        sys.unlink(mark) catch return failed;
        return switch (job.snap.restart) {
            .none => .ok,
            .run, .pause => self.bootAndHand(client, job, dir, &l, effect, job.snap.restart),
        };
    }

    /// Swaps the disk for checkpoint `target`. `mine`: this effect marked the swap before a
    /// restart, so a swap of `save` that committed, finished now or before, is its own.
    fn swap(self: *HelperDriver, dir: [:0]const u8, target: u64, save: u64, mine: bool) Outcome {
        var posix = storage.io.PosixStorageIo.init(dir) catch return failed;
        defer posix.deinit();
        const s = posix.storage();
        const recovered = storage.restore.recover(s) catch |err| return storageFailure(err);
        if (mine) {
            if (recovered) |r| if (r == save) return .ok;
            if (storage.restore.finished(s, save) catch |err| return storageFailure(err)) return .ok;
        }
        const chain = storage.chain.Chain.load(s) catch |err| return storageFailure(err);
        if (std.mem.indexOfScalar(u64, chain.deltaIds(), target) == null) return .{ .failed = .unknown_checkpoint };
        var store = storage.Store.init(self.gpa, s, .{}, .{ .kept = chain.deltaIds() }) catch |err| return storageFailure(err);
        defer store.deinit();
        storage.restore.run(&store, target, save) catch |err| switch (err) {
            error.Unfinished => storage.restore.finish(&store) catch |e| return storageFailure(e),
            else => return storageFailure(err),
        };
        return .ok;
    }

    fn forkComputer(self: *HelperDriver, client: *control.Client, job: *Job, e: *const core.effects.ForkComputer) Stopping!Outcome {
        const source: u64 = @backingInt(e.source);
        const fork: u64 = @backingInt(e.fork);
        const first = self.stripe(source);
        const second = self.stripe(fork);
        // Locked in the order of their stripes, and once when both share one.
        const a = if (@intFromPtr(first) <= @intFromPtr(second)) first else second;
        const b = if (a == first) second else first;
        a.lock();
        defer a.unlock();
        if (a != b) b.lock();
        defer if (a != b) b.unlock();

        var src_buf: sys.PathBuf = undefined;
        const src = self.computerDir(&src_buf, source) orelse return failed;
        var dst_buf: sys.PathBuf = undefined;
        const dst = self.computerDir(&dst_buf, fork) orelse return failed;
        self.makeDirs(dst) catch return failed;
        var disk_buf: sys.PathBuf = undefined;
        const disk = sys.pathZ(&disk_buf, "{s}/{s}", .{ dst, storage.chain.disk_name }) catch return failed;
        if (!exists(disk)) {
            // A running or paused source's store is its helper's: the helper makes the fork's
            // disk in the fork's folder. A stopped source's is made here.
            const by_helper: ?Outcome = switch (try self.askWithin(client, source, .{ .fork = .{ .target_id = @backingInt(e.checkpoint), .dest_dir = dst } }, self.config.fork_timeout_ms)) {
                .ok => null,
                .err, .status => failed,
                .absent, .lost => switch (self.life(source)) {
                    .gone => self.forkStopped(src, dst, @backingInt(e.checkpoint), fork),
                    .alive, .unknown => Outcome.gave_up,
                },
            };
            if (by_helper) |made| switch (made) {
                .ok => {},
                .failed, .gave_up => return made,
            };
        }
        self.provideSsh(dst, src, fork) catch return failed;
        if (readLease(dst)) |_| {} else |err| switch (err) {
            error.NotFound => {
                var l: Lease = .{ .computer = fork, .effect = @backingInt(job.row.id) };
                if (job.snap.policy) |p| l.policy.mode = leaseMode(p.mode);
                lease_mod.write(dst, &l) catch return failed;
            },
            error.Damaged => return failed,
        }
        self.refreshSsh(job);
        return .ok;
    }

    /// Makes the fork's disk from a checkpoint of a stopped source, scrubbed of login tokens, and
    /// moves it into the fork's folder.
    fn forkStopped(self: *HelperDriver, src: [:0]const u8, dst: [:0]const u8, checkpoint_id: u64, fork: u64) Outcome {
        var posix = storage.io.PosixStorageIo.init(src) catch return failed;
        defer posix.deinit();
        const s = posix.storage();
        _ = storage.restore.recover(s) catch |err| return storageFailure(err);
        const chain = storage.chain.Chain.load(s) catch |err| return storageFailure(err);
        if (std.mem.indexOfScalar(u64, chain.deltaIds(), checkpoint_id) == null) return .{ .failed = .unknown_checkpoint };
        var name_buf: [storage.io.name_max]u8 = undefined;
        const made_name = storage.chain.fork_raw(&name_buf, fork);
        const made = s.exists(made_name) catch |err| return storageFailure(err);
        if (!made) {
            var store = storage.Store.init(self.gpa, s, .{}, .{ .kept = chain.deltaIds() }) catch |err| return storageFailure(err);
            defer store.deinit();
            storage.fork.make(&store, .{ .checkpoint = checkpoint_id }, fork, &scrub_tokens) catch |err| return storageFailure(err);
        }
        var from_buf: sys.PathBuf = undefined;
        const from = sys.pathZ(&from_buf, "{s}/{s}", .{ src, made_name }) catch return failed;
        var to_buf: sys.PathBuf = undefined;
        const to = sys.pathZ(&to_buf, "{s}/{s}", .{ dst, storage.chain.disk_name }) catch return failed;
        sys.rename(from, to) catch return failed;
        sys.flushDir(dst) catch return failed;
        sys.flushDir(src) catch return failed;
        return .ok;
    }

    // --- links and ports

    fn openLink(self: *HelperDriver, e: *const core.effects.OpenLink) Outcome {
        const link = e.url.slice();
        // The link is read again at the last moment: `https`, a public host, nothing hidden.
        _ = signin.url.checkOuter(link) catch return failed;
        const runner = self.config.opener_runner orelse self.exec.runner();
        const args = [_][]const u8{ "--", link };
        runner.run(runner.ctx, signin.opener.open_path, &args) catch |err| return switch (err) {
            error.Failed, error.TimedOut => failed,
        };
        return .ok;
    }

    fn openPort(self: *HelperDriver, client: *control.Client, job: *Job, e: *const core.effects.OpenPort) Stopping!Outcome {
        // A port is opened for a sign-in's callback, with its link: a helper forwards no other.
        const url = job.snap.link_url orelse return failed;
        return switch (try self.ask(client, @backingInt(e.computer), .{ .open_port = .{ .port_id = @backingInt(e.port), .link_url = url.slice() } })) {
            .ok => .ok,
            .err => |code| switch (code) {
                .refused => .{ .failed = .port_busy },
                .bad_command, .frame_too_long, .failed => failed,
            },
            .status, .absent => failed,
            .lost => .gave_up,
        };
    }

    fn closePort(self: *HelperDriver, client: *control.Client, job: *Job, port: u64) Stopping!Outcome {
        const id = job.snap.port_computer orelse return .ok;
        return switch (try self.ask(client, id, .{ .close_port = .{ .port_id = port } })) {
            .ok => .ok,
            .err, .status => failed,
            .absent, .lost => switch (self.life(id)) {
                // The port ended with its helper.
                .gone => .ok,
                .alive, .unknown => .gave_up,
            },
        };
    }

    // -----------------------------------------------------------------------------------------
    // Talking to a helper
    // -----------------------------------------------------------------------------------------

    /// Sends `cmd` on a connection of its own and reads its reply. What the helper says unasked
    /// meanwhile reaches the sink.
    fn ask(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command) Stopping!Asked {
        return self.askWithin(client, id, cmd, self.config.cmd_timeout_ms);
    }

    /// As `ask`, with `timeout_ms` for the command in place of `cmd_timeout_ms`.
    fn askWithin(self: *HelperDriver, client: *control.Client, id: u64, cmd: control.Command, timeout_ms: u32) Stopping!Asked {
        if (self.stopped()) return error.Stopping;
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return .absent;
        client.open(path, sys.geteuid(), timeout_ms) catch |err| return switch (err) {
            error.Unreachable => .absent,
            error.WrongPeer, error.SendFailed, error.TooLong, error.BadText, error.Closed, error.RecvFailed, error.BadReply => .lost,
        };
        defer client.close();
        client.send(cmd) catch return .lost;
        // A helper that says things unasked without end never holds the command past its time.
        const deadline = deadlineIn(timeout_ms);
        while (true) {
            if (self.stopped()) return error.Stopping;
            if (passed(deadline)) return .lost;
            const r = client.next() catch return .lost;
            switch (r) {
                .ok => return .ok,
                .err => |e| return .{ .err = e.code },
                .status => |s| return .{ .status = .{ .generation = s.generation, .phase = s.phase } },
                .link_requested, .port_finished => self.unasked(id, r),
            }
        }
    }

    /// Hands what a helper said unasked to the sink.
    fn unasked(self: *HelperDriver, id: u64, r: control.Reply) void {
        const sink = self.sink orelse return;
        const observation: driver_mod.Observation = switch (r) {
            .link_requested => |l| blk: {
                const gen = self.watching(id) orelse return self.dropEvent();
                const url = api.Url.init(l.url) catch return self.dropEvent();
                break :blk .{ .link_requested = .{ .computer = @fromBackingInt(id), .helper_gen = gen, .url = url } };
            },
            .port_finished => |p| .{ .port_finished = .{ .port = @fromBackingInt(p.port_id) } },
            .ok, .err, .status => return,
        };
        sink.observe(observation) catch |err| switch (err) {
            error.Full => self.dropEvent(),
        };
    }

    fn dropEvent(self: *HelperDriver) void {
        _ = self.events_dropped.fetchAdd(1, .monotonic);
    }

    /// Whether the computer's helper holds its lock. A folder that is not there holds no helper.
    fn life(self: *HelperDriver, id: u64) Life {
        var dir_buf: sys.PathBuf = undefined;
        const dir = self.computerDir(&dir_buf, id) orelse return .unknown;
        var lock_buf: sys.PathBuf = undefined;
        const path = sys.pathZ(&lock_buf, "{s}/{s}", .{ dir, lock_mod.file_name }) catch return .unknown;
        if (!exists(dir)) return .gone;
        const free = lock_mod.probeFree(path) catch |err| return switch (err) {
            error.NotFound => .gone,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.LockFailed => .unknown,
        };
        return if (free) .gone else .alive;
    }

    const Launched = struct { pid: ?c.pid_t, lifeline: ?sys.Fd };

    /// Starts the helper of generation `gen`: by `posix_spawn`, with the read end of its lifeline
    /// at descriptor 3, or as a launchd job.
    fn launch(self: *HelperDriver, dir: [:0]const u8, id: u64, gen: u32) error{LaunchFailed}!Launched {
        var hex: [16]u8 = undefined;
        lease_mod.hex16(&hex, id);
        var argv: Argv = .{};
        argv.add(self.config.helper_bin) catch return error.LaunchFailed;
        for ([_][]const u8{ "run", "--computer", &hex, "--data", self.config.data_dir }) |a| argv.add(a) catch return error.LaunchFailed;
        argv.add("--generation") catch return error.LaunchFailed;
        argv.addInt(gen) catch return error.LaunchFailed;
        const paths = [_][2][]const u8{ .{ "--libkrun", self.config.libkrun_path }, .{ "--gvproxy", self.config.gvproxy_path }, .{ "--kernel", self.config.kernel_path } };
        for (paths) |p| if (p[1].len > 0) {
            argv.add(p[0]) catch return error.LaunchFailed;
            argv.add(p[1]) catch return error.LaunchFailed;
        };
        switch (self.config.launch_mode) {
            .direct => {
                var fds: [2]c.fd_t = undefined;
                if (c.pipe(&fds) != 0) return error.LaunchFailed;
                for (fds) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
                argv.add("--lifeline") catch return error.LaunchFailed;
                argv.add("3") catch return error.LaunchFailed;
                const pid = spawn.spawn(.{
                    .path = argv.ptr(0),
                    .argv = argv.list(),
                    .env = &spawn.clean_env,
                    .keep = &.{.{ .from = fds[0], .to = 3 }},
                }) catch {
                    sys.close(fds[0]);
                    sys.close(fds[1]);
                    return error.LaunchFailed;
                };
                sys.close(fds[0]);
                return .{ .pid = pid, .lifeline = fds[1] };
            },
            .launchd => {
                var text_buf: [16 * 1024]u8 = undefined;
                var w: std.Io.Writer = .fixed(&text_buf);
                var log_buf: sys.PathBuf = undefined;
                const log = sys.pathZ(&log_buf, "{s}/helper.log", .{dir}) catch return error.LaunchFailed;
                launchd.plist(&w, .{ .computer = id, .argv = argv.slices(), .log_path = log }) catch return error.LaunchFailed;
                sys.writeFileAtomic(dir, "helper.plist", w.buffered()) catch return error.LaunchFailed;
                var plist_buf: sys.PathBuf = undefined;
                const plist = sys.pathZ(&plist_buf, "{s}/helper.plist", .{dir}) catch return error.LaunchFailed;
                // A job of the label left from an earlier generation is unloaded first: launchd
                // bootstraps a label only once.
                _ = self.launchctl(.bootout, id, plist);
                const code = self.launchctl(.bootstrap, id, plist) orelse return error.LaunchFailed;
                if (code != 0) return error.LaunchFailed;
                return .{ .pid = null, .lifeline = null };
            },
        }
    }

    /// Runs `launchctl` for computer `id`: its exit code, or null when it did not run.
    fn launchctl(self: *HelperDriver, cmd: launchd.Command, id: u64, plist: []const u8) ?u8 {
        var buf: [256]u8 = undefined;
        var args: [5][]const u8 = undefined;
        const list = launchd.argvOf(cmd, sys.geteuid(), id, plist, &buf, &args) catch return null;
        var argv: Argv = .{};
        argv.add(self.config.launchctl_path) catch return null;
        for (list[1..]) |a| argv.add(a) catch return null;
        const pid = spawn.spawn(.{ .path = argv.ptr(0), .argv = argv.list(), .env = &spawn.clean_env }) catch return null;
        const ended = spawn.wait(pid) catch return null;
        return switch (ended) {
            .code => |code| code,
            .signal => null,
        };
    }

    fn bootout(self: *HelperDriver, id: u64) void {
        switch (self.config.launch_mode) {
            .direct => {},
            .launchd => _ = self.launchctl(.bootout, id, ""),
        }
    }

    /// Kills a helper wanted gone: the child this driver spawned, or the launchd job by its
    /// label, never a pid launchd may have given to another process since.
    fn kill(self: *HelperDriver, id: u64, pid: ?c.pid_t) void {
        switch (self.config.launch_mode) {
            .direct => if (pid) |p| {
                spawn.killChild(p) catch |err| switch (err) {
                    error.KillFailed => {},
                };
            },
            .launchd => _ = self.launchctl(.kill, id, ""),
        }
    }

    /// Whether the engine holds the lifeline of helper `gen` of computer `id`, which it watches,
    /// taking it from the helper when it does not yet. A helper gives its lifeline once, so
    /// claims take turns: the start and the monitor never both ask.
    fn ensureLifeline(self: *HelperDriver, id: u64, gen: u32) bool {
        self.lifeline_mutex.lock();
        defer self.lifeline_mutex.unlock();
        const held = self.lifelineOf(id, gen) orelse return false;
        if (held) return true;
        const line = self.claimLifeline(id) orelse return false;
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        for (&self.watched) |*w| if (w.used and w.computer == id and w.generation == gen and w.lifeline == null) {
            w.lifeline = line;
            return true;
        };
        // Let go of meanwhile: the line goes with the helper it was of.
        sys.close(line);
        return false;
    }

    /// Whether the watched helper `gen` of computer `id` has its lifeline held; null when no such
    /// helper is watched.
    fn lifelineOf(self: *HelperDriver, id: u64, gen: u32) ?bool {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        for (&self.watched) |*w| if (w.used and w.computer == id and w.generation == gen) return w.lifeline != null;
        return null;
    }

    /// Takes the write end of the lifeline from computer `id`'s helper; null when it gives none.
    fn claimLifeline(self: *HelperDriver, id: u64) ?sys.Fd {
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return null;
        const line = control.takeLifeline(path, sys.geteuid(), self.config.cmd_timeout_ms) catch |err| switch (err) {
            error.Unreachable, error.WrongPeer, error.RecvFailed, error.Refused => return null,
        };
        // Held only by the engine: no program it starts later inherits it.
        _ = c.fcntl(line, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        return line;
    }

    /// Ends the computer's gvproxy: its lifeline is closed (`GvKill`), in either launch mode,
    /// and never the helper.
    fn cutLifeline(self: *HelperDriver, id: u64) void {
        // Claims and cuts take turns: a line being claimed is cut once it is held.
        self.lifeline_mutex.lock();
        defer self.lifeline_mutex.unlock();
        var cut = false;
        {
            self.watch_mutex.lock();
            defer self.watch_mutex.unlock();
            for (&self.watched) |*w| if (w.used and w.computer == id) {
                if (w.lifeline) |fd| {
                    sys.close(fd);
                    w.lifeline = null;
                    cut = true;
                }
                // The fresh line of the gvproxy the helper starts again is claimed at once.
                w.lifeline_next_ns = 0;
            };
        }
        switch (self.config.launch_mode) {
            .direct => {},
            // A launchd helper's fresh line not yet claimed, as while its gvproxy started
            // again, is taken and closed now: no narrowing cut ever skips one.
            .launchd => if (!cut) {
                if (self.claimLifeline(id)) |line| sys.close(line);
            },
        }
    }

    // -----------------------------------------------------------------------------------------
    // The monitor
    // -----------------------------------------------------------------------------------------

    fn watch(self: *HelperDriver, id: u64, gen: u32, pid: ?c.pid_t, lifeline: ?sys.Fd) void {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        var free: ?*Watched = null;
        for (&self.watched) |*w| {
            if (w.used and w.computer == id) {
                // A later generation takes the place of an earlier one, never the other way.
                if (w.generation > gen) {
                    if (lifeline) |fd| sys.close(fd);
                    return;
                }
                if (w.generation < gen) {
                    // The earlier helper's connection and lifeline are of a helper that is gone.
                    if (w.fd) |fd| sys.close(fd);
                    w.fd = null;
                    w.len = 0;
                    if (w.lifeline) |fd| sys.close(fd);
                    w.lifeline = null;
                    w.generation = gen;
                    w.lifeline_next_ns = 0;
                }
                // The same helper watched again keeps its lifeline unless it is given a new one.
                if (lifeline) |new| {
                    if (w.lifeline) |old| if (old != new) sys.close(old);
                    w.lifeline = new;
                }
                if (pid) |p| w.pid = p;
                return;
            }
            if (!w.used and free == null) free = w;
        }
        const slot = free orelse {
            // Every place is taken, which the engine's limits never let happen: the helper is
            // not watched, and its lifeline stays with nobody.
            if (lifeline) |fd| sys.close(fd);
            return;
        };
        slot.* = .{ .used = true, .computer = id, .generation = gen, .pid = pid, .lifeline = lifeline };
    }

    /// Stops watching the computer's helper and hands back what the monitor held of it.
    fn unwatch(self: *HelperDriver, id: u64) ?Watched {
        self.watch_mutex.lock();
        defer self.watch_mutex.unlock();
        for (&self.watched) |*w| if (w.used and w.computer == id) {
            const held = w.*;
            if (w.fd) |fd| sys.close(fd);
            w.* = .{};
            return held;
        };
        return null;
    }

    /// Who a place of `watched` held when the monitor looked, to act on it with the lock let go
    /// and check, once it is taken again, that the place still holds that helper.
    const Seen = struct { at: usize, computer: u64, generation: u32, claim: bool };

    fn monitorMain(self: *HelperDriver) void {
        var fds: [watch_max]socket.PollFd = undefined;
        var at: [watch_max]usize = undefined;
        var places: [watch_max]Seen = undefined;
        var connected: [watch_max]?sys.Fd = undefined;
        var lives: [watch_max]Life = undefined;
        while (!self.stopped()) {
            // Who is watched, and who has no connection yet. A clock that does not read asks for
            // no lifeline this turn.
            const now: ?u64 = sys.tryAwakeNs() catch null;
            var m: usize = 0;
            self.watch_mutex.lock();
            for (&self.watched, 0..) |*w, i| {
                if (!w.used) continue;
                // A launchd helper whose lifeline the engine does not hold, adopted after a
                // restart or whose line a narrowing ended, is asked for a fresh one, at most once
                // every `lifeline_retry_ms`.
                const claim = switch (self.config.launch_mode) {
                    .direct => false,
                    .launchd => if (now) |t| w.lifeline == null and t >= w.lifeline_next_ns else false,
                };
                if (claim) w.lifeline_next_ns = (now orelse w.lifeline_next_ns) + @as(u64, self.config.lifeline_retry_ms) * std.time.ns_per_ms;
                places[m] = .{ .at = i, .computer = w.computer, .generation = w.generation, .claim = claim };
                connected[m] = if (w.fd) |fd| fd else null;
                m += 1;
            }
            self.watch_mutex.unlock();
            // Connections are opened and locks probed with the lock let go: neither holds up a
            // worker that watches or lets go of a helper.
            for (places[0..m], connected[0..m]) |p, *conn| {
                conn.* = if (conn.* == null) self.connectTo(p.computer) else null;
            }
            for (places[0..m], lives[0..m]) |p, *l| l.* = self.life(p.computer);
            for (places[0..m]) |p| if (p.claim) {
                _ = self.ensureLifeline(p.computer, p.generation);
            };

            var n: usize = 0;
            self.watch_mutex.lock();
            for (places[0..m], connected[0..m]) |p, conn| {
                const fresh = conn orelse continue;
                const w = &self.watched[p.at];
                if (w.used and w.computer == p.computer and w.generation == p.generation and w.fd == null) {
                    w.fd = fresh;
                    w.len = 0;
                } else sys.close(fresh);
            }

            for (&self.watched, 0..) |*w, i| {
                const fd = if (w.used) w.fd orelse continue else continue;
                fds[n] = .{ .fd = fd, .events = socket.poll_in, .revents = 0 };
                at[n] = i;
                n += 1;
            }
            self.watch_mutex.unlock();

            const timeout: c_int = @intCast(@min(self.config.poll_ms, 1000));
            if (n == 0) sys.sleepMs(self.config.poll_ms) else _ = c.poll(&fds, @intCast(n), timeout);

            self.watch_mutex.lock();
            for (fds[0..n], at[0..n]) |p, i| {
                if (p.revents == 0) continue;
                const w = &self.watched[i];
                // The place may have been let go and taken again while the monitor waited.
                if (w.fd == null or w.fd.? != p.fd) continue;
                self.readWatched(w, i);
            }
            // A helper seen gone before the wait is reported only if its place still holds it:
            // one watched again since, of a later generation, is not taken for gone.
            for (places[0..m], lives[0..m]) |p, l| switch (l) {
                .gone => {
                    const w = &self.watched[p.at];
                    if (w.used and w.computer == p.computer and w.generation == p.generation) self.exited(w);
                },
                .alive, .unknown => {},
            };
            self.watch_mutex.unlock();
        }
    }

    /// The monitor's connection to computer `id`'s helper, opened with `ping`: where what it
    /// says unasked comes. Null when it does not listen.
    fn connectTo(self: *HelperDriver, id: u64) ?sys.Fd {
        var buf: [socket.path_len_max + 1]u8 = undefined;
        const path = control.socketPath(&buf, self.config.data_dir, id) catch return null;
        const fd = socket.connect(path) catch return null;
        if (!socket.peerIs(fd, sys.geteuid())) {
            sys.close(fd);
            return null;
        }
        socket.setTimeouts(fd, self.config.cmd_timeout_ms);
        socket.sendAll(fd, "{\"ping\":{}}\n") catch {
            sys.close(fd);
            return null;
        };
        sys.setNonBlocking(fd) catch {
            sys.close(fd);
            return null;
        };
        return fd;
    }

    fn readWatched(self: *HelperDriver, w: *Watched, i: usize) void {
        const buf = &self.lines[i];
        const fd = w.fd orelse return;
        const got = socket.recvSome(fd, buf[w.len..]) catch return self.closeWatched(w);
        const n = got orelse return;
        if (n == 0) return self.closeWatched(w);
        w.len += n;
        while (std.mem.indexOfScalar(u8, buf[0..w.len], '\n')) |nl| {
            defer std.crypto.secureZero(u8, &self.scratch);
            if (control_json.parse(control.Reply, buf[0..nl], &self.scratch)) |r| {
                self.unaskedLocked(w, r);
            } else |err| switch (err) {
                error.Invalid => self.dropEvent(),
            }
            const rest = w.len - (nl + 1);
            std.mem.copyForwards(u8, buf[0..rest], buf[nl + 1 .. w.len]);
            w.len = rest;
        }
        if (w.len == buf.len) self.closeWatched(w);
    }

    /// As `unasked`, under the watch lock the monitor holds.
    fn unaskedLocked(self: *HelperDriver, w: *const Watched, r: control.Reply) void {
        const sink = self.sink orelse return;
        const observation: driver_mod.Observation = switch (r) {
            .link_requested => |l| blk: {
                const url = api.Url.init(l.url) catch return self.dropEvent();
                break :blk .{ .link_requested = .{ .computer = @fromBackingInt(w.computer), .helper_gen = w.generation, .url = url } };
            },
            .port_finished => |p| .{ .port_finished = .{ .port = @fromBackingInt(p.port_id) } },
            .ok, .err, .status => return,
        };
        sink.observe(observation) catch |err| switch (err) {
            error.Full => self.dropEvent(),
        };
    }

    fn closeWatched(self: *HelperDriver, w: *Watched) void {
        _ = self;
        if (w.fd) |fd| sys.close(fd);
        w.fd = null;
        w.len = 0;
    }

    /// A watched helper's lock is free: its exit reaches the sink, and its place is let go.
    fn exited(self: *HelperDriver, w: *Watched) void {
        if (self.sink) |sink| sink.observe(.{ .computer_exited = .{ .computer = @fromBackingInt(w.computer), .helper_gen = w.generation } }) catch |err| switch (err) {
            // An exit always has its place.
            error.Full => self.dropEvent(),
        };
        releaseWatched(w);
    }
};

/// Closes what a watched place holds and frees it.
fn releaseWatched(w: *Watched) void {
    if (w.fd) |fd| sys.close(fd);
    if (w.lifeline) |fd| sys.close(fd);
    if (w.pid) |p| reapQuietly(p);
    w.* = .{};
}

/// The file that names the restore whose swap is out: its effect and its save, until the lease
/// holds the effect.
pub const restore_mark_name = "restore.effect";

pub const RestoreMark = struct { effect: u64, save: u64 };

/// Writes the mark of restore `effect`, with save `save`, durably, before its swap.
pub fn markRestore(dir: [:0]const u8, effect: u64, save: u64) error{ WriteFailed, NameTooLong }!void {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, bytes[0..8], effect, .little);
    std.mem.writeInt(u64, bytes[8..16], save, .little);
    return sys.writeFileAtomic(dir, restore_mark_name, &bytes);
}

/// The mark of a restore whose swap is out; null when there is none, or it does not read.
fn readRestoreMark(dir: [:0]const u8) ?RestoreMark {
    var buf: sys.PathBuf = undefined;
    const path = sys.pathZ(&buf, "{s}/{s}", .{ dir, restore_mark_name }) catch return null;
    const fd = sys.open(path, .read) catch return null;
    defer sys.close(fd);
    var bytes: [17]u8 = undefined;
    const n = sys.preadFull(fd, &bytes, 0) catch return null;
    if (n != 16) return null;
    return .{ .effect = std.mem.readInt(u64, bytes[0..8], .little), .save = std.mem.readInt(u64, bytes[8..16], .little) };
}

/// Ends a helper launched for a start that is let go before it booted: its lifeline closed, the
/// child this driver spawned killed and reaped.
fn abandonLaunch(pid: ?c.pid_t, lifeline: ?sys.Fd) void {
    if (lifeline) |fd| sys.close(fd);
    const p = pid orelse return;
    spawn.killChild(p) catch |err| switch (err) {
        // Already reaped by the wait: nothing is left of it.
        error.KillFailed => return,
    };
    _ = spawn.wait(p) catch |err| switch (err) {
        error.WaitFailed => {},
    };
}

/// Reaps an ended child without waiting; one still running is left.
fn reapQuietly(pid: c.pid_t) void {
    _ = spawn.reap(pid) catch |err| switch (err) {
        error.WaitFailed => {},
    };
}

const failed: Outcome = .{ .failed = .failed };

/// The worse of two outcomes: a failure over giving up over done.
fn worse(a: Outcome, b: Outcome) Outcome {
    const rank = struct {
        fn of(o: Outcome) u8 {
            return switch (o) {
                .ok => 0,
                .gave_up => 1,
                .failed => 2,
            };
        }
    }.of;
    return if (rank(b) > rank(a)) b else a;
}

fn phaseBooted(p: control.Phase) bool {
    return switch (p) {
        .booted, .paused => true,
        .waiting, .holding, .exited => false,
    };
}

fn storageFailure(err: anyerror) Outcome {
    return switch (err) {
        error.NoSpace => .{ .failed = .disk_too_small },
        else => failed,
    };
}

fn leaseMode(mode: api.NetworkMode) lease_mod.Mode {
    return switch (mode) {
        .open => .open,
        .limited => .limited,
        .closed => .closed,
    };
}

// ---------------------------------------------------------------------------------------------
// Reading the engine's state
// ---------------------------------------------------------------------------------------------

fn computerRow(st: *const core.State, id: core.ids.ComputerId) ?*const api.ComputerRow {
    for (st.computers.constSlice()) |*row| if (row.id == id) return row;
    return null;
}

fn policyOf(st: *const core.State, id: core.ids.ComputerId) ?PolicyCopy {
    const row = computerRow(st, id) orelse return null;
    return .{ .epoch = row.policy_epoch, .mode = row.network_mode, .hosts = row.hosts };
}

fn addHost(p: *PolicyCopy, host: *const api.Host) void {
    for (p.hosts.constSlice()) |*h| if (h.eql(host)) return;
    p.hosts.append(host.*) catch |err| switch (err) {
        error.Full => p.overflow = true,
    };
}

fn removeHost(p: *PolicyCopy, host: *const api.Host) void {
    var i: usize = 0;
    while (i < p.hosts.len) {
        if (p.hosts.items[i].eql(host)) p.hosts.orderedRemove(i) else i += 1;
    }
}

fn fillSecret(out: *SecretCopy, v: EngineView, st: *const core.State, id: core.ids.SecretId) void {
    out.* = .{ .id = @backingInt(id), .name = .{}, .hosts = .{}, .value = undefined, .len = 0, .missing = true };
    std.crypto.secureZero(u8, &out.value);
    for (st.secrets.constSlice()) |*s| if (s.id == id) {
        out.name = s.name;
        out.hosts = s.hosts;
    };
    if (v.secretValue(id, &out.value)) |value| {
        out.len = value.len;
        out.missing = false;
    }
}

/// What a restore leaves its computer as: what it was before the restore began.
fn restartOf(st: *const core.State, op: core.ids.OperationId) Restart {
    for (st.operations.constSlice()) |*o| if (o.id == op) return switch (o.work) {
        .restore => |w| switch (w.before) {
            .running => .run,
            .paused => .pause,
            .setting_up, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .not_observed => .none,
        },
        .setup, .fork, .control, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => .none,
        .create_checkpoint, .open_link, .bind_callback, .open_port, .close_port => .none,
    };
    return .none;
}

/// The link a sign-in's callback port is bound for.
fn linkOf(st: *const core.State, op: core.ids.OperationId) ?api.Url {
    for (st.operations.constSlice()) |*o| if (o.id == op) return switch (o.work) {
        .bind_callback => |*b| b.link.url,
        .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => null,
        .create_checkpoint, .open_link, .open_port, .close_port => null,
    };
    return null;
}

fn portComputer(st: *const core.State, op: core.ids.OperationId, port: core.ids.PortId) ?u64 {
    for (st.operations.constSlice()) |*o| {
        if (o.id != op) continue;
        switch (o.work) {
            .close_port => |w| return @backingInt(w.computer),
            .setup, .fork, .control, .restore, .set_mode, .allow_host, .revoke_host, .attach_secret, .detach_secret, .delete_secret => {},
            .create_checkpoint, .open_link, .bind_callback, .open_port => {},
        }
    }
    for (st.ports.constSlice()) |*p| if (p.id == port) return @backingInt(p.computer);
    return null;
}

// ---------------------------------------------------------------------------------------------
// Folders, leases and files
// ---------------------------------------------------------------------------------------------

const LeaseReadError = error{ NotFound, Damaged };

fn readLease(dir: [:0]const u8) LeaseReadError!Lease {
    return lease_mod.read(dir) catch |err| switch (err) {
        error.NotFound => error.NotFound,
        else => error.Damaged,
    };
}

fn unleaseSecret(l: *Lease, secret: u64) void {
    var i: usize = 0;
    while (i < l.secret_count) {
        if (l.secrets[i] == secret) {
            l.secret_count -= 1;
            l.secrets[i] = l.secrets[l.secret_count];
            l.secrets[l.secret_count] = 0;
        } else i += 1;
    }
}

fn exists(path: [:0]const u8) bool {
    _ = sys.stat(path) catch return false;
    return true;
}

/// The key `ssh` signs in to a computer with, in `{computer}/ssh/` and beside the base disk.
const ssh_identity = "id_ed25519";
/// The base image's SSH host key, saved beside the base disk by `prep-base.sh`.
const base_host_key = "ssh_host_ed25519_key.pub";
/// The longest SSH key file read.
const ssh_file_max = 16 * 1024;

/// The file at `path`, or null when there is none.
fn readOptional(gpa: std.mem.Allocator, path: [:0]const u8) error{Failed}!?[]u8 {
    return sys.readFileAlloc(gpa, path, ssh_file_max) catch |err| switch (err) {
        error.NotFound => null,
        else => error.Failed,
    };
}

/// An `ssh-ed25519` public key blob: its type and its 32 bytes, each as an SSH string (RFC 8709).
const ed25519_blob_prefix = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
const ed25519_blob_len = ed25519_blob_prefix.len + 32;

/// The line of `known_hosts` that pins the host key `text` (an OpenSSH `.pub`: `ssh-ed25519`,
/// the key's blob in base64 and maybe a comment, on one line) for `silo-<id>`; null when `text`
/// is not one such line or its blob is not one `ssh-ed25519` key.
fn knownHostsLine(out: []u8, id: u64, text: []const u8) ?[]const u8 {
    const line = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    for (line) |ch| if (ch < 0x20 or ch > 0x7e) return null;
    var parts = std.mem.splitScalar(u8, line, ' ');
    const kind = parts.next() orelse return null;
    const key = parts.next() orelse return null;
    if (!std.mem.eql(u8, kind, "ssh-ed25519")) return null;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(key) catch return null;
    if (n != ed25519_blob_len) return null;
    var blob: [ed25519_blob_len]u8 = undefined;
    dec.decode(&blob, key) catch return null;
    if (!std.mem.eql(u8, blob[0..ed25519_blob_prefix.len], ed25519_blob_prefix)) return null;
    return std.fmt.bufPrint(out, "silo-{d} ssh-ed25519 {s}\n", .{ id, key }) catch null;
}

/// The awake time `ms` from now; null when the clock does not read.
fn deadlineIn(ms: u32) ?u64 {
    const now = sys.tryAwakeNs() catch return null;
    return now + @as(u64, ms) * std.time.ns_per_ms;
}

/// Whether the awake clock passed `deadline`; a clock that fails counts as passed, so no wait
/// is without end.
fn passed(deadline: ?u64) bool {
    const d = deadline orelse return true;
    const now = sys.tryAwakeNs() catch return true;
    return now >= d;
}

/// Removes `path` and everything under it, `depth` levels down at most.
pub fn removeTree(gpa: std.mem.Allocator, path: [:0]const u8, depth: u8) error{Failed}!void {
    const names = sys.listDir(gpa, path) catch |err| switch (err) {
        error.NotFound => return,
        error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists, error.OutOfMemory => return error.Failed,
    };
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var buf: sys.PathBuf = undefined;
        const child = sys.pathZ(&buf, "{s}/{s}", .{ path, name }) catch return error.Failed;
        const info = sys.stat(child) catch |err| switch (err) {
            error.NotFound => continue,
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return error.Failed,
        };
        switch (info.kind) {
            .directory => {
                if (depth == 0) return error.Failed;
                try removeTree(gpa, child, depth - 1);
            },
            .file, .socket, .symlink, .other => sys.unlink(child) catch return error.Failed,
        }
    }
    sys.rmdir(path) catch return error.Failed;
}

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

/// A copy of `from` at `to`, which must not exist: a block-sharing clone where the volume makes
/// one, else a copy of every byte, flushed. A full volume is `NoSpace`.
fn cloneFile(from: [:0]const u8, to: [:0]const u8) error{ NoSpace, Failed }!void {
    sys.unlink(to) catch return error.Failed;
    if (sys.is_darwin) {
        if (clonefile(from.ptr, to.ptr, 0) == 0) {
            sys.chmod(to, 0o600) catch return error.Failed;
            return;
        }
        switch (c.errno(@as(c_int, -1))) {
            .NOSPC => return error.NoSpace,
            // Another volume, or one that makes no clones: copied byte by byte.
            .XDEV, .OPNOTSUPP => {},
            else => return error.Failed,
        }
    }
    const src = sys.open(from, .read) catch return error.Failed;
    defer sys.close(src);
    const dst = sys.open(to, .create_exclusive) catch return error.Failed;
    var ok = false;
    defer {
        sys.close(dst);
        if (!ok) sys.unlink(to) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = sys.readSome(src, &buf) catch return error.Failed;
        if (n == 0) break;
        var done: usize = 0;
        while (done < n) {
            const rc = c.write(dst, buf[done..n].ptr, n - done);
            if (rc < 0) switch (c.errno(rc)) {
                .INTR => continue,
                .NOSPC => return error.NoSpace,
                else => return error.Failed,
            };
            if (rc == 0) return error.Failed;
            done += @intCast(rc);
        }
    }
    sys.flush(dst) catch return error.NoSpace;
    ok = true;
}

/// A program's arguments, each ended by a zero byte, for `posix_spawn`.
const Argv = struct {
    storage: [8 * 1024]u8 = undefined,
    used: usize = 0,
    ptrs: [argv_max + 1]?[*:0]const u8 = @splat(null),
    texts: [argv_max][]const u8 = undefined,
    n: usize = 0,

    const argv_max = 32;

    fn add(a: *Argv, text: []const u8) error{TooLong}!void {
        if (a.n == argv_max or a.used + text.len + 1 > a.storage.len) return error.TooLong;
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.TooLong;
        @memcpy(a.storage[a.used..][0..text.len], text);
        a.storage[a.used + text.len] = 0;
        a.ptrs[a.n] = a.storage[a.used .. a.used + text.len :0].ptr;
        a.texts[a.n] = a.storage[a.used..][0..text.len];
        a.used += text.len + 1;
        a.n += 1;
    }

    fn addInt(a: *Argv, v: u64) error{TooLong}!void {
        var buf: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return error.TooLong;
        return a.add(text);
    }

    fn ptr(a: *const Argv, i: usize) [*:0]const u8 {
        return a.ptrs[i].?;
    }

    fn list(a: *const Argv) [*:null]const ?[*:0]const u8 {
        return a.ptrs[0..a.n :null].ptr;
    }

    fn slices(a: *const Argv) []const []const u8 {
        return a.texts[0..a.n];
    }
};

test {
    _ = @import("helper_test.zig");
}
