//! Planted: `catch {}` swallows every failure.

pub fn save(bytes: []u8) void {
    write(bytes) catch {};
}

fn write(bytes: []u8) error{Full}!void {
    if (bytes.len == 0) return error.Full;
}
