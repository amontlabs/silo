const S = enum { running, stopped };
pub fn running(s: S) bool {
    return @tagName(s)[0] == 0x72;
}
