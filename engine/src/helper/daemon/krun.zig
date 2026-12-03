//! The helper's binding to libkrun (`computers-linux-main-on-a-mac`, Cluster A `SiloHelper`), the
//! virtual machine monitor of a Linux computer on a Mac, built with Silo's patches 0001 to 0023
//! (`vm/libkrun/`).
//!
//! libkrun is opened at run time with `dlopen` and every symbol the helper calls is resolved at
//! once (`Lib.open`), so the engine builds and its tests run on a machine with no libkrun. A test
//! hands `Lib.fromTable` a table of its own functions instead.
//!
//! The C types are those of `include/libkrun.h` as the patched tree generates it. Every handle
//! is a `void *`. Who owns a handle after a call, as libkrun's generated C interface does it:
//!
//! - a device given to `krun_mmio_device_manager_add`, a payload given to
//!   `krun_vmm_builder_payload` and a device manager given to `krun_vmm_builder_devices` belong
//!   to what they were given to;
//! - `krun_console_builder_build` and `krun_vmm_builder_build` consume their builder, built or
//!   not;
//! - a builder step that fails (`krun_vmm_builder_vcpus`, `krun_vmm_builder_ram_mib`) consumes
//!   the builder and writes null into the caller's slot;
//! - `krun_net_device_new_unixgram_fd` keeps its descriptor as a bare number, closed by
//!   nothing until the network worker starts once the machine runs: for a machine that never
//!   runs, `Vm.build` and `Vm.deinit` close it;
//! - `krun_vmm_run` consumes the machine; the handle from `krun_vmm_handle` is the caller's;
//! - an error written to `err_out` is the caller's, freed with `krun_error_destroy`.
//!
//! `Vm.build` frees every handle it made when a later step fails, and every error it is given.

const std = @import("std");
const builtin = @import("builtin");
const ring_drain = @import("ring_drain.zig");

// The C interface: `include/libkrun.h`.

/// Every handle of `libkrun.h`: `typedef void* Krun...`.
pub const KrunHandle = ?*anyopaque;
pub const KrunError = KrunHandle;
pub const KrunPushStr = KrunHandle;
pub const KrunAttachDevice = KrunHandle;
pub const KrunMmioDeviceManager = KrunHandle;
pub const KrunConsoleBuilder = KrunHandle;
pub const KrunConsoleDevice = KrunHandle;
pub const KrunBlockDevice = KrunHandle;
pub const KrunNetDevice = KrunHandle;
pub const KrunVsockDevice = KrunHandle;
pub const KrunBalloonDevice = KrunHandle;
pub const KrunRngDevice = KrunHandle;
pub const KrunPayload = KrunHandle;
pub const KrunVmmBuilder = KrunHandle;
pub const KrunVmm = KrunHandle;
pub const KrunVmmHandle = KrunHandle;

/// `(type tag << 32) | code`, 0 on success.
pub const KrunResult = u64;
pub const result_success: KrunResult = 0;

/// `KrunStr`: UTF-8, not terminated.
pub const KrunStr = extern struct {
    data: ?[*]const u8,
    len: usize,
};

/// `KrunBytes`.
pub const KrunBytes = extern struct {
    data: ?[*]const u8,
    len: usize,
};

/// `KrunVtableHandle`: a temporary object for a borrowed parameter, `KRUN_TEMP_OBJ`.
pub const KrunVtableHandle = extern struct {
    type_tag: u32,
    metadata: u32,
    vtable_ptr: ?*const anyopaque,
    user_data: ?*const anyopaque,
};

/// `KrunPushStrVtable`: where `krun_error_message` writes an error's text.
pub const KrunPushStrVtable = extern struct {
    num_slots: u16,
    reserved1: u16,
    reserved2: u32,
    drop: ?*const fn (self_data: ?*anyopaque) callconv(.c) void,
    push: ?*const fn (self_data: ?*anyopaque, s: KrunStr) callconv(.c) bool,
};

pub const push_str_type_tag: u32 = 16777228;

pub const kernel_format_raw: u32 = 1;
pub const disk_format_raw: u32 = 0;

pub const sync_mode_none: u32 = 0;
pub const sync_mode_relaxed: u32 = 1;
pub const sync_mode_full: u32 = 2;

pub const free_page_reporting_default: u32 = 0;
pub const free_page_reporting_replace: u32 = 1;

pub const log_level_off: u32 = 0;
pub const log_level_error: u32 = 1;
pub const log_level_warn: u32 = 2;
pub const log_level_info: u32 = 3;
pub const log_level_debug: u32 = 4;
pub const log_level_trace: u32 = 5;

pub const log_style_auto: u32 = 0;
pub const log_style_always: u32 = 1;
pub const log_style_never: u32 = 2;

pub const log_options_no_env: u32 = 1;

/// Only `krun_net_device_new_unixgram_path` reads it (the vfkit handshake); a socket handed
/// over by descriptor is already connected, and libkrun ignores the flag there.
pub const net_flags_vfkit: u32 = 1;

const vmm_error_tag: u64 = 16777217 << 32;
pub const error_vmm_invalid_param: KrunResult = vmm_error_tag | 1;
pub const error_vmm_missing_config: KrunResult = vmm_error_tag | 2;
pub const error_vmm_out_of_range: KrunResult = vmm_error_tag | 3;
pub const error_vmm_file_not_found: KrunResult = vmm_error_tag | 4;
pub const error_vmm_resource_alloc: KrunResult = vmm_error_tag | 5;
pub const error_vmm_bad_fd: KrunResult = vmm_error_tag | 6;
pub const error_vmm_feature_disabled: KrunResult = vmm_error_tag | 7;
pub const error_vmm_boot_error: KrunResult = vmm_error_tag | 8;
pub const error_vmm_internal: KrunResult = vmm_error_tag | 9;

/// The virtio-net features Silo offers: CSUM, GUEST_CSUM, GUEST_TSO4, GUEST_UFO, HOST_TSO4 and
/// HOST_UFO, those of libkrun's examples.
pub const silo_net_features: u32 = (1 << 0) | (1 << 1) | (1 << 7) | (1 << 10) | (1 << 11) | (1 << 14);

/// The kernel's command line: the root disk is the first, the console hvc0, and `lockdown`
/// keeps root in the guest out of the running kernel.
pub const default_cmdline = "root=/dev/vda rw rootfstype=ext4 rootwait console=hvc0 lockdown=integrity";

/// `int32_t (*)(const void *user, uint32_t kind, uint64_t offset, uint64_t len)` (patches 0002,
/// 0003, 0008).
pub const CWriteHook = fn (user: ?*const anyopaque, kind: u32, offset: u64, len: u64) callconv(.c) i32;
/// `void (*)(const void *user, uint64_t offset, const uint8_t *data, uint64_t len)` (patches
/// 0003, 0016).
pub const CWrittenHook = fn (user: ?*const anyopaque, offset: u64, data: ?[*]const u8, len: u64) callconv(.c) void;

/// Every symbol the helper calls, by its C name, with its type from `libkrun.h`.
pub const Syms = struct {
    krun_init_log: *const fn (target: c_int, level: u32, style: u32, options: u32, err_out: *KrunError) callconv(.c) KrunResult,
    krun_result_name_cstr: *const fn (r: KrunResult) callconv(.c) ?[*:0]const u8,

    krun_error_code: *const fn (handle: KrunError) callconv(.c) u32,
    krun_error_result: *const fn (handle: KrunError) callconv(.c) u64,
    krun_error_message: *const fn (handle: KrunError, writer: KrunPushStr) callconv(.c) void,
    krun_error_destroy: *const fn (handle: KrunError) callconv(.c) void,

    krun_mmio_device_manager_new: *const fn () callconv(.c) KrunMmioDeviceManager,
    krun_mmio_device_manager_add: *const fn (handle: KrunMmioDeviceManager, device: KrunAttachDevice) callconv(.c) void,
    krun_mmio_device_manager_destroy: *const fn (handle: KrunMmioDeviceManager) callconv(.c) void,

    krun_console_device_builder: *const fn () callconv(.c) KrunConsoleBuilder,
    krun_console_builder_add_default_console: *const fn (handle: KrunConsoleBuilder, stdin: c_int, stdout: c_int, stderr: c_int, err_out: *KrunError) callconv(.c) KrunResult,
    krun_console_builder_build: *const fn (handle: KrunConsoleBuilder, err_out: *KrunError) callconv(.c) KrunConsoleDevice,
    krun_console_builder_destroy: *const fn (handle: KrunConsoleBuilder) callconv(.c) void,
    krun_console_device_destroy: *const fn (handle: KrunConsoleDevice) callconv(.c) void,

    krun_block_device_new: *const fn (id: KrunStr, disk_image_path: KrunStr, format: u32, err_out: *KrunError) callconv(.c) KrunBlockDevice,
    krun_block_device_set_read_only: *const fn (handle: KrunBlockDevice, read_only: bool) callconv(.c) void,
    krun_block_device_set_sync_mode: *const fn (handle: KrunBlockDevice, sync_mode: u32) callconv(.c) void,
    krun_block_device_set_write_hook: *const fn (handle: KrunBlockDevice, hook: ?*const anyopaque, user: ?*const anyopaque, err_out: *KrunError) callconv(.c) KrunResult,
    krun_block_device_set_written_hook: *const fn (handle: KrunBlockDevice, written: ?*const anyopaque, err_out: *KrunError) callconv(.c) KrunResult,
    krun_block_device_set_done_hook: *const fn (handle: KrunBlockDevice, done: ?*const anyopaque, err_out: *KrunError) callconv(.c) KrunResult,
    krun_block_device_destroy: *const fn (handle: KrunBlockDevice) callconv(.c) void,

    krun_net_device_new_unixgram_fd: *const fn (id: KrunStr, fd: c_int, mac: KrunBytes, features: u32, flags: u32, err_out: *KrunError) callconv(.c) KrunNetDevice,
    krun_net_device_destroy: *const fn (handle: KrunNetDevice) callconv(.c) void,

    krun_vsock_device_new: *const fn (cid: u64, tsi_features: u32, err_out: *KrunError) callconv(.c) KrunVsockDevice,
    krun_vsock_device_add_unix_port: *const fn (handle: KrunVsockDevice, port: u32, path: KrunStr, listen: bool) callconv(.c) void,
    krun_vsock_device_destroy: *const fn (handle: KrunVsockDevice) callconv(.c) void,

    krun_balloon_device_new: *const fn (err_out: *KrunError) callconv(.c) KrunBalloonDevice,
    krun_balloon_device_set_free_page_reporting_mode: *const fn (handle: KrunBalloonDevice, mode: u32) callconv(.c) void,
    krun_balloon_device_destroy: *const fn (handle: KrunBalloonDevice) callconv(.c) void,

    krun_rng_device_new: *const fn (err_out: *KrunError) callconv(.c) KrunRngDevice,
    krun_rng_device_destroy: *const fn (handle: KrunRngDevice) callconv(.c) void,

    krun_payload_load_external: *const fn (kernel_path: KrunStr, format: u32, initrd_path: KrunStr, cmdline: KrunStr, err_out: *KrunError) callconv(.c) KrunPayload,
    krun_payload_destroy: *const fn (handle: KrunPayload) callconv(.c) void,

    krun_vmm_builder_new: *const fn () callconv(.c) KrunVmmBuilder,
    krun_vmm_builder_vcpus: *const fn (handle: *KrunVmmBuilder, count: u8, err_out: *KrunError) callconv(.c) KrunResult,
    krun_vmm_builder_ram_mib: *const fn (handle: *KrunVmmBuilder, mib: u32, err_out: *KrunError) callconv(.c) KrunResult,
    krun_vmm_builder_payload: *const fn (handle: *KrunVmmBuilder, payload: KrunPayload) callconv(.c) void,
    krun_vmm_builder_devices: *const fn (handle: *KrunVmmBuilder, devices: KrunMmioDeviceManager) callconv(.c) void,
    krun_vmm_builder_shutdown_support: *const fn (handle: *KrunVmmBuilder, enabled: bool) callconv(.c) void,
    krun_vmm_builder_silo_ring: *const fn (handle: *KrunVmmBuilder, bytes: usize) callconv(.c) void,
    krun_vmm_builder_build: *const fn (handle: *KrunVmmBuilder, err_out: *KrunError) callconv(.c) KrunVmm,
    krun_vmm_builder_destroy: *const fn (handle: KrunVmmBuilder) callconv(.c) void,

    krun_vmm_handle: *const fn (handle: KrunVmm, err_out: *KrunError) callconv(.c) KrunVmmHandle,
    krun_vmm_silo_ring_address: *const fn (handle: KrunVmm) callconv(.c) u64,
    krun_vmm_silo_ring_size: *const fn (handle: KrunVmm) callconv(.c) u64,
    krun_vmm_run: *const fn (handle: KrunVmm) callconv(.c) void,
    krun_vmm_destroy: *const fn (handle: KrunVmm) callconv(.c) void,

    krun_vmm_handle_pause_wait: *const fn (handle: KrunVmmHandle, timeout_ms: u32, err_out: *KrunError) callconv(.c) KrunResult,
    krun_vmm_handle_resume_wait: *const fn (handle: KrunVmmHandle, timeout_ms: u32, err_out: *KrunError) callconv(.c) KrunResult,
    krun_vmm_handle_shutdown: *const fn (handle: KrunVmmHandle, err_out: *KrunError) callconv(.c) KrunResult,
    krun_vmm_handle_destroy: *const fn (handle: KrunVmmHandle) callconv(.c) void,
};

// What a failed call said.

/// The failed call and what libkrun said of it. The message is kept in part: its first
/// `head_max` bytes and its last `tail_max`, where the patches put what a waited pause or
/// resume left the machine in.
pub const Diag = struct {
    /// The C function that failed, or the symbol `Lib.open` did not find.
    step: []const u8 = "",
    result: KrunResult = result_success,
    code: u32 = 0,
    head: [head_max]u8 = undefined,
    head_len: usize = 0,
    tail: [tail_max]u8 = undefined,
    tail_len: usize = 0,

    pub const head_max = 512;
    pub const tail_max = 128;

    pub fn message(d: *const Diag) []const u8 {
        return d.head[0..d.head_len];
    }

    /// Whether the message holds `phrase`, at its start or its end.
    pub fn says(d: *const Diag, phrase: []const u8) bool {
        return std.mem.indexOf(u8, d.head[0..d.head_len], phrase) != null or
            std.mem.indexOf(u8, d.tail[0..d.tail_len], phrase) != null;
    }

    fn push(d: *Diag, s: []const u8) void {
        const n = @min(d.head.len - d.head_len, s.len);
        @memcpy(d.head[d.head_len..][0..n], s[0..n]);
        d.head_len += n;
        if (s.len >= d.tail.len) {
            @memcpy(&d.tail, s[s.len - d.tail.len ..]);
            d.tail_len = d.tail.len;
            return;
        }
        const keep = @min(d.tail_len, d.tail.len - s.len);
        std.mem.copyForwards(u8, d.tail[0..keep], d.tail[d.tail_len - keep .. d.tail_len]);
        @memcpy(d.tail[keep..][0..s.len], s);
        d.tail_len = keep + s.len;
    }
};

fn pushToDiag(self_data: ?*anyopaque, s: KrunStr) callconv(.c) bool {
    const raw = self_data orelse return false;
    const d: *Diag = @ptrCast(@alignCast(raw));
    const data = s.data orelse return true;
    d.push(data[0..s.len]);
    return true;
}

const diag_vtable: KrunPushStrVtable = .{
    .num_slots = 1,
    .reserved1 = 0,
    .reserved2 = 0,
    .drop = null,
    .push = pushToDiag,
};

pub const CallError = error{Krun};
pub const OpenError = error{ OpenFailed, MissingSymbol };
pub const CloseError = error{StillInUse};
pub const RetainError = error{LibClosed};

fn str(s: []const u8) KrunStr {
    return .{ .data = s.ptr, .len = s.len };
}

/// A string libkrun reads as absent when empty: a null `data`. An empty string with a pointer is
/// a path of its own, `""`, which libkrun tries to open (the initrd: "can't read initramfs
/// metadata").
fn optStr(s: []const u8) KrunStr {
    if (s.len == 0) return .{ .data = null, .len = 0 };
    return str(s);
}

// The library.

pub const Lib = struct {
    /// The `dlopen` handle; null for a table a test made.
    dl: ?*anyopaque,
    syms: Syms,
    /// Builds under way, and machines and handles not yet freed: each runs, or may run,
    /// libkrun's code. `closed_bit` set once the library is closed, in the same word, so a
    /// close and a build never both pass.
    refs: std.atomic.Value(usize) = .init(0),

    const closed_bit: usize = 1 << (@bitSizeOf(usize) - 1);

    /// Opens libkrun at `path` (an explicit path, or `@executable_path/../Frameworks/libkrun.dylib`)
    /// and resolves every symbol of `Syms`. A missing symbol closes the library again and is
    /// named in `diag.step`.
    pub fn open(path: [*:0]const u8, diag: ?*Diag) OpenError!Lib {
        var mode: std.c.RTLD = .{ .NOW = true };
        if (@hasField(std.c.RTLD, "LOCAL")) mode.LOCAL = true;
        const dl = std.c.dlopen(path, mode) orelse return error.OpenFailed;
        var syms: Syms = undefined;
        inline for (@typeInfo(Syms).@"struct".field_names) |name| {
            const p = std.c.dlsym(dl, name) orelse {
                _ = std.c.dlclose(dl);
                if (diag) |d| d.* = .{ .step = name };
                return error.MissingSymbol;
            };
            @field(syms, name) = @ptrCast(@alignCast(p));
        }
        return .{ .dl = dl, .syms = syms };
    }

    /// A library made of the functions of `syms`, which tests write.
    pub fn fromTable(syms: Syms) Lib {
        return .{ .dl = null, .syms = syms };
    }

    /// Closes the library, refused while a machine or a handle it made is not freed: their
    /// threads and calls run libkrun's code.
    /// A library closed already stays closed.
    pub fn close(lib: *Lib) CloseError!void {
        if (lib.refs.cmpxchgStrong(0, closed_bit, .acq_rel, .acquire)) |now| {
            if (now & closed_bit != 0) return;
            return error.StillInUse;
        }
        if (lib.dl) |dl| _ = std.c.dlclose(dl);
        lib.dl = null;
    }

    fn retain(lib: *Lib) RetainError!void {
        var now = lib.refs.load(.acquire);
        while (true) {
            if (now & closed_bit != 0) return error.LibClosed;
            now = lib.refs.cmpxchgWeak(now, now + 1, .acq_rel, .acquire) orelse return;
        }
    }

    fn release(lib: *Lib) void {
        _ = lib.refs.fetchSub(1, .acq_rel);
    }

    /// Sends libkrun's log to descriptor `fd` at `level`, uncoloured, ignoring `RUST_LOG`.
    pub fn initLog(lib: *const Lib, fd: c_int, level: u32, diag: ?*Diag) CallError!void {
        var err: KrunError = null;
        const r = lib.syms.krun_init_log(fd, level, log_style_never, log_options_no_env, &err);
        try lib.check(r, &err, "krun_init_log", diag);
    }

    /// Records a failure, if the call failed, in `diag` and frees its error.
    fn check(lib: *const Lib, r: KrunResult, err: *KrunError, step: []const u8, diag: ?*Diag) CallError!void {
        if (r == result_success and err.* == null) return;
        lib.record(r, err, step, diag);
        return error.Krun;
    }

    /// Checks a call that returns a handle: null is a failure. An error beside a handle is freed.
    fn checkHandle(lib: *const Lib, h: KrunHandle, err: *KrunError, step: []const u8, diag: ?*Diag) CallError!*anyopaque {
        if (h) |handle| {
            if (err.* != null) lib.record(result_success, err, step, null);
            return handle;
        }
        lib.record(error_vmm_internal, err, step, diag);
        return error.Krun;
    }

    fn record(lib: *const Lib, r: KrunResult, err: *KrunError, step: []const u8, diag: ?*Diag) void {
        var local: Diag = .{};
        const d = diag orelse &local;
        d.* = .{ .step = step, .result = r };
        if (err.*) |e| {
            d.result = lib.syms.krun_error_result(e);
            d.code = lib.syms.krun_error_code(e);
            var writer: KrunVtableHandle = .{
                .type_tag = push_str_type_tag,
                .metadata = 0,
                .vtable_ptr = &diag_vtable,
                .user_data = d,
            };
            lib.syms.krun_error_message(e, &writer);
            lib.syms.krun_error_destroy(e);
            err.* = null;
        }
    }
};

// The block device's write hook.

/// The kind of a change to a disk, as the write hook is told it (patch 0003).
pub const WriteKind = enum(u32) { write = 0, write_zeroes = 1, discard = 2 };

/// What the write hook answers before a change.
pub const HookVerdict = enum {
    /// The change lands.
    proceed,
    /// The change lands, and `written` is called with its bytes (a write only).
    capture,
    /// A discard completes and leaves the disk as it is (patch 0008).
    drop_discard,
    /// The request fails with an I/O error and the disk is unchanged.
    fail,
};

/// The return codes of `CWriteHook`.
const hook_proceed: i32 = 0;
const hook_capture: i32 = 1;
const hook_drop_discard: i32 = 2;
const hook_io_error: i32 = -1;

/// A disk's write hook. Both functions run on the disk's worker thread, one call at a time,
/// and nothing changes the disk while `before` runs: what it reads there is still the old
/// bytes. A `BlockHook` stays valid, at the same address, for as long as the machine runs.
pub const BlockHook = struct {
    ctx: *anyopaque,
    before: *const fn (ctx: *anyopaque, kind: WriteKind, offset: u64, len: u64) HookVerdict,
    /// The bytes of a write `before` answered `capture` to, once they landed, in pieces of at
    /// most 1 MiB (patch 0016). `data` lives only during the call.
    written: ?*const fn (ctx: *anyopaque, offset: u64, data: []const u8) void = null,
    /// Once a change `before` answered `proceed` or `capture` to is done with the disk, landed
    /// (`ok`) or failed, after its last `written` (patch 0024). Never for a change it failed or
    /// whose discard it dropped.
    done: ?*const fn (ctx: *anyopaque, kind: WriteKind, offset: u64, len: u64, ok: bool) void = null,
};

/// The C type of libkrun's done hook (patch 0024).
pub const CDoneHook = fn (user: ?*const anyopaque, kind: u32, offset: u64, len: u64, ok: bool) callconv(.c) void;

/// libkrun's write hook. A kind it does not know, a verdict that does not fit the kind, or a
/// capture with nothing to take the bytes fails the request: the disk is left unchanged.
fn writeTrampoline(user: ?*const anyopaque, kind: u32, offset: u64, len: u64) callconv(.c) i32 {
    const raw = user orelse return hook_io_error;
    const hook: *const BlockHook = @ptrCast(@alignCast(raw));
    const k: WriteKind = switch (kind) {
        0 => .write,
        1 => .write_zeroes,
        2 => .discard,
        else => return hook_io_error,
    };
    return switch (hook.before(hook.ctx, k, offset, len)) {
        .proceed => hook_proceed,
        .capture => switch (k) {
            .write => if (hook.written != null) hook_capture else hook_io_error,
            .write_zeroes, .discard => hook_io_error,
        },
        .drop_discard => switch (k) {
            .discard => hook_drop_discard,
            .write, .write_zeroes => hook_io_error,
        },
        .fail => hook_io_error,
    };
}

/// libkrun's written hook. It cannot fail a request: libkrun only calls it for a write the
/// write hook asked the bytes of, with `data` set.
fn writtenTrampoline(user: ?*const anyopaque, offset: u64, data: ?[*]const u8, len: u64) callconv(.c) void {
    const raw = user orelse return;
    const hook: *const BlockHook = @ptrCast(@alignCast(raw));
    const written = hook.written orelse return;
    const n = std.math.cast(usize, len) orelse return;
    if (n == 0) return written(hook.ctx, offset, &.{});
    const bytes = data orelse return;
    written(hook.ctx, offset, bytes[0..n]);
}

/// libkrun's done hook. A kind the write hook never lets through cannot be done: it is not
/// handed on.
fn doneTrampoline(user: ?*const anyopaque, kind: u32, offset: u64, len: u64, ok: bool) callconv(.c) void {
    const raw = user orelse return;
    const hook: *const BlockHook = @ptrCast(@alignCast(raw));
    const done = hook.done orelse return;
    const k: WriteKind = switch (kind) {
        0 => .write,
        1 => .write_zeroes,
        2 => .discard,
        else => return,
    };
    done(hook.ctx, k, offset, len, ok);
}

comptime {
    const want: *const CDoneHook = &doneTrampoline;
    _ = want;
}

// The machine.

pub const Disk = struct {
    /// libkrun's name for the disk; the guest sees the disks in order, `/dev/vda` first.
    id: []const u8,
    path: []const u8,
    read_only: bool = false,
    sync_mode: u32 = sync_mode_full,
    hook: ?*const BlockHook = null,
};

/// The guest's console, hvc0. libkrun makes port 0 the console port, the one `console=hvc0`
/// names, only through `krun_console_builder_add_default_console`, and gives it a terminal
/// there; a port added by `krun_console_builder_add_inout_port` has none and is never hvc0.
pub const Console = union(enum) {
    /// What the guest writes to hvc0 goes to libkrun's log, escaped and bounded (patch 0018).
    log,
    /// hvc0 is this terminal, the slave end of a pty the helper opened: what the guest writes
    /// reaches it as it is, and the helper reads the master end into its `console`. libkrun
    /// keeps a duplicate and sets the terminal raw when the machine starts. A descriptor that is
    /// not a terminal is refused: libkrun would send hvc0 to its log instead, unseen.
    pty: c_int,
};

pub const Net = struct {
    id: []const u8 = "net0",
    /// One end of a datagram socketpair; gvproxy has the other. `Vm.build` owns it from the
    /// call on: a failed build closes it, a built machine holds it until `run`, where libkrun's
    /// network worker takes it, or `deinit`, which closes it.
    fd: c_int,
    mac: [6]u8,
    features: u32 = silo_net_features,
    flags: u32 = net_flags_vfkit,
};

pub const VsockPort = struct {
    port: u32,
    path: []const u8,
    /// libkrun listens on `path` and connects each connection to the guest's `port`.
    listen: bool = true,
};

pub const Vsock = struct {
    cid: u64 = 3,
    /// TSI off: the guest reaches the Mac only through the ports named here.
    tsi_features: u32 = 0,
    ports: []const VsockPort = &.{},
};

pub const VmConfig = struct {
    vcpus: u8,
    ram_mib: u32,
    /// A raw arm64 `Image`, read straight from its file (patch 0007).
    kernel_path: []const u8,
    /// Empty: no initrd.
    initrd_path: []const u8 = "",
    cmdline: []const u8 = default_cmdline,
    console: ?Console = null,
    /// The root disk first.
    disks: []const Disk,
    /// Made last of the devices: libkrun holds its descriptor as a bare number until the
    /// network worker starts, so `Vm.build` and `Vm.deinit` close it for a machine that never
    /// ran.
    net: ?Net = null,
    vsock: ?Vsock = null,
    /// Free pages given back to the Mac, in the mode named, or no balloon.
    balloon: ?u32 = free_page_reporting_replace,
    rng: bool = true,
    /// The GPIO device `Handle.shutdown` signals the guest through.
    shutdown_support: bool = true,
    /// The shared ring's size (patch 0005); 0 for none.
    ring_bytes: usize = 0,
};

pub const BuildError = error{ Krun, BadConfig, ConsoleNotATty, LibClosed };
pub const HandleError = error{ Krun, AlreadyRun, LibClosed };
pub const RingError = error{ NoRing, Unaligned, TooSmall, TooLarge };
pub const RunError = error{
    AlreadyRun,
    /// `krun_vmm_run` returned: it does only when the event loop failed. The machine is gone.
    EventLoopExited,
};
pub const WaitError = error{
    /// The timeout passed before the machine took the request; it is withdrawn and the machine
    /// is as it was (patch 0022).
    Withdrawn,
    /// A pause a vCPU did not answer in time was undone: the machine runs (patch 0023).
    LeftRunning,
    /// A resume reached some vCPUs late: each runs again as it answers (patch 0023).
    ResumeLate,
    /// This machine cannot pause, or has no shutdown device.
    FeatureDisabled,
    Failed,
};

pub const Vm = struct {
    lib: *Lib,
    /// Null once `run` took it.
    vmm: KrunVmm,
    /// The network descriptor while libkrun holds it as a bare number: until `run`.
    net_fd: ?c_int,
    ring_address: u64,
    ring_size: u64,

    /// Builds the machine `cfg` describes. On a failure, every handle made is freed, every
    /// error libkrun gave is freed, the network descriptor is closed, and `diag` names the
    /// call.
    pub fn build(lib: *Lib, cfg: *const VmConfig, diag: ?*Diag) BuildError!Vm {
        const net_fd: ?c_int = if (cfg.net) |n| n.fd else null;
        // libkrun closes nothing it was handed before the network worker starts, and a machine
        // not built never starts it.
        errdefer if (net_fd) |fd| {
            _ = std.c.close(fd);
        };
        // Before any call into libkrun: the library is not closed under the build.
        try lib.retain();
        errdefer lib.release();
        try validate(cfg);

        const s = &lib.syms;
        var err: KrunError = null;

        var devices: KrunMmioDeviceManager = s.krun_mmio_device_manager_new();
        errdefer if (devices) |h| s.krun_mmio_device_manager_destroy(h);
        const manager = devices orelse {
            lib.record(error_vmm_resource_alloc, &err, "krun_mmio_device_manager_new", diag);
            return error.Krun;
        };

        if (cfg.console) |con| {
            const cb = s.krun_console_device_builder() orelse {
                lib.record(error_vmm_resource_alloc, &err, "krun_console_device_builder", diag);
                return error.Krun;
            };
            const out: c_int = switch (con) {
                .log => -1,
                .pty => |fd| fd,
            };
            const r = s.krun_console_builder_add_default_console(cb, -1, out, -1, &err);
            lib.check(r, &err, "krun_console_builder_add_default_console", diag) catch |e| {
                s.krun_console_builder_destroy(cb);
                return e;
            };
            const console = try lib.checkHandle(s.krun_console_builder_build(cb, &err), &err, "krun_console_builder_build", diag);
            s.krun_mmio_device_manager_add(manager, console);
        }

        for (cfg.disks) |disk| {
            const dev = try lib.checkHandle(s.krun_block_device_new(str(disk.id), str(disk.path), disk_format_raw, &err), &err, "krun_block_device_new", diag);
            errdefer s.krun_block_device_destroy(dev);
            s.krun_block_device_set_read_only(dev, disk.read_only);
            s.krun_block_device_set_sync_mode(dev, disk.sync_mode);
            if (disk.hook) |hook| {
                const r = s.krun_block_device_set_write_hook(dev, &writeTrampoline, hook, &err);
                try lib.check(r, &err, "krun_block_device_set_write_hook", diag);
                if (hook.written != null) {
                    const w = s.krun_block_device_set_written_hook(dev, &writtenTrampoline, &err);
                    try lib.check(w, &err, "krun_block_device_set_written_hook", diag);
                }
                if (hook.done != null) {
                    const d = s.krun_block_device_set_done_hook(dev, &doneTrampoline, &err);
                    try lib.check(d, &err, "krun_block_device_set_done_hook", diag);
                }
            }
            s.krun_mmio_device_manager_add(manager, dev);
        }

        if (cfg.vsock) |v| {
            const dev = try lib.checkHandle(s.krun_vsock_device_new(v.cid, v.tsi_features, &err), &err, "krun_vsock_device_new", diag);
            for (v.ports) |p| s.krun_vsock_device_add_unix_port(dev, p.port, str(p.path), p.listen);
            s.krun_mmio_device_manager_add(manager, dev);
        }

        if (cfg.balloon) |mode| {
            const dev = try lib.checkHandle(s.krun_balloon_device_new(&err), &err, "krun_balloon_device_new", diag);
            s.krun_balloon_device_set_free_page_reporting_mode(dev, mode);
            s.krun_mmio_device_manager_add(manager, dev);
        }

        if (cfg.rng) {
            const dev = try lib.checkHandle(s.krun_rng_device_new(&err), &err, "krun_rng_device_new", diag);
            s.krun_mmio_device_manager_add(manager, dev);
        }

        var payload: KrunPayload = try lib.checkHandle(
            s.krun_payload_load_external(str(cfg.kernel_path), kernel_format_raw, optStr(cfg.initrd_path), str(cfg.cmdline), &err),
            &err,
            "krun_payload_load_external",
            diag,
        );
        errdefer if (payload) |h| s.krun_payload_destroy(h);

        // The network last of the devices: what could fail before it has.
        if (cfg.net) |n| {
            const mac: KrunBytes = .{ .data = &n.mac, .len = n.mac.len };
            const dev = try lib.checkHandle(s.krun_net_device_new_unixgram_fd(str(n.id), n.fd, mac, n.features, n.flags, &err), &err, "krun_net_device_new_unixgram_fd", diag);
            s.krun_mmio_device_manager_add(manager, dev);
        }

        var builder: KrunVmmBuilder = s.krun_vmm_builder_new();
        errdefer if (builder) |h| s.krun_vmm_builder_destroy(h);
        if (builder == null) {
            lib.record(error_vmm_resource_alloc, &err, "krun_vmm_builder_new", diag);
            return error.Krun;
        }
        // A failed step consumes the builder and nulls `builder`.
        try lib.check(s.krun_vmm_builder_vcpus(&builder, cfg.vcpus, &err), &err, "krun_vmm_builder_vcpus", diag);
        try lib.check(s.krun_vmm_builder_ram_mib(&builder, cfg.ram_mib, &err), &err, "krun_vmm_builder_ram_mib", diag);
        s.krun_vmm_builder_payload(&builder, payload);
        payload = null;
        s.krun_vmm_builder_devices(&builder, manager);
        devices = null;
        s.krun_vmm_builder_shutdown_support(&builder, cfg.shutdown_support);
        if (cfg.ring_bytes > 0) s.krun_vmm_builder_silo_ring(&builder, cfg.ring_bytes);
        const built = s.krun_vmm_builder_build(&builder, &err);
        // Built or not, the builder is gone.
        builder = null;
        const vmm = try lib.checkHandle(built, &err, "krun_vmm_builder_build", diag);
        return .{
            .lib = lib,
            .vmm = vmm,
            .net_fd = net_fd,
            .ring_address = s.krun_vmm_silo_ring_address(vmm),
            .ring_size = s.krun_vmm_silo_ring_size(vmm),
        };
    }

    fn validate(cfg: *const VmConfig) error{ BadConfig, ConsoleNotATty }!void {
        if (cfg.vcpus == 0 or cfg.ram_mib == 0 or cfg.disks.len == 0) return error.BadConfig;
        // A `KrunStr` must be UTF-8.
        if (!utf8(cfg.kernel_path) or !utf8(cfg.initrd_path) or !utf8(cfg.cmdline)) return error.BadConfig;
        if (cfg.console) |con| switch (con) {
            .log => {},
            .pty => |fd| if (std.c.isatty(fd) != 1) return error.ConsoleNotATty,
        };
        for (cfg.disks) |d| if (!utf8(d.id) or !utf8(d.path)) return error.BadConfig;
        if (cfg.net) |n| if (!utf8(n.id) or n.fd < 0) return error.BadConfig;
        if (cfg.vsock) |v| for (v.ports) |p| if (!utf8(p.path)) return error.BadConfig;
    }

    fn utf8(s: []const u8) bool {
        return std.unicode.utf8ValidateSlice(s);
    }

    /// The shared ring, in this process, ready for `ring_drain.Reader.init`. It stays mapped
    /// for as long as the machine runs; the guest writes it at any time.
    pub fn ringSlice(vm: *const Vm) RingError!ring_drain.Region {
        if (vm.ring_address == 0 or vm.ring_size == 0) return error.NoRing;
        if (vm.ring_address % 8 != 0) return error.Unaligned;
        if (vm.ring_size < ring_drain.data_off_min) return error.TooSmall;
        const size = std.math.cast(usize, vm.ring_size) orelse return error.TooLarge;
        const address = std.math.cast(usize, vm.ring_address) orelse return error.TooLarge;
        _ = std.math.add(usize, address, size) catch return error.TooLarge;
        const base: [*]align(8) u8 = @ptrFromInt(address);
        return base[0..size];
    }

    /// A handle of the machine, usable from any thread, its own until `Handle.deinit`: it
    /// outlives the `Vm`, and once the machine is gone its calls fail. Taken before `run`,
    /// which consumes the machine.
    pub fn handle(vm: *const Vm, diag: ?*Diag) HandleError!Handle {
        const vmm = vm.vmm orelse return error.AlreadyRun;
        try vm.lib.retain();
        errdefer vm.lib.release();
        var err: KrunError = null;
        const ptr = try vm.lib.checkHandle(vm.lib.syms.krun_vmm_handle(vmm, &err), &err, "krun_vmm_handle", diag);
        return .{ .lib = vm.lib, .ptr = ptr };
    }

    /// Runs the machine on this thread until the guest stops it; libkrun then ends the process.
    /// It returns only when the event loop failed: the machine and its ring are gone, and the
    /// network worker may have taken the descriptor.
    pub fn run(vm: *Vm) RunError!void {
        const vmm = vm.vmm orelse return error.AlreadyRun;
        vm.vmm = null;
        // From here the network worker may own the descriptor: it is never closed here again.
        // If the event loop fails before the worker started, the descriptor stays open until
        // the helper, which exits once `run` returns, ends and the kernel closes it.
        vm.net_fd = null;
        vm.lib.syms.krun_vmm_run(vmm);
        vm.ring_address = 0;
        vm.ring_size = 0;
        return error.EventLoopExited;
    }

    /// Frees the machine, unless `run` took it, and its network descriptor if it never ran.
    /// Once. Handles taken stay valid until their own `deinit`.
    pub fn deinit(vm: *Vm) void {
        if (vm.vmm) |vmm| vm.lib.syms.krun_vmm_destroy(vmm);
        vm.vmm = null;
        if (vm.net_fd) |fd| _ = std.c.close(fd);
        vm.net_fd = null;
        vm.ring_address = 0;
        vm.ring_size = 0;
        vm.lib.release();
    }
};

/// A running machine's handle: pause, resume and stop, from any thread.
pub const Handle = struct {
    lib: *Lib,
    ptr: *anyopaque,

    /// Frees libkrun's handle. Once.
    pub fn deinit(h: Handle) void {
        h.lib.syms.krun_vmm_handle_destroy(h.ptr);
        h.lib.release();
    }

    /// Pauses the machine and returns once every vCPU is paused (patches 0004, 0022, 0023).
    pub fn pauseWait(h: Handle, timeout_ms: u32, diag: ?*Diag) WaitError!void {
        var err: KrunError = null;
        const r = h.lib.syms.krun_vmm_handle_pause_wait(h.ptr, timeout_ms, &err);
        return h.waited(r, &err, "krun_vmm_handle_pause_wait", diag);
    }

    /// Resumes the machine and returns once every vCPU runs.
    pub fn resumeWait(h: Handle, timeout_ms: u32, diag: ?*Diag) WaitError!void {
        var err: KrunError = null;
        const r = h.lib.syms.krun_vmm_handle_resume_wait(h.ptr, timeout_ms, &err);
        return h.waited(r, &err, "krun_vmm_handle_resume_wait", diag);
    }

    /// Asks the guest to power off, through the GPIO device.
    pub fn shutdown(h: Handle, diag: ?*Diag) WaitError!void {
        var err: KrunError = null;
        const r = h.lib.syms.krun_vmm_handle_shutdown(h.ptr, &err);
        return h.waited(r, &err, "krun_vmm_handle_shutdown", diag);
    }

    fn waited(h: Handle, r: KrunResult, err: *KrunError, step: []const u8, diag: ?*Diag) WaitError!void {
        if (r == result_success and err.* == null) return;
        var local: Diag = .{};
        const d = diag orelse &local;
        h.lib.record(r, err, step, d);
        if (d.result == error_vmm_feature_disabled) return error.FeatureDisabled;
        if (d.says("timed out and withdrawn")) return error.Withdrawn;
        if (d.says("the VM was left running")) return error.LeftRunning;
        if (d.says("the VM runs again as each vCPU asked to resume answers")) return error.ResumeLate;
        return error.Failed;
    }
};

// Tests: a mock libkrun that counts every object it hands out and every one freed.

const testing = std.testing;

const Mock = struct {
    const max = 64;
    var tokens: [max]u8 = @splat(0);
    var alive: [max]bool = @splat(false);
    var parent: [max]?usize = @splat(null);
    var next: usize = 0;
    var bad_frees: u32 = 0;
    /// Calls made on a handle already freed.
    var dead_uses: u32 = 0;

    var fail_name: []const u8 = "";
    var fail_result: KrunResult = error_vmm_internal;
    var fail_message: []const u8 = "";

    var read_only: [4]bool = @splat(false);
    var sync_modes: [4]u32 = @splat(0);
    var disks: usize = 0;
    var write_hook: ?*const anyopaque = null;
    var written_hook: ?*const anyopaque = null;
    var done_hook: ?*const anyopaque = null;
    var hook_user: ?*const anyopaque = null;
    var ports: u32 = 0;
    var net_features: u32 = 0;
    var net_flags: u32 = 0;
    var net_mac: [6]u8 = @splat(0);
    var kernel_format: u32 = 99;
    var cmdline: [128]u8 = undefined;
    var cmdline_len: usize = 0;
    /// Whether the initrd was given as absent, a null pointer, rather than as a path.
    var initrd_absent: bool = false;
    var initrd_len: usize = 0;
    var vcpus: u8 = 0;
    var ram_mib: u32 = 0;
    var ring_bytes: usize = 0;
    var ring_address: u64 = 0;
    var ring_size: u64 = 0;
    var console_out: c_int = -2;
    /// Whether port 0 is the guest's console, hvc0: only `add_default_console` makes it one.
    var hvc0: bool = false;
    /// The network descriptor libkrun holds as a bare number until its worker starts.
    var net_fd_held: c_int = -1;
    var runs: u32 = 0;
    var log_level: u32 = 99;

    fn reset() void {
        alive = @splat(false);
        parent = @splat(null);
        next = 0;
        bad_frees = 0;
        dead_uses = 0;
        fail_name = "";
        fail_result = error_vmm_internal;
        fail_message = "";
        read_only = @splat(false);
        sync_modes = @splat(0);
        disks = 0;
        write_hook = null;
        written_hook = null;
        done_hook = null;
        hook_user = null;
        ports = 0;
        net_features = 0;
        net_flags = 0;
        kernel_format = 99;
        cmdline_len = 0;
        initrd_absent = false;
        initrd_len = 0;
        vcpus = 0;
        ram_mib = 0;
        ring_bytes = 0;
        ring_address = 0;
        ring_size = 0;
        console_out = -2;
        hvc0 = false;
        net_fd_held = -1;
        runs = 0;
        log_level = 99;
    }

    fn live() usize {
        var n: usize = 0;
        for (alive) |a| n += @intFromBool(a);
        return n;
    }

    fn new() *anyopaque {
        const i = next;
        next += 1;
        alive[i] = true;
        parent[i] = null;
        return &tokens[i];
    }

    fn index(h: KrunHandle) usize {
        const p: *u8 = @ptrCast(h orelse return max);
        return @intFromPtr(p) - @intFromPtr(&tokens[0]);
    }

    fn free(h: KrunHandle) void {
        const i = index(h);
        if (i >= max or !alive[i]) {
            bad_frees += 1;
            return;
        }
        alive[i] = false;
        for (0..next) |c| if (alive[c] and parent[c] == i) free(&tokens[c]);
    }

    fn adopt(child: KrunHandle, owner: KrunHandle) void {
        const c = index(child);
        if (c >= max or !alive[c]) {
            bad_frees += 1;
            return;
        }
        parent[c] = index(owner);
    }

    fn failing(name: []const u8, err_out: *KrunError) bool {
        if (!std.mem.eql(u8, fail_name, name)) return false;
        err_out.* = new();
        return true;
    }

    fn init_log(target: c_int, level: u32, style: u32, options: u32, err_out: *KrunError) callconv(.c) KrunResult {
        _ = target;
        _ = style;
        _ = options;
        log_level = level;
        return if (failing("krun_init_log", err_out)) fail_result else result_success;
    }
    fn result_name(r: KrunResult) callconv(.c) ?[*:0]const u8 {
        _ = r;
        return "mock";
    }
    fn error_code(e: KrunError) callconv(.c) u32 {
        _ = e;
        return @truncate(fail_result);
    }
    fn error_result(e: KrunError) callconv(.c) u64 {
        _ = e;
        return fail_result;
    }
    fn error_message(e: KrunError, writer: KrunPushStr) callconv(.c) void {
        _ = e;
        const w: *const KrunVtableHandle = @ptrCast(@alignCast(writer orelse return));
        const vt: *const KrunPushStrVtable = @ptrCast(@alignCast(w.vtable_ptr orelse return));
        const push = vt.push orelse return;
        // In two pieces, as libkrun's formatter may write it.
        const half = fail_message.len / 2;
        _ = push(@constCast(w.user_data), str(fail_message[0..half]));
        _ = push(@constCast(w.user_data), str(fail_message[half..]));
    }
    fn error_destroy(e: KrunError) callconv(.c) void {
        free(e);
    }
    fn manager_new() callconv(.c) KrunMmioDeviceManager {
        return new();
    }
    fn manager_add(m: KrunMmioDeviceManager, d: KrunAttachDevice) callconv(.c) void {
        adopt(d, m);
    }
    fn console_builder() callconv(.c) KrunConsoleBuilder {
        return new();
    }
    fn console_add_default(b: KrunConsoleBuilder, in: c_int, out: c_int, err: c_int, err_out: *KrunError) callconv(.c) KrunResult {
        _ = b;
        _ = in;
        _ = err;
        console_out = out;
        if (failing("krun_console_builder_add_default_console", err_out)) return fail_result;
        // Port 0 gets a terminal, the descriptor's or a fixed size: it is hvc0.
        hvc0 = true;
        return result_success;
    }
    fn console_build(b: KrunConsoleBuilder, err_out: *KrunError) callconv(.c) KrunConsoleDevice {
        free(b);
        if (failing("krun_console_builder_build", err_out)) return null;
        return new();
    }
    fn block_new(id: KrunStr, path: KrunStr, format: u32, err_out: *KrunError) callconv(.c) KrunBlockDevice {
        _ = id;
        _ = path;
        _ = format;
        if (failing("krun_block_device_new", err_out)) return null;
        disks += 1;
        return new();
    }
    fn block_read_only(d: KrunBlockDevice, ro: bool) callconv(.c) void {
        _ = d;
        read_only[disks - 1] = ro;
    }
    fn block_sync(d: KrunBlockDevice, mode: u32) callconv(.c) void {
        _ = d;
        sync_modes[disks - 1] = mode;
    }
    fn block_write_hook(d: KrunBlockDevice, hook: ?*const anyopaque, user: ?*const anyopaque, err_out: *KrunError) callconv(.c) KrunResult {
        _ = d;
        write_hook = hook;
        hook_user = user;
        return if (failing("krun_block_device_set_write_hook", err_out)) fail_result else result_success;
    }
    fn block_written_hook(d: KrunBlockDevice, written: ?*const anyopaque, err_out: *KrunError) callconv(.c) KrunResult {
        _ = d;
        written_hook = written;
        return if (failing("krun_block_device_set_written_hook", err_out)) fail_result else result_success;
    }
    fn block_done_hook(d: KrunBlockDevice, done: ?*const anyopaque, err_out: *KrunError) callconv(.c) KrunResult {
        _ = d;
        done_hook = done;
        return if (failing("krun_block_device_set_done_hook", err_out)) fail_result else result_success;
    }
    fn net_new(id: KrunStr, fd: c_int, mac: KrunBytes, features: u32, flags: u32, err_out: *KrunError) callconv(.c) KrunNetDevice {
        _ = id;
        // libkrun keeps the number and closes nothing until the network worker starts.
        net_fd_held = fd;
        if (failing("krun_net_device_new_unixgram_fd", err_out)) return null;
        net_features = features;
        net_flags = flags;
        if (mac.data) |m| @memcpy(&net_mac, m[0..6]);
        return new();
    }
    fn vsock_new(cid: u64, tsi: u32, err_out: *KrunError) callconv(.c) KrunVsockDevice {
        _ = cid;
        _ = tsi;
        if (failing("krun_vsock_device_new", err_out)) return null;
        return new();
    }
    fn vsock_port(d: KrunVsockDevice, port: u32, path: KrunStr, listen: bool) callconv(.c) void {
        _ = d;
        _ = port;
        _ = path;
        _ = listen;
        ports += 1;
    }
    fn balloon_new(err_out: *KrunError) callconv(.c) KrunBalloonDevice {
        if (failing("krun_balloon_device_new", err_out)) return null;
        return new();
    }
    fn balloon_mode(d: KrunBalloonDevice, mode: u32) callconv(.c) void {
        _ = d;
        _ = mode;
    }
    fn rng_new(err_out: *KrunError) callconv(.c) KrunRngDevice {
        if (failing("krun_rng_device_new", err_out)) return null;
        return new();
    }
    fn payload_external(kernel: KrunStr, format: u32, initrd: KrunStr, cmd: KrunStr, err_out: *KrunError) callconv(.c) KrunPayload {
        _ = kernel;
        initrd_absent = initrd.data == null;
        initrd_len = initrd.len;
        kernel_format = format;
        cmdline_len = @min(cmd.len, cmdline.len);
        if (cmd.data) |p| @memcpy(cmdline[0..cmdline_len], p[0..cmdline_len]);
        if (failing("krun_payload_load_external", err_out)) return null;
        return new();
    }
    fn builder_new() callconv(.c) KrunVmmBuilder {
        return new();
    }
    fn builder_vcpus(b: *KrunVmmBuilder, count: u8, err_out: *KrunError) callconv(.c) KrunResult {
        vcpus = count;
        if (failing("krun_vmm_builder_vcpus", err_out)) {
            free(b.*);
            b.* = null;
            return fail_result;
        }
        return result_success;
    }
    fn builder_ram(b: *KrunVmmBuilder, mib: u32, err_out: *KrunError) callconv(.c) KrunResult {
        ram_mib = mib;
        if (failing("krun_vmm_builder_ram_mib", err_out)) {
            free(b.*);
            b.* = null;
            return fail_result;
        }
        return result_success;
    }
    fn builder_payload(b: *KrunVmmBuilder, p: KrunPayload) callconv(.c) void {
        adopt(p, b.*);
    }
    fn builder_devices(b: *KrunVmmBuilder, m: KrunMmioDeviceManager) callconv(.c) void {
        adopt(m, b.*);
    }
    fn builder_shutdown(b: *KrunVmmBuilder, on: bool) callconv(.c) void {
        _ = b;
        _ = on;
    }
    fn builder_ring(b: *KrunVmmBuilder, bytes: usize) callconv(.c) void {
        _ = b;
        ring_bytes = bytes;
    }
    fn builder_build(b: *KrunVmmBuilder, err_out: *KrunError) callconv(.c) KrunVmm {
        const old = index(b.*);
        if (failing("krun_vmm_builder_build", err_out)) {
            free(b.*);
            return null;
        }
        const vmm = new();
        for (0..next) |c| if (alive[c] and parent[c] == old) {
            parent[c] = index(vmm);
        };
        free(b.*);
        return vmm;
    }
    fn vmm_handle(v: KrunVmm, err_out: *KrunError) callconv(.c) KrunVmmHandle {
        _ = v;
        if (failing("krun_vmm_handle", err_out)) return null;
        return new();
    }
    fn ring_addr(v: KrunVmm) callconv(.c) u64 {
        _ = v;
        return ring_address;
    }
    fn ring_len(v: KrunVmm) callconv(.c) u64 {
        _ = v;
        return ring_size;
    }
    /// The network worker starts and owns the descriptor; the event loop then fails and the
    /// call returns, as `krun_vmm_run` does only on a fatal error.
    fn vmm_run(v: KrunVmm) callconv(.c) void {
        runs += 1;
        if (net_fd_held >= 0) _ = std.c.close(net_fd_held);
        net_fd_held = -1;
        free(v);
    }
    fn use(h: KrunHandle) void {
        const i = index(h);
        if (i >= max or !alive[i]) dead_uses += 1;
    }
    fn pause_wait(h: KrunVmmHandle, timeout_ms: u32, err_out: *KrunError) callconv(.c) KrunResult {
        use(h);
        _ = timeout_ms;
        return if (failing("krun_vmm_handle_pause_wait", err_out)) fail_result else result_success;
    }
    fn resume_wait(h: KrunVmmHandle, timeout_ms: u32, err_out: *KrunError) callconv(.c) KrunResult {
        _ = h;
        _ = timeout_ms;
        return if (failing("krun_vmm_handle_resume_wait", err_out)) fail_result else result_success;
    }
    fn shutdown(h: KrunVmmHandle, err_out: *KrunError) callconv(.c) KrunResult {
        _ = h;
        return if (failing("krun_vmm_handle_shutdown", err_out)) fail_result else result_success;
    }

    const table: Syms = .{
        .krun_init_log = init_log,
        .krun_result_name_cstr = result_name,
        .krun_error_code = error_code,
        .krun_error_result = error_result,
        .krun_error_message = error_message,
        .krun_error_destroy = error_destroy,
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

    fn destroy(h: KrunHandle) callconv(.c) void {
        free(h);
    }
};

/// What a test's write hook was told and answers.
const HookLog = struct {
    answer: HookVerdict = .proceed,
    kinds: [4]?WriteKind = @splat(null),
    calls: usize = 0,
    got_len: usize = 0,
    got_sum: u64 = 0,
    pieces: usize = 0,
    next_offset: u64 = 0,
    in_order: bool = true,
    done_kinds: [4]?WriteKind = @splat(null),
    done_ok: [4]bool = @splat(false),
    dones: usize = 0,

    fn before(ctx: *anyopaque, kind: WriteKind, offset: u64, len: u64) HookVerdict {
        _ = offset;
        _ = len;
        const seen: *HookLog = @ptrCast(@alignCast(ctx));
        if (seen.calls < seen.kinds.len) seen.kinds[seen.calls] = kind;
        seen.calls += 1;
        return seen.answer;
    }

    fn written(ctx: *anyopaque, offset: u64, data: []const u8) void {
        const seen: *HookLog = @ptrCast(@alignCast(ctx));
        if (offset != seen.next_offset or data.len > 1 << 20) seen.in_order = false;
        for (data) |b| seen.got_sum += b;
        seen.got_len += data.len;
        seen.next_offset = offset + data.len;
        seen.pieces += 1;
    }

    fn done(ctx: *anyopaque, kind: WriteKind, offset: u64, len: u64, ok: bool) void {
        _ = offset;
        _ = len;
        const seen: *HookLog = @ptrCast(@alignCast(ctx));
        if (seen.dones < seen.done_kinds.len) {
            seen.done_kinds[seen.dones] = kind;
            seen.done_ok[seen.dones] = ok;
        }
        seen.dones += 1;
    }
};

fn testPipe() ![2]c_int {
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.Pipe;
    return fds;
}

fn isOpen(fd: c_int) bool {
    return std.c.fcntl(fd, std.c.F.GETFD) != -1;
}

test "the C types have libkrun.h's layout on this machine" {
    try testing.expectEqual(16, @sizeOf(KrunStr));
    try testing.expectEqual(8, @alignOf(KrunStr));
    try testing.expectEqual(0, @offsetOf(KrunStr, "data"));
    try testing.expectEqual(8, @offsetOf(KrunStr, "len"));
    try testing.expectEqual(16, @sizeOf(KrunBytes));
    try testing.expectEqual(8, @offsetOf(KrunBytes, "len"));
    try testing.expectEqual(24, @sizeOf(KrunVtableHandle));
    try testing.expectEqual(4, @offsetOf(KrunVtableHandle, "metadata"));
    try testing.expectEqual(8, @offsetOf(KrunVtableHandle, "vtable_ptr"));
    try testing.expectEqual(16, @offsetOf(KrunVtableHandle, "user_data"));
    try testing.expectEqual(24, @sizeOf(KrunPushStrVtable));
    try testing.expectEqual(2, @offsetOf(KrunPushStrVtable, "reserved1"));
    try testing.expectEqual(4, @offsetOf(KrunPushStrVtable, "reserved2"));
    try testing.expectEqual(8, @offsetOf(KrunPushStrVtable, "drop"));
    try testing.expectEqual(16, @offsetOf(KrunPushStrVtable, "push"));
    try testing.expectEqual(8, @sizeOf(KrunResult));
    try testing.expectEqual(@sizeOf(usize), @sizeOf(KrunHandle));
    try testing.expectEqual(0x4C83, silo_net_features);
    try testing.expectEqual((16777217 << 32) | 7, error_vmm_feature_disabled);
    try testing.expectEqual((16777217 << 32) | 9, error_vmm_internal);
    try testing.expectEqualStrings("root=/dev/vda rw rootfstype=ext4 rootwait console=hvc0 lockdown=integrity", default_cmdline);
    try testing.expectEqual(1, kernel_format_raw);
    try testing.expectEqual(0, disk_format_raw);
    try testing.expectEqual(2, sync_mode_full);
    try testing.expectEqual(1, net_flags_vfkit);
}

test "a library not on disk, or one without libkrun's symbols, is refused and closed" {
    try testing.expectError(error.OpenFailed, Lib.open("/nonexistent/silo/libkrun.dylib", null));
    const libc_path: [*:0]const u8 = switch (builtin.os.tag) {
        .macos => "/usr/lib/libSystem.B.dylib",
        else => "libc.so.6",
    };
    var diag: Diag = .{};
    try testing.expectError(error.MissingSymbol, Lib.open(libc_path, &diag));
    try testing.expectEqualStrings("krun_init_log", diag.step);
}

extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const anyopaque) c_int;

/// Disks, a hook and descriptors for a machine with every device, as a test builds it.
const Fixture = struct {
    seen: HookLog = .{},
    hook: BlockHook = undefined,
    disks: [2]Disk = undefined,
    net: [2]c_int = .{ -1, -1 },
    /// The master and the slave of a pty: the slave is hvc0.
    pty: [2]c_int = .{ -1, -1 },

    const ports = [_]VsockPort{ .{ .port = 22, .path = "/run/silo/ssh.sock" }, .{ .port = 1024, .path = "/run/silo/agent.sock" } };

    fn init(f: *Fixture) !void {
        f.* = .{};
        f.hook = .{ .ctx = &f.seen, .before = HookLog.before, .written = HookLog.written, .done = HookLog.done };
        f.disks = .{
            .{ .id = "root", .path = "/d/root.raw", .hook = &f.hook },
            .{ .id = "seed", .path = "/d/seed.iso", .read_only = true, .sync_mode = sync_mode_none },
        };
        f.net = try testPipe();
        if (openpty(&f.pty[0], &f.pty[1], null, null, null) != 0) return error.Openpty;
    }

    fn config(f: *const Fixture) VmConfig {
        return .{
            .vcpus = 4,
            .ram_mib = 4096,
            .kernel_path = "/k/Image",
            .console = .{ .pty = f.pty[1] },
            .disks = &f.disks,
            .net = .{ .fd = f.net[0], .mac = .{ 0x5a, 0x94, 0xef, 0xe4, 0x0c, 0x01 } },
            .vsock = .{ .ports = &ports },
            .ring_bytes = 1 << 20,
        };
    }

    fn deinit(f: *Fixture) void {
        for ([_]c_int{ f.net[1], f.pty[0], f.pty[1] }) |fd| _ = std.c.close(fd);
    }
};

test "a machine with every device builds, runs until its event loop fails, and frees all it made" {
    Mock.reset();
    var ring: [ring_drain.data_off_min]u8 align(8) = @splat(0);
    Mock.ring_address = @intFromPtr(&ring);
    Mock.ring_size = ring.len;
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const cfg = f.config();

    try lib.initLog(2, log_level_warn, null);
    try testing.expectEqual(log_level_warn, Mock.log_level);

    var vm = try Vm.build(&lib, &cfg, null);
    try testing.expectEqual(4, Mock.vcpus);
    try testing.expectEqual(4096, Mock.ram_mib);
    try testing.expectEqual(kernel_format_raw, Mock.kernel_format);
    try testing.expectEqualStrings(default_cmdline, Mock.cmdline[0..Mock.cmdline_len]);
    // No initrd is an absent string, never the path "".
    try testing.expect(Mock.initrd_absent);
    try testing.expectEqual(0, Mock.initrd_len);
    try testing.expectEqual(2, Mock.disks);
    try testing.expectEqual([2]bool{ false, true }, Mock.read_only[0..2].*);
    try testing.expectEqual([2]u32{ sync_mode_full, sync_mode_none }, Mock.sync_modes[0..2].*);
    try testing.expect(Mock.write_hook != null and Mock.written_hook != null and Mock.done_hook != null);
    try testing.expectEqual(@as(?*const anyopaque, &f.hook), Mock.hook_user);
    try testing.expectEqual(2, Mock.ports);
    try testing.expectEqual(silo_net_features, Mock.net_features);
    try testing.expectEqual(net_flags_vfkit, Mock.net_flags);
    try testing.expectEqual([6]u8{ 0x5a, 0x94, 0xef, 0xe4, 0x0c, 0x01 }, Mock.net_mac);
    // hvc0 is the pty's slave.
    try testing.expect(Mock.hvc0);
    try testing.expectEqual(f.pty[1], Mock.console_out);
    try testing.expectEqual(1 << 20, Mock.ring_bytes);
    // libkrun holds the network descriptor, open, until its worker starts.
    try testing.expect(isOpen(f.net[0]));

    const region = try vm.ringSlice();
    try testing.expectEqual(@intFromPtr(&ring), @intFromPtr(region.ptr));
    try testing.expectEqual(ring.len, region.len);
    // The kernel has written no header yet: the reader takes the region and refuses it.
    try testing.expectError(error.BadMagic, ring_drain.Reader.init(region));

    const h = try vm.handle(null);
    try h.pauseWait(5000, null);
    try h.resumeWait(5000, null);
    try h.shutdown(null);
    h.deinit();
    try testing.expectError(error.EventLoopExited, vm.run());
    try testing.expectEqual(1, Mock.runs);
    // The network worker took the descriptor; the ring went with the machine.
    try testing.expect(!isOpen(f.net[0]));
    try testing.expectError(error.NoRing, vm.ringSlice());
    try testing.expectError(error.AlreadyRun, vm.run());
    try testing.expectError(error.StillInUse, lib.close());
    vm.deinit();
    try lib.close();
    try testing.expectEqual(0, Mock.live());
    try testing.expectEqual(0, Mock.bad_frees);
}

test "a machine never run is freed with all it holds, its network descriptor closed" {
    Mock.reset();
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const cfg = f.config();
    var vm = try Vm.build(&lib, &cfg, null);
    try testing.expectError(error.NoRing, vm.ringSlice());
    try testing.expect(isOpen(f.net[0]));
    vm.deinit();
    try testing.expect(!isOpen(f.net[0]));
    try testing.expectEqual(0, Mock.live());
    try testing.expectEqual(0, Mock.bad_frees);
    try lib.close();
}

test "the library stays open while a machine or a handle it made is not freed" {
    Mock.reset();
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const cfg = f.config();
    var vm = try Vm.build(&lib, &cfg, null);
    try testing.expectError(error.StillInUse, lib.close());
    const h = try vm.handle(null);
    try testing.expectError(error.StillInUse, lib.close());
    vm.deinit();
    // The handle still holds it.
    try testing.expectError(error.StillInUse, lib.close());
    h.deinit();
    try lib.close();
    try testing.expectEqual(0, Mock.live());
}

test "hvc0 is libkrun's log or a pty, and a console that is not a terminal is refused" {
    Mock.reset();
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var to_log = f.config();
    to_log.net = null;
    to_log.console = .log;
    var vm = try Vm.build(&lib, &to_log, null);
    try testing.expect(Mock.hvc0);
    try testing.expectEqual(-1, Mock.console_out);
    vm.deinit();

    Mock.reset();
    const pipe = try testPipe();
    defer for (pipe) |fd| {
        _ = std.c.close(fd);
    };
    var not_tty = f.config();
    not_tty.console = .{ .pty = pipe[1] };
    try testing.expectError(error.ConsoleNotATty, Vm.build(&lib, &not_tty, null));
    try testing.expectEqual(0, Mock.next);
    try testing.expect(!Mock.hvc0);
    try testing.expect(!isOpen(f.net[0]));
    try lib.close();
}

test "every call that fails leaves nothing behind: no handle, no error, no descriptor" {
    const steps = [_][]const u8{
        "krun_console_builder_add_default_console", "krun_console_builder_build",
        "krun_block_device_new",                    "krun_block_device_set_write_hook",
        "krun_block_device_set_written_hook",       "krun_block_device_set_done_hook",
        "krun_vsock_device_new",                    "krun_balloon_device_new",
        "krun_rng_device_new",                      "krun_payload_load_external",
        "krun_net_device_new_unixgram_fd",          "krun_vmm_builder_vcpus",
        "krun_vmm_builder_ram_mib",                 "krun_vmm_builder_build",
    };
    for (steps) |step| {
        Mock.reset();
        Mock.fail_name = step;
        Mock.fail_result = error_vmm_invalid_param;
        Mock.fail_message = "invalid parameter: the mock says no";
        var lib = Lib.fromTable(Mock.table);
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const cfg = f.config();
        var diag: Diag = .{};
        try testing.expectError(error.Krun, Vm.build(&lib, &cfg, &diag));
        try testing.expectEqualStrings(step, diag.step);
        try testing.expectEqual(error_vmm_invalid_param, diag.result);
        try testing.expectEqualStrings("invalid parameter: the mock says no", diag.message());
        try testing.expectEqual(0, Mock.live());
        try testing.expectEqual(0, Mock.bad_frees);
        // The network descriptor is closed whether or not libkrun was handed it.
        try testing.expect(!isOpen(f.net[0]));
        try lib.close();
    }
}

test "a configuration libkrun cannot take is refused before any call, its descriptor closed" {
    Mock.reset();
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var cfg = f.config();
    cfg.kernel_path = "/k/\xff";
    try testing.expectError(error.BadConfig, Vm.build(&lib, &cfg, null));
    try testing.expectEqual(0, Mock.next);
    try testing.expect(!isOpen(f.net[0]));

    var no_disk = f.config();
    no_disk.net = null;
    no_disk.disks = &.{};
    try testing.expectError(error.BadConfig, Vm.build(&lib, &no_disk, null));
}

test "a log that cannot start is reported and its error freed" {
    Mock.reset();
    Mock.fail_name = "krun_init_log";
    Mock.fail_message = "logger already set";
    var lib = Lib.fromTable(Mock.table);
    var diag: Diag = .{};
    try testing.expectError(error.Krun, lib.initLog(2, log_level_info, &diag));
    try testing.expectEqualStrings("krun_init_log", diag.step);
    try testing.expectEqualStrings("logger already set", diag.message());
    try testing.expectEqual(0, Mock.live());
}

test "a ring at no address, off its alignment, too small or past the address space is refused" {
    var lib = Lib.fromTable(Mock.table);
    var vm: Vm = .{ .lib = &lib, .vmm = null, .net_fd = null, .ring_address = 0, .ring_size = 1 << 20 };
    try testing.expectError(error.NoRing, vm.ringSlice());
    vm.ring_address = 0x10000;
    vm.ring_size = 0;
    try testing.expectError(error.NoRing, vm.ringSlice());
    vm.ring_address = 0x10004;
    vm.ring_size = 1 << 20;
    try testing.expectError(error.Unaligned, vm.ringSlice());
    vm.ring_address = 0x10000;
    vm.ring_size = ring_drain.data_off_min - 8;
    try testing.expectError(error.TooSmall, vm.ringSlice());
    vm.ring_address = std.math.maxInt(u64) - 7;
    vm.ring_size = 1 << 20;
    try testing.expectError(error.TooLarge, vm.ringSlice());
    vm.ring_address = 0x10000;
    vm.ring_size = ring_drain.data_off_min;
    const region = try vm.ringSlice();
    try testing.expectEqual(0x10000, @intFromPtr(region.ptr));
    try testing.expectEqual(ring_drain.data_off_min, region.len);
}

test "a waited pause or resume tells what it left the machine in, and frees its error" {
    const cases = [_]struct { step: []const u8, result: KrunResult, message: []const u8, want: WaitError }{
        .{ .step = "krun_vmm_handle_pause_wait", .result = error_vmm_internal, .message = "pause: timed out and withdrawn; it will not happen", .want = error.Withdrawn },
        .{ .step = "krun_vmm_handle_resume_wait", .result = error_vmm_internal, .message = "resume: timed out and withdrawn; it will not happen", .want = error.Withdrawn },
        .{ .step = "krun_vmm_handle_pause_wait", .result = error_vmm_internal, .message = "pause: vcpu 3: no answer within 1s" ++ &@as([600]u8, @splat(' ')) ++ "; the VM was left running", .want = error.LeftRunning },
        .{ .step = "krun_vmm_handle_resume_wait", .result = error_vmm_internal, .message = "resume: vcpu 1: no answer; the VM runs again as each vCPU asked to resume answers", .want = error.ResumeLate },
        .{ .step = "krun_vmm_handle_pause_wait", .result = error_vmm_feature_disabled, .message = "feature disabled", .want = error.FeatureDisabled },
        .{ .step = "krun_vmm_handle_shutdown", .result = error_vmm_feature_disabled, .message = "feature disabled", .want = error.FeatureDisabled },
        .{ .step = "krun_vmm_handle_pause_wait", .result = error_vmm_internal, .message = "vm control: channel closed", .want = error.Failed },
    };
    for (cases) |case| {
        Mock.reset();
        Mock.fail_name = case.step;
        Mock.fail_result = case.result;
        Mock.fail_message = case.message;
        var lib = Lib.fromTable(Mock.table);
        const h: Handle = .{ .lib = &lib, .ptr = &Mock.tokens[0] };
        const got = if (std.mem.eql(u8, case.step, "krun_vmm_handle_pause_wait"))
            h.pauseWait(1000, null)
        else if (std.mem.eql(u8, case.step, "krun_vmm_handle_resume_wait"))
            h.resumeWait(1000, null)
        else
            h.shutdown(null);
        try testing.expectError(case.want, got);
        try testing.expectEqual(0, Mock.live());
        try testing.expectEqual(0, Mock.bad_frees);
    }
    // The caller's record names the call and keeps the message's start.
    Mock.reset();
    Mock.fail_name = "krun_vmm_handle_pause_wait";
    Mock.fail_message = "pause: timed out and withdrawn; it will not happen";
    var lib = Lib.fromTable(Mock.table);
    var diag: Diag = .{};
    try testing.expectError(error.Withdrawn, (Handle{ .lib = &lib, .ptr = &Mock.tokens[0] }).pauseWait(1, &diag));
    try testing.expectEqualStrings("krun_vmm_handle_pause_wait", diag.step);
    try testing.expectEqualStrings(Mock.fail_message, diag.message());
}

test "the write hook answers 0, 1 or 2 by its verdict and the kind, and fails closed otherwise" {
    var seen: HookLog = .{};
    var hook: BlockHook = .{ .ctx = &seen, .before = HookLog.before, .written = HookLog.written };
    const cases = [_]struct { answer: HookVerdict, kind: u32, want: i32 }{
        .{ .answer = .proceed, .kind = 0, .want = 0 },
        .{ .answer = .proceed, .kind = 1, .want = 0 },
        .{ .answer = .proceed, .kind = 2, .want = 0 },
        .{ .answer = .capture, .kind = 0, .want = 1 },
        .{ .answer = .capture, .kind = 1, .want = -1 },
        .{ .answer = .capture, .kind = 2, .want = -1 },
        .{ .answer = .drop_discard, .kind = 2, .want = 2 },
        .{ .answer = .drop_discard, .kind = 0, .want = -1 },
        .{ .answer = .drop_discard, .kind = 1, .want = -1 },
        .{ .answer = .fail, .kind = 0, .want = -1 },
        .{ .answer = .fail, .kind = 2, .want = -1 },
        // A kind libkrun may add later fails the request and never reaches the hook.
        .{ .answer = .proceed, .kind = 3, .want = -1 },
        .{ .answer = .proceed, .kind = 0xffff_ffff, .want = -1 },
    };
    for (cases) |case| {
        seen.answer = case.answer;
        try testing.expectEqual(case.want, writeTrampoline(&hook, case.kind, 4096, 512));
    }
    try testing.expectEqual(11, seen.calls);
    try testing.expectEqual([4]?WriteKind{ .write, .write_zeroes, .discard, .write }, seen.kinds);

    // No user: the request fails.
    try testing.expectEqual(-1, writeTrampoline(null, 0, 0, 512));
    // A capture with nothing to take the bytes fails rather than lose them.
    hook.written = null;
    seen.answer = .capture;
    try testing.expectEqual(-1, writeTrampoline(&hook, 0, 0, 512));
}

test "the bytes of a captured write reach the hook piece by piece, each of at most 1 MiB" {
    var seen: HookLog = .{};
    const hook: BlockHook = .{ .ctx = &seen, .before = HookLog.before, .written = HookLog.written };
    const piece = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(piece);
    @memset(piece, 3);
    const base: u64 = 1 << 30;
    seen.next_offset = base;
    // A 2.5 MiB write lands as three pieces, as libkrun's bounce buffer hands it on.
    writtenTrampoline(&hook, base, piece.ptr, 1 << 20);
    writtenTrampoline(&hook, base + (1 << 20), piece.ptr, 1 << 20);
    writtenTrampoline(&hook, base + (2 << 20), piece.ptr, 512 << 10);
    try testing.expectEqual(3, seen.pieces);
    try testing.expect(seen.in_order);
    try testing.expectEqual((5 << 20) / 2, seen.got_len);
    try testing.expectEqual(3 * ((5 << 20) / 2), seen.got_sum);
    // No user or no bytes: nothing reaches the hook.
    writtenTrampoline(null, base, piece.ptr, 512);
    writtenTrampoline(&hook, base, null, 512);
    try testing.expectEqual(3, seen.pieces);
}

test "a change's end reaches the hook with its kind and outcome, and a kind no hook lets through does not" {
    var seen: HookLog = .{};
    var hook: BlockHook = .{ .ctx = &seen, .before = HookLog.before, .written = HookLog.written, .done = HookLog.done };
    doneTrampoline(&hook, 0, 4096, 512, true);
    doneTrampoline(&hook, 1, 0, 1 << 20, false);
    doneTrampoline(&hook, 2, 8192, 4096, true);
    try testing.expectEqual(3, seen.dones);
    try testing.expectEqual([4]?WriteKind{ .write, .write_zeroes, .discard, null }, seen.done_kinds);
    try testing.expectEqual([4]bool{ true, false, true, false }, seen.done_ok);
    // An unknown kind, no user, or no done hook: nothing reaches it.
    doneTrampoline(&hook, 3, 0, 512, true);
    doneTrampoline(null, 0, 0, 512, true);
    hook.done = null;
    doneTrampoline(&hook, 0, 0, 512, true);
    try testing.expectEqual(3, seen.dones);
}

test "a disk whose hook has no done hook sets none" {
    Mock.reset();
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.hook.done = null;
    const cfg = f.config();
    var vm = try Vm.build(&lib, &cfg, null);
    try testing.expect(Mock.written_hook != null);
    try testing.expect(Mock.done_hook == null);
    vm.deinit();
    try testing.expectEqual(0, Mock.live());
    try testing.expectEqual(0, Mock.bad_frees);
    try lib.close();
}

test "a handle outlives the machine it was taken from, and is freed once, by its own deinit" {
    Mock.reset();
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const cfg = f.config();
    var vm = try Vm.build(&lib, &cfg, null);
    const h = try vm.handle(null);
    vm.deinit();
    try h.pauseWait(1000, null);
    try testing.expectEqual(0, Mock.dead_uses);
    try testing.expectError(error.StillInUse, lib.close());
    h.deinit();
    try lib.close();
    try testing.expectEqual(0, Mock.live());
    try testing.expectEqual(0, Mock.bad_frees);
}

test "a closed library builds nothing and calls nothing, and a handle that fails is freed" {
    Mock.reset();
    var lib = Lib.fromTable(Mock.table);
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const cfg = f.config();
    var vm = try Vm.build(&lib, &cfg, null);

    Mock.fail_name = "krun_vmm_handle";
    var diag: Diag = .{};
    try testing.expectError(error.Krun, vm.handle(&diag));
    try testing.expectEqualStrings("krun_vmm_handle", diag.step);
    try testing.expectError(error.EventLoopExited, vm.run());
    try testing.expectError(error.AlreadyRun, vm.handle(null));
    vm.deinit();
    try lib.close();
    try lib.close();
    try testing.expectEqual(0, Mock.live());
    try testing.expectEqual(0, Mock.bad_frees);

    // A build after the close is refused before libkrun is reached; its descriptor is closed.
    const made = Mock.next;
    var g: Fixture = undefined;
    try g.init();
    defer g.deinit();
    const cfg2 = g.config();
    try testing.expectError(error.LibClosed, Vm.build(&lib, &cfg2, null));
    try testing.expectEqual(made, Mock.next);
    try testing.expect(!isOpen(g.net[0]));
}
