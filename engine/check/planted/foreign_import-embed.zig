//! Planted: a file read into the core when compiling.

const data = @embedFile("../../secrets.txt");

pub fn size() usize {
    return data.len;
}
