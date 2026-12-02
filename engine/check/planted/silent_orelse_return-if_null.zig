//! Planted: a row looked for and missing taken for nothing to do, by a comparison with `null`
//! before the row is unwrapped: `orelse return;` written another way.

const Row = struct { id: u64, running: bool };

fn find(rows: []Row, id: u64) ?usize {
    for (rows, 0..) |r, i| {
        if (r.id == id) return i;
    }
    return null;
}

pub fn stop(rows: []Row, id: u64) void {
    const found = find(rows, id);
    if (found == null) return;
    rows[found.?].running = false;
}
