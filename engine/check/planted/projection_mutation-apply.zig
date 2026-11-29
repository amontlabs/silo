//! Planted: the client applying an event to a projection itself, past the core's follower.

pub fn show(view: anytype, record: anytype) !void {
    try view.apply(record);
}
