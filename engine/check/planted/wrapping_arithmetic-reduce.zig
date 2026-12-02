pub fn sum(v: @Vector(4, u8)) u8 {
    return @reduce(.Add, v);
}
