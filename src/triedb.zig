//! This reads the Triedb disk's counters from `/sys/dev/block/<major>:<minor>/stat`.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");

/// This is the field count of a block `stat` line (`block/genhd.c`).
const stat_field_count = 17;

/// This is the sector size that `stat` counts in (`Documentation/block/stat.rst`).
const sector_size = 512;

/// This is the least wait growth that gives a latency.
/// The kernel prints whole ms (`block/genhd.c`), so the growth is less than 1 ms off.
/// From 10 ms up, that is less than 10 % of the growth montop reads.
const latency_wait_ms_min = 10;

/// This holds the fields montop reads, named after `Documentation/block/stat.rst`.
pub const DiskStat = struct {
    /// This is field 1, the reads that ended.
    read_ios: u64,
    /// This is field 4, the wait of all reads in ms.
    read_ticks: u32,
    /// This is field 5, the writes that ended.
    write_ios: u64,
    /// This is field 7, the sectors written.
    write_sectors: u64,
    /// This is field 8, the wait of all writes in ms.
    write_ticks: u32,
};

/// This returns `null` unless the text starts with 17 numbers and ends in a newline,
/// and the waits fit a `u32`.
/// The kernel writes the wait times as `unsigned int`, so they wrap (`block/genhd.c`).
pub fn parseDiskStat(text: []const u8) ?DiskStat {
    const line = std.mem.cutSuffix(u8, text, "\n") orelse return null;
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    var values: [stat_field_count]u64 = undefined;
    for (&values) |*value| {
        value.* = stdx.parseDecimal(fields.next() orelse return null) orelse return null;
    }

    return .{
        .read_ios = values[0],
        .read_ticks = std.math.cast(u32, values[3]) orelse return null,
        .write_ios = values[4],
        .write_sectors = values[6],
        .write_ticks = std.math.cast(u32, values[7]) orelse return null,
    };
}

/// This is one reading of the disk's counters.
pub const DiskStatSample = struct { time_ms: u64, disk_stat: ?DiskStat };

/// This holds what the Triedb panel shows, with `null` for an unknown value.
pub const Triedb = struct {
    disk_size_total: ?u64,
    disk_size_used: ?u64,
    reads_per_second: ?u64,
    read_latency_us: ?u32,
    /// This is the slowest average between two neighbour samples, not the slowest single read.
    read_latency_us_max: ?u32,
    write_bytes_per_second: ?u64,
    write_latency_us: ?u32,

    comptime {
        assert(@sizeOf(Triedb) == 88);
    }

    pub fn fromSamples(samples: []const DiskStatSample, options: struct {
        disk_size_total: ?u64,
        disk_size_used: ?u64,
    }) Triedb {
        var triedb: Triedb = .{
            .disk_size_total = options.disk_size_total,
            .disk_size_used = validateDiskSizeUsed(.{
                .total = options.disk_size_total,
                .used = options.disk_size_used,
            }),
            .reads_per_second = null,
            .read_latency_us = null,
            .read_latency_us_max = null,
            .write_bytes_per_second = null,
            .write_latency_us = null,
        };
        const window = findWindow(samples) orelse return triedb;

        // The window starts and ends with a known sample.
        const start = window[0].disk_stat.?;
        const end = window[window.len - 1].disk_stat.?;
        triedb.read_latency_us = calculateLatencyUs(.read, .{ .earlier = start, .later = end });
        triedb.read_latency_us_max = findReadLatencyUsMax(window);
        triedb.write_latency_us = calculateLatencyUs(.write, .{ .earlier = start, .later = end });

        const elapsed_ms = window[window.len - 1].time_ms - window[0].time_ms;
        const elapsed_us = std.math.mul(u64, elapsed_ms, std.time.us_per_ms) catch return triedb;
        triedb.reads_per_second = stdx.calculatePerSecond(.{
            .earlier = start.read_ios,
            .later = end.read_ios,
            .elapsed_us = elapsed_us,
            .scale = 0,
        });
        triedb.write_bytes_per_second = stdx.calculatePerSecond(.{
            .earlier = std.math.mul(u64, start.write_sectors, sector_size) catch return triedb,
            .later = std.math.mul(u64, end.write_sectors, sector_size) catch return triedb,
            .elapsed_us = elapsed_us,
            .scale = 0,
        });
        return triedb;
    }
};

/// This is `null` when the used size is unknown or bigger than the total.
fn validateDiskSizeUsed(options: struct { total: ?u64, used: ?u64 }) ?u64 {
    const used = options.used orelse return null;
    const total = options.total orelse return used;
    return if (used > total) null else used;
}

/// This returns the samples from the first known one after the last drop to the newest.
/// The counters start at 0 when the device is added again (`block/bdev.c`).
/// So a drop in any count starts the window again.
/// It is `null` when there are no samples or the newest is unknown.
fn findWindow(samples: []const DiskStatSample) ?[]const DiskStatSample {
    assert(samples.len <= constants.sample_count_max);
    if (samples.len == 0) return null;
    for (samples[0 .. samples.len - 1], samples[1..]) |earlier, later| {
        assert(earlier.time_ms <= later.time_ms);
    }
    if (samples[samples.len - 1].disk_stat == null) return null;

    var start_index: usize = 0;
    var previous: ?DiskStat = null;
    for (samples, 0..) |sample, index| {
        const disk_stat = sample.disk_stat orelse continue;
        if (previous) |earlier| {
            if (isDrop(.{ .earlier = earlier, .later = disk_stat })) start_index = index;
        } else {
            start_index = index;
        }
        previous = disk_stat;
    }
    assert(samples[start_index].disk_stat != null);
    return samples[start_index..];
}

/// This is true when any count went down.
fn isDrop(options: struct { earlier: DiskStat, later: DiskStat }) bool {
    return options.later.read_ios < options.earlier.read_ios or
        options.later.write_ios < options.earlier.write_ios or
        options.later.write_sectors < options.earlier.write_sectors;
}

/// This is the slowest latency between two neighbour samples of the window.
/// It is `null` when no gap has a latency.
fn findReadLatencyUsMax(window: []const DiskStatSample) ?u32 {
    assert(window.len <= constants.sample_count_max);
    assert(window.len > 0);
    var latency_us_max: ?u32 = null;
    for (window[0 .. window.len - 1], window[1..]) |earlier_sample, later_sample| {
        const earlier = earlier_sample.disk_stat orelse continue;
        const later = later_sample.disk_stat orelse continue;
        const latency_us = calculateLatencyUs(.read, .{ .earlier = earlier, .later = later }) orelse
            continue;
        latency_us_max = @max(latency_us_max orelse 0, latency_us);
    }
    return latency_us_max;
}

/// This is the wait growth per request that ended, in µs.
/// It is `null` when no request ended, the wait grew by less than 10 ms, or it overflows a `u32`.
fn calculateLatencyUs(
    comptime side: enum { read, write },
    options: struct { earlier: DiskStat, later: DiskStat },
) ?u32 {
    const ios_name = @tagName(side) ++ "_ios";
    const ticks_name = @tagName(side) ++ "_ticks";
    assert(@field(options.earlier, ios_name) <= @field(options.later, ios_name));
    const request_count = @field(options.later, ios_name) - @field(options.earlier, ios_name);
    if (request_count == 0) return null;

    // The kernel's wait time wraps, and wrapping subtraction undoes it (`block/genhd.c`).
    const wait_ms: u64 = @field(options.later, ticks_name) -% @field(options.earlier, ticks_name);
    if (wait_ms < latency_wait_ms_min) return null;
    return std.math.cast(u32, wait_ms * std.time.us_per_ms / request_count);
}

/// This is a node's `stat` line of the Triedb partition.
const disk_stat_text =
    "441799726  1087413 4062479368 57220245 21648925 658341933 5439926664  1586917" ++
    "        0 10067132 58809425     5342        0 2799489008     2262        0        0\n";

/// These are the fields of `disk_stat_text`.
const disk_stat_node: DiskStat = .{
    .read_ios = 441799726,
    .read_ticks = 57220245,
    .write_ios = 21648925,
    .write_sectors = 5439926664,
    .write_ticks = 1586917,
};

test "parseDiskStat" {
    try std.testing.expectEqual(disk_stat_node, parseDiskStat(disk_stat_text));
}

test "parseDiskStat when the numbers are small" {
    const text = "       1        0        8        3        2        0       16        4" ++
        "        0        0        0        0        0        0        0        0        0\n";
    try std.testing.expectEqual(DiskStat{
        .read_ios = 1,
        .read_ticks = 3,
        .write_ios = 2,
        .write_sectors = 16,
        .write_ticks = 4,
    }, parseDiskStat(text));
}

test "parseDiskStat when a field is bad" {
    for ([_][]const u8{
        "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 x\n",
        "1 2 3 4294967296 5 6 7 8 9 10 11 12 13 14 15 16 17\n",
        "1 2 3 4 5 6 7 4294967296 9 10 11 12 13 14 15 16 17\n",
        "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17",
        "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17\n\n",
        "1\t2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17\n",
    }) |text| try std.testing.expectEqual(null, parseDiskStat(text));
    const text_max = "1 2 3 4294967295 5 6 7 4294967295 9 10 11 12 13 14 15 16 17\n";
    const disk_stat = parseDiskStat(text_max) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.math.maxInt(u32), disk_stat.read_ticks);
    try std.testing.expectEqual(std.math.maxInt(u32), disk_stat.write_ticks);
}

test "parseDiskStat when the field count varies" {
    const disk_stat: DiskStat = .{
        .read_ios = 1,
        .read_ticks = 4,
        .write_ios = 5,
        .write_sectors = 7,
        .write_ticks = 8,
    };
    const cases = [_]struct { text: []const u8, disk_stat: ?DiskStat }{
        .{ .text = "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16\n", .disk_stat = null },
        .{ .text = "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17\n", .disk_stat = disk_stat },
        .{ .text = "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18\n", .disk_stat = disk_stat },
        .{ .text = "1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 x\n", .disk_stat = disk_stat },
    };
    for (cases) |case| try std.testing.expectEqual(case.disk_stat, parseDiskStat(case.text));
}

test "parseDiskStat when the text is cut" {
    for (0..disk_stat_text.len) |size| {
        try std.testing.expectEqual(null, parseDiskStat(disk_stat_text[0..size]));
    }
}

test "parseDiskStat when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [disk_stat_text.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, disk_stat_text);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        _ = parseDiskStat(&text_buffer) orelse continue;
        try std.testing.expectEqual('\n', text_buffer[text_buffer.len - 1]);
    }
}

fn buildDiskStatSample(options: struct {
    time_ms: u64,
    read_ios: u64 = 0,
    read_ticks: u32 = 0,
    write_ios: u64 = 0,
    write_sectors: u64 = 0,
    write_ticks: u32 = 0,
}) DiskStatSample {
    return .{ .time_ms = options.time_ms, .disk_stat = .{
        .read_ios = options.read_ios,
        .read_ticks = options.read_ticks,
        .write_ios = options.write_ios,
        .write_sectors = options.write_sectors,
        .write_ticks = options.write_ticks,
    } };
}

fn buildTriedbUnsized(samples: []const DiskStatSample) Triedb {
    return Triedb.fromSamples(samples, .{ .disk_size_total = null, .disk_size_used = null });
}

test "Triedb.fromSamples" {
    const samples = [_]DiskStatSample{
        .{ .time_ms = 0, .disk_stat = null },
        buildDiskStatSample(.{ .time_ms = 1000 }),
        buildDiskStatSample(.{
            .time_ms = 2000,
            .read_ios = 4000,
            .read_ticks = 600,
            .write_ios = 10,
            .write_sectors = 100_000,
            .write_ticks = 20,
        }),
        buildDiskStatSample(.{
            .time_ms = 3000,
            .read_ios = 8000,
            .read_ticks = 1000,
            .write_ios = 20,
            .write_sectors = 200_000,
            .write_ticks = 40,
        }),
    };
    const triedb = Triedb.fromSamples(&samples, .{
        .disk_size_total = 3_840_000_000_000,
        .disk_size_used = 1_600_000_000_000,
    });
    try std.testing.expectEqual(Triedb{
        .disk_size_total = 3_840_000_000_000,
        .disk_size_used = 1_600_000_000_000,
        .reads_per_second = 4000,
        .read_latency_us = 125,
        .read_latency_us_max = 150,
        .write_bytes_per_second = 51_200_000,
        .write_latency_us = 2000,
    }, triedb);
}

test "Triedb.fromSamples when the window is full" {
    // The writes happen in the first gap only, and the last gap has the slowest reads.
    // So a window that does not start at the oldest sample or end at the newest fails the test.
    comptime assert(constants.sample_count_max == 13);
    var samples: [constants.sample_count_max]DiskStatSample = undefined;
    var read_ticks: u32 = 0;
    for (&samples, 0..) |*sample, index| {
        // Each gap waits 100 ms for its 1000 reads, and the last gap 500 ms.
        if (index > 0) read_ticks += if (index == samples.len - 1) 500 else 100;
        const is_written = index > 0;
        sample.* = buildDiskStatSample(.{
            .time_ms = index * 250,
            .read_ios = index * 1000,
            .read_ticks = read_ticks,
            .write_ios = if (is_written) 30 else 0,
            .write_sectors = if (is_written) 300_000 else 0,
            .write_ticks = if (is_written) 60 else 0,
        });
    }
    try std.testing.expectEqual(Triedb{
        .disk_size_total = null,
        .disk_size_used = null,
        .reads_per_second = 4000,
        .read_latency_us = 133,
        .read_latency_us_max = 500,
        .write_bytes_per_second = 51_200_000,
        .write_latency_us = 2000,
    }, buildTriedbUnsized(&samples));
}

test "Triedb.fromSamples when a rate is unknown" {
    const samples_elapsed_overflow = [_]DiskStatSample{
        buildDiskStatSample(.{ .time_ms = 0 }),
        buildDiskStatSample(.{
            .time_ms = std.math.maxInt(u64),
            .read_ios = 10,
            .read_ticks = 100,
        }),
    };
    for ([_][]const DiskStatSample{
        &.{},
        &.{ buildDiskStatSample(.{ .time_ms = 0 }), .{ .time_ms = 250, .disk_stat = null } },
        &.{buildDiskStatSample(.{ .time_ms = 0, .read_ios = 10, .read_ticks = 100 })},
        &.{
            buildDiskStatSample(.{ .time_ms = 250 }),
            buildDiskStatSample(.{ .time_ms = 250, .read_ios = 10, .read_ticks = 100 }),
        },
        &samples_elapsed_overflow,
    }) |samples| {
        const triedb = buildTriedbUnsized(samples);
        try std.testing.expectEqual(null, triedb.reads_per_second);
        try std.testing.expectEqual(null, triedb.write_bytes_per_second);
    }
    // The latency needs no elapsed time, so it is known when the elapsed time overflows.
    const triedb = buildTriedbUnsized(&samples_elapsed_overflow);
    try std.testing.expectEqual(10_000, triedb.read_latency_us);
}

test "Triedb.fromSamples when no request ends" {
    const triedb = buildTriedbUnsized(&.{
        buildDiskStatSample(.{ .time_ms = 0, .read_ios = 5, .read_ticks = 50 }),
        buildDiskStatSample(.{ .time_ms = 1000, .read_ios = 5, .read_ticks = 80 }),
    });
    try std.testing.expectEqual(0, triedb.reads_per_second);
    try std.testing.expectEqual(null, triedb.read_latency_us);
    try std.testing.expectEqual(null, triedb.read_latency_us_max);
    try std.testing.expectEqual(null, triedb.write_latency_us);
}

test "Triedb.fromSamples when the wait is short" {
    const cases = [_]struct { read_ticks: u32, read_latency_us: ?u32 }{
        .{ .read_ticks = 9, .read_latency_us = null },
        .{ .read_ticks = 10, .read_latency_us = 1000 },
    };
    for (cases) |case| {
        const triedb = buildTriedbUnsized(&.{
            buildDiskStatSample(.{ .time_ms = 0 }),
            buildDiskStatSample(.{ .time_ms = 250, .read_ios = 10, .read_ticks = case.read_ticks }),
        });
        try std.testing.expectEqual(case.read_latency_us, triedb.read_latency_us);
        try std.testing.expectEqual(case.read_latency_us, triedb.read_latency_us_max);
    }
}

test "Triedb.fromSamples when the latency is too big" {
    const cases = [_]struct { read_ticks: u32, read_latency_us: ?u32 }{
        .{ .read_ticks = 4_294_967, .read_latency_us = 4_294_967_000 },
        .{ .read_ticks = 4_294_968, .read_latency_us = null },
    };
    for (cases) |case| {
        const triedb = buildTriedbUnsized(&.{
            buildDiskStatSample(.{ .time_ms = 0 }),
            buildDiskStatSample(.{ .time_ms = 250, .read_ios = 1, .read_ticks = case.read_ticks }),
        });
        try std.testing.expectEqual(case.read_latency_us, triedb.read_latency_us);
        try std.testing.expectEqual(case.read_latency_us, triedb.read_latency_us_max);
    }
}

test "Triedb.fromSamples when the slowest gap skips a missing sample" {
    const triedb = buildTriedbUnsized(&.{
        buildDiskStatSample(.{ .time_ms = 0 }),
        buildDiskStatSample(.{ .time_ms = 250, .read_ios = 100, .read_ticks = 20 }),
        .{ .time_ms = 500, .disk_stat = null },
        buildDiskStatSample(.{ .time_ms = 750, .read_ios = 110, .read_ticks = 520 }),
    });
    try std.testing.expectEqual(4727, triedb.read_latency_us);
    try std.testing.expectEqual(200, triedb.read_latency_us_max);
}

test "Triedb.fromSamples when a counter goes down" {
    // Each case drops one count at 2000 ms, and the window must start there.
    const cases = [_]struct { read_ios: u64, write_ios: u64, write_sectors: u64 }{
        .{ .read_ios = 900, .write_ios = 10, .write_sectors = 100 },
        .{ .read_ios = 1000, .write_ios = 9, .write_sectors = 100 },
        .{ .read_ios = 1000, .write_ios = 10, .write_sectors = 99 },
    };
    for (cases) |case| {
        const triedb = buildTriedbUnsized(&.{
            buildDiskStatSample(.{
                .time_ms = 0,
                .read_ios = 500,
                .write_ios = 10,
                .write_sectors = 100,
            }),
            buildDiskStatSample(.{
                .time_ms = 1000,
                .read_ios = 1000,
                .write_ios = 10,
                .write_sectors = 100,
            }),
            .{ .time_ms = 1500, .disk_stat = null },
            buildDiskStatSample(.{
                .time_ms = 2000,
                .read_ios = case.read_ios,
                .write_ios = case.write_ios,
                .write_sectors = case.write_sectors,
            }),
            buildDiskStatSample(.{
                .time_ms = 3000,
                .read_ios = case.read_ios + 50,
                .write_ios = case.write_ios,
                .write_sectors = case.write_sectors,
            }),
        });
        try std.testing.expectEqual(50, triedb.reads_per_second);
        try std.testing.expectEqual(0, triedb.write_bytes_per_second);
    }
}

test "Triedb.fromSamples when the wait time wraps" {
    const triedb = buildTriedbUnsized(&.{
        buildDiskStatSample(.{ .time_ms = 0, .read_ticks = std.math.maxInt(u32) - 9 }),
        buildDiskStatSample(.{ .time_ms = 250, .read_ios = 100, .read_ticks = 10 }),
    });
    try std.testing.expectEqual(200, triedb.read_latency_us);
}

test "Triedb.fromSamples when the used size is too big" {
    const cases = [_]struct { total: ?u64, used: ?u64, used_shown: ?u64 }{
        .{ .total = 100, .used = 101, .used_shown = null },
        .{ .total = 100, .used = 100, .used_shown = 100 },
        .{ .total = null, .used = 100, .used_shown = 100 },
        .{ .total = 100, .used = null, .used_shown = null },
    };
    for (cases) |case| {
        const triedb = Triedb.fromSamples(&.{}, .{
            .disk_size_total = case.total,
            .disk_size_used = case.used,
        });
        try std.testing.expectEqual(case.total, triedb.disk_size_total);
        try std.testing.expectEqual(case.used_shown, triedb.disk_size_used);
    }
}
