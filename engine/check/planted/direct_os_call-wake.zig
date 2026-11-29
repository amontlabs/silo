//! Planted: a file of the loop other than its server holding a pipe of the system.

const sys = @import("io").sys;

pub fn waker() error{OpenFailed}!sys.Wake {
    return sys.Wake.init();
}
