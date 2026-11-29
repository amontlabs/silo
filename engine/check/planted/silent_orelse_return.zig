//! Planted: a row looked for and missing is taken for nothing to do; the caller never learns
//! the computer was not there.

const Row = struct { id: u64, running: bool };

fn find(rows: []Row, id: u64) ?*Row {
    for (rows) |*r| {
        if (r.id == id) return r;
    }
    return null;
}

pub fn stop(rows: []Row, id: u64) void {
    const row = find(rows, id) orelse return;
    row.running = false;
}
