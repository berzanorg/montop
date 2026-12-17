//! These are the limits and scales that several files use.

const std = @import("std");
const assert = std.debug.assert;

/// This is the time between two samples.
/// This is fast enough to see every new block as it lands.
pub const tick_ms = 100;

/// This is the time the rates look back over.
/// One second is long enough to smooth the rates.
const window_ms = 1_000;

/// This is one sample per tick over the window, both ends included.
pub const sample_count_max = window_ms / tick_ms + 1;

comptime {
    assert(window_ms % tick_ms == 0);
    // A rate needs time between two samples.
    assert(sample_count_max >= 2);
}

/// It is 128 CPU frequencies, 4 cgroup files for each of 14 units, and 8 machine files.
pub const file_count_max = 192;

/// This is the most operations in use at once.
/// It is a read of each file, the inotify read, one socket request, the signalfd read,
/// the terminal read and one write, as a run writes either lines or frames.
pub const operation_count_max = file_count_max + 5;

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
/// An old response can only put the uptime `response_age_ms_max` behind, so 1 s is safe.
pub const uptime_lag_ms_max = 1_000;

/// This is the largest metrics response, three times the 85 KB of monad-bft 0.16.5.
pub const response_size_max = 256 * 1024;

/// This makes every percent keep 2 decimals, so 9963 means 99.63 %.
pub const percent_scale = 2;

/// This is 100 % with `percent_scale` decimals.
pub const hundred_percent = 100 * std.math.pow(u64, 10, percent_scale);

/// These are the fewest rows and columns the screen is laid out for, a classic terminal size.
pub const area_row_count_min = 24;
pub const area_column_count_min = 80;

/// These are the most rows and columns drawn, about a full 4K screen in a small font.
pub const area_row_count_max = 128;
pub const area_column_count_max = 512;
