const S = enum { running, stopped };
pub fn running(s: S) bool {
    return @tagName(s).len == 7;
}
