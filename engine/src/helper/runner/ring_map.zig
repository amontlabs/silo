//! The report rings as the helper reads them, in memory of its own. libkrun lays the rings in the
//! guest's memory and unmaps it when its loop ends, while the helper's loops may still be reading
//! them. On macOS the helper maps the same pages a second time, shared (`mach_vm_remap` with no
//! copy): what the guest writes shows there at once, the mapping stays when libkrun's goes, and
//! the helper unmaps it once nothing reads it. Elsewhere there is no second mapping, and the
//! helper stops reading the rings when libkrun's loop returns.

const std = @import("std");
const builtin = @import("builtin");
const daemon = @import("helper_daemon");

const Region = daemon.ring_drain.Region;

/// Whether the helper keeps the rings mapped itself, past the end of libkrun's loop.
pub const owned = switch (builtin.os.tag) {
    .macos => true,
    else => false,
};

/// The helper's own mapping of the pages that hold the rings, and the rings in it.
pub const Alias = struct {
    base: u64,
    len: u64,
    region: Region,
};

const kern_success = 0;
const vm_flags_anywhere = 1;
const vm_inherit_none = 2;
const vm_prot_read = 1;

extern "c" fn mach_vm_remap(
    target_task: std.c.mach_port_t,
    target_address: *u64,
    size: u64,
    mask: u64,
    flags: c_int,
    src_task: std.c.mach_port_t,
    src_address: u64,
    copy: c_int,
    cur_protection: *c_int,
    max_protection: *c_int,
    inheritance: c_uint,
) c_int;
extern "c" fn mach_vm_deallocate(target: std.c.mach_port_t, address: u64, size: u64) c_int;

/// Maps the pages holding `ring` a second time, shared, readable and not inherited by a child
/// process; null when the system refuses, and the helper then reads no ring.
pub fn alias(ring: Region) ?Alias {
    if (!owned) return null;
    const page: u64 = std.heap.pageSize();
    const start: u64 = @intFromPtr(ring.ptr);
    const base = start - start % page;
    const end = std.math.add(u64, start, ring.len) catch return null;
    const len = std.mem.alignForward(u64, end, page) - base;
    var at: u64 = 0;
    var cur: c_int = 0;
    var max: c_int = 0;
    const task = std.c.mach_task_self();
    if (mach_vm_remap(task, &at, len, 0, vm_flags_anywhere, task, base, 0, &cur, &max, vm_inherit_none) != kern_success) return null;
    if (cur & vm_prot_read == 0) {
        _ = mach_vm_deallocate(task, at, len);
        return null;
    }
    const ptr: [*]align(8) u8 = @ptrFromInt(at + (start - base));
    return .{ .base = at, .len = len, .region = ptr[0..ring.len] };
}

/// Unmaps an alias; once, when nothing reads it.
pub fn unmap(a: Alias) void {
    if (!owned) return;
    _ = mach_vm_deallocate(std.c.mach_task_self(), a.base, a.len);
}

test "the alias shows what is written to the rings and outlives their own mapping" {
    if (!owned) return;
    const page = std.heap.pageSize();
    const len = 4 * page;
    const raw = std.c.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    try std.testing.expect(raw != std.c.MAP_FAILED);
    const mem: [*]align(8) u8 = @ptrCast(@alignCast(raw));
    // A ring that does not start on a page, as libkrun's need not.
    const ring = mem[page + 64 ..][0 .. 2 * page];
    const a = alias(ring) orelse return error.TestUnexpectedResult;
    defer unmap(a);
    ring[0] = 7;
    ring[ring.len - 1] = 9;
    try std.testing.expectEqual(@as(u8, 7), a.region[0]);
    try std.testing.expectEqual(@as(u8, 9), a.region[a.region.len - 1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.munmap(@alignCast(raw), len));
    // libkrun's mapping is gone: the alias still reads what was there.
    try std.testing.expectEqual(@as(u8, 7), a.region[0]);
    try std.testing.expectEqual(@as(u8, 9), a.region[a.region.len - 1]);
}
