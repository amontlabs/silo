//! Planted: a row looked for and missing taken for nothing to do, by an `if` that unwraps it
//! and has no `else`.

const Row = struct { id: u64, running: bool };

fn find(rows: []Row, id: u64) ?*Row {
    for (rows) |*r| {
        if (r.id == id) return r;
    }
    return null;
}

pub fn stop(rows: []Row, id: u64) void {
    if (find(rows, id)) |row| {
        row.running = false;
    }
}
