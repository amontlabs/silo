//! Planted: the client applying an event to what it shows by hand, past the core's follower.

const Event = union(enum) {
    computer_added: struct { id: u64 },
    computer_dropped: struct { id: u64 },
};

const View = struct { computers: u32 };

pub fn show(view: *View, event: *const Event) void {
    switch (event.*) {
        .computer_added => view.computers += 1,
        .computer_dropped => view.computers -= 1,
    }
}
