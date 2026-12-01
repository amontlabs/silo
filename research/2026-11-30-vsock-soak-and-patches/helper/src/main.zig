//! soak-helper: boots one Linux computer through libkrun's C interface (`include/libkrun.h`,
//! imported with translate-c), in this process, as `linux-vm-engine`'s helper does, with every
//! guest vsock port the soak needs mapped to a Unix socket this process listens on.
//!
//! ```
//! soak-helper --kernel Image [--initrd initrd] --disk disk.raw --ctl-sock ctl.sock
//!             [--vsock-port PORT:PATH]... [--seed seed.iso] [--net-sock net.sock] [--mac ..]
//!             [--cpus 8] [--mem 8192] [--balloon off|default|replace] [--sync none|relaxed|full]
//!             [--cmdline "..."] [--log-level 0-5] [--console FILE] [--ignore-sigpipe]
//!             with -Dsilo=true: [--write-hook] [--ring-bytes N] [--net-gvproxy PATH
//!             [--net-gvproxy-log FILE] [--net-gvproxy-args "..."]]
//! ```
//!
//! Devices, in order: libkrun's default console on hvc0, the root disk, the read-only seed, vsock
//! with TSI off and each `--vsock-port` guest port mapped to its Unix socket (the Mac side opens
//! connections), the optional unixgram network device with the vfkit flag, virtio-balloon with
//! free page reporting in the given mode (none with `off`), and virtio-rng. The GPIO stop device
//! is on. libkrun honours `RUST_LOG` (for example `krun_devices::virtio::vsock=debug`).
//!
//! The control socket takes one line per connection and answers one line: `shutdown`, `pause`,
//! `resume`, `ping`, and with `-Dsilo=true` the calls of Silo's patches (see `silo.zig`).
//! `krun_vmm_run` takes the main thread and ends the process when the guest powers off.

const std = @import("std");
const c = @import("krun");
const build_options = @import("build_options");
const silo = if (build_options.silo) @import("silo.zig") else struct {};

extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*u32) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn clock_gettime_nsec_np(clock: c_int) u64;
extern "c" fn exit(code: c_int) noreturn;
extern "c" fn signal(sig: c_int, handler: usize) usize;

const AF_UNIX = 1;
const SOCK_STREAM = 1;
const O_WRONLY = 0x1;
const O_CREAT = 0x200;
const O_TRUNC = 0x400;
const O_APPEND = 0x8;
const CLOCK_MONOTONIC_RAW = 4;

const SockAddrUn = extern struct {
    len: u8 = @sizeOf(SockAddrUn),
    family: u8 = AF_UNIX,
    path: [104]u8 = @splat(0),
};

const Balloon = enum { off, default, replace };

const VsockPort = struct { port: u32, path: [:0]const u8 };

pub const Opts = struct {
    kernel: ?[:0]const u8 = null,
    initrd: ?[:0]const u8 = null,
    cmdline: [:0]const u8 = "root=LABEL=cloudimg-rootfs ro console=hvc0",
    disk: ?[:0]const u8 = null,
    seed: ?[:0]const u8 = null,
    cpus: u8 = 4,
    mem: u32 = 4096,
    ports: [16]VsockPort = undefined,
    nports: usize = 0,
    net_sock: ?[:0]const u8 = null,
    net_fd: ?c_int = null,
    mac: [6]u8 = .{ 0x5a, 0x94, 0xef, 0xe4, 0x0c, 0x01 },
    balloon: Balloon = .replace,
    sync: u32 = c.KRUN_SYNC_MODE_FULL,
    ctl_sock: ?[:0]const u8 = null,
    console: ?[:0]const u8 = null,
    log_level: u32 = c.KRUN_LOG_LEVEL_WARN,
    ring_bytes: u64 = 0,
    write_hook: bool = false,
    net_gvproxy: ?[:0]const u8 = null,
    net_gvproxy_log: [:0]const u8 = "gvproxy.log",
    net_gvproxy_args: [:0]const u8 = "-mtu 65520 -ssh-port -1 -tcp-time-wait 1s -sealed",
    ignore_sigpipe: bool = false,
};

var t0: u64 = 0;

/// Writes one line to stderr, prefixed with the milliseconds since the helper started.
pub fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const ms = @as(f64, @floatFromInt(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0)) / 1e6;
    const line = std.fmt.bufPrint(&buf, "soak-helper +{d:.1}ms: " ++ fmt ++ "\n", .{ms} ++ args) catch return;
    _ = write(2, line.ptr, line.len);
}

pub fn die(comptime fmt: []const u8, args: anytype) noreturn {
    say(fmt, args);
    exit(2);
}

pub fn str(s: []const u8) c.KrunStr {
    return .{ .data = s.ptr, .len = s.len };
}

/// libkrun's errors are written through a PushStr callback, the C header's KRUN_TEMP_OBJ.
fn pushToStderr(_: ?*anyopaque, s: c.KrunStr) callconv(.c) bool {
    if (s.len > 0) _ = write(2, @ptrCast(s.data), s.len);
    return true;
}

const stderr_vtable = c.KrunPushStrVtable{
    ._num_slots = 1,
    ._reserved1 = 0,
    ._reserved2 = 0,
    .drop = null,
    .push = pushToStderr,
};

/// Ends the process with libkrun's message when `err` is set.
pub fn check(what: []const u8, err: c.KrunError) void {
    if (err == null) return;
    say("{s} failed: code {d}, result {s}", .{ what, c.krun_error_code(err), std.mem.span(c.krun_result_name_cstr(c.krun_error_result(err))) });
    var writer = c.KrunVtableHandle{ .type_tag = c.KRUN_PUSH_STR_TYPE_TAG, .metadata = 0, .vtable_ptr = &stderr_vtable, .user_data = null };
    c.krun_error_message(err, @ptrCast(&writer));
    _ = write(2, "\n", 1);
    exit(1);
}

fn need(v: ?[:0]const u8, name: []const u8) [:0]const u8 {
    return v orelse die("{s} is required", .{name});
}

fn parseMac(s: []const u8) [6]u8 {
    var mac: [6]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, ':');
    for (&mac) |*b| {
        const part = it.next() orelse die("bad --mac {s}", .{s});
        b.* = std.fmt.parseInt(u8, part, 16) catch die("bad --mac {s}", .{s});
    }
    return mac;
}

fn parse(it: *std.process.Args.Iterator) Opts {
    var o = Opts{};
    _ = it.skip();
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--write-hook")) {
            o.write_hook = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--ignore-sigpipe")) {
            o.ignore_sigpipe = true;
            continue;
        }
        const v = it.next() orelse die("{s} needs a value", .{a});
        if (std.mem.eql(u8, a, "--kernel")) {
            o.kernel = v;
        } else if (std.mem.eql(u8, a, "--initrd")) {
            o.initrd = v;
        } else if (std.mem.eql(u8, a, "--cmdline")) {
            o.cmdline = v;
        } else if (std.mem.eql(u8, a, "--disk")) {
            o.disk = v;
        } else if (std.mem.eql(u8, a, "--seed")) {
            o.seed = v;
        } else if (std.mem.eql(u8, a, "--cpus")) {
            o.cpus = std.fmt.parseInt(u8, v, 10) catch die("bad --cpus", .{});
        } else if (std.mem.eql(u8, a, "--mem")) {
            o.mem = std.fmt.parseInt(u32, v, 10) catch die("bad --mem", .{});
        } else if (std.mem.eql(u8, a, "--vsock-port") or std.mem.eql(u8, a, "--ssh-sock")) {
            if (o.nports == o.ports.len) die("too many vsock ports", .{});
            if (std.mem.eql(u8, a, "--ssh-sock")) {
                o.ports[o.nports] = .{ .port = 22, .path = v };
            } else {
                const colon = std.mem.indexOfScalar(u8, v, ':') orelse die("bad --vsock-port {s}", .{v});
                o.ports[o.nports] = .{
                    .port = std.fmt.parseInt(u32, v[0..colon], 10) catch die("bad --vsock-port {s}", .{v}),
                    .path = v[colon + 1 ..],
                };
            }
            o.nports += 1;
        } else if (std.mem.eql(u8, a, "--net-sock")) {
            o.net_sock = v;
        } else if (std.mem.eql(u8, a, "--net-fd")) {
            o.net_fd = std.fmt.parseInt(c_int, v, 10) catch die("bad --net-fd", .{});
        } else if (std.mem.eql(u8, a, "--mac")) {
            o.mac = parseMac(v);
        } else if (std.mem.eql(u8, a, "--balloon")) {
            o.balloon = std.meta.stringToEnum(Balloon, v) orelse die("bad --balloon {s}", .{v});
        } else if (std.mem.eql(u8, a, "--sync")) {
            o.sync = if (std.mem.eql(u8, v, "none")) c.KRUN_SYNC_MODE_NONE else if (std.mem.eql(u8, v, "relaxed")) c.KRUN_SYNC_MODE_RELAXED else if (std.mem.eql(u8, v, "full")) c.KRUN_SYNC_MODE_FULL else die("bad --sync {s}", .{v});
        } else if (std.mem.eql(u8, a, "--ctl-sock")) {
            o.ctl_sock = v;
        } else if (std.mem.eql(u8, a, "--console")) {
            o.console = v;
        } else if (std.mem.eql(u8, a, "--log-level")) {
            o.log_level = std.fmt.parseInt(u32, v, 10) catch die("bad --log-level", .{});
        } else if (std.mem.eql(u8, a, "--net-gvproxy")) {
            o.net_gvproxy = v;
        } else if (std.mem.eql(u8, a, "--net-gvproxy-log")) {
            o.net_gvproxy_log = v;
        } else if (std.mem.eql(u8, a, "--net-gvproxy-args")) {
            o.net_gvproxy_args = v;
        } else if (std.mem.eql(u8, a, "--ring-bytes")) {
            o.ring_bytes = std.fmt.parseInt(u64, v, 10) catch die("bad --ring-bytes", .{});
        } else die("unknown argument {s}", .{a});
    }
    return o;
}

/// Serves the control socket: one command per connection, answered with one line.
fn control(fd: c_int, handle: c.KrunVmmHandle) void {
    while (true) {
        const conn = accept(fd, null, null);
        if (conn < 0) continue;
        defer _ = close(conn);
        var buf: [256]u8 = undefined;
        var n: usize = 0;
        while (n < buf.len) {
            const r = read(conn, buf[n..].ptr, buf.len - n);
            if (r <= 0) break;
            n += @intCast(r);
            if (std.mem.indexOfScalar(u8, buf[0..n], '\n') != null) break;
        }
        const cmd = std.mem.trim(u8, buf[0..n], " \r\n");
        var out: [512]u8 = undefined;
        const line: []const u8 = blk: {
            var err: c.KrunError = null;
            defer if (err != null) c.krun_error_destroy(err);
            const res: c.KrunResult = if (std.mem.eql(u8, cmd, "shutdown"))
                c.krun_vmm_handle_shutdown(handle, &err)
            else if (std.mem.eql(u8, cmd, "pause"))
                c.krun_vmm_handle_pause(handle, &err)
            else if (std.mem.eql(u8, cmd, "resume"))
                c.krun_vmm_handle_resume(handle, &err)
            else if (std.mem.eql(u8, cmd, "ping"))
                c.KRUN_RESULT_SUCCESS
            else if (build_options.silo)
                break :blk silo.command(cmd, handle, &out)
            else
                break :blk "unknown\n";
            say("control: {s} -> {s}", .{ cmd, std.mem.span(c.krun_result_name_cstr(res)) });
            break :blk std.fmt.bufPrint(&out, "{s}\n", .{if (res == c.KRUN_RESULT_SUCCESS) "ok" else std.mem.span(c.krun_result_name_cstr(res))}) catch "?\n";
        };
        _ = write(conn, line.ptr, line.len);
    }
}

fn listenUnix(path: [:0]const u8) c_int {
    var addr = SockAddrUn{};
    if (path.len >= addr.path.len) die("socket path too long: {s}", .{path});
    @memcpy(addr.path[0..path.len], path);
    _ = unlink(path.ptr);
    const fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 or bind(fd, &addr, @sizeOf(SockAddrUn)) != 0 or listen(fd, 8) != 0) die("cannot listen on {s}", .{path});
    return fd;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    var it = init.args.iterate();
    const o = parse(&it);
    var err: c.KrunError = null;
    // A Zig program keeps SIGPIPE's default action, which ends the process; stock libkrun writes
    // to the Mac side of a vsock connection without SO_NOSIGPIPE (see libkrun-patches/).
    if (o.ignore_sigpipe) _ = signal(13, 1);

    check("krun_init_log", blk: {
        _ = c.krun_init_log(2, o.log_level, c.KRUN_LOG_STYLE_NEVER, 0, &err);
        break :blk err;
    });

    const devices = c.krun_mmio_device_manager_new();

    // Console: hvc0, no input. With no terminal among the fds, libkrun's default console writes
    // hvc0 to its own log (stderr, as `init_or_kernel` lines), not to console_fd.
    const console_fd: c_int = if (o.console) |p| open(p.ptr, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, @as(c_uint, 0o644)) else 2;
    if (console_fd < 0) die("cannot open --console", .{});
    const cb = c.krun_console_device_builder();
    _ = c.krun_console_builder_add_default_console(cb, -1, console_fd, console_fd, &err);
    check("krun_console_builder_add_default_console", err);
    const console = c.krun_console_builder_build(cb, &err);
    check("krun_console_builder_build", err);
    c.krun_mmio_device_manager_add(devices, console);

    // The root disk, read-write, with the given sync mode.
    const root = c.krun_block_device_new(str("root"), str(need(o.disk, "--disk")), c.KRUN_DISK_FORMAT_RAW, &err);
    check("krun_block_device_new root", err);
    c.krun_block_device_set_sync_mode(root, o.sync);
    if (build_options.silo and o.write_hook) silo.addWriteHook(root);
    c.krun_mmio_device_manager_add(devices, root);

    if (o.seed) |seed| {
        const s = c.krun_block_device_new(str("seed"), str(seed), c.KRUN_DISK_FORMAT_RAW, &err);
        check("krun_block_device_new seed", err);
        c.krun_block_device_set_read_only(s, true);
        c.krun_mmio_device_manager_add(devices, s);
    }

    // vsock without TSI; each guest port to a Unix socket this process listens on.
    const vsock = c.krun_vsock_device_new(3, 0, &err);
    check("krun_vsock_device_new", err);
    for (o.ports[0..o.nports]) |p| c.krun_vsock_device_add_unix_port(vsock, p.port, str(p.path), true);
    c.krun_mmio_device_manager_add(devices, vsock);

    // The features of libkrun's examples: CSUM, GUEST_CSUM, GUEST_TSO4, GUEST_UFO, HOST_TSO4, HOST_UFO.
    const features: u32 = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14);
    if (o.net_sock) |p| {
        const net = c.krun_net_device_new_unixgram_path(str("net0"), str(p), .{ .data = &o.mac, .len = 6 }, features, c.KRUN_NET_FLAGS_VFKIT, &err);
        check("krun_net_device_new_unixgram_path", err);
        c.krun_mmio_device_manager_add(devices, net);
    } else if (build_options.silo and o.net_gvproxy != null) {
        // A socketpair this process keeps one end of; gvproxy gets the other (fd://3) and can
        // be killed and started again on it. libkrun sizes its end (libkrun-patches/0010).
        const fd = silo.netSocketpair(o.net_gvproxy.?, o.net_gvproxy_log, o.net_gvproxy_args);
        const net = c.krun_net_device_new_unixgram_fd(str("net0"), fd, .{ .data = &o.mac, .len = 6 }, features, 0, &err);
        check("krun_net_device_new_unixgram_fd", err);
        c.krun_mmio_device_manager_add(devices, net);
    } else if (o.net_fd) |fd| {
        // A datagram socketpair end the caller sized; libkrun does not size a socket it is handed.
        const net = c.krun_net_device_new_unixgram_fd(str("net0"), fd, .{ .data = &o.mac, .len = 6 }, features, 0, &err);
        check("krun_net_device_new_unixgram_fd", err);
        c.krun_mmio_device_manager_add(devices, net);
    }

    if (o.balloon != .off) {
        const balloon = c.krun_balloon_device_new(&err);
        check("krun_balloon_device_new", err);
        c.krun_balloon_device_set_free_page_reporting_mode(balloon, switch (o.balloon) {
            .replace => c.KRUN_FREE_PAGE_REPORTING_MODE_REPLACE,
            else => c.KRUN_FREE_PAGE_REPORTING_MODE_DEFAULT,
        });
        c.krun_mmio_device_manager_add(devices, balloon);
    }

    const rng = c.krun_rng_device_new(&err);
    check("krun_rng_device_new", err);
    c.krun_mmio_device_manager_add(devices, rng);

    const payload = c.krun_payload_load_external(str(need(o.kernel, "--kernel")), c.KRUN_KERNEL_FORMAT_RAW, str(o.initrd orelse ""), str(o.cmdline), &err);
    check("krun_payload_load_external", err);

    var builder = c.krun_vmm_builder_new();
    _ = c.krun_vmm_builder_vcpus(&builder, o.cpus, &err);
    check("krun_vmm_builder_vcpus", err);
    _ = c.krun_vmm_builder_ram_mib(&builder, o.mem, &err);
    check("krun_vmm_builder_ram_mib", err);
    c.krun_vmm_builder_payload(&builder, payload);
    c.krun_vmm_builder_devices(&builder, devices);
    c.krun_vmm_builder_shutdown_support(&builder, true);
    if (build_options.silo and o.ring_bytes > 0) silo.addRing(&builder, o.ring_bytes);
    const vmm = c.krun_vmm_builder_build(&builder, &err);
    check("krun_vmm_builder_build", err);
    const handle = c.krun_vmm_handle(vmm, &err);
    check("krun_vmm_handle", err);
    if (build_options.silo) silo.afterBuild(vmm, o);

    if (o.ctl_sock) |p| {
        const fd = listenUnix(p);
        const th = std.Thread.spawn(.{}, control, .{ fd, handle }) catch die("cannot start the control thread", .{});
        th.detach();
    }
    say("built: {d} vcpus, {d} MiB, balloon {t}, sync {d}, vsock ports {d}, net {s}, seed {}", .{ o.cpus, o.mem, o.balloon, o.sync, o.nports, if (o.net_sock != null) "path" else if (o.net_fd != null) "fd" else "none", o.seed != null });
    c.krun_vmm_run(vmm);
    say("krun_vmm_run returned", .{});
    return 0;
}
