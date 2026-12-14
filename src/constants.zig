//! These are the limits that several files use.

const std = @import("std");
const assert = std.debug.assert;

/// This is the time between two samples.
/// Four samples a second keep the screen live and the node's load light.
pub const tick_ms = 250;

/// This is the time the rates look back over.
/// Three seconds smooths one slow sample and still shows a change quickly.
const window_ms = 3_000;

/// This is one sample per tick over the window, both ends included.
pub const sample_count_max = window_ms / tick_ms + 1;

comptime {
    assert(window_ms % tick_ms == 0);
    // A rate needs time between two samples.
    assert(sample_count_max >= 2);
}

/// This is the most files a tick reads.
/// It is 128 CPU frequencies, 3 cgroup files for each of 14 units, and 8 machine files.
pub const file_count_max = 178;

/// This is the most operations in use at once.
/// It is a read of each file, the inotify read, one socket request and the line's write.
pub const operation_count_max = file_count_max + 3;

/// This is the size of the submission queue.
pub const submission_entry_count = 256;

comptime {
    assert(submission_entry_count == std.math.ceilPowerOfTwoAssert(u32, operation_count_max));
}

/// This is the size of the completion queue.
/// The kernel makes it twice the submission queue by default (`io_uring/io_uring.c`).
pub const completion_entry_count = 2 * submission_entry_count;

/// This is how far the node's uptime may fall behind the clock between two good responses.
/// More means the node restarted in between.
/// A response's uptime lags at most 500 ms (see `response_age_ms_max`), so 1 s leaves room.
pub const uptime_lag_ms_max = 1_000;

/// This is the largest metrics response, three times the 85 KB of monad-bft 0.16.5.
pub const response_size_max = 256 * 1024;
