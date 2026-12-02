//! Planted: the loop calling the system itself, in assembly: `getpid` on an arm64 Mac.

pub fn pid() usize {
    return asm volatile ("svc #0x80"
        : [ret] "={x0}" (-> usize),
        : [number] "{x16}" (@as(usize, 20)),
        : .{ .memory = true });
}
