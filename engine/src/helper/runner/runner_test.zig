//! The managed helper and the prep boot against a stand-in libkrun (`krun.Lib.fromTable`): every
//! object it hands out is counted and freed, its machine runs until the helper asks it to stop,
//! and its disk's write hook is driven as the guest's writes would drive libkrun's. The helper's
//! control socket is reached as the engine, a monitor and `silo proxy` reach it.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io");
const daemon = @import("helper_daemon");
const storage = @import("storage");
const matcher = @import("matcher");
const signin = @import("signin");
const managed = @import("managed.zig");
const prep = @import("prep.zig");
const serve = @import("serve.zig");
const signin_mod = @import("managed_signin.zig");
const ring_map = @import("ring_map.zig");

const c = std.c;
const sys = io.sys;
const krun = daemon.krun;
const lease = daemon.lease;
const control = daemon.control;
const testing = std.testing;
const gpa = testing.allocator;

const is_darwin = builtin.os.tag.isDarwin();

// --- A stand-in libkrun.

const Fake = struct {
    const max = 128;
    var tokens: [max]u8 = @splat(0);
    var alive: [max]bool = @splat(false);
    var parent: [max]?usize = @splat(null);
    var next: usize = 0;
    var bad_frees: u32 = 0;
    var mutex: sys.Mutex = .{};

    var shutdown_asked = std.atomic.Value(bool).init(false);
    var shutdown_fails = false;
    var pauses = std.atomic.Value(u32).init(0);
    var resumes = std.atomic.Value(u32).init(0);
    var runs: u32 = 0;
    var vcpus: u8 = 0;
    var ram_mib: u32 = 0;
    var ring_bytes: usize = 0;
    /// The report rings the machine gives, laid out as the guest's kernel lays them out, or none.
    /// `reset` leaves it: a test that sets it clears it.
    var ring: ?[]align(8) u8 = null;
    /// Rings whose pages the machine's loop unmaps as it ends, as libkrun's does, after it writes
    /// `last_reports` records in them: the guest's last. `reset` leaves them.
    var unmap_on_run: ?*Rings = null;
    var last_reports: u32 = 0;
    var cmdline_buf: [512]u8 = undefined;
    var cmdline_len: usize = 0;
    var disk_buf: [1024]u8 = undefined;
    var disk_len: usize = 0;
    var disks: u32 = 0;
    var read_only: [2]bool = @splat(false);
    var console_out: c_int = -2;
    var net_fd: c_int = -1;
    var net_mac: [6]u8 = @splat(0);
    var port_numbers: [8]u32 = @splat(0);
    var port_listen: [8]bool = @splat(false);
    var port_paths: [8][256]u8 = undefined;
    var port_lens: [8]usize = @splat(0);
    var n_ports: usize = 0;
    var write_hook: ?*const anyopaque = null;
    var written_hook: ?*const anyopaque = null;
    var done_hook: ?*const anyopaque = null;
    var hook_user: ?*const anyopaque = null;

    fn reset() void {
        alive = @splat(false);
        parent = @splat(null);
        next = 0;
        bad_frees = 0;
        shutdown_asked.store(false, .release);
        shutdown_fails = false;
        pauses.store(0, .release);
        resumes.store(0, .release);
        runs = 0;
        vcpus = 0;
        ram_mib = 0;
        ring_bytes = 0;
        cmdline_len = 0;
        disk_len = 0;
        disks = 0;
        read_only = @splat(false);
        console_out = -2;
        net_fd = -1;
        net_mac = @splat(0);
        n_ports = 0;
        write_hook = null;
        written_hook = null;
        done_hook = null;
        hook_user = null;
    }

    fn live() usize {
        mutex.lock();
        defer mutex.unlock();
        var n: usize = 0;
        for (alive) |a| n += @intFromBool(a);
        return n;
    }

    fn new() *anyopaque {
        mutex.lock();
        defer mutex.unlock();
        const i = next;
        next += 1;
        alive[i] = true;
        parent[i] = null;
        return &tokens[i];
    }

    fn index(h: krun.KrunHandle) usize {
        const p: *u8 = @ptrCast(h orelse return max);
        return @intFromPtr(p) - @intFromPtr(&tokens[0]);
    }

    fn freeLocked(i: usize) void {
        if (i >= max or !alive[i]) {
            bad_frees += 1;
            return;
        }
        alive[i] = false;
        for (0..next) |k| if (alive[k] and parent[k] == i) freeLocked(k);
    }

    fn free(h: krun.KrunHandle) void {
        mutex.lock();
        defer mutex.unlock();
        freeLocked(index(h));
    }

    fn adopt(child: krun.KrunHandle, owner: krun.KrunHandle) void {
        mutex.lock();
        defer mutex.unlock();
        const i = index(child);
        if (i >= max or !alive[i]) {
            bad_frees += 1;
            return;
        }
        parent[i] = index(owner);
    }

    fn text(s: krun.KrunStr) []const u8 {
        const p = s.data orelse return "";
        return p[0..s.len];
    }

    fn init_log(_: c_int, _: u32, _: u32, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        return krun.result_success;
    }
    fn result_name(_: krun.KrunResult) callconv(.c) ?[*:0]const u8 {
        return "fake";
    }
    fn error_code(_: krun.KrunError) callconv(.c) u32 {
        return 9;
    }
    fn error_result(_: krun.KrunError) callconv(.c) u64 {
        return krun.error_vmm_internal;
    }
    fn error_message(_: krun.KrunError, _: krun.KrunPushStr) callconv(.c) void {}
    fn destroy(h: krun.KrunHandle) callconv(.c) void {
        free(h);
    }
    fn manager_new() callconv(.c) krun.KrunMmioDeviceManager {
        return new();
    }
    fn manager_add(m: krun.KrunMmioDeviceManager, d: krun.KrunAttachDevice) callconv(.c) void {
        adopt(d, m);
    }
    fn console_builder() callconv(.c) krun.KrunConsoleBuilder {
        return new();
    }
    fn console_add_default(_: krun.KrunConsoleBuilder, _: c_int, out: c_int, _: c_int, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        console_out = out;
        return krun.result_success;
    }
    fn console_build(b: krun.KrunConsoleBuilder, _: *krun.KrunError) callconv(.c) krun.KrunConsoleDevice {
        free(b);
        return new();
    }
    fn block_new(_: krun.KrunStr, path: krun.KrunStr, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunBlockDevice {
        if (disks == 0) {
            const p = text(path);
            @memcpy(disk_buf[0..p.len], p);
            disk_len = p.len;
        }
        disks += 1;
        return new();
    }
    fn block_read_only(_: krun.KrunBlockDevice, ro: bool) callconv(.c) void {
        read_only[@min(disks, 2) - 1] = ro;
    }
    fn block_sync(_: krun.KrunBlockDevice, _: u32) callconv(.c) void {}
    fn block_write_hook(_: krun.KrunBlockDevice, hook: ?*const anyopaque, user: ?*const anyopaque, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        write_hook = hook;
        hook_user = user;
        return krun.result_success;
    }
    fn block_written_hook(_: krun.KrunBlockDevice, hook: ?*const anyopaque, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        written_hook = hook;
        return krun.result_success;
    }
    fn block_done_hook(_: krun.KrunBlockDevice, hook: ?*const anyopaque, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        done_hook = hook;
        return krun.result_success;
    }
    fn net_new(_: krun.KrunStr, fd: c_int, mac: krun.KrunBytes, _: u32, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunNetDevice {
        net_fd = fd;
        if (mac.data) |m| @memcpy(&net_mac, m[0..6]);
        return new();
    }
    fn vsock_new(_: u64, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunVsockDevice {
        return new();
    }
    fn vsock_port(_: krun.KrunVsockDevice, port: u32, path: krun.KrunStr, listen: bool) callconv(.c) void {
        const p = text(path);
        port_numbers[n_ports] = port;
        port_listen[n_ports] = listen;
        @memcpy(port_paths[n_ports][0..p.len], p);
        port_lens[n_ports] = p.len;
        n_ports += 1;
    }
    fn balloon_new(_: *krun.KrunError) callconv(.c) krun.KrunBalloonDevice {
        return new();
    }
    fn balloon_mode(_: krun.KrunBalloonDevice, _: u32) callconv(.c) void {}
    fn rng_new(_: *krun.KrunError) callconv(.c) krun.KrunRngDevice {
        return new();
    }
    fn payload_external(_: krun.KrunStr, _: u32, _: krun.KrunStr, cmd: krun.KrunStr, _: *krun.KrunError) callconv(.c) krun.KrunPayload {
        const t = text(cmd);
        cmdline_len = @min(t.len, cmdline_buf.len);
        @memcpy(cmdline_buf[0..cmdline_len], t[0..cmdline_len]);
        return new();
    }
    fn builder_new() callconv(.c) krun.KrunVmmBuilder {
        return new();
    }
    fn builder_vcpus(_: *krun.KrunVmmBuilder, n: u8, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        vcpus = n;
        return krun.result_success;
    }
    fn builder_ram(_: *krun.KrunVmmBuilder, mib: u32, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        ram_mib = mib;
        return krun.result_success;
    }
    fn builder_payload(b: *krun.KrunVmmBuilder, p: krun.KrunPayload) callconv(.c) void {
        adopt(p, b.*);
    }
    fn builder_devices(b: *krun.KrunVmmBuilder, m: krun.KrunMmioDeviceManager) callconv(.c) void {
        adopt(m, b.*);
    }
    fn builder_shutdown(_: *krun.KrunVmmBuilder, _: bool) callconv(.c) void {}
    fn builder_ring(_: *krun.KrunVmmBuilder, bytes: usize) callconv(.c) void {
        ring_bytes = bytes;
    }
    fn builder_build(b: *krun.KrunVmmBuilder, _: *krun.KrunError) callconv(.c) krun.KrunVmm {
        const vmm = new();
        adopt(b.*, vmm);
        return vmm;
    }
    fn vmm_handle(_: krun.KrunVmm, _: *krun.KrunError) callconv(.c) krun.KrunVmmHandle {
        return new();
    }
    fn ring_addr(_: krun.KrunVmm) callconv(.c) u64 {
        return if (ring) |b| @intFromPtr(b.ptr) else 0;
    }
    fn ring_len(_: krun.KrunVmm) callconv(.c) u64 {
        return if (ring) |b| b.len else 0;
    }
    /// The machine runs until the helper asks the guest to power off, then its loop returns,
    /// as a stand-in for libkrun's ending of the process.
    fn vmm_run(v: krun.KrunVmm) callconv(.c) void {
        runs += 1;
        while (!shutdown_asked.load(.acquire)) sys.sleepMs(2);
        if (unmap_on_run) |rings| {
            for (0..last_reports) |i| rings.write(200 + i, managed.root_devs[0], 1);
            rings.unmap();
        }
        if (net_fd >= 0) _ = c.close(net_fd);
        net_fd = -1;
        free(v);
    }
    fn pause_wait(_: krun.KrunVmmHandle, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        _ = pauses.fetchAdd(1, .acq_rel);
        return krun.result_success;
    }
    fn resume_wait(_: krun.KrunVmmHandle, _: u32, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        _ = resumes.fetchAdd(1, .acq_rel);
        return krun.result_success;
    }
    fn shutdown(_: krun.KrunVmmHandle, _: *krun.KrunError) callconv(.c) krun.KrunResult {
        if (shutdown_fails) return krun.error_vmm_feature_disabled;
        shutdown_asked.store(true, .release);
        return krun.result_success;
    }

    const table: krun.Syms = .{
        .krun_init_log = init_log,
        .krun_result_name_cstr = result_name,
        .krun_error_code = error_code,
        .krun_error_result = error_result,
        .krun_error_message = error_message,
        .krun_error_destroy = destroy,
        .krun_mmio_device_manager_new = manager_new,
        .krun_mmio_device_manager_add = manager_add,
        .krun_mmio_device_manager_destroy = destroy,
        .krun_console_device_builder = console_builder,
        .krun_console_builder_add_default_console = console_add_default,
        .krun_console_builder_build = console_build,
        .krun_console_builder_destroy = destroy,
        .krun_console_device_destroy = destroy,
        .krun_block_device_new = block_new,
        .krun_block_device_set_read_only = block_read_only,
        .krun_block_device_set_sync_mode = block_sync,
        .krun_block_device_set_write_hook = block_write_hook,
        .krun_block_device_set_written_hook = block_written_hook,
        .krun_block_device_set_done_hook = block_done_hook,
        .krun_block_device_destroy = destroy,
        .krun_net_device_new_unixgram_fd = net_new,
        .krun_net_device_destroy = destroy,
        .krun_vsock_device_new = vsock_new,
        .krun_vsock_device_add_unix_port = vsock_port,
        .krun_vsock_device_destroy = destroy,
        .krun_balloon_device_new = balloon_new,
        .krun_balloon_device_set_free_page_reporting_mode = balloon_mode,
        .krun_balloon_device_destroy = destroy,
        .krun_rng_device_new = rng_new,
        .krun_rng_device_destroy = destroy,
        .krun_payload_load_external = payload_external,
        .krun_payload_destroy = destroy,
        .krun_vmm_builder_new = builder_new,
        .krun_vmm_builder_vcpus = builder_vcpus,
        .krun_vmm_builder_ram_mib = builder_ram,
        .krun_vmm_builder_payload = builder_payload,
        .krun_vmm_builder_devices = builder_devices,
        .krun_vmm_builder_shutdown_support = builder_shutdown,
        .krun_vmm_builder_silo_ring = builder_ring,
        .krun_vmm_builder_build = builder_build,
        .krun_vmm_builder_destroy = destroy,
        .krun_vmm_handle = vmm_handle,
        .krun_vmm_silo_ring_address = ring_addr,
        .krun_vmm_silo_ring_size = ring_len,
        .krun_vmm_run = vmm_run,
        .krun_vmm_destroy = destroy,
        .krun_vmm_handle_pause_wait = pause_wait,
        .krun_vmm_handle_resume_wait = resume_wait,
        .krun_vmm_handle_shutdown = shutdown,
        .krun_vmm_handle_destroy = destroy,
    };

    fn portPath(port: u32) ?[]const u8 {
        for (0..n_ports) |i| {
            if (port_numbers[i] == port) return port_paths[i][0..port_lens[i]];
        }
        return null;
    }

    fn portListens(port: u32) ?bool {
        for (0..n_ports) |i| {
            if (port_numbers[i] == port) return port_listen[i];
        }
        return null;
    }

    fn diskPath(buf: *sys.PathBuf) ![:0]const u8 {
        return sys.pathZ(buf, "{s}", .{disk_buf[0..disk_len]});
    }

    /// A write of the guest to the root disk, as libkrun makes one: the write hook first, then
    /// the bytes land, then the written hook when the bytes were asked for, then done.
    fn guestWrite(offset: u64, bytes: []const u8) !void {
        const before: *const krun.CWriteHook = @ptrCast(@alignCast(write_hook orelse return error.NoHook));
        const verdict = before(hook_user, 0, offset, bytes.len);
        if (verdict < 0) return error.Refused;
        var buf: sys.PathBuf = undefined;
        const fd = try sys.open(try diskPath(&buf), .write_existing);
        defer sys.close(fd);
        try sys.pwriteAll(fd, bytes, offset);
        if (verdict == 1) {
            const written: *const krun.CWrittenHook = @ptrCast(@alignCast(written_hook orelse return error.NoHook));
            written(hook_user, offset, bytes.ptr, bytes.len);
        }
        const done: *const krun.CDoneHook = @ptrCast(@alignCast(done_hook orelse return error.NoHook));
        done(hook_user, 0, offset, bytes.len, true);
    }
};

// --- The world of one test: a data directory, a computer's folder, its lease and its disk.

/// Removes `path` and everything under it.
fn removeTree(path: [:0]const u8) void {
    const info = sys.stat(path) catch return;
    switch (info.kind) {
        .directory => {},
        .file, .socket, .symlink, .other => {
            sys.unlink(path) catch |err| switch (err) {
                // Left behind: the next test's directory has a name of its own.
                error.WriteFailed => {},
            };
            return;
        },
    }
    const names = sys.listDir(gpa, path) catch return;
    defer sys.freeNames(gpa, names);
    for (names) |name| {
        var buf: sys.PathBuf = undefined;
        const p = sys.pathZ(&buf, "{s}/{s}", .{ path, name }) catch continue;
        removeTree(p);
    }
    sys.rmdir(path) catch |err| switch (err) {
        error.WriteFailed => {},
    };
}

const disk_blocks = 512;
const computer_id: u64 = 0x00000000c0ffee01;

const World = struct {
    root: daemon.lock.TestDir,
    dir_buf: sys.PathBuf = undefined,
    dir_len: usize = 0,

    fn make(generation: u64, policy: lease.Policy) !World {
        var w: World = .{ .root = try daemon.lock.TestDir.make() };
        errdefer removeTree(w.root.path());
        var b: sys.PathBuf = undefined;
        try sys.mkdirPrivate(try sys.pathZ(&b, "{s}/computers", .{w.root.path()}));
        var folder: [18]u8 = undefined;
        const d = try sys.pathZ(&w.dir_buf, "{s}/computers/{s}", .{ w.root.path(), lease.folderName(&folder, computer_id) });
        w.dir_len = d.len;
        try sys.mkdirPrivate(d);
        try w.setLease(generation, policy);
        const img = try gpa.alloc(u8, disk_blocks * storage.ext4.block_size);
        defer gpa.free(img);
        try storage.image.format(img, true);
        var db: sys.PathBuf = undefined;
        const fd = try sys.open(try sys.pathZ(&db, "{s}/disk.raw", .{d}), .write_create);
        defer sys.close(fd);
        try sys.pwriteAll(fd, img, 0);
        return w;
    }

    fn setLease(w: *World, generation: u64, policy: lease.Policy) !void {
        const l: lease.Lease = .{ .computer = computer_id, .generation = generation, .run = true, .effect = generation, .policy = policy };
        try lease.write(w.dir(), &l);
    }

    fn dir(w: *const World) [:0]const u8 {
        return w.dir_buf[0..w.dir_len :0];
    }

    fn data(w: *const World) [:0]const u8 {
        return w.root.path();
    }

    fn remove(w: *World) void {
        removeTree(w.root.path());
    }
};

/// The `gvguard` program the build makes, gvproxy's guard on its own.
fn guardProgram() [:0]const u8 {
    const path = @import("runner_guard").gvguard_path;
    const z = struct {
        var buf: [1024:0]u8 = @splat(0);
    };
    @memcpy(z.buf[0..path.len], path);
    return z.buf[0..path.len :0];
}

/// A stand-in for gvproxy under its guard: it runs until it is ended.
const stand_in_argv = [_:null]?[*:0]const u8{ "sleep", "600" };

fn options(w: *const World, generation: u64) managed.Options {
    return .{
        .computer = computer_id,
        .data = w.data(),
        .generation = generation,
        .kernel = "/nowhere/Image",
        .gvproxy = if (is_darwin) .{ .program = "/bin/sleep", .guard = guardProgram(), .guard_flag = null, .argv = &stand_in_argv } else null,
        .roots = if (is_darwin) "/etc/ssl/cert.pem" else "/etc/ssl/certs/ca-certificates.crt",
        .vcpus = 2,
        .ram_mib = 1024,
        .lock_poll_ms = 5,
        .tick_ms = 20,
    };
}

/// A runner started on the stand-in, its machine running on a thread of its own.
const Running = struct {
    lib: krun.Lib,
    r: *managed.Runner,
    thread: std.Thread = undefined,
    ended: managed.Ended = .failed,
    /// A socket where libkrun would listen for the guest's SSH.
    ssh: control.Listener,
    /// Torn down, by `finish` or `end`.
    done: bool = false,
    /// The machine's thread has returned and was joined, by `stopMachine`.
    joined: bool = false,

    fn start(self: *Running, w: *const World, generation: u64) !void {
        self.done = true;
        Fake.reset();
        self.lib = krun.Lib.fromTable(Fake.table);
        self.r = try managed.Runner.create(gpa, &self.lib, options(w, generation));
        errdefer self.r.deinit();
        try testing.expectEqual(managed.Claimed.boot, try self.r.claim());
        try self.r.start();
        var b: sys.PathBuf = undefined;
        self.ssh = try control.Listener.open(try sys.pathZ(&b, "{s}/ssh.sock", .{w.dir()}));
        errdefer self.ssh.close();
        self.thread = try std.Thread.spawn(.{}, runIt, .{self});
        self.done = false;
    }

    fn runIt(self: *Running) void {
        self.ended = self.r.run();
    }

    /// Stops the computer through its control socket and tears the runner down.
    fn stop(self: *Running) !void {
        const cl = try client(self.r);
        defer closeClient(cl);
        try cl.send(.stop);
        try expectOk(try cl.next());
        try self.finish();
    }

    /// Stops the computer through its control socket and waits for the machine's thread to
    /// return from `run`, with the runner not yet torn down.
    fn stopMachine(self: *Running) !void {
        const cl = try client(self.r);
        defer closeClient(cl);
        try cl.send(.stop);
        try expectOk(try cl.next());
        self.thread.join();
        self.joined = true;
    }

    fn finish(self: *Running) !void {
        self.done = true;
        if (!self.joined) self.thread.join();
        self.ssh.close();
        self.r.deinit();
        const closed = self.lib.close();
        try testing.expectEqual(managed.Ended.stopped, self.ended);
        try closed;
        try testing.expectEqual(@as(usize, 0), Fake.live());
        try testing.expectEqual(@as(u32, 0), Fake.bad_frees);
    }

    /// Deferred by every test that starts a runner: when the test failed before it stopped the
    /// computer, the computer is stopped and the runner torn down, so no thread of it outlives
    /// the test and reaches the next one.
    fn end(self: *Running) void {
        if (self.done) return;
        self.done = true;
        Fake.shutdown_fails = false;
        _ = self.r.requestStop();
        if (!self.joined) self.thread.join();
        self.ssh.close();
        self.r.deinit();
        self.lib.close() catch |err| switch (err) {
            // A machine object the failed test left open: the next `Fake.reset` forgets it.
            error.StillInUse => {},
        };
    }
};

fn client(r: *managed.Runner) !*control.Client {
    const cl = try gpa.create(control.Client);
    errdefer gpa.destroy(cl);
    try cl.open(r.socketPath(), sys.geteuid(), 5000);
    return cl;
}

fn closeClient(cl: *control.Client) void {
    cl.close();
    gpa.destroy(cl);
}

fn expectOk(reply: control.Reply) !void {
    switch (reply) {
        .ok => {},
        else => return error.TestUnexpectedResult,
    }
}

fn expectErr(code: control.ErrCode, reply: control.Reply) !void {
    switch (reply) {
        .err => |e| try testing.expectEqual(code, e.code),
        else => return error.TestUnexpectedResult,
    }
}

fn ask(r: *managed.Runner, cmd: control.Command) !control.Reply {
    const cl = try client(r);
    defer closeClient(cl);
    try cl.send(cmd);
    return cl.next();
}

fn status(r: *managed.Runner) !@FieldType(control.Reply, "status") {
    return switch (try ask(r, .status)) {
        .status => |s| s,
        else => error.TestUnexpectedResult,
    };
}

fn limited(epoch: u64, hosts: []const []const u8) !lease.Policy {
    var p: lease.Policy = .{ .epoch = epoch, .mode = .limited };
    for (hosts) |h| try p.hosts.add(h);
    return p;
}

fn boundaryMode(m: lease.Mode) @import("boundary").config.NetworkMode {
    return switch (m) {
        .closed => .closed,
        .limited => .limited,
        .open => .open,
    };
}

fn readBlock(path: [:0]const u8, block: u64, out: *[storage.ext4.block_size]u8) !void {
    const fd = try sys.open(path, .read);
    defer sys.close(fd);
    try testing.expectEqual(out.len, try sys.preadFull(fd, out, block * storage.ext4.block_size));
}

/// A monitor: a connection that sent `ping` and waits for what the helper sends unasked.
fn monitor(r: *managed.Runner) !*control.Client {
    const cl = try client(r);
    errdefer closeClient(cl);
    try cl.send(.ping);
    try expectOk(try cl.next());
    // A connection is a monitor once its ping's answer is sent, a moment after the peer may
    // read it: the answer to a second ping, from the same thread, comes after that moment.
    try cl.send(.ping);
    try expectOk(try cl.next());
    return cl;
}

// --- Tests.

test "a managed helper boots its machine as the engine starts it, answers status, and stops with nothing left" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();

    // The machine libkrun was given.
    try testing.expectEqual(@as(u8, 2), Fake.vcpus);
    try testing.expectEqual(@as(u32, 1024), Fake.ram_mib);
    try testing.expectEqual(managed.ring_bytes, Fake.ring_bytes);
    try testing.expectEqualStrings(krun.default_cmdline, Fake.cmdline_buf[0..Fake.cmdline_len]);
    try testing.expect(std.mem.endsWith(u8, Fake.disk_buf[0..Fake.disk_len], "/disk.raw"));
    try testing.expectEqual(@as(u32, 1), Fake.disks);
    try testing.expect(Fake.write_hook != null and Fake.written_hook != null and Fake.done_hook != null);
    try testing.expect(std.mem.endsWith(u8, Fake.portPath(22).?, "/ssh.sock"));
    try testing.expect(Fake.portListens(22).?);
    // The guest's BROWSER connects out to the Mac: libkrun connects to the helper's socket.
    try testing.expect(std.mem.endsWith(u8, Fake.portPath(2201).?, "/signin.sock"));
    try testing.expect(!Fake.portListens(2201).?);
    try testing.expect(Fake.portListens(2202).?);
    if (is_darwin) {
        try testing.expect(Fake.net_fd >= 0);
        try testing.expectEqual(managed.macOf(computer_id), Fake.net_mac);
        // hvc0 is a terminal the helper reads.
        try testing.expectEqual(@as(c_int, 1), c.isatty(Fake.console_out));
        // gvproxy runs under its guard, and the engine may take the lifeline once.
        try testing.expect(run.r.net.gvproxyRunning());
        const line = run.r.takeLifelineFd() orelse return error.TestUnexpectedResult;
        defer sys.close(line);
        try testing.expect(run.r.takeLifelineFd() == null);
    } else {
        try testing.expectEqual(@as(c_int, -1), Fake.net_fd);
    }

    const s = try status(run.r);
    try testing.expectEqual(@as(u64, 1), s.generation);
    try testing.expectEqual(control.Phase.booted, s.phase);
    try testing.expectEqual(@as(u64, 1), s.policy_epoch);
    try expectOk(try ask(run.r, .ping));
    // The engine restores while the helper is stopped.
    try expectErr(.refused, try ask(run.r, .{ .restore = .{ .checkpoint_id = 1 } }));
    try run.stop();

    // Started again with the same generation under an unchanged lease, it never boots twice.
    Fake.reset();
    var lib = krun.Lib.fromTable(Fake.table);
    const again = try managed.Runner.create(gpa, &lib, options(&w, 1));
    try testing.expectEqual(managed.Claimed.not_named, try again.claim());
    again.deinit();
    // A lease that names another generation ends it the same way.
    try w.setLease(3, try limited(1, &.{}));
    const other = try managed.Runner.create(gpa, &lib, options(&w, 2));
    try testing.expectEqual(managed.Claimed.not_named, try other.claim());
    other.deinit();
    try lib.close();
}

test "connect hands silo proxy a connection to the guest's SSH, and refuses every other port" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const fd = try control.connectSsh(run.r.socketPath(), sys.geteuid(), 5000);
    defer sys.close(fd);
    // The connection reached the socket libkrun listens on for the guest's port 22.
    var tries: usize = 0;
    const accepted = while (tries < 200) : (tries += 1) {
        if (try run.ssh.accept()) |a| break a;
        sys.sleepMs(5);
    } else return error.TestUnexpectedResult;
    sys.close(accepted);
    // Any other port is refused with one bare byte.
    const sock = try io.socket.connect(run.r.socketPath());
    defer sys.close(sock);
    io.socket.setTimeouts(sock, 5000);
    try io.socket.sendAll(sock, "{\"connect\":{\"port\":2222}}\n");
    try testing.expectError(error.Refused, control.recvFd(sock));
    try run.stop();
}

test "a policy is applied only when newer, cuts what it no longer allows, and starts gvproxy again across closed" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const first_gv = if (run.r.net.supervisor) |sup| sup.pid else null;
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .open } }));
    try testing.expectEqual(@as(u64, 2), (try status(run.r)).policy_epoch);
    try testing.expectEqual(lease.Mode.open, run.r.helper.applied.mode);
    // The boundary decides by it.
    try testing.expectEqual(boundaryMode(.open), run.r.net.shared.?.policies.current.cfg.mode);
    // Limited to open stays sealed: gvproxy runs on.
    if (is_darwin) try testing.expectEqual(first_gv, run.r.net.supervisor.?.pid);
    // An older epoch changes nothing.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 1, .mode = .closed } }));
    try testing.expectEqual(lease.Mode.open, run.r.helper.applied.mode);
    // Open to closed crosses gvproxy's own line: it starts again, `-closed`.
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 3, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 3), (try status(run.r)).policy_epoch);
    try testing.expectEqual(boundaryMode(.closed), run.r.net.shared.?.policies.current.cfg.mode);
    if (is_darwin) {
        try testing.expect(run.r.net.gvproxyRunning());
        try testing.expect(first_gv.? != run.r.net.supervisor.?.pid.?);
    }
    // Hosts that are not host names are refused before anything changes.
    try expectErr(.bad_command, try ask(run.r, .{ .apply_policy = .{ .epoch = 4, .mode = .limited, .hosts = &.{"Not A Host"} } }));
    try testing.expectEqual(@as(u64, 3), (try status(run.r)).policy_epoch);
    try run.stop();
}

test "gvproxy that ends by itself is started again with the lease's newer policy" {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const first = run.r.net.supervisor.?.pid.?;
    // The engine narrows the lease, then gvproxy dies before the helper heard of it.
    try w.setLease(1, .{ .epoch = 5, .mode = .closed });
    const gv = run.r.net.supervisor.?.gv_pid.?;
    try testing.expectEqual(@as(c_int, 0), c.kill(gv, .KILL));
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        run.r.mutex.lock();
        const again = if (run.r.net.supervisor.?.pid) |p| p != first else false;
        const epoch = run.r.helper.applied.epoch;
        run.r.mutex.unlock();
        if (again and epoch == 5) break;
        sys.sleepMs(10);
    } else return error.TestUnexpectedResult;
    // The helper adopted the narrower policy, and so did the boundary.
    try testing.expectEqual(@as(u64, 5), (try status(run.r)).policy_epoch);
    try testing.expectEqual(boundaryMode(.closed), run.r.net.shared.?.policies.current.cfg.mode);
    try run.stop();
}

test "a secret attached reaches the boundary with its placeholder, and is wiped once detached or wiped" {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const value = "sk-ant-api03-not-a-real-key";
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = value, .name = "anthropic" } }));
    try testing.expect(run.r.vault.holds(5));
    {
        const cfg = &run.r.net.shared.?.policies.current.cfg;
        try testing.expectEqual(@as(usize, 1), cfg.secrets.len);
        try testing.expectEqualStrings("silo-secret-0000000000000005", cfg.secrets[0].placeholder);
        try testing.expectEqualStrings(value, cfg.secrets[0].value);
        try testing.expectEqualStrings("anthropic", cfg.secrets[0].name);
        try testing.expectEqual(@as(usize, 6), cfg.secrets[0].places.len);
        try testing.expect(cfg.hostGetsSecret("api.anthropic.com"));
    }
    // A placeholder the engine names is kept as given.
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 6, .hosts = &.{"api.openai.com"}, .value = "sk-proj-also-not-real", .placeholder = "sk-proj-PLACEHOLDER" } }));
    try testing.expectEqual(@as(usize, 2), run.r.net.shared.?.policies.current.cfg.secrets.len);
    // A placeholder that holds another is refused, and its value is not kept.
    try expectErr(.refused, try ask(run.r, .{ .attach_secret = .{ .id = 7, .hosts = &.{"example.com"}, .value = "v7-value", .placeholder = "silo-secret-0000000000000005-x" } }));
    try testing.expect(!run.r.vault.holds(7));
    try testing.expectEqual(@as(usize, 2), run.r.net.shared.?.policies.current.cfg.secrets.len);

    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
    try testing.expect(!run.r.vault.holds(5));
    try testing.expectEqual(@as(usize, 1), run.r.net.shared.?.policies.current.cfg.secrets.len);
    try expectOk(try ask(run.r, .{ .wipe_secret = .{ .id = 6 } }));
    try testing.expect(!run.r.vault.holds(6));
    try testing.expectEqual(@as(usize, 0), run.r.net.shared.?.policies.current.cfg.secrets.len);
    // Detaching a secret not attached changes nothing and is no error.
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 9 } }));
    // No slot of the vault holds a byte of a value once every secret is detached.
    for (&run.r.vault.slots) |*slot| {
        try testing.expectEqual(@as(u64, 0), slot.ref);
        try testing.expect(std.mem.indexOf(u8, &slot.value, value) == null);
    }
    try run.stop();
}

test "pause and resume wait for the machine, and a repeat changes nothing" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .pause));
    try testing.expectEqual(control.Phase.paused, (try status(run.r)).phase);
    try expectOk(try ask(run.r, .pause));
    try testing.expectEqual(@as(u32, 1), Fake.pauses.load(.acquire));
    try expectOk(try ask(run.r, .@"resume"));
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    try expectOk(try ask(run.r, .@"resume"));
    try testing.expectEqual(@as(u32, 1), Fake.resumes.load(.acquire));
    try run.stop();
}

test "a checkpoint keeps the disk as it was, and a fork of it gets that disk, scrubbed, with a token of its own" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const block: u64 = 300;
    var disk_buf: sys.PathBuf = undefined;
    const disk = try Fake.diskPath(&disk_buf);
    var before: [storage.ext4.block_size]u8 = undefined;
    try readBlock(disk, block, &before);

    try expectOk(try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));
    // The guest writes after the checkpoint: the store copies the old bytes first.
    const after: [storage.ext4.block_size]u8 = @splat('X');
    try Fake.guestWrite(block * storage.ext4.block_size, &after);
    var now: [storage.ext4.block_size]u8 = undefined;
    try readBlock(disk, block, &now);
    try testing.expectEqualSlices(u8, &after, &now);
    // A checkpoint's id must be newer than the last.
    try expectErr(.failed, try ask(run.r, .{ .checkpoint = .{ .id = 1 } }));

    var dest_buf: sys.PathBuf = undefined;
    const dest = try sys.pathZ(&dest_buf, "{s}/computers/c-fork", .{w.data()});
    try expectOk(try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest } }));
    var fork_disk_buf: sys.PathBuf = undefined;
    const fork_disk = try sys.pathZ(&fork_disk_buf, "{s}/disk.raw", .{dest});
    var forked: [storage.ext4.block_size]u8 = undefined;
    try readBlock(fork_disk, block, &forked);
    try testing.expect(!std.mem.eql(u8, &forked, &after));
    try testing.expectEqualSlices(u8, &before, &forked);
    // The fork's token, which its kernel line will carry.
    var token_buf: sys.PathBuf = undefined;
    const token_fd = try sys.open(try sys.pathZ(&token_buf, "{s}/fork.token", .{dest}), .read);
    defer sys.close(token_fd);
    var token: [32]u8 = undefined;
    const n = try sys.readFull(token_fd, &token);
    try testing.expectEqual(@as(usize, 17), n);
    for (token[0..16]) |ch| try testing.expect(std.ascii.isHex(ch) and !std.ascii.isUpper(ch));
    // A fork never lands over a disk that is there.
    try expectErr(.refused, try ask(run.r, .{ .fork = .{ .target_id = 1, .dest_dir = dest } }));
    // A checkpoint that was never taken forks nothing.
    var dest2_buf: sys.PathBuf = undefined;
    const dest2 = try sys.pathZ(&dest2_buf, "{s}/computers/c-fork2", .{w.data()});
    try expectErr(.refused, try ask(run.r, .{ .fork = .{ .target_id = 7, .dest_dir = dest2 } }));
    // The folder it made for the fork is gone with it.
    try testing.expectError(error.NotFound, sys.stat(dest2));
    try run.stop();
}

test "a fork's token puts silo.fork on its kernel line" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    try sys.writeFileAtomic(w.dir(), "fork.token", "00ff00ff00ff00ff\n");
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try testing.expectEqualStrings(krun.default_cmdline ++ " silo.fork=00ff00ff00ff00ff", Fake.cmdline_buf[0..Fake.cmdline_len]);
    try run.stop();
}

test "a link the guest's BROWSER sends reaches every monitor, and a link the Mac would not open reaches none" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const mon = try monitor(run.r);
    defer closeClient(mon);
    var b: sys.PathBuf = undefined;
    const links = try sys.pathZ(&b, "{s}/signin.sock", .{w.dir()});
    // Refused: plain http.
    {
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        try io.socket.sendAll(fd, "SILK\x00\x12http://example.com/");
    }
    const link = "https://example.com/login?x=1";
    {
        var frame: [signin.browser.frame_max]u8 = undefined;
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        try io.socket.sendAll(fd, try signin.browser.encode(&frame, link));
    }
    switch (try mon.next()) {
        .link_requested => |l| try testing.expectEqualStrings(link, l.url),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 1), run.r.links.refused);
    try run.stop();
}

test "a callback port opens on the link's port, and its end reaches the monitors once" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const mon = try monitor(run.r);
    defer closeClient(mon);
    var rnd: [2]u8 = undefined;
    try sys.randomBytes(&rnd);
    const port: u16 = 40000 + std.mem.readInt(u16, &rnd, .little) % 20000;
    var link_buf: [256]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=abc", .{port});
    try expectOk(try ask(run.r, .{ .open_port = .{ .port_id = 9, .link_url = link } }));
    try testing.expect(run.r.ports.isOpen(9));
    // The port is the helper's now: a second open of it is refused.
    try expectErr(.refused, try ask(run.r, .{ .open_port = .{ .port_id = 9, .link_url = link } }));
    // A link with no redirect opens no port.
    try expectErr(.refused, try ask(run.r, .{ .open_port = .{ .port_id = 10, .link_url = "https://example.com/authorize" } }));
    try expectOk(try ask(run.r, .{ .close_port = .{ .port_id = 9 } }));
    try testing.expect(!run.r.ports.isOpen(9));
    switch (try mon.next()) {
        .port_finished => |f| try testing.expectEqual(@as(u64, 9), f.port_id),
        else => return error.TestUnexpectedResult,
    }
    // Closing it again is no error, and says nothing more.
    try expectOk(try ask(run.r, .{ .close_port = .{ .port_id = 9 } }));
    try run.stop();
}

test "a stop libkrun cannot pass on is answered failed, and the plain line shutdown stops it after" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    Fake.shutdown_fails = true;
    try expectErr(.failed, try ask(run.r, .stop));
    try testing.expectEqual(control.Phase.booted, (try status(run.r)).phase);
    Fake.shutdown_fails = false;
    {
        const fd = try io.socket.connect(run.r.socketPath());
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        try io.socket.sendAll(fd, "shutdown\n");
        var buf: [3]u8 = undefined;
        const n = try io.socket.recvFull(fd, &buf);
        try testing.expectEqualStrings("ok\n", buf[0..n]);
    }
    try run.finish();
}

test "the prep boot answers shutdown as prep-base.sh sends it, and ends with nothing left" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    Fake.reset();
    var lib = krun.Lib.fromTable(Fake.table);
    var b1: sys.PathBuf = undefined;
    var b2: sys.PathBuf = undefined;
    var b3: sys.PathBuf = undefined;
    const ctl = try sys.pathZ(&b3, "{s}/ctl.sock", .{dir.path()});
    const cfg: prep.Config = .{
        .kernel = "/k/Image",
        .cmdline = "root=/dev/vda rw console=hvc0",
        .disk = try sys.pathZ(&b1, "{s}/disk.raw", .{dir.path()}),
        .seed = "/w/seed.iso",
        .ssh_sock = try sys.pathZ(&b2, "{s}/ssh.sock", .{dir.path()}),
        .ctl_sock = ctl,
        .cpus = 4,
        .mem = 4096,
    };
    const Prep = struct {
        ended: prep.Ended = .failed,
        lib: *krun.Lib,
        cfg: prep.Config,
        fn run(p: *@This()) void {
            p.ended = prep.run(gpa, p.lib, p.cfg, -1, null) catch .failed;
        }
    };
    var p: Prep = .{ .lib = &lib, .cfg = cfg };
    const t = try std.Thread.spawn(.{}, Prep.run, .{&p});
    // The control socket comes up once the machine is built.
    var tries: usize = 0;
    const fd = while (tries < 500) : (tries += 1) {
        if (io.socket.connect(cfg.ctl_sock)) |fd| break fd else |_| sys.sleepMs(5);
    } else return error.TestUnexpectedResult;
    // The disks, the seed read-only, SSH on vsock port 22, and no network.
    try testing.expectEqual(@as(u32, 2), Fake.disks);
    try testing.expectEqual([2]bool{ false, true }, Fake.read_only);
    try testing.expectEqualStrings(cfg.cmdline, Fake.cmdline_buf[0..Fake.cmdline_len]);
    try testing.expect(Fake.portListens(22).?);
    try testing.expectEqual(@as(c_int, -1), Fake.net_fd);
    {
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        try io.socket.sendAll(fd, "shutdown\n");
        var buf: [3]u8 = undefined;
        const n = try io.socket.recvFull(fd, &buf);
        try testing.expectEqualStrings("ok\n", buf[0..n]);
    }
    t.join();
    try testing.expectEqual(prep.Ended.stopped, p.ended);
    try lib.close();
    try testing.expectEqual(@as(usize, 0), Fake.live());
    try testing.expectEqual(@as(u32, 0), Fake.bad_frees);
    // The control socket is gone with it.
    try testing.expectError(error.NotFound, sys.stat(ctl));
}

test "a server serves every connection at once, sends events to monitors alone, and ends every one on stop" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    const T = struct {
        fn command(_: *anyopaque, _: *serve.Conn, _: *const control.Command) control.Reply {
            return .ok;
        }
        fn connect(_: *anyopaque, _: u16) ?sys.Fd {
            return null;
        }
    };
    var ctx: u8 = 0;
    var b: sys.PathBuf = undefined;
    const path = try sys.pathZ(&b, "{s}/h.sock", .{dir.path()});
    var s: serve.Server = .{
        .gpa = gpa,
        .listener = try control.Listener.open(path),
        .target = .{ .ctx = &ctx, .command_fn = T.command, .connect_fn = T.connect },
        .uid = sys.geteuid(),
    };
    var stopped = false;
    var started = false;
    defer if (!stopped) {
        if (started) s.stop() else s.listener.close();
    };
    try s.start();
    started = true;
    var clients: [3]*control.Client = undefined;
    var opened: usize = 0;
    defer for (clients[0..opened]) |cl| {
        cl.close();
        gpa.destroy(cl);
    };
    for (&clients) |*cl| {
        cl.* = try gpa.create(control.Client);
        errdefer gpa.destroy(cl.*);
        try cl.*.open(path, sys.geteuid(), 5000);
        opened += 1;
    }
    // Two monitors, one engine line: all three are served together.
    try clients[0].send(.ping);
    try clients[1].send(.ping);
    try clients[2].send(.status);
    for (clients) |cl| try expectOk(try cl.next());
    try testing.expectEqual(@as(usize, 3), s.served());
    s.push(.{ .port_finished = .{ .port_id = 4 } });
    for (clients[0..2]) |cl| switch (try cl.next()) {
        .port_finished => |f| try testing.expectEqual(@as(u64, 4), f.port_id),
        else => return error.TestUnexpectedResult,
    };
    // The engine's line got nothing unasked: its next reply is its own.
    try clients[2].send(.status);
    try expectOk(try clients[2].next());
    stopped = true;
    s.stop();
    // Every connection was ended.
    for (clients) |cl| try testing.expectError(error.Closed, cl.next());
}

fn heldValue(r: *managed.Runner, id: u64) ?[]const u8 {
    return r.vault.get(&r.attached, id);
}

fn boundaryValue(r: *managed.Runner, placeholder: []const u8) ?[]const u8 {
    const shared = r.net.shared orelse return null;
    for (shared.policies.current.cfg.secrets) |s| {
        if (std.mem.eql(u8, s.placeholder, placeholder)) return s.value;
    }
    return null;
}

test "a detach the boundary failed is no detach: its retry applies again, and only a success answers ok" {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "value-five-0123456789" } }));
    for ([_]managed.Net.ApplyError{ error.Failed, error.TimedOut }) |fault| {
        run.r.net.test_fault = fault;
        run.r.net.test_faults = 2;
        try expectErr(.failed, try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
        // The retry is a detach again, and fails again: never an ok while it is not done.
        try expectErr(.failed, try ask(run.r, .{ .wipe_secret = .{ .id = 5 } }));
        if (fault == error.Failed) {
            // The boundary still holds the value: so does the helper, for the retry.
            try testing.expectEqualStrings("value-five-0123456789", heldValue(run.r, 5).?);
            try testing.expectEqualStrings("value-five-0123456789", boundaryValue(run.r, "silo-secret-0000000000000005").?);
        } else {
            // In force at the boundary but not acknowledged: the helper keeps it until a retry
            // succeeds.
            try testing.expect(heldValue(run.r, 5) != null);
            try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "value-five-0123456789" } }));
        }
    }
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 5 } }));
    try testing.expect(heldValue(run.r, 5) == null);
    try testing.expect(boundaryValue(run.r, "silo-secret-0000000000000005") == null);
    try run.stop();
}

test "a policy whose apply timed out is not applied: its retry applies again, and only a success answers ok" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    run.r.net.test_fault = error.TimedOut;
    run.r.net.test_faults = 2;
    try expectErr(.failed, try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    try expectErr(.failed, try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 1), (try status(run.r)).policy_epoch);
    try expectOk(try ask(run.r, .{ .apply_policy = .{ .epoch = 2, .mode = .closed } }));
    try testing.expectEqual(@as(u64, 2), (try status(run.r)).policy_epoch);
    try testing.expectEqual(boundaryMode(.closed), run.r.net.shared.?.policies.current.cfg.mode);
    try run.stop();
}

test "a new value for a secret the boundary refused leaves the old one held, at the helper and the boundary" {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "first-value-0123456789" } }));
    run.r.net.test_fault = error.Failed;
    run.r.net.test_faults = 1;
    try expectErr(.failed, try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "second-value-0123456789" } }));
    try testing.expectEqualStrings("first-value-0123456789", heldValue(run.r, 5).?);
    try testing.expectEqualStrings("first-value-0123456789", boundaryValue(run.r, "silo-secret-0000000000000005").?);
    try expectOk(try ask(run.r, .{ .attach_secret = .{ .id = 5, .hosts = &.{"api.anthropic.com"}, .value = "second-value-0123456789" } }));
    try testing.expectEqualStrings("second-value-0123456789", heldValue(run.r, 5).?);
    try testing.expectEqualStrings("second-value-0123456789", boundaryValue(run.r, "silo-secret-0000000000000005").?);
    try run.stop();
}

/// The pid of the gvproxy that runs now, once it is not `not`; null when none came in time.
fn gvproxyOtherThan(r: *managed.Runner, not: ?c.pid_t) ?c.pid_t {
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        r.mutex.lock();
        const now = if (r.net.supervisor) |sup| sup.gv_pid else null;
        const running = if (r.net.supervisor) |sup| sup.pid != null else false;
        r.mutex.unlock();
        if (running) {
            if (now) |p| {
                const other = if (not) |n| p != n else true;
                if (other) return p;
            }
        }
        sys.sleepMs(10);
    }
    return null;
}

fn processGone(pid: c.pid_t) bool {
    var tries: usize = 0;
    while (tries < 300) : (tries += 1) {
        if (c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return true;
        sys.sleepMs(10);
    }
    return false;
}

test "each gvproxy started after its lifeline ended gets a fresh one, which the engine takes, and its cut ends that gvproxy" {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const first = gvproxyOtherThan(run.r, null) orelse return error.TestUnexpectedResult;
    // The engine takes lifeline 1 over the control socket; the helper keeps no copy.
    const line1 = try control.takeLifeline(run.r.socketPath(), sys.geteuid(), 5000);
    try testing.expectError(error.Refused, control.takeLifeline(run.r.socketPath(), sys.geteuid(), 5000));
    // A failed narrowing: the engine cuts it. gvproxy ends, and starts again on lifeline 2.
    sys.close(line1);
    try testing.expect(processGone(first));
    const second = gvproxyOtherThan(run.r, first) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 2), run.r.net.lifelines_made);
    // Its line holds: it is not started again and again.
    sys.sleepMs(300);
    try testing.expectEqual(second, gvproxyOtherThan(run.r, null).?);
    try testing.expectEqual(@as(u32, 2), run.r.net.lifelines_made);
    const line2 = try control.takeLifeline(run.r.socketPath(), sys.geteuid(), 5000);
    try testing.expect(run.r.takeLifelineFd() == null);
    // The cut of lifeline 2 ends the gvproxy started on it.
    sys.close(line2);
    try testing.expect(processGone(second));
    const third = gvproxyOtherThan(run.r, second) orelse return error.TestUnexpectedResult;
    try testing.expect(third != first);
    try testing.expectEqual(@as(u32, 3), run.r.net.lifelines_made);
    try run.stop();
}

test "the lifeline the engine gave at launch ends gvproxy, and the next one is the helper's to give" {
    if (!is_darwin) return;
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var pipe: [2]c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), c.pipe(&pipe));
    Fake.reset();
    var lib = krun.Lib.fromTable(Fake.table);
    var opts = options(&w, 1);
    opts.lifeline = pipe[0];
    const r = try managed.Runner.create(gpa, &lib, opts);
    try testing.expectEqual(managed.Claimed.boot, try r.claim());
    try r.start();
    // The engine holds the only write end: the helper has none to give.
    try testing.expect(r.takeLifelineFd() == null);
    const first = gvproxyOtherThan(r, null) orelse return error.TestUnexpectedResult;
    sys.close(pipe[1]);
    try testing.expect(processGone(first));
    _ = gvproxyOtherThan(r, first) orelse return error.TestUnexpectedResult;
    const line = r.takeLifelineFd() orelse return error.TestUnexpectedResult;
    sys.close(line);
    try testing.expect(r.requestStop());
    r.deinit();
    try lib.close();
}

test "a secret whose attach timed out is held at the boundary, and a detach of it takes it out there" {
    var w = try World.make(1, try limited(1, &.{"api.anthropic.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    run.r.net.test_fault = error.TimedOut;
    run.r.net.test_faults = 1;
    try expectErr(.failed, try ask(run.r, .{ .attach_secret = .{ .id = 8, .hosts = &.{"api.anthropic.com"}, .value = "value-eight-0123456789" } }));
    // In force at the boundary, not acknowledged: the helper never took it.
    try testing.expect(heldValue(run.r, 8) == null);
    try testing.expectEqualStrings("value-eight-0123456789", boundaryValue(run.r, "silo-secret-0000000000000008").?);
    // The engine detaches it: the boundary lets go of the value before the answer.
    try expectOk(try ask(run.r, .{ .detach_secret = .{ .id = 8 } }));
    try testing.expect(boundaryValue(run.r, "silo-secret-0000000000000008") == null);
    // Once it is out, a detach again has nothing to do.
    try expectOk(try ask(run.r, .{ .wipe_secret = .{ .id = 8 } }));
    try run.stop();
}

/// A server on a socket of `dir`, answering every command ok.
const Plain = struct {
    fn command(_: *anyopaque, _: *serve.Conn, _: *const control.Command) control.Reply {
        return .ok;
    }
    fn connect(_: *anyopaque, _: u16) ?sys.Fd {
        return null;
    }
};

fn elapsedMs(since: u64) u64 {
    const now = sys.tryAwakeNs() catch return std.math.maxInt(u64);
    return (now - since) / std.time.ns_per_ms;
}

test "a monitor that does not read, or whose reply is still being written, never holds up an event or the server's stop" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    const Gate = struct {
        block_status: std.atomic.Value(bool) = .init(false),
        in_status: std.atomic.Value(bool) = .init(false),
        release_status: std.atomic.Value(bool) = .init(false),

        fn command(ctx: *anyopaque, _: *serve.Conn, cmd: *const control.Command) control.Reply {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            if (cmd.* == .status and g.block_status.load(.acquire)) {
                g.in_status.store(true, .release);
                var waited: u32 = 0;
                while (!g.release_status.load(.acquire) and waited < 5000) : (waited += 1) sys.sleepMs(1);
            }
            return .ok;
        }
        fn connect(_: *anyopaque, _: u16) ?sys.Fd {
            return null;
        }
    };
    var gate: Gate = .{};
    var b: sys.PathBuf = undefined;
    const path = try sys.pathZ(&b, "{s}/m.sock", .{dir.path()});
    var s: serve.Server = .{
        .gpa = gpa,
        .listener = try control.Listener.open(path),
        .target = .{ .ctx = &gate, .command_fn = Gate.command, .connect_fn = Gate.connect },
        .uid = sys.geteuid(),
    };
    var stopped = false;
    var started = false;
    defer if (!stopped) {
        if (started) s.stop() else s.listener.close();
    };
    try s.start();
    started = true;
    defer gate.release_status.store(true, .release);

    const stalled = try gpa.create(control.Client);
    defer gpa.destroy(stalled);
    try stalled.open(path, sys.geteuid(), 5000);
    defer stalled.close();
    try stalled.send(.ping);
    try expectOk(try stalled.next());
    // It reads nothing more: events fill its socket until the helper can write no more.
    var url: [4000]u8 = undefined;
    @memcpy(url[0..20], "https://example.com/");
    @memset(url[20..], 'a');
    const t0 = try sys.tryAwakeNs();
    for (0..2000) |_| s.push(.{ .link_requested = .{ .url = &url } });
    try testing.expect(elapsedMs(t0) < 2000);
    // Wait for the stalled monitor to be reaped so the next connection is the only live slot.
    var reaped_ms: u32 = 0;
    while (s.served() != 0 and reaped_ms < 2000) : (reaped_ms += 1) sys.sleepMs(1);
    try testing.expectEqual(@as(usize, 0), s.served());

    // A second monitor whose own reply holds its connection: the event does not wait for it.
    const busy = try gpa.create(control.Client);
    defer gpa.destroy(busy);
    try busy.open(path, sys.geteuid(), 5000);
    defer busy.close();
    try busy.send(.ping);
    try expectOk(try busy.next());
    // Park the connection's session thread inside `command` so `Server.reap` cannot free `held`
    // while this test holds `held.write_mutex` across `s.push`.
    gate.block_status.store(true, .release);
    try busy.send(.status);
    var entered_ms: u32 = 0;
    while (!gate.in_status.load(.acquire) and entered_ms < 2000) : (entered_ms += 1) sys.sleepMs(1);
    try testing.expect(gate.in_status.load(.acquire));

    const held = blk: {
        s.mutex.lock();
        defer s.mutex.unlock();
        for (s.slots) |slot| {
            const conn = slot orelse continue;
            if (conn.monitor.load(.acquire) and !conn.done.load(.acquire)) {
                conn.write_mutex.lock();
                break :blk conn;
            }
        }
        return error.TestUnexpectedResult;
    };
    var held_locked = true;
    defer if (held_locked) held.write_mutex.unlock();

    const t1 = try sys.tryAwakeNs();
    s.push(.{ .port_finished = .{ .port_id = 1 } });
    try testing.expect(elapsedMs(t1) < 1000);
    held.write_mutex.unlock();
    held_locked = false;
    gate.release_status.store(true, .release);
    // Both were ended rather than waited on, and the server stops at once.
    try testing.expectError(error.Closed, busy.next());
    const t2 = try sys.tryAwakeNs();
    stopped = true;
    s.stop();
    try testing.expect(elapsedMs(t2) < 2000);
}

test "a callback port opened after the ports closed is refused, and holds nothing" {
    const dir = try daemon.lock.TestDir.make();
    defer removeTree(dir.path());
    var server: serve.Server = undefined;
    var ports: signin_mod.Ports = undefined;
    try ports.init(gpa, &server, dir.path());
    ports.closeAll();
    var rnd: [2]u8 = undefined;
    try sys.randomBytes(&rnd);
    const port: u16 = 40000 + std.mem.readInt(u16, &rnd, .little) % 20000;
    var link_buf: [256]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A{d}%2Fcallback&state=abc", .{port});
    try testing.expectError(error.Closed, ports.open(3, link));
    try testing.expect(!ports.isOpen(3));
    // The port was never bound: another program may take it.
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    defer sys.close(fd);
    var addr: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try testing.expectEqual(@as(c_int, 0), c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
}

test "the boundary's authority is written as PEM with no key, and ca.sock serves exactly that text and closes" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    // The guest connects out to read it: libkrun connects to the helper's socket.
    try testing.expect(std.mem.endsWith(u8, Fake.portPath(2203).?, "/ca.sock"));
    try testing.expect(!Fake.portListens(2203).?);

    var pb: sys.PathBuf = undefined;
    const pem_path = try sys.pathZ(&pb, "{s}/authority.pem", .{w.dir()});
    var file: [8192]u8 = undefined;
    const fd = try sys.open(pem_path, .read);
    const n = try sys.readFull(fd, &file);
    sys.close(fd);
    const pem = file[0..n];
    try testing.expect(std.mem.startsWith(u8, pem, "-----BEGIN CERTIFICATE-----\n"));
    try testing.expect(std.mem.endsWith(u8, pem, "-----END CERTIFICATE-----\n"));
    try testing.expect(std.mem.indexOf(u8, pem, "PRIVATE") == null);
    // Its base64 is the authority's certificate, and only it.
    const shared = run.r.net.shared orelse return error.TestUnexpectedResult;
    const body = pem["-----BEGIN CERTIFICATE-----\n".len .. pem.len - "-----END CERTIFICATE-----\n".len];
    var joined: [8192]u8 = undefined;
    var jn: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        try testing.expect(line.len <= 64);
        @memcpy(joined[jn..][0..line.len], line);
        jn += line.len;
    }
    var der: [8192]u8 = undefined;
    const der_len = try std.base64.standard.Decoder.calcSizeForSlice(joined[0..jn]);
    try std.base64.standard.Decoder.decode(der[0..der_len], joined[0..jn]);
    try testing.expectEqualSlices(u8, shared.authority.cert, der[0..der_len]);
    const seed_fd = try sys.open(try sys.pathZ(&pb, "{s}/authority.seed", .{w.dir()}), .read);
    var seed: [32]u8 = undefined;
    try testing.expectEqual(@as(usize, 32), try sys.readFull(seed_fd, &seed));
    sys.close(seed_fd);
    try testing.expect(std.mem.indexOf(u8, pem, &seed) == null);

    // Each connection gets the whole text, then its end, with nothing sent first.
    var sb: sys.PathBuf = undefined;
    const sock = try sys.pathZ(&sb, "{s}/ca.sock", .{w.dir()});
    for (0..2) |_| {
        const conn = try io.socket.connect(sock);
        defer sys.close(conn);
        var got: [8192]u8 = undefined;
        const m = try io.socket.recvFull(conn, &got);
        try testing.expectEqualStrings(pem, got[0..m]);
    }
    try run.stop();
    // The socket is gone with the helper.
    try testing.expectError(error.NotFound, sys.stat(sock));
}

test "the matcher's opinions are kept in the computer's folder, outside the record, and a helper with no engine runs" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    var pb: sys.PathBuf = undefined;
    const opinions = try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()});
    const info = try sys.stat(opinions);
    try testing.expect(!info.sharedWithOthers());
    try testing.expect(std.mem.startsWith(u8, opinions, w.data()));
    try testing.expect(std.mem.indexOf(u8, opinions[w.data().len..], "/record/") == null);
    // No engine listens on record.sock: the link waits, and keeps what it is given.
    const link = run.r.link orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 0), link.connects);
    var rb: sys.PathBuf = undefined;
    try testing.expectError(error.NotFound, sys.stat(try sys.pathZ(&rb, "{s}/record", .{w.data()})));
    try run.stop();
}

test "a link whose sender waits before it writes still reaches the monitors" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const mon = try monitor(run.r);
    defer closeClient(mon);
    var b: sys.PathBuf = undefined;
    const links = try sys.pathZ(&b, "{s}/signin.sock", .{w.dir()});
    const link = "https://example.com/late";
    {
        var frame: [signin.browser.frame_max]u8 = undefined;
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        // The guest's BROWSER connects, then takes a moment to write its frame.
        sys.sleepMs(100);
        try io.socket.sendAll(fd, try signin.browser.encode(&frame, link));
    }
    switch (try mon.next()) {
        .link_requested => |l| try testing.expectEqualStrings(link, l.url),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 0), run.r.links.refused);
    try run.stop();
}

test "the authority's text reaches a reader that waits before it reads" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    var sb: sys.PathBuf = undefined;
    const fd = try io.socket.connect(try sys.pathZ(&sb, "{s}/ca.sock", .{w.dir()}));
    defer sys.close(fd);
    sys.sleepMs(100);
    var got: [8192]u8 = undefined;
    const n = try io.socket.recvFull(fd, &got);
    const pem = run.r.net.authority_pem orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(pem, got[0..n]);
    try run.stop();
}

test "a sender that never finishes its frame is cut at the frame's time in all, and never holds up the links' stop" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    var b: sys.PathBuf = undefined;
    const links = try sys.pathZ(&b, "{s}/signin.sock", .{w.dir()});
    // A byte, then another before each read's time would run out: cut once the frame's time
    // in all has passed.
    {
        const fd = try io.socket.connect(links);
        defer sys.close(fd);
        io.socket.setTimeouts(fd, 5000);
        const start = try sys.tryAwakeNs();
        try io.socket.sendAll(fd, "S");
        sys.sleepMs(1500);
        io.socket.sendAll(fd, "I") catch |err| switch (err) {
            error.SendFailed => {},
        };
        var one: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 0), try io.socket.recvFull(fd, &one));
        const took = (try sys.tryAwakeNs()) - start;
        try testing.expect(took < 3 * std.time.ns_per_s);
        try testing.expectEqual(@as(u64, 1), run.r.links.timed_out);
    }
    // A byte and nothing more: the links stop at once all the same.
    const fd = try io.socket.connect(links);
    defer sys.close(fd);
    try io.socket.sendAll(fd, "S");
    sys.sleepMs(50);
    const start = try sys.tryAwakeNs();
    run.r.links.stop();
    run.r.links_running = false;
    try testing.expect((try sys.tryAwakeNs()) - start < 250 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u64, 0), run.r.links.sent);
    try run.stop();
}

/// Whether `fd`'s peer has closed its end, within `ms`: a hang-up on its writing side, what
/// libkrun's write filter sees, which a peer's shutdown of its own writing side alone does not
/// give. Room to write ends a poll at once, so the poll is asked again until `ms` passed.
fn hungUp(fd: sys.Fd, ms: u32) !bool {
    var waited: u32 = 0;
    while (true) : (waited += 10) {
        var fds = [_]io.socket.PollFd{.{ .fd = fd, .events = io.socket.poll_out, .revents = 0 }};
        _ = try io.socket.pollMany(&fds, 0);
        if (fds[0].revents & io.socket.poll_hup != 0) return true;
        if (waited >= ms) return false;
        sys.sleepMs(10);
    }
}

fn caServed(r: *managed.Runner) u64 {
    return r.net.ca.served.load(.acquire);
}

test "ca.sock ends its writing side after the text and keeps the connection until the reader closes it" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const pem = run.r.net.authority_pem orelse return error.TestUnexpectedResult;
    var sb: sys.PathBuf = undefined;
    const sock = try sys.pathZ(&sb, "{s}/ca.sock", .{w.dir()});
    {
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var got: [8192]u8 = undefined;
        const n = try io.socket.recvFull(fd, &got);
        try testing.expectEqualStrings(pem, got[0..n]);
        // libkrun reads a full close as a hang-up on its write filter and drops the proxy; a
        // reader that has the text and its end still sees no hang-up while it holds the socket.
        try testing.expect(!try hungUp(fd, 100));
        try testing.expectEqual(@as(u64, 0), caServed(run.r));
    }
    // Once the reader closes, the connection counts as served and the next one is served at once.
    var waited: u32 = 0;
    while (caServed(run.r) == 0 and waited < 100) : (waited += 1) sys.sleepMs(10);
    try testing.expectEqual(@as(u64, 1), caServed(run.r));
    const start = try sys.tryAwakeNs();
    const fd = try io.socket.connect(sock);
    defer sys.close(fd);
    var got: [8192]u8 = undefined;
    const n = try io.socket.recvFull(fd, &got);
    try testing.expectEqualStrings(pem, got[0..n]);
    try testing.expect((try sys.tryAwakeNs()) - start < 250 * std.time.ns_per_ms);
    try run.stop();
}

test "a ca.sock reader that never closes is cut at the send's time in all, and never holds up the stop" {
    var w = try World.make(1, try limited(1, &.{"example.com"}));
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    var sb: sys.PathBuf = undefined;
    const sock = try sys.pathZ(&sb, "{s}/ca.sock", .{w.dir()});
    {
        const start = try sys.tryAwakeNs();
        const fd = try io.socket.connect(sock);
        defer sys.close(fd);
        var got: [8192]u8 = undefined;
        _ = try io.socket.recvFull(fd, &got);
        try testing.expect(!try hungUp(fd, 500));
        // Two seconds in all from the connection, then the helper closes it.
        try testing.expect(try hungUp(fd, 3000));
        const took = (try sys.tryAwakeNs()) - start;
        try testing.expect(took >= 1900 * std.time.ns_per_ms and took < 3 * std.time.ns_per_s);
        try testing.expectEqual(@as(u64, 1), caServed(run.r));
    }
    // A reader that holds the socket open: the stop does not wait for it.
    const fd = try io.socket.connect(sock);
    defer sys.close(fd);
    var got: [8192]u8 = undefined;
    _ = try io.socket.recvFull(fd, &got);
    const start = try sys.tryAwakeNs();
    run.r.net.ca.stop();
    run.r.net.ca_running = false;
    try testing.expect((try sys.tryAwakeNs()) - start < 250 * std.time.ns_per_ms);
    try run.stop();
}

test "a fork of a running computer is scrubbed of every login token a fork of a stopped one is" {
    // The engine's driver scrubs a stopped computer's fork with the same list.
    for ([_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "sk-ant-", "xoxb-", "xoxp-", "ya29." }) |prefix| {
        var found = false;
        for (managed.login_token_prefixes) |p| found = found or std.mem.eql(u8, p, prefix);
        try testing.expect(found);
    }
}

/// Report rings as the guest's kernel lays them out at boot, `n` slots each, and the records the
/// test writes in them as the kernel commits them (`vm/kernel/patches`).
const Rings = struct {
    buf: []align(8) u8,
    n: u32,
    seq: [2]u32 = .{ 0, 0 },
    /// The pages mapped for it, as libkrun maps the guest's memory: whole pages of their own.
    mapped: []align(std.heap.page_size_min) u8,
    unmapped: bool = false,

    fn make(n: u32) !Rings {
        const ring_drain = daemon.ring_drain;
        const len = ring_drain.data_off_min + 2 * @as(usize, n) * ring_drain.rec_size;
        const mapped_len = std.mem.alignForward(usize, len, std.heap.pageSize());
        const raw = c.mmap(null, mapped_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (raw == c.MAP_FAILED) return error.OutOfMemory;
        const mapped: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(raw));
        const buf: []align(8) u8 = mapped[0..len];
        @memset(buf, 0);
        std.mem.writeInt(u64, buf[0..8], ring_drain.magic, .little);
        std.mem.writeInt(u32, buf[8..12], ring_drain.version, .little);
        std.mem.writeInt(u32, buf[12..16], ring_drain.rec_size, .little);
        std.mem.writeInt(u32, buf[16..20], ring_drain.rings, .little);
        std.mem.writeInt(u64, buf[56..64], ring_drain.data_off_min, .little);
        std.mem.writeInt(u64, buf[64..72], ring_drain.data_off_min + @as(u64, n) * ring_drain.rec_size, .little);
        std.mem.writeInt(u64, buf[72..80], n, .little);
        std.mem.writeInt(u64, buf[80..88], n, .little);
        return .{ .buf = buf, .n = n, .mapped = mapped[0..mapped_len] };
    }

    /// Unmaps the rings' pages, as libkrun does when its loop ends.
    fn unmap(self: *Rings) void {
        if (self.unmapped) return;
        _ = c.munmap(self.mapped.ptr, self.mapped.len);
        self.unmapped = true;
    }

    fn free(self: *Rings) void {
        self.unmap();
    }

    /// A write of file `ino` on device `dev` in transaction `tid`, on the file ring, committed.
    fn write(self: *Rings, ino: u64, dev: u32, tid: u32) void {
        const ring_drain = daemon.ring_drain;
        const ring = 1;
        const seq = self.seq[ring];
        var rec: [ring_drain.rec_size]u8 = @splat(0);
        std.mem.writeInt(u64, rec[0..8], @as(u64, seq) + 1, .little);
        std.mem.writeInt(u16, rec[8..10], @backingInt(ring_drain.Kind.write), .little);
        std.mem.writeInt(u32, rec[28..32], 1, .little);
        std.mem.writeInt(u64, rec[32..40], ino, .little);
        std.mem.writeInt(u32, rec[40..44], 1, .little);
        std.mem.writeInt(u32, rec[44..48], tid, .little);
        std.mem.writeInt(u32, rec[48..52], dev, .little);
        const data = std.mem.readInt(u64, self.buf[56 + 8 * ring ..][0..8], .little);
        const off: usize = @intCast(data + (seq % self.n) * ring_drain.rec_size);
        @memcpy(self.buf[off..][0..ring_drain.rec_size], &rec);
        self.seq[ring] = seq + 1;
        const head = ring_drain.ring_ctl_off + ring * ring_drain.ring_ctl_size + ring_drain.head_off;
        std.mem.writeInt(u64, self.buf[head..][0..8], self.seq[ring], .little);
    }
};

test "a commit the disk source gives gets its opinion written to opinions.jsonl" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    Fake.ring = rings.buf;
    defer Fake.ring = null;
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    // The observer reads a file changed in transaction 1, which no kernel report accounts for.
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    var f: matcher.types.FileFact = .{ .op = .change, .file = .{ .dev = managed.root_devs[0], .ino = 20, .gen = 1 } };
    f.ranges[0] = .{ .start = 40, .len = 1 };
    f.range_count = 1;
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 1, .fact = f, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    // The rings are drained every 20 ms: the opinion is written while the computer runs.
    var pb: sys.PathBuf = undefined;
    const path = try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()});
    var waited: u32 = 0;
    while ((try sys.stat(path)).size == 0 and waited < 200) : (waited += 1) sys.sleepMs(10);
    const fd = try sys.open(path, .read);
    defer sys.close(fd);
    var text: [4096]u8 = undefined;
    const n = try sys.readFull(fd, &text);
    try testing.expect(std.mem.indexOf(u8, text[0..n], "\"classifier\":\"matcher\"") != null);
    try testing.expect(std.mem.indexOf(u8, text[0..n], "\"fact_index\":0") != null);
    try run.stop();
}

test "a commit the disk source gives just before the stop still gets its opinion" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    var f: matcher.types.FileFact = .{ .op = .change, .file = .{ .dev = managed.root_devs[0], .ino = 21, .gen = 1 } };
    f.ranges[0] = .{ .start = 41, .len = 1 };
    f.range_count = 1;
    // A machine with no rings: nothing drains while it runs, so the fact waits in the bridge
    // until the stop.
    obs.sink.emit(obs.sink.ctx, .{ .fact = .{ .commit = 1, .fact = f, .checksum_unchecked = false } });
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    try run.stop();
    var pb: sys.PathBuf = undefined;
    const fd = try sys.open(try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()}), .read);
    defer sys.close(fd);
    var text: [4096]u8 = undefined;
    const n = try sys.readFull(fd, &text);
    try testing.expect(std.mem.indexOf(u8, text[0..n], "\"fact_index\":0") != null);
}

/// A fact of the disk source: file `ino` changed in transaction `commit`.
fn changed(ino: u64, commit: u32) storage.observer.Event {
    var f: matcher.types.FileFact = .{ .op = .change, .file = .{ .dev = managed.root_devs[0], .ino = ino, .gen = 1 } };
    f.ranges[0] = .{ .start = 40, .len = 1 };
    f.range_count = 1;
    return .{ .fact = .{ .commit = commit, .fact = f, .checksum_unchecked = false } };
}

fn opinionsText(w: *const World, out: []u8) ![]const u8 {
    var pb: sys.PathBuf = undefined;
    const fd = try sys.open(try sys.pathZ(&pb, "{s}/opinions.jsonl", .{w.dir()}), .read);
    defer sys.close(fd);
    return out[0..try sys.readFull(fd, out)];
}

test "a disk commit drains the rings, gives its facts and writes their opinions before it returns" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    // Freed after the runner is torn down.
    var rings = try Rings.make(64);
    defer rings.free();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    // Rings no loop of the helper drains: what reaches the matcher is what the commit drains.
    // libkrun ends the process when the guest powers off, so nothing after the last commit
    // runs.
    rings.write(22, managed.root_devs[0], 1);
    run.r.region = rings.buf;
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, changed(22, 1));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    try testing.expectEqual(@as(u32, 1), run.r.matcher.?.report_len);
    var text: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try opinionsText(&w, &text), "\"fact_index\":0") != null);
    try run.stop();
}

test "a burst of more records than one drain takes is drained whole" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    // Freed after the runner is torn down.
    var rings = try Rings.make(2048);
    defer rings.free();
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    for (0..1500) |i| rings.write(100 + i, managed.root_devs[0], 1);
    run.r.region = rings.buf;
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    try testing.expectEqual(@as(u32, 1500), run.r.matcher.?.report_len);
    try run.stop();
}

test "once the machine has run, the helper holds no ring, and its last facts still get opinions" {
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    Fake.ring = rings.buf;
    defer Fake.ring = null;
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try testing.expect(run.r.region != null);
    try run.stopMachine();
    // libkrun frees the guest's memory, the rings in it, as its loop returns: on macOS the helper
    // reads its own mapping of them, elsewhere none.
    run.r.bridge_mutex.lock();
    const held = run.r.region != null;
    run.r.bridge_mutex.unlock();
    try testing.expectEqual(ring_map.owned, held);
    // A commit then is still decided and written, with no ring read.
    const obs = run.r.obs orelse return error.TestUnexpectedResult;
    obs.sink.emit(obs.sink.ctx, changed(23, 1));
    obs.sink.emit(obs.sink.ctx, .{ .commit = 1 });
    try run.finish();
    var text: [4096]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try opinionsText(&w, &text), "\"fact_index\":0") != null);
}

test "the guest's last reports are read though libkrun unmaps the rings as its loop ends" {
    if (!ring_map.owned) return;
    var w = try World.make(1, .{ .epoch = 1, .mode = .closed });
    defer w.remove();
    var rings = try Rings.make(64);
    defer rings.free();
    Fake.ring = rings.buf;
    Fake.unmap_on_run = &rings;
    Fake.last_reports = 5;
    defer {
        Fake.ring = null;
        Fake.unmap_on_run = null;
        Fake.last_reports = 0;
    }
    var run: Running = undefined;
    try run.start(&w, 1);
    defer run.end();
    try run.stopMachine();
    // The rings' loop goes on reading them, from the helper's own mapping.
    var waited: u32 = 0;
    const got = while (true) : (waited += 1) {
        run.r.bridge_mutex.lock();
        const n = run.r.matcher.?.report_len;
        run.r.bridge_mutex.unlock();
        if (n == 5 or waited == 200) break n;
        sys.sleepMs(10);
    };
    try testing.expectEqual(@as(u32, 5), got);
    try run.finish();
}
