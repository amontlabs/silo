//! Planted: the recorder declaring a libc function of its own.

extern "c" fn fsync(fd: c_int) c_int;

pub fn flush(fd: c_int) bool {
    return fsync(fd) == 0;
}
