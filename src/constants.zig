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

/// This is the size of the submission queue.
/// It is the smallest power of two above 188, the most operations in use at once.
pub const submission_entry_count = 256;

/// This is the size of the completion queue.
/// The kernel makes it twice the submission queue by default (`io_uring/io_uring.c`).
pub const completion_entry_count = 2 * submission_entry_count;
