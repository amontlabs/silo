//! Planted: a failure read by comparing it, so new failures pass unseen.

pub fn isEmpty(err: anyerror) bool {
    return err == error.Empty;
}
