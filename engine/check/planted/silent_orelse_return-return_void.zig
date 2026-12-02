pub fn stop(x: ?*u8) void {
    const row = x orelse return {};
    row.* = 0;
}
