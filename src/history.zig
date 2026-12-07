//! This keeps the samples of the last 3 s, so the report can compute rates.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const memory = @import("memory.zig");
const metrics = @import("metrics.zig");
const network = @import("network.zig");
const service = @import("service.zig");
const triedb = @import("triedb.zig");
const Metric = metrics.Metric;
const Metrics = metrics.Metrics;
const Unit = service.Unit;

const sample_count_max = constants.sample_count_max;

/// This is how far the node's uptime may fall behind montop's clock between two good responses.
/// More means the node restarted in between.
/// A response arrives up to a tick after the node read its uptime, so 1 s leaves room.
const uptime_lag_ms_max = 1_000;

/// This is one unit's readings in one tick, with `null` for an unknown value.
pub const UnitReading = struct {
    usage_usec: ?u64,
    memory_stat: ?service.MemoryStat,
    thread_count: ?u32,
};

/// This is everything the Sampler read in one tick, with `null` for an unknown value.
pub const Sample = struct {
    time_ms: u64,
    /// This points at storage filled once at startup.
    cpu_model: ?[]const u8,
    /// This points at storage filled once at startup.
    frequency_placeholders: *const [cpu.cpu_count_max]?cpu.FrequencyPlaceholders,
    proc_stat: ?cpu.ProcStat,
    thread_count: ?u32,
    cpu_frequencies_khz: [cpu.cpu_count_max]?u32,
    cpu_temperature_millicelsius: ?u32,
    meminfo: ?memory.Meminfo,
    hugepage_count_free_2mib: ?u64,
    hugepage_count_free_1gib: ?u64,
    /// This is the interface of the default route, `null` without one.
    interface_index: ?u32,
    link_stats: ?network.LinkStats,
    disk_stat: ?triedb.DiskStat,
    /// This is `null` for a unit whose files are closed, because it is not running.
    services: std.enums.EnumArray(Unit, ?UnitReading),

    comptime {
        assert(@sizeOf(Sample) == 4616);
    }
};

/// This is the last good metrics response and the time it was pushed.
const ResponseSeen = struct { time_ms: u64, metrics: Metrics };

/// This holds the last `sample_count_max` samples, oldest first, in one column per source.
/// It also holds what outlives the window: the newest sample, the last good response,
/// and the baselines of the counts.
/// Slices and pointers into it are valid until the next `push`.
pub const History = struct {
    sample_count: u32,
    cpu: [sample_count_max]?cpu.CpuSample,
    network: [sample_count_max]network.NetworkSample,
    disk_stat: [sample_count_max]triedb.DiskStatSample,
    services: std.enums.EnumArray(Unit, [sample_count_max]service.ServiceSample),
    /// This is `null` for a tick without a good response.
    metrics: [sample_count_max]?Metrics,
    sample_newest: ?Sample,
    response_newest: ?metrics.Response,
    frequency_sums: cpu.FrequencySums,
    /// This is the last good response, of any age.
    response_previous: ?ResponseSeen,
    /// This holds each metric's first value, or 0 after a reset.
    metrics_baseline: Metrics,
    /// This holds each metric's last known value, kept when a response lacks it.
    metrics_previous: Metrics,
    /// This is the node's uptime when its block number last changed.
    block_change_uptime_us: ?u64,
    /// This is the last known interface of the default route.
    interface_index: ?u32,
    /// This is the last known reading of that interface.
    link_stats_previous: ?network.LinkStats,
    /// This holds the interface's first counters, or 0 after a reset.
    link_stats_baseline: ?network.LinkStats,

    comptime {
        assert(@sizeOf(History) == 16136);
    }

    pub const empty: History = .{
        .sample_count = 0,
        .cpu = undefined,
        .network = undefined,
        .disk_stat = undefined,
        .services = .initUndefined(),
        .metrics = undefined,
        .sample_newest = null,
        .response_newest = null,
        .frequency_sums = .{ .time_ticks = 0, .khz_time_ticks = 0 },
        .response_previous = null,
        .metrics_baseline = .{ .values = .initFill(0), .present = .empty },
        .metrics_previous = .{ .values = .initFill(0), .present = .empty },
        .block_change_uptime_us = null,
        .interface_index = null,
        .link_stats_previous = null,
        .link_stats_baseline = null,
    };

    pub fn cpuSamples(history: *const History) []const ?cpu.CpuSample {
        return history.cpu[0..history.sample_count];
    }

    pub fn networkSamples(history: *const History) []const network.NetworkSample {
        return history.network[0..history.sample_count];
    }

    pub fn diskStatSamples(history: *const History) []const triedb.DiskStatSample {
        return history.disk_stat[0..history.sample_count];
    }

    pub fn serviceSamples(history: *const History, unit: Unit) []const service.ServiceSample {
        return history.services.getPtrConst(unit)[0..history.sample_count];
    }

    /// This returns the oldest good response in the window, `null` without one.
    pub fn metricsWindowStart(history: *const History) ?*const Metrics {
        for (history.metrics[0..history.sample_count]) |*slot| {
            if (slot.*) |*window_start| return window_start;
        }
        return null;
    }

    /// This adds one tick, dropping the oldest when the history is full.
    pub fn push(history: *History, sample: *const Sample, options: struct {
        /// This is the response of this tick, `null` when it is late or bad.
        response: ?*const metrics.Response,
    }) void {
        if (history.sample_newest) |*sample_previous| {
            assert(sample_previous.time_ms <= sample.time_ms);
            assert(sample_previous.frequency_placeholders == sample.frequency_placeholders);
        }
        // The Sampler asks for counters only of a known interface.
        if (sample.link_stats != null) assert(sample.interface_index != null);

        if (history.sample_count == sample_count_max) {
            history.shift();
        } else {
            history.sample_count += 1;
        }
        const index = history.sample_count - 1;
        history.pushCpu(sample, index);
        history.pushNetwork(sample, index);
        history.disk_stat[index] = .{ .time_ms = sample.time_ms, .disk_stat = sample.disk_stat };
        for (&history.services.values, &sample.services.values) |*column, *unit_reading| {
            column[index] = .{
                .time_ms = sample.time_ms,
                .usage_usec = if (unit_reading.*) |reading| reading.usage_usec else null,
            };
        }
        history.pushMetrics(.{
            .response = options.response,
            .time_ms = sample.time_ms,
            .index = index,
        });
        history.sample_newest = sample.*;
    }

    /// This drops the oldest slot of every column.
    fn shift(history: *History) void {
        assert(history.sample_count == sample_count_max);
        shiftColumn(?cpu.CpuSample, &history.cpu);
        shiftColumn(network.NetworkSample, &history.network);
        shiftColumn(triedb.DiskStatSample, &history.disk_stat);
        for (&history.services.values) |*column| shiftColumn(service.ServiceSample, column);
        shiftColumn(?Metrics, &history.metrics);
    }

    fn pushCpu(history: *History, sample: *const Sample, index: u32) void {
        const proc_stat = if (sample.proc_stat) |*proc_stat| proc_stat else {
            history.cpu[index] = null;
            return;
        };
        if (history.sample_newest) |*sample_previous| {
            if (sample_previous.proc_stat) |*proc_stat_previous| {
                history.frequency_sums = history.frequency_sums.add(.{
                    .proc_stat_previous = proc_stat_previous,
                    .proc_stat = proc_stat,
                    .frequencies_khz = &sample.cpu_frequencies_khz,
                    .placeholders = sample.frequency_placeholders,
                });
            }
        }
        history.cpu[index] = .{
            .time_ticks_busy = proc_stat.time_ticks_busy,
            .time_ticks_total = proc_stat.time_ticks_total,
            .frequency_sums = history.frequency_sums,
        };
    }

    fn pushNetwork(history: *History, sample: *const Sample, index: u32) void {
        assert((history.link_stats_previous == null) == (history.link_stats_baseline == null));
        if (sample.interface_index) |interface_index| {
            const interface_index_previous = history.interface_index orelse interface_index;
            // The counters of another interface do not continue the old ones.
            if (interface_index != interface_index_previous) {
                for (history.network[0..index]) |*network_sample| network_sample.link_stats = null;
                history.link_stats_previous = null;
                history.link_stats_baseline = null;
            }
            history.interface_index = interface_index;
        }
        history.network[index] = .{ .time_ms = sample.time_ms, .link_stats = sample.link_stats };

        const link_stats = sample.link_stats orelse return;
        if (history.link_stats_previous) |link_stats_previous| {
            if (isDrop(.{ .earlier = link_stats_previous, .later = link_stats })) {
                // The counters were reset to 0 while montop watched.
                history.link_stats_baseline = std.mem.zeroes(network.LinkStats);
            }
        } else {
            history.link_stats_baseline = link_stats;
        }
        history.link_stats_previous = link_stats;
    }

    fn pushMetrics(history: *History, options: struct {
        response: ?*const metrics.Response,
        time_ms: u64,
        index: u32,
    }) void {
        const response = options.response orelse {
            history.response_newest = null;
            history.metrics[options.index] = null;
            return;
        };
        history.response_newest = response.*;
        history.metrics[options.index] = response.metrics;
        const now = &response.metrics;
        // A response from `metrics.parse` always has an uptime.
        const uptime_us = now.get(.monad_total_uptime_us).?;

        if (history.response_previous) |*response_previous| {
            const is_restart = isRestart(response_previous, .{
                .time_ms = options.time_ms,
                .uptime_us = uptime_us,
            });
            if (is_restart) {
                history.forgetNode(options.index);
            } else if (isBlockChange(.{ .earlier = &response_previous.metrics, .later = now })) {
                history.block_change_uptime_us = uptime_us;
            }
        }
        history.pushBaseline(now);
        history.response_previous = .{ .time_ms = options.time_ms, .metrics = now.* };
    }

    /// This forgets what came from the node before it restarted.
    /// Every counter of the new node started at 0.
    fn forgetNode(history: *History, index: u32) void {
        for (history.metrics[0..index]) |*slot| slot.* = null;
        history.metrics_baseline = .{ .values = .initFill(0), .present = .full };
        history.metrics_previous = .{ .values = .initFill(0), .present = .full };
        history.block_change_uptime_us = null;
    }

    /// This takes each metric's first value as its baseline, and 0 after a reset.
    fn pushBaseline(history: *History, now: *const Metrics) void {
        // A metric has a baseline exactly when it has a last known value.
        assert(history.metrics_baseline.present.eql(history.metrics_previous.present));
        for (std.enums.values(Metric)) |metric| {
            const value = now.get(metric) orelse continue;
            if (history.metrics_previous.get(metric)) |value_previous| {
                // A count lower than its last known value was reset to 0 while montop watched.
                if (value < value_previous) setMetric(&history.metrics_baseline, metric, 0);
            } else {
                setMetric(&history.metrics_baseline, metric, value);
            }
            setMetric(&history.metrics_previous, metric, value);
        }
    }
};

fn setMetric(destination: *Metrics, metric: Metric, value: u64) void {
    destination.values.set(metric, value);
    destination.present.insert(metric);
}

fn shiftColumn(comptime T: type, column: *[sample_count_max]T) void {
    @memmove(column[0 .. sample_count_max - 1], column[1..]);
}

/// This is true when any counter went down.
fn isDrop(options: struct { earlier: network.LinkStats, later: network.LinkStats }) bool {
    inline for (comptime std.meta.fieldNames(network.LinkStats)) |name| {
        if (@field(options.later, name) < @field(options.earlier, name)) return true;
    }
    return false;
}

/// This is true when the uptime went down, or grew too little for montop's elapsed time.
fn isRestart(response_previous: *const ResponseSeen, options: struct {
    time_ms: u64,
    uptime_us: u64,
}) bool {
    assert(response_previous.time_ms <= options.time_ms);
    // A response is kept only when it has an uptime.
    const uptime_us_previous = response_previous.metrics.get(.monad_total_uptime_us).?;
    if (options.uptime_us < uptime_us_previous) return true;
    const uptime_ms_growth = (options.uptime_us - uptime_us_previous) / std.time.us_per_ms;
    const elapsed_ms = options.time_ms - response_previous.time_ms;
    return elapsed_ms -| uptime_ms_growth > uptime_lag_ms_max;
}

/// This is true when both block numbers are known and differ.
fn isBlockChange(options: struct { earlier: *const Metrics, later: *const Metrics }) bool {
    const block_number_earlier = options.earlier.get(.monad_execution_ledger_block_num) orelse
        return false;
    const block_number_later = options.later.get(.monad_execution_ledger_block_num) orelse
        return false;
    return block_number_earlier != block_number_later;
}

const placeholders_none: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders = @splat(null);

fn sampleAt(time_ms: u64) Sample {
    return .{
        .time_ms = time_ms,
        .cpu_model = null,
        .frequency_placeholders = &placeholders_none,
        .proc_stat = null,
        .thread_count = null,
        .cpu_frequencies_khz = @splat(null),
        .cpu_temperature_millicelsius = null,
        .meminfo = null,
        .hugepage_count_free_2mib = null,
        .hugepage_count_free_1gib = null,
        .interface_index = null,
        .link_stats = null,
        .disk_stat = null,
        .services = .initFill(null),
    };
}

/// This is a `/proc/stat` with one CPU, which is busy for `time_ticks_busy`.
fn procStat(time_ticks_busy: u64) cpu.ProcStat {
    var cpu_time_ticks_busy: [cpu.cpu_count_max]?u64 = @splat(null);
    cpu_time_ticks_busy[0] = time_ticks_busy;
    return .{
        .time_ticks_busy = time_ticks_busy,
        .time_ticks_total = 2 * time_ticks_busy,
        .cpu_count = 1,
        .cpu_time_ticks_busy = cpu_time_ticks_busy,
    };
}

fn linkStats(value: u64) network.LinkStats {
    return .{
        .rx_packets = value,
        .tx_packets = value,
        .rx_bytes = value,
        .tx_bytes = value,
        .rx_errors = value,
        .tx_errors = value,
        .rx_dropped = value,
        .tx_dropped = value,
    };
}

/// This is one line of the metrics text, left out when the value is `null`.
const MetricValue = struct { metric: Metric, value: ?u64 };

fn responseFrom(values: []const MetricValue) metrics.Response {
    var response: metrics.Response = .{
        .metrics = .{ .values = .initFill(0), .present = .empty },
        .chain = null,
        .service_version = null,
    };
    for (values) |metric_value| {
        const value = metric_value.value orelse continue;
        response.metrics.values.set(metric_value.metric, value);
        response.metrics.present.insert(metric_value.metric);
    }
    return response;
}

fn responseAt(uptime_ms: u64) metrics.Response {
    return responseFrom(&.{.{ .metric = .monad_total_uptime_us, .value = uptime_ms * 1000 }});
}

test "History.metricsWindowStart" {
    var history: History = .empty;
    try std.testing.expectEqual(null, history.metricsWindowStart());
    history.push(&sampleAt(0), .{ .response = null });
    try std.testing.expectEqual(null, history.metricsWindowStart());
    for (1..3) |tick| {
        const response = responseAt(10_000 + tick * 250);
        history.push(&sampleAt(tick * 250), .{ .response = &response });
    }
    const uptime_us = history.metricsWindowStart().?.get(.monad_total_uptime_us);
    try std.testing.expectEqual(10_250_000, uptime_us);
}

test "History.push" {
    var placeholders = placeholders_none;
    placeholders[0] = .{ .scaling_min_freq = 600_000, .cpuinfo_min_freq = 400_000 };
    var history: History = .empty;

    var sample = sampleAt(0);
    sample.frequency_placeholders = &placeholders;
    sample.proc_stat = procStat(100);
    sample.interface_index = 2;
    sample.link_stats = linkStats(1000);
    sample.disk_stat = .{
        .read_ios = 1,
        .read_ticks = 2,
        .write_ios = 3,
        .write_sectors = 4,
        .write_ticks = 5,
    };
    sample.services.set(.monad_bft, .{
        .usage_usec = 7000,
        .memory_stat = null,
        .thread_count = 29,
    });
    const response_first = responseFrom(&.{
        .{ .metric = .monad_total_uptime_us, .value = 10_000_000 },
        .{ .metric = .monad_execution_ledger_block_num, .value = 5 },
    });
    history.push(&sample, .{ .response = &response_first });

    sample.time_ms = 250;
    sample.proc_stat = procStat(110);
    sample.cpu_frequencies_khz[0] = 4_000_000;
    sample.link_stats = linkStats(2000);
    const response = responseFrom(&.{
        .{ .metric = .monad_total_uptime_us, .value = 10_250_000 },
        .{ .metric = .monad_execution_ledger_block_num, .value = 6 },
    });
    history.push(&sample, .{ .response = &response });

    try std.testing.expectEqual(2, history.sample_count);
    const frequency_sums: cpu.FrequencySums = .{ .time_ticks = 10, .khz_time_ticks = 40_000_000 };
    try std.testing.expectEqualSlices(?cpu.CpuSample, &.{
        .{ .time_ticks_busy = 100, .time_ticks_total = 200, .frequency_sums = .{
            .time_ticks = 0,
            .khz_time_ticks = 0,
        } },
        .{ .time_ticks_busy = 110, .time_ticks_total = 220, .frequency_sums = frequency_sums },
    }, history.cpuSamples());
    try std.testing.expectEqualSlices(network.NetworkSample, &.{
        .{ .time_ms = 0, .link_stats = linkStats(1000) },
        .{ .time_ms = 250, .link_stats = linkStats(2000) },
    }, history.networkSamples());
    try std.testing.expectEqual(linkStats(1000), history.link_stats_baseline);
    try std.testing.expectEqual(2, history.diskStatSamples().len);
    try std.testing.expectEqual(sample.disk_stat, history.diskStatSamples()[1].disk_stat);
    try std.testing.expectEqualSlices(service.ServiceSample, &.{
        .{ .time_ms = 0, .usage_usec = 7000 },
        .{ .time_ms = 250, .usage_usec = 7000 },
    }, history.serviceSamples(.monad_bft));
    try std.testing.expectEqual(null, history.serviceSamples(.monad_rpc)[1].usage_usec);
    try std.testing.expectEqual(response_first.metrics, history.metricsWindowStart().?.*);
    try std.testing.expectEqual(response, history.response_newest.?);
    try std.testing.expectEqual(10_250_000, history.block_change_uptime_us);
    try std.testing.expectEqual(5, history.metrics_baseline.get(.monad_execution_ledger_block_num));
    try std.testing.expectEqual(250, history.sample_newest.?.time_ms);
}

test "History.push when the history is full" {
    comptime assert(sample_count_max == 13);
    var history: History = .empty;
    for (0..30) |tick| {
        var sample = sampleAt(tick * 250);
        sample.proc_stat = procStat(tick);
        // The last tick moves to another interface, which blanks the whole column.
        sample.interface_index = if (tick == 29) 3 else 2;
        sample.link_stats = if (tick == 29) null else linkStats(tick);
        const response = responseAt(10_000 + tick * 250);
        // The last tick has no response, so its slot must not keep the shifted one.
        history.push(&sample, .{ .response = if (tick == 29) null else &response });
    }
    try std.testing.expectEqual(13, history.sample_count);
    try std.testing.expectEqual(null, history.metrics[12]);
    for (history.cpuSamples(), history.networkSamples(), history.diskStatSamples(), 17..) |
        cpu_sample,
        network_sample,
        disk_stat_sample,
        tick,
    | {
        try std.testing.expectEqual(tick, cpu_sample.?.time_ticks_busy);
        try std.testing.expectEqual(tick * 250, network_sample.time_ms);
        try std.testing.expectEqual(null, network_sample.link_stats);
        try std.testing.expectEqual(tick * 250, disk_stat_sample.time_ms);
    }
    try std.testing.expectEqual(17 * 250, history.serviceSamples(.monad_txgen)[0].time_ms);
    const uptime_us = history.metricsWindowStart().?.get(.monad_total_uptime_us);
    try std.testing.expectEqual((10_000 + 17 * 250) * 1000, uptime_us);
}

test "History.push when the samples are random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var history: History = .empty;
    var disk_stats: [200]?triedb.DiskStat = undefined;
    var time_ms: u64 = 0;
    for (&disk_stats, 1..) |*disk_stat, push_count| {
        time_ms += random.uintAtMost(u64, 1000);
        disk_stat.* = if (random.boolean()) null else .{
            .read_ios = random.int(u64),
            .read_ticks = 0,
            .write_ios = 0,
            .write_sectors = 0,
            .write_ticks = 0,
        };
        var sample = sampleAt(time_ms);
        sample.disk_stat = disk_stat.*;
        history.push(&sample, .{ .response = null });

        const expected = disk_stats[push_count -| sample_count_max..push_count];
        try std.testing.expectEqual(expected.len, history.sample_count);
        for (expected, history.diskStatSamples()) |disk_stat_expected, disk_stat_sample| {
            try std.testing.expectEqual(disk_stat_expected, disk_stat_sample.disk_stat);
        }
        try std.testing.expectEqual(time_ms, history.diskStatSamples()[expected.len - 1].time_ms);
    }
}

test "History.push when the CPU reading is missing" {
    var placeholders = placeholders_none;
    placeholders[0] = .{ .scaling_min_freq = 600_000, .cpuinfo_min_freq = 400_000 };
    var history: History = .empty;
    for ([_]?u64{ 100, null, 120, 130 }, 0..) |time_ticks_busy, tick| {
        var sample = sampleAt(tick * 250);
        sample.frequency_placeholders = &placeholders;
        sample.proc_stat = if (time_ticks_busy) |busy| procStat(busy) else null;
        sample.cpu_frequencies_khz[0] = 3_000_000;
        history.push(&sample, .{ .response = null });
    }
    const cpu_samples = history.cpuSamples();
    try std.testing.expectEqual(null, cpu_samples[1]);
    // The gap around the missing reading adds nothing, so the sums count only the last tick.
    try std.testing.expectEqual(0, cpu_samples[2].?.frequency_sums.time_ticks);
    try std.testing.expectEqual(cpu.FrequencySums{
        .time_ticks = 10,
        .khz_time_ticks = 30_000_000,
    }, cpu_samples[3].?.frequency_sums);
}

test "History.push when the interface changes" {
    var history: History = .empty;
    const steps = [_]struct { interface_index: ?u32, link_stats: ?network.LinkStats }{
        .{ .interface_index = 2, .link_stats = linkStats(100) },
        .{ .interface_index = null, .link_stats = null },
        .{ .interface_index = 2, .link_stats = linkStats(200) },
        .{ .interface_index = 3, .link_stats = null },
        .{ .interface_index = 3, .link_stats = linkStats(50) },
        .{ .interface_index = 3, .link_stats = linkStats(60) },
        // A new interface with lower counters is not a reset.
        .{ .interface_index = 4, .link_stats = linkStats(10) },
        // A tick without a route keeps interface 4, so interface 5 is a change.
        .{ .interface_index = null, .link_stats = null },
        .{ .interface_index = 5, .link_stats = linkStats(7) },
    };
    for (steps, 0..) |step, tick| {
        var sample = sampleAt(tick * 250);
        sample.interface_index = step.interface_index;
        sample.link_stats = step.link_stats;
        history.push(&sample, .{ .response = null });
        // A tick without a route keeps the first interface.
        if (tick == 2) try std.testing.expectEqual(linkStats(100), history.link_stats_baseline);
        // A new interface forgets the old baseline, even before its first reading.
        if (tick == 3) try std.testing.expectEqual(null, history.link_stats_baseline);
    }
    const link_stats_unknown: [8]?network.LinkStats = @splat(null);
    const link_stats_list = link_stats_unknown ++ [_]?network.LinkStats{linkStats(7)};
    for (history.networkSamples(), link_stats_list) |network_sample, link_stats| {
        try std.testing.expectEqual(link_stats, network_sample.link_stats);
    }
    try std.testing.expectEqual(linkStats(7), history.link_stats_baseline);
    try std.testing.expectEqual(5, history.interface_index);
}

test "History.push when a link counter goes down" {
    inline for (comptime std.meta.fieldNames(network.LinkStats)) |name| {
        for ([_]u64{ 1999, 2000 }) |value| {
            var history: History = .empty;
            var sample = sampleAt(0);
            sample.interface_index = 2;
            for ([_]u64{ 1000, 2000 }, 0..) |link_value, tick| {
                sample.time_ms = tick * 250;
                sample.link_stats = linkStats(link_value);
                history.push(&sample, .{ .response = null });
            }
            sample.time_ms = 500;
            @field(sample.link_stats.?, name) = value;
            history.push(&sample, .{ .response = null });
            // A drop below the previous reading resets to 0, even above the first reading.
            const baseline = if (value < 2000) linkStats(0) else linkStats(1000);
            try std.testing.expectEqual(baseline, history.link_stats_baseline);
        }
    }
}

test "History.push when a link reading is missing" {
    // The drop is seen across the gap, because the previous reading outlives it.
    var history: History = .empty;
    for ([_]?network.LinkStats{ linkStats(100), null, linkStats(50) }, 0..) |link_stats, tick| {
        var sample = sampleAt(tick * 250);
        sample.interface_index = 2;
        sample.link_stats = link_stats;
        history.push(&sample, .{ .response = null });
    }
    try std.testing.expectEqual(linkStats(0), history.link_stats_baseline);
}

test "History.push when a metric count goes down" {
    const metric: Metric = .monad_state_consensus_events_local_timeout;
    const cases = [_]struct { values: []const ?u64, baseline: u64 }{
        .{ .values = &.{ 50, 40 }, .baseline = 0 },
        .{ .values = &.{ 50, 50 }, .baseline = 50 },
        .{ .values = &.{ 50, 100, 60 }, .baseline = 0 },
        .{ .values = &.{ 50, null, 40 }, .baseline = 0 },
        .{ .values = &.{ 50, null, 60 }, .baseline = 50 },
        .{ .values = &.{ null, 70 }, .baseline = 70 },
        // The reset to 60 stays above the baseline, and the previous response lacks the count.
        .{ .values = &.{ 50, 100, null, 60 }, .baseline = 0 },
    };
    for (cases) |case| {
        var history: History = .empty;
        for (case.values, 0..) |value, tick| {
            const response = responseFrom(&.{
                .{ .metric = .monad_total_uptime_us, .value = (10_000 + tick * 250) * 1000 },
                .{ .metric = metric, .value = value },
            });
            history.push(&sampleAt(tick * 250), .{ .response = &response });
        }
        try std.testing.expectEqual(case.baseline, history.metrics_baseline.get(metric));
    }
}

test "History.push when the node restarts" {
    // The rows give the last response's time after the one before it, and its uptime.
    const cases = [_]struct { elapsed_ms: u64, uptime_ms: u64, is_restart: bool }{
        .{ .elapsed_ms = 5_000, .uptime_ms = 2_000, .is_restart = true },
        .{ .elapsed_ms = 5_000, .uptime_ms = 10_250 + 3_999, .is_restart = true },
        .{ .elapsed_ms = 5_000, .uptime_ms = 10_250 + 4_000, .is_restart = false },
        .{ .elapsed_ms = 5_000, .uptime_ms = 10_250 + 6_000, .is_restart = false },
        // An unchanged uptime is not a restart while the lag stays within 1 s.
        .{ .elapsed_ms = 250, .uptime_ms = 10_250, .is_restart = false },
    };
    for (cases) |case| {
        var history: History = .empty;
        for ([_]u64{ 10_000, 10_250 }, [_]u64{ 5, 6 }, 0..) |uptime_ms, block_number, tick| {
            const response = responseFrom(&.{
                .{ .metric = .monad_total_uptime_us, .value = uptime_ms * 1000 },
                .{ .metric = .monad_execution_ledger_block_num, .value = block_number },
                .{ .metric = .monad_state_consensus_events_local_timeout, .value = 7 },
            });
            history.push(&sampleAt(tick * 250), .{ .response = &response });
        }
        const response = responseFrom(&.{
            .{ .metric = .monad_total_uptime_us, .value = case.uptime_ms * 1000 },
            // A new block number on a restart tick is not a block change.
            .{ .metric = .monad_execution_ledger_block_num, .value = 7 },
            .{ .metric = .monad_state_consensus_events_local_timeout, .value = 9 },
        });
        history.push(&sampleAt(250 + case.elapsed_ms), .{ .response = &response });

        const window_start = history.metricsWindowStart().?;
        const baseline = &history.metrics_baseline;
        const timeout_baseline = baseline.get(.monad_state_consensus_events_local_timeout);
        if (case.is_restart) {
            try std.testing.expectEqual(response.metrics, window_start.*);
            try std.testing.expectEqual(0, timeout_baseline);
            // A metric that the response lacks counts from 0 too.
            try std.testing.expectEqual(0, baseline.get(.monad_peer_disc_num_peers));
            try std.testing.expectEqual(null, history.block_change_uptime_us);
        } else {
            try std.testing.expectEqual(10_000_000, window_start.get(.monad_total_uptime_us));
            try std.testing.expectEqual(7, timeout_baseline);
            try std.testing.expectEqual(case.uptime_ms * 1000, history.block_change_uptime_us);
        }
    }
}

test "History.push when the block number changes" {
    const block_number: Metric = .monad_execution_ledger_block_num;
    const cases = [_]struct { block_numbers: []const ?u64, block_change_uptime_ms: ?u64 }{
        .{ .block_numbers = &.{ 5, 6 }, .block_change_uptime_ms = 10_250 },
        .{ .block_numbers = &.{ 5, 5 }, .block_change_uptime_ms = null },
        .{ .block_numbers = &.{ 5, null }, .block_change_uptime_ms = null },
        .{ .block_numbers = &.{ null, 6 }, .block_change_uptime_ms = null },
        .{ .block_numbers = &.{ 5, 6, 6 }, .block_change_uptime_ms = 10_250 },
    };
    for (cases) |case| {
        var history: History = .empty;
        for (case.block_numbers, 0..) |value, tick| {
            const response = responseFrom(&.{
                .{ .metric = .monad_total_uptime_us, .value = (10_000 + tick * 250) * 1000 },
                .{ .metric = block_number, .value = value },
            });
            history.push(&sampleAt(tick * 250), .{ .response = &response });
        }
        const block_change_uptime_us = if (case.block_change_uptime_ms) |uptime_ms|
            uptime_ms * 1000
        else
            null;
        try std.testing.expectEqual(block_change_uptime_us, history.block_change_uptime_us);
    }
}

test "History.push when the response is missing" {
    var history: History = .empty;
    const block_number: Metric = .monad_execution_ledger_block_num;
    for ([_]?u64{ 5, null, 6 }, 0..) |value, tick| {
        const response = responseFrom(&.{
            .{ .metric = .monad_total_uptime_us, .value = (10_000 + tick * 250) * 1000 },
            .{ .metric = block_number, .value = value },
        });
        // The second tick has no response at all.
        history.push(&sampleAt(tick * 250), .{
            .response = if (value == null) null else &response,
        });
        if (value == null) {
            try std.testing.expectEqual(null, history.response_newest);
            try std.testing.expectEqual(null, history.metrics[1]);
        }
    }
    // The block change compares with the last good response, of any age.
    try std.testing.expectEqual(10_500_000, history.block_change_uptime_us);
    const uptime_us = history.metricsWindowStart().?.get(.monad_total_uptime_us);
    try std.testing.expectEqual(10_000_000, uptime_us);
}
