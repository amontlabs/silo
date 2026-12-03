//! A computer's helper as the engine starts it, `silo-helper run` (`computers-linux-main-on-a-mac`,
//! Cluster A `SiloHelper`). One process per computer and generation:
//!
//! 1. **Claim.** It waits for the computer's lock, reading the lease while it waits, and claims
//!    its generation in `booted` (`helper_daemon.waitForLock`). A lease that no longer names it,
//!    or a generation claimed before, ends it with nothing booted.
//! 2. **Storage.** The delta store of `{computer}/disk.raw` (`storage.startup`), the journal's
//!    observer when the disk holds ext4, the matcher, the write hook over the store
//!    (`block_hook`), and the bridge of the report rings and the observer into the matcher
//!    (`ring_matcher`).
//! 3. **Network.** The boundary with the lease's policy, Silo's resolver on loopback, the
//!    hand-off socket, and gvproxy under its guard (`managed_net.zig`). Without gvproxy, the
//!    computer has no network device at all.
//! 4. **Machine.** The kernel and its command line (` silo.fork=<token>` when the folder holds a
//!    fork's token, so a fork makes its own SSH host keys), the root disk with the write hook,
//!    the report ring, the network link, vsock (SSH on 22, the `BROWSER` links on 2201, the
//!    callbacks on 2202, the boundary's authority on 2203), hvc0 on a pty read into
//!    `console.log`, a balloon, a random number device and the stop device.
//! 5. **Control.** `{data}/h/<hex16>.sock`, served to every connection at once (`serve.zig`).
//!
//! From the start, the lines of the boundary, the disk tap and Silo's kernel go to the engine's
//! recorder on `{data}/run/record.sock`, and the matcher's opinions to
//! `{computer}/opinions.jsonl` (`managed_record.zig`).
//!
//! The machine then runs on the calling thread. When the guest powers off, libkrun ends the
//! process, and the lock goes with it. A stand-in for libkrun returns instead, and `deinit` tears
//! everything down in the reverse order.
//!
//! Every command is taken under one lock, one at a time: a pause, a checkpoint and a policy
//! never interleave.

const std = @import("std");
const io = @import("io");
const daemon = @import("helper_daemon");
const adapters = @import("helper_adapters");
const storage = @import("storage");
const matcher_mod = @import("matcher");
const serve = @import("serve.zig");
const process = @import("process.zig");
const net_mod = @import("managed_net.zig");
const signin_mod = @import("managed_signin.zig");
const ssh_mod = @import("managed_ssh.zig");
const ring_map = @import("ring_map.zig");
const record_mod = @import("managed_record.zig");

const c = std.c;
const sys = io.sys;
const krun = daemon.krun;
const lease = daemon.lease;
const control = daemon.control;
const ring_drain = daemon.ring_drain;
const block_hook = adapters.block_hook;
const ring_matcher = adapters.ring_matcher;
const observer = storage.observer;
const ext4 = storage.ext4;

pub const Fd = sys.Fd;
pub const Gvproxy = net_mod.Gvproxy;
pub const Net = net_mod.Net;

/// The report ring's size.
pub const ring_bytes: usize = 2 * 1024 * 1024;
/// The guest's root disk as its kernel names it (`new_encode_dev`): virtio-blk's major is given
/// out at boot, 253 or 254, minor 0. The first is the device the disk source names its facts by;
/// the bridge names a file report on either by it. Linux 6.12 on Silo's image gives 253.
pub const root_devs = [_]u32{ 253 << 8, 254 << 8 };
/// The slots of each ring one drain reads, and the drains one call makes while each fills it.
const drain_slots = 1024;
const drain_batches = 64;
/// How long a waited pause or resume may take.
pub const pause_timeout_ms: u32 = 5000;
/// Login tokens a fork's scrub overwrites, by the prefix each program gives them: the storage's
/// one list, which a fork of a stopped computer is scrubbed of too.
pub const login_token_prefixes = storage.scrub.login_token_prefixes;

pub const Options = struct {
    computer: u64,
    data: []const u8,
    generation: u64,
    kernel: []const u8,
    /// gvproxy under its guard; null: the computer has no network device.
    gvproxy: ?Gvproxy = null,
    /// The read end of the engine's lifeline; null: the helper makes one (`takeLifelineFd`).
    lifeline: ?Fd = null,
    vcpus: u8 = 4,
    ram_mib: u32 = 4096,
    /// The roots the boundary checks hosts against.
    roots: []const u8 = "/etc/ssl/cert.pem",
    /// hvc0 on a pty read into `console.log`; false: libkrun's log.
    pty: bool = true,
    /// How often the lease is read while the lock is held by another helper.
    lock_poll_ms: u32 = 100,
    /// How often the supervisor looks at gvproxy and the store.
    tick_ms: u32 = 250,
    /// The link of the computer's lines to the engine's recorder.
    record: record_mod.Options = .{},
};

pub const Claimed = enum {
    /// The lock is held and the generation claimed: the computer boots.
    boot,
    /// The lease does not name this helper, or its generation was claimed before.
    not_named,
};

pub const Ended = enum { stopped, failed };

const Secret = struct {
    id: u64 = 0,
    epoch: u64 = 0,
    name_buf: [control.label_max]u8 = @splat(0),
    name_len: usize = 0,
    placeholder_buf: [control.label_max]u8 = @splat(0),
    placeholder_len: usize = 0,
    hosts: lease.Hosts = .{},
    host_list: [lease.hosts_max][]const u8 = undefined,

    fn name(s: *const Secret) []const u8 {
        return s.name_buf[0..s.name_len];
    }

    fn placeholder(s: *const Secret) []const u8 {
        return s.placeholder_buf[0..s.placeholder_len];
    }

    fn hostSlice(s: *Secret) []const []const u8 {
        var i: usize = 0;
        while (i < s.hosts.len) : (i += 1) s.host_list[i] = s.hosts.get(i);
        return s.host_list[0..s.hosts.len];
    }
};

/// What reads the disk for the observer: `disk.raw` as libkrun left it.
const DiskReader = struct {
    fd: Fd,
    blocks: u64,

    fn read(ctx: *anyopaque, b: u64, out: *ext4.Block) ext4.Error!void {
        const self: *DiskReader = @ptrCast(@alignCast(ctx));
        if (b >= self.blocks) return error.Unreadable;
        const n = sys.preadFull(self.fd, out, b * ext4.block_size) catch return error.Unreadable;
        if (n != out.len) return error.Unreadable;
    }

    fn reader(self: *DiskReader) ext4.Reader {
        return .{ .ctx = self, .read = read };
    }
};

pub const Runner = struct {
    gpa: std.mem.Allocator,
    lib: *krun.Lib,
    opts: Options,
    hex: [16]u8,
    dir_buf: sys.PathBuf = @splat(0),
    dir_len: usize = 0,
    sock_buf: [io.socket.path_len_max + 1]u8 = @splat(0),
    sock_len: usize = 0,

    helper: daemon.Helper,
    held: ?daemon.lock.Lock = null,
    /// Every command, and the supervisor's tick, under it.
    mutex: sys.Mutex = .{},
    phase: control.Phase = .waiting,
    stopping: std.atomic.Value(bool) = .init(false),
    stop_asked: std.atomic.Value(bool) = .init(false),

    // Storage.
    sio: ?storage.io.PosixStorageIo = null,
    store: ?storage.Store = null,
    disk_bytes: u64 = 0,
    disk: DiskReader = .{ .fd = -1, .blocks = 0 },
    obs: ?*observer.Observer = null,
    matcher: ?*matcher_mod.Matcher = null,
    bridge: ring_matcher.Bridge = undefined,
    bridge_ready: bool = false,
    bridge_mutex: sys.Mutex = .{},
    /// Held while the guest's SSH host key is pinned: one pin at a time, and never `mutex`, so a
    /// pause or a stop never waits on the guest's SSH.
    ssh_pin_mutex: sys.Mutex = .{},
    /// Times the matcher refused to decide or finish, its tables full or a count unknown: the
    /// facts it held then get no opinion in `opinions.jsonl`.
    undecided: u64 = 0,
    hook: block_hook.Hook = undefined,
    hook_ready: bool = false,
    block: krun.BlockHook = undefined,

    // The record.
    link: ?*record_mod.Link = null,
    opinions: ?record_mod.Opinions = null,

    // Network.
    net: net_mod.Net,
    net_started: bool = false,

    // Secrets.
    vault: daemon.secrets.Vault(lease.secrets_max) = .{},
    /// The secrets attached: the lease the vault holds values for.
    attached: lease.Lease,
    secrets: [lease.secrets_max]Secret = @splat(.{}),
    /// The ids of the secrets in the boundary's configuration in force: those the helper holds,
    /// and one whose attach the boundary put in force without the helper acknowledging it (a
    /// timeout), which a detach must still take out.
    boundary_ids: [lease.secrets_max]u64 = @splat(0),
    boundary_count: usize = 0,

    // The machine.
    vm: ?krun.Vm = null,
    handle: ?krun.Handle = null,
    krun_log: Fd = -1,
    pty: ?process.Pty = null,
    console_log: Fd = -1,
    /// The report rings and their reader. Once the threads run, read and set under
    /// `bridge_mutex` only.
    reader: ?ring_drain.Reader = null,
    region: ?ring_drain.Region = null,
    /// On macOS, the helper's own mapping of the rings, which `region` is in: unmapped at its end.
    ring_alias: ?ring_map.Alias = null,

    // Threads and sockets.
    wake: ?sys.Wake = null,
    signals: ?sys.Wake = null,
    signals_caught: bool = false,
    server: serve.Server = undefined,
    serving: bool = false,
    links: signin_mod.Links = undefined,
    links_running: bool = false,
    ports: signin_mod.Ports = undefined,
    ports_ready: bool = false,
    threads: [4]?std.Thread = @splat(null),

    /// A runner for computer `opts.computer` of `opts.data`, nothing opened yet.
    pub fn create(gpa: std.mem.Allocator, lib: *krun.Lib, opts: Options) error{ OutOfMemory, NameTooLong }!*Runner {
        const r = try gpa.create(Runner);
        errdefer gpa.destroy(r);
        r.* = .{
            .gpa = gpa,
            .lib = lib,
            .opts = opts,
            .hex = undefined,
            .helper = .init(opts.computer, opts.generation),
            .attached = .{ .computer = opts.computer },
            .net = .{ .gpa = gpa, .computer_text = undefined, .roots = opts.roots },
        };
        lease.hex16(&r.hex, opts.computer);
        r.net.computer_text = r.hex;
        var folder: [18]u8 = undefined;
        const dir_path = try sys.pathZ(&r.dir_buf, "{s}/computers/{s}", .{ opts.data, lease.folderName(&folder, opts.computer) });
        r.dir_len = dir_path.len;
        const sock = control.socketPath(&r.sock_buf, opts.data, opts.computer) catch return error.NameTooLong;
        r.sock_len = sock.len;
        return r;
    }

    /// The computer's folder.
    pub fn dir(r: *const Runner) [:0]const u8 {
        return r.dir_buf[0..r.dir_len :0];
    }

    /// The helper's control socket.
    pub fn socketPath(r: *const Runner) [:0]const u8 {
        return r.sock_buf[0..r.sock_len :0];
    }

    fn pathIn(r: *const Runner, buf: *sys.PathBuf, name: []const u8) error{NameTooLong}![:0]const u8 {
        return sys.pathZ(buf, "{s}/{s}", .{ r.dir(), name });
    }

    /// Waits for the lock and claims the generation (rule 2, BootOnce).
    pub fn claim(r: *Runner) daemon.WaitError!Claimed {
        while (true) {
            switch (try daemon.waitForLock(&r.helper, r.dir(), 50, r.opts.lock_poll_ms)) {
                .locked => |got| {
                    r.held = got.lock;
                    r.phase = .holding;
                    return .boot;
                },
                .exit => return .not_named,
                .still_waiting => {},
            }
        }
    }

    /// Opens the storage, the network and the machine, and publishes the control socket.
    pub fn start(r: *Runner) !void {
        r.wake = try sys.Wake.init();
        try r.startRecord();
        try r.startStorage();
        r.net_started = true;
        try r.net.start(r.dir(), &r.helper.applied, &.{}, r.opts.gvproxy, r.opts.lifeline, &r.helper.leased.policy, &r.helper.applied);
        try r.buildMachine();
        try r.startControl();
        {
            r.mutex.lock();
            defer r.mutex.unlock();
            r.phase = .booted;
            r.helper.didBoot();
        }
        r.threads[0] = try std.Thread.spawn(.{}, tickLoop, .{r});
        if (r.region != null) r.threads[1] = try std.Thread.spawn(.{}, ringLoop, .{r});
        if (r.pty != null) r.threads[2] = try std.Thread.spawn(.{}, consoleLoop, .{r});
    }

    /// The link to the engine's recorder, which waits for the engine when it is not there, and
    /// the file of the matcher's opinions.
    fn startRecord(r: *Runner) !void {
        const l = try record_mod.Link.create(r.gpa, r.opts.data, r.opts.computer, r.opts.record);
        r.link = l;
        try l.start();
        r.net.lines = l.boundaryHook();
        r.opinions = try record_mod.Opinions.open(r.dir(), l.process);
    }

    fn startStorage(r: *Runner) !void {
        r.sio = try storage.io.PosixStorageIo.init(r.dir());
        const sio = if (r.sio) |*p| p else return error.NoStorage;
        const s = sio.storage();
        // The engine's catalog does not reach the helper yet: every delta found is kept, so no
        // checkpoint is ever folded away here.
        const chain = try storage.chain.Chain.load(s);
        const started = try storage.startup(r.gpa, s, .{}, .{ .kept = chain.deltaIds() });
        r.store = started.store;
        const st = if (r.store) |*x| x else return error.NoStorage;
        var buf: sys.PathBuf = undefined;
        const disk_path = try r.pathIn(&buf, storage.chain.disk_name);
        const info = try sys.stat(disk_path);
        r.disk_bytes = info.size;
        r.disk = .{ .fd = try sys.open(disk_path, .read), .blocks = info.size / ext4.block_size };
        const m = try r.gpa.create(matcher_mod.Matcher);
        r.matcher = m;
        try m.init(root_devs[0], 0);
        r.bridge = try ring_matcher.Bridge.init(m, 1, .{ .devs = &root_devs, .bytes = r.disk_bytes });
        if (r.link) |l| r.bridge.tap = l.kernelTap();
        r.bridge_ready = true;
        // The observer reads ext4's journal; a disk it cannot read leaves the file facts out.
        const obs = try r.gpa.create(observer.Observer);
        if (observer.Observer.init(r.gpa, r.disk.reader(), .{ .ctx = r, .emit = onDiskEvent }, root_devs[0], .{})) |o| {
            obs.* = o;
            r.obs = obs;
        } else |err| switch (err) {
            else => r.gpa.destroy(obs),
        }
        r.hook = .{ .store = st, .observer = r.obs };
        r.hook_ready = true;
        r.block = r.hook.blockHook();
    }

    fn onDiskEvent(ctx: *anyopaque, ev: observer.Event) void {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        r.bridge_mutex.lock();
        defer r.bridge_mutex.unlock();
        if (r.link) |l| l.diskEvent(ev, r.obs);
        r.bridge.onDiskEvent(ev);
        switch (ev) {
            // libkrun ends the process when the guest powers off, and nothing of the helper runs
            // after: a commit or a gap, which the guest's last writes give before it can power
            // off, drains the rings and gives the facts here, while the guest waits on the write.
            .commit, .gap => {
                r.drainRingsLocked();
                r.bridge.flushFacts();
            },
            .fact => {},
        }
        r.noteOpinions();
    }

    /// Decides what the matcher can and appends the opinions decided since the last time; under
    /// `bridge_mutex`. A fact the matcher cannot decide yet waits for a later call.
    fn noteOpinions(r: *Runner) void {
        const o = if (r.opinions) |*x| x else return;
        const m = r.matcher orelse return;
        _ = m.decide() catch {
            r.undecided += 1;
        };
        o.catchUp(m);
    }

    /// The command line: Silo's, with the fork's token when the folder holds one.
    fn cmdline(r: *Runner, buf: []u8) ![]const u8 {
        var tb: sys.PathBuf = undefined;
        const token_path = try r.pathIn(&tb, "fork.token");
        var token: [64]u8 = undefined;
        const n = if (sys.open(token_path, .read)) |fd| blk: {
            defer sys.close(fd);
            break :blk try sys.readFull(fd, &token);
        } else |err| switch (err) {
            error.NotFound => return std.fmt.bufPrint(buf, "{s}", .{krun.default_cmdline}),
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return err,
        };
        const t = std.mem.trimEnd(u8, token[0..n], "\n");
        if (t.len == 0 or t.len == token.len) return error.BadForkToken;
        for (t) |ch| switch (ch) {
            '0'...'9', 'a'...'f' => {},
            else => return error.BadForkToken,
        };
        return std.fmt.bufPrint(buf, "{s} silo.fork={s}", .{ krun.default_cmdline, t });
    }

    fn buildMachine(r: *Runner) !void {
        var lb: sys.PathBuf = undefined;
        r.krun_log = try sys.open(try r.pathIn(&lb, "krun.log"), .append_create);
        try r.lib.initLog(r.krun_log, krun.log_level_warn, null);
        var cmd_buf: [512]u8 = undefined;
        const cmd = try r.cmdline(&cmd_buf);
        var disk_buf: sys.PathBuf = undefined;
        const disk_path = try r.pathIn(&disk_buf, storage.chain.disk_name);
        const disks = [_]krun.Disk{.{ .id = "root", .path = disk_path, .sync_mode = krun.sync_mode_full, .hook = &r.block }};
        var ssh_buf: sys.PathBuf = undefined;
        var links_buf: sys.PathBuf = undefined;
        var cb_buf: sys.PathBuf = undefined;
        var ca_buf: sys.PathBuf = undefined;
        const ports = [_]krun.VsockPort{
            .{ .port = 22, .path = try r.pathIn(&ssh_buf, "ssh.sock"), .listen = true },
            // The guest connects out: libkrun connects to the helper's socket.
            .{ .port = signin_mod.browser_port, .path = try r.pathIn(&links_buf, "signin.sock"), .listen = false },
            .{ .port = signin_mod.callback_port, .path = try r.pathIn(&cb_buf, "callback.sock"), .listen = true },
            // The guest reads the boundary's authority: libkrun connects to the helper's socket.
            .{ .port = net_mod.ca_port, .path = try r.pathIn(&ca_buf, "ca.sock"), .listen = false },
        };
        var console: krun.Console = .log;
        if (r.opts.pty) {
            if (process.Pty.open()) |p| {
                r.pty = p;
                console = .{ .pty = p.slave };
                var cl: sys.PathBuf = undefined;
                r.console_log = try sys.open(try r.pathIn(&cl, "console.log"), .append_create);
            } else |err| switch (err) {
                // No terminal to be had: hvc0 goes to libkrun's log, escaped and bounded there.
                error.Unavailable => {},
            }
        }
        const net: ?krun.Net = if (r.net.takeKrunLink()) |fd| .{ .fd = fd, .mac = macOf(r.opts.computer) } else null;
        const cfg: krun.VmConfig = .{
            .vcpus = r.opts.vcpus,
            .ram_mib = r.opts.ram_mib,
            .kernel_path = r.opts.kernel,
            .cmdline = cmd,
            .console = console,
            .disks = &disks,
            .net = net,
            .vsock = .{ .ports = &ports },
            .ring_bytes = ring_bytes,
        };
        r.vm = try krun.Vm.build(r.lib, &cfg, null);
        const vm = if (r.vm) |*v| v else return error.NoMachine;
        r.handle = try vm.handle(null);
        if (vm.ringSlice()) |region| {
            if (ring_map.owned) {
                // The helper's own mapping of the rings, or none: never libkrun's, which goes
                // when its loop ends while the helper's loops may still read it.
                if (ring_map.alias(region)) |a| {
                    r.ring_alias = a;
                    r.region = a.region;
                }
            } else {
                r.region = region;
            }
        } else |err| switch (err) {
            // A machine with no ring reports nothing: the matcher hears only the disk.
            error.NoRing, error.Unaligned, error.TooSmall, error.TooLarge => {},
        }
    }

    fn startControl(r: *Runner) !void {
        var hb: sys.PathBuf = undefined;
        const h_dir = try sys.pathZ(&hb, "{s}/h", .{r.opts.data});
        sys.mkdirPrivate(h_dir) catch |err| switch (err) {
            // There already, or not makeable: the listener says which.
            error.WriteFailed => {},
        };
        try r.ports.init(r.gpa, &r.server, r.dir());
        r.ports_ready = true;
        r.server = .{
            .gpa = r.gpa,
            .listener = try control.Listener.open(r.socketPath()),
            .target = .{ .ctx = r, .command_fn = command, .connect_fn = connect, .lifeline_fn = lifeline },
            .uid = sys.geteuid(),
        };
        r.server.start() catch |err| {
            r.server.listener.close();
            return err;
        };
        r.serving = true;
        var sb: sys.PathBuf = undefined;
        r.links = .{ .server = &r.server, .listener = try control.Listener.open(try r.pathIn(&sb, "signin.sock")) };
        r.links.start() catch |err| {
            r.links.listener.close();
            return err;
        };
        r.links_running = true;
        r.signals = try sys.Wake.init();
    }

    /// SIGTERM and SIGINT stop the computer as `stop` does. For the program only: a test that
    /// runs several runners leaves the signals as they are.
    pub fn catchSignals(r: *Runner) !void {
        const w = if (r.signals) |*s| s else return;
        process.catchStopSignals(w);
        r.signals_caught = true;
        r.threads[3] = try std.Thread.spawn(.{}, signalLoop, .{r});
    }

    /// Runs the machine on this thread. With libkrun, a guest that powers off ends the process
    /// here.
    pub fn run(r: *Runner) Ended {
        const vm = if (r.vm) |*v| v else return .failed;
        vm.run() catch |err| switch (err) {
            error.EventLoopExited, error.AlreadyRun => {},
        };
        // libkrun has unmapped the guest's memory, and the rings in it. The helper's own mapping
        // stays until its end; with none, nothing reads the rings again.
        if (!ring_map.owned) {
            r.bridge_mutex.lock();
            r.region = null;
            r.reader = null;
            r.bridge_mutex.unlock();
        }
        r.stopping.store(true, .release);
        r.mutex.lock();
        r.phase = .exited;
        r.mutex.unlock();
        return if (r.stop_asked.load(.acquire)) .stopped else .failed;
    }

    /// Asks the guest to power off. False when libkrun could not ask it.
    pub fn requestStop(r: *Runner) bool {
        r.stop_asked.store(true, .release);
        const h = r.handle orelse return false;
        h.shutdown(null) catch |err| switch (err) {
            error.Withdrawn, error.LeftRunning, error.ResumeLate, error.FeatureDisabled, error.Failed => return false,
        };
        return true;
    }

    /// The write end of the lifeline the helper made, once: the engine's to hold. Closing it
    /// ends gvproxy and nothing else. Null when the engine gave its own, or it was taken.
    pub fn takeLifelineFd(r: *Runner) ?Fd {
        return r.net.takeLifeline();
    }

    /// Tears down everything `start` opened, in the reverse order, and frees the runner. The
    /// lock is let go last.
    pub fn deinit(r: *Runner) void {
        r.stopping.store(true, .release);
        if (r.wake) |*w| w.signal();
        if (r.signals) |*w| w.signal();
        // The links and the ports send events through the server: they end first.
        if (r.links_running) r.links.stop();
        r.links_running = false;
        if (r.ports_ready) r.ports.closeAll();
        r.ports_ready = false;
        if (r.serving) r.server.stop();
        r.serving = false;
        for (&r.threads) |*t| {
            if (t.*) |th| th.join();
            t.* = null;
        }
        // The machine has stopped and the rings' loop with it: what is left in the rings and the
        // bridge reaches the matcher, the matcher finishes, and what that decides is written,
        // while the rings' memory, the link and the opinions are all still there.
        r.lastOpinions();
        // Nothing reads the rings any more: the helper's own mapping of them goes.
        r.bridge_mutex.lock();
        r.region = null;
        r.reader = null;
        r.bridge_mutex.unlock();
        if (r.ring_alias) |a| ring_map.unmap(a);
        r.ring_alias = null;
        if (r.signals_caught) process.releaseStopSignals();
        if (r.net_started) r.net.stop();
        r.net_started = false;
        if (r.handle) |h| h.deinit();
        r.handle = null;
        if (r.vm) |*v| v.deinit();
        r.vm = null;
        if (r.obs) |o| {
            o.deinit();
            r.gpa.destroy(o);
        }
        r.obs = null;
        if (r.hook_ready) r.hook.deinit();
        r.hook_ready = false;
        // Every source has stopped: each count ends with its final number.
        if (r.link) |l| l.destroy();
        r.link = null;
        if (r.opinions) |*o| o.close();
        r.opinions = null;
        if (r.store) |*s| s.deinit();
        r.store = null;
        if (r.sio) |*s| s.deinit();
        r.sio = null;
        if (r.matcher) |m| r.gpa.destroy(m);
        r.matcher = null;
        if (r.disk.fd >= 0) sys.close(r.disk.fd);
        r.vault.wipeAll();
        for (&r.secrets) |*s| {
            std.crypto.secureZero(u8, &s.name_buf);
            std.crypto.secureZero(u8, &s.placeholder_buf);
        }
        if (r.pty) |*p| p.close();
        for ([_]Fd{ r.console_log, r.krun_log }) |fd| {
            if (fd >= 0) sys.close(fd);
        }
        if (r.signals) |*w| w.deinit();
        if (r.wake) |*w| w.deinit();
        if (r.held) |*l| l.release();
        r.gpa.destroy(r);
    }

    // --- Threads.

    fn sleepOrWake(r: *Runner, ms: u32) void {
        const w = if (r.wake) |*x| x else return sys.sleepMs(ms);
        var fds = [_]io.socket.PollFd{.{ .fd = w.read_fd, .events = io.socket.poll_in, .revents = 0 }};
        _ = io.socket.pollMany(&fds, @intCast(ms)) catch |err| switch (err) {
            error.PollFailed => sys.sleepMs(ms),
        };
    }

    /// gvproxy started again when it ended by itself, and the computer paused when the store
    /// failed a copy or a flush.
    fn tickLoop(r: *Runner) void {
        while (!r.stopping.load(.acquire)) {
            r.sleepOrWake(r.opts.tick_ms);
            if (r.stopping.load(.acquire)) return;
            r.mutex.lock();
            defer r.mutex.unlock();
            r.restartGvproxy();
            r.pauseOnFault();
        }
    }

    /// gvproxy that ended, started again (GvLease): with the newer of the policy the helper
    /// applies and the lease's, which the boundary takes first, and on a fresh lifeline when the
    /// one before ended. While a narrowing that timed out still has connections leaving, the
    /// network stays off; when the boundary refuses the lease's policy, gvproxy waits for the
    /// next tick.
    fn restartGvproxy(r: *Runner) void {
        r.net.sweep();
        if (!r.net.gvproxyEnded()) return;
        if (r.net.lingering() > 0) return;
        // A lease that cannot be read restarts gvproxy with the policy in force at the boundary,
        // never one wider than what the boundary enforces.
        const now = lease.read(r.dir()) catch lease.Lease{ .computer = r.opts.computer, .policy = r.net.in_force };
        const newer = lease.newer(&r.helper.applied, &now.policy).*;
        if (newer.epoch > r.helper.applied.epoch) {
            var list: [lease.secrets_max]net_mod.Secret = undefined;
            r.applyBoundary(&newer, r.secretList(&list, null, null)) catch return;
            _ = r.helper.apply(&newer);
        }
        r.net.startGvproxy(&r.helper.applied, &now.policy);
    }

    fn pauseOnFault(r: *Runner) void {
        if (!r.hook_ready) return;
        r.hook.mutex.lock();
        const fault = r.hook.paused_by_fault;
        r.hook.mutex.unlock();
        if (!fault) return;
        switch (r.phase) {
            .booted => {
                const h = r.handle orelse return;
                h.pauseWait(pause_timeout_ms, null) catch return;
                r.phase = .paused;
            },
            .waiting, .holding, .paused, .exited => {},
        }
    }

    /// The report rings drained into the matcher, once the guest's kernel has laid them out.
    fn ringLoop(r: *Runner) void {
        while (!r.stopping.load(.acquire)) {
            r.sleepOrWake(20);
            if (r.stopping.load(.acquire)) break;
            r.drain();
        }
        // Once more as the machine stops: the guest's last reports, from the helper's own
        // mapping of the rings where there is one.
        r.drain();
    }

    /// At the end, once nothing writes to the rings or the disk: the rings drained, the bridge's
    /// facts given, then the matcher finished, so no report still in a ring or fact still held is
    /// settled without them, and every opinion that leaves written.
    fn lastOpinions(r: *Runner) void {
        if (!r.bridge_ready) return;
        r.bridge_mutex.lock();
        defer r.bridge_mutex.unlock();
        // The rings are read from the helper's own mapping on macOS, which stays until the end;
        // elsewhere only when the machine never ran, as `run` drops them when libkrun's loop ends.
        r.drainRingsLocked();
        r.bridge.flushFacts();
        r.noteOpinions();
        const m = r.matcher orelse return;
        m.finish() catch {
            r.undecided += 1;
        };
        r.noteOpinions();
    }

    fn drain(r: *Runner) void {
        r.bridge_mutex.lock();
        defer r.bridge_mutex.unlock();
        r.drainRingsLocked();
        r.bridge.flushFacts();
        r.noteOpinions();
    }

    /// Drains the rings while a drain fills its budget, `drain_slots` slots of each ring a
    /// time and at most `drain_batches` times: a burst is read whole, and a guest that writes
    /// without end holds `bridge_mutex` no longer than that. Under `bridge_mutex`.
    fn drainRingsLocked(r: *Runner) void {
        const region = r.region orelse return;
        if (r.reader == null) r.reader = ring_drain.Reader.init(region) catch return;
        const reader = if (r.reader) |*x| x else return;
        for (0..drain_batches) |_| {
            const stops = r.bridge.drainRings(reader, region, drain_slots);
            const more = for (stops) |st| switch (st) {
                .budget => break true,
                .empty, .pieces_pending => {},
            } else false;
            if (!more) return;
        }
    }

    /// hvc0's bytes, escaped and budgeted, into `console.log`.
    fn consoleLoop(r: *Runner) void {
        const p = r.pty orelse return;
        const w = if (r.wake) |*x| x else return;
        const start_ns = sys.tryAwakeNs() catch return;
        var con = daemon.console.Console.init(start_ns);
        var in: [1024]u8 = undefined;
        var out: [64 * 1024]u8 = undefined;
        var fds = [_]io.socket.PollFd{
            .{ .fd = p.master, .events = io.socket.poll_in, .revents = 0 },
            .{ .fd = w.read_fd, .events = io.socket.poll_in, .revents = 0 },
        };
        while (!r.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, 500) catch |err| switch (err) {
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (ready == 0 or fds[0].revents == 0) continue;
            const n = c.read(p.master, &in, in.len);
            if (n <= 0) {
                // The terminal's other end is gone for now: nothing to read.
                sys.sleepMs(100);
                continue;
            }
            var wr: std.Io.Writer = .fixed(&out);
            const now = sys.tryAwakeNs() catch start_ns;
            con.feed(in[0..@intCast(n)], now, &wr) catch |err| switch (err) {
                // The buffer holds every line one read can end: what did not fit is dropped.
                error.WriteFailed => {},
            };
            sys.writeAll(r.console_log, wr.buffered()) catch |err| switch (err) {
                error.WriteFailed => {},
            };
        }
    }

    fn signalLoop(r: *Runner) void {
        const w = if (r.signals) |*x| x else return;
        var fds = [_]io.socket.PollFd{.{ .fd = w.read_fd, .events = io.socket.poll_in, .revents = 0 }};
        while (!r.stopping.load(.acquire)) {
            const ready = io.socket.pollMany(&fds, 500) catch |err| switch (err) {
                error.PollFailed => {
                    sys.sleepMs(100);
                    continue;
                },
            };
            if (ready == 0) continue;
            w.drain();
            if (r.stopping.load(.acquire)) return;
            r.mutex.lock();
            defer r.mutex.unlock();
            _ = r.requestStop();
        }
    }

    // --- Commands.

    fn command(ctx: *anyopaque, _: *serve.Conn, cmd: *const control.Command) control.Reply {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        switch (cmd.*) {
            .ping => return .ok,
            // The ports keep their own lock: a slow callback never holds up another command.
            .open_port => |o| {
                r.ports.open(o.port_id, o.link_url) catch return refused;
                return .ok;
            },
            .close_port => |k| {
                r.ports.close(k.port_id);
                return .ok;
            },
            else => {},
        }
        r.mutex.lock();
        defer r.mutex.unlock();
        return r.decide(cmd);
    }

    const failed: control.Reply = .{ .err = .{ .code = .failed } };
    const refused: control.Reply = .{ .err = .{ .code = .refused } };

    fn decide(r: *Runner, cmd: *const control.Command) control.Reply {
        return switch (cmd.*) {
            .ping => .ok,
            .status => .{ .status = .{ .generation = r.opts.generation, .phase = r.phase, .policy_epoch = r.helper.applied.epoch } },
            .apply_policy => |a| r.applyPolicy(&a),
            .attach_secret => |a| r.attachSecret(&a),
            .detach_secret => |d| r.detachSecret(d.id),
            .wipe_secret => |w| r.detachSecret(w.id),
            .pause => r.pause(),
            .@"resume" => r.unpause(),
            .checkpoint => |k| r.checkpoint(k.id),
            .fork => |f| r.fork(f.target_id, f.dest_dir),
            // The engine restores while the helper is stopped.
            .restore => refused,
            // Taken before the lock, by `command`.
            .open_port, .close_port => refused,
            .stop => if (r.requestStop()) .ok else failed,
            // Answered by `connect_fn` and `lifeline_fn`, never here.
            .connect, .lifeline => refused,
        };
    }

    fn lifeline(ctx: *anyopaque) ?Fd {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        return r.takeLifelineFd();
    }

    fn connect(ctx: *anyopaque, port: u16) ?Fd {
        const r: *Runner = @ptrCast(@alignCast(ctx));
        if (port != 22) return null;
        var buf: sys.PathBuf = undefined;
        const path = r.pathIn(&buf, "ssh.sock") catch return null;
        // A computer with no host key pinned, a fork at its first boot, has the guest's pinned
        // first, so the managed entry's strict check passes; one pinned is never read again.
        r.ssh_pin_mutex.lock();
        ssh_mod.ensureKnownHosts(r.dir(), r.opts.computer, path);
        r.ssh_pin_mutex.unlock();
        return io.socket.connect(path) catch null;
    }

    /// A policy the boundary failed to apply: the helper still applies the one before, so a
    /// retry applies it again. A narrowing whose cut connections did not leave ends the network.
    fn boundaryFailed(r: *Runner, err: net_mod.Net.ApplyError) control.Reply {
        switch (err) {
            error.TimedOut => r.net.killGvproxy(),
            error.OutOfMemory, error.Failed => {},
            error.Refused => return refused,
        }
        return failed;
    }

    fn applyPolicy(r: *Runner, a: *const control.ApplyPolicy) control.Reply {
        const p = a.policy() orelse return .{ .err = .{ .code = .bad_command } };
        if (p.epoch <= r.helper.applied.epoch) return .ok;
        // The boundary first: every connection the policy no longer allows is cut before the
        // helper says it applies it (ConnsCut). Until then the helper applies the one before.
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        r.applyBoundary(&p, r.secretList(&list, null, null)) catch |err| return r.boundaryFailed(err);
        var gv_applied = r.helper.applied;
        _ = r.helper.apply(&p);
        r.net.applyGvproxy(&gv_applied, &p) catch {
            // gvproxy starts again with it on the next tick.
            r.net.killGvproxy();
            return failed;
        };
        return .ok;
    }

    /// The secrets attached, `skip` left out and `extra` added: what the boundary is told.
    fn secretList(r: *Runner, out: *[lease.secrets_max]net_mod.Secret, skip: ?u64, extra: ?net_mod.Secret) []const net_mod.Secret {
        var n: usize = 0;
        for (&r.secrets) |*s| {
            if (s.id == 0) continue;
            if (skip) |id| {
                if (s.id == id) continue;
            }
            const value = r.vault.get(&r.attached, s.id) orelse continue;
            out[n] = .{ .id = s.id, .name = s.name(), .placeholder = s.placeholder(), .value = value, .hosts = s.hostSlice() };
            n += 1;
        }
        if (extra) |e| {
            out[n] = e;
            n += 1;
        }
        return out[0..n];
    }

    /// Tells the boundary the secrets of `list` under the policy in force there now.
    fn applySecrets(r: *Runner, list: []const net_mod.Secret) net_mod.Net.ApplyError!void {
        const in_force = r.net.in_force;
        return r.applyBoundary(&in_force, list);
    }

    /// Tells the boundary `policy` and `list`, and notes which secrets its configuration in force
    /// holds: `list`'s, once applied or in force with its cut connections still leaving.
    fn applyBoundary(r: *Runner, policy: *const lease.Policy, list: []const net_mod.Secret) net_mod.Net.ApplyError!void {
        r.net.applyBoundary(policy, list) catch |err| {
            switch (err) {
                error.TimedOut => r.noteBoundary(list),
                error.OutOfMemory, error.Refused, error.Failed => {},
            }
            return err;
        };
        r.noteBoundary(list);
    }

    fn noteBoundary(r: *Runner, list: []const net_mod.Secret) void {
        for (list, 0..) |sec, i| r.boundary_ids[i] = sec.id;
        for (r.boundary_ids[list.len..]) |*id| id.* = 0;
        r.boundary_count = list.len;
    }

    /// Whether the boundary's configuration in force holds secret `id`.
    fn boundaryHolds(r: *const Runner, id: u64) bool {
        return std.mem.indexOfScalar(u64, r.boundary_ids[0..r.boundary_count], id) != null;
    }

    fn findSecret(r: *Runner, id: u64) ?*Secret {
        for (&r.secrets) |*s| {
            if (s.id == id) return s;
        }
        return null;
    }

    /// A secret attached, or its value replaced: the boundary takes it first, and only then does
    /// the helper keep it, in place of what it held. A refusal leaves both as they were.
    fn attachSecret(r: *Runner, a: *const control.AttachSecret) control.Reply {
        const held = r.findSecret(a.id);
        if (held == null and (r.findSecret(0) == null or r.attached.secret_count >= lease.secrets_max)) return refused;
        var s: Secret = .{ .id = a.id, .epoch = a.epoch };
        defer {
            std.crypto.secureZero(u8, &s.name_buf);
            std.crypto.secureZero(u8, &s.placeholder_buf);
        }
        for (a.hosts) |h| s.hosts.add(h) catch return .{ .err = .{ .code = .bad_command } };
        @memcpy(s.name_buf[0..a.name.len], a.name);
        s.name_len = a.name.len;
        if (a.placeholder.len > 0) {
            @memcpy(s.placeholder_buf[0..a.placeholder.len], a.placeholder);
            s.placeholder_len = a.placeholder.len;
        } else {
            // One width for every id: no placeholder is part of another.
            var hex: [16]u8 = undefined;
            lease.hex16(&hex, a.id);
            const ph = std.fmt.bufPrint(&s.placeholder_buf, "silo-secret-{s}", .{hex}) catch return failed;
            s.placeholder_len = ph.len;
        }
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        const extra: net_mod.Secret = .{ .id = a.id, .name = s.name(), .placeholder = s.placeholder(), .value = a.value, .hosts = s.hostSlice() };
        r.applySecrets(r.secretList(&list, a.id, extra)) catch |err| return r.boundaryFailed(err);
        // The boundary holds the new value: the helper keeps it, and wipes the one before.
        _ = r.forget(a.id);
        const slot = r.findSecret(0) orelse return failed;
        r.attached.secrets[r.attached.secret_count] = a.id;
        r.attached.secret_count += 1;
        r.vault.put(&r.attached, a.id, a.value, daemon.secrets.digestOf(a.value)) catch {
            // The vault took every value it was asked for before: the boundary goes back to
            // the secrets the helper holds.
            _ = r.forget(a.id);
            var again: [lease.secrets_max]net_mod.Secret = undefined;
            r.applySecrets(r.secretList(&again, null, null)) catch |err| return r.boundaryFailed(err);
            return failed;
        };
        slot.* = s;
        return .ok;
    }

    /// Drops secret `id` from the lease the vault holds values for, and wipes its value and its
    /// labels. False when it was not attached.
    fn forget(r: *Runner, id: u64) bool {
        var found = false;
        var i: usize = 0;
        while (i < r.attached.secret_count) {
            if (r.attached.secrets[i] != id) {
                i += 1;
                continue;
            }
            r.attached.secret_count -= 1;
            r.attached.secrets[i] = r.attached.secrets[r.attached.secret_count];
            r.attached.secrets[r.attached.secret_count] = 0;
            found = true;
        }
        _ = r.vault.retain(&r.attached);
        if (r.findSecret(id)) |s| {
            std.crypto.secureZero(u8, &s.name_buf);
            std.crypto.secureZero(u8, &s.placeholder_buf);
            s.* = .{};
        }
        return found;
    }

    /// A secret detached or wiped: the boundary drops it first, cutting every connection that
    /// held its value, and only then does the helper wipe it. Until the boundary has, the helper
    /// keeps it, so a retry detaches it again rather than answer a detach never done.
    fn detachSecret(r: *Runner, id: u64) control.Reply {
        if (r.findSecret(id) == null and !r.boundaryHolds(id)) return .ok;
        var list: [lease.secrets_max]net_mod.Secret = undefined;
        r.applySecrets(r.secretList(&list, id, null)) catch |err| return r.boundaryFailed(err);
        _ = r.forget(id);
        return .ok;
    }

    fn pause(r: *Runner) control.Reply {
        const h = r.handle orelse return failed;
        switch (r.phase) {
            .paused => return .ok,
            .booted => {},
            .waiting, .holding, .exited => return refused,
        }
        h.pauseWait(pause_timeout_ms, null) catch return failed;
        r.phase = .paused;
        r.drain();
        return .ok;
    }

    fn unpause(r: *Runner) control.Reply {
        const h = r.handle orelse return failed;
        switch (r.phase) {
            .booted => return .ok,
            .paused => {},
            .waiting, .holding, .exited => return refused,
        }
        h.resumeWait(pause_timeout_ms, null) catch return failed;
        if (r.hook_ready) r.hook.unpause();
        r.phase = .booted;
        return .ok;
    }

    fn checkpoint(r: *Runner, id: u64) control.Reply {
        if (!r.hook_ready or !r.bridge_ready) return failed;
        r.hook.takeMoment(id) catch return failed;
        var out: [storage.delta.moments_max]u64 = undefined;
        const taken = r.hook.flushDisk(&out) catch return failed;
        if (std.mem.indexOfScalar(u64, taken, id) == null) return failed;
        r.drain();
        r.bridge_mutex.lock();
        defer r.bridge_mutex.unlock();
        r.bridge.flushFacts();
        const m = r.matcher orelse return failed;
        const next = r.bridge.kernelNext();
        m.checkpoint(.{ .count = m.count(), .kernel = next, .kernel_at_line = next, .commit = r.bridge.last_commit orelse 0, .boundary = 0 }) catch return failed;
        return .ok;
    }

    /// Forks checkpoint `target_id` into `dest_dir`: its disk, scrubbed of logins, and the
    /// token that makes the fork's SSH host keys its own. The token is in place before the disk,
    /// so a disk in `dest_dir` never boots as its parent; anything that fails leaves `dest_dir`
    /// as it found it.
    fn fork(r: *Runner, target_id: u64, dest_dir: []const u8) control.Reply {
        if (!r.hook_ready) return failed;
        var db: sys.PathBuf = undefined;
        const dest = sys.pathZ(&db, "{s}", .{dest_dir}) catch return refused;
        var dd: sys.PathBuf = undefined;
        const dest_disk = sys.pathZ(&dd, "{s}/{s}", .{ dest_dir, storage.chain.disk_name }) catch return refused;
        var tb: sys.PathBuf = undefined;
        const dest_token = sys.pathZ(&tb, "{s}/fork.token", .{dest_dir}) catch return refused;
        // Never over a disk that is there.
        if (sys.stat(dest_disk)) |_| return refused else |err| switch (err) {
            error.NotFound => {},
            error.AccessDenied, error.OpenFailed, error.NameTooLong, error.AlreadyExists => return failed,
        }
        var made_dir = true;
        sys.mkdirPrivate(dest) catch |err| switch (err) {
            // There already, with no disk in it: it stays as it is.
            error.WriteFailed => made_dir = false,
        };
        var token_written = false;
        const undo = struct {
            fn f(dir_made: bool, token: bool, d: [:0]const u8, t: [:0]const u8) void {
                if (token) sys.unlink(t) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
                if (dir_made) sys.rmdir(d) catch |err| switch (err) {
                    error.WriteFailed => {},
                };
            }
        }.f;
        {
            // The store is the write hook's: no change lands while the fork reads it.
            r.hook.mutex.lock();
            defer r.hook.mutex.unlock();
            const st = if (r.store) |*s| s else {
                undo(made_dir, false, dest, dest_token);
                return failed;
            };
            // Only a checkpoint taken: the chain holds its delta, or its base once thinned.
            const chain = storage.chain.Chain.load(st.s) catch {
                undo(made_dir, false, dest, dest_token);
                return failed;
            };
            const known = std.mem.indexOfScalar(u64, chain.deltaIds(), target_id) != null or
                std.mem.indexOfScalar(u64, chain.baseIds(), target_id) != null;
            if (!known) {
                undo(made_dir, false, dest, dest_token);
                return refused;
            }
            storage.fork.make(st, .{ .checkpoint = target_id }, target_id, &login_token_prefixes) catch {
                undo(made_dir, false, dest, dest_token);
                return failed;
            };
        }
        var fb: [storage.io.name_max]u8 = undefined;
        var src_buf: sys.PathBuf = undefined;
        const made = r.pathIn(&src_buf, storage.chain.fork_raw(&fb, target_id)) catch {
            undo(made_dir, false, dest, dest_token);
            return failed;
        };
        const ok = blk: {
            var raw: [8]u8 = undefined;
            sys.randomBytes(&raw) catch break :blk false;
            var token: [17]u8 = undefined;
            lease.hex16(token[0..16], std.mem.readInt(u64, &raw, .little));
            token[16] = '\n';
            sys.writeFileAtomic(dest, "fork.token", &token) catch break :blk false;
            token_written = true;
            sys.rename(made, dest_disk) catch break :blk false;
            break :blk true;
        };
        if (ok) return .ok;
        // Left for the next start's cleanup when it cannot go now: an unrecorded fork is
        // removed then.
        sys.unlink(made) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        undo(made_dir, token_written, dest, dest_token);
        return failed;
    }
};

/// A locally administered, unicast MAC address of the computer: `5a:94` and the low four bytes
/// of its id.
pub fn macOf(computer: u64) [6]u8 {
    var mac: [6]u8 = .{ 0x5a, 0x94, 0, 0, 0, 0 };
    std.mem.writeInt(u32, mac[2..6], @truncate(computer), .big);
    return mac;
}

/// How `silo-helper run` ended.
pub const Outcome = enum {
    /// The lease did not name it: nothing booted.
    not_named,
    stopped,
    failed,
};

/// `silo-helper run`: claims, starts and runs computer `opts.computer` on `lib`.
pub fn main(gpa: std.mem.Allocator, lib: *krun.Lib, opts: Options) !Outcome {
    const r = try Runner.create(gpa, lib, opts);
    defer r.deinit();
    switch (try r.claim()) {
        .not_named => return .not_named,
        .boot => {},
    }
    try r.start();
    try r.catchSignals();
    return switch (r.run()) {
        .stopped => .stopped,
        .failed => .failed,
    };
}

const testing = std.testing;

test "a computer's MAC address is locally administered, unicast, and its own" {
    const a = macOf(0x0123456789abcdef);
    try testing.expectEqual([6]u8{ 0x5a, 0x94, 0x89, 0xab, 0xcd, 0xef }, a);
    try testing.expect(a[0] & 0x02 != 0);
    try testing.expect(a[0] & 0x01 == 0);
    try testing.expect(!std.mem.eql(u8, &a, &macOf(0x0123456789abcdee)));
}

test {
    _ = ring_map;
    _ = ssh_mod;
    _ = net_mod;
    _ = signin_mod;
    _ = record_mod;
}
