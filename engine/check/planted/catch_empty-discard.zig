fn write() error{WriteFailed}!void {}
pub fn save() void {
    write() catch |err| {
        _ = err;
    };
}
